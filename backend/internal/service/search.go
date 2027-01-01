package service

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"strings"
	"time"
	"unicode/utf8"

	"local/trace/internal/store"
)

const (
	searchDefaultLimit = 20
	searchMaxLimit     = 50
	searchMaxQuery     = 160
)

type searchInput struct {
	Query         string
	Cursor        string
	Limit         int
	Preview       bool
	IncludeGrowth bool
}

type searchPage struct {
	Items      []store.SearchItem `json:"items"`
	NextCursor string             `json:"nextCursor,omitempty"`
}

func parseSearch(params fields) (searchInput, error) {
	input := searchInput{Limit: searchDefaultLimit}
	query, ok := stringField(params["query"])
	query = strings.TrimSpace(query)
	if !ok || utf8.RuneCountInString(query) > searchMaxQuery || strings.IndexByte(query, 0) != -1 {
		return input, store.ErrEntryInvalid
	}
	input.Query = strings.ToLower(query)
	for name, raw := range params {
		switch name {
		case "query":
		case "preview", "includeGrowth":
			var value *bool
			if json.Unmarshal(raw, &value) != nil || value == nil {
				return input, store.ErrEntryInvalid
			}
			if name == "preview" {
				input.Preview = *value
			} else {
				input.IncludeGrowth = *value
			}
		case "limit":
			limit, ok := pageLimit(raw)
			if !ok || limit > searchMaxLimit {
				return input, store.ErrEntryInvalid
			}
			input.Limit = limit
		case "cursor":
			cursor, err := parsePageCursor(raw)
			if err != nil {
				return input, err
			}
			input.Cursor = cursor
		default:
			return input, store.ErrEntryInvalid
		}
	}
	return input, nil
}

func (s *Service) sharedSearch(ctx context.Context, params fields) (searchPage, error) {
	page := searchPage{Items: []store.SearchItem{}}
	input, err := parseSearch(params)
	if err != nil {
		return page, err
	}
	var after *store.SearchKey

	scope := input.Query
	if input.IncludeGrowth {
		scope = "growth\x00" + scope
	}
	queryHash := sha256.Sum256([]byte(scope))
	if input.Cursor != "" {
		key, err := s.searchCursors.lookup(input.Cursor, queryHash, time.Now())
		if err != nil {
			return page, err
		}
		after = &key
	}
	if input.Query == "" {
		return page, nil
	}
	if err := s.inspectPage(ctx, input.Cursor); err != nil {
		return page, err
	}
	items, err := store.SearchShared(ctx, s.pool, input.Query, after, input.Limit+1, input.Preview, input.IncludeGrowth)
	if err != nil {
		return page, err
	}
	if len(items) > input.Limit {
		items = items[:input.Limit]
		page.NextCursor, err = s.searchCursors.remember(queryHash, items[len(items)-1].Key, time.Now())
		if err != nil {
			return page, err
		}
	}
	page.Items = items
	return page, nil
}
