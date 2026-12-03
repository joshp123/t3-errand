import Foundation

public struct T3ThreadStreamEvent: Sendable {
    public let kind: String
    public let snapshot: T3ThreadProjection?
    public let eventType: String?
    public let eventPayload: JSONValue?
}

public actor T3RPCClient {
    private let baseURL: URL
    private let bearerToken: String
    private let authClient: T3AuthClient
    private let session: URLSession

    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var nextRequestId: Int = 1
    private var pendingUnary: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private var streamHandlers: [String: AsyncStream<T3ThreadStreamEvent>.Continuation] = [:]
    private var disconnectHandler: (@Sendable () -> Void)?

    public init(
        baseURL: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.bearerToken = bearerToken
        self.session = session
        self.authClient = T3AuthClient(session: session)
    }

    public func setDisconnectHandler(_ handler: (@Sendable () -> Void)?) {
        self.disconnectHandler = handler
    }

    public var isConnected: Bool {
        socket != nil && socket?.state == .running
    }

    public func connect() async throws {
        disconnect()
        let ticket = try await authClient.mintWebSocketTicket(baseURL: baseURL, bearerToken: bearerToken)
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw T3ClientError.invalidURL(baseURL.absoluteString)
        }
        components.scheme = (components.scheme?.lowercased() == "https") ? "wss" : "ws"
        components.path = "/ws"
        components.queryItems = [
            URLQueryItem(name: "wsTicket", value: ticket.ticket),
            URLQueryItem(name: "orchestrationProtocol", value: "2"),
            URLQueryItem(name: "clientSurface", value: "mobile"),
            URLQueryItem(name: "clientDeviceType", value: "phone"),
            URLQueryItem(name: "clientOs", value: "iOS"),
        ]
        guard let wsURL = components.url else {
            throw T3ClientError.invalidURL(baseURL.absoluteString)
        }

        let task = session.webSocketTask(with: wsURL)
        task.maximumMessageSize = 16 * 1024 * 1024
        self.socket = task
        task.resume()

        // Wait briefly for the handshake by starting the receive loop
        self.receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task)
        }
    }

    public func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil

        let unary = pendingUnary
        pendingUnary.removeAll()
        for (_, cont) in unary {
            cont.resume(throwing: T3ClientError.notConnected)
        }

        let streams = streamHandlers
        streamHandlers.removeAll()
        for (_, cont) in streams {
            cont.finish()
        }
    }

    // MARK: - Typed RPC Methods

    public func getServerConfig() async throws -> T3ServerConfig {
        let value = try await call(tag: "server.getConfig", payload: .object([:]))
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T3ServerConfig.self, from: data)
    }

    public func createThread(
        threadId: String,
        projectId: String,
        title: String,
        modelSelection: T3ModelSelection,
        runtimeMode: T3RuntimeMode
    ) async throws {
        let command: [String: JSONValue] = [
            "type": .string("thread.create"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
            "projectId": .string(projectId),
            "title": .string(title),
            "createdBy": .string("user"),
            "creationSource": .string("mobile"),
            "modelSelection": .object(modelSelection.toWireObject()),
            "runtimeMode": .string(runtimeMode.rawValue),
            "interactionMode": .string("default"),
            "branch": .null,
            "worktreePath": .null,
        ]
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    public func dispatchMessage(
        threadId: String,
        text: String,
        outputSchema: [String: JSONValue]? = PromptTemplate.outputSchema,
        queueIfActive: Bool = false
    ) async throws {
        var command: [String: JSONValue] = [
            "type": .string("message.dispatch"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
            "messageId": .string("msg:\(UUID().uuidString.lowercased())"),
            "createdBy": .string("user"),
            "creationSource": .string("mobile"),
            "text": .string(text),
            "attachments": .array([]),
            "dispatchMode": .object([
                "type": .string(queueIfActive ? "queue_after_active" : "start_immediately"),
            ]),
        ]
        if let outputSchema {
            command["outputSchema"] = .object(outputSchema)
        }
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    public func respondRuntimeRequest(
        threadId: String,
        requestId: String,
        answers: [String: String]? = nil,
        decision: String? = nil
    ) async throws {
        var command: [String: JSONValue] = [
            "type": .string("runtime-request.respond"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
            "requestId": .string(requestId),
        ]
        if let answers {
            var encodedAnswers: [String: JSONValue] = [:]
            for (k, v) in answers { encodedAnswers[k] = .string(v) }
            command["answers"] = .object(encodedAnswers)
        }
        if let decision {
            command["decision"] = .string(decision)
        }
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    public func stopThread(threadId: String) async throws {
        let command: [String: JSONValue] = [
            "type": .string("thread.stop"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
        ]
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    public func settleThread(threadId: String) async throws {
        let command: [String: JSONValue] = [
            "type": .string("thread.settle"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
        ]
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    public func unsettleThread(threadId: String) async throws {
        let command: [String: JSONValue] = [
            "type": .string("thread.unsettle"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
            "reason": .string("user"),
        ]
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    public func deleteThread(threadId: String) async throws {
        let command: [String: JSONValue] = [
            "type": .string("thread.delete"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
        ]
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    public func subscribeThread(threadId: String) async throws -> (requestId: String, stream: AsyncStream<T3ThreadStreamEvent>) {
        guard socket != nil else { throw T3ClientError.notConnected }
        let reqId = allocateId()

        let stream = AsyncStream<T3ThreadStreamEvent> { continuation in
            self.streamHandlers[reqId] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.interruptStream(requestId: reqId) }
            }
        }

        let payload: JSONValue = .object([
            "threadId": .string(threadId),
            "acceptBoundedSnapshot": .bool(true),
        ])
        try await sendFrame(.object([
            "_tag": .string("Request"),
            "id": .string(reqId),
            "tag": .string("orchestration.subscribeThread"),
            "payload": payload,
            "headers": .array([]),
        ]))

        return (reqId, stream)
    }

    public func interruptStream(requestId: String) async {
        guard streamHandlers.removeValue(forKey: requestId) != nil else { return }
        try? await sendFrame(.object([
            "_tag": .string("Interrupt"),
            "requestId": .string(requestId),
            "interruptors": .array([]),
        ]))
    }

    // MARK: - Low-level Effect RPC Framing

    private func call(tag: String, payload: JSONValue) async throws -> JSONValue {
        guard socket != nil else { throw T3ClientError.notConnected }
        let reqId = allocateId()
        return try await withCheckedThrowingContinuation { continuation in
            pendingUnary[reqId] = continuation
            Task {
                do {
                    try await sendFrame(.object([
                        "_tag": .string("Request"),
                        "id": .string(reqId),
                        "tag": .string(tag),
                        "payload": payload,
                        "headers": .array([]),
                    ]))
                } catch {
                    if let pending = self.pendingUnary.removeValue(forKey: reqId) {
                        pending.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func allocateId() -> String {
        let id = String(nextRequestId)
        nextRequestId += 1
        return id
    }

    private func sendFrame(_ frame: JSONValue) async throws {
        guard let socket else { throw T3ClientError.notConnected }
        let data = try JSONEncoder().encode(frame)
        guard let text = String(data: data, encoding: .utf8) else {
            throw T3ClientError.rpcFailure("UTF-8 encoding failed")
        }
        try await socket.send(.string(text))
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let raw):
                    data = raw
                @unknown default:
                    continue
                }
                await handleIncomingFrame(data)
            } catch {
                if socket === task {
                    let onDisconnect = disconnectHandler
                    disconnect()
                    onDisconnect?()
                }
                return
            }
        }
    }

    private func handleIncomingFrame(_ data: Data) async {
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = decoded.objectValue,
              let tag = obj["_tag"]?.stringValue else {
            return
        }

        switch tag {
        case "Ping":
            try? await sendFrame(.object(["_tag": .string("Pong")]))

        case "Exit":
            guard let reqId = obj["requestId"]?.stringValue else { return }
            if let cont = pendingUnary.removeValue(forKey: reqId) {
                if let exitObj = obj["exit"]?.objectValue,
                   exitObj["_tag"]?.stringValue == "Success" {
                    cont.resume(returning: exitObj["value"] ?? .null)
                } else {
                    let raw = String(data: data, encoding: .utf8) ?? "RPC failure"
                    cont.resume(throwing: T3ClientError.rpcFailure(String(raw.prefix(240))))
                }
            } else if let streamCont = streamHandlers.removeValue(forKey: reqId) {
                streamCont.finish()
            }

        case "Chunk":
            guard let reqId = obj["requestId"]?.stringValue else { return }
            // Always Ack immediately for Effect RPC stream backpressure
            try? await sendFrame(.object([
                "_tag": .string("Ack"),
                "requestId": .string(reqId),
            ]))
            guard let streamCont = streamHandlers[reqId],
                  let values = obj["values"]?.arrayValue else {
                return
            }
            for item in values {
                if let parsed = Self.parseStreamEvent(item) {
                    streamCont.yield(parsed)
                }
            }

        default:
            break
        }
    }

    private static func parseStreamEvent(_ value: JSONValue) -> T3ThreadStreamEvent? {
        guard let obj = value.objectValue,
              let kind = obj["kind"]?.stringValue else {
            return nil
        }
        switch kind {
        case "snapshot":
            guard let projVal = obj["projection"],
                  let data = try? JSONEncoder().encode(projVal),
                  let projection = try? JSONDecoder().decode(T3ThreadProjection.self, from: data) else {
                return nil
            }
            return T3ThreadStreamEvent(kind: kind, snapshot: projection, eventType: nil, eventPayload: nil)

        case "event":
            guard let eventObj = obj["event"]?.objectValue,
                  let eventType = eventObj["type"]?.stringValue else {
                return nil
            }
            return T3ThreadStreamEvent(
                kind: kind,
                snapshot: nil,
                eventType: eventType,
                eventPayload: eventObj["payload"]
            )

        default:
            return T3ThreadStreamEvent(kind: kind, snapshot: nil, eventType: nil, eventPayload: nil)
        }
    }
}
