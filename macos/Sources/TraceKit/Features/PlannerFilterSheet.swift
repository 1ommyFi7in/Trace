import SwiftUI

struct PlannerFilterSheet: View {
    let workspace: WorkspaceModel
    let scope: SharedSearchScope
    let draft: PlannerFilters?

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var previous: [PlannerSavedFilter]?
    @State private var removing: PlannerSavedFilter?
    @State private var error: String?

    private var model: PlannerModel { workspace.planner }
    private var current: PlannerSnapshot? {
        guard workspace.sharedSearchScope == scope, model.scope == scope else { return nil }
        return model.snapshot
    }

    private var store: ScopedLocalStore<PlannerSavedFilter>? {
        #if TRACE_RELEASE_SMOKE
        nil
        #else
        PlannerSavedFilter.store(scope: scope)
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TraceSectionHeading(draft == nil ? "Мои фильтры" : "Сохранить фильтры",
                                symbol: "line.3.horizontal.decrease.circle", tint: TraceTheme.accent)
            if let error { TraceNotice(message: error) }
            if let snapshot = current, let previous {
                if let removing {
                    deletion(removing, previous: previous)
                } else if let draft {
                    saving(draft, snapshot: snapshot, previous: previous)
                } else {
                    library(previous, snapshot: snapshot)
                }
            }
            HStack {
                Spacer()
                Button("Закрыть") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .smokeRenderedLabel("planner-filter-close")
            }
        }
        .frame(width: 420, alignment: .leading)
        .padding(TraceSpacing.section)
        .onAppear(perform: load)
        .onChange(of: workspace.sharedSearchScope) { dismiss() }
    }

    private func saving(_ filters: PlannerFilters, snapshot: PlannerSnapshot,
                        previous: [PlannerSavedFilter]) -> some View {
        let item = PlannerSavedFilter(name: name, filters: filters)
        let duplicate = item.conflicts(with: previous)
        return VStack(alignment: .leading, spacing: TraceSpacing.related) {
            description(filters, snapshot: snapshot)
            TextField("Название набора", text: $name)
                .textFieldStyle(.roundedBorder)
                .smokeRenderedLabel("planner-filter-name")
            Text(duplicate ? "Это название уже занято." : "До 60 символов. Набор хранится на этом Mac для текущей базы.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Сохранить") {
                if persist(previous + [item]) { dismiss() }
            }
            .keyboardShortcut(.defaultAction)
            .traceAction(primary: true)
            .disabled(!item.valid || duplicate || !filters.available(in: snapshot))
            .smokeRenderedLabel("planner-filter-save")
        }
    }

    private func library(_ items: [PlannerSavedFilter], snapshot: PlannerSnapshot) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            if items.isEmpty {
                Text("Выберите фильтры в планировщике и нажмите «Сохранить» рядом с поиском.")
                    .fixedSize(horizontal: false, vertical: true)
                    .smokeRenderedLabel("planner-filters-empty")
            } else {
                ScrollView {
                    LazyVStack(spacing: TraceSpacing.inline) {
                        ForEach(items) { item in
                            HStack(spacing: TraceSpacing.related) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name).font(.headline).lineLimit(2)
                                    description(item.filters, snapshot: snapshot)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Button("Применить") {
                                    if current != nil && model.restore(item, scope: scope) { dismiss() }
                                }
                                .traceAction()
                                .disabled(!item.filters.available(in: snapshot))
                                .smokeRenderedLabel("planner-filter-apply:" + item.name)
                                Button("Удалить «\(item.name)»", systemImage: "trash") { removing = item }
                                    .labelStyle(.iconOnly)
                                    .help("Удалить набор")
                                    .smokeRenderedLabel("planner-filter-delete:" + item.name)
                            }
                            .tracePanel(padding: TraceSpacing.related)
                        }
                    }
                }
                .frame(height: 210)
            }
        }
    }

    private func description(_ filters: PlannerFilters, snapshot: PlannerSnapshot) -> some View {
        var values = [String]()
        if let kind = filters.kind { values.append(kind.title) }
        if let owner = filters.owner { values.append(snapshot.owner(owner)) }
        if let project = filters.project { values.append(snapshot.project(project)) }
        if LocalListFilter.active(filters.query) { values.append("«" + filters.query + "»") }
        return VStack(alignment: .leading, spacing: 4) {
            Text(values.joined(separator: " · ")).lineLimit(3)
            if !filters.available(in: snapshot) {
                Text("Ответственный или проект недоступен.").foregroundStyle(.primary)
            }
        }
        .font(.callout).foregroundStyle(.secondary)
    }

    private func deletion(_ item: PlannerSavedFilter, previous: [PlannerSavedFilter]) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text("Удалить набор «\(item.name)»?").font(.headline)
            HStack {
                Button("Отмена") { removing = nil }
                Button("Удалить", role: .destructive) {
                    if persist(previous.filter { $0.id != item.id }) { removing = nil }
                }
                .smokeRenderedLabel("planner-filter-delete-confirm")
            }
        }
    }

    private func load() {
        guard current != nil else { return }
        do {
            let items = try store?.load() ?? model.savedFilters
            model.savedFilters = items
            previous = items
        } catch {
            self.error = "Не удалось прочитать сохранённые фильтры. Проверьте права доступа к каталогу Trace."
        }
    }

    private func persist(_ items: [PlannerSavedFilter]) -> Bool {
        guard current != nil, let previous else { return false }
        do {
            try store?.save(items, replacing: previous)
            model.savedFilters = items
            self.previous = items
            self.error = nil
            return true
        } catch {
            self.error = "Не удалось сохранить изменения. Проверьте права доступа или откройте наборы заново."
            return false
        }
    }
}
