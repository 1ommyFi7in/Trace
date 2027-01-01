import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QuarterView: View {
    @Environment(\.traceControlInk) private var controlInk
    @Bindable var model: QuarterModel
    var workspace: WorkspaceModel? = nil
    @State private var showPreview = false
    @State private var confirmPrivate = false
    @State private var showingMarkdown = false
    @State private var reports: ManagerReportSession?

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 760
            let compact = geometry.size.height < 500 || geometry.size.width < 580
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                if !compact {
                    TracePageHeader(title: model.isPrivate ? "Личные итоги" : "Итоги и отчёты",
                                    subtitle: "Выберите записи по дате создания и сохраните итог в Markdown.",
                                    eyebrow: model.isPrivate ? "Личное" : "Контекст") {
                        reportsButton
                        if wide { previewButton(wide: true) }
                    }
                }
                QuarterPeriodFields(model: model, period: $model.period)
                    .help("Записи отбираются по дате создания в указанном часовом поясе.")
                if let error = model.error ?? model.directoryError {
                    HStack {
                        TraceNotice(message: error)
                            .smokeRenderedLabel("quarter-error")
                        Button("Повторить") { Task { await model.refresh() } }.disabled(model.busy)
                    }
                }
                HStack(alignment: .top, spacing: TraceSpacing.panel) {
                    records
                        .frame(maxWidth: wide ? 330 : .infinity, maxHeight: .infinity)
                    if wide && !showPreview {
                        previewPanel
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .tracePanel()
                    }
                }
                TraceChoiceRow {
                    if model.cursor != nil {
                        Button("Показать ещё") { Task { await model.load(append: true) } }
                            .disabled(model.busy)
                    }
                    if let url = model.saved {
                        Button("Показать Markdown в Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                    if compact { reportsButton }
                    if !wide || compact { previewButton(wide: wide) }
                }
            }
            .padding(compact ? TraceSpacing.related : TraceSpacing.page)
        }
        .traceSectionBackground()
        .task { await model.refresh() }
        .onChange(of: model.period) { _, _ in Task { await model.load() } }
        .sheet(item: $reports) { session in
            if !model.isPrivate, let workspace {
                ManagerReportView(workspace: workspace, session: session)
            }
        }
        .onChange(of: workspace?.lastKnownScope) { _, known in
            if let known, let reports, reports.scope != known { self.reports = nil }
        }
        .sheet(isPresented: $showPreview) {
            previewSheet
        }
    }

    @ViewBuilder private var reportsButton: some View {
        if !model.isPrivate, let workspace, let scope = workspace.sharedSearchScope {
            Button("Отчёты руководителя", systemImage: "doc.text.magnifyingglass") {
                reports = ManagerReportSession(scope: scope, period: model.period)
            }
            .traceAction()
            .smokeRenderedLabel("manager-reports")
        }
    }

    private var records: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack {
                Text("Связанные записи")
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text("\(model.selected.count) из 100")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(model.selected.count > 100 ? TraceTheme.danger : TraceTheme.muted)
                    .help("Для одного отчёта можно выбрать до 100 записей.")
            }
            .padding([.horizontal, .top], TraceSpacing.panel)
            if model.rows.isEmpty && model.busy {
                TraceSkeleton(label: "Загружаем записи", rows: 3)
                    .padding(TraceSpacing.panel)
            } else if model.rows.isEmpty {
                ContentUnavailableView("Нет записей за этот период", systemImage: "calendar",
                                       description: Text("Выберите другой период или измените фильтры."))
            } else {
                List {
                    ForEach(model.rows) { entry in
                        let selected = model.selected.contains(entry.id)
                        Button {
                            if selected { model.selected.remove(entry.id) }
                            else { model.selected.insert(entry.id) }
                        } label: {
                            HStack(alignment: .top, spacing: TraceSpacing.inline) {
                                Image(systemName: selected ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(selected ? controlInk : TraceTheme.muted)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(TraceMarkdown.summary(entry.body))
                                        .font(.system(size: 13, weight: .semibold))
                                        .lineLimit(3)
                                    HStack {
                                        if let date = entry.creationDate { varDate(date) }
                                        Text(EntryPresentation.presentation(entry.kind).title)
                                    }
                                    .font(.caption)
                                    .foregroundStyle(TraceTheme.muted)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, TraceSpacing.inline)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityHint(selected ? "Убрать из отчёта" : "Включить в отчёт")
                        .smokeRenderedLabel("quarter-row:" + entry.id.uuidString.lowercased())
                    }
                }
                .traceRecordList()
            }
        }
        .background(TraceTheme.soft, in: RoundedRectangle(cornerRadius: TraceRadius.panel))
    }

    private func previewButton(wide: Bool) -> some View {
        Button(wide ? "Подготовить итоги" : "Посмотреть итоги…") {
            Task {
                await model.makePreview()
                if !wide { showPreview = model.preview != nil }
            }
        }
        .traceAction(primary: true)
        .disabled(model.busy || model.selected.isEmpty || model.selected.count > 100)
        .smokeRenderedLabel(!model.busy && !model.selected.isEmpty && model.selected.count <= 100
                            ? "quarter-prepare" : nil)
    }

    @ViewBuilder private var previewPanel: some View {
        if let preview = model.preview {
            report(preview)
        } else if model.busy && !model.rows.isEmpty {
            ProgressView("Загрузка данных…")
        } else {
            ContentUnavailableView("Предпросмотр", systemImage: "doc.text",
                                   description: Text("Выберите записи и нажмите «Подготовить итоги»."))
        }
    }

    private func report(_ preview: QuarterPreview) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TraceSegments("Вид отчёта", selection: $showingMarkdown, values: [false, true]) {
                $0 ? "Markdown" : "Предпросмотр"
            }
            .frame(maxWidth: 250)
            Divider()
            ScrollView {
                if showingMarkdown {
                    Text(verbatim: preview.markdown)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TraceMarkdownPreview(source: preview.markdown)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                if showPreview {
                    Button("Закрыть") { showPreview = false }.keyboardShortcut(.cancelAction)
                }
                Spacer()
                Button(model.isPrivate ? "Отдельный личный экспорт…" : "Сохранить Markdown…") {
                    if model.isPrivate { confirmPrivate = true }
                    else { save(preview, confirmedPrivate: false) }
                }
                .traceAction(primary: true)
                .disabled(model.busy)
                .smokeRenderedLabel("quarter-save")
            }
            .confirmationDialog("Экспортировать выбранные личные записи?", isPresented: $confirmPrivate) {
                Button("Подтвердить личный экспорт") { save(preview, confirmedPrivate: true) }
            } message: {
                Text("В отдельном локальном файле личные записи будут доступны в открытом виде.")
            }
        }
    }

    private func varDate(_ date: Date) -> some View {
        var format = Date.FormatStyle.dateTime.day().month().year()
        if let zone = TimeZone(identifier: model.period.timeZone) { format.timeZone = zone }
        return Text(date, format: format)
    }

    private var previewSheet: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(model.isPrivate ? "Предпросмотр личного Markdown" : "Предпросмотр Markdown")
                .font(.title2.weight(.semibold))
            if let preview = model.preview {
                report(preview)
                if let error = model.error {
                    Text(error).foregroundStyle(TraceTheme.danger)
                }
            } else {
                Text("Предпросмотр изменился. Подготовьте его заново.")
                Button("Закрыть") { showPreview = false }
            }
        }
        .padding(TraceSpacing.section)
        .frame(minWidth: 500, minHeight: 330)
    }

    private func save(_ preview: QuarterPreview, confirmedPrivate: Bool) {
        let panel = NSSavePanel()
        panel.title = model.isPrivate ? "Личный Markdown" : "Экспорт Markdown"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = (model.isPrivate ? "Trace-Private" : "Trace")
            + "-\(model.period.fileTag).md"
        panel.begin { answer in
            if answer == .OK, let url = panel.url {
                Task {
                    if await model.export(to: url, confirmedPrivate: confirmedPrivate, fingerprint: preview.fingerprint) {
                        showPreview = false
                    }
                }
            }
        }
    }
}

