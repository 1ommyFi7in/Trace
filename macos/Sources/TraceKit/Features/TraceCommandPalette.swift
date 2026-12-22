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

enum TracePaletteMode: String, CaseIterable, Identifiable {
    case commands, shared

    var id: Self { self }

    var title: String {
        switch self {
        case .commands: "Команды"
        case .shared: "Общий поиск"
        }
    }
}

struct TraceCommandPalette: View {
    private enum Row: Hashable {
        case command(TracePaletteCommand)
        case result(SharedSearchItem)
        case more
        case retry
    }

    @Bindable var model: WorkspaceModel
    let openResult: (SharedSearchItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var commandQuery = ""
    @State private var selection = 0
    @State private var focusRequest = 0

    private var search: SharedSearchModel { model.sharedSearch }
    private var shared: Bool { model.paletteMode == .shared }
    private var query: Binding<String> {
        shared ? Binding(get: { search.query }, set: { value in
            if value != search.query { selection = 0 }
            search.update(value)
        }) : Binding(get: { commandQuery }, set: { value in
            if value != commandQuery { selection = 0 }
            commandQuery = value
        })
    }

    private var rows: [Row] {
        if !shared {
            return TracePaletteCommand.matching(commandQuery, canRefresh: model.canRefresh).map(Row.command)
        }
        var rows = search.items.map(Row.result)
        if search.error != nil { rows.append(.retry) }
        else if search.nextCursor != nil { rows.append(.more) }
        return rows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker("Режим поиска", selection: $model.paletteMode) {
                    ForEach(TracePaletteMode.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 270)
                .accessibilityIdentifier("palette-mode")
                Spacer()
                Button("Закрыть", systemImage: "xmark", action: { dismiss() })
                    .labelStyle(.iconOnly)
                    .traceAction()
                    .help("Закрыть (Esc)")
            }
            .padding(.horizontal, TraceSpacing.related)
            .padding(.top, TraceSpacing.related)
            HStack(spacing: TraceSpacing.related) {
                TraceGlyph(symbol: shared ? "magnifyingglass" : "command", tint: TraceTheme.accent, size: 34)
                PaletteSearchField(query: query, placeholder: shared ? "Искать в общих данных" : "Раздел или действие",
                                   focusRequest: focusRequest, move: move, submit: submit, cancel: { dismiss() })
                    .id(model.paletteMode)
                    .frame(height: 28)
                if !query.wrappedValue.isEmpty {
                    Button("Очистить запрос", systemImage: "xmark.circle.fill") {
                        query.wrappedValue = ""
                        focusRequest += 1
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Очистить запрос")
                    .smokeRenderedLabel(shared ? "shared-search-clear" : "palette-clear")
                }
            }
            .padding(.horizontal, TraceSpacing.related)
            .padding(.vertical, 8)
            if shared {
                Text("Общие записи и активные карточки людей и проектов")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, TraceSpacing.related)
                    .padding(.bottom, TraceSpacing.inline)
            }
            Divider()
            if rows.isEmpty {
                emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                results
            }
            Divider()
            HStack(spacing: TraceSpacing.section) {
                Text("↑ ↓  Выбрать")
                Text("↩  Открыть")
                Spacer()
                Text("Esc  Закрыть")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(TraceSpacing.related)
            .accessibilityHidden(true)
        }
        .frame(width: shared ? 540 : 450, height: shared ? 365 : 335)
        .traceSectionBackground()
        .smokeRenderedLabel(shared ? "shared-search" : "command-palette")
        .smokeRenderedLabel((shared ? "shared-search-query:" : "palette-query:") + query.wrappedValue)
        .onChange(of: model.paletteMode) { _, _ in
            selection = 0
            search.reset()
        }
        .onChange(of: rows) { _, value in selection = min(selection, max(0, value.count - 1)) }
        .onExitCommand { dismiss() }
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(Array(rows.enumerated()), id: \.element) { index, row in
                        rowView(row, selected: index == selection).id(row)
                    }
                    if shared && search.loading {
                        ProgressView("Загрузка результатов…").controlSize(.small).padding(8)
                    }
                    if shared, let error = search.error, !search.items.isEmpty {
                        Text(error).font(.caption).foregroundStyle(.secondary).padding(8)
                    }
                }
                .padding(TraceSpacing.inline)
            }
            .onChange(of: selection) { _, index in
                if rows.indices.contains(index) { proxy.scrollTo(rows[index]) }
            }
            .onChange(of: query.wrappedValue) { _, _ in
                if let first = rows.first { proxy.scrollTo(first) }
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if !shared {
            ContentUnavailableView("Команды не найдены", systemImage: "command",
                                   description: Text("Измените запрос, чтобы найти раздел или действие."))
                .smokeRenderedLabel("palette-commands-empty")
        } else if search.unsupported {
            ContentUnavailableView("Общий поиск недоступен", systemImage: "magnifyingglass",
                                   description: Text("Обновите Trace, чтобы включить общий поиск. Команды доступны."))
        } else if search.scope == nil {
            ContentUnavailableView("Нет подключения", systemImage: "externaldrive.badge.exclamationmark",
                                   description: Text("Подключитесь к рабочей базе, чтобы искать в общих данных."))
        } else if search.loading {
            ProgressView("Поиск…").controlSize(.small)
        } else if search.queryTooLong {
            ContentUnavailableView("Слишком длинный запрос", systemImage: "text.magnifyingglass",
                                   description: Text("Сократите запрос до 160 символов."))
        } else if search.trimmedQuery.isEmpty {
            ContentUnavailableView("Поиск по рабочему пространству", systemImage: "magnifyingglass",
                                   description: Text("Введите текст записи, имя человека или название проекта."))
        } else {
            ContentUnavailableView("Ничего не найдено", systemImage: "magnifyingglass",
                                   description: Text("Измените запрос или проверьте написание."))
                .smokeRenderedLabel("shared-search-empty")
        }
    }

