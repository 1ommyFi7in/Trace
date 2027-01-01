import SwiftUI

extension ProjectPortfolioEditor {
    var binding: Binding<ProjectPortfolioRequest> {
        Binding(get: { self.draft }, set: { self.update($0) })
    }
}

struct ProjectPortfolioView: View {
    let workspace: WorkspaceModel
    let session: ProjectPortfolioSession
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var attempt = 0
    @State private var query = ""
    @State private var risksOnly = false
    @State private var showingHealth = false
    @FocusState private var searchFocused: Bool

    private var isCurrent: Bool { session.isCurrent(workspace.sharedSearchScope) }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            if let editor = session.editor {
                ProjectPortfolioRequestView(draft: editor.binding, isCurrent: { editor.isOpen && isCurrent }) {
                    session.closeRequest(editor)
                }
            } else if showingHealth && !session.expired {
                ProjectHealthView(workspace: workspace, session: session) {
                    showingHealth = false
                }
            } else if !session.expired {
                HStack {
                    Text("Портфель проектов")
                        .font(.system(size: 26, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if session.portfolio != nil, isCurrent {
                        Button("Здоровье проектов", systemImage: "waveform.path.ecg") {
                            searchFocused = false
                            showingHealth = true
                        }
                        .traceAction()
                        .smokeRenderedLabel("portfolio-health")
                    }
                    Button("Закрыть") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .smokeRenderedLabel("portfolio-close")
                }
                if let portfolio = session.portfolio {
                    projects(portfolio)
                } else if !isCurrent {
                    TraceNotice(message: "Подключение к хранилищу недоступно. Повторите подключение (⌘R).")
                } else if let error {
                    TraceNotice(message: error)
                    Button("Повторить") { attempt += 1 }
                        .smokeRenderedLabel("portfolio-retry")
                } else {
                    TraceSkeleton(label: "Загружаем проекты и поручения")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .padding(TraceSpacing.panel)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: isCurrent ? attempt : nil) { await load() }
        .interactiveDismissDisabled(session.editor != nil)
    }

    private func load() async {
        guard session.shouldLoad(workspace.sharedSearchScope) else { return }
        error = nil
        do {
            let snapshot = try await workspace.client.plannerSnapshot()
            guard !Task.isCancelled, isCurrent else { return }
            let data = ProjectPortfolio(snapshot: snapshot, now: Date(), zone: workspace.focus.calendarZone)
            session.receive(data, current: workspace.sharedSearchScope)
        } catch {
            guard !Task.isCancelled, isCurrent else { return }
            self.error = directoryMessage(error)
        }
    }

    private func projects(_ portfolio: ProjectPortfolio) -> some View {
        let rows = portfolio.filtered(query: query, risksOnly: risksOnly)
        let risks = rows.lazy.filter { $0.needsAttention }.count
        let open = rows.reduce(0) { $0 + $1.tasks.count }
        let overdue = rows.reduce(0) { $0 + $1.overdue }
        return VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(alignment: .top, spacing: TraceSpacing.related) {
                TraceListSearch(query: $query, label: "Проект, ключ или руководитель",
                                identifier: "portfolio-search", focus: $searchFocused)
                    .smokeRenderedLabel("portfolio-search")
                Button("Требуют внимания", systemImage: "exclamationmark.triangle") { risksOnly.toggle() }
                    .traceAction(primary: risksOnly)
                    .accessibilityAddTraits(risksOnly ? .isSelected : [])
                    .smokeRenderedLabel("portfolio-risk")
            }
            HStack(spacing: TraceSpacing.panel) {
                Text("Проектов \(rows.count)").smokeRenderedLabel("portfolio-count:\(rows.count)")
                Text("С риском \(risks)").smokeRenderedLabel("portfolio-at-risk:\(risks)")
                Text("Открыто \(open)").smokeRenderedLabel("portfolio-open-count:\(open)")
                Text("Просрочено \(overdue)").smokeRenderedLabel("portfolio-overdue:\(overdue)")
            }
            .font(.callout.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            if rows.isEmpty {
                Text(portfolio.rows.isEmpty ? "Нет проектов вне архива" : "Нет проектов с такими условиями")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .smokeRenderedLabel("portfolio-empty")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(rows) { row in
                                if row.id != rows.first?.id { Divider() }
                                project(row).id(row.id)
                            }
                        }
                        .padding(.horizontal, TraceSpacing.panel)
                    }
                    .onChange(of: rows.first?.id) { _, first in
                        if let first { proxy.scrollTo(first, anchor: .top) }
                    }
                    .traceSurface()
                }
            }
        }
    }

    private func project(_ row: ProjectPortfolio.Row) -> some View {
        let id = row.id.uuidString
        let state = ProjectState(rawValue: row.project.state)?.title ?? row.project.state
        return VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(spacing: TraceSpacing.related) {
                Button {
                    guard isCurrent else { return }
                    dismiss()
                    Task { await workspace.openLinkedProject(row.id, scope: session.scope) }
                } label: {
                    HStack(spacing: TraceSpacing.inline) {
                        DirectoryGlyph(item: .project(row.project), size: 32)
                        Text(row.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                        if row.needsAttention {
                            Text("Требует внимания")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(TraceTheme.warning)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(TraceTheme.warning.opacity(0.13), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
                        }
                        Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isCurrent)
                .help("Открыть проект «\(row.title)»")
                .smokeRenderedLabel("portfolio-open:" + id)
                Spacer(minLength: 0)
                Button("Запросить статус", systemImage: "text.bubble") {
                    guard isCurrent else { return }
                    session.openRequest(row)
                }
                .traceAction()
                .disabled(!row.canRequest || !isCurrent)
                .help(row.canRequest ? "Подготовить текст для ответственного" : "Нет открытых поручений с ответственным")
                .smokeRenderedLabel("portfolio-request:" + id)
            }
            HStack(spacing: TraceSpacing.related) {
                Text(state)
                if let target = row.project.targetDate {
                    Text((row.targetExpired ? "Срок проекта истёк " : "Срок проекта ") + target)
                        .foregroundStyle(row.targetExpired ? Color.red : Color.secondary)
                }
                if let lead = row.lead { Text(lead).lineLimit(1) }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            HStack(spacing: TraceSpacing.panel) {
                Text("Открыто \(row.tasks.count)")
                    .smokeRenderedLabel("portfolio-open-count:\(id):\(row.tasks.count)")
                Text("Просрочено \(row.overdue)")
                    .foregroundStyle(row.overdue > 0 ? TraceTheme.danger : TraceTheme.muted)
                    .smokeRenderedLabel("portfolio-overdue:\(id):\(row.overdue)")
                if row.unassigned > 0 {
                    Text("Без ответственного \(row.unassigned)")
                        .smokeRenderedLabel("portfolio-unassigned:\(id):\(row.unassigned)")
                }
                if row.undated > 0 {
                    Text("Без срока \(row.undated)")
                        .smokeRenderedLabel("portfolio-undated:\(id):\(row.undated)")
                }
            }
            .font(.callout)
            .monospacedDigit()
        }
        .padding(.vertical, TraceSpacing.related)
        .smokeRenderedLabel("portfolio-row:" + id)
    }
}
