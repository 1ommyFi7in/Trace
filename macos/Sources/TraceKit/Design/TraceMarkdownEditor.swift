import AppKit
import SwiftUI

struct TraceMarkdownEditor: View {
    @Binding var text: String
    let label: String
    var minHeight: CGFloat = 76
    var compact = false
    var focus: Binding<Bool>? = nil
    var accessibilityID: String? = nil
    var placeholder: String? = nil
    var focusChanged: ((Bool) -> Void)? = nil
    var onEscape: (() -> Void)? = nil
    var showsToolbarLabels = false

    @State private var editor = EditorReference()
    @State private var preview = false
    @State private var isFocused = false

    private var identifier: String { accessibilityID ?? label }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if showsToolbarLabels {
                ViewThatFits(in: .horizontal) {
                    labeledToolbar.fixedSize()
                    toolbar
                }
            } else {
                toolbar
            }
            ZStack(alignment: .topLeading) {
                TraceMarkdownSource(text: $text, label: label, identifier: identifier,
                                    editor: editor, focus: focus, isFocused: $isFocused, preview: preview,
                                    onEscape: onEscape)
                    .opacity(preview ? 0 : 1)
                    .accessibilityHidden(preview)
                if preview {
                    ScrollView {
                        TraceMarkdownPreview(source: text)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityIdentifier("markdown-rendered-" + identifier)
                    .smokeRenderedLabel("markdown-rendered-" + identifier)
                } else if text.isEmpty, let placeholder {
                    Text(placeholder)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: minHeight)
        }
        .padding(4)
        .traceAction()
        .traceEditor(focused: isFocused && !preview)
        .onChange(of: isFocused) { _, focused in focusChanged?(focused) }
    }

    private var labeledToolbar: some View {
        HStack(spacing: 8) {
            Button("Редактирование") { setPreview(false) }
                .disabled(!preview)
            Button("Предпросмотр") { setPreview(true) }
                .disabled(preview)
                .accessibilityIdentifier("markdown-preview-" + identifier)
                .smokeRenderedLabel("markdown-preview-" + identifier)
            if !preview {
                Button("Полужирный") { apply(.bold) }.help(TraceMarkdownCommand.bold.help)
                Button("Ссылка") { apply(.link) }
                Button("Список", systemImage: "checkmark") { apply(.checklist) }
                formatMenu([.italic, .heading, .bullets, .numbered, .code])
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .controlSize(.regular)
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
    }

    private var toolbar: some View {
        HStack(spacing: 5) {
            if !preview {
                if compact {
                    formatMenu(TraceMarkdownCommand.allCases)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 3) {
                            formatButton(.bold)
                            formatButton(.italic)
                            formatButton(.heading)
                            formatButton(.bullets)
                            formatButton(.checklist)
                            formatMenu([.numbered, .code, .link])
                        }
                        .fixedSize()
                        formatMenu(TraceMarkdownCommand.allCases)
                    }
                }
            }
            Spacer(minLength: 0)
            let title = preview ? "Редактировать Markdown" : "Предпросмотр Markdown"
            Button(title, systemImage: preview ? "pencil" : "eye") {
                setPreview(!preview)
            }
            .labelStyle(.iconOnly)
            .help(title)
            .accessibilityIdentifier("markdown-preview-" + identifier)
            .smokeRenderedLabel("markdown-preview-" + identifier)
        }
        .controlSize(.small)
        .padding(.horizontal, 4)
        .padding(.top, 3)
    }

    private func setPreview(_ value: Bool) {
        preview = value
        if preview {
            if editor.view?.window?.firstResponder === editor.view {
                editor.view?.window?.makeFirstResponder(nil)
            }
        } else {
            editor.view?.requestInitialFocus = true
        }
    }

    private func formatMenu(_ commands: [TraceMarkdownCommand]) -> some View {
        Menu {
            ForEach(commands, id: \.self) { command in
                formatButton(command).labelStyle(.titleAndIcon)
            }
        } label: {
            Label("Форматирование Markdown", systemImage: "textformat")
                .labelStyle(.iconOnly)
        }
        .fixedSize()
        .traceMenuAction()
        .help("Форматирование Markdown")
    }

    private func apply(_ command: TraceMarkdownCommand) {
        editor.view?.window?.makeFirstResponder(editor.view)
        editor.view?.apply(command)
    }

    private func formatButton(_ command: TraceMarkdownCommand) -> some View {
        Button(command.label, systemImage: command.symbol) { apply(command) }
        .labelStyle(.iconOnly)
        .help(command.help)
    }

    fileprivate final class EditorReference {
        weak var view: TraceMarkdownTextView?
    }
}

