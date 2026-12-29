import Foundation

struct PlannerFilters: Equatable {
    var kind: FocusCompletedKind?
    var owner: UUID?
    var project: UUID?
    var query = ""

    var activeCount: Int {
        [kind != nil, owner != nil, project != nil].filter { $0 }.count
    }

    var isEmpty: Bool {
        activeCount == 0 && !LocalListFilter.active(query)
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

    // Keep weekend tasks visible without using two empty columns.
    var columns: Range<Int> {
        byDay.suffix(2).allSatisfy(\.isEmpty) ? 0..<5 : days.indices
    }

    func tasks(for group: PlannerWorkload, on day: Int) -> [PlannerTask] {
        byDay[day].filter { $0.entry.ownerId == group.id }
    }

    func workload(in queue: PlannerQueue, snapshot: PlannerSnapshot) -> [PlannerWorkload] {
        Dictionary(grouping: tasks(in: queue), by: { $0.entry.ownerId }).map { owner, tasks in
            PlannerWorkload(id: owner, title: snapshot.owner(owner), tasks: tasks, estimate: PlannerEstimate(tasks))
        }.sorted {
            if $0.estimate.minutes != $1.estimate.minutes { return $0.estimate.minutes > $1.estimate.minutes }
            if $0.tasks.count != $1.tasks.count { return $0.tasks.count > $1.tasks.count }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
}

struct PlannerWorkload: Identifiable {
    let id: UUID?
    let title: String
    let tasks: [PlannerTask]
    let estimate: PlannerEstimate
}

struct PlannerEstimate {
    let minutes: Int
    let unestimated: Int

    init(_ tasks: [PlannerTask]) {
        let estimates = tasks.compactMap { $0.entry.durationMinutes }
        minutes = estimates.reduce(0, +)
        unestimated = tasks.count - estimates.count
    }

    var duration: String {
        if minutes == 0 { return "—" }
        if minutes < 60 { return "\(minutes) мин" }
        let hours = "\(minutes / 60) ч"
        return minutes.isMultiple(of: 60) ? hours : hours + " \(minutes % 60) мин"
    }

    var label: String {
        if unestimated == 0 { return duration }
        let missing = "Без оценки · \(unestimated)"
        return minutes == 0 ? missing : duration + ", " + missing
    }
}
