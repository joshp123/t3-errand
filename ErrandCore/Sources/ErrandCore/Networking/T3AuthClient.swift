import Foundation

public struct ParsedPairingLink: Equatable, Sendable {
    public let baseURL: URL
    public let token: String

    public init(baseURL: URL, token: String) {
        self.baseURL = baseURL
        self.token = token
    }
}

public enum T3ClientError: Error, LocalizedError, Equatable, Sendable {
    case invalidURL(String)
    case insecureTransport(String)
    case invalidPairingLink
    case unsupportedProtocol(Int)
    case unauthorized
    case excessiveScopes([String])
    case missingScopes([String])
    case httpError(statusCode: Int, body: String)
    case rpcFailure(String)
    case notConnected
    case missingModelSelection

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid server URL: \(raw)"
        case .insecureTransport(let host):
            return "HTTPS is required for \(host). Pair over Tailscale HTTPS with `t3 pair --tailscale`."
        case .invalidPairingLink:
            return "Not a valid T3 pairing link. Expected https://<host>/pair#token=..."
        case .unsupportedProtocol(let v):
            return "T3 server uses orchestration protocol v\(v); v2 is required."
        case .unauthorized:
            return "Session expired or unauthorized. Re-pair with `t3 pair --tailscale`."
        case .excessiveScopes(let extras):
            return "Refused token with broader permissions than Errand needs (\(extras.joined(separator: ", "))). Issue a token with only `orchestration:read` and `orchestration:operate`."
        case .missingScopes(let missing):
            return "Token is missing required permissions: \(missing.joined(separator: ", "))."
        case .httpError(let code, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "HTTP error \(code)" : "HTTP \(code): \(trimmed.prefix(160))"
        case .rpcFailure(let msg):
            return "T3 RPC error: \(msg)"
        case .notConnected:
            return "Not connected to T3 server."
        case .missingModelSelection:
            return "No default model configured on the project or server."
        }
    }
}

/// Refuses HTTP redirects that leave the original origin (scheme, host, or port)
/// so credential-bearing requests can never leak an `Authorization` header or downgrade to HTTP.
private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url,
              let target = request.url,
              original.scheme?.lowercased() == target.scheme?.lowercased(),
              original.host?.lowercased() == target.host?.lowercased(),
              effectivePort(original) == effectivePort(target) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    private func effectivePort(_ url: URL) -> Int {
        if let port = url.port { return port }
        return url.scheme?.lowercased() == "https" ? 443 : 80
    }
}

public struct T3AuthClient: Sendable {
    public static let requiredScopes: [String] = ["orchestration:read", "orchestration:operate"]
    public static let requiredScopeSet: Set<String> = Set(requiredScopes)
    public static let requiredScopeString: String = requiredScopes.joined(separator: " ")

