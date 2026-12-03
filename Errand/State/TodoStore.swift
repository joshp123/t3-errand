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
    var state: AgentRowState
    var messages: [ChatMessage] = []
    var pendingRequest: PendingRequestPresentation?
    var isSettled: Bool = false

    init(item: TodoItem) {
        self.id = item.id
        self.title = item.title
        self.note = item.note
        self.createdAt = item.createdAt
        self.manualDone = item.manualDone
        self.threadId = item.threadId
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
        projects.first(where: { $0.id == selectedProjectId }) ?? projects.first
    }

    var credentials: ServerCredentials? {
        didSet {
            if let credentials {
                try? KeychainStore.save(credentials)
            } else {
                KeychainStore.clear()
            }
        }
    }

    private let persistence: TodoPersistence
    private let authClient = T3AuthClient()
    private var rpcClient: T3RPCClient?
    private var serverFallbackModel: T3ModelSelection?
    private var projections: [String: T3ThreadProjection] = [:]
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
            KeychainStore.clear()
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
            let env = try await authClient.fetchEnvironment(baseURL: baseURL)
            let tokenRes = try await authClient.exchangePairingToken(
                baseURL: baseURL,
                pairingToken: pairingToken,
                clientLabel: "Errand"
            )
            let expiresAt = Date().addingTimeInterval(TimeInterval(tokenRes.expiresIn))
            self.credentials = ServerCredentials(
                baseURL: baseURL,
                bearerToken: tokenRes.accessToken,
                environmentLabel: env.label,
                expiresAt: expiresAt
            )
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
            let env = try await authClient.fetchEnvironment(baseURL: baseURL)
            let session = try await authClient.fetchSession(baseURL: baseURL, bearerToken: bearerToken)
            guard session.authenticated else { throw T3ClientError.unauthorized }
            self.credentials = ServerCredentials(
                baseURL: baseURL,
                bearerToken: bearerToken.trimmingCharacters(in: .whitespacesAndNewlines),
                environmentLabel: env.label,
                expiresAt: T3DateParser.parse(session.expiresAt)
            )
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
        credentials = nil
        projects = []
        connectionStatus = .disconnected
    }

    func connectIfConfigured() async {
        guard let creds = credentials else {
            connectionStatus = .disconnected
            return
        }
        connectionStatus = .connecting
        errorBanner = nil

        do {
            let fetchedProjects = try await authClient.fetchProjects(
                baseURL: creds.baseURL,
                bearerToken: creds.bearerToken
            )
            self.projects = fetchedProjects
            if selectedProjectId == nil || !fetchedProjects.contains(where: { $0.id == selectedProjectId }) {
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
            try await client.connect()
            self.rpcClient = client

            if let config = try? await client.getServerConfig() {
                self.serverFallbackModel = config.fallbackModelSelection
            }

            self.connectionStatus = .connected(label: creds.environmentLabel)
            await resubscribeAllLinkedRows()
        } catch T3ClientError.unauthorized {
            self.connectionStatus = .expired(message: "Session expired. Scan a fresh `t3 pair` QR code.")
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
        }
        rows.removeAll { $0.id == row.id }
        recomputeUnfinishedCount()
        persist()
    }

    func toggleManualDone(_ row: TodoRowModel) async {
        if let threadId = row.threadId {
            // Linked thread: settle or unsettle on T3 server
            let targetDone = !row.state.isDone
            if targetDone {
                row.state = .done(label: "Done", detail: row.note.isEmpty ? nil : row.note)
                row.isSettled = true
                autoSettledThreads.insert(threadId)
                completedEventCounter += 1
                recomputeUnfinishedCount()
                persist()
                try? await rpcClient?.settleThread(threadId: threadId)
            } else {
                row.isSettled = false
                autoSettledThreads.remove(threadId)
                row.state = .needsYou(label: "Reopened", detail: nil)
                recomputeUnfinishedCount()
                persist()
                try? await rpcClient?.unsettleThread(threadId: threadId)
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
        errorBanner = nil

        if !connectionStatus.isConnected {
            await connectIfConfigured()
        }
        guard let rpc = rpcClient else {
            errorBanner = "Connect to a T3 Code server in Settings first."
            return
        }
        guard let project = selectedProject else {
            errorBanner = "Select a target T3 project in Settings first."
            return
        }
        guard let modelSelection = project.defaultModelSelection ?? serverFallbackModel else {
            errorBanner = T3ClientError.missingModelSelection.localizedDescription
            return
        }

        // Optimistic immediate transition to working (matches video snap-back feel)
        row.state = .working(subtitle: "Starting agent…")
        recomputeUnfinishedCount()
        persist()

        let renderedPrompt = PromptTemplate.render(
            template: promptTemplate,
            title: row.title,
            note: row.note
        )

        do {
            if let existingThreadId = row.threadId {
                // Retry / nudge on an already linked thread
                ensureSubscribed(threadId: existingThreadId, rowId: row.id)
                try await rpc.dispatchMessage(
                    threadId: existingThreadId,
                    text: renderedPrompt,
                    outputSchema: PromptTemplate.outputSchema
                )
            } else {
                let threadId = "thread:errand:\(UUID().uuidString.lowercased())"
                try await rpc.createThread(
                    threadId: threadId,
                    projectId: project.id,
                    title: row.title,
                    modelSelection: modelSelection,
                    runtimeMode: runtimeMode
                )
                row.threadId = threadId
                persist()

                // Subscribe BEFORE dispatching message so zero early events are missed
                ensureSubscribed(threadId: threadId, rowId: row.id)

                try await rpc.dispatchMessage(
                    threadId: threadId,
                    text: renderedPrompt,
                    outputSchema: PromptTemplate.outputSchema
                )
            }
        } catch {
            row.state = .failed(detail: error.localizedDescription)
            errorBanner = error.localizedDescription
            recomputeUnfinishedCount()
            persist()
        }
    }

    func sendReply(to row: TodoRowModel, text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let threadId = row.threadId else { return }
        if !connectionStatus.isConnected { await connectIfConfigured() }
        guard let rpc = rpcClient else {
            errorBanner = "Not connected to T3 server."
            return
        }

        let isCurrentlyWorking = row.state.isWorking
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
            row.state = .failed(detail: error.localizedDescription)
            errorBanner = error.localizedDescription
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
        if !connectionStatus.isConnected { await connectIfConfigured() }
        guard let rpc = rpcClient else { return }

        row.pendingRequest = nil
        row.state = .working(subtitle: "Continuing…")
        recomputeUnfinishedCount()
        persist()

        do {
            try await rpc.respondRuntimeRequest(
                threadId: threadId,
                requestId: requestId,
                answers: answers,
                decision: decision
            )
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func stopAgent(for row: TodoRowModel) async {
        guard let threadId = row.threadId, let rpc = rpcClient else { return }
        try? await rpc.stopThread(threadId: threadId)
    }

    func resetPromptTemplate() {
        promptTemplate = PromptTemplate.defaultTemplate
    }

    // MARK: - Subscriptions & Projection Folding

    private func cancelAllSubscriptions() {
        for (_, task) in subscriptionTasks { task.cancel() }
        subscriptionTasks.removeAll()
    }

    private func resubscribeAllLinkedRows() async {
        cancelAllSubscriptions()
        for row in rows {
            if let threadId = row.threadId {
                ensureSubscribed(threadId: threadId, rowId: row.id)
            }
        }
    }

    private func refreshLinkedThreadsViaHTTP() async {
        guard let creds = credentials else { return }
        for row in rows {
            guard let threadId = row.threadId else { continue }
            if let bounded = try? await authClient.fetchBoundedThread(
                baseURL: creds.baseURL,
                bearerToken: creds.bearerToken,
                threadId: threadId
            ) {
                applyProjection(bounded.projection, threadId: threadId, rowId: row.id)
            }
        }
    }

    private func ensureSubscribed(threadId: String, rowId: UUID) {
        if subscriptionTasks[threadId] != nil { return }
        guard let rpc = rpcClient else { return }

        let task = Task { [weak self] in
            do {
                let (_, stream) = try await rpc.subscribeThread(threadId: threadId)
                for await event in stream {
                    guard !Task.isCancelled else { break }
                    self?.handleStreamEvent(event, threadId: threadId, rowId: rowId)
                }
            } catch {
                // Fall back to bounded HTTP read if stream setup fails
                if let self, let creds = self.credentials,
                   let bounded = try? await self.authClient.fetchBoundedThread(
                    baseURL: creds.baseURL,
                    bearerToken: creds.bearerToken,
                    threadId: threadId
                   ) {
                    self.applyProjection(bounded.projection, threadId: threadId, rowId: rowId)
                }
            }
        }
        subscriptionTasks[threadId] = task
    }

    private func handleStreamEvent(_ event: T3ThreadStreamEvent, threadId: String, rowId: UUID) {
        guard let updated = ThreadStateReducer.apply(event: event, to: projections[threadId]) else {
            return
        }
        applyProjection(updated, threadId: threadId, rowId: rowId)
    }

    private func applyProjection(_ projection: T3ThreadProjection, threadId: String, rowId: UUID) {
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

        // Auto-settle T3 thread when agent marks task done so Errand and T3's in-tray stay aligned
        if case .done = nextState,
           !projection.thread.isSettled,
           !autoSettledThreads.contains(threadId) {
            autoSettledThreads.insert(threadId)
            Task { [weak self] in
                try? await self?.rpcClient?.settleThread(threadId: threadId)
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
