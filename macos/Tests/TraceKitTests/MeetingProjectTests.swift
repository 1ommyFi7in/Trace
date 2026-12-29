import Foundation
import XCTest
@testable import TraceKit

final class MeetingProjectTests: XCTestCase {
    func testActionEstimateValidationAndClearing() {
        var draft = MeetingDraft(body: "Обсуждение", durationMinutes: 45,
                                 actions: [MeetingActionDraft(body: "Проверка")])
        for value in ["0", "-1", "10081", "2.5", "Текст"] {
            draft.actions[0].estimateText = value
            XCTAssertFalse(draft.canSave)
        }
        for value in ["1", "10080"] {
            draft.actions[0].estimateText = value
            XCTAssertTrue(draft.canSave)
            XCTAssertEqual(draft.actions[0].durationMinutes, Int(value))
        }
        draft.actions[0].estimateText = ""
        XCTAssertTrue(draft.canSave)
        XCTAssertNil(draft.actions[0].durationMinutes)
        XCTAssertEqual(draft.durationMinutes, 45)
        XCTAssertFalse(MeetingActionDraft(estimateText: "30").isEmpty)
    }

    func testPreparedProjectMeetingCanBeScheduledAndCleared() throws {
        let id = UUID()
        let body = "# Повестка\n\n- Проверить макеты"
        var draft = MeetingDraft(body: body, isProjectMeeting: true, projectId: id)
        let proposed = try XCTUnwrap(focusDate("2026-12-26T10:30:00Z"))
        XCTAssertNil(draft.dueAt)
        draft.setScheduled(true, proposed: proposed)
        XCTAssertEqual(draft.dueAt, proposed)
        let edited = proposed.addingTimeInterval(3600)
        draft.dueAt = edited
        draft.setScheduled(true, proposed: proposed)
        XCTAssertEqual(draft.dueAt, edited)
        draft.setScheduled(false, proposed: proposed)
        XCTAssertNil(draft.dueAt)
        XCTAssertEqual(draft.projectId, id)
        XCTAssertEqual(draft.body, body)
        XCTAssertTrue(draft.actions.isEmpty)
    }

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
                        [ "$(field params.meeting.durationMinutes)" = 45 ] || exit 29
                        [ "$(field params.actions.0.durationMinutes)" = 20 ] || exit 30
                    else
                        [ "$(field params.meeting.body)" = 'One-to-one' ] || exit 23
                        ! field params.meeting.projectId || exit 24
                        ! field params.meeting.participants.1 || exit 25
                        ! field params.actions.0.durationMinutes || exit 31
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
        draft.durationMinutes = 45
        draft.actions = [MeetingActionDraft(body: " Send notes ", ownerId: person, estimateText: "20")]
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
        draft.actions[0].estimateText = ""
        let oneToOne = await model.create(draft)
        XCTAssertTrue(oneToOne, model.formError ?? "")
        await client.close()
    }

    @MainActor
    func testCardMeetingSelectsItsPersonOnlyAfterSavingAndKeepsPeoplePagination() async throws {
        let initialID = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let invitedID = try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
        let invited = TracePerson(id: invitedID, name: "Собеседник", role: "", archivedAt: nil)
        let script = #"""
        field() { printf '%s' "$line" | /usr/bin/plutil -extract "$1" raw -o - - 2>/dev/null; }
        while IFS= read -r line; do
            id=$(field id) || exit 16
            case "$(field method)" in
                people.list)
                    if cursor=$(field params.cursor) && [ "$cursor" = "$INITIAL" ]; then
                        data='{"items":[{"id":"'"$INVITED"'","name":"Собеседник","role":"Уточнённая роль"}]}'
                    else
                        data='{"items":[{"id":"'"$INITIAL"'","name":"Первый","role":""}],"nextCursor":"'"$INITIAL"'"}'
                    fi
                    ;;
                meeting.agenda)
                    person=$(field params.personId)
                    if [ "$person" = "$INITIAL" ]; then
                        cursor="initial-agenda"
                    elif [ "$person" = "$INVITED" ]; then
                        cursor="invited-agenda"
                    else
                        exit 17
                    fi
                    data='{"mine":[],"theirs":[],"past":[],"goals":[],"nextCursor":"'"$cursor"'"}'
                    ;;
                meeting.createWithActions)
                    [ "$(field params.meeting.private)" = false ] || exit 18
                    [ "$(field params.meeting.participants.0)" = "$INVITED" ] || exit 19
                    meeting=$(field params.meeting.id)
                    if [ "$(field params.meeting.body)" = "Mismatched reply" ]; then
                        meeting="$INITIAL"
                    elif [ "$(field params.meeting.body)" = "Delayed reply" ]; then
                        /bin/sleep 0.15
                    fi
                    data='{"meetingId":"'"$meeting"'","actionIds":[]}'
                    ;;
                *) exit 20 ;;
            esac
            printf '{"v":1,"id":"%s","ok":true,"result":%s}\n' "$id" "$data"
        done
        """#
        let client = CoreClient(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                environment: ["INITIAL": initialID.uuidString, "INVITED": invitedID.uuidString])
        let model = MeetingModel(client: client, isPrivate: false)
        await model.loadPeople()
        await model.select(initialID)
        XCTAssertEqual(model.cursor, "initial-agenda")
        XCTAssertEqual(model.people.map(\.id), [initialID])

        let rejected = await model.create(MeetingDraft(body: "Mismatched reply"), invitedPerson: invited)
        XCTAssertFalse(rejected)
        XCTAssertEqual(model.person, initialID)
        XCTAssertEqual(model.cursor, "initial-agenda")

        let created = await model.create(MeetingDraft(body: "Общая встреча"), invitedPerson: invited)
        XCTAssertTrue(created, model.formError ?? "")
        XCTAssertEqual(model.person, invitedID)
        XCTAssertEqual(model.cursor, "invited-agenda")
        XCTAssertEqual(model.peopleCursor, initialID)
        XCTAssertEqual(model.people.map(\.id), [initialID, invitedID])
        await model.loadPeople()
        XCTAssertEqual(model.people.map(\.id), [invitedID, initialID])
        await model.loadPeople(append: true)
        XCTAssertEqual(model.people.map(\.id), [initialID, invitedID])
        XCTAssertEqual(model.people.last?.role, "Уточнённая роль")
        XCTAssertNil(model.peopleCursor)

        let pending = Task { await model.create(MeetingDraft(body: "Delayed reply"), invitedPerson: invited) }
        for _ in 0..<100 {
            if model.busy { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(model.busy)
        model.reset()
        let completedAfterReset = await pending.value
        XCTAssertFalse(completedAfterReset)
        XCTAssertNil(model.person)
        XCTAssertTrue(model.people.isEmpty)
        XCTAssertNil(model.cursor)
        await client.close()
    }

    func testProjectHistoryIncludesMeetingsOfAnyStatusInPublicScope() throws {
        let id = UUID()
        let filters = try XCTUnwrap(RelatedSection.meetings.filters(id: id))
        XCTAssertEqual(filters.kind, "meeting")
        XCTAssertEqual(filters.projectId, id)
        XCTAssertNil(filters.status)
        XCTAssertFalse(filters.isPrivate)
    }
}
