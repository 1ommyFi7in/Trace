package service

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"testing"
	"time"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestMeetingScheduledHeader(t *testing.T) {
	for _, value := range []string{`null`, `"2026-03-01T09:15:00+02:00"`, `"invalid"`} {
		params, _ := rpc.Object([]byte(`{"meeting":{"id":"00000000-0000-4000-8000-000000000001",
			"body":"Review","participants":["00000000-0000-4000-8000-000000000002"],"dueAt":` + value + `},"actions":[]}`))
		meeting, _, err := parseMeeting(params)
		switch value {
		case `null`:
			if err != nil || meeting.Fields.DueAt != nil {
				t.Fatal("legacy meeting must have no due date")
			}
		case `"invalid"`:
			if !errors.Is(err, store.ErrEntryInvalid) {
				t.Fatal("invalid date accepted")
			}
		default:
			if err != nil || meeting.Fields.DueAt == nil || meeting.Fields.DueAt.Format(time.RFC3339) != "2026-03-01T07:15:00Z" {
				t.Fatal("scheduled meeting date lost")
			}
		}
	}
}

func TestMeetingCalendarBoundsAndCursor(t *testing.T) {
	_, from, until, err := localMonths(2026, time.March, 1, json.RawMessage(`"Europe/Berlin"`))
	if err != nil || from.Format(time.RFC3339) != "2026-02-28T23:00:00Z" || until.Format(time.RFC3339) != "2026-03-31T22:00:00Z" {
		t.Fatal("incorrect DST bounds")
	}
	scope := calendarScope{Year: 2026, Month: time.March, Zone: "Europe/Berlin", Workspace: "demo"}
	cursor := calendarCursor{Scope: scope, At: from, ID: "00000000-0000-4000-8000-000000000001"}
	token := func() json.RawMessage {
		data, _ := json.Marshal(cursor)
		return json.RawMessage(`"` + base64.RawURLEncoding.EncodeToString(data) + `"`)
	}
	if key := parseCalendarCursor(token(), scope, from, until); key == nil || key.ID != cursor.ID || !key.Time.Equal(from) {
		t.Fatal("valid start cursor refused")
	}
	cursor.At = until
	if parseCalendarCursor(token(), scope, from, until) != nil {
		t.Fatal("end of month included")
	}
	cursor.At = from
	cursor.Scope.Workspace = "other"
	if parseCalendarCursor(token(), scope, from, until) != nil {
		t.Fatal("different workspace accepted")
	}
}
