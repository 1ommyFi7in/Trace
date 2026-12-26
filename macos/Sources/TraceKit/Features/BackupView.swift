import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BackupView: View {
    let model: WorkspaceModel
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var confirmRestore = false
    @State private var confirmRollback = false
    @State private var previous: String?
    @State private var wizard: WorkspaceDataAction?
    @State private var launchFailure: String?

    private var transfer: TransferModel { model.transfer }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640 || geometry.size.height < 520
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? TraceSpacing.related : TraceSpacing.section) {
                    sections
                }
                .frame(maxWidth: TraceSpacing.readingWidth, alignment: .leading)
                .padding(.horizontal, compact ? TraceSpacing.compact : TraceSpacing.page)
                .padding(.vertical, compact ? TraceSpacing.related : TraceSpacing.section)
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .traceSectionBackground()
        .sheet(isPresented: Binding(get: { wizard != nil }, set: { if !$0 { wizard = nil } })) {
            ImportWizard(model: model, summary: wizard == .summary)
        }
        .onChange(of: model.dataAction, initial: true) { _, action in
            guard let action else { return }
            model.dataAction = nil
            guard !transfer.busy, !model.importBusy, wizard == nil else { return }
            switch action {
            case .exportDatabase: if model.canExport { selectDirectory() }
            case .importDatabase: selectArchive()
            case .obsidian, .summary:
                if !model.isDevelopment && model.canExport && model.canSwitchDatabase { wizard = action }
            }
        }
        .onChange(of: model.canExport) { _, connected in
            if connected { launchFailure = nil }
        }
        .confirmationDialog("Восстановить данные из выбранной копии?", isPresented: $confirmRestore) {
            Button("Восстановить") { Task { await model.restoreBackup() } }
        } message: {
            Text("Восстановление переключит рабочее пространство. Текущая база сохранится для отката.")
        }
        .onChange(of: model.history) { _, history in
            if let previous, !history.contains(previous) { self.previous = nil }
        }
    }

    @ViewBuilder private var sections: some View {
        if !model.isDevelopment && model.healthProblem?.code == "DB_UNAVAILABLE" {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                Button("Запустить локальную базу", systemImage: "play.circle") {
                    launchFailure = nil
                    Task { launchFailure = await model.startLocalDatabase() }
                }
                .traceAction(primary: true)
                .disabled(!model.canSwitchDatabase)
                .accessibilityIdentifier("db-start")
                .smokeRenderedLabel("Запустить локальную базу")
                Text("Для запуска нужны Docker с Compose и Python 3.9+. При первом запуске Trace создаст локальную базу.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .tracePanel()
        }
        if let launchFailure {
            TraceNotice(message: launchFailure, symbol: "exclamationmark.triangle")
        }
        if model.importBusy {
            ProgressView("Операция с локальной базой…")
        }
        panel("Резервные копии и перенос", symbol: "externaldrive") {
            dataAction("Экспорт базы…", symbol: "square.and.arrow.up", id: "backup-export",
                       description: "Сохранить полную копию базы с вложениями", action: selectDirectory)
                .disabled(!model.canExport || transfer.busy || model.importBusy)
            Divider()
            dataAction("Импорт базы…", symbol: "square.and.arrow.down", id: "backup-inspect",
                       description: "Проверить архив и подтвердить смену базы", action: selectArchive)
                .disabled(transfer.busy || model.importBusy)
        }
        if !model.isDevelopment {
            panel("Добавить записи в текущую базу", symbol: "square.and.arrow.down.on.square") {
                dataAction("Импорт саммари…", symbol: "doc.text", id: "import-summary",
                           description: "Создать встречу и поручения из Markdown") { wizard = .summary }
                Divider()
                dataAction("Импорт из Obsidian…", symbol: "folder.badge.plus", id: "import-obsidian",
                           description: "Перенести заметки из папки Obsidian") { wizard = .obsidian }
            }
            .disabled(!model.canExport || !model.canSwitchDatabase)
        }
        if transfer.busy || transfer.failure != nil || transfer.notice != nil {
            feedback
                .tracePanel()
        }
        if model.inbox.hasChanges {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                TraceNotice(message: "Перед восстановлением сохраните правки во Входящих или отмените их.")
                Button("Вернуться к правкам", systemImage: "arrow.left") { model.section = .inbox }
            }
            .tracePanel()
        }
        copies
        restoration
    }

    @ViewBuilder private var copies: some View {
        if transfer.lastExportAt != nil || transfer.lastExportURL != nil {
            panel("Ручная копия", symbol: "doc.on.doc") {
                if let date = transfer.lastExportAt {
                    LabeledContent("Последняя копия") {
                        Text(date, format: .dateTime.day().month().year().hour().minute())
                    }
                }
                if let url = transfer.lastExportURL, FileManager.default.fileExists(atPath: url.path) {
                    Button("Показать копию в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            }
        }
        panel("Автоматические копии", symbol: "clock.arrow.circlepath") {
            if let status = transfer.automaticStatus {
                if let date = status.date {
                    LabeledContent("Последняя успешная") {
                        Text(date, format: .dateTime.day().month().year().hour().minute())
                    }
                }
                LabeledContent("Хранится копий", value: String(status.count))
            }
            if transfer.automaticStatus?.rotationWarning == true {
                Label("Копия сохранена. Не удалось удалить старые автоматические копии.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if let failure = transfer.automaticFailure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Button(transfer.automaticFailure == nil && transfer.automaticStatus?.rotationWarning != true
                   ? "Проверить копию за сегодня" : "Повторить") {
                Task { await model.retryAutomaticBackup() }
            }
            .traceAction()
            .disabled(transfer.busy || !model.canExport || model.importBusy)
        }
    }

    @ViewBuilder private var restoration: some View {
        if let preview = transfer.preview {
            panel("Восстановить из файла", symbol: "arrow.counterclockwise") {
                let manifest = preview.inspection.manifest
                LabeledContent("Источник", value: preview.url.lastPathComponent)
                LabeledContent("Версия", value: "\(manifest.format) · PostgreSQL \(manifest.pg) · схема \(manifest.schema)")
                LabeledContent("Создан") {
                    if let date = manifest.date {
                        Text(date, format: .dateTime.day().month().year().hour().minute())
                    } else {
                        Text(manifest.created)
                    }
                }
                LabeledContent("Рабочее пространство", value: manifest.workspace.uuidString.lowercased())
                    .textSelection(.enabled)
                Text("Открывайте только доверенные копии. Trace восстановит архив в отдельную базу и сохранит текущую для отката.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Восстановить из копии…") { confirmRestore = true }
                    .traceAction(primary: true)
                    .disabled(!model.canSwitchDatabase)
                    .accessibilityIdentifier("backup-restore")
                    .smokeRenderedLabel("Восстановить из копии…")
            }
        }
        if !model.history.isEmpty {
            panel("Вернуть предыдущие данные", symbol: "clock.arrow.circlepath") {
                Picker("Предыдущая база", selection: $previous) {
                    Text("Выберите базу").tag(String?.none)
                    ForEach(Array(model.history.enumerated()), id: \.element) { position, database in
                        Text(position == 0 ? "Последняя рабочая база" : "Более ранняя база \(position + 1)")
                            .tag(Optional(database))
                    }
                }
                if let previous {
                    Button("Открыть выбранную базу…") { confirmRollback = true }
                        .disabled(!model.canSwitchDatabase)
                        .confirmationDialog("Переключиться на предыдущую базу?", isPresented: $confirmRollback) {
                            Button("Переключиться", role: .destructive) {
                                Task { await model.rollbackBackup(to: previous) }
                            }
                        } message: {
                            Text("Изменения из текущей базы не будут перенесены в выбранную. Текущая база сохранится в PostgreSQL.")
                        }
                }
            }
        }
    }

    private func panel<Content: View>(_ title: String, symbol: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(spacing: TraceSpacing.inline) {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(contrast == .increased ? Color.primary : TraceTheme.accent)
                    .frame(width: TraceSpacing.iconRail, height: TraceSpacing.iconRail)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: TraceSpacing.inline, content: content)
                .padding(.leading, TraceSpacing.iconRail + TraceSpacing.inline)
        }
        .tracePanel()
    }

    private func dataAction(_ title: String, symbol: String, id: String, description: String,
                            action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            Label(title, systemImage: symbol)
                .frame(width: 176)
        }
        .traceAction()
        .help(description)
        .accessibilityHint(description)
        .accessibilityIdentifier(id)
        .smokeRenderedLabel(title)

        return HStack(spacing: TraceSpacing.related) {
            Text(description)
                .font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            button.fixedSize()
        }
    }

    @ViewBuilder private var feedback: some View {
        if transfer.busy {
            HStack {
                ProgressView().controlSize(.small)
                Text(transfer.cancelling ? "Отменяем операцию…" : stageTitle)
                Spacer()
                if !transfer.cancelling {
                    Button("Отменить") { Task { await transfer.cancel() } }
                        .smokeRenderedLabel("Отменить")
                }
            }
        } else if let failure = transfer.failure {
            TraceNotice(message: failure, symbol: "exclamationmark.triangle").smokeRenderedLabel(failure)
        } else if let notice = transfer.notice {
            Text(notice).foregroundStyle(.secondary).smokeRenderedLabel(notice)
        }
    }

    private var stageTitle: String {
        switch transfer.stage {
        case "dump": "Сохраняем снимок PostgreSQL…"
        case "pack": "Собираем архив…"
        case "verify": "Проверяем архив…"
        case "restore": "Восстанавливаем в отдельную базу…"
        case "validate": "Проверяем базу…"
        case "publish": "Переключаем рабочую базу…"
        default: "Подготавливаем перенос…"
        }
    }

    private func selectDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Выберите папку для копии"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await transfer.export(to: url) }
        }
    }

    private func selectArchive() {
        let panel = NSOpenPanel()
        panel.title = "Выберите копию Trace"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "tracebackup") ?? .data]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await transfer.inspect(url) }
        }
    }
}
