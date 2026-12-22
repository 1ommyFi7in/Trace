#if TRACE_RELEASE_SMOKE
import Foundation

@MainActor
public enum ReminderReleaseSmoke {
    public static func setTimeZone(_ model: WorkspaceModel, to identifier: String) {
        model.focus.zone = identifier
    }

    public static func selected(_ model: WorkspaceModel, entry: UUID) -> Bool {
        model.section == .inbox && model.inbox.selected?.id == entry
    }

    public static func moveDeadline(_ model: WorkspaceModel, entry: UUID, date: Date) async -> Bool {
        await model.inbox.reveal(id: entry, isPrivate: false)
        guard let selected = model.inbox.selected, selected.id == entry else { return false }
        return await model.focus.saveDates(selected, patch: FocusDatesPatch(due: .date(date), followUp: .unchanged))
    }

    public static func done(_ model: WorkspaceModel, entry: UUID) async -> Bool {
        await model.inbox.reveal(id: entry, isPrivate: false, completed: true)
        return model.inbox.selected?.id == entry && model.inbox.selected?.doneAt != nil
    }

    public static func restore(_ model: WorkspaceModel, from url: URL) async -> Bool {
        await model.transfer.inspect(url)
        guard model.transfer.preview?.url == url else { return false }
        await model.restoreBackup()
        return model.transfer.failure == nil && model.canExport
    }

    public static func rollback(_ model: WorkspaceModel, to database: String) async {
        await model.rollbackBackup(to: database)
    }
}
#endif
