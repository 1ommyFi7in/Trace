import Foundation

struct FocusSection: Identifiable {
    let title: String
    let entries: [TraceEntry]
    var id: String { title }
}

enum FocusFilterChoice: CaseIterable, Identifiable {
    case all, overdue, today, upcoming, waiting, undated, completed
    var id: Self { self }

    var mode: FocusMode {
        switch self {
        case .upcoming: .upcoming
        case .completed: .completed
        default: .active
        }
    }

    var title: String {
        switch self {
        case .all: "Все"
        case .overdue: "Просрочено"
        case .today: "Сегодня"
        case .upcoming: "Предстоящие"
        case .waiting: "Ожидаю ответа"
        case .undated: "Без срока"
        case .completed: "Завершённые"
        }
    }

    func sections(_ groups: [FocusGroup: [TraceEntry]]) -> [FocusSection] {
        let waiting = FocusGroup.allCases.flatMap { groups[$0, default: []] }.filter { $0.kind == "waiting" }
        if self == .waiting {
            return waiting.isEmpty ? [] : [FocusSection(title: title, entries: waiting)]
        }
        let visible: [FocusGroup]
        switch self {
        case .all: visible = FocusGroup.allCases
        case .overdue: visible = [.overdue]
        case .today: visible = [.today]
        case .undated: visible = [.undated]
        default: return []
        }
        return visible.compactMap { group in
            let entries = groups[group, default: []]
            guard !entries.isEmpty else { return nil }
            let title = group == .followUp && entries.allSatisfy { $0.kind == "waiting" }
                ? FocusFilterChoice.waiting.title : group.title
            return FocusSection(title: title, entries: entries)
        }
    }
}
