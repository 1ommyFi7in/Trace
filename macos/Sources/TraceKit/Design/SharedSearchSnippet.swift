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
        let leadLimit = 14
        let tailLimit = 70
        let head = lineBefore.count > leadLimit ? "…" + lineBefore.suffix(leadLimit) : lineBefore
        let tail = Self.prefix(lineAfter, limit: tailLimit)
        before = !head.isEmpty && leading.last?.isWhitespace == true ? head + " " : head
        match = Self.singleLine(value[range])
        after = !tail.isEmpty && trailing.first?.isWhitespace == true ? " " + tail : tail
    }

    private static func singleLine(_ value: Substring) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func prefix(_ value: String, limit: Int) -> String {
        value.count > limit ? String(value.prefix(limit)) + "…" : value
    }
}
