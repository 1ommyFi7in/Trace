import Foundation

struct PlannerFilters: Equatable {
    var kind: FocusCompletedKind?
    var owner: UUID?
    var project: UUID?
    var query = ""

    var isEmpty: Bool {
        kind == nil && owner == nil && project == nil && !LocalListFilter.active(query)
    }

    func available(in snapshot: PlannerSnapshot) -> Bool {
        if let owner, snapshot.owners[owner] == nil { return false }
        if let project, snapshot.projects[project] == nil { return false }
        return true
    }

    func matches(_ task: PlannerTask, in snapshot: PlannerSnapshot) -> Bool {
        let entry = task.entry
        guard available(in: snapshot), kind == nil || kind?.rawValue == entry.kind,
              owner == nil || owner == entry.ownerId,
              project == nil || project == entry.projectId else { return false }
        return LocalListFilter.includes(query, values: [
            entry.body, snapshot.owner(entry.ownerId), snapshot.project(entry.projectId)
        ])
    }
}

enum PlannerQueue: Equatable {
    case week, day(Int), overdue, undated
}

struct PlannerWeek {
    let calendar: Calendar
    let days: [Date]
    let byDay: [[PlannerTask]]
    let overdue: [PlannerTask]
    let undated: [PlannerTask]

    init(snapshot: PlannerSnapshot, filters: PlannerFilters, anchor: Date, now: Date, zone: TimeZone) {
        let calendar = MeetingMonth(containing: anchor, zone: zone).calendar
        self.calendar = calendar
        let start = calendar.dateInterval(of: .weekOfYear, for: anchor)?.start ?? calendar.startOfDay(for: anchor)
        let days = (0..<7).map { offset in
            calendar.startOfDay(for: calendar.date(byAdding: .day, value: offset, to: start) ?? start)
        }
        self.days = days
        var groups = Array(repeating: [PlannerTask](), count: days.count)
        var overdue: [PlannerTask] = []
        var undated: [PlannerTask] = []
        for task in snapshot.tasks where filters.matches(task, in: snapshot) {
            guard let due = task.due else {
                undated.append(task)
                continue
            }
            if due < now { overdue.append(task) }
            if let index = days.firstIndex(of: calendar.startOfDay(for: due)) {
                groups[index].append(task)
            }
        }
        byDay = groups
        self.overdue = overdue
        self.undated = undated
    }

    func tasks(in queue: PlannerQueue) -> [PlannerTask] {
        switch queue {
        case .week: byDay.flatMap { $0 }
        case .day(let index): byDay[index]
        case .overdue: overdue
        case .undated: undated
        }
    }

    func workload(in queue: PlannerQueue, snapshot: PlannerSnapshot) -> [PlannerWorkload] {
        Dictionary(grouping: tasks(in: queue), by: { $0.entry.ownerId }).map { owner, tasks in
            PlannerWorkload(id: owner, title: snapshot.owner(owner), tasks: tasks)
        }.sorted {
            if $0.tasks.count != $1.tasks.count { return $0.tasks.count > $1.tasks.count }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
}

struct PlannerWorkload: Identifiable {
    let id: UUID?
    let title: String
    let tasks: [PlannerTask]
}
