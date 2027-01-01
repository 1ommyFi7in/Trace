package store

import (
	"context"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"local/trace/internal/searchquery"
)

type SearchKey struct {
	Rank    int
	Score   float32
	Ordinal int
	ID      string
}

type SearchItem struct {
	ID        string         `json:"id"`
	Type      string         `json:"type"`
	Title     string         `json:"title"`
	Subtitle  string         `json:"subtitle"`
	Kind      string         `json:"kind,omitempty"`
	Completed bool           `json:"completed"`
	Preview   *SearchPreview `json:"preview,omitempty"`
	Key       SearchKey      `json:"-"`
}

type SearchPreview struct {
	Text    string       `json:"text"`
	Related []SearchLink `json:"related"`
}

type SearchLink struct {
	ID    string `json:"id"`
	Type  string `json:"type"`
	Title string `json:"title"`
}

// SearchShared keeps filtering, ranking, snippets and keyset paging in PostgreSQL.
func SearchShared(ctx context.Context, pool *pgxpool.Pool, query string, after *SearchKey, limit int, preview, includeGrowth bool) ([]SearchItem, error) {
	q := searchquery.ParseWithGrowth(query, includeGrowth)
	if q.Text == "" {
		return []SearchItem{}, nil
	}
	key := SearchKey{}
	var afterID *string
	if after != nil {
		key = *after
		afterID = &key.ID
	}

	// Plan against these values, so PostgreSQL can remove unused branches
	// and choose an index for rare terms without a generic plan for all terms.
	statement := sharedSearchSQL
	if includeGrowth && (q.Target == searchquery.All || q.Target == searchquery.Growth) {
		statement = growthSearchSQL
		if preview {
			statement = growthSearchPreviewSQL
		}
	} else if preview {
		statement = sharedSearchPreviewSQL
	}
	rows, err := pool.Query(ctx, statement, pgx.QueryExecModeExec,
		q.Text, q.Phrases, q.Exclude, q.Russian, q.English, int32(q.Target), q.Kind,
		key.Rank, key.Score, key.Ordinal, afterID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := make([]SearchItem, 0, limit)
	for rows.Next() {
		var item SearchItem
		fields := []any{&item.ID, &item.Type, &item.Title, &item.Subtitle, &item.Kind, &item.Completed,
			&item.Key.Rank, &item.Key.Score, &item.Key.Ordinal}
		if preview {
			fields = append(fields, &item.Preview)
		}
		err := rows.Scan(fields...)
		if err != nil {
			return nil, err
		}
		item.Key.ID = item.ID
		items = append(items, item)
	}
	return items, rows.Err()
}
