import Foundation
import Observation

struct AutomaticBackupStatus: Decodable, Sendable {
    let created: Bool
    let lastSuccess: String?
    let count: Int
    let rotationWarning: Bool?

    var date: Date? {
        guard let lastSuccess else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: lastSuccess) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: lastSuccess)
    }
}

@MainActor @Observable
final class TransferModel {
    private struct TaskExportParams: Encodable, Sendable {
        let path: String
    }

    private struct TaskExport: Decodable, Sendable {
        let path: String
        let count: Int
    }

    struct Preview {
        let url: URL
        let inspection: BackupInspection
    }

    private let client: CoreClient
    private let preferences: UserDefaults?
    private var operation: UUID?
    private(set) var stage: String?
    private(set) var cancelling = false
    private(set) var csvFeedback = false
    private(set) var failure: String?
    private(set) var problemCode: String?
    private(set) var notice: String?
    private(set) var preview: Preview?
    private(set) var automaticStatus: AutomaticBackupStatus?
    private(set) var automaticFailure: String?
    private(set) var lastExportAt: Date?
    private(set) var lastExportURL: URL?

    init(client: CoreClient, preferences: UserDefaults?) {
        self.client = client
        self.preferences = preferences
        lastExportAt = preferences?.object(forKey: "trace.backup.lastExportAt") as? Date
        lastExportURL = preferences?.url(forKey: "trace.backup.lastExportURL")
    }

    var busy: Bool { operation != nil }

    func inspect(_ url: URL) async {
        preview = nil
        let result: BackupInspection? = await run("backup.inspect", params: InspectParams(path: url.path))
        if let result {
            preview = Preview(url: url, inspection: result)
        }
    }

    func export(to directory: URL) async {
        let result: BackupExport? = await run("backup.export", params: ExportParams(directory: directory.path))
        guard let result else { return }
        lastExportAt = result.manifest.date
        lastExportURL = URL(fileURLWithPath: result.path)
        preferences?.set(lastExportAt, forKey: "trace.backup.lastExportAt")
        preferences?.set(lastExportURL, forKey: "trace.backup.lastExportURL")
        notice = "Копия сохранена."
    }

    func exportTasks(to url: URL) async {
        guard !busy else { return }
        let result: TaskExport? = await run("tasks.exportCSV", params: TaskExportParams(path: url.path))
        guard let result else { return }
        guard result.path == url.path, result.count >= 0 else {
            failure = "Не удалось подтвердить экспорт CSV. Проверьте выбранный файл."
            return
        }
        notice = "CSV сохранён. Задач: \(result.count)."
    }

    func restore() async -> Bool {
        guard let preview else { return false }
        let parameters = RestoreParams(path: preview.url.path, fingerprint: preview.inspection.fingerprint)
        let result: BackupSwitch? = await run("backup.restore", params: parameters)
        self.preview = nil
        if result != nil { notice = "Копия восстановлена." }
        return result != nil
    }

    func rollback(to database: String) async -> Bool {
        let result: BackupSwitch? = await run("backup.rollback", params: RollbackParams(database: database))
        if result != nil { notice = "Предыдущая база открыта." }
        return result != nil
    }

    func runAutomaticBackup() async -> Bool {
        guard !busy else { return false }
        let result: AutomaticBackupStatus? = await run("backup.auto", params: EmptyParams())
        automaticFailure = failure
        failure = nil
        if let result { automaticStatus = result }
        return result != nil && result?.rotationWarning != true
    }

    func cancel() async {
        guard let id = operation, !cancelling, !csvFeedback else { return }
        cancelling = true
        while operation == id {
            if await client.cancelMaintenance() { return }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    func clearPreview() {
        preview = nil
    }

    private func run<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String, params: Params
    ) async -> Result? {
        guard operation == nil else { return nil }
        let id = UUID()
        operation = id
        csvFeedback = method == "tasks.exportCSV"
        stage = nil
        cancelling = false
        failure = nil
        problemCode = nil
        notice = nil
        defer {
            operation = nil
            stage = nil
            cancelling = false
        }
        do {
            return try await client.request(method, params: params, timeout: .seconds(1805)) { [weak self] update in
                Task { @MainActor in
                    guard let self, self.operation == id else { return }
                    self.stage = update.stage
                }
            }
        } catch let problem as CoreProblem {
            problemCode = problem.code
            if problem.code == "CANCELLED" {
                notice = "Операция отменена."
            } else {
                failure = problem.message
            }
        } catch let error as CoreClientError {
            failure = error.errorDescription
        } catch is CancellationError {
            notice = "Операция отменена."
        } catch {
            failure = "Не удалось завершить перенос."
        }
        return nil
    }
}
