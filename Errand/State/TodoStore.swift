import ErrandCore
import Foundation
import Observation

@MainActor
@Observable
final class TodoRowModel: Identifiable {
    let id: UUID
    var title: String
    var note: String
    var createdAt: Date
    var manualDone: Bool
    var threadId: String?
    var threadEnvironmentId: String?
    var pendingDispatch: PendingDispatch?
    var state: AgentRowState
    var messages: [ChatMessage] = []
    var pendingRequest: PendingRequestPresentation?
    var isSettled: Bool = false
    var isDispatching: Bool = false
    var isSubmittingRequestResponse: Bool = false

    init(item: TodoItem) {
        self.id = item.id
        self.title = item.title
        self.note = item.note
        self.createdAt = item.createdAt
        self.manualDone = item.manualDone
        self.threadId = item.threadId
        self.threadEnvironmentId = item.threadEnvironmentId
        self.pendingDispatch = item.pendingDispatch
        self.state = item.threadId == nil ? (item.manualDone ? .manualDone : .idle) : item.cachedState
    }

    func toItem() -> TodoItem {
        TodoItem(
            id: id,
            title: title,
            note: note,
            createdAt: createdAt,
            manualDone: manualDone,
            threadId: threadId,
            threadEnvironmentId: threadEnvironmentId,
            pendingDispatch: pendingDispatch,
            cachedState: state
        )
    }
}

enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected(label: String)
    case expired(message: String)
    case error(message: String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

@MainActor
@Observable
final class TodoStore {
    var rows: [TodoRowModel] = []
    private(set) var unfinishedCount: Int = 0
    private(set) var completedEventCounter: Int = 0
    private(set) var needsYouEventCounter: Int = 0

    var connectionStatus: ConnectionStatus = .disconnected
    var projects: [T3Project] = []
    var selectedProjectId: String? {
        didSet { UserDefaults.standard.set(selectedProjectId, forKey: Keys.selectedProjectId) }
    }
    var runtimeMode: T3RuntimeMode = .auto {
        didSet { UserDefaults.standard.set(runtimeMode.rawValue, forKey: Keys.runtimeMode) }
    }
    var promptTemplate: String = PromptTemplate.defaultTemplate {
        didSet { UserDefaults.standard.set(promptTemplate, forKey: Keys.promptTemplate) }
    }
    var errorBanner: String?

    var selectedProject: T3Project? {
        guard let selectedProjectId else { return nil }
        return projects.first(where: { $0.id == selectedProjectId })
    }

    private(set) var credentials: ServerCredentials?

    private let persistence: TodoPersistence
    private let authClient = T3AuthClient()
    private var rpcClient: T3RPCClient?
    private var serverFallbackModel: T3ModelSelection?
    private var projections: [String: T3ThreadProjection] = [:]
    private var lastAppliedSequence: [String: Int] = [:]
    private var subscriptionTasks: [String: Task<Void, Never>] = [:]
    private var autoSettledThreads: Set<String> = []

    private enum Keys {
        static let selectedProjectId = "errand.selectedProjectId"
        static let runtimeMode = "errand.runtimeMode"
        static let promptTemplate = "errand.promptTemplate"
    }

    init(persistence: TodoPersistence = TodoPersistence(fileURL: TodoPersistence.defaultURL())) {
        self.persistence = persistence
        let args = ProcessInfo.processInfo.arguments

        if args.contains("-uitest-reset") {
            try? FileManager.default.removeItem(at: persistence.fileURL)
            try? KeychainStore.clear()
            UserDefaults.standard.removeObject(forKey: Keys.selectedProjectId)
            UserDefaults.standard.removeObject(forKey: Keys.runtimeMode)
            UserDefaults.standard.removeObject(forKey: Keys.promptTemplate)
        }

        self.selectedProjectId = UserDefaults.standard.string(forKey: Keys.selectedProjectId)
        if let rawMode = UserDefaults.standard.string(forKey: Keys.runtimeMode),
           let parsedMode = T3RuntimeMode(rawValue: rawMode) {
            self.runtimeMode = parsedMode
        }
        if let savedPrompt = UserDefaults.standard.string(forKey: Keys.promptTemplate), !savedPrompt.isEmpty {
            self.promptTemplate = savedPrompt
        }

        let loaded = persistence.load()
        if loaded.isEmpty && args.contains("-uitest-seed-demo") {
            let demoItems = [
                TodoItem(title: "Book dinner for Dana's birthday", note: "Check dinner-options.txt · Sat"),
                TodoItem(title: "Cancel the gym trial", note: "Ends Fri"),
                TodoItem(title: "Return the running shoes", note: "By Thu"),
                TodoItem(title: "Renew passport", note: "Expires in March"),
                TodoItem(title: "Call the dentist", note: "Mon"),
            ]
            self.rows = demoItems.map { TodoRowModel(item: $0) }
            try? persistence.save(demoItems)
        } else {
            self.rows = loaded.map { TodoRowModel(item: $0) }
        }
        recomputeUnfinishedCount()

        self.credentials = KeychainStore.load()

        if let modeArg = Self.argumentValue("-uitest-runtime-mode", in: args),
           let parsed = T3RuntimeMode(rawValue: modeArg) {
            self.runtimeMode = parsed
        }
        if let projArg = Self.argumentValue("-uitest-project-id", in: args) {
            self.selectedProjectId = projArg
        }
    }

    // MARK: - Lifecycle & Connection

    func bootstrap() async {
        let args = ProcessInfo.processInfo.arguments
        if let pairURL = Self.argumentValue("-uitest-pair-url", in: args) {
            do {
                try await pairWithLink(pairURL)
                if let projArg = Self.argumentValue("-uitest-project-id", in: args) {
                    self.selectedProjectId = projArg
                }
                return
            } catch {
                self.errorBanner = error.localizedDescription
            }
        }
        if credentials != nil {
            await connectIfConfigured()
        }
    }

    func handleSceneBecameActive() async {
        guard credentials != nil else { return }
        if !connectionStatus.isConnected {
            await connectIfConfigured()
        } else {
            await refreshLinkedThreadsViaHTTP()
            await resubscribeMissingLinkedRows()
        }
    }

    func pairWithLink(_ rawLink: String) async throws {
        let parsed = try T3AuthClient.parsePairingURL(rawLink)
        try await pair(baseURL: parsed.baseURL, pairingToken: parsed.token)
    }

    func pair(baseURL: URL, pairingToken: String) async throws {
        connectionStatus = .connecting
        errorBanner = nil
        do {
            try T3AuthClient.validateTransportURL(baseURL)
            let env = try await authClient.fetchEnvironment(baseURL: baseURL)
            let tokenRes = try await authClient.exchangePairingToken(
                baseURL: baseURL,
                pairingToken: pairingToken,
                clientLabel: "Errand"
            )
            let expiresAt = Date().addingTimeInterval(TimeInterval(tokenRes.expiresIn))
            let newCreds = ServerCredentials(
                environmentId: env.environmentId,
                baseURL: baseURL,
                bearerToken: tokenRes.accessToken,
                environmentLabel: env.label,
                expiresAt: expiresAt
            )
            try KeychainStore.save(newCreds)
            self.credentials = newCreds
            await connectIfConfigured()
        } catch {
            connectionStatus = .error(message: error.localizedDescription)
            throw error
        }
    }

    func connectWithBearerToken(baseURL: URL, bearerToken: String) async throws {
        connectionStatus = .connecting
        errorBanner = nil
        do {
            try T3AuthClient.validateTransportURL(baseURL)
            let cleanToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let env = try await authClient.fetchEnvironment(baseURL: baseURL)
            let session = try await authClient.fetchSession(baseURL: baseURL, bearerToken: cleanToken)
            guard session.authenticated else { throw T3ClientError.unauthorized }
            try T3AuthClient.validatePermissions(session.effectivePermissions)

            let newCreds = ServerCredentials(
                environmentId: env.environmentId,
                baseURL: baseURL,
                bearerToken: cleanToken,
                environmentLabel: env.label,
                expiresAt: T3DateParser.parse(session.expiresAt)
            )
            try KeychainStore.save(newCreds)
            self.credentials = newCreds
            await connectIfConfigured()
        } catch {
            connectionStatus = .error(message: error.localizedDescription)
            throw error
        }
    }

    func disconnect() async {
        cancelAllSubscriptions()
        if let rpc = rpcClient {
            await rpc.disconnect()
        }
        rpcClient = nil
        projections.removeAll()
        lastAppliedSequence.removeAll()
        projects = []
        do {
            try KeychainStore.clear()
            credentials = nil
            connectionStatus = .disconnected
        } catch {
            errorBanner = "Could not remove saved token from Keychain: \(error.localizedDescription)"
        }
    }

    func connectIfConfigured() async {
        guard var creds = credentials else {
            connectionStatus = .disconnected
            return
        }
        connectionStatus = .connecting
        errorBanner = nil

        do {
            try T3AuthClient.validateTransportURL(creds.baseURL)

            // Validate session & scopes (also backfill environmentId for credentials saved by earlier builds)
            let session = try await authClient.fetchSession(
                baseURL: creds.baseURL,
                bearerToken: creds.bearerToken
            )
            guard session.authenticated else { throw T3ClientError.unauthorized }
            try T3AuthClient.validatePermissions(session.effectivePermissions)

            if creds.environmentId.isEmpty {
                let env = try await authClient.fetchEnvironment(baseURL: creds.baseURL)
                creds = ServerCredentials(
                    environmentId: env.environmentId,
                    baseURL: creds.baseURL,
                    bearerToken: creds.bearerToken,
                    environmentLabel: env.label,
                    expiresAt: creds.expiresAt
                )
                try KeychainStore.save(creds)
                self.credentials = creds
            }

            let fetchedProjects = try await authClient.fetchProjects(
                baseURL: creds.baseURL,
                bearerToken: creds.bearerToken
            )
            self.projects = fetchedProjects

            // Never silently switch to a different project if the saved project disappeared
            if let savedProjectId = selectedProjectId {
                if !fetchedProjects.contains(where: { $0.id == savedProjectId }) {
                    self.selectedProjectId = nil
                    self.errorBanner = "Your selected project is no longer available. Choose a project in Settings."
                }
            } else if fetchedProjects.count == 1 {
                self.selectedProjectId = fetchedProjects.first?.id
            }

            if let existing = rpcClient {
                await existing.disconnect()
            }
            let client = T3RPCClient(baseURL: creds.baseURL, bearerToken: creds.bearerToken)
            await client.setDisconnectHandler { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.connectionStatus.isConnected {
                        self.connectionStatus = .error(message: "Connection lost — pull to reconnect")
                    }
                }
            }
            // connect() verifies the real WebSocket handshake before returning
            try await client.connect()
            let config = try await client.getServerConfig()
            self.rpcClient = client
            self.serverFallbackModel = config.fallbackModelSelection

            self.connectionStatus = .connected(label: creds.environmentLabel)
            await resubscribeAllLinkedRows()
        } catch T3ClientError.unauthorized {
            self.connectionStatus = .expired(message: "Session expired. Scan a fresh `t3 pair --tailscale` QR code.")
        } catch {
            self.connectionStatus = .error(message: error.localizedDescription)
        }
    }

    // MARK: - Todo CRUD

    @discardableResult
    func addTodo(title: String, note: String = "") -> TodoRowModel? {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let row = TodoRowModel(item: TodoItem(
            title: cleanTitle,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
        rows.append(row)
        recomputeUnfinishedCount()
        persist()
        return row
    }

    func updateTodo(_ row: TodoRowModel, title: String, note: String) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        row.title = cleanTitle
        row.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        persist()
    }

    func deleteTodo(_ row: TodoRowModel) {
        if let threadId = row.threadId {
            subscriptionTasks[threadId]?.cancel()
            subscriptionTasks.removeValue(forKey: threadId)
            projections.removeValue(forKey: threadId)
            lastAppliedSequence.removeValue(forKey: threadId)
        }
        rows.removeAll { $0.id == row.id }
        recomputeUnfinishedCount()
        persist()
    }

    func toggleManualDone(_ row: TodoRowModel) async {
        if let threadId = row.threadId {
            guard isRowBoundToCurrentEnvironment(row) else {
                errorBanner = "This task belongs to a different T3 server."
                return
            }
            guard let rpc = rpcClient, connectionStatus.isConnected else {
                errorBanner = "Connect to your T3 server to update this task."
                return
            }
            let targetDone = !row.state.isDone
            do {
                if targetDone {
                    try await rpc.settleThread(threadId: threadId)
                    row.state = .done(label: "Done", detail: row.note.isEmpty ? nil : row.note)
                    row.isSettled = true
                    autoSettledThreads.insert(threadId)
                    completedEventCounter += 1
                } else {
                    try await rpc.unsettleThread(threadId: threadId)
                    row.isSettled = false
                    autoSettledThreads.remove(threadId)
                    row.state = .needsYou(label: "Reopened", detail: nil)
                }
                recomputeUnfinishedCount()
                persist()
            } catch {
                errorBanner = "Could not update thread state: \(error.localizedDescription)"
            }
            return
        }

        row.manualDone.toggle()
        row.state = row.manualDone ? .manualDone : .idle
        if row.manualDone { completedEventCounter += 1 }
        recomputeUnfinishedCount()
        persist()
    }

    // MARK: - Pull to Agent & Thread Actions

    func dispatchToAgent(_ row: TodoRowModel) async {
        // Lock synchronously before the first await to prevent duplicate threads/runs on rapid taps
        guard !row.isDispatching, !row.state.isWorking else { return }
        row.isDispatching = true
        defer { row.isDispatching = false }

        errorBanner = nil

        if !connectionStatus.isConnected {
            await connectIfConfigured()
        }
        guard let creds = credentials, let rpc = rpcClient, connectionStatus.isConnected else {
            errorBanner = "Connect to a T3 Code server in Settings first."
            return
        }

        // Refuse to send a linked row's task to a different T3 server
        if row.threadId != nil && !isRowBoundToCurrentEnvironment(row) {
            errorBanner = "This task is linked to another T3 server."
            return
        }
        if let pending = row.pendingDispatch, pending.environmentId != creds.environmentId {
            errorBanner = "This task has a pending dispatch on another T3 server."
            return
        }

        // Reuse persisted command/message IDs on retry so T3 replays receipts instead of starting a second run
        let dispatch: PendingDispatch
        let modelSelection: T3ModelSelection?

        if let existingPending = row.pendingDispatch {
            dispatch = existingPending
            let targetProj = projects.first(where: { $0.id == existingPending.projectId })
            modelSelection = targetProj?.defaultModelSelection ?? serverFallbackModel
        } else {
            guard let project = selectedProject else {
                errorBanner = "Select a target T3 project in Settings first."
                return
            }
            guard let resolvedModel = project.defaultModelSelection ?? serverFallbackModel else {
                errorBanner = T3ClientError.missingModelSelection.localizedDescription
                return
            }
            modelSelection = resolvedModel

            let renderedPrompt = PromptTemplate.render(
                template: promptTemplate,
                title: row.title,
                note: row.note
            )
            let isNewThread = (row.threadId == nil)
            let threadId = row.threadId ?? "thread:errand:\(UUID().uuidString.lowercased())"
            dispatch = PendingDispatch(
                threadId: threadId,
                environmentId: creds.environmentId,
                projectId: project.id,
                createCommandId: isNewThread ? "cmd:\(UUID().uuidString.lowercased())" : nil,
                dispatchCommandId: "cmd:\(UUID().uuidString.lowercased())",
                messageId: "msg:\(UUID().uuidString.lowercased())",
                promptText: renderedPrompt
            )
            row.pendingDispatch = dispatch
        }

        let previousState = row.state
        row.state = .working(subtitle: "Starting agent…")
        recomputeUnfinishedCount()
        persist()

        do {
            if let createCmdId = dispatch.createCommandId {
                guard let resolvedModel = modelSelection else {
                    throw T3ClientError.missingModelSelection
                }
                try await rpc.createThread(
                    threadId: dispatch.threadId,
                    projectId: dispatch.projectId,
                    title: row.title,
                    modelSelection: resolvedModel,
                    runtimeMode: runtimeMode,
                    commandId: createCmdId
                )
                row.threadId = dispatch.threadId
                row.threadEnvironmentId = dispatch.environmentId
                persist()
            } else if row.threadEnvironmentId == nil {
                row.threadEnvironmentId = dispatch.environmentId
            }

            // Subscribe BEFORE dispatching message so zero early events are missed
            ensureSubscribed(threadId: dispatch.threadId, rowId: row.id)

            try await rpc.dispatchMessage(
                threadId: dispatch.threadId,
                text: dispatch.promptText,
                outputSchema: PromptTemplate.outputSchema,
                commandId: dispatch.dispatchCommandId,
                messageId: dispatch.messageId
            )

            // Server accepted the dispatch; clear pending idempotency record
            row.pendingDispatch = nil
            persist()
        } catch {
            // Keep `row.pendingDispatch` so a Retry reuses the exact same commandId/messageId
            row.state = (previousState == .idle && row.threadId == nil)
                ? .failed(detail: error.localizedDescription)
                : .failed(detail: error.localizedDescription)
            errorBanner = error.localizedDescription
            recomputeUnfinishedCount()
            persist()
        }
    }

    func sendReply(to row: TodoRowModel, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let threadId = row.threadId else { return }
        guard !row.isDispatching else { return }
        row.isDispatching = true
        defer { row.isDispatching = false }

        guard isRowBoundToCurrentEnvironment(row) else {
            errorBanner = "This task is linked to another T3 server."
            return
        }

        if !connectionStatus.isConnected { await connectIfConfigured() }
        guard let rpc = rpcClient, connectionStatus.isConnected else {
            errorBanner = "Not connected to T3 server."
            return
        }

        let isCurrentlyWorking = row.state.isWorking
        let previousState = row.state
        row.state = .working(subtitle: "Sending reply…")
        autoSettledThreads.remove(threadId)
        recomputeUnfinishedCount()
        persist()

        let wrapped = "\(trimmed)\n\n\(PromptTemplate.statusCallbackFooter)"
        do {
            try await rpc.dispatchMessage(
                threadId: threadId,
                text: wrapped,
                outputSchema: PromptTemplate.outputSchema,
                queueIfActive: isCurrentlyWorking
            )
        } catch {
            row.state = previousState
            errorBanner = "Failed to send reply: \(error.localizedDescription)"
            recomputeUnfinishedCount()
            persist()
        }
    }

    func respondToPendingRequest(
        row: TodoRowModel,
        requestId: String,
        answers: [String: String]? = nil,
        decision: String? = nil
    ) async {
        guard let threadId = row.threadId else { return }
        guard !row.isSubmittingRequestResponse else { return }
        row.isSubmittingRequestResponse = true
        defer { row.isSubmittingRequestResponse = false }

        guard isRowBoundToCurrentEnvironment(row) else {
            errorBanner = "This task is linked to another T3 server."
            return
        }

        if !connectionStatus.isConnected { await connectIfConfigured() }
        guard let rpc = rpcClient, connectionStatus.isConnected else {
            errorBanner = "Not connected to T3 server."
            return
        }

        // Keep the pending request card visible until T3 confirms acceptance
        do {
            try await rpc.respondRuntimeRequest(
                threadId: threadId,
                requestId: requestId,
                answers: answers,
                decision: decision
            )
            row.pendingRequest = nil
            row.state = .working(subtitle: "Continuing…")
            recomputeUnfinishedCount()
            persist()
        } catch {
            errorBanner = "Could not submit response: \(error.localizedDescription)"
        }
    }

    func stopAgent(for row: TodoRowModel) async {
        guard let threadId = row.threadId else { return }
        guard isRowBoundToCurrentEnvironment(row) else {
            errorBanner = "This task is linked to another T3 server."
            return
        }
        guard let rpc = rpcClient, connectionStatus.isConnected else {
            errorBanner = "Not connected to T3 server — could not stop agent."
            return
        }
        do {
            try await rpc.stopThread(threadId: threadId)
        } catch {
            errorBanner = "Failed to stop agent: \(error.localizedDescription)"
        }
    }

    func resetPromptTemplate() {
        promptTemplate = PromptTemplate.defaultTemplate
    }

    // MARK: - Subscriptions & Projection Folding

    private func isRowBoundToCurrentEnvironment(_ row: TodoRowModel) -> Bool {
        guard let creds = credentials else { return false }
        guard let boundEnv = row.threadEnvironmentId, !boundEnv.isEmpty else {
            return true
        }
        return boundEnv == creds.environmentId
    }

    private func cancelAllSubscriptions() {
        for (_, task) in subscriptionTasks { task.cancel() }
        subscriptionTasks.removeAll()
    }

    private func resubscribeAllLinkedRows() async {
        cancelAllSubscriptions()
        await resubscribeMissingLinkedRows()
    }

    private func resubscribeMissingLinkedRows() async {
        for row in rows {
            guard let threadId = row.threadId, isRowBoundToCurrentEnvironment(row) else { continue }
            ensureSubscribed(threadId: threadId, rowId: row.id)
        }
    }

    private func refreshLinkedThreadsViaHTTP() async {
        guard let creds = credentials else { return }
        for row in rows {
            guard let threadId = row.threadId, isRowBoundToCurrentEnvironment(row) else { continue }
            if let bounded = try? await authClient.fetchBoundedThread(
                baseURL: creds.baseURL,
                bearerToken: creds.bearerToken,
                threadId: threadId
            ) {
                applyProjection(
                    bounded.projection,
                    sequence: bounded.snapshotSequence,
                    threadId: threadId,
                    rowId: row.id,
                    allowAutoSettle: false
                )
            }
        }
    }

    private func ensureSubscribed(threadId: String, rowId: UUID) {
        if subscriptionTasks[threadId] != nil { return }
        guard let rpc = rpcClient else { return }

        let task = Task { [weak self] in
            defer {
                self?.subscriptionTasks.removeValue(forKey: threadId)
            }
            do {
                let (_, stream) = try await rpc.subscribeThread(threadId: threadId)
                for try await event in stream {
                    guard !Task.isCancelled else { break }
                    self?.handleStreamEvent(event, threadId: threadId, rowId: rowId)
                }
            } catch {
                guard !Task.isCancelled else { return }
                // Fall back to bounded HTTP read once if the stream fails; defer clears the entry so reconnect recovers
                if let self, let creds = self.credentials,
                   let bounded = try? await self.authClient.fetchBoundedThread(
                    baseURL: creds.baseURL,
                    bearerToken: creds.bearerToken,
                    threadId: threadId
                   ) {
                    self.applyProjection(
                        bounded.projection,
                        sequence: bounded.snapshotSequence,
                        threadId: threadId,
                        rowId: rowId,
                        allowAutoSettle: false
                    )
                }
            }
        }
        subscriptionTasks[threadId] = task
    }

    private func handleStreamEvent(_ event: T3ThreadStreamEvent, threadId: String, rowId: UUID) {
        if let seq = event.sequence,
           let lastSeq = lastAppliedSequence[threadId],
           seq < lastSeq {
            return
        }
        guard let updated = ThreadStateReducer.apply(event: event, to: projections[threadId]) else {
            return
        }
        // Only live incremental events trigger auto-settle (never stale cold-start snapshots)
        let isLiveEvent = (event.kind == "event")
        applyProjection(
            updated,
            sequence: event.sequence,
            threadId: threadId,
            rowId: rowId,
            allowAutoSettle: isLiveEvent
        )
    }

    private func applyProjection(
        _ projection: T3ThreadProjection,
        sequence: Int?,
        threadId: String,
        rowId: UUID,
        allowAutoSettle: Bool
    ) {
        if let seq = sequence {
            if let lastSeq = lastAppliedSequence[threadId], seq < lastSeq {
                return
            }
            lastAppliedSequence[threadId] = seq
        }

        projections[threadId] = projection
        guard let row = rows.first(where: { $0.id == rowId }) else { return }

        let previousState = row.state
        let nextState = ThreadStateReducer.reduce(projection: projection)

        row.state = nextState
        row.messages = ThreadStateReducer.chatMessages(from: projection)
        row.pendingRequest = ThreadStateReducer.pendingRequest(from: projection)
        row.isSettled = projection.thread.isSettled

        if previousState != nextState {
            if !previousState.isDone && nextState.isDone {
                completedEventCounter += 1
            } else if case .needsYou = nextState {
                if case .needsYou = previousState {} else {
                    needsYouEventCounter += 1
                }
            }
            recomputeUnfinishedCount()
            persist()
        }

        // Guarded auto-settle only on a fresh completion when the thread has no explicit Reopen override
        if allowAutoSettle,
           case .done = nextState,
           !previousState.isDone,
           !projection.thread.isSettled,
           projection.thread.settledOverride == nil,
           let snapshotAt = projection.thread.updatedAt,
           !autoSettledThreads.contains(threadId) {
            autoSettledThreads.insert(threadId)
            Task { [weak self] in
                try? await self?.rpcClient?.autoSettleThread(threadId: threadId, snapshotAt: snapshotAt)
            }
        }
    }

    private func recomputeUnfinishedCount() {
        let count = rows.reduce(into: 0) { acc, row in
            if !row.state.isDone { acc += 1 }
        }
        if unfinishedCount != count {
            unfinishedCount = count
        }
    }

    private func persist() {
        try? persistence.save(rows.map { $0.toItem() })
    }

    private static func argumentValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
}
