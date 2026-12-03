import Foundation

public struct T3ThreadStreamEvent: Sendable {
    public let kind: String
    public let sequence: Int?
    public let occurredAt: String?
    public let snapshot: T3ThreadProjection?
    public let eventType: String?
    public let eventPayload: JSONValue?

    public init(
        kind: String,
        sequence: Int? = nil,
        occurredAt: String? = nil,
        snapshot: T3ThreadProjection? = nil,
        eventType: String? = nil,
        eventPayload: JSONValue? = nil
    ) {
        self.kind = kind
        self.sequence = sequence
        self.occurredAt = occurredAt
        self.snapshot = snapshot
        self.eventType = eventType
        self.eventPayload = eventPayload
    }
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
    private var streamHandlers: [String: AsyncThrowingStream<T3ThreadStreamEvent, Error>.Continuation] = [:]
    private var disconnectHandler: (@Sendable () -> Void)?

    public init(
        baseURL: URL,
        bearerToken: String,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.bearerToken = bearerToken
        self.session = session
        self.authClient = T3AuthClient()
    }

    public func setDisconnectHandler(_ handler: (@Sendable () -> Void)?) {
        self.disconnectHandler = handler
    }

    public var isConnected: Bool {
        socket != nil && socket?.state == .running
    }

    /// Connects the WebSocket and verifies the upgrade handshake with a real ping/pong
    /// before returning, so callers never observe Connected on a dead socket.
    public func connect() async throws {
        try T3AuthClient.validateTransportURL(baseURL)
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

        // Verify the WebSocket HTTP 101 handshake actually succeeded before starting the loop
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                task.sendPing { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: ())
                    }
                }
            }
        } catch {
            disconnect()
            throw error
        }

        self.receiveTask = Task { [weak self] in
            await self?.runReceiveLoop(task: task)
        }
    }

    public func disconnect(error: Error? = nil) {
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil

        let err = error ?? T3ClientError.notConnected

        let unary = pendingUnary
        pendingUnary.removeAll()
        for (_, cont) in unary {
            cont.resume(throwing: err)
        }

        let streams = streamHandlers
        streamHandlers.removeAll()
        for (_, cont) in streams {
            cont.finish(throwing: error)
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
        runtimeMode: T3RuntimeMode,
        commandId: String = "cmd:\(UUID().uuidString.lowercased())"
    ) async throws {
        let command: [String: JSONValue] = [
            "type": .string("thread.create"),
            "commandId": .string(commandId),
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
        queueIfActive: Bool = false,
        commandId: String = "cmd:\(UUID().uuidString.lowercased())",
        messageId: String = "msg:\(UUID().uuidString.lowercased())"
    ) async throws {
        var command: [String: JSONValue] = [
            "type": .string("message.dispatch"),
            "commandId": .string(commandId),
            "threadId": .string(threadId),
            "messageId": .string(messageId),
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
        decision: String? = nil,
        commandId: String = "cmd:\(UUID().uuidString.lowercased())"
    ) async throws {
        var command: [String: JSONValue] = [
            "type": .string("runtime-request.respond"),
            "commandId": .string(commandId),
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

    public func settleThread(threadId: String, expectedLatestRunId: String? = nil) async throws {
        var command: [String: JSONValue] = [
            "type": .string("thread.settle"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
        ]
        if let expectedLatestRunId {
            command["expectedLatestRunId"] = .string(expectedLatestRunId)
        }
        _ = try await call(tag: "orchestration.dispatchCommand", payload: .object(command))
    }

    /// T3's guarded auto-settlement: server rejects if `settledOverride != null`,
    /// if the thread updated after `snapshotAt`, or if a queued run is pending.
    public func autoSettleThread(threadId: String, snapshotAt: String) async throws {
        let command: [String: JSONValue] = [
            "type": .string("thread.auto-settle"),
            "commandId": .string("cmd:\(UUID().uuidString.lowercased())"),
            "threadId": .string(threadId),
            "snapshotAt": .string(snapshotAt),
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

    public func subscribeThread(threadId: String) async throws -> (requestId: String, stream: AsyncThrowingStream<T3ThreadStreamEvent, Error>) {
        guard socket != nil else { throw T3ClientError.notConnected }
        let reqId = allocateId()

        let stream = AsyncThrowingStream<T3ThreadStreamEvent, Error> { continuation in
            self.streamHandlers[reqId] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.interruptStream(requestId: reqId) }
            }
        }

        let payload: JSONValue = .object([
            "threadId": .string(threadId),
            "acceptBoundedSnapshot": .bool(true),
        ])
        do {
            try await sendFrame(.object([
                "_tag": .string("Request"),
                "id": .string(reqId),
                "tag": .string("orchestration.subscribeThread"),
                "payload": payload,
                "headers": .array([]),
            ]))
        } catch {
            if let cont = streamHandlers.removeValue(forKey: reqId) {
                cont.finish(throwing: error)
            }
            throw error
        }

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
                    disconnect(error: error)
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
            let isSuccess = obj["exit"]?.objectValue?["_tag"]?.stringValue == "Success"
            if let cont = pendingUnary.removeValue(forKey: reqId) {
                if isSuccess {
                    cont.resume(returning: obj["exit"]?.objectValue?["value"] ?? .null)
                } else {
                    let raw = String(data: data, encoding: .utf8) ?? "RPC failure"
                    cont.resume(throwing: T3ClientError.rpcFailure(String(raw.prefix(240))))
                }
            } else if let streamCont = streamHandlers.removeValue(forKey: reqId) {
                if isSuccess {
                    streamCont.finish()
                } else {
                    let raw = String(data: data, encoding: .utf8) ?? "Stream failure"
                    streamCont.finish(throwing: T3ClientError.rpcFailure(String(raw.prefix(240))))
                }
            }

        case "Chunk":
            guard let reqId = obj["requestId"]?.stringValue else { return }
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
            return T3ThreadStreamEvent(
                kind: kind,
                sequence: obj["snapshotSequence"]?.intValue,
                snapshot: projection,
                eventType: nil,
                eventPayload: nil
            )

        case "event":
            guard let eventObj = obj["event"]?.objectValue,
                  let eventType = eventObj["type"]?.stringValue else {
                return nil
            }
            return T3ThreadStreamEvent(
                kind: kind,
                sequence: obj["sequence"]?.intValue,
                occurredAt: eventObj["occurredAt"]?.stringValue,
                snapshot: nil,
                eventType: eventType,
                eventPayload: eventObj["payload"]
            )

        default:
            return T3ThreadStreamEvent(kind: kind)
        }
    }
}
