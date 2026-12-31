#if DEBUG || TRACE_RELEASE_SMOKE
import ScreenCaptureKit

// Only retry a transient frame acquisition failure. A permission error is final.
public enum SmokeWindowCapture {
    // A stalled stream can take most of the UI scenario's time budget to fail.
    // Allow one quick retry before rendering the same window with AppKit.
    public static let attempts = 2
    public static func canRenderLocally(_ error: NSError) -> Bool {
        error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.internalError.rawValue
    }

    public static func shouldRetry(_ error: NSError, attempt: Int, elapsed: Duration = .zero) -> Bool {
        attempt + 1 < attempts && elapsed < .seconds(2) && canRenderLocally(error)
    }
}
#endif

#if TRACE_RELEASE_SMOKE
import Foundation

@MainActor
public enum ReleaseSmokeModel {
    public enum Failure: Error { case check(String) }
    public typealias Observe = @MainActor (String, String) async throws -> Void
    private struct Sample {
        let personName: String
        let projectName: String
        let waitingBody: String
        let meetingBody: String
        let actionBody: String
        let privateBody: String

        static let transfer = Sample(
            personName: "Synthetic release person", projectName: "Synthetic release project",
            waitingBody: "Synthetic release waiting", meetingBody: "Synthetic release meeting",
            actionBody: "Synthetic release action", privateBody: "Synthetic release private"
        )
        static let usability = Sample(
            personName: "Анна Смирнова", projectName: "Обновление сайта",
            waitingBody: "Дождаться согласования макетов", meetingBody: "Обсуждение плана выпуска",
            actionBody: "Согласовать план с командой", privateBody: "Личная заметка о встрече"
        )
    }

    private static let beforeImport = "Synthetic pre-import workspace"

    public static func run(_ phase: String, model: WorkspaceModel, files: URL,
                           observe: Observe) async throws -> [String: String] {
        try check(model.hello?.profile == "test" && model.canExport, "connected_test_profile")
        let exports = files.appendingPathComponent("Exports")
        let result = files.appendingPathComponent("export-path.txt")
        switch phase {
        case "source":
            try check(try await createSource(model, files: files, observe: observe), "create_source")
            let snapshot = try await verifyData(model, files: files, saveAttachment: false, observe: observe)
            model.section = .transfer
            await model.transfer.export(to: exports)
            guard let url = model.transfer.lastExportURL else { throw Failure.check("export") }
            try url.path.write(to: result, atomically: true, encoding: .utf8)
            try await observe("source-transfer", "Копия сохранена.")
            return snapshot
        case "disk", "docker", "cancel":
            model.section = .transfer
            if phase == "cancel" {
                let exporting = Task { await model.transfer.export(to: exports) }
                do {
                    try await observe("cancelling", "Отменить")
                    while model.transfer.busy && model.transfer.stage != "dump" {
                        try await Task.sleep(for: .milliseconds(30))
                    }
                    try check(model.transfer.busy && model.transfer.stage == "dump", "cancel_pending_dump")
                    await model.transfer.cancel()
                } catch {
                    exporting.cancel()
                    await exporting.value
                    throw error
                }
                await exporting.value
                try check(model.transfer.lastExportURL == nil, "cancel_no_archive")
                try await observe("cancelled", "Операция отменена.")
            } else {
                let destination = phase == "disk" ? files.appendingPathComponent("not-directory") : exports
                await model.transfer.export(to: destination)
                let expected = phase == "disk" ? "IO" : "DB_UNAVAILABLE"
                try check(model.transfer.problemCode == expected, "export_error_" + expected)
                guard let message = model.transfer.failure else { throw Failure.check("missing_export_feedback") }
                try await observe(phase, message)
            }
            return [:]
        case "destination":
            let marker = UUID()
            var draft = DirectoryDraft()
            draft.title = beforeImport
            try check(await model.people.save(draft, newID: marker), "create_destination_marker")
            let original = try database(model)
            model.section = .transfer
            await model.transfer.inspect(files.appendingPathComponent("broken.tracebackup"))
            try check(model.transfer.problemCode == "BAD_ARCHIVE" && model.transfer.preview == nil
                      && (try database(model)) == original, "broken_archive")
            guard let failure = model.transfer.failure else { throw Failure.check("missing_import_feedback") }
            try await observe("broken-archive", failure)
            let source = URL(fileURLWithPath: try String(contentsOf: result, encoding: .utf8))
            try await restore(model, source: source, observe: observe, showPreview: true)
            let restored = try database(model)
            try check(restored != original && model.history.contains(original), "restore_switch")
            let snapshot = try await verifyData(model, files: files, saveAttachment: true, observe: observe)
            model.section = .transfer
            await model.rollbackBackup(to: original)
            try check(try database(model) == original, "rollback_pointer")
            model.section = .people
            await model.people.open(marker)
            try check(model.people.selected?.title == beforeImport, "rollback_contents")
            try await observe("rollback", beforeImport)
            try await restore(model, source: source, observe: observe, showPreview: false)
            try check(try database(model) != original, "second_restore")
            return snapshot
        case "reopen":
            try check(!model.personalOpen, "reopen_private_hidden")
            return try await verifyData(model, files: files, saveAttachment: false, observe: observe)
        default:
            throw Failure.check("unknown_phase")
        }
    }

