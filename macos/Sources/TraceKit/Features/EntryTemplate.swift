import Foundation

struct EntryTemplate: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var body: String

    init(id: UUID = UUID(), title: String, body: String) {
        self.id = id
        self.title = title
        self.body = body
    }

    static let builtIn: [EntryTemplate] = [
        EntryTemplate(title: "Встреча 1:1", body: """
            ## Встреча 1:1 · {{date}}
            - Что получилось
            - Где нужна поддержка
            - Обратная связь

            ### Договорённости
            - [ ] Действие, ответственный и срок
            """),
        EntryTemplate(title: "Статус команды", body: """
            ## Статус команды · {{date}}
            - Вчера
            - Сегодня
            - Что мешает
            - К чьей помощи обратиться
            """),
        EntryTemplate(title: "Ретроспектива", body: """
            ## Ретроспектива · {{date}}
            - Что стоит повторить
            - Что замедлило работу
            - Что попробуем изменить

            ### Эксперимент
            - [ ] Кто проверит результат и когда
            """),
        EntryTemplate(title: "Ошибка", body: """
            ## Ошибка · {{date}} {{time}}
            - Версия и окружение
            - Шаги воспроизведения
            - Ожидаемый результат
            - Фактический результат
            - Влияние на пользователей
            """),
        EntryTemplate(title: "Решение", body: """
            ## Решение · {{date}}
            - Вопрос
            - Рассмотренные варианты
            - Что выбрали и почему
            - Последствия
            - Когда пересмотрим
            """),
        EntryTemplate(title: "Риск", body: """
            ## Риск · {{date}}
            - Что может произойти
            - Вероятность и последствия
            - Как заметим заранее
            - Как снизим риск
            - Ответственный
            """),
        EntryTemplate(title: "Итоги недели", body: """
            ## Итоги недели · {{date}}
            - Главные результаты
            - Что осталось открытым
            - Чему научились

            ### Следующая неделя
            - [ ] Первый шаг
            """)
    ]

    var isValid: Bool {
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return !heading.isEmpty && title.count <= 80 && title.utf8.count <= 320 &&
            !title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            body.utf8.count <= 16 * 1024 && !body.utf8.contains(0)
    }

    func expanded(at now: Date, zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = zone
        format.dateFormat = "dd.MM.yyyy"
        let today = format.string(from: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: now).map(format.string(from:))
        format.dateFormat = "HH:mm"
        return body.replacingOccurrences(of: "{{date}}", with: today)
            .replacingOccurrences(of: "{{tomorrow}}", with: tomorrow ?? "{{tomorrow}}")
            .replacingOccurrences(of: "{{time}}", with: format.string(from: now))
    }

    func inserting(into draft: CaptureDraft, at now: Date, zone: TimeZone) -> String? {
        let text = expanded(at: now, zone: zone)
        let separator = draft.body.isEmpty || draft.body.hasSuffix("\n\n") ? "" :
            (draft.body.hasSuffix("\n") ? "\n" : "\n\n")
        let result = draft.body + separator + text
        return result.utf8.count <= 16 * 1024 ? result : nil
    }
}
