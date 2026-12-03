import Foundation
import Testing
@testable import ErrandCore

/// Live end-to-end integration test against a real stock T3 server.
/// Skipped unless `ERRAND_LIVE_T3_URL`, `ERRAND_LIVE_PAIRING_TOKEN`, and `ERRAND_LIVE_PROJECT_ID`
/// are present in the environment.
@Suite("Live T3 Server Integration")
struct T3LiveIntegrationTests {

    static let liveEnvironmentPresent = ["ERRAND_LIVE_T3_URL", "ERRAND_LIVE_PAIRING_TOKEN", "ERRAND_LIVE_PROJECT_ID"]
        .allSatisfy { ProcessInfo.processInfo.environment[$0] != nil }

    @Test(
        "Full Swift client loop: pair -> create -> live callbacks -> settle -> cold fetch -> cleanup",
        .enabled(if: liveEnvironmentPresent, "set ERRAND_LIVE_T3_URL, ERRAND_LIVE_PAIRING_TOKEN and ERRAND_LIVE_PROJECT_ID")
    )
    func liveServerEndToEnd() async throws {
        let env = ProcessInfo.processInfo.environment
        let urlStr = try #require(env["ERRAND_LIVE_T3_URL"])
        let pairingToken = try #require(env["ERRAND_LIVE_PAIRING_TOKEN"])
        let projectId = try #require(env["ERRAND_LIVE_PROJECT_ID"])

        let baseURL = try T3AuthClient.normalizeBaseURL(urlStr)
        let auth = T3AuthClient()

        // 1. Environment discovery
        let descriptor = try await auth.fetchEnvironment(baseURL: baseURL)
        #expect(descriptor.orchestrationProtocolVersion == 2)

        // 2. Exchange pairing token for Bearer access token
        let tokenResponse = try await auth.exchangePairingToken(
            baseURL: baseURL,
            pairingToken: pairingToken,
            clientLabel: "ErrandCore-LiveTest"
        )
        let bearer = tokenResponse.accessToken
        #expect(!bearer.isEmpty)

        // Print session ID for external test harness cleanup verification
        let session = try await auth.fetchSession(baseURL: baseURL, bearerToken: bearer)
        #expect(session.authenticated)
        if let sid = session.sessionId {
            print("LIVE_TEST_SESSION_ID=\(sid)")
        }

        // 3. Projects list
        let projects = try await auth.fetchProjects(baseURL: baseURL, bearerToken: bearer)
        let targetProject = try #require(projects.first(where: { $0.id == projectId }))

        // 4. Connect WebSocket RPC
        let rpc = T3RPCClient(baseURL: baseURL, bearerToken: bearer)
        try await rpc.connect()
        defer { Task { await rpc.disconnect() } }

        let config = try await rpc.getServerConfig()
        let modelSelection = T3ModelSelection(
            instanceId: env["ERRAND_LIVE_INSTANCE_ID"] ?? targetProject.defaultModelSelection?.instanceId ?? config.fallbackModelSelection?.instanceId ?? "claudeAgent",
            model: env["ERRAND_LIVE_MODEL"] ?? targetProject.defaultModelSelection?.model ?? config.fallbackModelSelection?.model ?? "claude-haiku-5-5",
            options: .object(["effort": .string("low")])
        )

        let threadId = "thread:errand-live-test:\(UUID().uuidString.lowercased())"
        try await rpc.createThread(
            threadId: threadId,
            projectId: projectId,
            title: "Check dinner options in dinner-options.txt",
            modelSelection: modelSelection,
            runtimeMode: .fullAccess
        )

        let (_, stream) = try await rpc.subscribeThread(threadId: threadId)

        let prompt = PromptTemplate.render(
            template: "Read dinner-options.txt in this folder and summarize the option. First call t3_submit_output with state=\"working\", label=\"Reading file\", detail=\"dinner-options.txt\", then after reading call t3_submit_output with state=\"done\", label=\"Checked\", detail=\"Trattoria Verde · Sat 7:30 PM\".",
            title: "Check dinner options",
            note: ""
        )
        try await rpc.dispatchMessage(threadId: threadId, text: prompt)

        let seenStates: [AgentRowState] = await withTaskGroup(of: [AgentRowState]?.self) { group in
            group.addTask {
                var projection: T3ThreadProjection?
                var states: [AgentRowState] = []
                for await event in stream {
                    projection = ThreadStateReducer.apply(event: event, to: projection)
                    if let p = projection {
                        let state = ThreadStateReducer.reduce(projection: p)
                        if states.last != state {
                            states.append(state)
                        }
                        if state.isDone { return states }
                        if case .failed = state { return states }
                    }
                }
                return states
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(45))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }

        let sawWorking = seenStates.contains { $0.isWorking }
        #expect(sawWorking)
        #expect(seenStates.last?.isDone == true)

        // 5. Settle the thread (matching Errand's auto-settle behavior)
        try await rpc.settleThread(threadId: threadId)

        // 6. Verify cold-start HTTP fetch preserves settled state & output
        let bounded = try await auth.fetchBoundedThread(
            baseURL: baseURL,
            bearerToken: bearer,
            threadId: threadId
        )
        #expect(bounded.projection.thread.isSettled == true)
        let coldState = ThreadStateReducer.reduce(projection: bounded.projection)
        #expect(coldState.isDone == true)

        // 7. Delete test thread
        try await rpc.deleteThread(threadId: threadId)
    }
}
