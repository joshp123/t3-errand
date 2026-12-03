import Foundation

// MARK: - Generic JSONValue for dynamic payloads & schemas

public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }
}

// MARK: - Date parsing helper

public enum T3DateParser {
    public static func parse(_ isoString: String?) -> Date? {
        guard let isoString, !isoString.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: isoString) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: isoString)
    }
}

// MARK: - Auth & Discovery

public struct T3EnvironmentDescriptor: Codable, Equatable, Sendable {
    public let environmentId: String
    public let label: String
    public let serverVersion: String
    public let orchestrationProtocolVersion: Int?
}

public struct T3OAuthTokenResponse: Codable, Equatable, Sendable {
    public let accessToken: String
    public let tokenType: String
    public let expiresIn: Int
    public let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case scope
    }
}

public struct T3SessionState: Codable, Equatable, Sendable {
    public let authenticated: Bool
    public let sessionId: String?
    public let scopes: [String]?
    public let permissions: [String]?
    public let expiresAt: String?

    public var effectivePermissions: [String] {
        permissions ?? scopes ?? []
    }
}

public struct T3WebSocketTicket: Codable, Equatable, Sendable {
    public let ticket: String
    public let expiresAt: String
}

// MARK: - Projects & Model Selection

public struct T3ModelSelection: Codable, Equatable, Sendable {
    public let instanceId: String?
    public let provider: String?
    public let model: String
    public let options: JSONValue?

    public init(instanceId: String?, provider: String? = nil, model: String, options: JSONValue? = nil) {
        self.instanceId = instanceId
        self.provider = provider
        self.model = model
        self.options = options
    }

    /// Canonical wire form accepted by `thread.create` (`instanceId`, `model`, optional `options`).
    public func toWireObject() -> [String: JSONValue] {
        var obj: [String: JSONValue] = ["model": .string(model)]
        if let resolvedInstance = instanceId ?? provider {
            obj["instanceId"] = .string(resolvedInstance)
        }
        if let options, options != .null {
            obj["options"] = options
        }
        return obj
    }
}

public struct T3Project: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let workspaceRoot: String?
    public let defaultModelSelection: T3ModelSelection?
    public let pinnedAt: String?
    public let archivedAt: String?
    public let deletedAt: String?

    public var isActive: Bool {
        archivedAt == nil && deletedAt == nil
    }
}

public struct T3ProjectsResponse: Codable, Equatable, Sendable {
    public let projects: [T3Project]
}

public struct T3ServerConfig: Codable, Equatable, Sendable {
    public struct Settings: Codable, Equatable, Sendable {
        public let defaultModelSelection: T3ModelSelection?
    }

    public struct Provider: Codable, Equatable, Sendable {
        public let id: String?
        public let instanceId: String?
        public let provider: String?
        public let enabled: Bool?
        public let models: [Model]?

        public struct Model: Codable, Equatable, Sendable {
            public let slug: String?
            public let id: String?
        }
    }

    public let settings: Settings?
    public let providers: [Provider]?

    public var fallbackModelSelection: T3ModelSelection? {
        if let def = settings?.defaultModelSelection {
            return def
        }
        if let firstProvider = providers?.first(where: { ($0.enabled ?? true) && !($0.models ?? []).isEmpty }),
           let firstModel = firstProvider.models?.first,
           let modelId = firstModel.slug ?? firstModel.id {
            return T3ModelSelection(
                instanceId: firstProvider.instanceId ?? firstProvider.id ?? firstProvider.provider,
                model: modelId
            )
        }
        return nil
    }
}

// MARK: - Thread Projection (Bounded / SubscribeThread)

public struct T3ThreadBoundedResponse: Codable, Equatable, Sendable {
    public let snapshotSequence: Int
    public let projection: T3ThreadProjection
}

public struct T3ThreadProjection: Codable, Equatable, Sendable {
    public var thread: T3Thread
    public var runs: [T3Run]
    public var subagents: [T3Subagent]
    public var providerThreads: [T3ProviderThread]
    public var runtimeRequests: [T3RuntimeRequest]
    public var turnItems: [T3TurnItem]

