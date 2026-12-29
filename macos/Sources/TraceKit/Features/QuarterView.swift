import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QuarterView: View {
    @Bindable var model: QuarterModel
    @State private var showPreview = false
    @State private var confirmPrivate = false
    @State private var showingMarkdown = false
    @State private var choosingWeek = false

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 760
            let compact = geometry.size.height < 500 || geometry.size.width < 580
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                if !compact {
                    TracePageHeader(title: model.isPrivate ? "Личные итоги" : "Итоги и отчёты",
                                    subtitle: "Выберите записи по дате создания и сохраните итог в Markdown.",
                                    eyebrow: model.isPrivate ? "Личное" : "Контекст") {
                        if wide { previewButton(wide: true) }
                    }
                }
                period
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
                    if !wide || compact { previewButton(wide: wide) }
                }
            }
            .padding(compact ? TraceSpacing.related : TraceSpacing.page)
        }
        .traceSectionBackground()
        .task { await model.refresh() }
        .onChange(of: model.period) { _, _ in Task { await model.load() } }
        .sheet(isPresented: $showPreview) {
            previewSheet
        }
    }

    private var period: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            TraceChoiceRow {
                HStack(spacing: TraceSpacing.inline) {
                    ForEach(QuarterPeriod.Unit.allCases) { unit in
                        Button(unit.rawValue) { model.period.unit = unit }
                            .traceAction(primary: model.period.unit == unit)
                            .accessibilityAddTraits(model.period.unit == unit ? .isSelected : [])
                            .smokeRenderedLabel("quarter-period:" + unit.rawValue)
                    }
                }
                periodControls
            }
            HStack(spacing: TraceSpacing.inline) {
                Picker("Проект", selection: $model.period.projectId) {
                    Text("Все проекты").tag(UUID?.none)
                    ForEach(model.projects) { project in
                        Text(project.pickerLabel(in: model.projects)).tag(Optional(project.id))
                    }
                    if let id = model.period.projectId, !model.projects.contains(where: { $0.id == id }) {
                        Text("Выбранный проект").tag(Optional(id))
                    }
                }
                .smokeRenderedLabel("quarter-project")
                Picker("Человек", selection: $model.period.personId) {
                    Text("Все сотрудники").tag(UUID?.none)
                    ForEach(model.people) { person in
                        Text(person.pickerLabel(in: model.people)).tag(Optional(person.id))
                    }
                    if let id = model.period.personId, !model.people.contains(where: { $0.id == id }) {
                        Text("Выбранный человек").tag(Optional(id))
                    }
                }
                .smokeRenderedLabel("quarter-person")
            }
            .labelsHidden()
            .frame(maxWidth: 480)
        }
        .help("Записи отбираются по дате создания в указанном часовом поясе.")
    }

    private var periodControls: some View {
        HStack(spacing: TraceSpacing.inline) {
            if model.period.unit == .week {
                Button(model.period.weekLabel) { choosingWeek = true }
                    .traceAction()
                    .accessibilityLabel("Неделя " + model.period.weekLabel)
                    .smokeRenderedLabel("quarter-week")
                    .popover(isPresented: $choosingWeek) {
                        DatePicker("Выберите день недели", selection: $model.period.week, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                            .environment(\.calendar, model.period.calendar)
                            .environment(\.timeZone, model.period.calendar.timeZone)
                            .padding(TraceSpacing.panel)
                            .onChange(of: model.period.week) { choosingWeek = false }
                    }
            } else {
                if model.period.unit == .quarter {
                    Picker("Квартал", selection: $model.period.quarter) {
                        ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
                    }
                    .frame(maxWidth: 120)
                    .smokeRenderedLabel("quarter-number")
                } else {
                    Picker("Месяц", selection: $model.period.month) {
                        ForEach(1...12, id: \.self) { month in
                            Text(model.period.calendar.monthSymbols[month - 1].capitalized).tag(month)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 130)
                    .smokeRenderedLabel("quarter-month")
                }
                Stepper("Год: \(model.period.year.formatted(.number.grouping(.never)))",
                        value: $model.period.year, in: 1...9999)
                    .smokeRenderedLabel("quarter-year")
            }
            Picker("Часовой пояс", selection: $model.period.timeZone) {
                Text("UTC").tag("UTC")
                ForEach(TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(maxWidth: 155)
            .smokeRenderedLabel("quarter-zone")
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
            if model.rows.isEmpty && !model.busy {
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
                                    .foregroundStyle(selected ? Color.accentColor : TraceTheme.muted)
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
        } else if model.busy {
            ProgressView("Загрузка данных…")
        } else {
            ContentUnavailableView("Предпросмотр", systemImage: "doc.text",
                                   description: Text("Выберите записи и нажмите «Подготовить итоги»."))
        }
    }

    private func report(_ preview: QuarterPreview) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Picker("Вид отчёта", selection: $showingMarkdown) {
                Text("Предпросмотр").tag(false)
                Text("Markdown").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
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
