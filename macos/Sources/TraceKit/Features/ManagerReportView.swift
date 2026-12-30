import AppKit
import SwiftUI

struct ManagerReportSession: Identifiable {
    let id = UUID()
    let scope: SharedSearchScope
    let period: QuarterPeriod
}

struct ManagerReportView: View {
    private struct Draft {
        let kind: ManagerReportKind
        let period: QuarterPeriod
        let now: Date
        let source: ManagerReport
    }

    private struct Export {
        let url: URL
        let format: ManagerReportFormat
        let text: String
    }

    private enum Pending { case close, generate }

    let workspace: WorkspaceModel
    let session: ManagerReportSession
    @Environment(\.dismiss) private var dismiss
    @State private var kind = ManagerReportKind.status
    @State private var period: QuarterPeriod
    @State private var configuring = true
    @State private var draft: Draft?
    @State private var text = ""
    @State private var saved: Export?
    @State private var pending: Pending?
    @State private var error: String?
    @State private var focused = false
    @State private var operation: Task<Void, Never>?

    init(workspace: WorkspaceModel, session: ManagerReportSession) {
        self.workspace = workspace
        self.session = session
        _period = State(initialValue: session.period)
    }

    private var available: Bool {
        workspace.sharedSearchScope == session.scope && !workspace.importBusy && !workspace.transfer.busy
            && !workspace.quarter.isPrivate && workspace.quarter.active
    }

    private var unsaved: Bool {
        guard let draft else { return false }
        return text != draft.source.markdown && text != saved?.text
    }

