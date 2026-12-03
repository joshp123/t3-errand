import ErrandCore
import SwiftUI
import UIKit

/// Pull-to-Agent row matching Ben Louis's interaction:
/// - Direction-locked UIPanGestureRecognizer (`gestureRecognizerShouldBegin`) ensures vertical
///   ScrollView scrolling works natively with zero interference even with 10+ rows.
/// - Dragging right exposes an edge-attached solid white "Agent" panel with rubber-band damping
///   past 88pt, fires a solid haptic on arming, and springs back on release to dispatch the agent.
struct SwipeableTodoRow: View {
    let row: TodoRowModel
    let isLast: Bool
    let onPullToAgent: () -> Void
    let onTapRow: () -> Void
    let onTapCircle: () -> Void
    let onStopAgent: () -> Void
    let onDelete: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var isArmed: Bool = false
    @State private var armHapticTrigger: Int = 0

    private let armThreshold: CGFloat = 88
    private let maxLinearPull: CGFloat = 96

    var body: some View {
        ZStack(alignment: .leading) {
            // Solid white edge-attached "Agent" pull surface
            if dragOffset > 0 {
                AgentPullSurface(width: dragOffset, isArmed: isArmed)
                    .accessibilityIdentifier("agent-pull-surface-\(row.id.uuidString)")
            }

            // Main row content sliding smoothly alongside the white surface
            rowContent
                .background(Color.errandCard)
                .offset(x: dragOffset)
        }
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            if dragOffset == 0 {
                onTapRow()
            }
        }
        .gesture(
            RightPullPanGesture(
                isEnabled: row.state.canPullToAgent && !row.isDispatching,
                onChanged: handlePanChanged,
                onEnded: handlePanEnded
            )
        )
        .sensoryFeedback(.impact(flexibility: .solid, intensity: 0.72), trigger: armHapticTrigger)
        .contextMenu {
            if row.state.canPullToAgent && !row.isDispatching {
                Button {
                    onPullToAgent()
                } label: {
                    Label(row.threadId == nil ? "Send to Agent" : "Retry with Agent", systemImage: "target")
                }
            }
            if row.state.isWorking {
                Button {
                    onStopAgent()
                } label: {
                    Label("Stop Agent", systemImage: "stop.circle")
                }
            }
            Button {
                onTapRow()
            } label: {
                Label("Open Details", systemImage: "text.bubble")
            }
            Button {
                onTapCircle()
            } label: {
                Label(row.state.isDone ? "Reopen" : "Mark Done", systemImage: row.state.isDone ? "arrow.uturn.backward" : "checkmark.circle")
            }
            Divider()
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .overlay(alignment: .bottom) {
            if !isLast {
                Rectangle()
                    .fill(Color.errandSeparator)
                    .frame(height: 0.5)
                    .padding(.leading, 18)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("todo-row-\(row.title)")
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: 14) {
            StatusIndicatorView(state: row.state, onTapCircle: onTapCircle)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(Color.white)
                    .lineLimit(2)

                subtitleView
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: row.state)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
    }

    @ViewBuilder
    private var subtitleView: some View {
        switch row.state {
        case .idle, .manualDone:
            if !row.note.isEmpty {
                Text(row.note)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.errandSecondaryText)
                    .lineLimit(1)
            }

        case .working(let subtitle):
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(Color.errandSecondaryText)
                .lineLimit(1)

        case .done(let label, let detail):
            doneSubtitle(label: label, detail: detail)
                .font(.system(size: 13))
                .lineLimit(1)

        case .needsYou(let label, let detail):
            needsYouSubtitle(label: label, detail: detail)
                .font(.system(size: 13))
                .lineLimit(1)

        case .waiting(let until, let detail):
            waitingSubtitle(until: until, detail: detail)
                .font(.system(size: 13))
                .foregroundStyle(Color.errandSecondaryText)
                .lineLimit(1)

        case .failed(let detail):
            Text(detail)
                .font(.system(size: 13))
                .foregroundStyle(Color(red: 0.92, green: 0.42, blue: 0.42))
                .lineLimit(1)
        }
    }

    private func doneSubtitle(label: String, detail: String?) -> Text {
        let head = Text(label)
            .fontWeight(.semibold)
            .foregroundStyle(Color.white)
        if let detail, !detail.isEmpty {
            return head + Text(" · \(detail)").foregroundStyle(Color.errandSecondaryText)
        }
        return head
    }

    private func needsYouSubtitle(label: String, detail: String?) -> Text {
        let head = Text(label)
            .fontWeight(.semibold)
            .foregroundStyle(Color.errandAmber)
        if let detail, !detail.isEmpty {
            return head + Text(" · \(detail)").foregroundStyle(Color.errandAmber.opacity(0.9))
        }
        return head
    }

    private func waitingSubtitle(until: Date, detail: String?) -> Text {
        let formattedDate = until.formatted(.dateTime.month(.abbreviated).day())
        let head = Text("Waiting · \(formattedDate)")
            .fontWeight(.medium)
            .foregroundStyle(Color(white: 0.64))
        if let detail, !detail.isEmpty {
            return head + Text(" · \(detail)").foregroundStyle(Color.errandSecondaryText)
        }
        return head
    }

    private func handlePanChanged(_ translationX: CGFloat) {
        let raw = max(0, translationX)
        let damped: CGFloat
        if raw <= maxLinearPull {
            damped = raw
        } else {
            damped = maxLinearPull + (raw - maxLinearPull) * 0.28
        }
        dragOffset = damped

        let nowArmed = damped >= armThreshold
        if nowArmed != isArmed {
            isArmed = nowArmed
            if nowArmed {
                armHapticTrigger += 1
            }
        }
    }

    private func handlePanEnded() {
        let shouldTrigger = isArmed
        withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
            dragOffset = 0
            isArmed = false
        }
        if shouldTrigger {
            onPullToAgent()
        }
    }
}

private struct AgentPullSurface: View {
    let width: CGFloat
    let isArmed: Bool

    var body: some View {
        let revealProgress = min(1, max(0, (width - 30) / 42))

        ZStack {
            Color.white
            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .strokeBorder(Color.black, lineWidth: 1.75)
                        .frame(width: 21, height: 21)
                    Circle()
                        .fill(Color.black)
                        .frame(width: 5.5, height: 5.5)
                }
                .scaleEffect(isArmed ? 1.08 : 0.94)
                .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isArmed)

                Text("Agent")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.black)
            }
            .opacity(revealProgress)
        }
        .frame(width: max(0, width))
        .frame(maxHeight: .infinity)
    }
}

// MARK: - Direction-locked UIPanGestureRecognizer wrapper

private struct RightPullPanGesture: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onChanged: (CGFloat) -> Void
    let onEnded: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled: Bool = true

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isEnabled, let pan = gestureRecognizer as? UIPanGestureRecognizer else {
                return false
            }
            let velocity = pan.velocity(in: pan.view)
            // Only begin for deliberate rightward horizontal drags; vertical drags pass straight to ScrollView
            return velocity.x > 0 && abs(velocity.x) > abs(velocity.y) * 1.4
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        let coord = Coordinator()
        coord.isEnabled = isEnabled
        return coord
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        context.coordinator.isEnabled = isEnabled
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let tx = recognizer.translation(in: recognizer.view).x
        switch recognizer.state {
        case .began, .changed:
            onChanged(tx)
        case .ended, .cancelled, .failed:
            onEnded()
        default:
            break
        }
    }
}
