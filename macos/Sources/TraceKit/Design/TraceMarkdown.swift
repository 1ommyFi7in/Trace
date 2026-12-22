import Foundation

enum TraceMarkdownCommand: CaseIterable {
    case bold, italic, heading, bullets, numbered, checklist, code, link

    var label: String {
        switch self {
        case .bold: "Полужирный"
        case .italic: "Курсив"
        case .heading: "Заголовок"
        case .bullets: "Маркированный список"
        case .numbered: "Нумерованный список"
        case .checklist: "Список с флажками"
        case .code: "Код"
        case .link: "Ссылка"
        }
    }

    var symbol: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .heading: "textformat.size"
        case .bullets: "list.bullet"
        case .numbered: "list.number"
        case .checklist: "checklist"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        }
    }

    var help: String {
        switch self {
        case .bold: label + " (⌘B)"
        case .italic: label + " (⌘I)"
        default: label
        }
    }

    struct Edit {
        var range: NSRange
        var replacement: String
        var selection: NSRange
    }

    func edit(_ source: String, selection: NSRange) -> Edit {
        let text = source as NSString
        let selected = text.substring(with: selection)
        switch self {
        case .bold: return wrap("**", "**", in: text, selection: selection)
        case .italic: return wrap("_", "_", in: text, selection: selection)
        case .code:
            if selected.contains("\n") {
                let lines = lineRange(in: text, selection: selection)
                return wrap("```\n", "\n```", in: text, selection: lines)
            }
            return wrap("`", "`", in: text, selection: selection)
        case .link:
            let title = selected.isEmpty ? "текст ссылки" : selected
            let address = "https://"
            let location = selection.location + (selected.isEmpty ? 1 : title.utf16.count + 3)
            let length = selected.isEmpty ? title.utf16.count : address.utf16.count
            return Edit(range: selection, replacement: "[\(title)](\(address))",
                        selection: NSRange(location: location, length: length))
        case .heading, .bullets, .numbered, .checklist:
            let lines = lineRange(in: text, selection: selection)
            let original = text.substring(with: lines).components(separatedBy: "\n")
            let prefixes = original.indices.map { index in
                switch self {
                case .heading: "## "
                case .bullets: "- "
                case .numbered: "\(index + 1). "
                default: "- [ ] "
                }
            }
            let remove = zip(original, prefixes).allSatisfy { $0.hasPrefix($1) }
            let formatted = zip(original, prefixes).map { line, prefix in
                remove ? String(line.dropFirst(prefix.count)) : prefix + line
            }.joined(separator: "\n")
            let caret = selection.length == 0
                ? NSRange(location: lines.location + max(0, min(formatted.utf16.count,
                          selection.location - lines.location + prefixes[0].utf16.count * (remove ? -1 : 1))), length: 0)
                : NSRange(location: lines.location, length: formatted.utf16.count)
            return Edit(range: lines, replacement: formatted, selection: caret)
        }
    }

    private func lineRange(in text: NSString, selection: NSRange) -> NSRange {
        var start = 0
        var end = 0
        text.getLineStart(&start, end: nil, contentsEnd: &end, for: selection)
        return NSRange(location: start, length: end - start)
    }

    private func wrap(_ before: String, _ after: String, in text: NSString, selection: NSRange) -> Edit {
        let beforeLength = before.utf16.count
        let afterLength = after.utf16.count
        let end = NSMaxRange(selection)
        let selected = text.substring(with: selection)
        if selection.location >= beforeLength, end + afterLength <= text.length,
           text.substring(with: NSRange(location: selection.location - beforeLength, length: beforeLength)) == before,
           text.substring(with: NSRange(location: end, length: afterLength)) == after {
            let range = NSRange(location: selection.location - beforeLength,
                                length: beforeLength + selection.length + afterLength)
            return Edit(range: range, replacement: selected,
                        selection: NSRange(location: range.location, length: selection.length))
        }
        if selected.hasPrefix(before), selected.hasSuffix(after), selection.length >= beforeLength + afterLength {
            let plain = (selected as NSString).substring(with: NSRange(location: beforeLength,
                                                                       length: selection.length - beforeLength - afterLength))
            return Edit(range: selection, replacement: plain,
                        selection: NSRange(location: selection.location, length: plain.utf16.count))
        }
        return Edit(range: selection, replacement: before + selected + after,
                    selection: NSRange(location: selection.location + beforeLength, length: selection.length))
    }
}

