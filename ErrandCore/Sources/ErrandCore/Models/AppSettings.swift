import Foundation

public enum T3RuntimeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case fullAccess = "full-access"
    case approvalRequired = "approval-required"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .fullAccess: return "Full Access"
        case .approvalRequired: return "Approval Required"
        }
    }
}

public enum PromptTemplate {
    public static let defaultTemplate = """
    Handle this todo item: {{todo}}
    {{notes}}

    First, gather relevant context from whatever surfaces and tools you have available in this environment (such as email/Gmail, OpenTrawl, calendar, notes, local project files, or web search).

    Surface the key facts and options clearly. Never send external messages, emails, bookings, payments, or take irreversible external actions unless explicitly authorized — stop and ask me instead.
    """

    public static let statusCallbackFooter = """
    [Errand status updates]
    A person will also read your chat reply in T3 Code — write a normal, concise reply for them.
    Use `t3_submit_output` to keep their mobile todo list updated (you may call it multiple times during this run):
    - As you start or switch steps, call it with state="working", a brief label (e.g. "Checking options"), and optional short detail.
    - Before finishing, call it with your final state:
      - state="done" when the task is actually complete (label: 1–2 word outcome like "Booked", "Canceled", "Sent"; detail: key facts).
      - state="needs_you" when you need a decision, approval, or missing info from the user (label: "Needs you"; detail: what is needed).
    """

    public static let outputSchema: [String: JSONValue] = [
        "type": .string("object"),
        "required": .array([.string("state"), .string("label")]),
        "additionalProperties": .bool(false),
        "properties": .object([
            "state": .object([
                "type": .string("string"),
                "enum": .array([.string("working"), .string("done"), .string("needs_you")]),
            ]),
            "label": .object([
                "type": .string("string"),
                "maxLength": .int(32),
            ]),
            "detail": .object([
                "type": .string("string"),
                "maxLength": .int(96),
            ]),
        ]),
    ]

    public static func render(template: String, title: String, note: String) -> String {
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let noteReplacement = trimmedNote.isEmpty ? "" : "Notes: \(trimmedNote)"

        var body = template
            .replacingOccurrences(of: "{{todo}}", with: title.trimmingCharacters(in: .whitespacesAndNewlines))
            .replacingOccurrences(of: "{{notes}}", with: noteReplacement)

        // Collapse blank lines left when {{notes}} is empty
        while body.contains("\n\n\n") {
            body = body.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)

        return "\(body)\n\n\(statusCallbackFooter)"
    }
}
