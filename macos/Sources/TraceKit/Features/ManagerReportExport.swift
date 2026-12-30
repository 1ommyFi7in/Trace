import AppKit
import CoreText
import Darwin
import UniformTypeIdentifiers

#if TRACE_RELEASE_SMOKE
@MainActor public enum ManagerReportSmokeDestination {
    public static var directory: URL?
}
#endif

enum ManagerReportFormat: String, CaseIterable, Identifiable, Sendable {
    case markdown, pdf, confluence
    var id: Self { self }

    var title: String {
        switch self {
        case .markdown: "Markdown"
        case .pdf: "PDF"
        case .confluence: "Confluence"
        }
    }

    var fileExtension: String {
        switch self {
        case .markdown: "md"
        case .pdf: "pdf"
        case .confluence: "xhtml"
        }
    }
}

enum ManagerReportExport {
    enum Failure: LocalizedError {
        case invalid, exists, cannotSave, layout

        var errorDescription: String? {
            switch self {
            case .invalid: "Введите текст отчёта объёмом до 2 МБ."
            case .exists: "Такой файл уже существует. Выберите другое имя."
            case .cannotSave: "Не удалось записать отчёт. Проверьте доступ к папке и свободное место."
            case .layout: "Не удалось разложить текст по страницам PDF."
            }
        }
    }

