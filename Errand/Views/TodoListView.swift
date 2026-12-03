import ErrandCore
import SwiftUI

struct TodoListView: View {
    let store: TodoStore

    @State private var selectedRow: TodoRowModel?
    @State private var showingSettings: Bool = false
    @State private var newTitle: String = ""
    @State private var newNote: String = ""
    @State private var showNoteField: Bool = false
    @FocusState private var composeFocused: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.errandBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 18)
                    .padding(.top, 8)

                headerRow
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 16)

                if let banner = activeBanner {
                    bannerView(banner)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }

                ScrollView {
                    VStack(spacing: 0) {
                        if store.rows.isEmpty {
                            emptyCard
                        } else {
                            todoCard
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 110)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await store.connectIfConfigured()
                }
                .accessibilityIdentifier("todo-scroll-view")
            }

            quickAddBar
        }
        .preferredColorScheme(.dark)
        .sensoryFeedback(.success, trigger: store.completedEventCounter)
        .sensoryFeedback(.warning, trigger: store.needsYouEventCounter)
        .sheet(item: $selectedRow) { row in
            TodoDetailSheet(store: store, row: row)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingSettings) {
            SettingsSheet(store: store)
        }
    }

    // MARK: - Top Chrome

    private var topBar: some View {
        HStack {
            if let project = store.selectedProject, store.connectionStatus.isConnected {
                Menu {
                    ForEach(store.projects) { proj in
                        Button {
                            store.selectedProjectId = proj.id
                        } label: {
                            if proj.id == project.id {
                                Label(proj.title, systemImage: "checkmark")
                            } else {
                                Text(proj.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                        Text(project.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(white: 0.85))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.errandSecondaryText)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.errandCard, in: Capsule())
                }
                .accessibilityIdentifier("project-picker-menu")
            } else {
                Button {
                    showingSettings = true
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(connectionDotColor)
                            .frame(width: 7, height: 7)
                        Text(connectionPillTitle)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color(white: 0.78))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.errandCard, in: Capsule())
                }
                .accessibilityIdentifier("connect-pill-button")
            }

            Spacer()

            Button {
                showingSettings = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 34, height: 34)
                    .background(Color.errandCard, in: Circle())
            }
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("settings-button")
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("To do")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(Color.white)

            Text("\(store.unfinishedCount)")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(white: 0.62))
                .contentTransition(.numericText(countsDown: true))
                .animation(.snappy(duration: 0.28), value: store.unfinishedCount)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(white: 0.16), in: Capsule())
                .accessibilityIdentifier("unfinished-count-badge")

            Spacer()
        }
    }

    // MARK: - Cards

    private var todoCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(store.rows.enumerated()), id: \.element.id) { index, row in
                SwipeableTodoRow(
                    row: row,
                    isLast: index == store.rows.count - 1,
                    onPullToAgent: {
                        Task { await store.dispatchToAgent(row) }
                    },
                    onTapRow: {
                        selectedRow = row
                    },
                    onTapCircle: {
                        Task { await store.toggleManualDone(row) }
                    },
                    onStopAgent: {
                        Task { await store.stopAgent(for: row) }
                    },
                    onDelete: {
                        store.deleteTodo(row)
                    }
                )
            }
        }
        .background(Color.errandCard)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var emptyCard: some View {
        VStack(spacing: 8) {
            Text("No todos yet")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color(white: 0.72))
            Text("Add a task below, then pull right to hand it to an agent.")
                .font(.system(size: 13))
                .foregroundStyle(Color.errandSecondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 24)
        .background(Color.errandCard, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - Banner

    private var activeBanner: String? {
        if let err = store.errorBanner, !err.isEmpty {
            return err
        }
        switch store.connectionStatus {
        case .expired(let msg): return msg
        case .error(let msg): return msg
        default: return nil
        }
    }

    private func bannerView(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.errandAmber)
                .font(.system(size: 13))
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(Color(white: 0.88))
                .lineLimit(2)
            Spacer()
            Button("Settings") {
                showingSettings = true
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.white)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Docked Quick-Add Bar

    private var quickAddBar: some View {
        VStack(spacing: 8) {
            if showNoteField {
                TextField("Optional note (e.g. By Thu, table for 6)", text: $newNote)
                    .font(.system(size: 14))
                    .foregroundStyle(Color(white: 0.8))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(white: 0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityIdentifier("new-todo-note-field")
            }

            HStack(spacing: 10) {
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        showNoteField.toggle()
                    }
                } label: {
                    Image(systemName: showNoteField ? "note.text.badge.minus" : "note.text.badge.plus")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(showNoteField ? Color.white : Color.errandSecondaryText)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Toggle note field")
                .accessibilityIdentifier("toggle-note-button")

                TextField("New to do…", text: $newTitle)
                    .font(.system(size: 16))
                    .foregroundStyle(Color.white)
                    .focused($composeFocused)
                    .submitLabel(.done)
                    .onSubmit(submitNewTodo)
                    .accessibilityIdentifier("new-todo-title-field")

                Button(action: submitNewTodo) {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(canAdd ? Color.black : Color(white: 0.45))
                        .frame(width: 32, height: 32)
                        .background(canAdd ? Color.white : Color(white: 0.18), in: Circle())
                }
                .disabled(!canAdd)
                .accessibilityLabel("Add todo")
                .accessibilityIdentifier("add-todo-button")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.errandCard, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color(white: 0.18), lineWidth: 0.5)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .padding(.top, 8)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0), Color.black.opacity(0.92), Color.black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        )
    }

    private var canAdd: Bool {
        !newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitNewTodo() {
        guard canAdd else { return }
        store.addTodo(title: newTitle, note: newNote)
        newTitle = ""
        newNote = ""
        showNoteField = false
    }

    private var connectionDotColor: Color {
        switch store.connectionStatus {
        case .connected: return .green
        case .connecting: return .errandAmber
        case .expired, .error: return .red
        case .disconnected: return Color(white: 0.4)
        }
    }

    private var connectionPillTitle: String {
        switch store.connectionStatus {
        case .connected(let label):
            return store.selectedProject == nil ? "Pick project" : label
        case .connecting: return "Connecting…"
        case .expired: return "Reconnect"
        case .error: return "Offline"
        case .disconnected: return "Connect T3"
        }
    }
}
