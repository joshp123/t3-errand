import ErrandCore
import SwiftUI

struct TodoDetailSheet: View {
    let store: TodoStore
    let row: TodoRowModel

    @Environment(\.dismiss) private var dismiss
    @State private var editTitle: String
    @State private var editNote: String
    @State private var replyText: String = ""
    @State private var questionAnswers: [String: String] = [:]

    init(store: TodoStore, row: TodoRowModel) {
        self.store = store
        self.row = row
        self.editTitle = row.title
        self.editNote = row.note
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.errandBackground.ignoresSafeArea()

                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            headerSection

                            if let pending = row.pendingRequest {
                                pendingRequestCard(pending)
                            }

                            if row.threadId != nil {
                                conversationSection
                            } else {
                                idleActionCard
                            }
                        }
                        .padding(18)
                    }

                    if row.threadId != nil {
                        replyBar
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(row.state.isDone ? "Reopen" : "Mark Done") {
                        Task { await store.toggleManualDone(row) }
                    }
                    .foregroundStyle(Color.white)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if row.state.isWorking {
                            Button("Stop") {
                                Task { await store.stopAgent(for: row) }
                            }
                            .foregroundStyle(Color.errandAmber)
                        }
                        Button("Done") {
                            if row.threadId == nil {
                                store.updateTodo(row, title: editTitle, note: editNote)
                            }
                            dismiss()
                        }
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.white)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if row.threadId == nil {
                TextField("Todo title", text: $editTitle, axis: .vertical)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.white)
                TextField("Notes (optional)", text: $editNote, axis: .vertical)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.errandSecondaryText)
            } else {
                Text(row.title)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.white)
                if !row.note.isEmpty {
                    Text(row.note)
                        .font(.system(size: 14))
                        .foregroundStyle(Color.errandSecondaryText)
                }
            }

            HStack(spacing: 10) {
                StatusIndicatorView(state: row.state) {
                    Task { await store.toggleManualDone(row) }
                }
                statusDescriptionText
                    .font(.system(size: 14))
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.errandCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private var statusDescriptionText: some View {
        switch row.state {
        case .idle:
            Text("Not sent to an agent yet")
                .foregroundStyle(Color.errandSecondaryText)
        case .manualDone:
            Text("Completed")
                .fontWeight(.semibold)
                .foregroundStyle(Color.white)
        case .working(let subtitle):
            Text(subtitle)
                .foregroundStyle(Color.errandSecondaryText)
        case .done(let label, let detail):
            Text(detail.map { "\(label) · \($0)" } ?? label)
                .fontWeight(.medium)
                .foregroundStyle(Color.white)
        case .needsYou(let label, let detail):
            Text(detail.map { "\(label) · \($0)" } ?? label)
                .fontWeight(.medium)
                .foregroundStyle(Color.errandAmber)
        case .waiting(let until, let detail):
            let dateStr = until.formatted(.dateTime.month(.abbreviated).day())
            Text(detail.map { "Waiting · \(dateStr) · \($0)" } ?? "Waiting · \(dateStr)")
                .foregroundStyle(Color.errandSecondaryText)
        case .failed(let detail):
            Text(detail)
                .foregroundStyle(Color(red: 0.92, green: 0.42, blue: 0.42))
        }
    }

    private var idleActionCard: some View {
        Button {
            store.updateTodo(row, title: editTitle, note: editNote)
            Task { await store.dispatchToAgent(row) }
        } label: {
            HStack(spacing: 8) {
                if row.isDispatching {
                    ProgressView().tint(.black)
                } else {
                    Image(systemName: "target")
                }
                Text(row.isDispatching ? "Starting Agent…" : "Send to Agent")
                    .fontWeight(.semibold)
            }
            .foregroundStyle(Color.black)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(row.isDispatching ? Color(white: 0.7) : Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .disabled(row.isDispatching || row.state.isWorking)
        .accessibilityIdentifier("detail-send-to-agent-button")
    }

    // MARK: - Pending Runtime Request (Question / Approval)

    private func pendingRequestCard(_ pending: PendingRequestPresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Circle().fill(Color.errandAmber).frame(width: 8, height: 8)
                Text(pending.isApproval ? approvalHeader(pending) : "Agent question")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.errandAmber)
                Spacer()
                if row.isSubmittingRequestResponse {
                    ProgressView().scaleEffect(0.8)
                }
            }

            if pending.isApproval {
                if pending.canApproveInApp {
                    if let prompt = pending.prompt, !prompt.isEmpty {
                        Text(prompt)
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(Color.white)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    if let reason = pending.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.errandSecondaryText)
                    }

                    VStack(spacing: 8) {
                        ForEach(pending.approvalOptions) { option in
                            let isDestructiveOrDecline = option.decision == "decline" || option.decision == "cancel"
                            Button {
                                Task {
                                    await store.respondToPendingRequest(
                                        row: row,
                                        requestId: pending.requestId,
                                        decision: option.decision
                                    )
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(option.label)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(isDestructiveOrDecline ? Color.white : Color.black)
                                    if let warning = option.warning, !warning.isEmpty {
                                        Text(warning)
                                            .font(.system(size: 12))
                                            .foregroundStyle(isDestructiveOrDecline ? Color.errandAmber : Color.black.opacity(0.72))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    isDestructiveOrDecline ? Color(white: 0.2) : Color.white,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                            }
                            .disabled(row.isSubmittingRequestResponse)
                        }
                    }
                } else {
                    Text("Approve in T3 Code")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.white)
                    Text("This approval request doesn't include full operation details for mobile review. Open the thread in T3 Code to inspect and approve it.")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.errandSecondaryText)
                }
            } else if !pending.questions.isEmpty {
                ForEach(pending.questions) { q in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(q.question)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Color.white)

                        if let options = q.options, !options.isEmpty {
                            ForEach(options, id: \.label) { opt in
                                let selected = questionAnswers[q.id] == opt.label
                                Button {
                                    questionAnswers[q.id] = opt.label
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(opt.label)
                                                .font(.system(size: 14, weight: .medium))
                                                .foregroundStyle(selected ? Color.black : Color.white)
                                            if let desc = opt.description, !desc.isEmpty {
                                                Text(desc)
                                                    .font(.system(size: 12))
                                                    .foregroundStyle(selected ? Color.black.opacity(0.7) : Color.errandSecondaryText)
                                            }
                                        }
                                        Spacer()
                                        if selected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 12, weight: .bold))
                                                .foregroundStyle(Color.black)
                                        }
                                    }
                                    .padding(10)
                                    .background(selected ? Color.white : Color(white: 0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .disabled(row.isSubmittingRequestResponse)
                            }
                        } else {
                            TextField("Your answer…", text: answerBinding(for: q.id))
                                .padding(10)
                                .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }

                Button("Submit Answer") {
                    Task {
                        await store.respondToPendingRequest(row: row, requestId: pending.requestId, answers: questionAnswers)
                    }
                }
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.errandAmber, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .disabled(row.isSubmittingRequestResponse)
            }
        }
        .padding(16)
        .background(Color.errandCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.errandAmber.opacity(0.45), lineWidth: 1)
        }
    }

    private func approvalHeader(_ pending: PendingRequestPresentation) -> String {
        if let appName = pending.appName, !appName.isEmpty {
            return "Approval needed · \(appName)"
        }
        return "Approval needed · \(pending.kind)"
    }

    private func answerBinding(for questionId: String) -> Binding<String> {
        Binding(
            get: { questionAnswers[questionId] ?? "" },
            set: { questionAnswers[questionId] = $0 }
        )
    }

    // MARK: - Conversation

    private var conversationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if row.messages.isEmpty {
                Text(row.state.isWorking ? "Agent is working…" : "No messages yet.")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.errandSecondaryText)
                    .padding(.horizontal, 4)
            } else {
                ForEach(row.messages) { msg in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(msg.role == .user ? "You" : "Agent")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(msg.role == .user ? Color.errandSecondaryText : Color.white.opacity(0.7))
                            .textCase(.uppercase)

                        Text(LocalizedStringKey(msg.text))
                            .font(.system(size: 15))
                            .foregroundStyle(Color.white)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(
                        msg.role == .user ? Color(white: 0.12) : Color.errandCard,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .accessibilityIdentifier(msg.role == .assistant ? "assistant-message" : "user-message")
                }
            }
        }
    }

    // MARK: - Reply Bar

    private var replyBar: some View {
        HStack(spacing: 10) {
            TextField("Reply to agent…", text: $replyText, axis: .vertical)
                .lineLimit(1...4)
                .font(.system(size: 15))
                .foregroundStyle(Color.white)
                .accessibilityIdentifier("detail-reply-field")

            Button {
                let text = replyText
                replyText = ""
                Task { await store.sendReply(to: row, text: text) }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(canSendReply ? Color.black : Color(white: 0.45))
                    .frame(width: 30, height: 30)
                    .background(canSendReply ? Color.white : Color(white: 0.18), in: Circle())
            }
            .disabled(!canSendReply)
            .accessibilityLabel("Send reply")
            .accessibilityIdentifier("detail-reply-send-button")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.errandCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.black)
    }

    private var canSendReply: Bool {
        !row.isDispatching && !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