    @MainActor static func destination(for format: ManagerReportFormat, fileTag: String) async -> URL? {
        #if TRACE_RELEASE_SMOKE
        if let directory = ManagerReportSmokeDestination.directory {
            return directory.appendingPathComponent("Report." + format.fileExtension)
        }
        #endif
        let panel = NSSavePanel()
        panel.title = "Сохранить отчёт"
        panel.message = "Выберите новое имя файла. Существующие отчёты сохранятся."
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .data]
        panel.nameFieldStringValue = "Trace-" + fileTag + "." + format.fileExtension
        return await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }

    static func write(markdown: String, format: ManagerReportFormat, to url: URL) throws {
        guard url.isFileURL, !url.hasDirectoryPath, !url.lastPathComponent.isEmpty,
              url.pathExtension.lowercased() == format.fileExtension else { throw Failure.cannotSave }
        let bytes = try data(markdown: markdown, format: format)
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.cannotSave }
        defer { close(parent) }
        let staging = ".trace-report-" + UUID().uuidString
        let descriptor = openat(parent, staging, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Failure.cannotSave }
        defer { unlinkat(parent, staging, 0) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: bytes)
            try handle.close()
        } catch { throw Failure.cannotSave }
        // The name can become occupied after the save panel closes.
        guard renameatx_np(parent, staging, parent, url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Failure.exists : Failure.cannotSave
        }
    }

    static func data(markdown: String, format: ManagerReportFormat) throws -> Data {
        guard markdown.utf8.count <= 2 * 1024 * 1024, !markdown.utf8.contains(0),
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
        switch format {
        case .markdown: return Data(markdown.utf8)
        case .pdf: return try pdf(TraceMarkdown.blocks(markdown))
        case .confluence: return Data(storage(TraceMarkdown.blocks(markdown)).utf8)
        }
    }

    private static func escaped(_ value: String) -> String {
        let safe = value.unicodeScalars.filter {
            $0.value == 9 || $0.value == 10 || $0.value == 13 ||
                ($0.value >= 32 && $0.value != 0xfffe && $0.value != 0xffff)
        }
        return String(safe).replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func inlineXHTML(_ source: String) -> String {
        let text = TraceMarkdown.inline(source)
        return text.runs.map { run in
            var value = escaped(String(text.characters[run.range]))
            if let style = run.inlinePresentationIntent {
                if style.contains(.code) { value = "<code>" + value + "</code>" }
                if style.contains(.stronglyEmphasized) { value = "<strong>" + value + "</strong>" }
                if style.contains(.emphasized) { value = "<em>" + value + "</em>" }
            }
            return value
        }.joined()
    }

    // Confluence storage fragment. Only fixed tags, never raw HTML from the source.
    private static func storage(_ blocks: [TraceMarkdown.Block]) -> String {
        var lines = [String]()
        var list: String?
        func switchList(_ next: String?) {
            guard next != list else { return }
            if let list { lines.append("</" + list + ">") }
            if let next { lines.append("<" + next + ">") }
            list = next
        }
        for block in blocks {
            switch block {
            case .list(let marker, let text):
                switchList(marker == "•" ? "ul" : "ol")
                lines.append("<li>" + inlineXHTML(text) + "</li>")
                continue
            case .task(let done, let text):
                switchList("ul")
                lines.append("<li>" + (done ? "☑ " : "☐ ") + inlineXHTML(text) + "</li>")
                continue
            default: switchList(nil)
            }
            switch block {
            case .heading(let level, let text):
                lines.append("<h\(level)>" + inlineXHTML(text) + "</h\(level)>")
            case .quote(let text): lines.append("<blockquote><p>" + inlineXHTML(text) + "</p></blockquote>")
            case .code(let text): lines.append("<pre>" + escaped(text) + "</pre>")
            case .text(let text): lines.append("<p>" + inlineXHTML(text) + "</p>")
            case .task, .list, .space: break
            }
        }
        switchList(nil)
        return lines.joined(separator: "\n") + "\n"
    }

    private static func pdf(_ blocks: [TraceMarkdown.Block]) throws -> Data {
        let body = NSMutableAttributedString()
        let navy = NSColor(srgbRed: 0.09, green: 0.16, blue: 0.27, alpha: 1)
        let blue = NSColor(srgbRed: 0.09, green: 0.28, blue: 0.60, alpha: 1)
        for block in blocks {
            var font = NSFont.systemFont(ofSize: 11)
            var color = navy
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 3
            paragraph.paragraphSpacing = 5
            paragraph.lineBreakMode = .byWordWrapping
            switch block {
            case .space: continue
            case .heading(let level, _):
                font = NSFont.systemFont(ofSize: level == 1 ? 22 : level == 2 ? 15 : 12, weight: .semibold)
                paragraph.paragraphSpacingBefore = 9
                color = level == 1 ? navy : blue
            case .code: font = .monospacedSystemFont(ofSize: 10, weight: .regular)
            case .list, .task: paragraph.headIndent = 15
            case .quote: paragraph.headIndent = 10
            case .text: break
            }
            let content: String
            switch block {
            case .heading(_, let text), .text(let text): content = plain(text)
            case .code(let text): content = text
            case .quote(let text): content = "› " + plain(text)
            case .list(let marker, let text): content = marker + " " + plain(text)
            case .task(let done, let text): content = (done ? "☑ " : "☐ ") + plain(text)
            case .space: continue
            }
            body.append(NSAttributedString(string: content + "\n", attributes: [
                .font: font, .foregroundColor: color, .paragraphStyle: paragraph,
            ]))
        }
        var page = CGRect(x: 0, y: 0, width: 595, height: 842)
        let buffer = NSMutableData()
        guard body.length > 0, let consumer = CGDataConsumer(data: buffer),
              let context = CGContext(consumer: consumer, mediaBox: &page, nil) else { throw Failure.layout }
        let framesetter = CTFramesetterCreateWithAttributedString(body)
        let path = CGPath(rect: page.insetBy(dx: 48, dy: 56), transform: nil)
        var start = 0
        var number = 1
        while start < body.length {
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: start, length: 0), path, nil)
            let count = CTFrameGetVisibleStringRange(frame).length
            guard count > 0 else { context.closePDF(); throw Failure.layout }
            context.beginPDFPage(nil)
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
            let footer = NSAttributedString(string: "Trace    /    \(number)", attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .medium), .foregroundColor: blue,
            ])
            context.textPosition = CGPoint(x: 48, y: 29)
            CTLineDraw(CTLineCreateWithAttributedString(footer), context)
            context.endPDFPage()
            start += count
            number += 1
        }
        context.closePDF()
        return buffer as Data
    }

    private static func plain(_ source: String) -> String {
        String(TraceMarkdown.inline(source).characters)
    }
}
