package service

import (
	"encoding/json"
	"testing"
	"time"

	"local/trace/internal/store"
)

func TestNextLocalDayAcrossTransitions(t *testing.T) {
	for _, tc := range []struct{ zone, now, end string }{
		{"America/New_York", "2026-03-08T05:00:00Z", "2026-03-09T04:00:00Z"},  // 23-hour day
		{"America/New_York", "2026-11-01T04:00:00Z", "2026-11-02T05:00:00Z"},  // 25-hour day
		{"America/Sao_Paulo", "2018-11-03T19:00:00Z", "2018-11-04T03:00:00Z"}, // midnight skipped
		{"Pacific/Apia", "2011-12-29T15:00:00Z", "2011-12-30T10:00:00Z"},      // a date skipped
		{"UTC", "2027-01-01T23:59:59.999999Z", "2027-01-02T00:00:00Z"},
		{"America/New_York", "2040-12-31T12:00:00Z", "2041-01-01T05:00:00Z"}, // non-advancing POSIX bound
	} {
		t.Run(tc.zone+"/"+tc.now, func(t *testing.T) {
			zone, err := time.LoadLocation(tc.zone)
			if err != nil {
				t.Fatal(err)
			}
			now, err := time.Parse(time.RFC3339Nano, tc.now)
			if err != nil {
				t.Fatal(err)
			}
			got, err := nextLocalDay(now, zone)
			if err != nil || got.Format(time.RFC3339Nano) != tc.end {
				t.Fatalf("next day starts at %s, want %s: %v", got, tc.end, err)
			}
		})
	}
}

func TestFocusCursorKeepsCalendarAndRejectsOtherScopes(t *testing.T) {
	start := time.Date(2027, 1, 1, 23, 59, 0, 0, time.UTC)
	s := Service{now: func() (time.Time, error) { return start, nil }}
	input, err := parseFocus(fields{"timeZone": json.RawMessage(`"UTC"`)})
	if err != nil {
		t.Fatal(err)
	}
	initial, err := s.focusQuery(input)
	if err != nil {
		t.Fatal(err)
	}
	initial.After = &store.FocusKey{Group: 2, At: &start, ID: "00000000-0000-4000-8000-000000000001"}
	cursor, err := s.focusCursors.remember(input.Scope, initial, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	input.Cursor = cursor
	input.Limit = 7
	s.now = func() (time.Time, error) { return start.Add(2 * time.Hour), nil }
	continuation, err := s.focusQuery(input)
	if err != nil || !continuation.Now.Equal(initial.Now) || !continuation.DayEnd.Equal(initial.DayEnd) || continuation.After != initial.After || continuation.Limit != 8 {
		t.Fatal("cursor did not preserve the original calendar")
	}
	input.Scope.OwnerID = "00000000-0000-4000-8000-000000000002"
	if _, err := s.focusQuery(input); err == nil {
		t.Fatal("cursor accepted with a different owner filter")
	}
}