    private static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        return URLSession(configuration: config, delegate: SameOriginRedirectDelegate(), delegateQueue: nil)
    }()

    private let session: URLSession

    public init(session: URLSession? = nil) {
        self.session = session ?? Self.defaultSession
    }

    /// Returns `true` only for loopback addresses (`localhost`, `127.0.0.1`, `::1`),
    /// where plaintext HTTP/WS is allowed for Simulator and local automated tests.
    public static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return lower == "localhost" || lower == "127.0.0.1" || lower == "::1"
    }

    /// Enforces HTTPS for all non-loopback hosts; permits HTTP only for loopback.
    public static func validateTransportURL(_ url: URL) throws {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else {
            throw T3ClientError.invalidURL(url.absoluteString)
        }
        if scheme == "https" { return }
        if scheme == "http" && isLoopbackHost(host) { return }
        throw T3ClientError.insecureTransport(host)
    }

    /// Validates that granted permissions match Errand's exact least-privilege scope set.
    public static func validatePermissions(_ permissions: [String]) throws {
        let granted = Set(permissions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        let missing = requiredScopeSet.subtracting(granted).sorted()
        if !missing.isEmpty {
            throw T3ClientError.missingScopes(missing)
        }
        let extra = granted.subtracting(requiredScopeSet).sorted()
        if !extra.isEmpty {
            throw T3ClientError.excessiveScopes(extra)
        }
    }

    /// Parses a `t3 pair --tailscale` QR URL such as `https://host.ts.net/pair#token=ABCD1234`
    /// (or loopback `http://127.0.0.1:3773/pair#token=...` for local testing).
    public static func parsePairingURL(_ raw: String) throws -> ParsedPairingLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw T3ClientError.invalidPairingLink
        }

        // Token is normally in fragment `#token=...` (also accept `?token=...` fallback)
        var token: String?
        if let fragment = components.fragment, !fragment.isEmpty {
            var fragComponents = URLComponents()
            fragComponents.query = fragment
            token = fragComponents.queryItems?.first(where: { $0.name == "token" })?.value
        }
        if token == nil {
            token = components.queryItems?.first(where: { $0.name == "token" })?.value
        }
        guard let resolvedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resolvedToken.isEmpty else {
            throw T3ClientError.invalidPairingLink
        }

        var base = URLComponents()
        base.scheme = scheme
        base.host = host
        base.port = components.port
        guard let baseURL = base.url else {
            throw T3ClientError.invalidPairingLink
        }
        try validateTransportURL(baseURL)
        return ParsedPairingLink(baseURL: baseURL, token: resolvedToken)
    }

    public static func normalizeBaseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else {
            throw T3ClientError.invalidURL(raw)
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw T3ClientError.invalidURL(raw)
        }
        try validateTransportURL(url)
        return url
    }

    public func fetchEnvironment(baseURL: URL) async throws -> T3EnvironmentDescriptor {
        try Self.validateTransportURL(baseURL)
        let url = baseURL.appendingPathComponent(".well-known/t3/environment")
        let (data, _) = try await perform(URLRequest(url: url))
        let descriptor = try JSONDecoder().decode(T3EnvironmentDescriptor.self, from: data)
        if let version = descriptor.orchestrationProtocolVersion, version != 2 {
            throw T3ClientError.unsupportedProtocol(version)
        }
        return descriptor
    }

    public func exchangePairingToken(
        baseURL: URL,
        pairingToken: String,
        clientLabel: String = "Errand"
    ) async throws -> T3OAuthTokenResponse {
        try Self.validateTransportURL(baseURL)
        let url = baseURL.appendingPathComponent("oauth/token")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let fields: [(String, String)] = [
            ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
            ("subject_token", pairingToken.trimmingCharacters(in: .whitespacesAndNewlines)),
            ("subject_token_type", "urn:t3:params:oauth:token-type:environment-bootstrap"),
            ("requested_token_type", "urn:ietf:params:oauth:token-type:access_token"),
            ("scope", Self.requiredScopeString),
            ("client_label", clientLabel),
            ("client_device_type", "mobile"),
            ("client_os", "iOS"),
        ]
        let body = fields
            .map { "\(formEncode($0.0))=\(formEncode($0.1))" }
            .joined(separator: "&")
        request.httpBody = Data(body.utf8)

        let (data, _) = try await perform(request)
        let tokenResponse = try JSONDecoder().decode(T3OAuthTokenResponse.self, from: data)

        // Validate returned OAuth scope string before accepting the token
        let returnedScopes = (tokenResponse.scope ?? "")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        try Self.validatePermissions(returnedScopes)

        // Also confirm the server's session `permissions` field matches least privilege
        let session = try await fetchSession(baseURL: baseURL, bearerToken: tokenResponse.accessToken)
        guard session.authenticated else { throw T3ClientError.unauthorized }
        try Self.validatePermissions(session.effectivePermissions)

        return tokenResponse
    }

    public func fetchSession(baseURL: URL, bearerToken: String) async throws -> T3SessionState {
        try Self.validateTransportURL(baseURL)
        let url = baseURL.appendingPathComponent("api/auth/session")
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await perform(request)
        return try JSONDecoder().decode(T3SessionState.self, from: data)
    }

    public func fetchProjects(baseURL: URL, bearerToken: String) async throws -> [T3Project] {
        try Self.validateTransportURL(baseURL)
        let url = baseURL.appendingPathComponent("api/projects")
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await perform(request)
        let response = try JSONDecoder().decode(T3ProjectsResponse.self, from: data)
        return response.projects.filter(\.isActive)
    }

    public func mintWebSocketTicket(baseURL: URL, bearerToken: String) async throws -> T3WebSocketTicket {
        try Self.validateTransportURL(baseURL)
        let url = baseURL.appendingPathComponent("api/auth/websocket-ticket/rpc")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await perform(request)
        return try JSONDecoder().decode(T3WebSocketTicket.self, from: data)
    }

    public func fetchBoundedThread(
        baseURL: URL,
        bearerToken: String,
        threadId: String
    ) async throws -> T3ThreadBoundedResponse {
        try Self.validateTransportURL(baseURL)
        let encoded = threadId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? threadId
        guard let url = URL(string: "\(baseURL.absoluteString)/api/orchestration/threads/\(encoded)/bounded") else {
            throw T3ClientError.invalidURL(threadId)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue("2", forHTTPHeaderField: "x-t3-orchestration-protocol")
        let (data, _) = try await perform(request)
        return try JSONDecoder().decode(T3ThreadBoundedResponse.self, from: data)
    }

    // MARK: - Helpers

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw T3ClientError.httpError(statusCode: -1, body: "Non-HTTP response")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw T3ClientError.unauthorized
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw T3ClientError.httpError(statusCode: http.statusCode, body: body)
        }
        return (data, http)
    }

    private func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
