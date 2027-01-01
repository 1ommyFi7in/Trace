import SwiftUI

struct GrowthView: View {
    @Bindable var model: GrowthModel
    let openPeople: () -> Void
    @FocusState private var searching: Bool

    var body: some View {
        let request = model.accessRequest
        GeometryReader { area in
            if model.authenticated {
                content(wide: area.size.width >= 780)
            } else {
                GrowthAccess(model: model)
            }
        }
        .traceSectionBackground()
        .task(id: request) {
            guard let request, request == model.accessRequest else { return }
            await model.unlock()
        }
        .sheet(item: $model.editor) { item in
            GrowthEditor(model: model, editing: item)
        }
    }

    private func content(wide: Bool) -> some View {
        let visible = model.visible
        let canCreate = model.people.contains { $0.archivedAt == nil }
        return VStack(alignment: .leading, spacing: TraceSpacing.panel) {
            if wide {
                TracePageHeader(title: WorkspaceSection.growth.title) { actions(canCreate) }
            } else {
                HStack {
                    Text("Т-Рост").font(.title2.bold())
                    Spacer()
                    actions(canCreate)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: TraceSpacing.related) {
                    search.frame(minWidth: 230)
                    statusFilter
                }
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    search
                    statusFilter
                }
            }
            if let error = model.error {
                TraceNotice(message: error)
            }
            if model.busy && model.items.isEmpty && model.editor == nil {
                TraceSkeleton(label: "Загружаем заявки")
                    .tracePanel()
                    .smokeRenderedLabel("growth-loading")
            } else if model.items.isEmpty && model.error == nil {
                ContentUnavailableView {
                    Label("Пока нет заявок", systemImage: WorkspaceSection.growth.symbol)
                } description: {
                    Text(canCreate ? "Выберите сотрудника и подготовьте обоснование повышения по шаблону."
                                   : "Сначала добавьте сотрудника в разделе «Люди».")
                } actions: {
                    if !canCreate { Button("Перейти к людям", action: openPeople).traceAction(primary: true) }
                }
            } else if visible.isEmpty && model.error == nil {
                ContentUnavailableView {
                    Label("Заявки не найдены", systemImage: "magnifyingglass")
                } actions: {
                    Button("Сбросить фильтры", action: model.resetFilters)
                }
            } else if !visible.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { item in
                            if item.id != visible.first?.id { Divider() }
                            row(item, wide: wide)
                        }
                    }
                    .padding(.horizontal, TraceSpacing.panel)
                    .traceSurface()
                }
                Text("Показано \(visible.count) из \(model.items.count)")
                    .font(.caption).foregroundStyle(TraceTheme.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(wide ? TraceSpacing.page : TraceSpacing.panel)
    }

    @ViewBuilder private func actions(_ canCreate: Bool) -> some View {
        Button("Обновить список", systemImage: "arrow.clockwise") { Task { await model.load() } }
            .labelStyle(.iconOnly).traceAction().help("Обновить список").disabled(model.busy)
        Button("Новая заявка", systemImage: "plus") {
            model.saveError = nil
            model.editor = GrowthDraft(people: model.people)
        }
        .traceAction(primary: true)
        .disabled(model.busy || !canCreate)
        .smokeRenderedLabel("growth-new")
    }

    private var search: some View {
        HStack(spacing: 6) {
            Button("Поиск по заявкам", systemImage: "magnifyingglass") { searching = true }
                .labelStyle(.iconOnly).buttonStyle(.plain)
                .keyboardShortcut("f").help("Поиск по заявкам (⌘F)")
            TextField("Сотрудник, грейд, профессия или текст", text: $model.query)
                .textFieldStyle(.roundedBorder)
                .focused($searching).smokeRenderedLabel("growth-query")
            if !model.query.isEmpty {
                Button("Очистить", systemImage: "xmark.circle.fill") { model.query = "" }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
        }
    }

    private var statusFilter: some View {
        Picker("Статус", selection: $model.status) {
            Text("Все статусы").tag(GrowthStatus?.none)
            ForEach(GrowthStatus.allCases) { Text($0.title).tag(Optional($0)) }
        }
        .frame(width: 156)
        .labelsHidden()
    }

    private func row(_ item: GrowthRequest, wide: Bool) -> some View {
        let person = model.person(item)
        let status = Label(item.status.title, systemImage: item.status.symbol)
            .foregroundStyle(item.status == .approved ? TraceTheme.ocean : TraceTheme.muted)
            .fixedSize()
        return Button {
            model.saveError = nil
            model.editor = GrowthDraft(item)
        } label: {
            HStack(spacing: TraceSpacing.related) {
                if let person { DirectoryGlyph(item: .person(person), size: 36) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(person?.name ?? "Сотрудник недоступен").font(.headline)
                    if let transition = item.transition {
                        Text(transition).font(.callout.weight(.medium))
                            .help(transition)
                    }
                    if !wide { status.font(.caption) }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if wide {
                    status.frame(width: 165, alignment: .leading)
                    if let date = focusDate(item.updatedAt) {
                        Text(date, format: .dateTime.day().month().year()).foregroundStyle(TraceTheme.muted)
                            .frame(width: 110, alignment: .trailing)
                    }
                }
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(.vertical, TraceSpacing.panel)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .smokeRenderedLabel("growth-row-" + item.id.uuidString)
    }
}

struct GrowthAccess: View {
    let model: GrowthModel

    var body: some View {
        VStack(spacing: TraceSpacing.related) {
            Image(systemName: "touchid").font(.system(size: 44)).foregroundStyle(TraceTheme.accent)
            Text("Заявки на Т-Рост").font(.title2.bold())
            Text(model.error ?? accessMessage)
                .smokeRenderedLabel(model.error == nil ? nil : "growth-denied")
                .multilineTextAlignment(.center)
                .foregroundStyle(TraceTheme.muted)
                .frame(maxWidth: 340)
            Button("Подтвердить доступ") { Task { await model.unlock() } }
                .traceAction(primary: true).disabled(!model.canUnlock)
                .smokeRenderedLabel("growth-unlock")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var accessMessage: String {
        if !model.canUnlock && !model.checking { return "Подключитесь к базе, чтобы открыть заявки." }
        return "Подтвердите доступ через Touch ID или пароль Mac, чтобы просмотреть заявки."
    }
}
