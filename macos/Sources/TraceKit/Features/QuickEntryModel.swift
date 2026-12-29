import Foundation
import Observation

@MainActor @Observable
final class QuickEntryModel {
    private struct Attempt {
        let id: UUID
        let draft: CaptureDraft

        func matches(_ entry: TraceEntry) -> Bool {
            let payload = draft.creation(id: id)
            return entry.id == id && entry.kind == payload.kind && entry.body.utf8.elementsEqual(payload.body.utf8) &&
                entry.isPrivate == payload.isPrivate && entry.projectId == payload.projectId &&
                entry.ownerId == payload.ownerId && Set(entry.participants) == Set(payload.participants) &&
                entry.parentId == nil && sameInstant(entry.dueAt, payload.dueAt) && entry.followUpAt == nil &&
                entry.durationMinutes == payload.durationMinutes
        }

        private func sameInstant(_ first: String?, _ second: String?) -> Bool {
            guard let first, let second else { return first == nil && second == nil }
            guard let date = focusDate(first) else { return false }
            return date == focusDate(second)
        }
    }

    private let api: any CaptureAPI
    private var attempt: Attempt?
    let parser: EntryParser?
    private var scope: SharedSearchScope?
    var draft = CaptureDraft() {
        didSet {
            guard !draft.body.utf8.elementsEqual(oldValue.body.utf8) ||
                    draft.isPrivate != oldValue.isPrivate else { return }
            draft.selection = nil
            if let parser { parser.update(draft, scope: scope, timeZone: parser.timeZone) }
        }
    }
    private(set) var saving = false
    private(set) var error: String?

    init(api: any CaptureAPI, parser: EntryParser? = nil) {
        self.api = api
        self.parser = parser
    }

    var suggestion: EntrySuggestion? { parser?.suggestion }
    var appliedSuggestion: EntrySelection? { draft.selection }

    func setContext(scope: SharedSearchScope?, timeZone: String) {
        self.scope = scope
        guard let parser else { return }
        let previous = parser.generation
        parser.update(draft, scope: scope, timeZone: timeZone)
        if previous != parser.generation && !awaitingConfirmation { draft.selection = nil }
    }

    func applySuggestion(_ selection: EntrySelection? = nil) {
        guard !saving, !awaitingConfirmation, let suggestion else { return }
        let choice = selection ?? suggestion.selection(isPrivate: draft.isPrivate)
        guard !choice.isEmpty && choice.isValid(isPrivate: draft.isPrivate) else { return }
        draft.selection = choice
    }

    func clearSuggestion() {
        guard !saving, !awaitingConfirmation else { return }
        draft.selection = nil
    }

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
        parser?.invalidate()
        draft.selection = nil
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
        if draft.body.utf8.elementsEqual(attempt.draft.body.utf8) &&
            draft.isPrivate == attempt.draft.isPrivate { draft = CaptureDraft() }
        self.attempt = nil
        return (attempt.id, attempt.draft.isPrivate)
    }
}
