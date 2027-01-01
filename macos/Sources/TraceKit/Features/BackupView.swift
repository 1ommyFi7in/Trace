import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DockerStartupLink: View {
    var body: some View {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.docker.docker") {
            Button("Открыть Docker Desktop", systemImage: "arrow.up.forward.app") {
                NSWorkspace.shared.open(app)
            }
            .traceAction()
        } else if let url = URL(string: "https://docs.docker.com/desktop/setup/install/mac-install/") {
            Link(destination: url) { Label("Установить Docker Desktop", systemImage: "arrow.up.right.square") }
        }
    }
}

struct BackupView: View {
    @Environment(\.traceControlInk) private var controlInk
    let model: WorkspaceModel
    @State private var confirmRestore = false
    @State private var confirmRollback = false
    @State private var previous: String?
    @State private var wizard: WorkspaceDataAction?
    @State private var launchFailure: String?
    @State private var exportRequest: ExportRequest?
    @State private var pendingExport: (kind: ExportKind, scope: SharedSearchScope)?

    private enum ExportKind { case archive, tasks }

    private struct ExportRequest: Identifiable {
        let id = UUID()
        let scope: SharedSearchScope
    }

    private struct ExportPreview: View {
        static let csvName = "trace-tasks.csv"
        let canSave: () -> Bool
        let choose: (ExportKind?) -> Void
        @State private var kind = ExportKind.tasks

