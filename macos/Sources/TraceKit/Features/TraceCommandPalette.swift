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

struct TracePaletteOfferSelection {
    private(set) var isSelected = false

    mutating func move(_ delta: Int) { isSelected = delta > 0 }
    mutating func reset() { isSelected = false }

    func allowsSubmit(available: Bool) -> Bool { available && isSelected }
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
    @State private var commandScope: SharedSearchScope?
    @State private var selection = 0
    @State private var offerSelection = TracePaletteOfferSelection()
    @State private var focusRequest = 0

    private var search: SharedSearchModel { model.sharedSearch }
    private var shared: Bool { model.paletteMode == .shared }
    private var query: Binding<String> {
        shared ? Binding(get: { search.query }, set: { value in
            if value != search.query { selection = 0 }
            search.update(value)
        }) : Binding(get: { commandQuery }, set: { value in
            if value != commandQuery {
                selection = 0
                offerSelection.reset()
            }
            if commandQuery.isEmpty { commandScope = search.scope }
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

    private static let offerTitle = "Найти эту фразу в общих данных"
    private static let headerInset = TraceSpacing.inline * 2

    private var canOfferSharedSearch: Bool {
        !shared && rows.isEmpty && commandScope == search.scope && search.accepts(commandQuery)
    }

    private var paletteMode: Binding<TracePaletteMode> {
        Binding(get: { model.paletteMode }, set: { setMode($0) })
    }

    private func setMode(_ mode: TracePaletteMode, sharedQuery: String? = nil) {
        guard model.paletteMode != mode else { return }
        selection = 0
        offerSelection.reset()
        search.reset()
        model.paletteMode = mode
        if let sharedQuery { search.update(sharedQuery) }
    }

    private func searchCommandPhrase() {
        guard canOfferSharedSearch else { return }
        setMode(.shared, sharedQuery: commandQuery)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker("Режим поиска", selection: paletteMode) {
                    ForEach(TracePaletteMode.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 270, alignment: .leading)
                .accessibilityIdentifier("palette-mode")
                Spacer()
                Button("Закрыть", action: { dismiss() })
                    .traceAction()
                    .help("Закрыть (Esc)")
            }
            .padding(.horizontal, Self.headerInset)
            .padding(.top, TraceSpacing.related)
            HStack(spacing: TraceSpacing.related) {
                TraceGlyph(symbol: shared ? "magnifyingglass" : "command", tint: TraceTheme.accent,
                           size: TracePaletteRowAppearance.glyphSize)
                    .frame(height: 34)
                PaletteSearchField(query: query, placeholder: shared ? "Запись, человек или проект" : "Раздел или действие",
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
            .padding(.horizontal, Self.headerInset)
            .padding(.vertical, 8)
            if shared {
                Text("Общие записи и активные карточки людей и проектов")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Self.headerInset)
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
                if !rows.isEmpty {
                    Text("↑ ↓  Выбрать")
                    Text("↩  Открыть")
                } else if canOfferSharedSearch {
                    Text(offerSelection.isSelected ? "↩  Найти" : "↓  Выбрать действие")
                }
                Spacer()
                Text("Esc  Закрыть")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(TraceSpacing.related)
            .accessibilityHidden(true)
        }
        .frame(width: shared ? 540 : 450, height: shared ? 420 : 335)
        .traceSectionBackground()
        .smokeRenderedLabel(shared ? "shared-search" : "command-palette")
        .smokeRenderedLabel((shared ? "shared-search-query:" : "palette-query:") + query.wrappedValue)
        .onChange(of: canOfferSharedSearch) { _, _ in offerSelection.reset() }
        .onChange(of: search.scope) { _, scope in
            if commandScope != scope {
                commandQuery = ""
                commandScope = nil
            }
            offerSelection.reset()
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
            ContentUnavailableView {
                Label("Команды не найдены", systemImage: "command")
            } description: {
                if !canOfferSharedSearch { Text("Измените запрос, чтобы найти раздел или действие.") }
            } actions: {
                if canOfferSharedSearch {
                    Button(action: searchCommandPhrase) {
                        TracePaletteRowAppearance(title: Text(Self.offerTitle), symbol: "magnifyingglass",
                                                  tint: TraceTheme.accent, selected: offerSelection.isSelected)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityAddTraits(offerSelection.isSelected ? [.isSelected] : [])
                    .accessibilityIdentifier("palette-search-phrase")
                    .smokeRenderedLabel("palette-search-phrase")
                    .smokeRenderedLabel(offerSelection.isSelected ? "palette-search-phrase-selected" : "")
                }
            }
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
            ContentUnavailableView("Введите фразу для поиска", systemImage: "magnifyingglass")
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
                       displayTitle: Text(SharedSearchSnippet(item.title, query: search.trimmedQuery).styled(font: .body)),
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
            TracePaletteRowAppearance(title: displayTitle ?? Text(verbatim: title),
                                      context: context.map { displayContext ?? Text(verbatim: $0) },
                                      symbol: symbol, tint: tint, shortcut: shortcut,
                                      multiline: shared, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(context.map { title + ", " + $0 } ?? title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func move(_ delta: Int) {
        let rows = rows
        if canOfferSharedSearch {
            offerSelection.move(delta)
            if offerSelection.isSelected { announce(Self.offerTitle) }
            return
        }
        let next = max(0, min(selection + delta, rows.count - 1))
        guard selection != next, rows.indices.contains(next) else { return }
        selection = next
        announce(announcement(rows[next]))
    }

    private func announce(_ text: String) {
        if NSWorkspace.shared.isVoiceOverEnabled, let window = NSApp.keyWindow {
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: text,
                                            .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    private func announcement(_ row: Row) -> String {
        switch row {
        case .command(let command): command.title
        case .result(let item): item.title + ", " + item.context
        case .more: "Показать ещё"
        case .retry: "Повторить поиск"
        }
    }

    private func submit() {
        if offerSelection.allowsSubmit(available: canOfferSharedSearch) {
            searchCommandPhrase()
        } else if rows.indices.contains(selection) {
            run(rows[selection])
        }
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

struct TracePaletteRowAppearance: View {
    static let glyphSize: CGFloat = 28

    let title: Text
    var context: Text? = nil
    let symbol: String
    let tint: Color
    var shortcut: String? = nil
    var multiline = false
    let selected: Bool

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .center, spacing: TraceSpacing.related) {
            TraceGlyph(symbol: symbol, tint: tint, size: Self.glyphSize)
            VStack(alignment: .leading, spacing: 3) {
                title.font(.body).lineLimit(multiline ? 2 : 1)
                if let context {
                    context.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let shortcut {
                Text(shortcut)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, TraceSpacing.inline)
        .padding(.vertical, multiline ? 6 : 3)
        .background {
            let shape = RoundedRectangle(cornerRadius: 8)
            if selected {
                shape.fill(TraceTheme.accent.opacity(contrast == .increased ? 0.24 : 0.16))
                shape.strokeBorder(TraceTheme.accent.opacity(contrast == .increased ? 0.85 : 0.35),
                                   lineWidth: 1)
            } else if hovered {
                shape.fill(Color.primary.opacity(contrast == .increased ? 0.12 : 0.06))
            }
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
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
            text.append(SharedSearchSnippet(subtitle, query: query).styled(font: .caption))
        }
        if !completion.isEmpty {
            text.append(AttributedString(" · " + completion))
        }
        return text
    }
}

extension SharedSearchSnippet {
    func styled(font: Font) -> AttributedString {
        var result = AttributedString(before)
        var emphasis = AttributedString(match)
        emphasis.font = font.weight(.semibold)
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
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.drawsBackground = true
        field.controlSize = .large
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
