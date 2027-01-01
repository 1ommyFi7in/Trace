import Foundation

enum GrowthStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case draft, review, approved, declined, archived
    var id: Self { self }

    var title: String {
        switch self {
        case .draft: "Черновик"
        case .review: "На рассмотрении"
        case .approved: "Одобрена"
        case .declined: "Отклонена"
        case .archived: "В архиве"
        }
    }

    var symbol: String {
        switch self {
        case .draft: "pencil"
        case .review: "clock"
        case .approved: "checkmark.circle"
        case .declined: "xmark.circle"
        case .archived: "archivebox"
        }
    }
}

struct GrowthRequest: Identifiable, Equatable, Decodable, Sendable {
    var id = UUID()
    var personId: UUID?
    var status = GrowthStatus.draft
    var gradeFrom = ""
    var gradeTo = ""
    var professionFrom = ""
    var professionTo = ""
    var link = ""
    var notes = ""
    var materials = ""
    var revision: Int64 = 0
    var updatedAt = ""

    static let template = """
    ## Переход на следующий уровень
    Текущий и целевой уровень, как изменилась зона ответственности.

    ## Результаты
    Задача, личный вклад и измеримый эффект. Добавьте ссылки на примеры.

    ## Влияние на команду
    Кому помог сотрудник и что изменилось благодаря его работе?

    ## Обратная связь
    Кто может подтвердить результаты? Какие навыки ещё стоит развить?
    """

    var trimmedLink: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    var normalized: GrowthRequest {
        var result = self
        result.gradeFrom = gradeFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        result.gradeTo = gradeTo.trimmingCharacters(in: .whitespacesAndNewlines)
        result.professionFrom = professionFrom.trimmingCharacters(in: .whitespacesAndNewlines)
        result.professionTo = professionTo.trimmingCharacters(in: .whitespacesAndNewlines)
        result.link = trimmedLink
        return result
    }

    var missingGrades: Bool {
        gradeFrom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        gradeTo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var transition: String? {
        guard !missingGrades else { return nil }
        let from = [professionFrom, gradeFrom].filter { !$0.isEmpty }.joined(separator: " · ")
        let to = [professionTo, gradeTo].filter { !$0.isEmpty }.joined(separator: " · ")
        return from + " → " + to
    }

    var url: URL? {
        guard let url = URL(string: trimmedLink, encodingInvalidCharacters: false),
              ["http", "https"].contains(url.scheme?.lowercased()), url.user == nil,
              url.password == nil, url.host?.isEmpty == false else { return nil }
        return url
    }

    var validation: String? {
        if missingGrades { return "Укажите текущий и целевой грейды." }
        let item = normalized
        let grades = [item.gradeFrom, item.gradeTo]
        let professions = [item.professionFrom, item.professionTo]
        if grades.contains(where: { $0.utf8.count > 128 }) { return "Каждый грейд должен занимать до 128 байт." }
        if professions.contains(where: { $0.utf8.count > 512 }) { return "Каждая профессия должна занимать до 512 байт." }
        if (grades + professions).contains(where: { $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) {
            return "Уберите управляющие символы из грейдов и профессий."
        }
        if !trimmedLink.isEmpty && (trimmedLink.utf8.count > 2048 || url == nil) {
            return "Укажите ссылку http или https без логина и пароля, до 2 КБ."
        }
        if notes.utf8.count > 16384 || materials.utf8.count > 16384 {
            return "Сократите заметки или обоснование до 16 КБ на поле."
        }
        return nil
    }
}

extension GrowthRequest {
    private enum CodingKeys: String, CodingKey {
        case id, personId, status, gradeFrom, gradeTo, professionFrom, professionTo
        case link, notes, materials, revision, updatedAt
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        personId = try fields.decodeIfPresent(UUID.self, forKey: .personId)
        status = try fields.decode(GrowthStatus.self, forKey: .status)
        gradeFrom = try fields.decodeIfPresent(String.self, forKey: .gradeFrom) ?? ""
        gradeTo = try fields.decodeIfPresent(String.self, forKey: .gradeTo) ?? ""
        professionFrom = try fields.decodeIfPresent(String.self, forKey: .professionFrom) ?? ""
        professionTo = try fields.decodeIfPresent(String.self, forKey: .professionTo) ?? ""
        link = try fields.decode(String.self, forKey: .link)
        notes = try fields.decode(String.self, forKey: .notes)
        materials = try fields.decode(String.self, forKey: .materials)
        revision = try fields.decode(Int64.self, forKey: .revision)
        updatedAt = try fields.decode(String.self, forKey: .updatedAt)
    }
}

private struct GrowthList: Encodable, Sendable {
    let `private` = true
    let cursor: UUID?
}

private struct GrowthSave: Encodable, Sendable {
    let item: GrowthRequest
    enum CodingKeys: String, CodingKey {
        case `private`, id, personId, status, link, notes, materials, expectedRevision
        case gradeFrom, gradeTo, professionFrom, professionTo
    }

    func encode(to encoder: Encoder) throws {
        let item = self.item.normalized
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(true, forKey: .private)
        try fields.encode(item.id, forKey: .id)
        try fields.encode(item.personId, forKey: .personId)
        try fields.encode(item.status, forKey: .status)
        try fields.encode(item.gradeFrom, forKey: .gradeFrom)
        try fields.encode(item.gradeTo, forKey: .gradeTo)
        try fields.encode(item.professionFrom, forKey: .professionFrom)
        try fields.encode(item.professionTo, forKey: .professionTo)
        try fields.encode(item.link, forKey: .link)
        try fields.encode(item.notes, forKey: .notes)
        try fields.encode(item.materials, forKey: .materials)
        try fields.encode(item.revision, forKey: .expectedRevision)
    }
}

extension CoreClient {
    func growthPage(cursor: UUID?) async throws -> DirectoryPage<GrowthRequest> {
        try await request("growth.list", params: GrowthList(cursor: cursor))
    }

    func saveGrowth(_ request: GrowthRequest) async throws -> GrowthRequest {
        try await self.request("growth.save", params: GrowthSave(item: request))
    }
}