        var body: some View {
            let enabled = canSave()
            return VStack(alignment: .leading, spacing: TraceSpacing.panel) {
                HStack {
                    Text("ORBIT  /  ДАННЫЕ")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TraceTheme.muted)
                    Spacer()
                    Button("Закрыть") { choose(nil) }
                        .traceAction()
                        .smokeRenderedLabel("csv-export-close")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Экспорт данных")
                        .font(.system(size: 26, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Выберите, что сохранить на этом Mac.")
                        .foregroundStyle(TraceTheme.muted)
                }
                HStack(spacing: TraceSpacing.inline) {
                    Button("Резервная копия · .tracebackup") { kind = .archive }
                        .traceAction(primary: kind == .archive)
                        .accessibilityAddTraits(kind == .archive ? .isSelected : [])
                        .smokeRenderedLabel("csv-export-archive")
                    Button("CSV · Задачи") { kind = .tasks }
                        .traceAction(primary: kind == .tasks)
                        .accessibilityAddTraits(kind == .tasks ? .isSelected : [])
                        .smokeRenderedLabel("csv-export-tasks")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(kind == .tasks ? "Задачи из всех проектов" : "Резервная копия базы")
                        .font(.headline)
                    Text(kind == .tasks
                         ? "Название задачи, проект, статус и срок. Личные записи, связи и заметки исключены."
                         : "Все записи и вложения, включая личные. Файл не зашифрован. Выберите защищённую папку.")
                        .foregroundStyle(TraceTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .tracePanel()
                Text(kind == .tasks ? "Имя файла: " + Self.csvName : "Trace Backup v2 · .tracebackup")
                    .font(.caption)
                    .foregroundStyle(TraceTheme.muted)
                HStack {
                    Spacer()
                    Button("Отмена") { choose(nil) }
                        .traceAction()
                        .keyboardShortcut(.cancelAction)
                        .smokeRenderedLabel("csv-export-cancel")
                    Button("Сохранить как…") { choose(kind) }
                        .traceAction(primary: true)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!enabled)
                        .smokeRenderedLabel(enabled ? "csv-export-save" : "csv-export-disabled")
                }
            }
            .padding(TraceSpacing.section)
            .frame(width: 472)
        }
    }

    private var transfer: TransferModel { model.transfer }
    private var needsUpgrade: Bool { model.healthProblem?.code == "DB_UPGRADE_REQUIRED" }
    private var canExportTasks: Bool {
        model.canExport && model.canRefresh && !model.switchingDatabase && !model.capture.saving &&
            !model.inbox.busy && model.sharedSearchScope != nil && wizard == nil
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 640 || geometry.size.height < 520
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: compact ? TraceSpacing.related : TraceSpacing.section) {
                        TracePageHeader(title: "Импорт и экспорт",
                                        subtitle: "Все операции выполняются на этом Mac. Данные не отправляются в облако.",
                                        eyebrow: "Пространство")
                        restorePreview
                        sections
                    }
                    .frame(maxWidth: 1156, alignment: .leading)
                    .padding(.horizontal, compact ? TraceSpacing.compact : 30)
                    .padding(.vertical, compact ? TraceSpacing.related : TraceSpacing.section)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .onChange(of: transfer.preview?.inspection.fingerprint) { _, fingerprint in
                    if fingerprint != nil { reader.scrollTo("restore-preview", anchor: .top) }
                }
            }
        }
        .traceSectionBackground()
        .sheet(item: $exportRequest, onDismiss: finishExportPreview) { request in
            ExportPreview(canSave: { canExportTasks && request.scope == model.sharedSearchScope }) { kind in
                guard exportRequest?.id == request.id else { return }
                pendingExport = kind.map { (kind: $0, scope: request.scope) }
                exportRequest = nil
            }
        }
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
        if !model.nativeStorage && !model.isDevelopment && (model.healthProblem?.code == "DB_UNAVAILABLE" || needsUpgrade) {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                let title = needsUpgrade ? "Обновить базу" : "Запустить локальную базу"
                Button(title, systemImage: needsUpgrade ? "arrow.up.circle" : "play.circle") {
                    launchFailure = nil
                    Task { launchFailure = await model.startLocalDatabase() }
                }
                .traceAction(primary: true)
                .disabled(!model.canSwitchDatabase)
                .accessibilityIdentifier(needsUpgrade ? "db-upgrade" : "db-start")
                .smokeRenderedLabel(title)
                Text(needsUpgrade
                     ? "Orbit сохранит резервную копию и проверит обновлённую базу перед переключением. Предыдущая база останется доступна для отката."
                     : "Откройте Docker Desktop и дождитесь запуска движка. Нужен Python 3.9+. Orbit сам загрузит PostgreSQL 17 и создаст базу. Файл Compose уже внутри приложения.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                DockerStartupLink()
            }
            .tracePanel()
        }
        if let launchFailure {
            TraceNotice(message: launchFailure, symbol: "exclamationmark.triangle")
        }
        if model.importBusy {
            ProgressView("Операция с локальной базой…")
        }
        if !model.isDevelopment {
            panel("Импорт", symbol: "square.and.arrow.down.on.square") {
                dataAction("Импорт саммари…", symbol: "doc.text", id: "import-summary",
                           description: "Создать встречу и поручения из Markdown") { wizard = .summary }
                Divider()
                dataAction("Импорт из Obsidian…", symbol: "folder.badge.plus", id: "import-obsidian",
                           description: "Перенести заметки из папки Obsidian") { wizard = .obsidian }
            }
            .disabled(!model.canExport || !model.canSwitchDatabase)
        }
        if let replica = model.replica {
            panel(replica.title, symbol: "arrow.triangle.2.circlepath") {
                Text(replica.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        if model.showsLegacyJournal {
            panel("Ранее сохранённые изменения", symbol: "internaldrive") {
                dataAction("Просмотреть правки", symbol: "arrow.triangle.2.circlepath", id: "offline-transfer",
                           description: "Проверить изменения из предыдущей версии Orbit") {
                    model.offline.presented = true
                }
            }
        }
        panel("Экспорт и резервные копии", symbol: "externaldrive") {
            dataAction("Экспорт базы…", symbol: "square.and.arrow.up", id: "backup-export",
                       description: "Бинарная копия .tracebackup с личными записями и вложениями", action: selectDirectory)
                .disabled(!model.canExport || transfer.busy || model.importBusy)
            Divider()
            dataAction("Экспорт задач в CSV…", symbol: "tablecells", id: "csv-export",
                       description: "Общие задачи из всех проектов. Личные записи исключены.") {
                guard canExportTasks, let scope = model.sharedSearchScope else { return }
                pendingExport = nil
                exportRequest = ExportRequest(scope: scope)
            }
            .disabled(!canExportTasks)
            Divider()
            dataAction("Импорт базы…", symbol: "square.and.arrow.down", id: "backup-inspect",
                       description: "Открыть копию Orbit v2 или прежний архив v1", action: selectArchive)
                .disabled(transfer.busy || model.importBusy || needsUpgrade)
        }
        if transfer.busy || transfer.failure != nil || transfer.notice != nil {
            feedback
                .tracePanel()
                .smokeRenderedLabel(transfer.csvFeedback ? "csv-export-status" : nil)
        }
        if model.inbox.hasChanges {
            VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                TraceNotice(message: "Перед восстановлением сохраните правки во Входящих или отмените их.")
                Button("Вернуться к правкам", systemImage: "arrow.left") { model.section = .inbox }
            }
            .tracePanel()
        }
        copies
        rollback
        panel("Подключение", symbol: "internaldrive") {
            HStack {
                ConnectionStatus(state: model.connection)
                Spacer()
                Button("Проверить", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                    .traceAction()
                    .disabled(!model.canRefresh)
            }
        }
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

    @ViewBuilder private var restorePreview: some View {
        if let preview = transfer.preview {
            panel("Восстановить из файла", symbol: "arrow.counterclockwise") {
                let manifest = preview.inspection.manifest
                LabeledContent("Источник", value: preview.url.lastPathComponent)
                LabeledContent("Формат", value: manifest.formatName)
                LabeledContent("База", value: "PostgreSQL \(manifest.pg) · схема \(manifest.schema)")
                Label("Контрольная сумма проверена", systemImage: "checkmark.shield")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                LabeledContent("Создан") {
                    if let date = manifest.date {
                        Text(date, format: .dateTime.day().month().year().hour().minute())
                    } else {
                        Text(manifest.created)
                    }
                }
                LabeledContent("Рабочее пространство", value: manifest.workspace.uuidString.lowercased())
                    .textSelection(.enabled)
                Text("Открывайте только доверенные копии. Orbit восстановит архив в отдельную базу и сохранит текущую для отката.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Восстановить из копии…") { confirmRestore = true }
                        .traceAction(primary: true)
                        .disabled(!model.canSwitchDatabase)
                        .accessibilityIdentifier("backup-restore")
                        .smokeRenderedLabel("Восстановить из копии…")
                    Button("Отмена") { transfer.clearPreview() }
                        .traceAction()
                        .disabled(transfer.busy)
                }
            }
            .id("restore-preview")
        }
    }

    @ViewBuilder private var rollback: some View {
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
                    .foregroundStyle(TraceTheme.muted)
                    .frame(width: TraceSpacing.iconRail, height: TraceSpacing.iconRail)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: TraceSpacing.inline, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .tracePanel()
    }

    private func dataAction(_ title: String, symbol: String, id: String, description: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: TraceSpacing.related) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                        .smokeRenderedLabel("transfer-title:" + id)
                    Text(description)
                        .font(.callout)
                        .foregroundStyle(TraceTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .smokeRenderedLabel("transfer-description:" + id)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: symbol)
                    .foregroundStyle(controlInk)
                    .frame(width: 32, height: 28)
                    .background(TraceTheme.soft, in: RoundedRectangle(cornerRadius: TraceRadius.badge, style: .continuous))
                    .smokeRenderedLabel("transfer-icon:" + id)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(TraceTheme.muted)
                    .smokeRenderedLabel("transfer-arrow:" + id)
            }
            .padding(.horizontal, TraceSpacing.related)
            .padding(.vertical, TraceSpacing.inline)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewHoverStyle(tint: controlInk))
        .help(description)
        .accessibilityLabel(title)
        .accessibilityHint(description)
        .accessibilityIdentifier(id)
        .smokeRenderedLabel("transfer-row:" + id)
        .smokeRenderedLabel(title)
    }

    @ViewBuilder private var feedback: some View {
        if transfer.busy {
            HStack {
                ProgressView().controlSize(.small)
                Text(transfer.csvFeedback ? "Сохраняем задачи в CSV…" :
                    (transfer.cancelling ? "Отменяем операцию…" : stageTitle))
                Spacer()
                if !transfer.cancelling && !transfer.csvFeedback {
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

    private func finishExportPreview() {
        guard let pending = pendingExport else { return }
        pendingExport = nil
        guard canExportTasks && model.sharedSearchScope == pending.scope else { return }
        switch pending.kind {
        case .archive: selectDirectory()
        case .tasks: selectCSV(scope: pending.scope)
        }
    }

    private func selectCSV(scope: SharedSearchScope) {
        let panel = NSSavePanel()
        panel.title = "Экспорт общих задач"
        panel.message = "Выберите новое имя файла. Существующие файлы сохраняются."
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = ExportPreview.csvName
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                guard canExportTasks && model.sharedSearchScope == scope else { return }
                await transfer.exportTasks(to: url)
            }
        }
    }

    private func selectDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Выберите папку для копии"
        panel.message = "Файл .tracebackup содержит все данные без шифрования. Для восстановления нужна версия Orbit с поддержкой формата v2."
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
        panel.title = "Выберите копию Orbit"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.message = "Поддерживаются бинарные копии v2 и архивы v1 с расширением .tracebackup."
        panel.allowedContentTypes = [UTType(exportedAs: "local.trace.backup", conformingTo: .data)]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { await transfer.inspect(url) }
        }
    }
}