    public init(
        thread: T3Thread,
        runs: [T3Run] = [],
        subagents: [T3Subagent] = [],
        providerThreads: [T3ProviderThread] = [],
        runtimeRequests: [T3RuntimeRequest] = [],
        turnItems: [T3TurnItem] = []
    ) {
        self.thread = thread
        self.runs = runs
        self.subagents = subagents
        self.providerThreads = providerThreads
        self.runtimeRequests = runtimeRequests
        self.turnItems = turnItems
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.thread = try c.decode(T3Thread.self, forKey: .thread)
        self.runs = try c.decodeIfPresent([T3Run].self, forKey: .runs) ?? []
        self.subagents = try c.decodeIfPresent([T3Subagent].self, forKey: .subagents) ?? []
        self.providerThreads = try c.decodeIfPresent([T3ProviderThread].self, forKey: .providerThreads) ?? []
        self.runtimeRequests = try c.decodeIfPresent([T3RuntimeRequest].self, forKey: .runtimeRequests) ?? []
        // Prefer turnItems; fall back to visibleTurnItems' unwrapped item when bounded snapshot omits turnItems
        let rawTurnItems = try c.decodeIfPresent([T3TurnItem].self, forKey: .turnItems) ?? []
        let visibleWrappers = try c.decodeIfPresent([T3VisibleTurnItemWrapper].self, forKey: .visibleTurnItems) ?? []
        if !rawTurnItems.isEmpty {
            self.turnItems = rawTurnItems
        } else {
            self.turnItems = visibleWrappers.map(\.item)
        }
    }

    enum CodingKeys: String, CodingKey {
        case thread, runs, subagents, providerThreads, runtimeRequests, turnItems, visibleTurnItems
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(thread, forKey: .thread)
        try c.encode(runs, forKey: .runs)
        try c.encode(subagents, forKey: .subagents)
        try c.encode(providerThreads, forKey: .providerThreads)
        try c.encode(runtimeRequests, forKey: .runtimeRequests)
        try c.encode(turnItems, forKey: .turnItems)
    }
}

public struct T3VisibleTurnItemWrapper: Codable, Equatable, Sendable {
    public let item: T3TurnItem
}

public struct T3Thread: Codable, Equatable, Sendable {
    public let id: String
    public let projectId: String
    public var title: String
    public var activeProviderThreadId: String?
    public var settledOverride: String?
    public var settledAt: String?
    public var unsettledAt: String?
    public var snoozedUntil: String?
    public var snoozedAt: String?
    public var archivedAt: String?
    public var updatedAt: String?

    public init(
        id: String,
        projectId: String,
        title: String,
        activeProviderThreadId: String? = nil,
        settledOverride: String? = nil,
        settledAt: String? = nil,
        unsettledAt: String? = nil,
        snoozedUntil: String? = nil,
        snoozedAt: String? = nil,
        archivedAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.title = title
        self.activeProviderThreadId = activeProviderThreadId
        self.settledOverride = settledOverride
        self.settledAt = settledAt
        self.unsettledAt = unsettledAt
        self.snoozedUntil = snoozedUntil
        self.snoozedAt = snoozedAt
        self.archivedAt = archivedAt
        self.updatedAt = updatedAt
    }

    public var isSettled: Bool {
        if settledOverride == "active" { return false }
        return settledOverride == "settled" || settledAt != nil
    }
}

public struct T3RunOutput: Codable, Equatable, Sendable {
    public let value: JSONValue
    public let submittedAt: String?

    public init(value: JSONValue, submittedAt: String? = nil) {
        self.value = value
        self.submittedAt = submittedAt
    }

    public func decodedCallbackOutput() -> TodoCallbackOutput? {
        guard case .object(let dict) = value,
              let stateRaw = dict["state"]?.stringValue,
              let state = TodoCallbackOutput.State(rawValue: stateRaw),
              let label = dict["label"]?.stringValue else {
            return nil
        }
        let detail = dict["detail"]?.stringValue
        return TodoCallbackOutput(state: state, label: label, detail: detail)
    }
}