final class TraceMarkdownTextView: NSTextView {
    var requestInitialFocus = false
    var onEscape: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        requestFocusIfNeeded()
    }

    func requestFocusIfNeeded() {
        guard requestInitialFocus, isEditable, let window else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, self.requestInitialFocus, self.isEditable else { return }
            self.requestInitialFocus = false
            window.makeFirstResponder(self)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if window?.firstResponder === self, isEditable, modifiers == .command, !hasMarkedText() {
            if let command = Self.formattingShortcut(for: event) {
                apply(command)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.keyCode == 53, modifiers.isEmpty, !hasMarkedText(), let onEscape {
            onEscape()
        } else {
            super.keyDown(with: event)
        }
    }

    static func formattingShortcut(for event: NSEvent) -> TraceMarkdownCommand? {
        // Prefer the Latin mnemonic on layouts that provide it. Fall back to the
        // physical ANSI positions when a non-Latin layout supplies another character.
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "b": return .bold
        case "i": return .italic
        default: break
        }
        let character = event.charactersIgnoringModifiers ?? ""
        guard character.isEmpty || !character.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        switch event.keyCode {
        case 11: return .bold
        case 34: return .italic
        default: return nil
        }
    }

    func apply(_ command: TraceMarkdownCommand) {
        guard isEditable, !hasMarkedText() else { return }
        breakUndoCoalescing()
        let edit = command.edit(string, selection: selectedRange())
        insertText(edit.replacement, replacementRange: edit.range)
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
        breakUndoCoalescing()
    }

    func replaceSource(_ source: String) {
        guard string != source else { return }
        breakUndoCoalescing()
        let previousSelection = selectedRange()
        string = source
        undoManager?.removeAllActions()
        let length = source.utf16.count
        let start = min(previousSelection.location, length)
        setSelectedRange(NSRange(location: start, length: min(previousSelection.length, length - start)))
    }
}

private struct TraceMarkdownSource: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let identifier: String
    let editor: TraceMarkdownEditor.EditorReference
    var focus: Binding<Bool>?
    @Binding var isFocused: Bool
    let preview: Bool
    var onEscape: (() -> Void)?
    @Environment(\.isEnabled) private var enabled

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let view = TraceMarkdownTextView(frame: CGRect(origin: .zero, size: scroll.contentSize))
        view.delegate = context.coordinator
        view.font = .systemFont(ofSize: 14)
        view.textColor = .labelColor
        view.insertionPointColor = .labelColor
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 5, height: 8)
        view.isRichText = false
        view.importsGraphics = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.allowsUndo = true
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        editor.view = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? TraceMarkdownTextView else { return }
        context.coordinator.parent = self
        view.setAccessibilityLabel(label)
        view.setAccessibilityIdentifier(identifier)
        view.setAccessibilityHidden(preview)
        view.onEscape = onEscape
        view.isEditable = enabled && !preview
        view.isSelectable = !preview
        view.replaceSource(text)
        let requestFocus = focus?.wrappedValue == true
        if requestFocus && !context.coordinator.previousFocusRequest {
            view.requestInitialFocus = true
        }
        context.coordinator.previousFocusRequest = requestFocus
        view.requestFocusIfNeeded()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TraceMarkdownSource
        var previousFocusRequest = false
        let undo = UndoManager()
        init(parent: TraceMarkdownSource) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, parent.text != view.string else { return }
            parent.text = view.string
        }

        func textDidBeginEditing(_ notification: Notification) {
            updateFocus(true)
        }

        func textDidEndEditing(_ notification: Notification) {
            updateFocus(false)
        }

        private func updateFocus(_ focused: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.isFocused = focused
                if !focused { self.parent.focus?.wrappedValue = false }
            }
        }
    }
}

struct TraceMarkdownPreview: View {
    let source: String

    var body: some View {
        if source.isEmpty {
            Text("Нет текста для предпросмотра")
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(TraceMarkdown.blocks(source).enumerated()), id: \.offset) { _, block in
                    content(block)
                }
            }
            .textSelection(.enabled)
        }
    }

    @ViewBuilder private func content(_ block: TraceMarkdown.Block) -> some View {
        switch block {
        case let .heading(level, text):
            inline(text).font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .accessibilityAddTraits(.isHeader)
        case let .list(marker, text):
            HStack(alignment: .firstTextBaseline) {
                Text(marker).foregroundStyle(.secondary)
                inline(text)
            }
        case let .task(checked, text):
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: checked ? "checkmark.square" : "square")
                    .accessibilityLabel(checked ? "Выполнено" : "Не выполнено")
                    .foregroundStyle(.secondary)
                inline(text)
            }
        case let .quote(text):
            HStack(alignment: .firstTextBaseline) {
                Text("▎").foregroundStyle(.secondary).accessibilityHidden(true)
                inline(text).foregroundStyle(.secondary)
            }
        case let .code(text):
            Text(verbatim: text).font(.system(.callout, design: .monospaced))
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: TraceRadius.row, style: .continuous))
        case let .text(text):
            inline(text)
        case .space:
            Color.clear.frame(height: 2).accessibilityHidden(true)
        }
    }

    private func inline(_ text: String) -> some View {
        let rendered = TraceMarkdown.inline(text)
        return Text(rendered).smokeRenderedLabel(String(rendered.characters))
    }
}
