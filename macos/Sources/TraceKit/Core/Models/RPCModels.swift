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

public struct CoreHealth: Decodable, Sendable {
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
        case .helperUnavailable: "Не удалось запустить компонент Trace."
        case .processEnded: "Компонент Trace завершил работу."
        case .protocolViolation: "Компонент Trace вернул некорректный ответ."
        case .timeout: "Компонент Trace не ответил вовремя."
        case .busy: "Trace уже выполняет запрос."
        case .closed: "Сеанс Trace закрыт."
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
