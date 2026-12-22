package store

import (
	"context"
	"errors"
	"slices"

	"github.com/jackc/pgx/v5"
)

func sameID(a, b *string) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	return *a == *b
}

func checkActivePerson(ctx context.Context, tx pgx.Tx, id *string) error {
	return checkActiveLink(ctx, tx, id, `SELECT 1 FROM public.people
		WHERE id=$1::uuid AND archived_at IS NULL FOR SHARE`)
}

func checkActiveLink(ctx context.Context, tx pgx.Tx, id *string, query string) error {
	if id == nil {
		return nil
	}
	var one int
	err := tx.QueryRow(ctx, query, id).Scan(&one)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrEntryInvalid
	}
	return err
}

func checkEntryLinks(ctx context.Context, tx pgx.Tx, previous, new EntryFields) error {
	// Acquire the project lock before person locks, also used by project updates.
	if !sameID(previous.ProjectID, new.ProjectID) {
		if err := checkActiveLink(ctx, tx, new.ProjectID, `SELECT 1 FROM public.projects
			WHERE id=$1::uuid AND archived_at IS NULL FOR SHARE`); err != nil {
			return err
		}
	}
	var people []string
	if !sameID(previous.OwnerID, new.OwnerID) && new.OwnerID != nil {
		people = append(people, *new.OwnerID)
	}
	for _, person := range new.Participants {
		if _, present := slices.BinarySearch(previous.Participants, person); !present {
			people = append(people, person)
		}
	}
	if len(people) == 0 {
		return nil
	}
	slices.Sort(people)
	people = slices.Compact(people)
	rows, err := tx.Query(ctx, `SELECT p.id FROM public.people p
		WHERE p.id=ANY($1::text[]::uuid[]) AND p.archived_at IS NULL
		ORDER BY p.id FOR SHARE`, people)
	if err != nil {
		return err
	}
	defer rows.Close()
	count := 0
	for rows.Next() {
		count++
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if len(people) != count {
		return ErrEntryInvalid
	}
	return nil
}

func lockParents(ctx context.Context, tx pgx.Tx) error {
	// One transaction-scoped lock per database serializes changes to parent edges.
	// Each recursive read starts after acquiring it, including changes on other rows.
	_, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(748854284,6)")
	return err
}

func checkParent(ctx context.Context, tx pgx.Tx, child string, parent *string, private bool) error {
	if parent == nil {
		return nil
	}
	var valid bool
	err := tx.QueryRow(ctx, `WITH RECURSIVE ancestors(id,parent_id) AS (
		SELECT e.id,e.parent_id FROM public.entries e WHERE e.id=$1::uuid AND ($3 OR NOT e.private)
		UNION
		SELECT e.id,e.parent_id FROM public.entries e JOIN ancestors a ON e.id=a.parent_id
	)
	SELECT EXISTS(SELECT 1 FROM ancestors WHERE parent_id IS NULL)
	       AND NOT EXISTS(SELECT 1 FROM ancestors WHERE id=$2::uuid)`, parent, child, private).Scan(&valid)
	if err != nil {
		return err
	}
	if !valid {
		return ErrEntryInvalid
	}
	return nil
}
