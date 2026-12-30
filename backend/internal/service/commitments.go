package service

import (
	"context"
	"time"

	"local/trace/internal/store"
)

type historyPage struct {
	Items      []store.CommitmentEvent `json:"items"`
	NextCursor string                  `json:"nextCursor,omitempty"`
}

func (s *Service) entryHistory(ctx context.Context, params fields) (historyPage, error) {
	var page historyPage
	id, valid := entryID(params["id"])
	if !valid {
		return page, store.ErrEntryInvalid
	}
	limit := 50
	var token string
	var before int64
	for name, raw := range params {
		switch name {
		case "id":
		case "limit":
			if limit, valid = pageLimit(raw); !valid {
				return page, store.ErrEntryInvalid
			}
		case "cursor":
			var err error
			token, err = parsePageCursor(raw)
			if err != nil {
				return page, err
			}
			if token != "" {
				before, err = s.historyCursors.lookup(token, id, time.Now())
				if err != nil {
					return page, err
				}
			}
		default:
			return page, store.ErrEntryInvalid
		}
	}
	if err := s.inspectPage(ctx, token); err != nil {
		return page, err
	}
	items, err := store.CommitmentHistory(ctx, s.pool, id, before, limit+1)
	if err != nil {
		return page, err
	}
	count, err := boundedPageCount(items, limit)
	if err != nil {
		return page, err
	}
	page.Items = items[:count]
	if count < len(items) {
		page.NextCursor, err = s.historyCursors.remember(id, items[count-1].Revision, time.Now())
	}
	return page, err
}

type commitmentStatsPage struct {
	Items []store.CommitmentStat `json:"items"`
}

func (s *Service) commitmentStats(ctx context.Context, params fields) (commitmentStatsPage, error) {
	var page commitmentStatsPage
	ids, valid := participantIDs(params["ids"])
	// 64 results of at most 2,000 Unicode scalars fit the protocol frame,
	// including JSON escapes and per-item metadata.
	if !valid || len(params) != 1 || len(ids) == 0 || len(ids) > 64 {
		return page, store.ErrEntryInvalid
	}
	if _, err := s.inspect(ctx); err != nil {
		return page, err
	}
	items, err := store.CommitmentStats(ctx, s.pool, ids)
	if err != nil {
		return page, err
	}
	if n, err := boundedPageCount(items, len(items)); err != nil || n != len(items) {
		return page, store.ErrEntryOutput
	}
	page.Items = items
	return page, nil
}
