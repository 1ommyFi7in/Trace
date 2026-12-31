package service

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

var uuidPattern = regexp.MustCompile(`^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$`)

type fields = map[string]json.RawMessage

type entryPage struct {
	Items      []store.Entry `json:"items"`
	NextCursor *string       `json:"nextCursor"`
}

func (s *Service) entries(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	result, err := s.entryRequest(ctx, request)
	return result, recordsProblem(err), false
}

func recordsProblem(err error) *rpc.Error {
	if err == nil {
		return nil
	}
	var problem rpc.Error
	switch {
	case errors.Is(err, store.ErrEntryInvalid):
		problem = rpc.Error{Code: "VALIDATION", Message: "Проверьте текст, поля записи и связанные объекты."}
	case errors.Is(err, store.ErrEntryNotFound):
		problem = rpc.Error{Code: "NOT_FOUND", Message: "Запись не найдена."}
	case errors.Is(err, store.ErrEntryConflict):
		problem = rpc.Error{Code: "CONFLICT", Message: "Запись уже существует или была изменена."}
	case errors.Is(err, store.ErrSchema):
		problem = rpc.Error{Code: "INCOMPATIBLE_SCHEMA", Message: "Схема хранилища несовместима."}
	case errors.Is(err, store.ErrEntryOutput):
		problem = rpc.Error{Code: "IO", Message: "Запись превышает ограничение объёма ответа."}
	default:
		problem = rpc.Error{Code: "DB_UNAVAILABLE", Message: "Не удалось обратиться к PostgreSQL.", Retryable: true}
	}
	return &problem
}

