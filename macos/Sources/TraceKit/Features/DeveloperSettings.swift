#if DEBUG
import AppKit
import Foundation
import Observation
import SwiftUI

enum DiagnosticFault: String, CaseIterable, Identifiable {
    case off, offline, timeout

    var id: Self { self }

    var title: String {
        switch self {
        case .off: "Выключен"
        case .offline: "Недоступность базы"
        case .timeout: "Тайм-аут"
        }
    }
}

struct DeveloperDiagnostics: Decodable, Sendable {
    let coreVersion: String
    let profile: String
    let project: String
    let postgresVersion: Int?
    let schema: Int?
    let connected: Bool
    let latencyMs: Int
    let events: [String]

    var postgres: String {
        guard let version = postgresVersion else { return "—" }
        return "\(version / 10000).\(version % 10000)"
    }

    var eventTail: [String] {
        let allowed = ["health.unavailable", "health.connected", "fault.off", "fault.offline",
                       "fault.timeout", "demo.seed", "demo.clear"]
        return Array(events.filter(allowed.contains).suffix(12))
    }

    func summary(appVersion: String) -> String {
        [
            "Trace \(appVersion)",
            "Ядро \(coreVersion)",
            "PostgreSQL \(postgres)",
            "Схема \(schema.map(String.init) ?? "—")",
            "Профиль \(profile) (\(project))",
            connected ? "Подключено" : "Подключение недоступно",
            "Проверка \(latencyMs) мс",
            eventTail.joined(separator: "\n"),
        ].joined(separator: "\n")
    }
}

@MainActor @Observable
final class DeveloperModel {
    private struct ClearParams: Encodable, Sendable { let confirmed: Bool }
    private struct FaultParams: Codable, Sendable { let mode: String }
    private struct SeedResult: Decodable, Sendable { let created: Int }
    private struct ClearResult: Decodable, Sendable { let removed: Int }

    private let client: CoreClient
    private(set) var diagnostics: DeveloperDiagnostics?
    private(set) var busy = false
    private(set) var error: String?
    private(set) var notice: String?
    var fault: DiagnosticFault = .off

    init(client: CoreClient) {
        self.client = client
    }

    func refresh() async {
        await run {
            do {
                diagnostics = try await client.developerDiagnostics()
            } catch is CancellationError {
                // The settings view disappeared while its optional diagnostics were loading.
            }
        }
    }

    func seed() async {
        await run {
            let result: SeedResult = try await client.request("dev.seed", params: EmptyParams())
            notice = "Создано объектов: \(result.created)"
        }
    }

    func clear() async {
        await run {
            let result: ClearResult = try await client.request("dev.clearDemo", params: ClearParams(confirmed: true))
            notice = "Удалено объектов: \(result.removed)"
        }
    }

    func applyFault() async -> Bool {
        await run {
            let result: FaultParams = try await client.request("dev.fault", params: FaultParams(mode: fault.rawValue))
            guard let active = DiagnosticFault(rawValue: result.mode) else { throw CoreClientError.protocolViolation }
            fault = active
            notice = "Режим сбоя: \(active.title.lowercased())"
        }
        return error == nil
    }

    private func run(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            try await action()
        } catch let problem as CoreProblem where problem.code == "CONFLICT" {
            error = "Демонстрационные данные изменены или используются другими записями."
        } catch {
            self.error = "Команда разработки не выполнена."
        }
    }
}

struct DeveloperSettings: View {
    @Bindable var model: DeveloperModel
    let refreshConnection: () async -> Void
    @State private var confirmClear = false

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        Section("Режим разработчика") {
            if let diagnostics = model.diagnostics {
                LabeledContent("Приложение", value: appVersion)
                LabeledContent("Ядро", value: diagnostics.coreVersion)
                LabeledContent("PostgreSQL", value: diagnostics.postgres)
                LabeledContent("Схема", value: diagnostics.schema.map(String.init) ?? "—")
                LabeledContent("Профиль", value: "\(diagnostics.profile) · \(diagnostics.project)")
                LabeledContent("Подключение", value: diagnostics.connected ? "Подключено" : "Недоступно")
                LabeledContent("Проверка", value: "\(diagnostics.latencyMs) мс")
                if !diagnostics.eventTail.isEmpty {
                    Text(diagnostics.eventTail.joined(separator: "\n")).font(.caption.monospaced())
                }
                Button("Скопировать диагностику") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diagnostics.summary(appVersion: appVersion), forType: .string)
                }
            }
            Button("Обновить диагностику") { Task { await model.refresh() } }
            Button("Создать демонстрационные данные") { Task { await model.seed() } }
            Button("Очистить демонстрационные данные…") { confirmClear = true }
                .confirmationDialog("Удалить демонстрационные данные?", isPresented: $confirmClear) {
                    Button("Удалить демонстрационные данные", role: .destructive) { Task { await model.clear() } }
                } message: {
                    Text("Очистка остановится, если эти объекты были изменены или связаны с другими записями.")
                }
            Picker("Имитация сбоя", selection: $model.fault) {
                ForEach(DiagnosticFault.allCases) { Text($0.title).tag($0) }
            }
            Button("Применить режим сбоя") {
                Task {
                    if await model.applyFault() {
                        await refreshConnection()
                        await model.refresh()
                    }
                }
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if let notice = model.notice {
                Text(notice).foregroundStyle(.secondary)
            }
        }
        .disabled(model.busy)
        .task { await model.refresh() }
    }
}
#endif