    public static let layoutLongTitle = "Синтетический участник с длинным названием для проверки узких карточек"
    public static let layoutFocusText = Sample.transfer.waitingBody
    public static let usabilityFocusText = Sample.usability.waitingBody

    public static func layoutSeed(_ model: WorkspaceModel, files: URL, usability: Bool = false,
                                  observe: Observe) async throws -> [String: String] {
        let sample = usability ? Sample.usability : .transfer
        try check(try await createSource(model, files: files, sample: sample, observe: observe), "layout_seed")
        let snapshot = try await verifyData(model, files: files, saveAttachment: false, sample: sample, observe: observe)
        guard let waiting = model.inbox.selected, waiting.body == sample.waitingBody else {
            throw Failure.check("focus_fixture_waiting")
        }
        let patch = FocusDatesPatch(due: .date(Date().addingTimeInterval(-3600)), followUp: .unchanged)
        try check(await model.focus.saveDates(waiting, patch: patch), "focus_fixture_date")
        var draft = DirectoryDraft()
        draft.title = layoutLongTitle
        let id = UUID()
        try check(await model.people.save(draft, newID: id), "layout_long_person")
        model.section = .people
        await model.people.open(id)
        try await observe("long-person", layoutLongTitle)
        return snapshot
    }

    public static func overviewShowsOnlyPublic(_ model: WorkspaceModel) -> Bool {
        guard case .ready(let recent) = model.overview.recent,
              case .ready(let priorities) = model.overview.priorities, !recent.isEmpty, !priorities.isEmpty else { return false }
        return (recent + priorities.map(\.entry)).allSatisfy { !$0.isPrivate && $0.body != Sample.usability.privateBody }
    }

    public static func quickCanSave(_ model: WorkspaceModel, text: String) -> Bool {
        model.capture.canSave && model.capture.draft.body == text
    }

    public static func usabilityHasDraft(_ model: WorkspaceModel, _ body: String) -> Bool {
        model.inbox.hasChanges && model.inbox.editor.body == body
    }

    public static func layoutOpenPersonal(_ model: WorkspaceModel) { model.revealPersonal() }

    public static func layoutPersonalCleared(_ model: WorkspaceModel) -> Bool {
        !model.personalOpen && model.section != .personal && model.personal.rows.isEmpty && model.personal.selection == nil
    }

    public static func layoutDiagnostics(_ model: WorkspaceModel) -> String {
        model.inbox.editError ?? "selected=\(model.inbox.selected != nil), changed=\(model.inbox.hasChanges), busy=\(model.inbox.busy)"
    }

