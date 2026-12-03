import Foundation

public struct PendingRequestPresentation: Equatable, Sendable {
    public let requestId: String
    public let kind: String
    public let isApproval: Bool
    public let summary: String
    public let prompt: String?
    public let reason: String?
    public let appName: String?
    public let approvalOptions: [T3ApprovalOption]
    public let questions: [T3UserInputQuestion]

    /// True only when the phone can safely show the user what they are authorising
    /// and the server's offered decisions. Otherwise Errand directs the user to T3 Code.
    public var canApproveInApp: Bool {
        guard isApproval else { return true }
        let hasOperationDetails = !(prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(reason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasOperationDetails && !approvalOptions.isEmpty
    }

    public init(
        requestId: String,
        kind: String,
        isApproval: Bool,
        summary: String,
        prompt: String? = nil,
        reason: String? = nil,
        appName: String? = nil,
        approvalOptions: [T3ApprovalOption] = [],
        questions: [T3UserInputQuestion] = []
    ) {
        self.requestId = requestId
        self.kind = kind
        self.isApproval = isApproval
        self.summary = summary
        self.prompt = prompt
        self.reason = reason
        self.appName = appName
        self.approvalOptions = approvalOptions
        self.questions = questions
    }
}

public enum ThreadStateReducer {
    private static let backgroundTurnItemTypes: Set<String> = [
        "command_execution",
        "dynamic_tool",
        "subagent",
    ]

    private static let activeItemStatuses: Set<String> = [
        "pending",
        "running",
        "waiting",
    ]

    private static let failedRunStatuses: Set<String> = [
        "failed",
        "interrupted",
        "cancelled",
    ]

    /// Applies an incremental `orchestration.subscribeThread` event to the local projection.
    public static func apply(event: T3ThreadStreamEvent, to current: T3ThreadProjection?) -> T3ThreadProjection? {
        if event.kind == "snapshot", let snapshot = event.snapshot {
            return snapshot
        }
        guard var projection = current,
              event.kind == "event",
              let type = event.eventType else {
            return current
        }

        // Mirror T3 server's applyToProjection: every domain event advances thread.updatedAt
        if let occurredAt = event.occurredAt {
            projection.thread.updatedAt = occurredAt
        }

        guard let payload = event.eventPayload else {
            return projection
        }

        switch type {
        case "thread.settled", "thread.unsettled", "thread.snoozed", "thread.unsnoozed", "thread.metadata-updated":
            if let updatedThread: T3Thread = decode(payload) {
                projection.thread = updatedThread
            }

        case "run.created", "run.updated":
            if var run: T3Run = decode(payload) {
                if run.output == nil,
                   let existing = projection.runs.first(where: { $0.id == run.id }) {
                    run.output = existing.output
                }
                upsert(&projection.runs, item: run)
            }

        case "run.output-submitted":
            if let obj = payload.objectValue,
               let runId = obj["runId"]?.stringValue,
               let outputVal = obj["output"],
               let output: T3RunOutput = decode(outputVal) {
                if let idx = projection.runs.firstIndex(where: { $0.id == runId }) {
                    projection.runs[idx].output = output
                }
            }

        case "subagent.updated":
            if let subagent: T3Subagent = decode(payload) {
                upsert(&projection.subagents, item: subagent)
            }

        case "provider-thread.updated":
            if let providerThread: T3ProviderThread = decode(payload) {
                upsert(&projection.providerThreads, item: providerThread)
            }

        case "runtime-request.updated":
            if let req: T3RuntimeRequest = decode(payload) {
                upsert(&projection.runtimeRequests, item: req)
            }

        case "turn-item.updated":
            if let item: T3TurnItem = decode(payload) {
                upsert(&projection.turnItems, item: item)
            }

        default:
            break
        }

        return projection
    }

    /// Derives the UI row state from T3's thread projection.
    ///
    /// Precedence (grounded in T3's own in-tray & background work model):
    /// 1. Pending user input / approval (`runtimeRequests` with `status == "pending"`).
    /// 2. Thread-level working state: active run OR active subagent OR pending background tasks/turn items.
    /// 3. Settled thread (`thread.isSettled`) → `.done`, taking words from the most recent run with output.
    /// 4. Snoozed thread (`thread.snoozedUntil` in the future) → muted `.waiting(until:detail:)`.
    /// 5. Latest run failed / interrupted / cancelled → `.failed`.
    /// 6. Most recent run that has a `t3_submit_output` payload — honouring an explicit T3 Reopen (`settledOverride == "active"`).
    /// 7. Unsettled completed run with no output → `.needsYou` with last assistant line.
    public static func reduce(projection: T3ThreadProjection, now: Date = Date()) -> AgentRowState {
        let sortedRuns = projection.runs.sorted { $0.ordinal < $1.ordinal }
        let latestRun = sortedRuns.last
        let latestRunWithOutput = sortedRuns.reversed().first { $0.output?.decodedCallbackOutput() != nil }
        let latestOutput = latestRunWithOutput?.output?.decodedCallbackOutput()

        // 1. Pending runtime request (question or approval) always surfaces as Needs you
        if let pending = pendingRequest(from: projection) {
            return .needsYou(label: "Needs you", detail: pending.summary)
        }

        // 2. Thread-level working state (matches T3 server's active run + subagents + pending background work)
        if isThreadWorking(projection: projection, sortedRuns: sortedRuns) {
            let subtitle = workingSubtitle(projection: projection, latestOutput: latestOutput)
            return .working(subtitle: subtitle)
        }

        // 3. Settled thread → Done
        if projection.thread.isSettled {
            let label = (latestOutput?.state == .done ? latestOutput?.label : nil) ?? "Done"
            let detail = nonEmpty(latestOutput?.detail) ?? firstLineOfLastAssistantMessage(in: projection)
            return .done(label: label, detail: detail)
        }

        // 4. Snoozed thread → muted Waiting with wake date
        if let snoozedUntil = T3DateParser.parse(projection.thread.snoozedUntil), snoozedUntil > now {
            let detail = nonEmpty(latestOutput?.detail) ?? nonEmpty(latestOutput?.label)
            return .waiting(until: snoozedUntil, detail: detail)
        }

        // 5. Failed / interrupted / cancelled latest run
        if let latestRun, failedRunStatuses.contains(latestRun.status) {
            let detail = latestFailureMessage(in: projection)
                ?? (latestRun.status == "failed" ? "Run failed" : "Stopped")
            return .failed(detail: detail)
        }

        // 6. Most recent run that has a callback output (survives wake-up runs without outputSchema)
        if let output = latestOutput {
            switch output.state {
            case .done:
                // Honour an explicit Reopen (`settledOverride == "active"`): a historical Done
                // submitted before (or without) a new post-reopen run must stay open, not Done.
                if projection.thread.settledOverride == "active" {
                    let unsettledAt = T3DateParser.parse(projection.thread.unsettledAt)
                    let outputAt = T3DateParser.parse(latestRunWithOutput?.output?.submittedAt)
                    let isFreshAfterReopen: Bool
                    if let unsettledAt, let outputAt {
                        isFreshAfterReopen = outputAt > unsettledAt
                    } else {
                        isFreshAfterReopen = false
                    }
                    if !isFreshAfterReopen {
                        let detail = nonEmpty(output.detail) ?? firstLineOfLastAssistantMessage(in: projection)
                        return .needsYou(label: "Reopened", detail: detail)
                    }
                }
                return .done(label: output.label, detail: nonEmpty(output.detail))

            case .needsYou:
                return .needsYou(label: output.label, detail: nonEmpty(output.detail))

            case .working:
                let fallback = firstLineOfLastAssistantMessage(in: projection) ?? nonEmpty(output.detail)
                return .needsYou(label: "Needs you", detail: fallback)
            }
        }

        // 7. Completed run with no callback output at all
        if latestRun?.status == "completed" {
            return .needsYou(label: "Needs you", detail: firstLineOfLastAssistantMessage(in: projection))
        }

        return .idle
    }

    public static func isThreadWorking(projection: T3ThreadProjection, sortedRuns: [T3Run]? = nil) -> Bool {
        let runs = sortedRuns ?? projection.runs.sorted { $0.ordinal < $1.ordinal }

        if runs.contains(where: \.isActive) {
            return true
        }
        if projection.subagents.contains(where: \.isActive) {
            return true
        }

        let relevantProviderThreads: [T3ProviderThread]
        if let activeId = projection.thread.activeProviderThreadId {
            relevantProviderThreads = projection.providerThreads.filter { $0.id == activeId }
        } else {
            relevantProviderThreads = projection.providerThreads
        }
        if relevantProviderThreads.contains(where: { !($0.pendingBackgroundTasks ?? []).isEmpty }) {
            return true
        }

        let rolledBackIds = Set(runs.filter { $0.status == "rolled_back" }.map(\.id))
        let hasActiveBackgroundItem = projection.turnItems.contains { item in
            guard backgroundTurnItemTypes.contains(item.type),
                  let status = item.status,
                  activeItemStatuses.contains(status) else {
                return false
            }
            if let runId = item.runId, rolledBackIds.contains(runId) {
                return false
            }
            return true
        }
        return hasActiveBackgroundItem
    }

    public static func pendingRequest(from projection: T3ThreadProjection) -> PendingRequestPresentation? {
        guard let req = projection.runtimeRequests.last(where: \.isPending) else {
            return nil
        }
        let matchingItem = projection.turnItems.last { $0.requestId == req.id }
        let questions = matchingItem?.questions ?? []
        let isApproval = req.kind != "user_input"
        let prompt = nonEmpty(matchingItem?.prompt) ?? nonEmpty(matchingItem?.title)
        let reason = nonEmpty(matchingItem?.reason)
        let appName = nonEmpty(matchingItem?.appName)
        let options = matchingItem?.options ?? []

        let summary: String
        if let firstQ = questions.first {
            summary = nonEmpty(firstQ.header) ?? firstLine(firstQ.question) ?? "Input needed"
        } else if let promptLine = firstLine(prompt) {
            summary = promptLine
        } else if let reasonLine = firstLine(reason) {
            summary = reasonLine
        } else if isApproval {
            summary = "Approve in T3"
        } else {
            summary = "Input needed"
        }

        return PendingRequestPresentation(
            requestId: req.id,
            kind: matchingItem?.requestKind ?? req.kind,
            isApproval: isApproval,
            summary: summary,
            prompt: prompt,
            reason: reason,
            appName: appName,
            approvalOptions: options,
            questions: questions
        )
    }

    public static func chatMessages(from projection: T3ThreadProjection) -> [ChatMessage] {
        var result: [ChatMessage] = []
        for item in projection.turnItems {
            guard item.type == "user_message" || item.type == "assistant_message" else { continue }
            guard let rawText = item.text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawText.isEmpty else {
                continue
            }
            let role: ChatMessage.Role = (item.type == "user_message") ? .user : .assistant
            let displayText = (role == .user) ? stripCallbackFooter(from: rawText) : rawText
            result.append(ChatMessage(
                id: item.id,
                role: role,
                text: displayText,
                streaming: item.streaming ?? false,
                updatedAt: T3DateParser.parse(item.updatedAt ?? item.createdAt)
            ))
        }
        return result
    }

    // MARK: - Private Helpers

    private static func workingSubtitle(projection: T3ThreadProjection, latestOutput: TodoCallbackOutput?) -> String {
        if let output = latestOutput, output.state == .working {
            return joinLabelAndDetail(output.label, output.detail)
        }
        if let activeSub = projection.subagents.last(where: \.isActive) {
            if let progress = nonEmpty(activeSub.progress) { return progress }
            if let title = nonEmpty(activeSub.title) { return title }
        }
        if let activeTool = projection.turnItems.last(where: { item in
            guard let st = item.status, activeItemStatuses.contains(st) else { return false }
            return item.type != "assistant_message" && item.type != "user_message" && nonEmpty(item.title) != nil
        }), let title = nonEmpty(activeTool.title) {
            return title
        }
        if let output = latestOutput {
            return joinLabelAndDetail(output.label, output.detail)
        }
        return "Working…"
    }

    private static func joinLabelAndDetail(_ label: String, _ detail: String?) -> String {
        if let detail = nonEmpty(detail) {
            return "\(label) · \(detail)"
        }
        return label
    }

    private static func firstLineOfLastAssistantMessage(in projection: T3ThreadProjection) -> String? {
        guard let lastMsg = projection.turnItems.last(where: {
            $0.type == "assistant_message" && nonEmpty($0.text) != nil
        }), let text = lastMsg.text else {
            return nil
        }
        return firstLine(text)
    }

    private static func latestFailureMessage(in projection: T3ThreadProjection) -> String? {
        guard let item = projection.turnItems.last(where: {
            $0.type == "provider_failure" || $0.status == "failed"
        }) else {
            return nil
        }
        return firstLine(item.message ?? item.detail ?? item.text)
    }

    private static func stripCallbackFooter(from text: String) -> String {
        if let range = text.range(of: "\n\n[Errand status updates]") {
            return String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private static func firstLine(_ text: String?) -> String? {
        guard let text else { return nil }
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "**", with: "")
            if !trimmed.isEmpty {
                return trimmed.count > 88 ? String(trimmed.prefix(87)) + "…" : trimmed
            }
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func upsert<T: Identifiable>(_ array: inout [T], item: T) {
        if let idx = array.firstIndex(where: { $0.id == item.id }) {
            array[idx] = item
        } else {
            array.append(item)
        }
    }

    private static func decode<T: Decodable>(_ value: JSONValue) -> T? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
