package service

import (
	"context"
	"encoding/json"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

type directoryPage[T any] struct {
	Items      []T     `json:"items"`
	NextCursor *string `json:"nextCursor"`
}

func paginateDirectory[T any](items []T, limit int, id func(T) string) (directoryPage[T], error) {
	size, count := 0, 0
	for count < len(items) && count < limit {
		data, err := json.Marshal(items[count])
		if err != nil {
			return directoryPage[T]{}, err
		}
		size += len(data) + 1
		if size > store.MaxEntryResultBytes {
			if count == 0 {
				return directoryPage[T]{}, store.ErrEntryOutput
			}
			break
		}
		count++
	}
	page := directoryPage[T]{Items: items[:count]}
	if count < len(items) {
		last := id(items[count-1])
		page.NextCursor = &last
	}
	return page, nil
}

func (s *Service) directory(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	var result any
	var err error
	if strings.HasPrefix(request.Method, "people.") {
		result, err = s.people(ctx, strings.TrimPrefix(request.Method, "people."), request.Params)
	} else {
		result, err = s.projects(ctx, strings.TrimPrefix(request.Method, "projects."), request.Params)
	}
	return result, recordsProblem(err), false
}

func (s *Service) people(ctx context.Context, method string, params fields) (any, error) {
	if method == "list" {
		filter, err := directoryFilter(params, true)
		if err != nil {
			return nil, err
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		items, err := store.ListPeople(ctx, s.pool, filter)
		if err != nil {
			return nil, err
		}
		return paginateDirectory(items, filter.Limit-1, func(item store.Person) string { return item.ID })
	}
	id, ok := entryID(params["id"])
	if !ok {
		return nil, store.ErrEntryInvalid
	}
	if method == "get" || method == "archive" {
		if len(params) != 1 {
			return nil, store.ErrEntryInvalid
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		if method == "archive" {
			return store.ArchivePerson(ctx, s.pool, id)
		}
		return store.GetPerson(ctx, s.pool, id)
	}
	patch, err := directoryPatch(method, params)
	if err != nil {
		return nil, err
	}
	var name, role, team *string
	for key, raw := range patch {
		switch key {
		case "name":
			value, valid := directoryText(raw, false, 512)
			if !valid {
				return nil, store.ErrEntryInvalid
			}
			name = &value
		case "team":
			value, valid := directoryText(raw, true, 640)
			if !valid || utf8.RuneCountInString(value) > 160 {
				return nil, store.ErrEntryInvalid
			}
			team = &value
		case "role":
			value, valid := directoryText(raw, true, 512)
			if !valid {
				return nil, store.ErrEntryInvalid
			}
			role = &value
		default:
			return nil, store.ErrEntryInvalid
		}
	}
	if method == "create" && name == nil {
		return nil, store.ErrEntryInvalid
	}
	if _, err := s.inspect(ctx); err != nil {
		return nil, err
	}
	if method == "create" {
		item := store.Person{ID: id, Name: *name}
		if team != nil {
			item.Team = *team
		}
		if role != nil {
			item.Role = *role
		}
		return store.CreatePerson(ctx, s.pool, item)
	}
	return store.UpdatePerson(ctx, s.pool, id, name, role, team)
}

func (s *Service) projects(ctx context.Context, method string, params fields) (any, error) {
	if method == "list" {
		filter, err := directoryFilter(params, false)
		if err != nil {
			return nil, err
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		items, err := store.ListProjects(ctx, s.pool, filter)
		if err != nil {
			return nil, err
		}
		return paginateDirectory(items, filter.Limit-1, func(item store.Project) string { return item.ID })
	}
	id, ok := entryID(params["id"])
	if !ok {
		return nil, store.ErrEntryInvalid
	}
	if method == "get" || method == "archive" || method == "summary" {
		if len(params) != 1 {
			return nil, store.ErrEntryInvalid
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		if method == "summary" {
			now, err := s.now()
			if err != nil {
				return nil, err
			}
			return store.GetProjectSummary(ctx, s.pool, id, now.UTC().Truncate(time.Microsecond))
		}
		if method == "archive" {
			return store.ArchiveProject(ctx, s.pool, id)
		}
		return store.GetProject(ctx, s.pool, id)
	}
	patch, err := directoryPatch(method, params)
	if err != nil {
		return nil, err
	}
	var changes []func(*store.Project)
	for key, raw := range patch {
		switch key {
		case "title":
			title, ok := directoryText(raw, false, 512)
			if !ok {
				return nil, store.ErrEntryInvalid
			}
			changes = append(changes, func(p *store.Project) { p.Title = title })
		case "leadId":
			lead, ok := nullableID(raw)
			if !ok {
				return nil, store.ErrEntryInvalid
			}
			changes = append(changes, func(p *store.Project) { p.LeadID = lead })
		case "jiraKey":
			value, ok := nullableDirectoryText(raw, 120)
			if !ok {
				return nil, store.ErrEntryInvalid
			}
			changes = append(changes, func(p *store.Project) { p.JiraKey = value })
		case "state":
			state, ok := stringField(raw)
			if !ok || (state != "planned" && state != "active" && state != "paused" && state != "done") {
				return nil, store.ErrEntryInvalid
			}
			changes = append(changes, func(p *store.Project) { p.State = state })
		case "targetDate":
			value, ok := nullableDirectoryText(raw, 10)
			if !ok {
				return nil, store.ErrEntryInvalid
			}
			if value != nil {
				date, err := time.Parse(time.DateOnly, *value)
				if err != nil || date.Year() < 1 || date.Format(time.DateOnly) != *value {
					return nil, store.ErrEntryInvalid
				}
			}
			changes = append(changes, func(p *store.Project) { p.TargetDate = value })
		default:
			return nil, store.ErrEntryInvalid
		}
	}
	edit := func(item store.Project) store.Project {
		for _, apply := range changes {
			apply(&item)
		}
		return item
	}
	if _, err := s.inspect(ctx); err != nil {
		return nil, err
	}
	if method == "create" {
		item := edit(store.Project{ID: id, State: "active"})
		if item.Title == "" {
			return nil, store.ErrEntryInvalid
		}
		return store.CreateProject(ctx, s.pool, item)
	}
	return store.UpdateProject(ctx, s.pool, id, edit)
}

func directoryPatch(method string, params fields) (fields, error) {
	if method == "create" {
		delete(params, "id")
		return params, nil
	}
	patch, ok := rpc.Object(params["patch"])
	if !ok || len(params) != 2 || len(patch) == 0 {
		return nil, store.ErrEntryInvalid
	}
	return patch, nil
}

func directoryFilter(params fields, people bool) (store.DirectoryFilter, error) {
	filter := store.DirectoryFilter{Limit: 51}
	for name, raw := range params {
		switch name {
		case "limit":
			limit, ok := pageLimit(raw)
			if !ok {
				return filter, store.ErrEntryInvalid
			}
			filter.Limit = limit + 1
		case "cursor":
			id, ok := nullableID(raw)
			if !ok {
				return filter, store.ErrEntryInvalid
			}
			filter.After = id
		case "includeArchived":
			var value *bool
			if json.Unmarshal(raw, &value) != nil || value == nil {
				return filter, store.ErrEntryInvalid
			}
			filter.IncludeArchived = *value
		case "projectId":
			id, ok := entryID(raw)
			if !people || !ok {
				return filter, store.ErrEntryInvalid
			}
			filter.ProjectID = &id
		default:
			return filter, store.ErrEntryInvalid
		}
	}
	return filter, nil
}

func pageLimit(raw json.RawMessage) (int, bool) {
	var limit int
	ok := json.Unmarshal(raw, &limit) == nil && limit >= 1 && limit <= 100
	return limit, ok
}

func directoryText(raw json.RawMessage, allowEmpty bool, maxBytes int) (string, bool) {
	value, ok := stringField(raw)
	value = strings.TrimSpace(value)
	return value, ok && (allowEmpty || value != "") && len(value) <= maxBytes &&
		strings.IndexFunc(value, unicode.IsControl) < 0
}

func nullableDirectoryText(raw json.RawMessage, maxBytes int) (*string, bool) {
	if string(raw) == "null" {
		return nil, true
	}
	value, ok := directoryText(raw, false, maxBytes)
	return &value, ok
}
