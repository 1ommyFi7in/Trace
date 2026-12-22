import Foundation
import Observation

@MainActor @Observable
final class QuickEntryModel {
    private struct Attempt {
        let id: UUID
        let draft: CaptureDraft

        func matches(_ entry: TraceEntry) -> Bool {
            entry.id == id && entry.kind == "inbox" && entry.body == draft.canonicalBody &&
                entry.isPrivate == draft.isPrivate && entry.projectId == nil && entry.ownerId == nil &&
                entry.participants.isEmpty && entry.parentId == nil && entry.dueAt == nil && entry.followUpAt == nil
        }
    }

    private let api: any CaptureAPI
    private var attempt: Attempt?
    var draft = CaptureDraft()
    private(set) var saving = false
    private(set) var error: String?

    init(api: any CaptureAPI) { self.api = api }

    var hasDraft: Bool { !draft.body.isEmpty }
    var awaitingConfirmation: Bool { attempt != nil }
    var canSave: Bool { !saving && (awaitingConfirmation || draft.isValid) }

    func discard() {
        guard !saving else { return }
        draft = CaptureDraft()
        attempt = nil
        error = nil
    }

    func databaseChanged() {
        guard attempt != nil, !saving else { return }
        attempt = nil
        error = "Рабочая база изменилась. Проверьте прежнюю базу перед повторным сохранением."
    }

    func save() async -> (id: UUID, isPrivate: Bool)? {
        guard canSave else { return nil }
        saving = true
        error = nil
        defer { saving = false }

        do {
            if let attempt {
                do {
                    let observed = try await api.readEntry(id: attempt.id, isPrivate: attempt.draft.isPrivate)
                    guard attempt.matches(observed) else {
                        error = "Найдена запись с этим идентификатором и другим содержимым. Черновик сохранён."
                        return nil
                    }
                    return accept(attempt)
                } catch let problem as CoreProblem where problem.code == "NOT_FOUND" {
                    // Retry the exact payload and ID after confirming the row is absent.
                }
            }
            let outgoing = attempt ?? Attempt(id: UUID(), draft: draft)
            attempt = outgoing
            let reply = try await api.createInbox(id: outgoing.id, draft: outgoing.draft)
            guard reply.id == outgoing.id else { throw CoreClientError.protocolViolation }
            return accept(outgoing)
        } catch let problem as CoreProblem {
            if problem.code == "VALIDATION" {
                // This is a definite rejection. Keep the text editable.
                attempt = nil
            }
            error = problem.message
        } catch {
            self.error = "Не удалось подтвердить сохранение. Черновик сохранён. Повторите попытку после подключения."
        }
        return nil
    }

    private func accept(_ attempt: Attempt) -> (UUID, Bool) {
        if draft == attempt.draft { draft = CaptureDraft() }
        self.attempt = nil
        return (attempt.id, attempt.draft.isPrivate)
    }
}
