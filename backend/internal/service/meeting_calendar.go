package service

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"time"

	"local/trace/internal/store"
)

type calendarPage struct {
	Items      []store.CalendarMeeting `json:"items"`
	NextCursor *string                 `json:"nextCursor"`
}

type calendarScope struct {
	Year      int
	Month     time.Month
	Zone      string
	Workspace string
}

type calendarCursor struct {
	Scope calendarScope
	At    time.Time
	ID    string
}

func (s *Service) meetingCalendar(ctx context.Context, params fields) (calendarPage, error) {
	var page calendarPage
	var scope calendarScope
	if json.Unmarshal(params["year"], &scope.Year) != nil || scope.Year < 1 || scope.Year > 9999 ||
		json.Unmarshal(params["month"], &scope.Month) != nil || scope.Month < 1 || scope.Month > 12 {
		return page, store.ErrEntryInvalid
	}
	zone, from, until, err := localMonths(scope.Year, scope.Month, 1, params["timeZone"])
	if err != nil {
		return page, err
	}
	scope.Zone = zone.String()
	limit := 50
	for key, raw := range params {
		switch key {
		case "year", "month", "timeZone", "cursor":
		case "limit":
			var valid bool
			if limit, valid = pageLimit(raw); !valid {
				return page, store.ErrEntryInvalid
			}
		default:
			return page, store.ErrEntryInvalid
		}
	}
	metadata, err := s.inspect(ctx)
	if err != nil {
		return page, err
	}
	scope.Workspace = metadata.Workspace
	var after *store.EntryCursor
	if raw, ok := params["cursor"]; ok && string(raw) != "null" {
		after = parseCalendarCursor(raw, scope, from, until)
		if after == nil {
			return page, store.ErrEntryInvalid
		}
	}
	items, err := store.ListCalendarMeetings(ctx, s.pool, from, until, after, limit+1)
	if err != nil {
		return page, err
	}
	if len(items) > limit {
		items = items[:limit]
		last := items[limit-1]
		data, err := json.Marshal(calendarCursor{Scope: scope, At: last.At, ID: last.ID})
		if err != nil {
			return page, err
		}
		token := base64.RawURLEncoding.EncodeToString(data)
		page.NextCursor = &token
	}
	page.Items = items
	// Even escaped control characters in 100 pairs of 160-character fields fit the RPC budget.
	data, err := json.Marshal(page)
	if err != nil || len(data) > store.MaxEntryResultBytes {
		return calendarPage{}, store.ErrEntryOutput
	}
	return page, nil
}

func parseCalendarCursor(raw json.RawMessage, scope calendarScope, from, until time.Time) *store.EntryCursor {
	token, ok := stringField(raw)
	if !ok || len(token) > 512 {
		return nil
	}
	data, err := base64.RawURLEncoding.DecodeString(token)
	var cursor calendarCursor
	if err != nil || json.Unmarshal(data, &cursor) != nil || cursor.Scope != scope ||
		!uuidPattern.MatchString(cursor.ID) || cursor.At.Before(from) || !cursor.At.Before(until) {
		return nil
	}
	return &store.EntryCursor{Time: cursor.At, ID: cursor.ID}
}
