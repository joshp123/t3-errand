import Foundation

public struct TodoCallbackOutput: Codable, Equatable, Sendable {
    public enum State: String, Codable, Equatable, Sendable {
        case working
        case done
        case needsYou = "needs_you"
    }

    public let state: State
    public let label: String
    public let detail: String?

    public init(state: State, label: String, detail: String? = nil) {
        self.state = state
        self.label = label
        self.detail = detail
    }
}

public enum AgentRowState: Codable, Equatable, Sendable {
    case idle
    case manualDone
    case working(subtitle: String)
    case waiting(until: Date, detail: String?)
    case done(label: String, detail: String?)
    case needsYou(label: String, detail: String?)
    case failed(detail: String)

    public var isDone: Bool {
        switch self {
        case .done, .manualDone:
            return true
        case .idle, .working, .waiting, .needsYou, .failed:
            return false
        }
    }

    public var isWorking: Bool {
        if case .working = self { return true }
        return false
    }

    public var canPullToAgent: Bool {
        switch self {
        case .idle, .needsYou, .failed, .waiting:
            return true
        case .working, .done, .manualDone:
            return false
        }
    }
}

/// Persisted idempotency identifiers for an in-flight or unacknowledged dispatch.
/// Reusing the same `commandId` values lets T3 Code replay its command receipt
/// instead of creating a duplicate thread or duplicate agent run on retry.
public struct PendingDispatch: Codable, Equatable, Sendable {
    public let threadId: String
    public let environmentId: String
    public let projectId: String
    public let createCommandId: String?
    public let dispatchCommandId: String
    public let messageId: String
    public let promptText: String

    public init(
        threadId: String,
        environmentId: String,
        projectId: String,
        createCommandId: String?,
        dispatchCommandId: String,
        messageId: String,
        promptText: String
    ) {
        self.threadId = threadId
        self.environmentId = environmentId
        self.projectId = projectId
        self.createCommandId = createCommandId
        self.dispatchCommandId = dispatchCommandId
        self.messageId = messageId
        self.promptText = promptText
    }
}

public struct TodoItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var note: String
    public var createdAt: Date
    public var manualDone: Bool
    public var threadId: String?
    public var threadEnvironmentId: String?
    public var pendingDispatch: PendingDispatch?
    public var cachedState: AgentRowState

    public init(
        id: UUID = UUID(),
        title: String,
        note: String = "",
        createdAt: Date = Date(),
        manualDone: Bool = false,
        threadId: String? = nil,
        threadEnvironmentId: String? = nil,
        pendingDispatch: PendingDispatch? = nil,
        cachedState: AgentRowState = .idle
    ) {
        self.id = id
        self.title = title
        self.note = note
        self.createdAt = createdAt
        self.manualDone = manualDone
        self.threadId = threadId
        self.threadEnvironmentId = threadEnvironmentId
        self.pendingDispatch = pendingDispatch
        self.cachedState = cachedState
    }
}

public struct ChatMessage: Identifiable, Equatable, Sendable {
    public enum Role: String, Equatable, Sendable {
        case user
        case assistant
    }

    public let id: String
    public let role: Role
    public let text: String
    public let streaming: Bool
    public let updatedAt: Date?

    public init(id: String, role: Role, text: String, streaming: Bool = false, updatedAt: Date? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.streaming = streaming
        self.updatedAt = updatedAt
    }
}
