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
	ProjectID   *string
	PersonID    *string
}

// Apply the same visibility and relationship rules to the list and both
// phases of preview/export, including participants of a parent meeting.
const quarterWhere = ` FROM public.entries e
	WHERE e.created_at >= $1 AND e.created_at < $2 AND e.private=$3
	  AND ($4::uuid IS NULL OR e.project_id=$4)
	  AND ($5::uuid IS NULL OR e.owner_id=$5 OR EXISTS (
		  SELECT 1 FROM public.participants ep WHERE ep.entry_id=e.id AND ep.person_id=$5
	  ) OR EXISTS (
		  SELECT 1 FROM public.entries parent JOIN public.participants ep ON ep.entry_id=parent.id
		  WHERE parent.id=e.parent_id AND parent.kind='meeting' AND parent.private=e.private AND ep.person_id=$5
	  ))`

func ListQuarter(ctx context.Context, pool *pgxpool.Pool, q QuarterFilter, after *EntryCursor, limit int) ([]Entry, error) {
	var at *time.Time
	var id *string
	if after != nil {
		at, id = &after.Time, &after.ID
	}
	rows, err := pool.Query(ctx, "SELECT "+fmt.Sprintf(entryColumns, "$3::boolean")+quarterWhere+`
		  AND ($6::timestamptz IS NULL OR (e.created_at,e.id)<($6,$7::uuid))
		ORDER BY e.created_at DESC,e.id DESC LIMIT $8`,
		q.From, q.Until, q.Private, q.ProjectID, q.PersonID, at, id, limit)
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
	rows, err := tx.Query(ctx, "SELECT e.id"+quarterWhere+`
		AND e.id=ANY($6::text[]::uuid[]) ORDER BY e.id FOR SHARE OF e`,
		q.From, q.Until, q.Private, q.ProjectID, q.PersonID, ids)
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
	if q.PersonID != nil {
		// Inherited membership can change on the parent without bumping a
		// child's revision. Lock the parents before the final scope check.
		_, err = tx.Exec(ctx, `SELECT parent.id FROM public.entries parent
			JOIN public.entries child ON parent.id=child.parent_id
			WHERE child.id=ANY($1::text[]::uuid[]) AND parent.private=$2 AND parent.kind='meeting'
			ORDER BY parent.id FOR SHARE OF parent`, ids, q.Private)
		if err != nil {
			return err
		}
	}
	itemsRows, err := tx.Query(ctx, "SELECT "+fmt.Sprintf(entryColumns, "$3::boolean")+quarterWhere+`
		AND e.id=ANY($6::text[]::uuid[]) ORDER BY e.created_at DESC,e.id DESC`,
		q.From, q.Until, q.Private, q.ProjectID, q.PersonID, ids)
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
