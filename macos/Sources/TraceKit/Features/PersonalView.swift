import SwiftUI

struct PersonalView: View {
    @Environment(\.traceControlInk) private var controlInk
    @Bindable var notes: PersonalModel
    let meetings: MeetingModel
    let quarter: QuarterModel
    let close: () -> Void
    @State private var tab = PersonalTab.notes

    private enum PersonalTab: String, CaseIterable, Identifiable {
        case notes, agenda, quarter

        var id: Self { self }
        var title: String {
            switch self {
            case .notes: "Заметки и цели"
            case .agenda: "Личные 1:1"
            case .quarter: "Личные итоги"
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let page = geometry.size.width >= 1080 && geometry.size.height >= 600
            VStack(spacing: 0) {
                if page {
                    TracePageHeader(title: "Личное", eyebrow: "Пространство") {
                        closeButton("Закрыть личный раздел")
                    }
                    .padding([.horizontal, .top], TraceSpacing.page)
                }
                HStack {
                    ViewThatFits(in: .horizontal) {
                        TraceSegments("Личный раздел", selection: $tab, values: PersonalTab.allCases,
                                      title: \.title).fixedSize()
                        tabs.pickerStyle(.menu)
                    }
                    Spacer()
                    if !page {
                        ViewThatFits(in: .horizontal) {
                            closeButton("Закрыть личный раздел").fixedSize()
                            closeButton("Закрыть").fixedSize()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, page ? TraceSpacing.page : TraceSpacing.panel)
                .padding(.top, TraceSpacing.related)
                switch tab {
                case .notes:
                    if page { privacyNotice }
                    PersonalNotesView(model: notes, page: page)
                case .agenda:
                    MeetingView(model: meetings) { entry in
                        notes.select(entry)
                        tab = .notes
                    }
                case .quarter:
                    QuarterView(model: quarter)
                }
            }
        }
        .traceSectionBackground()
    }

    private var privacyNotice: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Label("Записи скрыты из общего пространства", systemImage: "lock")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(controlInk)
            Text("Личные записи доступны только в этом разделе. Они не попадают в общий поиск, обзор и общие отчёты.")
                .font(.system(size: 13))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(TraceSpacing.section)
        .background(controlInk.opacity(0.16), in: RoundedRectangle(cornerRadius: TraceRadius.panel))
        .padding(.horizontal, TraceSpacing.page)
        .padding(.top, TraceSpacing.related)
    }

    private var tabs: some View {
        Picker("Личный раздел", selection: $tab) {
            ForEach(PersonalTab.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
    }

    private func closeButton(_ title: String) -> some View {
        Button(title, systemImage: "lock", action: close)
            .traceAction()
            .accessibilityLabel("Закрыть личный раздел")
            .help("Закрыть личный раздел")
    }
}

private struct PersonalNotesView: View {
    @Environment(\.traceControlInk) private var controlInk
    @Bindable var model: PersonalModel
    let page: Bool
    @State private var draft = PersonalDraft()
    @State private var editingEntry: TraceEntry?
    @State private var creationKind = PersonalNoteKind.feedback
    @State private var editing = false
    @State private var saving = false
    @State private var originalDraft = PersonalDraft()
    @State private var confirmDiscard = false
    @State private var detailPresented = false
    @State private var wide = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @State private var focusSearchOnAppear = false

    private var visibleRows: [TraceEntry] {
        model.rows.filter { LocalListFilter.includes(query, values: [$0.body, label($0)]) }
    }

    var body: some View {
        TraceRecordSplit(detailPresented: $detailPresented, hasDetail: model.selection != nil,
                         accessibilityPrefix: "personal", onBack: requestSearchFocus, find: showSearch,
                         onWidthClassChange: { wide = $0 }, pageLayoutWidth: page ? 1080 : .infinity) {
            VStack(spacing: 0) {
                listHeader
                if !page { Divider() }
                if let error = model.error {
                    VStack(alignment: .leading) {
                        TraceNotice(message: error)
                        Button("Повторить") { Task { await reload() } }
                    }
                    .padding(TraceSpacing.related)
                }
                records.traceSurface(if: page)
                if model.nextCursor != nil {
                    Button("Показать ещё") { Task { await model.load(append: true) } }
                        .disabled(model.busy)
                        .padding(8)
                }
            }
        } detail: {
            detail
        }
        .onChange(of: model.selection?.id, initial: true) { _, id in
            detailPresented = id != nil
        }
        .onChange(of: searchFocused) { _, focused in
            if focused { detailPresented = false }
        }
        .task { await reload() }
        .sheet(isPresented: $editing) { editor }
    }

    private var listHeader: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            TraceListSearch(query: $query, label: "Найти личную запись", identifier: "personal-search",
                            focus: $searchFocused, submit: {
                if let first = visibleRows.first { choose(first) }
            })
            .smokeRenderedLabel("personal-search")
            .task(id: focusSearchOnAppear) {
                guard focusSearchOnAppear else { return }
                searchFocused = true
                focusSearchOnAppear = false
            }
            TraceChoiceRow {
                Picker("Человек", selection: Binding(get: { model.person }, set: { id in
                    Task { await model.filter(id) }
                })) {
                    Text("Все личные записи").tag(UUID?.none)
                    ForEach(model.people) { person in
                        Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                    }
                }
                .labelsHidden()
                .disabled(model.busy)
                .accessibilityLabel("Фильтр по человеку")
                .help("Фильтр по человеку")
                if model.peopleCursor != nil {
                    Button("Ещё люди") { Task { await model.loadPeople(append: true) } }.disabled(model.busy)
                }
                if let person = model.people.first(where: { $0.id == model.person }), person.archivedAt == nil {
                    Menu {
                        Button("Новая заметка обратной связи") { create(.feedback) }
                        Button("Новая цель") { create(.goal) }
                    } label: {
                        Label("Добавить", systemImage: "plus")
                    }
                    .traceMenuAction()
                    .disabled(model.busy)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(page ? 0 : TraceSpacing.related)
        .padding(.bottom, page ? TraceSpacing.related : 0)
    }

    @ViewBuilder private var records: some View {
        if model.active && model.busy && model.rows.isEmpty && model.selection == nil && !editing && !saving {
            TraceSkeleton(label: "Загружаем записи")
                .padding(TraceSpacing.panel)
        } else if visibleRows.isEmpty && !model.busy && model.error == nil {
            if LocalListFilter.active(query) {
                ContentUnavailableView {
                    Label("Ничего не найдено", systemImage: "magnifyingglass")
                } actions: {
                    Button("Очистить поиск") { query = "" }
                }
            } else {
                ContentUnavailableView("Личных записей пока нет", systemImage: "lock",
                                       description: Text(model.people.isEmpty
                                         ? "Сначала добавьте человека в разделе «Люди»."
                                         : model.person == nil
                                           ? "Выберите человека, чтобы добавить заметку или цель."
                                           : "Нажмите «Добавить», чтобы создать заметку или цель."))
            }
        } else {
            List(selection: Binding(get: {
                (wide || detailPresented) && visibleRows.contains(where: { $0.id == model.selection?.id })
                    ? model.selection?.id : nil
            }, set: { id in
                if let entry = visibleRows.first(where: { $0.id == id }) { choose(entry) }
            })) {
                ForEach(visibleRows) { entry in
                    let summary = TraceMarkdown.summary(entry.body)
                    HStack(spacing: TraceSpacing.related) {
                        if !page { TraceGlyph(symbol: symbol(entry), tint: controlInk) }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(summary).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                            HStack {
                                if let date = entry.creationDate { Text(date, format: .dateTime.day().month(.wide)) }
                                Text(label(entry))
                            }
                            .font(.caption)
                            .foregroundStyle(TraceTheme.muted)
                        }
                        Spacer(minLength: 0)
                        if page {
                            Text("Скрыто")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(controlInk)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(controlInk.opacity(0.16), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
                        }
                        Image(systemName: "chevron.right").foregroundStyle(TraceTheme.muted)
                    }
                    .traceRecordRow()
                    .frame(minHeight: page ? 72 : 54)
                    .tag(entry.id)
                    .smokeRenderedLabel("personal-row:" + String(summary.characters))
                }
            }
            .traceRecordList()
        }
    }

    @ViewBuilder private var detail: some View {
        if let entry = model.selection {
            ScrollView {
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    TraceChoiceRow {
                        TraceSectionHeading(label(entry), symbol: symbol(entry), tint: controlInk)
                        Button("Изменить", systemImage: "square.and.pencil") { edit(entry) }
                            .traceAction()
                            .help("Изменить личную запись")
                            .disabled(model.busy)
                            .smokeRenderedLabel("personal-edit")
                    }
                    Divider()
                    TraceMarkdownPreview(source: entry.body)
                        .smokeRenderedLabel(entry.body)
                    if entry.kind == "goal" {
                        Divider()
                        Text("Результат").font(.headline).accessibilityAddTraits(.isHeader)
                        if let result = entry.goalResult, !result.isEmpty {
                            TraceMarkdownPreview(source: result)
                        } else {
                            Text("Результат пока не записан").foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(TraceSpacing.section)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .traceSurface(if: page)
        } else {
            ContentUnavailableView("Выберите запись", systemImage: "doc.text")
        }
    }

    private func symbol(_ entry: TraceEntry) -> String {
        entry.kind == "goal" ? "target" : "lock.doc"
    }

    private func choose(_ entry: TraceEntry) {
        model.select(entry)
        detailPresented = true
    }

    private func requestSearchFocus() { focusSearchOnAppear = true }

    private func showSearch() {
        detailPresented = false
        requestSearchFocus()
    }

    private func reload() async {
        if model.people.isEmpty { await model.loadPeople() }
        await model.load()
    }

    private func label(_ entry: TraceEntry) -> String {
        switch entry.kind {
        case "goal": "Цель"
        case "feedback": "Обратная связь"
        case "meeting": "Встреча"
        default: "Личная запись"
        }
    }

    private func create(_ kind: PersonalNoteKind) {
        editingEntry = nil
        creationKind = kind
        draft = PersonalDraft()
        originalDraft = draft
        editing = true
    }

    private func edit(_ entry: TraceEntry) {
        editingEntry = entry
        draft = PersonalDraft(entry: entry)
        originalDraft = draft
        editing = true
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editingEntry.map(label) ?? creationKind.title).font(.title2.weight(.semibold))
            TraceMarkdownEditor(text: $draft.body, label: "Текст личной записи", minHeight: 92)
                .disabled(saving)
            if editingEntry?.kind == "goal" {
                Text("Результат").font(.headline)
                TraceMarkdownEditor(text: $draft.goalResult, label: "Результат цели", minHeight: 70)
                    .disabled(saving)
            }
            if let error = model.formError {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Отмена") {
                    if draft.body == originalDraft.body && draft.goalResult == originalDraft.goalResult {
                        editing = false
                    } else {
                        confirmDiscard = true
                    }
                }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Сохранить") {
                    guard !saving, !model.busy else { return }
                    saving = true
                    let submitted = draft
                    let entry = editingEntry
                    let kind = creationKind
                    let person = model.person
                    Task {
                        defer { saving = false }
                        if let entry {
                            if await model.update(entry, draft: submitted) { editing = false }
                        } else if let person, await model.create(submitted, kind: kind, person: person) {
                            editing = false
                        }
                    }
                }
                .traceAction(primary: true)
                .keyboardShortcut(.defaultAction)
                .disabled(saving || model.busy || TraceMarkdown.canonicalSource(draft.body).isEmpty)
            }
        }
        .padding(TraceSpacing.section)
        .frame(minWidth: 420)
        .interactiveDismissDisabled(saving || draft.body != originalDraft.body || draft.goalResult != originalDraft.goalResult)
        .confirmationDialog("Удалить черновик?", isPresented: $confirmDiscard) {
            Button("Удалить черновик", role: .destructive) { editing = false }
            Button("Продолжить", role: .cancel) {}
        }
    }
}