    @ViewBuilder private func rowView(_ row: Row, selected: Bool) -> some View {
        switch row {
        case .command(let command):
            paletteRow(row, title: command.title, symbol: command.symbol, tint: command.tint,
                       shortcut: command.shortcut, selected: selected)
                .smokeRenderedLabel("palette-row:" + command.title)
                .smokeRenderedLabel(selected ? "palette-selected:" + command.title : "")
        case .result(let item):
            let style = item.style
            let id = item.id.uuidString
            paletteRow(row, title: item.title, symbol: style.symbol, tint: style.tint,
                       context: item.context,
                       displayTitle: Text(SharedSearchSnippet(item.title, query: search.trimmedQuery).styled),
                       displayContext: Text(item.styledContext(query: search.trimmedQuery)), selected: selected)
                .accessibilityIdentifier("shared-search-row:" + id)
                .smokeRenderedLabel("shared-search-row:" + id)
                .smokeRenderedLabel("shared-search-type:" + id + ":" + item.type.rawValue)
                .smokeRenderedLabel(selected ? "shared-search-selected:" + id : "")
        case .more:
            paletteRow(row, title: "Показать ещё", symbol: "ellipsis", tint: TraceTheme.accent, selected: selected)
                .smokeRenderedLabel("shared-search-more")
        case .retry:
            paletteRow(row, title: "Повторить поиск", symbol: "arrow.clockwise", tint: TraceTheme.accent,
                       context: search.items.isEmpty ? search.error : nil, selected: selected)
                .smokeRenderedLabel("shared-search-retry")
        }
    }

    private func paletteRow(_ row: Row, title: String, symbol: String, tint: Color,
                            context: String? = nil, shortcut: String? = nil,
                            displayTitle: Text? = nil, displayContext: Text? = nil, selected: Bool) -> some View {
        Button { run(row) } label: {
            HStack(alignment: .center, spacing: TraceSpacing.related) {
                TraceGlyph(symbol: symbol, tint: tint, size: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    (displayTitle ?? Text(verbatim: title))
                        .font(.body.weight(selected ? .semibold : .regular))
                        .lineLimit(shared ? 2 : 1)
                    if let context {
                        (displayContext ?? Text(verbatim: context))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let shortcut {
                    Text(shortcut)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                } else if selected {
                    Image(systemName: "return")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, TraceSpacing.inline)
            .padding(.vertical, shared ? 6 : 3)
            .background(selected ? TraceTheme.accent.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(context.map { title + ", " + $0 } ?? title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func move(_ delta: Int) {
        let rows = rows
        let next = max(0, min(selection + delta, rows.count - 1))
        guard selection != next, rows.indices.contains(next) else { return }
        selection = next
        if NSWorkspace.shared.isVoiceOverEnabled, let window = NSApp.keyWindow, let text = announcement(rows[next]) {
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: text,
                                            .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private func announcement(_ row: Row) -> String? {
        switch row {
        case .command(let command): command.title
        case .result(let item): item.title + ", " + item.context
        case .more: "Показать ещё"
        case .retry: "Повторить поиск"
        }
    }

    private func submit() {
        if rows.indices.contains(selection) { run(rows[selection]) }
    }

    private func run(_ row: Row) {
        switch row {
        case .more:
            search.more()
            focusRequest += 1
        case .retry:
            search.retry()
            focusRequest += 1
        case .result(let item):
            guard search.items.contains(item) else { return }
            openResult(item)
            dismiss()
        case .command(let command):
            dismiss()
            switch command {
            case .section(let section): model.section = section
            case .newEntry: model.openQuickEntry()
            case .refresh: Task { await model.refresh() }
            }
        }
    }
}

private extension SharedSearchItem {
    var style: (title: String, symbol: String, tint: Color) {
        switch type {
        case .person: ("Человек", "person.crop.circle", TraceTheme.tint(for: .people))
        case .project: ("Проект", "folder", TraceTheme.tint(for: .projects))
        case .entry: EntryPresentation.presentation(kind)
        }
    }

    private var typeLabel: String { type == .entry ? "Запись · " + style.title : style.title }
    private var completion: String { type == .entry && completed ? "Завершено" : "" }

    var context: String {
        [typeLabel, subtitle, completion].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func styledContext(query: String) -> AttributedString {
        var text = AttributedString(typeLabel)
        if !subtitle.isEmpty {
            text.append(AttributedString(" · "))
            text.append(SharedSearchSnippet(subtitle, query: query).styled)
        }
        if !completion.isEmpty {
            text.append(AttributedString(" · " + completion))
        }
        return text
    }
}

private extension SharedSearchSnippet {
    var styled: AttributedString {
        var result = AttributedString(before)
        var emphasis = AttributedString(match)
        emphasis.inlinePresentationIntent = .stronglyEmphasized
        emphasis.foregroundColor = .primary
        result.append(emphasis)
        result.append(AttributedString(after))
        return result
    }
}

private struct PaletteSearchField: NSViewRepresentable {
    @Binding var query: String
    let placeholder: String
    let focusRequest: Int
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.font = .systemFont(ofSize: NSFont.systemFontSize + 2)
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText(), editor.string != query {
            editor.string = query
        } else if field.currentEditor() == nil && field.stringValue != query {
            field.stringValue = query
        }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            field.requestFocus()
        }
    }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            requestFocus()
        }

        func requestFocus() {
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
        var focusRequest: Int

        init(_ parent: PaletteSearchField) {
            self.parent = parent
            focusRequest = parent.focusRequest
        }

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
