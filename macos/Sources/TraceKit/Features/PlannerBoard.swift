import Foundation

enum PlannerLane: String, CaseIterable, Identifiable {
    case overdue, today, later, undated
    var id: Self { self }

    var title: String {
        switch self {
        case .overdue: "Просрочено"
        case .today: "Сегодня"
        case .later: "Предстоящие"
        case .undated: "Без срока"
        }
    }
}

struct PlannerBoard {
    private let groups: [PlannerLane: [PlannerTask]]
    let total: Int
    let year: Int

    init(snapshot: PlannerSnapshot, filters: PlannerFilters, now: Date, zone: TimeZone) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        year = calendar.component(.year, from: now)
        let end = calendar.dateInterval(of: .day, for: now)?.end
        let tasks = snapshot.tasks.filter { filters.matches($0, in: snapshot) }
        total = tasks.count
        groups = Dictionary(grouping: tasks) { task in
            guard let due = task.due else { return .undated }
            if due < now { return .overdue }
            if let end, due < end { return .today }
            return .later
        }
    }

    subscript(_ lane: PlannerLane) -> [PlannerTask] { groups[lane] ?? [] }
}