    private var missingFilter: String? {
        if kind.needsPerson && period.personId == nil { return "Выберите человека для отчёта." }
        if kind.needsProject && period.projectId == nil { return "Выберите проект для отчёта." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            HStack(spacing: TraceSpacing.related) {
                if !configuring {
                    Button("Параметры", systemImage: "chevron.left") {
                        error = nil
                        configuring = true
                    }
                    .traceAction()
                    .smokeRenderedLabel("report-settings")
                }
                Text(configuring ? "Отчёты руководителя" : kind.title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Закрыть") { request(.close) }
                    .keyboardShortcut(.cancelAction)
                    .smokeRenderedLabel("report-close")
            }
            if configuring {
                settings
            } else {
                TraceMarkdownEditor(text: $text, label: "Текст отчёта", minHeight: 140, focus: $focused,
                                    accessibilityID: "report-body", onEscape: { request(.close) },
                                    showsToolbarLabels: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .smokeRenderedLabel("report-body")
            }
            status
            Divider()
            if configuring { generationControls } else { exportControls }
        }
        .padding(TraceSpacing.section)
        .frame(minWidth: 530, idealWidth: 680, minHeight: 380, idealHeight: 500)
        .disabled(operation != nil)
        .interactiveDismissDisabled(operation != nil || unsaved)
        .confirmationDialog("Отбросить изменения отчёта?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { next in
            Button(next == .generate ? "Заменить отчёт" : "Закрыть без сохранения", role: .destructive) {
                perform(next)
            }
            Button("Продолжить редактирование", role: .cancel) {}
        } message: { _ in
            Text("В тексте остались правки, которые вы ещё не сохранили.")
        }
        .onDisappear { operation?.cancel() }
    }

    private var settings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.panel) {
                VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                    Picker("Вид отчёта", selection: $kind) {
                        ForEach(ManagerReportKind.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .smokeRenderedLabel("report-kind")
                    Text(kind.explanation)
                        .font(.callout)
                        .foregroundStyle(TraceTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .tracePanel()
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    Text("Период и фильтры").font(.headline).accessibilityAddTraits(.isHeader)
                    QuarterPeriodFields(model: workspace.quarter, period: $period, prefix: "report",
                                        requiredProject: kind.needsProject, requiredPerson: kind.needsPerson)
                    if let problem = workspace.quarter.directoryError {
                        TraceNotice(message: problem)
                    }
                    if let missingFilter {
                        Text(missingFilter).foregroundStyle(TraceTheme.warning)
                    }
                }
                .tracePanel()
                Label("Учитываются общие записи по фильтрам, включая неотмеченные в «Итогах».",
                      systemImage: "person.2")
                    .font(.callout)
                    .foregroundStyle(TraceTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: kind) { error = nil }
        .onChange(of: period) { error = nil }
    }

    @ViewBuilder private var status: some View {
        if !available {
            TraceNotice(message: "Хранилище недоступно. Проверьте подключение перед сохранением.")
        } else if operation != nil {
            ProgressView(configuring ? "Собираем отчёт…" : "Проверяем данные перед сохранением…")
                .controlSize(.small)
        } else if let error {
            TraceNotice(message: error)
        } else if !configuring {
            if let saved, saved.text == text {
                HStack {
                    Label("Сохранено · " + saved.format.title, systemImage: "checkmark.circle")
                        .foregroundStyle(TraceTheme.ocean)
                        .smokeRenderedLabel("report-saved:" + saved.format.rawValue)
                    Button("Показать в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([saved.url])
                    }
                    .buttonStyle(.borderless)
                }
            } else {
                Text("Сохранение на Mac. Для Confluence создаётся файл XHTML.")
                    .font(.callout)
                    .foregroundStyle(TraceTheme.muted)
            }
        }
    }

    private var generationControls: some View {
        HStack {
            if let draft {
                Button("Вернуться к тексту") {
                    kind = draft.kind
                    period = draft.period
                    error = nil
                    configuring = false
                    focused = true
                }
                .traceAction()
            }
            Spacer()
            Button("Сформировать отчёт", systemImage: "doc.text") { request(.generate) }
                .keyboardShortcut(.defaultAction)
                .traceAction(primary: true)
                .disabled(!available || missingFilter != nil)
                .smokeRenderedLabel("report-generate")
        }
    }

    private var exportControls: some View {
        HStack(spacing: TraceSpacing.inline) {
            Button("Обновить", systemImage: "arrow.clockwise") { request(.generate) }
                .traceAction()
                .help("Собрать отчёт по текущим данным")
                .disabled(!available)
            Spacer(minLength: 0)
            ForEach(ManagerReportFormat.allCases) { format in
                Button(format.title) { save(format) }
                    .traceAction()
                    .help("Сохранить файл .\(format.fileExtension)")
                    .disabled(!available || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .smokeRenderedLabel("report-export:" + format.rawValue)
            }
        }
    }

    private func request(_ next: Pending) {
        guard operation == nil else { return }
        if unsaved { pending = next } else { perform(next) }
    }

    private func perform(_ next: Pending) {
        pending = nil
        if next == .close {
            dismiss()
            return
        }
        guard available, missingFilter == nil else { return }
        let now = Date()
        error = nil
        operation = Task { @MainActor [kind, period] in
            defer { operation = nil }
            do {
                let report = try await workspace.client.managerReport(kind: kind, period: period, now: now)
                guard !Task.isCancelled, available else { return }
                // A failed refresh must leave the previous text intact.
                draft = Draft(kind: kind, period: period, now: now, source: report)
                text = report.markdown
                saved = nil
                configuring = false
                focused = true
            } catch {
                if !Task.isCancelled { self.error = directoryMessage(error) }
            }
        }
    }

    private func save(_ format: ManagerReportFormat) {
        guard let draft, available, operation == nil else { return }
        let content = text
        error = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            guard let url = await ManagerReportExport.destination(for: format, fileTag: draft.period.fileTag),
                  !Task.isCancelled, available else { return }
            do {
                // Recheck the same time window after the save panel, including the source revisions.
                let current = try await workspace.client.managerReport(kind: draft.kind, period: draft.period, now: draft.now)
                guard !Task.isCancelled, available else { return }
                guard current == draft.source, content == text else {
                    error = "Данные изменились. Скопируйте нужные правки и обновите отчёт перед сохранением."
                    return
                }
                try ManagerReportExport.write(markdown: content, format: format, to: url)
                saved = Export(url: url, format: format, text: content)
            } catch let problem as ManagerReportExport.Failure {
                error = problem.localizedDescription
            } catch {
                if !Task.isCancelled { self.error = directoryMessage(error) }
            }
        }
    }
}

private extension ManagerReportKind {
    var explanation: String {
        switch self {
        case .status: "Общий статус за выбранную неделю, месяц или квартал."
        case .project: "Сводка работы по выбранному проекту."
        case .commitments: "Какие поручения выполнены и какие договорённости остаются открытыми."
        case .achievements: "История результатов сотрудника за период."
        case .review: "Материалы для разговора о результатах работы и вопросах на обсуждение."
        case .growth: "Черновик плана развития, который можно уточнить вместе с сотрудником."
        }
    }
}
