package store

import (
	"context"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type QuarterFilter struct {
	From, Until time.Time
	Private     bool
}

func ListQuarter(ctx context.Context, pool *pgxpool.Pool, q QuarterFilter, after *EntryCursor, limit int) ([]Entry, error) {
	var at *time.Time
	var id *string
	if after != nil {
		at, id = &after.Time, &after.ID
	}
	rows, err := pool.Query(ctx, "SELECT "+fmt.Sprintf(entryColumns, "$3::boolean")+`
		FROM public.entries e WHERE e.created_at >= $1 AND e.created_at < $2 AND e.private=$3
		  AND ($4::timestamptz IS NULL OR (e.created_at,e.id)<($4,$5::uuid))
		ORDER BY e.created_at DESC,e.id DESC LIMIT $6`, q.From, q.Until, q.Private, at, id, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]Entry, 0, limit)
	for rows.Next() {
		item, err := scanEntry(rows)
		if err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

// WithQuarterEntries holds a visibility lock on every selected entry while use
// renders or publishes the document. No private row is selected by a public query.
func WithQuarterEntries(ctx context.Context, pool *pgxpool.Pool, q QuarterFilter, ids []string, use func([]Entry) error) error {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	// Take locks before projecting optional fields. A new statement sees the
	// committed values after acquiring all locks, including a goal result.
	rows, err := tx.Query(ctx, `SELECT id FROM public.entries
		WHERE created_at >= $1 AND created_at < $2 AND private=$3 AND id=ANY($4::text[]::uuid[])
		ORDER BY id FOR SHARE`, q.From, q.Until, q.Private, ids)
	if err != nil {
		return err
	}
	count := 0
	for rows.Next() {
		count++
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	if count != len(ids) {
		return ErrEntryNotFound
	}
	itemsRows, err := tx.Query(ctx, "SELECT "+fmt.Sprintf(entryColumns, "$2::boolean")+`
		FROM public.entries e WHERE e.id=ANY($1::text[]::uuid[]) AND e.private=$2
		ORDER BY e.created_at DESC,e.id DESC`, ids, q.Private)
	if err != nil {
		return err
	}
	defer itemsRows.Close()
	items := make([]Entry, 0, len(ids))
	for itemsRows.Next() {
		item, err := scanEntry(itemsRows)
		if err != nil {
			return err
		}
		items = append(items, item)
	}
	if err := itemsRows.Err(); err != nil {
		return err
	}
	if len(items) != len(ids) {
		return ErrEntryNotFound
	}
	return use(items)
}
