import ErrandCore
import SwiftUI

struct StatusIndicatorView: View {
    let state: AgentRowState
    let onTapCircle: () -> Void

    var body: some View {
        Button(action: onTapCircle) {
            ZStack {
                switch state {
                case .idle:
                    Circle()
                        .strokeBorder(Color(white: 0.34), lineWidth: 1.5)

                case .working:
                    WorkingSpinnerIcon()

                case .done, .manualDone:
                    Circle()
                        .fill(Color.white)
                        .overlay {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color.black)
                        }
                        .transition(.scale(scale: 0.7).combined(with: .opacity))

                case .needsYou:
                    Circle()
                        .strokeBorder(Color.errandAmber, lineWidth: 1.75)
                        .overlay {
                            Circle()
                                .fill(Color.errandAmber)
                                .frame(width: 6, height: 6)
                        }
                        .transition(.scale(scale: 0.8).combined(with: .opacity))

                case .waiting:
                    Circle()
                        .strokeBorder(Color(white: 0.44), lineWidth: 1.5)
                        .overlay {
                            Image(systemName: "clock")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(white: 0.56))
                        }

                case .failed:
                    Circle()
                        .strokeBorder(Color(red: 0.92, green: 0.32, blue: 0.32), lineWidth: 1.5)
                        .overlay {
                            Image(systemName: "exclamationmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(Color(red: 0.92, green: 0.32, blue: 0.32))
                        }
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: state)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        switch state {
        case .idle: return "Mark complete"
        case .manualDone, .done: return "Completed"
        case .working: return "Agent working"
        case .needsYou: return "Needs your input"
        case .waiting: return "Waiting"
        case .failed: return "Failed"
        }
    }
}

private struct WorkingSpinnerIcon: View {
    var body: some View {
        TimelineView(.animation) { context in
            let angle = context.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.1) / 1.1 * 360.0

            ZStack {
                Circle()
                    .strokeBorder(Color(white: 0.24), lineWidth: 1.5)

                Circle()
                    .trim(from: 0.0, to: 0.26)
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                    .rotationEffect(.degrees(angle - 90))

                Circle()
                    .fill(Color.white)
                    .frame(width: 5, height: 5)
            }
        }
    }
}

extension Color {
    static let errandBackground = Color.black
    static let errandCard = Color(red: 0.085, green: 0.085, blue: 0.095)
    static let errandSeparator = Color(white: 0.16)
    static let errandSecondaryText = Color(white: 0.52)
    static let errandAmber = Color(red: 0.96, green: 0.62, blue: 0.05)
}
