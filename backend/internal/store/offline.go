package store

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// OfflineChange deliberately exposes no visibility, link or owner fields.
type OfflineChange struct {
	Workspace        string
	Database         string
	ID               string
	ExpectedRevision int64
	Kind             string
	Body             string
	DueAt            *time.Time
	Completed        bool
}

func ApplyOffline(ctx context.Context, pool *pgxpool.Pool, change OfflineChange) (Entry, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return Entry{}, err
	}
	defer tx.Rollback(ctx)

	// A restored database may carry the same workspace UUID. Hold the
	// metadata row until the entry, history and completion are committed.
	var matches bool
	err = tx.QueryRow(ctx, `SELECT current_database()::text=$1 AND workspace_id=$2::uuid
		FROM public.trace_meta WHERE singleton AND product='Trace' FOR SHARE`,
		change.Database, change.Workspace).Scan(&matches)
	if err != nil {
		return Entry{}, schemaError(err)
	}
	if !matches {
		return Entry{}, ErrEntryConflict
	}
	var item Entry
	if change.ExpectedRevision == 0 {
		item, err = change.create(ctx, tx)
	} else {
		item, err = updateEntryTx(ctx, tx, change.ID, change.ExpectedRevision, false, false, &change.Completed, "", change.edit)
	}
	if err != nil {
		return Entry{}, err
	}
	if err := CheckEntrySize(item); err != nil {
		return Entry{}, err
	}
	return item, tx.Commit(ctx)
}

func (change OfflineChange) edit(current Entry) (EntryFields, error) {
	if current.Private || current.Kind != change.Kind {
		return EntryFields{}, ErrEntryConflict
	}
	fields := current.EntryFields
	fields.Body, fields.DueAt = change.Body, change.DueAt
	return fields, nil
}

func (change OfflineChange) creationFields() EntryFields {
	return EntryFields{Kind: change.Kind, Body: change.Body, DueAt: change.DueAt, Participants: []string{}}
}

func (change OfflineChange) matchesCreation(current Entry) bool {
	return !current.Private && current.ID == change.ID && (current.DoneAt != nil) == change.Completed &&
		entryFingerprint(current.EntryFields) == entryFingerprint(change.creationFields())
}

func (change OfflineChange) create(ctx context.Context, tx pgx.Tx) (Entry, error) {
	// The normal create retry accepts the original fingerprint even after
	// later edits. Offline replay may acknowledge only the current shared row.
	version, err := createEntryTx(ctx, tx, change.ID, change.creationFields(), false)
	shared := false
	if errors.Is(err, ErrEntryConflict) {
		if err := lockEntry(ctx, tx, change.ID, &shared); err != nil {
			if errors.Is(err, ErrEntryNotFound) {
				return Entry{}, ErrEntryConflict
			}
			return Entry{}, err
		}
		current, err := readEntry(ctx, tx, change.ID, &shared, false)
		if err != nil {
			return Entry{}, err
		}
		if !change.matchesCreation(current) {
			return Entry{}, ErrEntryConflict
		}
		return current, nil
	}
	if err != nil {
		return Entry{}, err
	}
	if change.Completed {
		return updateEntryTx(ctx, tx, change.ID, version.Revision, false, false, &change.Completed, "", nil)
	}
	return readEntry(ctx, tx, change.ID, &shared, false)
}
