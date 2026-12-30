package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

type MeetingEntry struct {
	ID     string      `json:"id"`
	Fields EntryFields `json:"fields"`
}

type MeetingUpdate struct {
	ID               string    `json:"id"`
	ExpectedRevision int64     `json:"expectedRevision"`
	DueAt            time.Time `json:"dueAt"`
}

type MeetingReview struct {
	Decisions []MeetingEntry  `json:"decisions,omitempty"`
	Updates   []MeetingUpdate `json:"updates,omitempty"`
}

type MeetingResult struct {
	DecisionIDs []string `json:"decisionIds,omitempty"`
	UpdatedIDs  []string `json:"updatedIds,omitempty"`
	MeetingID   string   `json:"meetingId"`
	ActionIDs   []string `json:"actionIds"`
}

// Only report whether the batch may proceed. Never load the stored entry bodies.
// For CLI retries CreateMeeting still checks the original transaction fingerprint.
func MeetingImportConflict(ctx context.Context, pool *pgxpool.Pool, ids []string, private, allowReplay bool) (bool, error) {
	var conflict bool
	err := pool.QueryRow(ctx, `SELECT EXISTS (
		SELECT 1 FROM public.entries
		WHERE id = ANY($1::uuid[]) AND (NOT $2::boolean OR private <> $3::boolean)
	)`, ids, allowReplay, private).Scan(&conflict)
	return conflict, err
}

func CreateMeeting(ctx context.Context, pool *pgxpool.Pool, meeting MeetingEntry, actions []MeetingEntry, review MeetingReview) (MeetingResult, error) {
	result := MeetingResult{MeetingID: meeting.ID, ActionIDs: make([]string, 0, len(actions))}
	for _, action := range actions {
		result.ActionIDs = append(result.ActionIDs, action.ID)
	}
	for _, decision := range review.Decisions {
		result.DecisionIDs = append(result.DecisionIDs, decision.ID)
	}
	for _, change := range review.Updates {
		result.UpdatedIDs = append(result.UpdatedIDs, change.ID)
	}
	// Empty optional slices must preserve the digest of existing clients.
	data, err := json.Marshal(struct {
		Meeting MeetingEntry   `json:"meeting"`
		Actions []MeetingEntry `json:"actions"`
		MeetingReview
	}{meeting, actions, review})
	if err != nil {
		return MeetingResult{}, err
	}
	digest := sha256.Sum256(data)
	fingerprint := hex.EncodeToString(digest[:])
	key := "system.meeting.create." + meeting.ID

	tx, err := pool.Begin(ctx)
	if err != nil {
		return MeetingResult{}, err
	}
	defer tx.Rollback(ctx)
	if len(actions)+len(review.Decisions)+len(review.Updates) != 0 {
		if err := lockParents(ctx, tx); err != nil {
			return MeetingResult{}, err
		}
	}
	inserted, err := tx.Exec(ctx, `INSERT INTO public.preferences(key,value)
		VALUES ($1,to_jsonb($2::text)) ON CONFLICT (key) DO NOTHING`, key, fingerprint)
	if err != nil {
		return MeetingResult{}, err
	}
	if inserted.RowsAffected() == 0 {
		var stored string
		if err := tx.QueryRow(ctx, "SELECT value #>> '{}' FROM public.preferences WHERE key=$1", key).
			Scan(&stored); err != nil {
			return MeetingResult{}, err
		}
		if stored != fingerprint {
			return MeetingResult{}, ErrEntryConflict
		}
		return result, nil
	}
	if _, err := createEntryTx(ctx, tx, meeting.ID, meeting.Fields, false); err != nil {
		return MeetingResult{}, err
	}
	for _, entry := range actions {
		if _, err := createEntryTx(ctx, tx, entry.ID, entry.Fields, false); err != nil {
			return MeetingResult{}, err
		}
	}
	for _, decision := range review.Decisions {
		if _, err := createEntryTx(ctx, tx, decision.ID, decision.Fields, false); err != nil {
			return MeetingResult{}, err
		}
	}
	for _, change := range review.Updates {
		_, err := updateEntryTx(ctx, tx, change.ID, change.ExpectedRevision, meeting.Fields.Private, false, nil, "",
			func(old Entry) (EntryFields, error) {
				if old.DoneAt != nil || (old.Kind != "action" && old.Kind != "waiting") ||
					!sameID(old.ProjectID, meeting.Fields.ProjectID) || sameInstant(old.DueAt, &change.DueAt) {
					return EntryFields{}, ErrEntryInvalid
				}
				fields := old.EntryFields
				fields.DueAt = &change.DueAt
				return fields, nil
			})
		if err != nil {
			return MeetingResult{}, err
		}
	}
	return result, tx.Commit(ctx)
}

