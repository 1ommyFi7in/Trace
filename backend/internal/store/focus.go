package store

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type FocusFilter struct {
	ProjectID *string
	OwnerID   *string
}

type FocusKey struct {
	Group int
	At    *time.Time
	ID    string
}

type FocusItem struct {
	Entry Entry
	Key   FocusKey
}

type FocusQuery struct {
	Now    time.Time
	DayEnd time.Time
	Filter FocusFilter
	After  *FocusKey
	Limit  int
}

// Select only eligible rows, calculate priority once and fetch large DTO fields
// and participants only for the selected page.
var focusSQL = fmt.Sprintf(`
	WITH candidates AS (
		SELECT e.id,
			CASE WHEN e.due_at < $1 THEN 1
				 WHEN e.due_at < $2 THEN 2
				 WHEN e.follow_up_at <= $1 THEN 3
				 ELSE 4 END AS bucket,
			CASE WHEN e.due_at < $2 THEN e.due_at
				 WHEN e.follow_up_at <= $1 THEN e.follow_up_at
				 ELSE NULL END AS sort_at
		FROM public.entries e
		WHERE e.kind IN ('action','waiting') AND e.done_at IS NULL AND NOT e.private
		  AND ($3::uuid IS NULL OR e.project_id=$3)
		  AND ($4::uuid IS NULL OR e.owner_id=$4)
		  AND (e.due_at < $2 OR e.follow_up_at <= $1 OR (e.due_at IS NULL AND e.follow_up_at IS NULL))
	), page AS MATERIALIZED (
		SELECT id,bucket,sort_at FROM candidates
		WHERE $5::integer IS NULL OR
			(bucket,COALESCE(sort_at,'-infinity'::timestamptz),id) >
			($5,COALESCE($6::timestamptz,'-infinity'::timestamptz),$7::uuid)
		ORDER BY bucket,sort_at,id
		LIMIT $8
	)
	SELECT %s,page.bucket,page.sort_at
	FROM page JOIN public.entries e ON e.id=page.id
	ORDER BY page.bucket,page.sort_at,page.id`, fmt.Sprintf(entryColumns, "false"))

func (q FocusQuery) args() []any {
	var group *int
	var at *time.Time
	var id *string
	if q.After != nil {
		group, at, id = &q.After.Group, q.After.At, &q.After.ID
	}
	return []any{q.Now, q.DayEnd, q.Filter.ProjectID, q.Filter.OwnerID, group, at, id, q.Limit}
}

type focusScanner struct {
	row rowScanner
	key *FocusKey
}

func (s focusScanner) Scan(dst ...any) error {
	return s.row.Scan(append(dst, &s.key.Group, &s.key.At)...)
}

func ListFocus(ctx context.Context, pool *pgxpool.Pool, q FocusQuery) ([]FocusItem, error) {
	rows, err := pool.Query(ctx, focusSQL, q.args()...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]FocusItem, 0, q.Limit)
	for rows.Next() {
		var item FocusItem
		item.Entry, err = scanEntry(focusScanner{row: rows, key: &item.Key})
		if err != nil {
			return nil, err
		}
		item.Key.ID = item.Entry.ID
		items = append(items, item)
	}
	return items, rows.Err()
}

func ExplainFocus(ctx context.Context, pool *pgxpool.Pool, q FocusQuery) (json.RawMessage, error) {
	var data []byte
	err := pool.QueryRow(ctx, "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) "+focusSQL, q.args()...).Scan(&data)
	return json.RawMessage(data), err
}
