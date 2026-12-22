import SwiftUI

extension TraceEntry {
    var presentation: (title: String, symbol: String, tint: Color) {
        EntryPresentation.presentation(kind)
    }
}

enum EntryPresentation {
    static func presentation(_ kind: String?) -> (title: String, symbol: String, tint: Color) {
        switch kind {
        case "action": ("Действие", "checkmark.circle", .blue)
        case "waiting": ("Ожидание", "clock", .orange)
        case "decision": ("Решение", "checkmark.seal", .teal)
        case "meeting": ("Встреча", "person.2", .indigo)
        case "risk": ("Риск", "exclamationmark.triangle", .orange)
        case "feedback": ("Обратная связь", "text.bubble", .purple)
        case "goal": ("Цель", "target", .teal)
        default: ("Входящая", "tray", .blue)
        }
    }
}
