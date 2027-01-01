package service

import (
	"context"
	"encoding/json"
	"net/url"
	"strings"
	"unicode"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func (s *Service) growth(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	result, err := s.growthRequest(ctx, request)
	return result, recordsProblem(err), false
}

func (s *Service) growthRequest(ctx context.Context, request rpc.Request) (any, error) {
	params := request.Params
	if scope, valid := readPrivate(params); !valid || !scope {
		return nil, store.ErrEntryInvalid
	}
	if request.Method == "growth.list" {
		if params["includeArchived"] != nil {
			return nil, store.ErrEntryInvalid
		}
		filter, err := directoryFilter(params, false)
		if err != nil {
			return nil, err
		}
		if _, err = s.inspect(ctx); err != nil {
			return nil, err
		}
		items, err := store.ListGrowth(ctx, s.pool, filter)
		if err != nil {
			return nil, err
		}
		return paginateDirectory(items, filter.Limit-1, func(item store.GrowthRequest) string { return item.ID })
	}
	item, err := parseGrowth(params)
	if err != nil {
		return nil, err
	}
	if _, err = s.inspect(ctx); err != nil {
		return nil, err
	}
	return store.SaveGrowth(ctx, s.pool, item)
}

func parseGrowth(params fields) (store.GrowthRequest, error) {
	var item store.GrowthRequest
	var revision *int64
	id, validID := entryID(params["id"])
	person, validPerson := entryID(params["personId"])
	status, validStatus := stringField(params["status"])
	link, validLink := directoryText(params["link"], true, 2048)
	gradeFrom, validGradeFrom := directoryText(params["gradeFrom"], false, 128)
	gradeTo, validGradeTo := directoryText(params["gradeTo"], false, 128)
	required := len(params)
	for _, field := range []string{"professionFrom", "professionTo"} {
		if raw, present := params[field]; present {
			value, valid := directoryText(raw, true, 512)
			if !valid {
				return item, store.ErrEntryInvalid
			}
			if field == "professionFrom" {
				item.ProfessionFrom = value
			} else {
				item.ProfessionTo = value
			}
			required--
		}
	}
	notes, validNotes := stringField(params["notes"])
	materials, validMaterials := stringField(params["materials"])
	if required != 9 || !validID || !validPerson || !validStatus || !validLink ||
		!validGradeFrom || !validGradeTo ||
		!validNotes || !validMaterials || len(notes) > 16*1024 || len(materials) > 16*1024 ||
		strings.ContainsRune(notes, 0) || strings.ContainsRune(materials, 0) ||
		json.Unmarshal(params["expectedRevision"], &revision) != nil || revision == nil || *revision < 0 {
		return item, store.ErrEntryInvalid
	}
	switch status {
	case "draft", "review", "approved", "declined", "archived":
	default:
		return item, store.ErrEntryInvalid
	}
	if link != "" {
		u, err := url.Parse(link)
		if err != nil || (u.Scheme != "https" && u.Scheme != "http") || u.Hostname() == "" || u.User != nil ||
			strings.IndexFunc(link, unicode.IsSpace) >= 0 || strings.Contains(link, "\\") {
			return item, store.ErrEntryInvalid
		}
	}
	item.ID, item.PersonID = id, person
	item.GradeFrom, item.GradeTo = gradeFrom, gradeTo
	item.Status, item.Link = status, link
	item.Notes, item.Materials, item.Revision = notes, materials, *revision
	return item, nil
}