    public static func layoutSelection(_ model: WorkspaceModel) -> String? {
        model.inbox.selected?.body
    }

    public static func projectSummaryEntry(_ model: WorkspaceModel, id: UUID) -> Bool {
        model.section == .inbox && model.inbox.selected?.id == id && model.inbox.status == .open
    }

    public static func layoutAttachmentsReady(_ model: WorkspaceModel, filename: String? = nil) -> Bool {
        let inbox = model.inbox
        guard !inbox.busy, let entry = inbox.selected, !inbox.resources.busy, inbox.resources.error == nil else {
            return false
        }
        if let filename {
            return inbox.resources.attachments.contains { $0.entryId == entry.id && $0.filename == filename }
        }
        return inbox.resources.attachments.isEmpty
    }

    public static func layoutAttachFile(_ model: WorkspaceModel, file: URL) async {
        guard let entry = model.inbox.selected else { return }
        await model.inbox.resources.add(file, for: entry)
    }

    public static func layoutSaved(_ model: WorkspaceModel, body: String) async -> Bool {
        guard let id = model.inbox.selected?.id else { return false }
        await model.inbox.reloadSelected()
        return model.inbox.selected?.id == id && model.inbox.selected?.body == body
    }

    private static func restore(_ model: WorkspaceModel, source: URL, observe: Observe,
                                showPreview: Bool) async throws {
        model.section = .transfer
        await model.transfer.inspect(source)
        try check(model.transfer.preview?.url == source, "inspect_export")
        if showPreview { try await observe("import-preview", "Восстановить из копии…") }
        await model.restoreBackup()
        try check(model.transfer.failure == nil && model.canExport, "restore_health")
    }

    private static func createSource(_ model: WorkspaceModel, files: URL, sample: Sample = .transfer,
                                     observe: Observe) async throws -> Bool {
        let person = UUID()
        let project = UUID()
        var draft = DirectoryDraft()
        draft.title = sample.personName
        guard await model.people.save(draft, newID: person) else { throw Failure.check("create_person") }
        draft.title = sample.projectName
        draft.lead = person
        guard await model.projects.save(draft, newID: project) else { throw Failure.check("create_project") }

        await model.meetings.select(person)
        var meeting = MeetingDraft()
        meeting.body = sample.meetingBody
        meeting.actions = [MeetingActionDraft(body: sample.actionBody, ownerId: person)]
        guard await model.meetings.create(meeting) else { throw Failure.check("create_meeting") }

        model.capture.draft = CaptureDraft(body: sample.waitingBody)
        guard await model.saveQuickEntry(), let waiting = model.inbox.selected else {
            throw Failure.check("create_waiting")
        }
        model.inbox.links?.kind = "waiting"
        model.inbox.links?.projectID = project
        model.inbox.links?.ownerID = person
        model.inbox.links?.participantIDs = [person]
        model.inbox.links?.parentID = meeting.id
        await model.inbox.saveEdit()
        guard let updated = model.inbox.selected, updated.id == waiting.id, updated.kind == "waiting" else {
            throw Failure.check("link_waiting")
        }
        try await observe("attachment-editor", "Вложения")
        let until = ContinuousClock.now + .seconds(3)
        while model.inbox.busy || model.inbox.resources.busy {
            try check(ContinuousClock.now < until, "attachment_editor_busy")
            try await Task.sleep(for: .milliseconds(35))
        }
        await model.inbox.resources.add(files.appendingPathComponent("Synthetic attachment.txt"), for: updated)
        try check(model.inbox.resources.attachments.count == 1, "create_attachment")

        model.revealPersonal()
        var personal = PersonalDraft()
        personal.body = sample.privateBody
        guard await model.personal.create(personal, kind: .feedback, person: person) else {
            throw Failure.check("create_private")
        }
        try await observe("private-created", sample.privateBody)
        model.closePersonal()
        return true
    }

