import Foundation

public struct EmptyParams: Codable, Sendable {
    public init() {}
}

public struct CoreHello: Decodable, Sendable {
    public let protocolVersion: Int
    public let build: String
    public let profile: String

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case build, profile
    }
}

struct ReplicaStatus: Decodable, Sendable, Equatable {
    let state: String
    let generation: String
    let conflicts: Int
    let peerWorkspace: UUID?
    let peerDatabase: String?

    var title: String {
        switch state {
        case "detached": "Другая база"
        case "error": "Ошибка синхронизации"
        case "synced": conflicts == 0 ? "Синхронизация включена" : "Конфликты · \(conflicts)"
        default: "Данные на этом Mac"
        }
    }

    var detail: String {
        switch state {
        case "detached":
            "Активная база изменилась. Для защиты данных обмен остановлен. Он возобновится после возврата к исходной базе."
        case "error":
            "Изменения сохранены на Mac. Проверьте версию и состояние базы Orbit в Docker. Orbit повторит попытку автоматически."
        case "synced" where conflicts > 0:
            "В обеих базах изменились одни и те же данные. Обе версии сохранены. Остальные изменения синхронизируются автоматически."
        case "synced":
            "Изменения на этом Mac и в локальной базе Docker синхронизируются автоматически, включая личные записи и вложения."
        default:
            "Работайте как обычно. Когда база Orbit в Docker станет доступна, изменения синхронизируются автоматически. Для первого переноса прежних данных запустите Docker."
        }
    }
}

public struct CoreHealth: Decodable, Sendable {
    let sync: ReplicaStatus?
    public let connected: Bool
    public let schema: Int?
    public let workspace: UUID?
    public let profile: String
    public let database: String?
    public let history: [String]?
    public let error: CoreProblem?
}

public struct CoreProblem: Decodable, LocalizedError, Sendable {
    public let code: String
    public let message: String
    public let retryable: Bool
    public var errorDescription: String? { message }
}

public enum CoreClientError: LocalizedError, Equatable, Sendable {
    case helperUnavailable, processEnded, protocolViolation, timeout, busy, closed, requestTooLarge

    public var errorDescription: String? {
        switch self {
        case .helperUnavailable: "Не удалось запустить компонент Orbit."
        case .processEnded: "Компонент Orbit завершил работу."
        case .protocolViolation: "Компонент Orbit вернул некорректный ответ."
        case .timeout: "Компонент Orbit не ответил вовремя."
        case .busy: "Orbit уже выполняет запрос."
        case .closed: "Сеанс Orbit закрыт."
        case .requestTooLarge: "Запрос превышает допустимый размер."
        }
    }
}

struct RPCRequest<Params: Encodable>: Encodable {
    let v = 1
    let id: String
    let method: String
    let params: Params
}

struct RPCHeader: Decodable {
    let v: Int
    let id: String
    let ok: Bool?
    let event: String?
}

struct RPCResponse<Result: Decodable>: Decodable {
    let result: Result?
    let error: CoreProblem?
}
