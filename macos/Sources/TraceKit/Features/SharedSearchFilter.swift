import Foundation

/// Shortcuts for inserting a visible filter. Only the server interprets the query.
enum SharedSearchFilter: String, CaseIterable {
    case all = ""
    case person = "человек"
    case project = "проект"
    case growth = "заявка"
    case entry = "запись"
    case action = "задача"
    case meeting = "встреча"
    case decision = "решение"
    case risk = "риск"
    case waiting = "ожидание"
    case inbox = "входящие"

    var label: String {
        switch self {
        case .all: "Все типы"
        case .person: "Люди"
        case .project: "Проекты"
        case .growth: "Заявки на Т-Рост"
        case .entry: "Все записи"
        case .action: "Задачи"
        case .meeting: "Встречи"
        case .decision: "Решения"
        case .risk: "Риски"
        case .waiting: "Ожидания"
        case .inbox: "Входящие"
        }
    }

    static func leading(in query: String) -> Self {
        let word = query.split(maxSplits: 1, whereSeparator: \.isWhitespace).first?.lowercased() ?? ""
        guard word.hasPrefix("тип:") else { return .all }
        return Self(rawValue: String(word.dropFirst(4))) ?? .all
    }

    static func removingLeadingFilter(_ query: String) -> String {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard leading(in: text) != .all else { return text }
        return String(text.drop(while: { !$0.isWhitespace }).drop(while: \.isWhitespace))
    }

    func applying(to query: String) -> String {
        let terms = Self.removingLeadingFilter(query)
        return self == .all ? terms : "тип:\(rawValue) " + terms
    }

    /// Prefer the full literal. For operators, highlight a positive phrase or word
    /// present in the snippet. Stem-only matches stay in the context returned by Go.
    static func highlight(in value: String, query: String) -> Range<String.Index>? {
        let text = removingLeadingFilter(query)
        guard !text.isEmpty else { return nil }
        let options: String.CompareOptions = [.caseInsensitive, .literal]
        if let range = value.range(of: text, options: options) { return range }
        let pieces = text.split(separator: "\"", omittingEmptySubsequences: false)
        if pieces.count > 1 {
            for index in stride(from: 1, to: pieces.count - 1, by: 2)
                where !pieces[index - 1].hasSuffix("-") && !pieces[index].isEmpty {
                if let range = value.range(of: String(pieces[index]), options: options) { return range }
            }
        }
        for (index, piece) in pieces.enumerated() where index.isMultiple(of: 2) {
            for word in piece.split(whereSeparator: \.isWhitespace) {
                guard !word.hasPrefix("-"), !word.lowercased().hasPrefix("тип:"),
                      word.allSatisfy({ $0.isLetter || $0.isNumber }) else { continue }
                if let range = value.range(of: String(word), options: options) { return range }
            }
        }
        return nil
    }
}
