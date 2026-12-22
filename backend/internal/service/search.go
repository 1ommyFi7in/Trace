package service

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"strings"
	"time"
	"unicode/utf8"

	"local/trace/internal/store"
)

const (
	searchDefaultLimit = 20
	searchMaxLimit     = 50
	searchMaxQuery     = 160
	searchCursorLimit  = 128
	searchCursorTTL    = 10 * time.Minute
)

type searchInput struct {
	Query  string
	Cursor string
	Limit  int
}

type searchCursor struct {
	QueryHash [sha256.Size]byte
	Workspace string
	Key       store.SearchKey
	Expires   time.Time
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
		case "limit":
			limit, ok := pageLimit(raw)
			if !ok || limit > searchMaxLimit {
				return input, store.ErrEntryInvalid
			}
			input.Limit = limit
		case "cursor":
			if string(raw) == "null" {
				continue
			}
			cursor, ok := stringField(raw)
			if !ok || len(cursor) != 22 {
				return input, store.ErrEntryInvalid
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
	var cursor searchCursor
	queryHash := sha256.Sum256([]byte(input.Query))
	if input.Cursor != "" {
		var ok bool
		cursor, ok = s.searchCursors[input.Cursor]
		if !ok || cursor.QueryHash != queryHash || !cursor.Expires.After(time.Now()) {
			return page, store.ErrEntryInvalid
		}
		after = &cursor.Key
	}
	if input.Query == "" {
		return page, nil
	}
	metadata, err := s.inspect(ctx)
	if err != nil {
		return page, err
	}
	if after != nil && cursor.Workspace != metadata.Workspace {
		return page, store.ErrEntryInvalid
	}
	items, err := store.SearchShared(ctx, s.pool, input.Query, after, input.Limit+1)
	if err != nil {
		return page, err
	}
	if len(items) > input.Limit {
		items = items[:input.Limit]
		page.NextCursor, err = s.rememberSearchCursor(queryHash, metadata.Workspace, items[len(items)-1].Key)
		if err != nil {
			return page, err
		}
	}
	page.Items = items
	return page, nil
}

func (s *Service) rememberSearchCursor(queryHash [sha256.Size]byte, workspace string, key store.SearchKey) (string, error) {
	var token [16]byte
	if _, err := rand.Read(token[:]); err != nil {
		return "", err
	}
	now := time.Now()
	var oldest string
	for token, cursor := range s.searchCursors {
		if !cursor.Expires.After(now) {
			delete(s.searchCursors, token)
		} else if oldest == "" || cursor.Expires.Before(s.searchCursors[oldest].Expires) {
			oldest = token
		}
	}
	if len(s.searchCursors) >= searchCursorLimit {
		delete(s.searchCursors, oldest)
	}
	if s.searchCursors == nil {
		s.searchCursors = make(map[string]searchCursor)
	}
	value := base64.RawURLEncoding.EncodeToString(token[:])
	s.searchCursors[value] = searchCursor{
		QueryHash: queryHash, Workspace: workspace, Key: key, Expires: now.Add(searchCursorTTL),
	}
	return value, nil
}