enum TraceMarkdown {
    enum Block {
        case heading(Int, String)
        case list(String, String)
        case task(Bool, String)
        case quote(String)
        case code(String)
        case text(String)
        case space

        var isSpace: Bool {
            if case .space = self { return true }
            return false
        }
    }

    static func canonicalSource(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        if let start = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
           indentedCode(lines[start]) != nil {
            return lines[start...].joined(separator: "\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func indentedCode(_ line: String) -> String? {
        for (index, character) in line.prefix(4).enumerated() {
            switch character {
            case " " where index == 3: return String(line.dropFirst(4))
            case " ": continue
            case "\t": return String(line.dropFirst(index + 1))
            default: return nil
            }
        }
        return nil
    }

    static func blocks(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var code: [String]? = nil
        var indented: [String] = []
        var blankLines = 0
        // Normalize line breaks only for display. Editing and persistence use the source.
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if code == nil, let content = indentedCode(line), !trimmed.isEmpty,
               !indented.isEmpty || blocks.last?.isSpace != false {
                indented.append(contentsOf: repeatElement("", count: blankLines))
                blankLines = 0
                indented.append(content)
                continue
            }
            if !indented.isEmpty {
                if trimmed.isEmpty {
                    blankLines += 1
                    continue
                }
                blocks.append(.code(indented.joined(separator: "\n")))
                blocks.append(contentsOf: repeatElement(.space, count: blankLines))
                indented.removeAll()
                blankLines = 0
            }
            if trimmed.hasPrefix("```") {
                if let content = code {
                    blocks.append(.code(content.joined(separator: "\n")))
                    code = nil
                } else {
                    code = []
                }
            } else if code != nil {
                code?.append(line)
            } else {
                blocks.append(block(line, trimmed: trimmed))
            }
        }
        if let code { blocks.append(.code(code.joined(separator: "\n"))) }
        if !indented.isEmpty { blocks.append(.code(indented.joined(separator: "\n"))) }
        return blocks
    }

    private static func block(_ line: String, trimmed: String) -> Block {
        let hashes = trimmed.prefix { $0 == "#" }.count
        if (1...6).contains(hashes), trimmed.dropFirst(hashes).hasPrefix(" ") {
            return .heading(hashes, String(trimmed.dropFirst(hashes + 1)))
        }
        if trimmed.hasPrefix("> ") { return .quote(String(trimmed.dropFirst(2))) }
        if ["- ", "* ", "+ "].contains(String(trimmed.prefix(2))) {
            let item = trimmed.dropFirst(2)
            if item.hasPrefix("[ ] ") { return .task(false, String(item.dropFirst(4))) }
            if item.hasPrefix("[x] ") || item.hasPrefix("[X] ") { return .task(true, String(item.dropFirst(4))) }
            return .list("•", String(item))
        }
        let numbers = trimmed.prefix { $0.isASCII && $0.isNumber }.count
        if numbers > 0, trimmed.dropFirst(numbers).hasPrefix(". ") {
            return .list(String(trimmed.prefix(numbers + 1)), String(trimmed.dropFirst(numbers + 2)))
        }
        return trimmed.isEmpty ? .space : .text(line)
    }

    static func inline(_ text: String) -> AttributedString {
        var rendered = (try? AttributedString(markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        // Keep the visible label and alternative text, with no navigable or loadable URLs.
        let references = rendered.runs.filter { $0.link != nil || $0.imageURL != nil }.map(\.range)
        for range in references {
            rendered[range].link = nil
            rendered[range].imageURL = nil
        }
        return rendered
    }

    static func summary(_ source: String) -> AttributedString {
        var result = AttributedString()
        for (index, block) in blocks(source).enumerated() {
            if index > 0 { result.append(AttributedString("\n")) }
            switch block {
            case let .heading(_, text), let .text(text):
                result.append(inline(text))
            case let .list(marker, text):
                result.append(AttributedString(marker + " "))
                result.append(inline(text))
            case let .task(checked, text):
                result.append(AttributedString(checked ? "☑ " : "☐ "))
                result.append(inline(text))
            case let .quote(text):
                result.append(AttributedString("› "))
                result.append(inline(text))
            case let .code(text):
                var literal = AttributedString(text)
                literal.inlinePresentationIntent = .code
                result.append(literal)
            case .space:
                break
            }
        }
        return result
    }

    static func plainTitle(_ source: String, limit: Int) -> String? {
        String(summary(source).characters)
            .split(whereSeparator: \.isNewline)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
            .map { String($0.prefix(limit)) }
    }
}
