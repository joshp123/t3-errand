import Foundation
import Testing
@testable import ErrandCore

@Suite("ThreadStateReducer & Core Protocol")
struct ThreadStateReducerTests {

    private func makeThread(
        id: String = "thread:1",
        settledAt: String? = nil,
        settledOverride: String? = nil,
        snoozedUntil: String? = nil,
        activeProviderThreadId: String? = "pt:1"
    ) -> T3Thread {
        T3Thread(
            id: id,
            projectId: "proj:1",
            title: "Book dinner for Dana's birthday",
            activeProviderThreadId: activeProviderThreadId,
            settledOverride: settledOverride,
            settledAt: settledAt,
            snoozedUntil: snoozedUntil
        )
    }

    private func makeOutput(state: String, label: String, detail: String? = nil) -> T3RunOutput {
        var obj: [String: JSONValue] = [
            "state": .string(state),
            "label": .string(label),
        ]
        if let detail { obj["detail"] = .string(detail) }
        return T3RunOutput(value: .object(obj), submittedAt: "2026-12-03T15:00:00Z")
    }

    @Test("Delegation gap keeps row working when Run 1 ended but subagent is still running")
    func delegationGapStaysWorking() {
        let projection = T3ThreadProjection(
            thread: makeThread(),
            runs: [
                T3Run(
                    id: "run:1",
                    ordinal: 1,
                    status: "completed",
                    output: makeOutput(state: "working", label: "Checking 4 places", detail: "6 people")
                ),
            ],
            subagents: [
                T3Subagent(id: "sub:1", status: "running", title: "Checking availability"),
            ]
        )

        let state = ThreadStateReducer.reduce(projection: projection)
        #expect(state == .working(subtitle: "Checking 4 places · 6 people"))
    }

    @Test("Pending background tasks on active provider thread keep row working")
    func pendingBackgroundTasksStayWorking() {
        let projection = T3ThreadProjection(
            thread: makeThread(activeProviderThreadId: "pt:active"),
            runs: [
                T3Run(id: "run:1", ordinal: 1, status: "completed"),
            ],
            providerThreads: [
                T3ProviderThread(
                    id: "pt:active",
                    pendingBackgroundTasks: [
                        T3PendingBackgroundTask(taskId: "bg:1", description: "Waiting for child", kind: "subagent"),
                    ]
                ),
            ]
        )

        #expect(ThreadStateReducer.isThreadWorking(projection: projection) == true)
        #expect(ThreadStateReducer.reduce(projection: projection) == .working(subtitle: "Working…"))
    }

    @Test("Wake-up run without outputSchema preserves most recent run's callback label")
    func wakeUpRunPreservesLastGoodOutput() {
        let projection = T3ThreadProjection(
            thread: makeThread(settledAt: "2026-12-03T15:05:00Z"),
            runs: [
                T3Run(
                    id: "run:1",
                    ordinal: 1,
                    status: "completed",
                    output: makeOutput(state: "done", label: "Booked", detail: "Sat 7:30 PM · table for 6")
                ),
                T3Run(
                    id: "run:2",
                    ordinal: 2,
                    status: "completed",
                    output: nil // Wake-up run had no outputSchema
                ),
            ]
        )

        let state = ThreadStateReducer.reduce(projection: projection)
        #expect(state == .done(label: "Booked", detail: "Sat 7:30 PM · table for 6"))
    }

    @Test("Unsettled wake-up run without output preserves prior needs_you label")
    func unsettledWakeUpPreservesPriorNeedsYou() {
        let projection = T3ThreadProjection(
            thread: makeThread(),
            runs: [
                T3Run(
                    id: "run:1",
                    ordinal: 1,
                    status: "completed",
                    output: makeOutput(state: "needs_you", label: "Needs you", detail: "photo + signature")
                ),
                T3Run(
                    id: "run:2",
                    ordinal: 2,
                    status: "completed",
                    output: nil
                ),
            ]
        )

        let state = ThreadStateReducer.reduce(projection: projection)
        #expect(state == .needsYou(label: "Needs you", detail: "photo + signature"))
    }

    @Test("Snoozed thread renders muted waiting state with date instead of amber needsYou")
    func snoozedThreadRendersWaiting() {
        let now = T3DateParser.parse("2026-12-03T15:00:00Z")!
        let wake = "2026-12-10T09:00:00Z"
        let projection = T3ThreadProjection(
            thread: makeThread(snoozedUntil: wake),
            runs: [
                T3Run(
                    id: "run:1",
                    ordinal: 1,
                    status: "completed",
                    output: makeOutput(state: "needs_you", label: "Waiting", detail: "restaurant reply")
                ),
            ]
        )

        let state = ThreadStateReducer.reduce(projection: projection, now: now)
        #expect(state == .waiting(until: T3DateParser.parse(wake)!, detail: "restaurant reply"))
        #expect(state.isDone == false)
    }

