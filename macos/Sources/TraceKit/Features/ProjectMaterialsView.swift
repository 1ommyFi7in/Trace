import AppKit
import SwiftUI
import UniformTypeIdentifiers

#if TRACE_RELEASE_SMOKE
@MainActor public enum ProjectMaterialsSmoke {
    public static var destination: URL?
}
#endif

struct ProjectMaterialsView: View {
    @Bindable var model: ProjectMaterials
    let canStartMeeting: Bool
    let isCurrent: () -> Bool
    let startMeeting: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirmReplace = false
    @State private var confirmClose = false
    @State private var notice: String?
    @State private var saving = false
    @State private var savedText: String?

    private var canUseText: Bool { !TraceMarkdown.canonicalSource(model.text).isEmpty }
    private var hasUnsavedEdits: Bool { model.hasEdits && savedText != model.text }
    private var canCreateMeeting: Bool {
        canStartMeeting && model.generatedMode == .agenda && model.mode == .agenda &&
            model.project.archivedAt == nil && model.project.state == ProjectState.active.rawValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text(model.project.title).font(.title2.bold()).lineLimit(2).accessibilityAddTraits(.isHeader)
            HStack(spacing: TraceSpacing.inline) {
                ForEach(ProjectMaterialMode.allCases) { mode in
                    Button(mode.title) { model.mode = mode }
                        .traceAction(primary: model.mode == mode)
                        .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
                        .smokeRenderedLabel("materials-" + mode.rawValue)
                }
                Spacer()
                if model.mode == .report {
                    Picker("Период", selection: $model.days) {
                        ForEach([7, 14, 30], id: \.self) { days in
                            Text("\(days) дней").tag(days)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .smokeRenderedLabel("materials-days")
                }
            }
            if model.mode == .report {
                Text("\(model.period) · Решения и завершения за период, открытые дела и риски на сегодня")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: TraceSpacing.panel) {
                sources
                    .frame(width: 330)
                editor
            }
            Divider()
            actions
        }
        .padding(TraceSpacing.section)
        .frame(width: 800, height: 570)
        .disabled(saving)
        .task { await model.load() }
        .onChange(of: model.text) { notice = nil }
        .interactiveDismissDisabled(saving || hasUnsavedEdits)
        .alert("Заменить отредактированный текст?", isPresented: $confirmReplace) {
            Button("Заменить", role: .destructive) { model.compose() }
            Button("Оставить", role: .cancel) {}
        }
        .alert("Закрыть без сохранения изменений?", isPresented: $confirmClose) {
            Button("Закрыть", role: .destructive) { dismiss() }
            Button("Продолжить", role: .cancel) {}
        }
    }

    @ViewBuilder private var sources: some View {
        if model.loading && model.rows.isEmpty {
            TraceSkeleton(label: "Загружаем записи")
                .frame(maxHeight: .infinity, alignment: .top)
        } else if let error = model.error {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                TraceNotice(message: error)
                Button("Повторить") { Task { await model.load() } }
                    .smokeRenderedLabel("materials-retry")
            }
        } else {
            let visible = model.visible
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                TraceListSearch(query: $model.query, label: "Текст или ответственный", identifier: "materials-search")
                    .smokeRenderedLabel("materials-search")
                HStack {
                    Button(LocalListFilter.active(model.query) ? "Выбрать найденные" : "Выбрать все") {
                        model.selectVisible()
                    }
                    .disabled(visible.isEmpty)
                    .smokeRenderedLabel("materials-all")
                    Button("Сбросить") { model.selection.removeAll() }
                        .disabled(model.selection.isEmpty)
                        .smokeRenderedLabel("materials-clear")
                    Spacer()
                    Text("Выбрано \(model.selection.count)").font(.callout).foregroundStyle(.secondary)
                        .smokeRenderedLabel("materials-selected:\(model.selection.count)")
                }
                if visible.isEmpty {
                    Text(LocalListFilter.active(model.query) ? "Ничего не найдено" : "Нет подходящих записей")
                        .foregroundStyle(.secondary)
                        .frame(maxHeight: .infinity)
                        .smokeRenderedLabel("materials-empty")
                } else {
                    sourceRows(visible)
                }
            }
        }
    }

    private func sourceRows(_ rows: [ProjectMaterialRow]) -> some View {
        ScrollViewReader { proxy in
            let showFirst = {
                if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id {
                            Divider().padding(.leading, TraceSpacing.iconRail)
                        }
                        Toggle(isOn: Binding(
                            get: { model.selection.contains(row.id) },
                            set: { checked in
                                if checked { model.selection.insert(row.id) }
                                else { model.selection.remove(row.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(TraceMarkdown.summary(row.entry.body)).lineLimit(2)
                                Text(row.group.rawValue + (row.details.isEmpty ? "" : " · " + row.details))
                                    .font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, TraceSpacing.inline)
                            .contentShape(Rectangle())
                        }
                        .toggleStyle(.checkbox)
                        .smokeRenderedLabel("materials-row:" + row.id.uuidString)
                        .id(row.id)
                    }
                }
                .padding(.horizontal, TraceSpacing.related)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: TraceRadius.row))
            .onChange(of: model.query, showFirst)
            .onChange(of: model.mode, showFirst)
            .onChange(of: model.days, showFirst)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack {
                Button(model.generatedMode == nil ? "Собрать текст" : "Обновить текст", systemImage: "text.badge.plus") {
                    if model.hasEdits { confirmReplace = true }
                    else { model.compose() }
                }
                .traceAction(primary: true)
                .disabled(model.selection.isEmpty)
                .smokeRenderedLabel("materials-compose")
                Spacer()
                if model.hasEdits { Text("Есть правки").foregroundStyle(.secondary).font(.callout) }
            }
            TraceMarkdownEditor(text: $model.text, label: "Материалы проекта", minHeight: 200,
                                accessibilityID: "project-materials",
                                placeholder: "Выберите записи слева и нажмите «Собрать текст».")
                .frame(maxHeight: .infinity)
        }
    }

    private var actions: some View {
        HStack {
            Button("Закрыть") {
                if hasUnsavedEdits { confirmClose = true }
                else { dismiss() }
            }
            .keyboardShortcut(.cancelAction)
            .smokeRenderedLabel("materials-close")
            if let notice { Text(notice).foregroundStyle(.secondary).font(.callout) }
            Spacer()
            Button("Скопировать", systemImage: "doc.on.doc") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                notice = pasteboard.setString(model.text, forType: .string) ? "Скопировано" : "Ошибка копирования"
            }
            .disabled(!canUseText)
            .smokeRenderedLabel("materials-copy")
            Button("Сохранить .md…", systemImage: "square.and.arrow.down", action: save)
                .disabled(!canUseText)
                .smokeRenderedLabel("materials-save")
            if canCreateMeeting {
                Button("Создать встречу…", systemImage: "person.3") { startMeeting(model.text) }
                    .traceAction(primary: true)
                    .disabled(!canUseText || !CaptureDraft(body: model.text).isValid)
                    .smokeRenderedLabel("materials-meeting")
            }
        }
    }

    private func save() {
        #if TRACE_RELEASE_SMOKE
        if let destination = ProjectMaterialsSmoke.destination {
            save(model.text, to: destination)
            return
        }
        #endif
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "Trace-" + (model.generatedMode ?? model.mode).rawValue + ".md"
        let text = model.text
        saving = true
        panel.begin { answer in
            saving = false
            guard answer == .OK, let url = panel.url else { return }
            save(text, to: url)
        }
    }

    private func save(_ text: String, to url: URL) {
        guard isCurrent() else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            savedText = text
            notice = "Сохранено"
        } catch {
            notice = "Ошибка записи"
        }
    }
}
