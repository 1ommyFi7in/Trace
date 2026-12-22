import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct BackupView: View {
    let model: WorkspaceModel
    @State private var confirmRestore = false
    @State private var confirmRollback = false
    @State private var previous: String?

    private var transfer: TransferModel { model.transfer }

    var body: some View {
        Form {
            TraceSectionHeading("Резервные копии", symbol: "externaldrive.badge.timemachine", tint: .teal)
            if transfer.busy || transfer.failure != nil || transfer.notice != nil {
                feedback
            }
            if model.inbox.hasChanges {
                Section {
                    TraceNotice(message: "Перед восстановлением сохраните правки во Входящих или отмените их.")
                    Button("Вернуться к правкам", systemImage: "arrow.left") { model.section = .inbox }
                }
            }
            Section {

                Button("Сохранить копию…", systemImage: "arrow.down.to.doc", action: selectDirectory)
                    .traceAction(primary: true)
                    .disabled(transfer.busy || !model.canExport)
                    .accessibilityIdentifier("backup-export")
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
            } header: {
                Label("Ручная копия", systemImage: "arrow.down.to.doc")
            }
            Section("Автоматические копии") {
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
                .disabled(transfer.busy || !model.canExport)
            }
            Section("Восстановить из файла") {
                Button("Выбрать архив…", systemImage: "folder", action: selectArchive)
                    .traceAction()
                    .disabled(transfer.busy)
                    .accessibilityIdentifier("backup-inspect")
                if let preview = transfer.preview {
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
                Section("Вернуть предыдущие данные") {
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
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .traceSectionBackground(.teal)
        .confirmationDialog("Восстановить данные из выбранной копии?", isPresented: $confirmRestore) {
            Button("Восстановить") { Task { await model.restoreBackup() } }
        } message: {
            Text("Восстановление переключит рабочее пространство. Текущая база сохранится для отката.")
        }
        .onChange(of: model.history) { _, history in
            if let previous, !history.contains(previous) { self.previous = nil }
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