    @Test("Expired snooze falls through to needsYou")
    func expiredSnoozeFallsThrough() {
        let now = T3DateParser.parse("2026-12-11T15:00:00Z")!
        let pastWake = "2026-12-10T09:00:00Z"
        let projection = T3ThreadProjection(
            thread: makeThread(snoozedUntil: pastWake),
            runs: [
                T3Run(id: "run:1", ordinal: 1, status: "completed"),
            ],
            turnItems: [
                T3TurnItem(id: "item:1", type: "assistant_message", text: "Still awaiting confirmation from the venue."),
            ]
        )

        let state = ThreadStateReducer.reduce(projection: projection, now: now)
        #expect(state == .needsYou(label: "Needs you", detail: "Still awaiting confirmation from the venue."))
    }

    @Test("Pending runtime request takes precedence over running state")
    func pendingRuntimeRequestWins() {
        let projection = T3ThreadProjection(
            thread: makeThread(),
            runs: [
                T3Run(id: "run:1", ordinal: 1, status: "running"),
            ],
            runtimeRequests: [
                T3RuntimeRequest(id: "req:1", kind: "user_input", status: "pending"),
            ],
            turnItems: [
                T3TurnItem(
                    id: "item:q",
                    type: "user_input_request",
                    requestId: "req:1",
                    questions: [
                        T3UserInputQuestion(id: "q1", header: "Seating", question: "Indoor or patio?"),
                    ]
                ),
            ]
        )

        let state = ThreadStateReducer.reduce(projection: projection)
        #expect(state == .needsYou(label: "Needs you", detail: "Seating"))
    }

    @Test("Incremental stream folding updates output and settlement")
    func incrementalStreamFolding() {
        let initial = T3ThreadProjection(
            thread: makeThread(),
            runs: [T3Run(id: "run:1", ordinal: 1, status: "running")]
        )

        let outputEvent = T3ThreadStreamEvent(
            kind: "event",
            snapshot: nil,
            eventType: "run.output-submitted",
            eventPayload: .object([
                "runId": .string("run:1"),
                "output": .object([
                    "value": .object([
                        "state": .string("working"),
                        "label": .string("Canceling online"),
                    ]),
                    "submittedAt": .string("2026-12-03T15:01:00Z"),
                ]),
            ])
        )

        let afterWorking = ThreadStateReducer.apply(event: outputEvent, to: initial)!
        #expect(ThreadStateReducer.reduce(projection: afterWorking) == .working(subtitle: "Canceling online"))

        let doneOutputEvent = T3ThreadStreamEvent(
            kind: "event",
            snapshot: nil,
            eventType: "run.output-submitted",
            eventPayload: .object([
                "runId": .string("run:1"),
                "output": .object([
                    "value": .object([
                        "state": .string("done"),
                        "label": .string("Canceled"),
                        "detail": .string("no charge"),
                    ]),
                ]),
            ])
        )
        let runDoneEvent = T3ThreadStreamEvent(
            kind: "event",
            snapshot: nil,
            eventType: "run.updated",
            eventPayload: .object([
                "id": .string("run:1"),
                "ordinal": .int(1),
                "status": .string("completed"),
            ])
        )
        // Note: run.updated in T3 keeps existing output? Check that run.updated payload may omit output;
        // if output is absent on run.updated, make sure we verify whether server includes it or if we preserve it.
        var folded = ThreadStateReducer.apply(event: doneOutputEvent, to: afterWorking)!
        // Simulate server sending run.updated WITH output (as T3 server sends full T3Run payload)
        let runDoneWithOutput = T3ThreadStreamEvent(
            kind: "event",
            snapshot: nil,
            eventType: "run.updated",
            eventPayload: .object([
                "id": .string("run:1"),
                "ordinal": .int(1),
                "status": .string("completed"),
                "output": .object([
                    "value": .object([
                        "state": .string("done"),
                        "label": .string("Canceled"),
                        "detail": .string("no charge"),
                    ]),
                ]),
            ])
        )
        folded = ThreadStateReducer.apply(event: runDoneWithOutput, to: folded)!
        #expect(ThreadStateReducer.reduce(projection: folded) == .done(label: "Canceled", detail: "no charge"))
        _ = runDoneEvent
    }

    @Test("Pairing URL parser enforces HTTPS except for loopback")
    func pairingURLParsing() throws {
        let ts = try T3AuthClient.parsePairingURL("https://my-host.tailnet.ts.net/pair#token=ABC123XYZ")
        #expect(ts.baseURL.absoluteString == "https://my-host.tailnet.ts.net")
        #expect(ts.token == "ABC123XYZ")

        let loopback = try T3AuthClient.parsePairingURL("http://127.0.0.1:3773/pair#token=LOCAL999")
        #expect(loopback.baseURL.absoluteString == "http://127.0.0.1:3773")
        #expect(loopback.token == "LOCAL999")

        #expect(throws: T3ClientError.insecureTransport("192.168.1.42")) {
            try T3AuthClient.parsePairingURL("http://192.168.1.42:3773/pair#token=LAN999")
        }