    private static func verifyData(_ model: WorkspaceModel, files: URL, saveAttachment: Bool,
                                   sample: Sample = .transfer, observe: Observe) async throws -> [String: String] {
        model.section = .people
        await model.people.refresh()
        guard let person = model.people.items.first(where: { $0.title == sample.personName }) else {
            throw Failure.check("person")
        }
        await model.people.open(person.id)
        await model.people.changeTab(.waiting)
        guard let waiting = model.people.linkedEntries.first(where: { $0.body == sample.waitingBody }),
              waiting.ownerId == person.id, waiting.participants == [person.id] else {
            throw Failure.check("person_waiting")
        }
        try await observe("person", sample.waitingBody)

        model.section = .projects
        await model.projects.refresh()
        guard let project = model.projects.items.first(where: { $0.title == sample.projectName }),
              case .project(let record) = project, record.leadId == person.id, waiting.projectId == project.id else {
            throw Failure.check("project_lead")
        }
        await model.projects.open(project.id)
        try check(model.projects.tab == .summary && model.projects.summary?.projectId == project.id &&
                  model.projects.summary?.items.contains { $0.id == waiting.id && $0.ownerId == person.id } == true,
                  "project_summary_waiting")
        await model.projects.changeTab(.open)
        try check(model.projects.linkedEntries.map(\.id).contains(waiting.id), "project_waiting")
        try await observe("project", sample.waitingBody)

        if model.meetings.people.isEmpty { await model.meetings.loadPeople() }
        try check(model.meetings.people.contains(where: { $0.id == person.id }), "meeting_picker_person")
        model.section = .meetings
        if model.meetings.person == person.id { await model.meetings.load() } else { await model.meetings.select(person.id) }
        let agenda = model.meetings.groups.values.flatMap { $0 }
        guard let meeting = agenda.first(where: { $0.body == sample.meetingBody }),
              let action = agenda.first(where: { $0.body == sample.actionBody }),
              action.parentId == meeting.id, waiting.parentId == meeting.id,
              !agenda.contains(where: { $0.body == sample.privateBody }) else {
            throw Failure.check("meeting_relations")
        }
        try await observe("meeting", sample.actionBody)

        await model.openLinkedEntry(EntryDestination(waiting))
        try await observe("attachment", "Synthetic attachment.txt")
        guard let entry = model.inbox.selected, entry.id == waiting.id,
              let attachment = model.inbox.resources.attachments.first(where: { $0.filename == "Synthetic attachment.txt" }) else {
            throw Failure.check("attachment")
        }
        if saveAttachment {
            let output = files.appendingPathComponent("Restored attachment.txt")
            await model.inbox.resources.save(attachment, to: output, for: entry)
            try check(model.inbox.resources.savedFile == output, "attachment_save")
        }
        try check(model.inbox.items.allSatisfy { !$0.isPrivate && $0.body != sample.privateBody }, "private_not_in_inbox")

        model.revealPersonal()
        await model.personal.load()
        guard let personal = model.personal.rows.first(where: { $0.body == sample.privateBody }),
              personal.isPrivate && personal.participants == [person.id] else {
            throw Failure.check("private")
        }
        model.personal.select(personal)
        try await observe("private", sample.privateBody)
        model.closePersonal()
        guard case .connected(let health) = model.connection, let workspace = health.workspace else {
            throw Failure.check("workspace")
        }
        return ["person": person.id.uuidString, "project": project.id.uuidString, "meeting": meeting.id.uuidString,
                "action": action.id.uuidString, "waiting": entry.id.uuidString, "attachment": attachment.id.uuidString,
                "private": personal.id.uuidString, "workspace": workspace.uuidString]
    }

    private static func database(_ model: WorkspaceModel) throws -> String {
        guard case .connected(let health) = model.connection, let database = health.database else {
            throw Failure.check("active_database")
        }
        return database
    }

    private static func check(_ condition: Bool, _ step: String) throws {
        if !condition { throw Failure.check(step) }
    }
}
#endif