public struct T3Run: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let ordinal: Int
    public var status: String
    public var output: T3RunOutput?
    public var requestedAt: String?
    public var completedAt: String?

    public init(
        id: String,
        ordinal: Int,
        status: String,
        output: T3RunOutput? = nil,
        requestedAt: String? = nil,
        completedAt: String? = nil
    ) {
        self.id = id
        self.ordinal = ordinal
        self.status = status
        self.output = output
        self.requestedAt = requestedAt
        self.completedAt = completedAt
    }

    public static let activeStatuses: Set<String> = [
        "queued", "preparing", "starting", "running", "waiting",
    ]

    public var isActive: Bool {
        Self.activeStatuses.contains(status)
    }
}

public struct T3Subagent: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var status: String
    public var title: String?
    public var progress: String?

    public init(id: String, status: String, title: String? = nil, progress: String? = nil) {
        self.id = id
        self.status = status
        self.title = title
        self.progress = progress
    }

    public static let activeStatuses: Set<String> = ["pending", "running", "waiting"]

    public var isActive: Bool {
        Self.activeStatuses.contains(status)
    }
}

public struct T3PendingBackgroundTask: Codable, Equatable, Sendable {
    public let taskId: String
    public let description: String?
    public let kind: String?

    public init(taskId: String, description: String? = nil, kind: String? = nil) {
        self.taskId = taskId
        self.description = description
        self.kind = kind
    }
}

public struct T3ProviderThread: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var pendingBackgroundTasks: [T3PendingBackgroundTask]?

    public init(id: String, pendingBackgroundTasks: [T3PendingBackgroundTask]? = nil) {
        self.id = id
        self.pendingBackgroundTasks = pendingBackgroundTasks
    }
}

public struct T3RuntimeRequest: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let kind: String
    public var status: String
    public let createdAt: String?

    public init(id: String, kind: String, status: String, createdAt: String? = nil) {
        self.id = id
        self.kind = kind
        self.status = status
        self.createdAt = createdAt
    }

    public var isPending: Bool {
        status == "pending"
    }
}

public struct T3ApprovalOption: Codable, Equatable, Identifiable, Sendable {
    public let decision: String
    public let label: String
    public let warning: String?

    public var id: String { decision }

    public init(decision: String, label: String, warning: String? = nil) {
        self.decision = decision
        self.label = label
        self.warning = warning
    }
}

public struct T3UserInputQuestion: Codable, Equatable, Identifiable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public let label: String
        public let description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public let id: String
    public let header: String?
    public let question: String
    public let options: [Option]?

    public init(id: String, header: String? = nil, question: String, options: [Option]? = nil) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
    }
}

public struct T3TurnItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let type: String
    public let runId: String?
    public let status: String?
    public let text: String?
    public let title: String?
    public let streaming: Bool?
    public let requestId: String?
    public let requestKind: String?
    public let prompt: String?
    public let reason: String?
    public let appName: String?
    public let options: [T3ApprovalOption]?
    public let questions: [T3UserInputQuestion]?
    public let message: String?
    public let detail: String?
    public let updatedAt: String?
    public let createdAt: String?

    public init(
        id: String,
        type: String,
        runId: String? = nil,
        status: String? = nil,
        text: String? = nil,
        title: String? = nil,
        streaming: Bool? = nil,
        requestId: String? = nil,
        requestKind: String? = nil,
        prompt: String? = nil,
        reason: String? = nil,
        appName: String? = nil,
        options: [T3ApprovalOption]? = nil,
        questions: [T3UserInputQuestion]? = nil,
        message: String? = nil,
        detail: String? = nil,
        updatedAt: String? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.type = type
        self.runId = runId
        self.status = status
        self.text = text
        self.title = title
        self.streaming = streaming
        self.requestId = requestId
        self.requestKind = requestKind
        self.prompt = prompt
        self.reason = reason
        self.appName = appName
        self.options = options
        self.questions = questions
        self.message = message
        self.detail = detail
        self.updatedAt = updatedAt
        self.createdAt = createdAt
    }
}
