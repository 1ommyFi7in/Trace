import Foundation
import XCTest
@testable import TraceKit

final class PeopleWorkspaceTests: XCTestCase {
    @MainActor
    func testLeavingPersonalDropsSelectionAndLatePreview() async throws {
        let script = #"""
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        method=$(printf '%s' "$line" | /usr/bin/plutil -extract method raw -o - -) || exit 16
        [ "$method" = quarter.preview ] || exit 17
        /bin/sleep 0.15
        printf '{"v":1,"id":"%s","ok":true,"result":{"markdown":"Private test marker","fingerprint":"approval"}}\n' "$id"
        IFS= read -r ignored
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let workspace = WorkspaceModel(client: client, isDevelopment: true, preferences: nil)
        let note = try JSONDecoder().decode(TraceEntry.self, from: Data(Self.privateNote.utf8))
        XCTAssertFalse(workspace.personalOpen)
        await workspace.openLinkedEntry(EntryDestination(note))
        XCTAssertEqual(workspace.section, .overview)

        workspace.revealPersonal()
        XCTAssertEqual(workspace.section, .personal)
        workspace.personal.select(note)
        workspace.personalQuarter.selected = [note.id]
        let request = Task { await workspace.personalQuarter.makePreview() }
        while !workspace.personalQuarter.busy { await Task.yield() }
        workspace.section = .projects
        await request.value

        XCTAssertFalse(workspace.personalOpen)
        XCTAssertNil(workspace.personal.selection)
        XCTAssertTrue(workspace.personalMeetings.groups.isEmpty)
        XCTAssertTrue(workspace.personalQuarter.selected.isEmpty)
        XCTAssertNil(workspace.personalQuarter.preview)
        XCTAssertEqual(workspace.section, .projects)
        workspace.revealPersonal()
        XCTAssertNil(workspace.personal.selection)
        XCTAssertNil(workspace.personalQuarter.preview)
        await workspace.close()
    }

    @MainActor
    func testPrivateExportNeedsConfirmationEvenWithPreview() async throws {
        let script = #"""
        IFS= read -r line
        id=$(printf '%s' "$line" | /usr/bin/plutil -extract id raw -o - -) || exit 16
        printf '{"v":1,"id":"%s","ok":true,"result":{"markdown":"Private test marker","fingerprint":"approval"}}\n' "$id"
        IFS= read -r ignored
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = QuarterModel(client: client, isPrivate: true)
        let note = try JSONDecoder().decode(TraceEntry.self, from: Data(Self.privateNote.utf8))
        model.open()
        model.selected = [note.id]
        await model.makePreview()
        let preview = try XCTUnwrap(model.preview)
        let exported = await model.export(to: URL(fileURLWithPath: "/tmp/test-unconfirmed.md"),
                                          confirmedPrivate: false, fingerprint: preview.fingerprint)
        XCTAssertFalse(exported)
        XCTAssertNil(model.saved)
        XCTAssertNil(model.error)
        await client.close()
    }

    private static let privateNote = #"{"id":"00000000-0000-4000-8000-000000000001","kind":"goal","body":"Private test marker","private":true,"participants":[],"goalResult":"Manual test marker","createdAt":"2027-01-01T12:00:00Z","updatedAt":"2027-01-01T12:00:00Z","revision":1}"#
}
