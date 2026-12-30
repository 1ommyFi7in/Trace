package service

import (
	"encoding/json"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

// Optional batches share the meeting's scope. An existing item can only
// receive a new deadline. Its source, assignee and text remain unchanged.
func parseMeetingReview(meeting store.MeetingEntry, actions []store.MeetingEntry, decisions, updates json.RawMessage) (store.MeetingReview, error) {
	var review store.MeetingReview
	seen := map[string]bool{meeting.ID: true}
	for _, a := range actions {
		seen[a.ID] = true
	}
	for i, raw := range []json.RawMessage{decisions, updates} {
		if raw == nil {
			continue
		}
		var rows []json.RawMessage
		if json.Unmarshal(raw, &rows) != nil || rows == nil || len(rows) > 1024 {
			return review, store.ErrEntryInvalid
		}
		for _, row := range rows {
			values, ok := rpc.Object(row)
			id, valid := entryID(values["id"])
			if !ok || !valid || seen[id] {
				return review, store.ErrEntryInvalid
			}
			seen[id] = true
			if i == 0 {
				if len(values) != 2 || values["body"] == nil {
					return review, store.ErrEntryInvalid
				}
				item, err := applyPatch(store.EntryFields{Kind: "decision", ParentID: &meeting.ID,
					Private: meeting.Fields.Private, ProjectID: meeting.Fields.ProjectID, Participants: []string{}},
					fields{"body": values["body"]})
				if err != nil {
					return review, err
				}
				review.Decisions = append(review.Decisions, store.MeetingEntry{ID: id, Fields: item})
				continue
			}
			dueAt, valid := nullableTime(values["dueAt"])
			var revision int64
			if len(values) != 3 || !valid || dueAt == nil || meeting.Fields.ProjectID == nil ||
				json.Unmarshal(values["expectedRevision"], &revision) != nil || revision < 1 {
				return review, store.ErrEntryInvalid
			}
			review.Updates = append(review.Updates, store.MeetingUpdate{ID: id, ExpectedRevision: revision, DueAt: *dueAt})
		}
	}
	return review, nil
}
