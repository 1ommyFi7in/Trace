package store

import (
	"context"

	"github.com/jackc/pgx/v5/pgxpool"
)

type SearchKey struct {
	Rank    int
	Ordinal int
	ID      string
}

type SearchItem struct {
	ID        string    `json:"id"`
	Type      string    `json:"type"`
	Title     string    `json:"title"`
	Subtitle  string    `json:"subtitle"`
	Kind      string    `json:"kind,omitempty"`
	Completed bool      `json:"completed"`
	Key       SearchKey `json:"-"`
}

// SearchShared keeps all matching, ordering and paging in PostgreSQL. The
// built-in UTF-8 collation supplies locale-independent Unicode simple casing
// and preserves character offsets for snippets. strpos treats input literally.
func SearchShared(ctx context.Context, pool *pgxpool.Pool, query string, after *SearchKey, limit int) ([]SearchItem, error) {
	key := SearchKey{}
	var afterID *string
	if after != nil {
		key = *after
		afterID = &key.ID
	}

	// OFFSET 0 keeps each stage from being flattened into its consumers. The
	// stages stream rows, so each field's fold, hit position and rank can be
	// reused in filtering, cursor comparison and sorting without a staging table.
	rows, err := pool.Query(ctx, `
		WITH candidates AS (
			SELECT id, 1 AS ordinal, 'person' AS type, name AS title, role AS subtitle,
			       '' AS kind, false AS completed
			FROM public.people WHERE archived_at IS NULL
			UNION ALL
			SELECT id, 2, 'project', title, coalesce(jira_key, ''), '', false
			FROM public.projects WHERE archived_at IS NULL
			UNION ALL
			SELECT id, 3, 'entry', CASE WHEN NOT private THEN body END, '', kind, done_at IS NOT NULL
			FROM public.entries WHERE NOT private
		), folded AS (
			SELECT candidates.*,
			       lower(title COLLATE pg_catalog.pg_c_utf8) AS primary_text,
			       lower(subtitle COLLATE pg_catalog.pg_c_utf8) AS secondary_text
			FROM candidates
			OFFSET 0
		), hits AS (
			SELECT folded.*,
			       strpos(primary_text, $1) AS primary_pos,
			       strpos(secondary_text, $1) AS secondary_pos
			FROM folded
			OFFSET 0
		), ranked AS (
			SELECT id, ordinal, type, title, subtitle, kind, completed, primary_pos,
			       CASE
			         WHEN primary_text = $1 OR secondary_text = $1 THEN 0
			         WHEN primary_pos = 1 THEN 1
			         WHEN secondary_pos = 1 THEN 2
			         WHEN primary_pos > 0 THEN 3
			         ELSE 4
			       END AS rank
			FROM hits
			WHERE primary_pos > 0 OR secondary_pos > 0
			OFFSET 0
		), page AS (
			SELECT *, greatest(1, primary_pos - 48) AS snippet_start
			FROM ranked
			WHERE $4::uuid IS NULL OR (rank, ordinal, id) > ($2, $3, $4::uuid)
			ORDER BY rank, ordinal, id
			LIMIT $5
		)
		SELECT id::text, type,
		       CASE WHEN ordinal = 3 THEN
		         CASE WHEN snippet_start > 1 THEN '…' ELSE '' END
		         || substring(title FROM snippet_start FOR 240)
		         || CASE WHEN length(substring(title FROM snippet_start FOR 241)) = 241
		                 THEN '…' ELSE '' END
		       ELSE left(title, 512) END,
		       left(subtitle, 512), kind, completed, rank, ordinal
		FROM page
		ORDER BY rank, ordinal, page.id`, query, key.Rank, key.Ordinal, afterID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := make([]SearchItem, 0, limit)
	for rows.Next() {
		var item SearchItem
		err := rows.Scan(&item.ID, &item.Type, &item.Title, &item.Subtitle, &item.Kind, &item.Completed,
			&item.Key.Rank, &item.Key.Ordinal)
		if err != nil {
			return nil, err
		}
		item.Key.ID = item.ID
		items = append(items, item)
	}
	return items, rows.Err()
}
