import AppKit
import SwiftUI

enum TracePaletteCommand: Hashable {
    case section(WorkspaceSection)
    case newEntry
    case refresh

    static let all = WorkspaceSection.commonGroups.flatMap { $0 }.map(Self.section) + [.newEntry, .refresh]

    var title: String {
        switch self {
        case .section(let section): section.title
        case .newEntry: "Новая запись"
        case .refresh: "Повторить подключение"
        }
    }

    var symbol: String {
        switch self {
        case .section(let section): section.symbol
        case .newEntry: "square.and.pencil"
        case .refresh: "arrow.clockwise"
        }
    }

    var tint: Color {
        switch self {
        case .section(let section): TraceTheme.tint(for: section)
        case .newEntry: .indigo
        case .refresh: .teal
        }
    }

    var shortcut: String? {
        switch self {
        case .section(let section): section.navigationKey.map { "⌘" + $0 }
        case .newEntry: "⌘N"
        case .refresh: "⌘R"
        }
    }

    static func matching(_ query: String, canRefresh: Bool) -> [Self] {
        all.filter { command in
            (canRefresh || command != .refresh) && LocalListFilter.includes(query, values: [command.title])
        }
    }
}

struct TraceCommandPalette: View {
    let model: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection = 0

    private var matches: [TracePaletteCommand] {
        TracePaletteCommand.matching(query, canRefresh: model.canRefresh)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: TraceSpacing.related) {
                TraceGlyph(symbol: "magnifyingglass", tint: TraceTheme.accent, size: 34)
                PaletteSearchField(query: $query, move: move, submit: submit, cancel: { dismiss() })
                    .frame(height: 28)
                Button("Закрыть", systemImage: "xmark", action: { dismiss() })
                    .labelStyle(.iconOnly)
                    .traceAction()
                    .help("Закрыть (Esc)")
            }
            .padding(TraceSpacing.related)
            Divider()
            if matches.isEmpty {
                ContentUnavailableView("Команды не найдены", systemImage: "magnifyingglass",
                                       description: Text("Измените запрос, чтобы найти раздел или действие."))
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 3) {
                            ForEach(matches, id: \.self) { command in
                                let selected = matches.indices.contains(selection) && matches[selection] == command
                                commandRow(command, isSelected: selected)
                            }
                        }
                        .padding(TraceSpacing.inline)
                    }
                    .onChange(of: selection) { _, index in
                        if matches.indices.contains(index) { proxy.scrollTo(matches[index]) }
                    }
                    .onChange(of: query) { _, _ in
                        if let first = matches.first { proxy.scrollTo(first) }
                    }
                }
            }
            Divider()
            HStack(spacing: TraceSpacing.section) {
                Label("↑ ↓  Выбрать", systemImage: "arrow.up.arrow.down").labelStyle(.titleOnly)
                Label("↩  Открыть", systemImage: "return").labelStyle(.titleOnly)
                Spacer()
                Text("Esc  Закрыть")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(TraceSpacing.related)
            .accessibilityHidden(true)
        }
        .frame(width: 450, height: 335)
        .traceSectionBackground()
        .smokeRenderedLabel("command-palette")
        .smokeRenderedLabel("palette-query:" + query)
        .onChange(of: query) { _, _ in selection = 0 }
        .onChange(of: matches) { _, commands in selection = min(selection, max(0, commands.count - 1)) }
        .onExitCommand { dismiss() }
    }

    private func commandRow(_ command: TracePaletteCommand, isSelected: Bool) -> some View {
        Button { run(command) } label: {
            HStack(spacing: TraceSpacing.related) {
                TraceGlyph(symbol: command.symbol, tint: command.tint, size: 28)
                Text(command.title).font(.body.weight(isSelected ? .semibold : .regular))
                Spacer(minLength: 4)
                if let shortcut = command.shortcut {
                    Text(shortcut)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, TraceSpacing.inline)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .background(isSelected ? TraceTheme.accent.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .smokeRenderedLabel("palette-row:" + command.title)
        .smokeRenderedLabel(isSelected ? "palette-selected:" + command.title : "")
    }

    private func move(_ delta: Int) {
        let next = max(0, min(selection + delta, matches.count - 1))
        guard selection != next, matches.indices.contains(next) else { return }
        selection = next
        if NSWorkspace.shared.isVoiceOverEnabled, let window = NSApp.keyWindow {
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: matches[next].title,
                                            .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private func submit() {
        if matches.indices.contains(selection) { run(matches[selection]) }
    }

    private func run(_ command: TracePaletteCommand) {
        dismiss()
        switch command {
        case .section(let section): model.section = section
        case .newEntry: model.openQuickEntry()
        case .refresh: Task { await model.refresh() }
        }
    }
}

private struct PaletteSearchField: NSViewRepresentable {
    @Binding var query: String
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.font = .systemFont(ofSize: NSFont.systemFontSize + 2)
        field.placeholderString = "Раздел или действие"
        field.setAccessibilityLabel("Раздел или действие")
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.currentEditor() == nil && field.stringValue != query { field.stringValue = query }
    }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                Task { [weak self, weak window] in
                    guard let self, self.window === window else { return }
                    window?.makeFirstResponder(self)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteSearchField

        init(_ parent: PaletteSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField {
                parent.query = field.currentEditor()?.string ?? field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if textView.hasMarkedText() { return false }
            switch selector {
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
            default: return false
            }
            return true
        }
    }
}