struct QuarterPeriodFields: View {
    let model: QuarterModel
    @Binding var period: QuarterPeriod
    var prefix = "quarter"
    var requiredProject = false
    var requiredPerson = false
    @State private var choosingWeek = false

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            TraceChoiceRow {
                HStack(spacing: TraceSpacing.inline) {
                    ForEach(QuarterPeriod.Unit.allCases) { unit in
                        Button(unit.rawValue) { period.unit = unit }
                            .traceAction(primary: period.unit == unit)
                            .accessibilityAddTraits(period.unit == unit ? .isSelected : [])
                            .smokeRenderedLabel(prefix + "-period:" + unit.rawValue)
                    }
                }
                periodControls
            }
            HStack(spacing: TraceSpacing.inline) {
                Picker("Проект", selection: $period.projectId) {
                    Text(requiredProject ? "Выберите проект" : "Все проекты").tag(UUID?.none)
                    ForEach(model.projects) { project in
                        Text(project.pickerLabel(in: model.projects)).tag(Optional(project.id))
                    }
                    if let id = period.projectId, !model.projects.contains(where: { $0.id == id }) {
                        Text("Выбранный проект").tag(Optional(id))
                    }
                }
                .smokeRenderedLabel(prefix + "-project")
                Picker("Человек", selection: $period.personId) {
                    Text(requiredPerson ? "Выберите человека" : "Все сотрудники").tag(UUID?.none)
                    ForEach(model.people) { person in
                        Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                    }
                    if let id = period.personId, !model.people.contains(where: { $0.id == id }) {
                        Text("Выбранный человек").tag(Optional(id))
                    }
                }
                .smokeRenderedLabel(prefix + "-person")
            }
            .labelsHidden()
            .frame(maxWidth: 480)
        }
    }

    private var periodControls: some View {
        HStack(spacing: TraceSpacing.inline) {
            if period.unit == .week {
                Button(period.weekLabel) { choosingWeek = true }
                    .traceAction()
                    .accessibilityLabel("Неделя " + period.weekLabel)
                    .smokeRenderedLabel(prefix + "-week")
                    .popover(isPresented: $choosingWeek) {
                        DatePicker("Выберите день недели", selection: $period.week, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                            .environment(\.calendar, period.calendar)
                            .environment(\.timeZone, period.calendar.timeZone)
                            .padding(TraceSpacing.panel)
                            .onChange(of: period.week) { choosingWeek = false }
                    }
            } else {
                if period.unit == .quarter {
                    Picker("Квартал", selection: $period.quarter) {
                        ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
                    }
                    .frame(maxWidth: 120)
                    .smokeRenderedLabel(prefix + "-number")
                } else {
                    Picker("Месяц", selection: $period.month) {
                        ForEach(1...12, id: \.self) { month in
                            Text(period.calendar.monthSymbols[month - 1].capitalized).tag(month)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 130)
                    .smokeRenderedLabel(prefix + "-month")
                }
                Stepper("Год: \(period.year.formatted(.number.grouping(.never)))",
                        value: $period.year, in: 1...9999)
                    .smokeRenderedLabel(prefix + "-year")
            }
            Picker("Часовой пояс", selection: $period.timeZone) {
                Text("UTC").tag("UTC")
                ForEach(TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(maxWidth: 155)
            .smokeRenderedLabel(prefix + "-zone")
        }
    }
}
