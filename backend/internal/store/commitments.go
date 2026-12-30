package store

import (
	"context"
	"fmt"
	"math"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

type CommitmentEvent struct {
	Revision       int64      `json:"revision"`
	At             time.Time  `json:"at"`
	Event          string     `json:"event"`
	FromDueAt      *time.Time `json:"fromDueAt,omitempty"`
	DueAt          *time.Time `json:"dueAt,omitempty"`
	FromFollowUpAt *time.Time `json:"fromFollowUpAt,omitempty"`
	FollowUpAt     *time.Time `json:"followUpAt,omitempty"`
	FromOwnerID    *string    `json:"fromOwnerId,omitempty"`
	OwnerID        *string    `json:"ownerId,omitempty"`
	Result         string     `json:"result,omitempty"`
}

func (item Entry) sharedCommitment() bool {
	return !item.Private && (item.Kind == "action" || item.Kind == "waiting")
}

func historyPrefix(id string) string { return "system.entries.history." + id + "." }

// Fixed-width revision keys permit a backwards scan of the preferences index.
func historyKey(prefix string, revision int64) string {
	return fmt.Sprintf("%s%019d", prefix, revision)
}

func sameInstant(a, b *time.Time) bool {
	return a == b || a != nil && b != nil && a.Equal(*b)
}

// Called only for a newly persisted revision, inside its write transaction.
func recordCommitment(ctx context.Context, tx pgx.Tx, previous *Entry, item Entry, result string) error {
	known := previous != nil && previous.sharedCommitment()
	prefix := historyPrefix(item.ID)
	if !item.sharedCommitment() {
		if !item.Private || previous == nil || previous.Private {
			return nil
		}
		// Leaving the shared scope ends this history. A later return starts
		// from public fields alone, without any values from the private period.
		_, err := tx.Exec(ctx, `DELETE FROM public.preferences
			WHERE key BETWEEN $1 AND $2 AND starts_with(key, $1)`, prefix, historyKey(prefix, math.MaxInt64))
		return err
	}
	event := CommitmentEvent{
		Revision: item.Revision, At: item.UpdatedAt, Event: "created",
		DueAt: item.DueAt, FollowUpAt: item.FollowUpAt, OwnerID: item.OwnerID, Result: result,
	}
	if known {
		event.FromDueAt, event.FromFollowUpAt, event.FromOwnerID = previous.DueAt, previous.FollowUpAt, previous.OwnerID
		switch {
		case item.DoneAt != nil && previous.DoneAt == nil:
			event.Event = "completed"
		case item.DoneAt == nil && previous.DoneAt != nil:
			event.Event = "reopened"
		case item.Kind != previous.Kind || !sameID(previous.OwnerID, item.OwnerID) ||
			!sameInstant(previous.DueAt, item.DueAt) || !sameInstant(previous.FollowUpAt, item.FollowUpAt):
			event.Event = "changed"
		default:
			return nil
		}
	}
	_, err := tx.Exec(ctx, `INSERT INTO public.preferences(key,value) VALUES ($1,$2::jsonb)`,
		historyKey(prefix, item.Revision), event)
	return err
}

// Read visibility and history from one PostgreSQL snapshot. The left join
// distinguishes an older entry without history from a hidden or missing entry.
func CommitmentHistory(ctx context.Context, pool *pgxpool.Pool, id string, before int64, limit int) ([]CommitmentEvent, error) {
	prefix := historyPrefix(id)
	last := int64(math.MaxInt64)
	if before > 0 {
		last = before - 1
	}
	rows, err := pool.Query(ctx, `SELECT p.value FROM public.entries e
		LEFT JOIN (SELECT key,value FROM public.preferences
			WHERE key BETWEEN $2 AND $3 AND starts_with(key, $2) ORDER BY key DESC LIMIT $4) p ON true
		WHERE e.id=$1::uuid AND NOT e.private AND e.kind IN ('action','waiting')
		ORDER BY p.key DESC`, id, prefix, historyKey(prefix, last), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]CommitmentEvent, 0, limit)
	found := false
	for rows.Next() {
		found = true
		var event *CommitmentEvent
		if err := rows.Scan(&event); err != nil {
			return nil, err
		}
		if event != nil {
			items = append(items, *event)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	if !found {
		return nil, ErrEntryNotFound
	}
	return items, nil
}

type CompletionSnapshot struct {
	OwnerID *string    `json:"ownerId,omitempty"`
	DueAt   *time.Time `json:"dueAt,omitempty"`
}

type CommitmentStat struct {
	ID            string              `json:"id"`
	Revision      int64               `json:"revision"`
	Postponements int                 `json:"postponements"`
	Result        string              `json:"result,omitempty"`
	Completion    *CompletionSnapshot `json:"completion,omitempty"`
}

// One snapshot and one round trip per batch, even for long histories.
// Ignore missing, personal and other types uniformly.
func CommitmentStats(ctx context.Context, pool *pgxpool.Pool, ids []string) ([]CommitmentStat, error) {
	rows, err := pool.Query(ctx, `
		WITH requested AS (
			SELECT id, revision, done_at IS NOT NULL AS done, $2::text || id::text || '.' AS prefix
			FROM public.entries WHERE id = ANY($1::uuid[]) AND NOT private AND kind IN ('action','waiting')
		)
		SELECT e.id::text, e.revision, e.done, p.value
		FROM requested e LEFT JOIN public.preferences p
		  ON p.key BETWEEN e.prefix AND e.prefix || $3::text AND starts_with(p.key, e.prefix)
		ORDER BY e.id, p.key DESC`, ids, "system.entries.history.", historyKey("", math.MaxInt64))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]CommitmentStat, 0, len(ids))
	for rows.Next() {
		var item CommitmentStat
		var done bool
		var event *CommitmentEvent
		if err := rows.Scan(&item.ID, &item.Revision, &done, &event); err != nil {
			return nil, err
		}
		if len(items) == 0 || items[len(items)-1].ID != item.ID {
			items = append(items, item)
		}
		if event == nil || event.Revision > item.Revision {
			continue
		}
		current := &items[len(items)-1]
		if event.FromDueAt != nil && event.DueAt != nil && event.DueAt.After(*event.FromDueAt) {
			current.Postponements++
		}
		if done && current.Completion == nil && event.Event == "completed" {
			current.Result = event.Result
			current.Completion = &CompletionSnapshot{OwnerID: event.OwnerID, DueAt: event.DueAt}
		}
	}
	return items, rows.Err()
}