        #expect(throws: T3ClientError.insecureTransport("my-mac.local")) {
            try T3AuthClient.normalizeBaseURL("http://my-mac.local:3773")
        }

        #expect(throws: T3ClientError.invalidPairingLink) {
            try T3AuthClient.parsePairingURL("https://example.com/pair")
        }
    }

    @Test("Scope validation accepts only orchestration:read + orchestration:operate")
    func scopeValidation() throws {
        try T3AuthClient.validatePermissions(["orchestration:read", "orchestration:operate"])

        #expect(throws: T3ClientError.excessiveScopes(["filesystem:write", "terminal:operate"])) {
            try T3AuthClient.validatePermissions([
                "orchestration:read",
                "orchestration:operate",
                "terminal:operate",
                "filesystem:write",
            ])
        }

        #expect(throws: T3ClientError.missingScopes(["orchestration:operate"])) {
            try T3AuthClient.validatePermissions(["orchestration:read"])
        }
    }

    @Test("Explicit T3 Reopen (settledOverride == active) prevents stale Done from winning")
    func explicitReopenHonoured() {
        let reopenedThread = T3Thread(
            id: "thread:reopened",
            projectId: "proj:1",
            title: "Book dinner",
            settledOverride: "active",
            settledAt: nil,
            unsettledAt: "2026-12-03T15:10:00Z"
        )
        let staleDoneProjection = T3ThreadProjection(
            thread: reopenedThread,
            runs: [
                T3Run(
                    id: "run:1",
                    ordinal: 1,
                    status: "completed",
                    output: makeOutput(state: "done", label: "Booked", detail: "Sat 7:30 PM")
                ),
            ]
        )
        #expect(ThreadStateReducer.reduce(projection: staleDoneProjection) == .needsYou(label: "Reopened", detail: "Sat 7:30 PM"))

        // A newer run completing AFTER unsettledAt transitions cleanly to Done
        let freshDoneProjection = T3ThreadProjection(
            thread: reopenedThread,
            runs: [
                T3Run(
                    id: "run:2",
                    ordinal: 2,
                    status: "completed",
                    output: T3RunOutput(
                        value: .object([
                            "state": .string("done"),
                            "label": .string("Rebooked"),
                            "detail": .string("Sun 8:00 PM"),
                        ]),
                        submittedAt: "2026-12-03T15:12:00Z"
                    )
                ),
            ]
        )
        #expect(ThreadStateReducer.reduce(projection: freshDoneProjection) == .done(label: "Rebooked", detail: "Sun 8:00 PM"))
    }

    @Test("Approval requests only allow in-app approval when operation and options are present")
    func approvalPresentationSafety() {
        let unexplained = T3ThreadProjection(
            thread: makeThread(),
            runtimeRequests: [T3RuntimeRequest(id: "req:bare", kind: "command", status: "pending")],
            turnItems: [T3TurnItem(id: "item:bare", type: "approval_request", requestId: "req:bare")]
        )
        let barePresentation = ThreadStateReducer.pendingRequest(from: unexplained)
        #expect(barePresentation?.canApproveInApp == false)
        #expect(barePresentation?.summary == "Approve in T3")

        let explained = T3ThreadProjection(
            thread: makeThread(),
            runtimeRequests: [T3RuntimeRequest(id: "req:full", kind: "command", status: "pending")],
            turnItems: [
                T3TurnItem(
                    id: "item:full",
                    type: "approval_request",
                    requestId: "req:full",
                    requestKind: "command",
                    prompt: "rm -rf /tmp/scratch",
                    reason: "Clean temporary test folder",
                    options: [
                        T3ApprovalOption(decision: "accept", label: "Allow once"),
                        T3ApprovalOption(decision: "decline", label: "Decline"),
                    ]
                ),
            ]
        )
        let fullPresentation = ThreadStateReducer.pendingRequest(from: explained)
        #expect(fullPresentation?.canApproveInApp == true)
        #expect(fullPresentation?.prompt == "rm -rf /tmp/scratch")
        #expect(fullPresentation?.reason == "Clean temporary test folder")
        #expect(fullPresentation?.approvalOptions.count == 2)
    }

    @Test("Prompt template renders placeholders and appends callback instructions")
    func promptRendering() {
        let rendered = PromptTemplate.render(
            template: PromptTemplate.defaultTemplate,
            title: "Return the running shoes",
            note: "By Thu"
        )
        #expect(rendered.contains("Handle this todo item: Return the running shoes"))
        #expect(rendered.contains("Notes: By Thu"))
        #expect(rendered.contains("[Errand status updates]"))
        #expect(rendered.contains("t3_submit_output"))

        let stripped = ThreadStateReducer.chatMessages(from: T3ThreadProjection(
            thread: makeThread(),
            turnItems: [T3TurnItem(id: "m1", type: "user_message", text: rendered)]
        ))
        #expect(stripped.count == 1)
        #expect(!stripped[0].text.contains("[Errand status updates]"))
    }
}
