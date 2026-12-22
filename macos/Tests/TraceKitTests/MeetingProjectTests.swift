import Foundation
import XCTest
@testable import TraceKit

final class MeetingProjectTests: XCTestCase {
    @MainActor
    func testGroupProjectLoadsPagesAndSendsParticipantsAndAction() async throws {
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        a=00000000-0000-4000-8000-000000000001
        b=00000000-0000-4000-8000-000000000002
        p=00000000-0000-4000-8000-000000000003
        q=00000000-0000-4000-8000-000000000004
        while IFS= read -r line; do
            id=$(field id) || exit 16
            case "$(field method)" in
                people.list)
                    /bin/sleep 0.15
                    data='{"items":[{"id":"'"$a"'","name":"One","role":""},{"id":"'"$b"'","name":"Two","role":""}]}'
                    ;;
                projects.list)
                    [ "$(field params.includeArchived)" = false ] || exit 17
                    if [ "$(field params.cursor || true)" = "$p" ]; then
                        data='{"items":[{"id":"'"$q"'","title":"Atlas","state":"active"}]}'
                    else
                        data='{"items":[{"id":"'"$p"'","title":"Atlas","state":"active"},{"id":"00000000-0000-4000-8000-000000000005","title":"Finished","state":"done"}],"nextCursor":"'"$p"'"}'
                    fi
                    ;;
                meeting.agenda)
                    [ "$(field params.personId)" = "$a" ] || exit 18
                    data='{"mine":[],"theirs":[],"past":[],"goals":[]}'
                    ;;
                meeting.createWithActions)
                    [ "$(field params.meeting.private)" = false ] || exit 19
                    [ "$(field params.meeting.participants.0)" = "$a" ] || exit 20
                    if [ "$(field params.meeting.body)" = 'Atlas review' ]; then
                        [ "$(field params.meeting.projectId)" = "$q" ] || exit 21
                        [ "$(field params.meeting.participants.1)" = "$b" ] || exit 22
                    else
                        [ "$(field params.meeting.body)" = 'One-to-one' ] || exit 23
                        ! field params.meeting.projectId || exit 24
                        ! field params.meeting.participants.1 || exit 25
                    fi
                    [ "$(field params.actions.0.body)" = 'Send notes' ] || exit 26
                    [ "$(field params.actions.0.ownerId)" = "$a" ] || exit 27
                    data='{"meetingId":"'"$(field params.meeting.id)"'","actionIds":["'"$(field params.actions.0.id)"'"]}'
                    ;;
                *) exit 28 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script])
        let model = MeetingModel(client: client, isPrivate: false)
        let person = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let other = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))

        model.prepareForm()
        let backgroundPeople = Task { await model.loadPeople() }
        while !model.busy { await Task.yield() }
        await model.loadFormOptions(includeProjects: true)
        await backgroundPeople.value
        XCTAssertEqual(model.people.map(\.id), [person, other])
        XCTAssertEqual(model.projects.map(\.title), ["Atlas"])
        XCTAssertNotNil(model.projectsCursor)
        await model.loadProjects(append: true)
        XCTAssertNil(model.projectsCursor)
        XCTAssertEqual(model.projects.count, 2)
        XCTAssertEqual(Set(model.projects.map { $0.pickerLabel(in: model.projects) }).count, 2)
        let project = try XCTUnwrap(model.projects.last)

        var draft = MeetingDraft()
        draft.body = "Atlas review"
        draft.isProjectMeeting = true
        draft.projectId = project.id
        draft.actions = [MeetingActionDraft(body: " Send notes ", ownerId: person)]
        XCTAssertFalse(model.canCreate(draft))
        draft.otherPeople = [other, person]
        XCTAssertNil(model.person)
        let privateModel = MeetingModel(client: client, isPrivate: true)
        privateModel.open()
        XCTAssertFalse(privateModel.canCreate(draft))

        let created = await model.create(draft)
        XCTAssertTrue(created, model.formError ?? "")
        XCTAssertNil(model.person)
        await model.select(person)
        draft = MeetingDraft(body: "One-to-one", actions: draft.actions)
        let oneToOne = await model.create(draft)
        XCTAssertTrue(oneToOne, model.formError ?? "")
        await client.close()
    }

    func testProjectHistoryIncludesMeetingsOfAnyStatusInPublicScope() {
        let id = UUID()
        let filters = RelatedSection.meetings.filters(id: id)
        XCTAssertEqual(filters.kind, "meeting")
        XCTAssertEqual(filters.projectId, id)
        XCTAssertNil(filters.status)
        XCTAssertFalse(filters.isPrivate)
    }
}
