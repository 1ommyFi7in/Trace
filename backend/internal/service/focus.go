package service

import (
	"context"
	"encoding/json"
	"errors"
	"time"
	_ "time/tzdata"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

type focusScope struct {
	Zone      string
	ProjectID string
	OwnerID   string
}

type focusParams struct {
	Scope  focusScope
	Zone   *time.Location
	Cursor string
	Limit  int
}

type focusPage struct {
	Overdue    []store.Entry `json:"overdue"`
	Today      []store.Entry `json:"today"`
	FollowUp   []store.Entry `json:"followUp"`
	Undated    []store.Entry `json:"undated"`
	NextCursor *string       `json:"nextCursor"`
}

func (s *Service) focus(ctx context.Context, params fields) (any, *rpc.Error, bool) {
	input, err := parseFocus(params)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	query, err := s.focusQuery(input)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	if err := s.inspectPage(ctx, input.Cursor); err != nil {
		return nil, recordsProblem(err), false
	}
	items, err := store.ListFocus(ctx, s.pool, query)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	page, key, err := buildFocusPage(items, input.Limit)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	if key != nil {
		query.After = key
		cursor, err := s.focusCursors.remember(input.Scope, query, time.Now())
		if err != nil {
			return nil, recordsProblem(err), false
		}
		page.NextCursor = &cursor
	}
	return page, nil, false
}

func parseFocus(params fields) (focusParams, error) {
	var input focusParams
	input.Limit = 50
	zone, ok := stringField(params["timeZone"])
	if !ok || zone == "" || zone == "Local" || len(zone) > 128 {
		return input, store.ErrEntryInvalid
	}
	input.Scope.Zone = zone
	location, err := time.LoadLocation(zone)
	if err != nil {
		return input, store.ErrEntryInvalid
	}
	input.Zone = location
	for key, raw := range params {
		switch key {
		case "timeZone":
		case "limit":
			limit, valid := pageLimit(raw)
			if !valid {
				return input, store.ErrEntryInvalid
			}
			input.Limit = limit
		case "cursor":
			cursor, err := parsePageCursor(raw)
			if err != nil {
				return input, err
			}
			input.Cursor = cursor
		case "filters":
			filter, valid := rpc.Object(raw)
			if !valid {
				return input, store.ErrEntryInvalid
			}
			for name, value := range filter {
				id, ok := entryID(value)
				if !ok {
					return input, store.ErrEntryInvalid
				}
				switch name {
				case "projectId":
					input.Scope.ProjectID = id
				case "ownerId":
					input.Scope.OwnerID = id
				default:
					return input, store.ErrEntryInvalid
				}
			}
		default:
			return input, store.ErrEntryInvalid
		}
	}
	return input, nil
}

func (s *Service) focusQuery(input focusParams) (store.FocusQuery, error) {
	if input.Cursor != "" {
		query, err := s.focusCursors.lookup(input.Cursor, input.Scope, time.Now())
		if err != nil {
			return store.FocusQuery{}, err
		}
		query.Limit = input.Limit + 1
		return query, nil
	}
	now, err := s.now()
	if err != nil {
		return store.FocusQuery{}, err
	}
	now = now.UTC().Truncate(time.Microsecond)
	dayEnd, err := nextLocalDay(now, input.Zone)
	if err != nil {
		return store.FocusQuery{}, err
	}
	query := store.FocusQuery{Now: now, DayEnd: dayEnd, Limit: input.Limit + 1}
	if input.Scope.ProjectID != "" {
		query.Filter.ProjectID = &input.Scope.ProjectID
	}
	if input.Scope.OwnerID != "" {
		query.Filter.OwnerID = &input.Scope.OwnerID
	}
	return query, nil
}

// Find the first instant that belongs to the next local date. Walk offset
// transitions instead of assuming that local midnight exists or is unambiguous.
func nextLocalDay(now time.Time, zone *time.Location) (time.Time, error) {
	local := now.In(zone)
	y, m, d := local.Date()
	tomorrow := time.Date(y, m, d+1, 0, 0, 0, 0, time.UTC)
	return firstLocalDate(now, tomorrow, zone)
}

func firstLocalDate(start, civilDate time.Time, zone *time.Location) (time.Time, error) {
	local := start.In(zone)
	for range 16 {
		_, offset := local.Zone()
		candidate := civilDate.Add(-time.Duration(offset) * time.Second)
		if !candidate.After(local) {
			return local.UTC(), nil
		}
		_, transition := local.ZoneBounds()
		if transition.IsZero() || candidate.Before(transition) {
			return candidate, nil
		}
		if !transition.After(local) {
			break
		}
		local = transition.In(zone)
	}
	// A POSIX zone extension can report a year boundary no longer in the
	// future. Search by actual local dates with a bounded UTC window instead.
	isNextDate := func(instant time.Time) bool {
		year, month, day := instant.In(zone).Date()
		return !time.Date(year, month, day, 0, 0, 0, 0, time.UTC).Before(civilDate)
	}
	left := start.UTC()
	for range 288 { // cover up to 72 hours, including a skipped calendar date
		right := left.Add(15 * time.Minute)
		if !isNextDate(right) {
			left = right
			continue
		}
		for right.Sub(left) > time.Nanosecond {
			middle := left.Add(right.Sub(left) / 2)
			if isNextDate(middle) {
				right = middle
			} else {
				left = middle
			}
		}
		return right, nil
	}
	return time.Time{}, errors.New("next local date not found")
}

func buildFocusPage(items []store.FocusItem, limit int) (focusPage, *store.FocusKey, error) {
	page := focusPage{Overdue: []store.Entry{}, Today: []store.Entry{}, FollowUp: []store.Entry{}, Undated: []store.Entry{}}
	groups := []*[]store.Entry{&page.Overdue, &page.Today, &page.FollowUp, &page.Undated}
	total := 0
	for index, item := range items {
		data, err := json.Marshal(item.Entry)
		if err != nil {
			return focusPage{}, nil, err
		}
		total += len(data) + 1
		if index == limit || total > store.MaxEntryResultBytes {
			if index == 0 {
				return focusPage{}, nil, store.ErrEntryOutput
			}
			return page, &items[index-1].Key, nil
		}
		group := groups[item.Key.Group-1]
		*group = append(*group, item.Entry)
	}
	return page, nil, nil
}
