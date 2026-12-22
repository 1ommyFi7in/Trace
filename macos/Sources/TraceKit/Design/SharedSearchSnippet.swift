import Foundation

struct SharedSearchSnippet {
    let before: String
    let match: String
    let after: String

    init(_ value: String, query: String) {
        guard !query.isEmpty, let range = value.range(of: query, options: [.caseInsensitive, .literal]) else {
            let line = Self.singleLine(value[...])
            before = Self.prefix(line, limit: 105)
            match = ""
            after = ""
            return
        }

        let leading = value[..<range.lowerBound]
        let trailing = value[range.upperBound...]
        let lineBefore = Self.singleLine(leading)
        let lineAfter = Self.singleLine(trailing)
        let head = Self.leadingContext(lineBefore)
        let tail = Self.prefix(lineAfter, limit: 70)
        before = !head.isEmpty && leading.last?.isWhitespace == true ? head + " " : head
        match = Self.singleLine(value[range])
        after = !tail.isEmpty && trailing.first?.isWhitespace == true ? " " + tail : tail
    }

    private static func singleLine(_ value: Substring) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func leadingContext(_ value: String) -> String {
        let preferredLength = 14
        guard value.count > preferredLength else { return value }

        let preferred = value.suffix(preferredLength)
        if value[value.index(before: preferred.startIndex)] == " " { return "…" + preferred }
        if let boundary = preferred.firstIndex(of: " ") {
            return "…" + value[value.index(after: boundary)...]
        }
        return "…" + preferred
    }

    private static func prefix(_ value: String, limit: Int) -> String {
        value.count > limit ? String(value.prefix(limit)) + "…" : value
    }
}
