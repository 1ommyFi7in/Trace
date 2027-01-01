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
            if case .section(let section) = command {
                return LocalListFilter.includes(query, values: [section.title, section.sidebarTitle])
            }
            return (canRefresh || command != .refresh) && LocalListFilter.includes(query, values: [command.title])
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
    @Environment(\.traceControlInk) private var controlInk
    private enum Row: Hashable {
        case command(TracePaletteCommand)
        case result(SharedSearchItem)
        case more
        case retry
    }

    @Bindable var model: WorkspaceModel
    var availableSize = CGSize(width: 840, height: 560)
    let openResult: (SharedSearchItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var commandQuery = ""
    @State private var commandScope: SharedSearchScope?
    @State private var selection = 0
    @State private var selectedLink: SharedSearchItem.Key?
    @State private var offerSelection = TracePaletteOfferSelection()
    @State private var focusRequest = 0

    private var search: SharedSearchModel { model.sharedSearch }
    private var shared: Bool { model.paletteMode == .shared }
    private var query: Binding<String> {
        shared ? Binding(get: { search.query }, set: { value in
            if value != search.query { resetSelection() }
            search.update(value)
        }) : Binding(get: { commandQuery }, set: { value in
            if value != commandQuery {
                resetSelection()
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

    private var source: SharedSearchItem? {
        guard shared, search.items.indices.contains(selection) else { return nil }
        return search.items[selection]
    }

    private var links: [SharedSearchItem] {
        guard let source else { return [] }
        let hits = Set(search.items.map(\.key))
        return source.linkedCards.filter { !hits.contains($0.key) }
    }
    private var selectedCard: SharedSearchItem? { links.first { $0.key == selectedLink } }
    private var split: Bool { availableSize.width >= 760 }

    private func resetSelection() {
        selection = 0
        selectedLink = nil
    }

    private static let offerTitle = "Найти эту фразу в общих данных"
    private static let headerInset = TraceSpacing.panel

    private var canOfferSharedSearch: Bool {
        !shared && rows.isEmpty && commandScope == search.scope && search.accepts(commandQuery)
    }

    private var paletteMode: Binding<TracePaletteMode> {
        Binding(get: { model.paletteMode }, set: { setMode($0) })
    }

    private func setMode(_ mode: TracePaletteMode, sharedQuery: String? = nil) {
        guard model.paletteMode != mode else { return }
        resetSelection()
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
            HStack(spacing: TraceSpacing.related) {
                Text("Поиск по Orbit")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                TraceSegments("Режим поиска", selection: paletteMode, values: TracePaletteMode.allCases,
                              title: \.title)
                    .fixedSize()
                    .accessibilityIdentifier("palette-mode")
                if shared { searchOptions }
                Button("Закрыть", action: { dismiss() })
                    .traceAction()
                    .help("Закрыть (Esc)")
            }
            .padding(.horizontal, Self.headerInset)
            .padding(.vertical, TraceSpacing.inline)
            HStack(spacing: TraceSpacing.inline) {
                Image(systemName: shared ? "magnifyingglass" : "command")
                    .foregroundStyle(shared ? controlInk : TraceTheme.muted)
                    .accessibilityHidden(true)
                PaletteSearchField(query: query, placeholder: shared ? "Запись, человек, проект или заявка" : "Раздел или действие",
                                   focusRequest: focusRequest, move: move, submit: submit, cancel: { dismiss() })
                    .id(model.paletteMode)
                    .frame(height: 30)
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
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(TraceTheme.paper, in: RoundedRectangle(cornerRadius: TraceRadius.editor, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: TraceRadius.editor, style: .continuous)
                    .strokeBorder(controlInk)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, Self.headerInset)
            .padding(.bottom, TraceSpacing.related)
            if rows.isEmpty {
                emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                resultArea
            }
            Divider().padding(.horizontal, Self.headerInset)
            HStack(spacing: TraceSpacing.section) {
                if !rows.isEmpty {
                    Text("↑ ↓  Выбрать")
                    Text("↩  Открыть")
                } else if canOfferSharedSearch {
                    Text(offerSelection.isSelected ? "↩  Найти" : "↓  Выбрать действие")
                }
                Spacer()
                if let card = selectedCard ?? source {
                    if card.type == .entry, let project = card.linkedCards.first(where: { $0.type == .project }) {
                        Button("Перейти в проекты", systemImage: "arrow.right") { open(project) }
                            .traceAction()
                            .smokeRenderedLabel("shared-search-go-project:" + project.id.uuidString)
                    }
                    if !split || card.type == .growth {
                        Button(card.openTitle, systemImage: "arrow.right") { open(card) }
                            .traceAction()
                            .smokeRenderedLabel("shared-search-open:" + card.marker)
                    }
                } else {
                    Text("Esc  Закрыть")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, Self.headerInset)
            .padding(.vertical, TraceSpacing.inline)
        }
        .frame(width: shared ? (split ? 752 : 610) : 540,
               height: min(shared ? 448 : 345, max(320, availableSize.height - 18)))
        .background(TraceTheme.paper)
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
        .onChange(of: rows) { _, value in
            selection = min(selection, max(0, value.count - 1))
            if selectedCard == nil { selectedLink = nil }
        }
        .onExitCommand { dismiss() }
    }

    private var searchOptions: some View {
        Menu {
            ForEach(SharedSearchFilter.allCases, id: \.self) { filter in
                Button(filter.label) {
                    query.wrappedValue = filter.applying(to: search.query)
                    focusRequest += 1
                }
            }
        } label: {
            Label(SharedSearchFilter.leading(in: search.query).label, systemImage: "line.3.horizontal.decrease")
        }
        .traceMenuAction()
        .fixedSize()
        .help("Ограничить поиск по типу")
        .accessibilityIdentifier("search-type")
    }

    @ViewBuilder private var resultArea: some View {
        // Keep the list and its scroll position when the selection reaches
        // “More” or “Retry”. Those rows have no preview of their own.
        if shared && !search.items.isEmpty {
            if split {
                HStack(spacing: TraceSpacing.related) {
                    results
                    if let source, source.type != .growth { preview(source).frame(width: 300) }
                }
                .padding(.horizontal, Self.headerInset)
            } else {
                VStack(spacing: TraceSpacing.inline) {
                    results
                    if let source, source.type != .growth { preview(source).frame(height: availableSize.height < 440 ? 100 : 112) }
                }
                .padding(.horizontal, Self.headerInset)
            }
        } else {
            results.padding(.horizontal, Self.headerInset)
        }
    }

    private func preview(_ source: SharedSearchItem) -> some View {
        SharedSearchPreview(source: source, selected: selectedCard, compact: !split,
                            select: selectLink, open: open)
            .padding(.bottom, TraceSpacing.inline)
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 3) {
                    if shared && !search.items.isEmpty {
                        groupTitle(search.items.count == 1 && search.items[0].type == .entry ? "Найденная запись" : "Результаты")
                    }
                    ForEach(Array(rows.enumerated()), id: \.element) { index, row in
                        rowView(row, index: index).id(row)
                        if index == selection && !links.isEmpty {
                            groupTitle("Связанные сущности")
                            ForEach(links, id: \.key) { card in
                                let active = card.key == selectedLink
                                searchRow(card, selected: active, related: true) { selectLink(card) }
                                    .smokeRenderedLabel("shared-search-related:" + card.marker)
                                    .smokeRenderedLabel(active ? "shared-search-related-selected:" + card.marker : nil)
                                    .id(card.key)
                            }
                        }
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
            .onChange(of: rows) { previous, current in
                guard !previous.isEmpty, selection > 0, current.indices.contains(selection) else { return }
                proxy.scrollTo(current[selection])
            }
            .onChange(of: selectedLink) { _, key in
                if let key { proxy.scrollTo(key) }
                else if rows.indices.contains(selection) { proxy.scrollTo(rows[selection]) }
            }
            .onChange(of: query.wrappedValue) { _, _ in
                if let first = rows.first { proxy.scrollTo(first) }
            }
        }
    }

    private func groupTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.medium))
            .foregroundStyle(TraceTheme.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5)
            .accessibilityAddTraits(.isHeader)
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
                                                  tint: controlInk, selected: offerSelection.isSelected)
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
                                   description: Text("Обновите Orbit, чтобы включить общий поиск. Команды доступны."))
        } else if search.scope == nil {
            ContentUnavailableView("Нет подключения", systemImage: "externaldrive.badge.exclamationmark",
                                   description: Text("Подключитесь к рабочей базе, чтобы искать в общих данных."))
        } else if search.loading {
            TraceSkeleton(label: "Ищем совпадения", rows: 3)
                .padding(.horizontal, Self.headerInset)
        } else if search.queryTooLong {
            ContentUnavailableView("Слишком длинный запрос", systemImage: "text.magnifyingglass",
                                   description: Text("Сократите запрос до 160 символов."))
        } else if SharedSearchFilter.removingLeadingFilter(search.query).isEmpty {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                Text("Что можно найти").font(.headline)
                Text("Имена и роли людей, проекты, ключи Jira, общие записи и заявки на Т-Рост.")
                    .foregroundStyle(TraceTheme.muted)
                Text("тип:встреча \"запуск проекта\" -черновик")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(controlInk)
                    .textSelection(.enabled)
                Text("Можно менять порядок слов и искать по словоформам на русском и английском.")
                    .font(.callout)
                    .foregroundStyle(TraceTheme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Self.headerInset)
        } else {
            ContentUnavailableView("Ничего не найдено", systemImage: "magnifyingglass",
                                   description: Text("Измените запрос или проверьте написание."))
                .smokeRenderedLabel("shared-search-empty")
        }
    }

    @ViewBuilder private func rowView(_ row: Row, index: Int) -> some View {
        let selected = index == selection && selectedCard == nil
        switch row {
        case .command(let command):
            paletteRow(row, title: command.title, symbol: command.symbol, tint: command.tint,
                       shortcut: command.shortcut, selected: selected)
                .smokeRenderedLabel("palette-row:" + command.title)
                .smokeRenderedLabel(selected ? "palette-selected:" + command.title : "")
        case .result(let item):
            let id = item.id.uuidString
            searchRow(item, selected: selected, related: false) {
                if item.type == .growth {
                    open(item)
                    return
                }
                selection = index
                selectedLink = nil
                focusRequest += 1
            }
                .accessibilityIdentifier("shared-search-row:" + id)
                .smokeRenderedLabel("shared-search-row:" + id)
                .smokeRenderedLabel("shared-search-type:" + id + ":" + item.type.rawValue)
                .smokeRenderedLabel(item.type == .growth ? "growth-locked-" + id : nil)
                .smokeRenderedLabel(selected ? "shared-search-selected:" + id : "")
        case .more:
            paletteRow(row, title: "Показать ещё", symbol: "ellipsis", tint: controlInk, selected: selected)
                .smokeRenderedLabel("shared-search-more")
        case .retry:
            paletteRow(row, title: "Повторить поиск", symbol: "arrow.clockwise", tint: controlInk,
                       context: search.items.isEmpty ? search.error : nil, selected: selected)
                .smokeRenderedLabel("shared-search-retry")
        }
    }

    private func searchRow(_ item: SharedSearchItem, selected: Bool, related: Bool,
                           action: @escaping () -> Void) -> some View {
        let style = item.style
        let query = search.trimmedQuery
        let emphasis: Color = selected ? .white : .primary
        let title = Text(SharedSearchSnippet(item.title, query: query).styled(font: .body, emphasis: emphasis))
        let context = related ? Text(item.typeLabel) : Text(item.styledContext(query: query, emphasis: emphasis))
        return Button(action: action) {
            TracePaletteRowAppearance(title: title, context: context, symbol: style.symbol, tint: style.tint,
                                      multiline: true, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title + ", " + item.context)
        .accessibilityHint(item.type == .growth ? "Открыть после подтверждения через Touch ID или пароль Mac" : "Показать предпросмотр")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("shared-search-item:" + item.marker)
    }

    private func paletteRow(_ row: Row, title: String, symbol: String, tint: Color,
                            context: String? = nil, shortcut: String? = nil, selected: Bool) -> some View {
        Button { run(row) } label: {
            TracePaletteRowAppearance(title: Text(verbatim: title),
                                      context: context.map { Text(verbatim: $0) },
                                      symbol: symbol, tint: tint, shortcut: shortcut,
                                      multiline: shared, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(context.map { title + ", " + $0 } ?? title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func selectLink(_ card: SharedSearchItem) {
        guard source?.linkedCards.contains(card) == true else { return }
        if let index = search.items.firstIndex(where: { $0.key == card.key }) {
            selection = index
            selectedLink = nil
        } else {
            selectedLink = card.key
        }
        focusRequest += 1
        announce(card.title + ", " + card.typeLabel)
    }

    private func move(_ delta: Int) {
        let rows = rows
        if canOfferSharedSearch {
            offerSelection.move(delta)
            if offerSelection.isSelected { announce(Self.offerTitle) }
            return
        }
        let cards = links
        let index = cards.firstIndex { $0.key == selectedLink } ?? -1
        if cards.indices.contains(index + delta) {
            selectedLink = cards[index + delta].key
            announce(cards[index + delta].title + ", " + cards[index + delta].typeLabel)
            return
        }
        if index == 0 && delta < 0 {
            selectedLink = nil
            announce(announcement(rows[selection]))
            return
        }
        let next = max(0, min(selection + delta, rows.count - 1))
        guard selection != next, rows.indices.contains(next) else { return }
        selection = next
        selectedLink = delta < 0 ? links.last?.key : nil
        if let selectedCard {
            announce(selectedCard.title + ", " + selectedCard.typeLabel)
        } else {
            announce(announcement(rows[next]))
        }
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
        } else if let selectedCard {
            open(selectedCard)
        } else if rows.indices.contains(selection) {
            run(rows[selection])
        }
    }

    private func open(_ item: SharedSearchItem) {
        guard search.items.contains(item) || source?.linkedCards.contains(item) == true else { return }
        openResult(item)
        dismiss()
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
            open(item)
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
    @Environment(\.traceControlTint) private var selectionTint
    static let glyphSize: CGFloat = 28

    let title: Text
    var context: Text? = nil
    let symbol: String
    let tint: Color
    var shortcut: String? = nil
    var multiline = false
    let selected: Bool

    @State private var hovered = false

    private var highlighted: Bool { selected && multiline }

    var body: some View {
        HStack(alignment: .center, spacing: TraceSpacing.related) {
            TraceGlyph(symbol: symbol, tint: highlighted ? .white : tint, size: Self.glyphSize)
            VStack(alignment: .leading, spacing: 3) {
                title.font(.body.weight(multiline ? .medium : .regular)).lineLimit(multiline ? 2 : 1)
                if let context {
                    context.font(.caption).foregroundStyle(highlighted ? Color.white : .secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if highlighted {
                Image(systemName: "return")
                    .accessibilityHidden(true)
            }
            if let shortcut {
                Text(shortcut)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, TraceSpacing.inline)
        .padding(.vertical, multiline ? 6 : 3)
        .foregroundStyle(highlighted ? Color.white : .primary)
        .background {
            if highlighted {
                RoundedRectangle(cornerRadius: TraceRadius.row).fill(selectionTint)
            }
        }
        .traceSelection(selected: selected && !highlighted, hovered: hovered && !highlighted)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

extension SharedSearchItem {
    var style: (title: String, symbol: String, tint: Color) {
        switch type {
        case .person: ("Человек", "person.crop.circle", TraceTheme.tint(for: .people))
        case .project: ("Проект", "folder", TraceTheme.tint(for: .projects))
        case .entry: EntryPresentation.presentation(kind)
        case .growth: ("Заблокировано", "lock.fill", TraceTheme.muted)
        }
    }

    var typeLabel: String { type == .entry ? "Запись · " + style.title : style.title }
    private var completion: String { type == .entry && completed ? "Завершено" : "" }

    var context: String {
        [typeLabel, subtitle, completion].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func styledContext(query: String, emphasis: Color) -> AttributedString {
        var text = AttributedString(typeLabel)
        if type == .entry, let project = linkedCards.first(where: { $0.type == .project }) {
            text.append(AttributedString(" · " + project.title))
        }
        if !subtitle.isEmpty {
            text.append(AttributedString(" · "))
            text.append(SharedSearchSnippet(subtitle, query: query).styled(font: .caption, emphasis: emphasis))
        }
        if !completion.isEmpty {
            text.append(AttributedString(" · " + completion))
        }
        return text
    }
}

extension SharedSearchSnippet {
    func styled(font: Font, emphasis color: Color = .primary) -> AttributedString {
        var result = AttributedString(before)
        var emphasis = AttributedString(match)
        emphasis.font = font.weight(.semibold)
        emphasis.foregroundColor = color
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
        field.font = .systemFont(ofSize: 22)
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = false
        // The rounded outline surrounds the whole search row, including its controls.
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byClipping
        field.drawsBackground = false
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