func (s *Service) entryRequest(ctx context.Context, request rpc.Request) (any, error) {
	params := request.Params
	switch request.Method {
	case "entries.create":
		id, ok := entryID(params["id"])
		if !ok || params["goalResult"] != nil {
			return nil, store.ErrEntryInvalid
		}
		delete(params, "id")
		body, err := applyPatch(store.EntryFields{Participants: []string{}}, params)
		if err != nil {
			return nil, err
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		return store.CreateEntry(ctx, s.pool, id, body)
	case "entries.list":
		filter, cursor, limit, err := parseList(params)
		if err != nil {
			return nil, err
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		items, err := store.ListEntries(ctx, s.pool, filter, cursor, limit+1)
		if err != nil {
			return nil, err
		}
		return makeEntryPage(items, limit)
	case "entries.commitmentStats":
		return s.commitmentStats(ctx, params)
	case "entries.history":
		return s.entryHistory(ctx, params)
	case "entries.get":
		id, ok := entryID(params["id"])
		private, valid := readPrivate(params)
		if !ok || !valid || len(params) != 1 {
			return nil, store.ErrEntryInvalid
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		item, err := store.GetEntry(ctx, s.pool, id, private)
		if err != nil {
			return nil, err
		}
		return boundedEntry(item)
	default:
		return s.changeEntry(ctx, request.Method, params)
	}
}

func (s *Service) changeEntry(ctx context.Context, method string, params fields) (any, error) {
	id, valid := entryID(params["id"])
	private, scoped := readPrivate(params)
	var revision int64
	if !valid || !scoped || json.Unmarshal(params["expectedRevision"], &revision) != nil || revision < 1 {
		return nil, store.ErrEntryInvalid
	}
	var edit func(store.Entry) (store.EntryFields, error)
	var done *bool
	var result string
	var changeParent bool
	if method == "entries.update" {
		patch, ok := rpc.Object(params["patch"])
		if !ok || len(patch) == 0 || len(params) != 3 || (!private && patch["goalResult"] != nil) {
			return nil, store.ErrEntryInvalid
		}
		_, changeParent = patch["parentId"]
		edit = func(old store.Entry) (store.EntryFields, error) { return applyPatch(old.EntryFields, patch) }
	} else {
		complete := method == "entries.complete"
		if raw, present := params["result"]; present && complete && !private {
			value, ok := stringField(raw)
			result = canonicalEntrySource(value)
			if !ok || result == "" || utf8.RuneCountInString(result) > 2000 || strings.ContainsRune(result, 0) {
				return nil, store.ErrEntryInvalid
			}
			delete(params, "result")
		}
		if len(params) != 2 {
			return nil, store.ErrEntryInvalid
		}
		done = &complete
	}
	if _, err := s.inspect(ctx); err != nil {
		return nil, err
	}
	item, err := store.UpdateEntry(ctx, s.pool, id, revision, private, changeParent, done, result, edit)
	if err != nil {
		return nil, err
	}
	return boundedEntry(item)
}

func readPrivate(params fields) (bool, bool) {
	raw, found := params["private"]
	if !found {
		return false, true
	}
	delete(params, "private")
	var value *bool
	if json.Unmarshal(raw, &value) != nil || value == nil {
		return false, false
	}
	return *value, true
}

func validEntryBody(body string) bool {
	return body != "" && len(body) <= 16*1024 && !strings.ContainsRune(body, 0)
}

func applyPatch(input store.EntryFields, patch fields) (store.EntryFields, error) {
	originalKind := input.Kind
	wasPersonalGoal := input.Private && input.Kind == "goal"
	for name, raw := range patch {
		var ok bool
		switch name {
		case "kind":
			input.Kind, ok = stringField(raw)
			ok = ok && validKind(input.Kind)
		case "body":
			input.Body, ok = stringField(raw)
			input.Body = canonicalEntrySource(input.Body)
		case "private":
			var value *bool
			ok = json.Unmarshal(raw, &value) == nil && value != nil
			if ok {
				input.Private = *value
			}
		case "projectId":
			input.ProjectID, ok = nullableID(raw)
		case "ownerId":
			input.OwnerID, ok = nullableID(raw)
		case "parentId":
			input.ParentID, ok = nullableID(raw)
		case "dueAt":
			input.DueAt, ok = nullableTime(raw)
		case "followUpAt":
			input.FollowUpAt, ok = nullableTime(raw)
		case "participants":
			input.Participants, ok = participantIDs(raw)
		case "durationMinutes":
			input.DurationMinutes = nil
			ok = json.Unmarshal(raw, &input.DurationMinutes) == nil &&
				(input.DurationMinutes == nil || (*input.DurationMinutes >= 1 && *input.DurationMinutes <= 10080))
		case "meetingType":
			input.MeetingType = nil
			ok = json.Unmarshal(raw, &input.MeetingType) == nil &&
				(input.MeetingType == nil || slices.Contains([]string{"oneOnOne", "project", "retro", "planning"}, *input.MeetingType))
		case "goalResult":
			input.GoalResult, ok = goalResultField(raw)
		}
		if !ok {
			return store.EntryFields{}, store.ErrEntryInvalid
		}
	}
	if !validEntryBody(input.Body) ||
		!validKind(input.Kind) || (input.Kind == "waiting" && input.OwnerID == nil) ||
		((input.Kind == "feedback" || input.Kind == "goal") && !input.Private) {
		return store.EntryFields{}, store.ErrEntryInvalid
	}
	// Only retain a duration across edits with the same meaning. A meeting
	// length is not an effort estimate when converting it into a task.
	if input.Kind != "meeting" {
		if patch["meetingType"] != nil && input.MeetingType != nil {
			return store.EntryFields{}, store.ErrEntryInvalid
		}
		input.MeetingType = nil
	}
	if input.Kind != "meeting" && input.Kind != "action" && input.Kind != "waiting" {
		if patch["durationMinutes"] != nil && input.DurationMinutes != nil {
			return store.EntryFields{}, store.ErrEntryInvalid
		}
		input.DurationMinutes = nil
	} else if (originalKind == "meeting") != (input.Kind == "meeting") && patch["durationMinutes"] == nil {
		input.DurationMinutes = nil
	}
	personalGoal := input.Private && input.Kind == "goal"
	if !personalGoal && (input.GoalResult != nil || (patch["goalResult"] != nil && !wasPersonalGoal)) {
		return store.EntryFields{}, store.ErrEntryInvalid
	}
	return input, nil
}

func goalResultField(raw json.RawMessage) (*string, bool) {
	if string(raw) == "null" {
		return nil, true
	}
	value, ok := stringField(raw)
	value = canonicalEntrySource(value)
	if !ok || value == "" || len(value) > 16*1024 || strings.ContainsRune(value, 0) {
		return nil, false
	}
	return &value, true
}

func canonicalEntrySource(source string) string {
	for remaining := source; remaining != ""; {
		line, rest, _ := strings.Cut(remaining, "\n")
		if strings.TrimSpace(line) != "" {
			for column, char := range line {
				if char == '\t' || (char == ' ' && column == 3) {
					return remaining
				}
				if char != ' ' {
					break
				}
			}
			break
		}
		remaining = rest
	}
	return strings.TrimSpace(source)
}

func validKind(kind string) bool {
	switch kind {
	case "inbox", "action", "waiting", "decision", "meeting", "feedback", "risk", "goal":
		return true
	}
	return false
}

func stringField(raw json.RawMessage) (string, bool) {
	var value *string
	if json.Unmarshal(raw, &value) != nil || value == nil {
		return "", false
	}
	return *value, true
}

func entryID(raw json.RawMessage) (string, bool) {
	value, ok := stringField(raw)
	return strings.ToLower(value), ok && uuidPattern.MatchString(value)
}

func nullableID(raw json.RawMessage) (*string, bool) {
	if string(raw) == "null" {
		return nil, true
	}
	id, ok := entryID(raw)
	return &id, ok
}

func nullableTime(raw json.RawMessage) (*time.Time, bool) {
	if string(raw) == "null" {
		return nil, true
	}
	value, ok := stringField(raw)
	if !ok {
		return nil, false
	}
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil || parsed.Year() < 1 || parsed.UTC().Year() < 1 || parsed.UTC().Year() > 9999 {
		return nil, false
	}
	at := parsed.Truncate(time.Microsecond).UTC()
	return &at, true
}

func participantIDs(raw json.RawMessage) ([]string, bool) {
	var values []string
	if json.Unmarshal(raw, &values) != nil || values == nil {
		return nil, false
	}
	for i := range values {
		if !uuidPattern.MatchString(values[i]) {
			return nil, false
		}
		values[i] = strings.ToLower(values[i])
	}
	slices.Sort(values)
	return values, len(slices.Compact(slices.Clone(values))) == len(values)
}

func parseList(params fields) (store.EntryFilter, *store.EntryCursor, int, error) {
	var filter store.EntryFilter
	var cursor *store.EntryCursor
	limit := 50
	for key, raw := range params {
		switch key {
		case "limit":
			if json.Unmarshal(raw, &limit) != nil || string(raw) == "null" || limit < 1 || limit > 100 {
				return filter, nil, 0, store.ErrEntryInvalid
			}
		case "cursor":
			if string(raw) != "null" {
				cursor = decodeCursor(raw)
				if cursor == nil {
					return filter, nil, 0, store.ErrEntryInvalid
				}
			}
		case "filters":
			nested, ok := rpc.Object(raw)
			if !ok || !parseEntryFilter(&filter, nested) {
				return filter, nil, 0, store.ErrEntryInvalid
			}
		default:
			return filter, nil, 0, store.ErrEntryInvalid
		}
	}
	return filter, cursor, limit, nil
}

func parseEntryFilter(filter *store.EntryFilter, params fields) bool {
	for name, raw := range params {
		switch name {
		case "inboxGroup":
			value, ok := stringField(raw)
			if !ok || (value != "unassigned" && value != "attachments") {
				return false
			}
			filter.InboxGroup = value
		case "meetingItems":
			value, ok := stringField(raw)
			if !ok || (value != "agreements" && value != "decisions") {
				return false
			}
			filter.MeetingItems = value
		case "kind":
			kind, ok := stringField(raw)
			if !ok || !validKind(kind) {
				return false
			}
			filter.Kind = &kind
		case "projectId":
			id, ok := entryID(raw)
			if !ok {
				return false
			}
			filter.ProjectID = &id
		case "ownerId":
			id, ok := entryID(raw)
			if !ok {
				return false
			}
			filter.OwnerID = &id
		case "personId":
			id, ok := entryID(raw)
			if !ok {
				return false
			}
			filter.PersonID = &id
		case "status":
			status, ok := stringField(raw)
			if !ok || (status != "open" && status != "completed") {
				return false
			}
			completed := status == "completed"
			filter.Completed = &completed
		case "private":
			var value *bool
			if json.Unmarshal(raw, &value) != nil || value == nil {
				return false
			}
			filter.Private = *value
		default:
			return false
		}
	}
	return true
}

func decodeCursor(raw json.RawMessage) *store.EntryCursor {
	value, ok := stringField(raw)
	if !ok || len(value) > 160 {
		return nil
	}
	data, err := base64.RawURLEncoding.DecodeString(value)
	var pair []json.RawMessage
	if err != nil || json.Unmarshal(data, &pair) != nil || len(pair) != 2 {
		return nil
	}
	at, ok := nullableTime(pair[0])
	id, valid := entryID(pair[1])
	if !ok || at == nil || !valid {
		return nil
	}
	return &store.EntryCursor{Time: *at, ID: id}
}

func boundedEntry(item store.Entry) (store.Entry, error) {
	return item, store.CheckEntrySize(item)
}

func boundedPageCount[T any](items []T, limit int) (int, error) {
	size := 0
	count := 0
	for count < len(items) && count < limit {
		data, err := json.Marshal(items[count])
		if err != nil {
			return 0, err
		}
		size += len(data) + 1
		if size > store.MaxEntryResultBytes {
			if count == 0 {
				return 0, store.ErrEntryOutput
			}
			break
		}
		count++
	}
	return count, nil
}

func makeEntryPage(items []store.Entry, limit int) (entryPage, error) {
	count, err := boundedPageCount(items, limit)
	if err != nil {
		return entryPage{}, err
	}
	page := entryPage{Items: items[:count]}
	if count < len(items) {
		last := items[count-1]
		data, _ := json.Marshal([2]string{last.CreatedAt.Format(time.RFC3339Nano), last.ID})
		cursor := base64.RawURLEncoding.EncodeToString(data)
		page.NextCursor = &cursor
	}
	return page, nil
}
