import XCTest
@testable import TraceKit

final class GrowthRoleTests: XCTestCase {
    private let analyst = TracePerson(id: UUID(), name: "Первый", role: "Аналитик", archivedAt: nil, team: "Север")
    private let engineer = TracePerson(id: UUID(), name: "Второй", role: "Инженер", archivedAt: nil)
    private let withoutRole = TracePerson(id: UUID(), name: "Третий", role: "", archivedAt: nil, team: "Юг")

    func testOnlyActivePersonSuppliesRoleWithoutTeam() {
        let archived = TracePerson(id: UUID(), name: "Архив", role: "Дизайнер", archivedAt: "2031-02-20")
        let editing = GrowthDraft(people: [archived, analyst])
        XCTAssertEqual(editing.draft.personId, analyst.id)
        XCTAssertEqual(editing.draft.professionFrom, analyst.role)
        XCTAssertEqual(editing.draft, editing.original)
        XCTAssertEqual(GrowthDraft(people: [withoutRole]).draft.professionFrom, "")
        for people in [[archived], [analyst, engineer]] {
            let draft = GrowthDraft(people: people).draft
            XCTAssertNil(draft.personId)
            XCTAssertEqual(draft.professionFrom, "")
        }
    }

    func testChangingPersonOnlyChangesCurrentProfession() {
        let editing = GrowthDraft(people: [analyst, engineer, withoutRole])
        editing.draft.gradeFrom = "G1"
        editing.draft.gradeTo = "G2"
        editing.draft.professionTo = "Руководитель"
        editing.selectPerson(analyst)
        XCTAssertEqual(editing.draft.professionFrom, "Аналитик")
        editing.draft.professionFrom = "Ручной ввод"
        editing.selectPerson(analyst)
        XCTAssertEqual(editing.draft.professionFrom, "Ручной ввод")
        editing.selectPerson(engineer)
        XCTAssertEqual(editing.draft.professionFrom, "Инженер")
        editing.selectPerson(withoutRole)
        XCTAssertEqual(editing.draft.professionFrom, "")
        editing.selectPerson(analyst)
        editing.selectPerson(nil)
        XCTAssertNil(editing.draft.personId)
        XCTAssertEqual(editing.draft.professionFrom, "")
        XCTAssertEqual(editing.draft.gradeFrom, "G1")
        XCTAssertEqual(editing.draft.gradeTo, "G2")
        XCTAssertEqual(editing.draft.professionTo, "Руководитель")
    }

    func testReopeningAndReloadingPreserveManualValueAndClearance() {
        for value in ["Собственная профессия", ""] {
            let request = GrowthRequest(personId: analyst.id, professionFrom: value, revision: 1)
            let editing = GrowthDraft(request)
            editing.selectPerson(analyst)
            editing.reconcile(with: request)
            XCTAssertEqual(editing.draft.professionFrom, value)
            editing.draft.professionFrom = ""
            editing.selectPerson(analyst)
            editing.reconcile(with: request)
            XCTAssertEqual(editing.draft.professionFrom, "")
        }
    }
}
