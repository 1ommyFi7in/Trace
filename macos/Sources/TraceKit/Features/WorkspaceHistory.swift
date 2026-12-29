struct WorkspaceHistory {
    private var past: [WorkspaceSection] = []
    private var future: [WorkspaceSection] = []
    private(set) var current: WorkspaceSection? = .overview

    var back: WorkspaceSection? { past.last }
    var forward: WorkspaceSection? { future.last }

    mutating func visit(_ section: WorkspaceSection?) {
        let previous = current ?? .overview
        current = section
        guard previous != (section ?? .overview) else { return }
        guard previous != .personal, section != .personal else {
            clear()
            return
        }
        past.append(previous)
        if past.count > 50 { past.removeFirst() }
        future.removeAll()
    }

    mutating func goBack() {
        guard let section = past.popLast() else { return }
        future.append(current ?? .overview)
        current = section
    }

    mutating func goForward() {
        guard let section = future.popLast() else { return }
        past.append(current ?? .overview)
        current = section
    }

    mutating func clear() {
        past.removeAll()
        future.removeAll()
    }
}
