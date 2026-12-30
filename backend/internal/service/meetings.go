package service

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"strings"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

type agendaPage struct {
	Mine       []store.Entry `json:"mine"`
	Theirs     []store.Entry `json:"theirs"`
	Past       []store.Entry `json:"past"`
	Goals      []store.Entry `json:"goals"`
	NextCursor *string       `json:"nextCursor"`
}

func (s *Service) meetings(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	if request.Method == "meeting.importConflict" {
		result, err := s.meetingImportConflict(ctx, request.Params)
		return result, recordsProblem(err), false
	}
	if request.Method == "meeting.calendar" {
		result, err := s.meetingCalendar(ctx, request.Params)
		return result, recordsProblem(err), false
	}
	if request.Method == "meeting.agenda" {
		result, err := s.agenda(ctx, request.Params)
		return result, recordsProblem(err), false
	}
	decisions, updates := request.Params["decisions"], request.Params["updates"]
	delete(request.Params, "decisions")
	delete(request.Params, "updates")
	meeting, actions, err := parseMeeting(request.Params)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	extra, err := parseMeetingReview(meeting, actions, decisions, updates)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	if _, err := s.inspect(ctx); err != nil {
		return nil, recordsProblem(err), false
	}
	result, err := store.CreateMeeting(ctx, s.pool, meeting, actions, extra)
	return result, recordsProblem(err), false
}

func (s *Service) meetingImportConflict(ctx context.Context, params fields) (bool, error) {
	ids, valid := participantIDs(params["ids"])
	var private, allowReplay *bool
	if len(params) != 3 || !valid || len(ids) == 0 ||
		json.Unmarshal(params["private"], &private) != nil || private == nil ||
		json.Unmarshal(params["allowReplay"], &allowReplay) != nil || allowReplay == nil {
		return false, store.ErrEntryInvalid
	}
	if _, err := s.inspect(ctx); err != nil {
		return false, err
	}
	return store.MeetingImportConflict(ctx, s.pool, ids, *private, *allowReplay)
}

func parseMeeting(params fields) (store.MeetingEntry, []store.MeetingEntry, error) {
	var meeting store.MeetingEntry
	if len(params) != 2 {
		return meeting, nil, store.ErrEntryInvalid
	}
	header, ok := rpc.Object(params["meeting"])
	if !ok {
		return meeting, nil, store.ErrEntryInvalid
	}
	for key := range header {
		switch key {
		case "id", "body", "participants", "projectId", "private", "dueAt", "durationMinutes", "meetingType":
		default:
			return meeting, nil, store.ErrEntryInvalid
		}
	}
	meeting.ID, ok = entryID(header["id"])
	if !ok {
		return meeting, nil, store.ErrEntryInvalid
	}
	delete(header, "id")
	var err error
	meeting.Fields, err = applyPatch(store.EntryFields{Kind: "meeting", Participants: []string{}}, header)
	if err != nil || len(meeting.Fields.Participants) == 0 {
		return meeting, nil, store.ErrEntryInvalid
	}
	var raws []json.RawMessage
	if json.Unmarshal(params["actions"], &raws) != nil || raws == nil {
		return meeting, nil, store.ErrEntryInvalid
	}
	actions := make([]store.MeetingEntry, 0, len(raws))
	seen := map[string]bool{meeting.ID: true}
	for _, raw := range raws {
		action, ok := rpc.Object(raw)
		if !ok {
			return meeting, nil, store.ErrEntryInvalid
		}
		for key := range action {
			switch key {
			case "id", "body", "kind", "ownerId", "participants", "dueAt", "followUpAt", "durationMinutes":
			default:
				return meeting, nil, store.ErrEntryInvalid
			}
		}
		id, ok := entryID(action["id"])
		if !ok || seen[id] {
			return meeting, nil, store.ErrEntryInvalid
		}
		seen[id] = true
		delete(action, "id")
		fields, err := applyPatch(store.EntryFields{Kind: "action", ParentID: &meeting.ID,
			ProjectID: meeting.Fields.ProjectID, Private: meeting.Fields.Private, Participants: []string{}}, action)
		if err != nil || (fields.Kind != "action" && fields.Kind != "waiting") {
			return meeting, nil, store.ErrEntryInvalid
		}
		actions = append(actions, store.MeetingEntry{ID: id, Fields: fields})
	}
	return meeting, actions, nil
}

func (s *Service) agenda(ctx context.Context, params fields) (agendaPage, error) {
	var page agendaPage
	person, valid := entryID(params["personId"])
	private, scoped := readPrivate(params)
	if !valid || !scoped {
		return page, store.ErrEntryInvalid
	}
	limit := 50
	var cursor *store.AgendaCursor
	for key, raw := range params {
		switch key {
		case "personId":
		case "limit":
			if limit, valid = pageLimit(raw); !valid {
				return page, store.ErrEntryInvalid
			}
		case "cursor":
			if string(raw) != "null" {
				cursor = parseAgendaCursor(raw)
				if cursor == nil {
					return page, store.ErrEntryInvalid
				}
			}
		default:
			return page, store.ErrEntryInvalid
		}
	}
	if _, err := s.inspect(ctx); err != nil {
		return page, err
	}
	items, err := store.ListAgenda(ctx, s.pool, person, private, cursor, limit+1)
	if err != nil {
		return page, err
	}
	page = agendaPage{Mine: []store.Entry{}, Theirs: []store.Entry{}, Past: []store.Entry{}, Goals: []store.Entry{}}
	sections := []*[]store.Entry{&page.Mine, &page.Theirs, &page.Past, &page.Goals}
	size := 0
	for index, item := range items {
		data, err := json.Marshal(item.Entry)
		if err != nil {
			return agendaPage{}, err
		}
		size += len(data) + 1
		if index == limit || size > store.MaxEntryResultBytes {
			if index == 0 {
				return agendaPage{}, store.ErrEntryOutput
			}
			last := items[index-1]
			data, _ := json.Marshal(store.AgendaCursor{Group: last.Group, Time: last.Entry.CreatedAt, ID: last.Entry.ID})
			cursor := base64.RawURLEncoding.EncodeToString(data)
			page.NextCursor = &cursor
			break
		}
		group := sections[item.Group-1]
		*group = append(*group, item.Entry)
	}
	return page, nil
}

func parseAgendaCursor(raw json.RawMessage) *store.AgendaCursor {
	value, ok := stringField(raw)
	if !ok || len(value) > 180 {
		return nil
	}
	data, err := base64.RawURLEncoding.DecodeString(value)
	var cursor store.AgendaCursor
	if err != nil || json.Unmarshal(data, &cursor) != nil || cursor.Group < 1 || cursor.Group > 4 ||
		cursor.Time.IsZero() || !uuidPattern.MatchString(cursor.ID) {
		return nil
	}
	cursor.ID = strings.ToLower(cursor.ID)
	return &cursor
}
