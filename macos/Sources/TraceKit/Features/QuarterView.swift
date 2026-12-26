import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QuarterView: View {
    @Bindable var model: QuarterModel
    @State private var showPreview = false
    @State private var confirmPrivate = false

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TraceSectionHeading("Период отчёта", symbol: "calendar.badge.clock", tint: .cyan)
            TraceChoiceRow(spacing: TraceSpacing.related) {
                Picker("Квартал", selection: $model.period.quarter) {
                    ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
                }
                Stepper("Год: \(model.period.year.formatted(.number.grouping(.never)))",
                        value: $model.period.year, in: 1...9999)
                Picker("Часовой пояс", selection: $model.period.timeZone) {
                    Text("UTC").tag("UTC")
                    ForEach(TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }, id: \.self) { Text($0).tag($0) }
                }
            }
            .tracePanel()
            Text("Выберите записи для итогов. Trace использует дату их создания в указанном часовом поясе.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let error = model.error {
                HStack {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                    Button("Повторить") { Task { await model.load() } }.disabled(model.busy)
                }
            }
            if model.rows.isEmpty && !model.busy {
                ContentUnavailableView("Нет записей за этот квартал", systemImage: "calendar",
                                       description: Text("Попробуйте выбрать другой квартал или год."))
            } else {
                List {
                    ForEach(model.rows) { entry in
                        Toggle(isOn: Binding(
                            get: { model.selected.contains(entry.id) },
                            set: { marked in
                                if marked { model.selected.insert(entry.id) }
                                else { model.selected.remove(entry.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(TraceMarkdown.summary(entry.body)).lineLimit(3)
                                if let date = entry.creationDate {
                                    varDate(date)
                                }
                            }
                        }
                    }
                }
                .traceRecordList()
                .traceSurface()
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
                Button("Посмотреть итоги…") {
                    Task {
                        await model.makePreview()
                        showPreview = model.preview != nil
                    }
                }
                .traceAction(primary: true)
                .disabled(model.busy || model.selected.isEmpty || model.selected.count > 100)
            }
        }
        .padding(TraceSpacing.section)
        .traceSectionBackground()
        .task { await model.load() }
        .onChange(of: model.period) { _, _ in Task { await model.load() } }
        .sheet(isPresented: $showPreview) {
            previewSheet
        }
    }

    private func varDate(_ date: Date) -> some View {
        var format = Date.FormatStyle.dateTime.day().month().year()
        if let zone = TimeZone(identifier: model.period.timeZone) { format.timeZone = zone }
        return Text(date, format: format)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var previewSheet: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(model.isPrivate ? "Предпросмотр личного Markdown" : "Предпросмотр Markdown")
                .font(.title2.weight(.semibold))
            if let preview = model.preview {
                ScrollView {
                    Text(verbatim: preview.markdown)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let error = model.error {
                    Text(error).foregroundStyle(.orange)
                }
                HStack {
                    Button("Закрыть") { showPreview = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button(model.isPrivate ? "Отдельный личный экспорт…" : "Сохранить Markdown…") {
                        if model.isPrivate { confirmPrivate = true }
                        else { save(preview, confirmedPrivate: false) }
                    }
                    .traceAction(primary: true)
                    .disabled(model.busy)
                }
                .confirmationDialog("Экспортировать выбранные личные записи?", isPresented: $confirmPrivate) {
                    Button("Подтвердить личный экспорт") { save(preview, confirmedPrivate: true) }
                } message: {
                    Text("В отдельном локальном файле личные записи будут доступны в открытом виде.")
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
        panel.title = model.isPrivate ? "Личный Markdown" : "Фактура к кварталу"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = (model.isPrivate ? "Trace-Private" : "Trace")
            + "-\(model.period.year)-Q\(model.period.quarter).md"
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