type AgendaCursor struct {
	Group int       `json:"group"`
	Time  time.Time `json:"time"`
	ID    string    `json:"id"`
}

type AgendaItem struct {
	Entry Entry
	Group int
}

type agendaScanner struct {
	row   rowScanner
	group *int
}

func (s agendaScanner) Scan(dst ...any) error {
	return s.row.Scan(append(dst, s.group)...)
}

var agendaSQL = fmt.Sprintf(`
	WITH related AS (
		SELECT e.id, e.kind, e.owner_id, e.done_at, e.created_at
		FROM public.entries e
		WHERE e.private=$2 AND e.kind IN ('action','waiting','meeting','goal')
		  AND (
			e.owner_id=$1::uuid OR EXISTS (
				SELECT 1 FROM public.participants p WHERE p.entry_id=e.id AND p.person_id=$1
			) OR EXISTS (
				SELECT 1 FROM public.entries parent JOIN public.participants pp ON pp.entry_id=parent.id
				WHERE parent.id=e.parent_id AND parent.kind='meeting' AND parent.private=$2 AND pp.person_id=$1
			)
		  )
	), agenda AS (
		SELECT id, created_at,
			CASE WHEN kind IN ('action','waiting') AND done_at IS NULL AND owner_id IS NULL THEN 1
				 WHEN kind IN ('action','waiting') AND done_at IS NULL AND owner_id=$1 THEN 2
				 WHEN kind='meeting' OR (kind IN ('action','waiting') AND done_at IS NOT NULL) THEN 3
				 WHEN kind='goal' THEN 4 END AS bucket
		FROM related
	), page AS MATERIALIZED (
		SELECT id,created_at,bucket FROM agenda WHERE bucket IS NOT NULL
		  AND ($3::integer IS NULL OR bucket>$3 OR (bucket=$3 AND (created_at,id)<($4::timestamptz,$5::uuid)))
		ORDER BY bucket,created_at DESC,id DESC LIMIT $6
	)
	SELECT %s,page.bucket FROM page JOIN public.entries e ON e.id=page.id
	ORDER BY page.bucket,page.created_at DESC,page.id DESC`, fmt.Sprintf(entryColumns, "$2::boolean"))

func ListAgenda(ctx context.Context, pool *pgxpool.Pool, person string, private bool, after *AgendaCursor, limit int) ([]AgendaItem, error) {
	var exists int
	if err := pool.QueryRow(ctx, "SELECT 1 FROM public.people WHERE id=$1::uuid", person).Scan(&exists); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, ErrEntryNotFound
		}
		return nil, err
	}
	var bucket *int
	var at *time.Time
	var id *string
	if after != nil {
		bucket, at, id = &after.Group, &after.Time, &after.ID
	}
	rows, err := pool.Query(ctx, agendaSQL, person, private, bucket, at, id, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]AgendaItem, 0, limit)
	for rows.Next() {
		var item AgendaItem
		item.Entry, err = scanEntry(agendaScanner{row: rows, group: &item.Group})
		if err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}
