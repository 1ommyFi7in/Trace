package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

var (
	ErrEntryNotFound = errors.New("entry not found")
	ErrEntryConflict = errors.New("entry conflict")
	ErrEntryInvalid  = errors.New("invalid entry")
	ErrEntryOutput   = errors.New("entry response too large")
)

// Leave space for the protocol envelope and cursor.
const MaxEntryResultBytes = (1 << 20) - 8192

type EntryFields struct {
	Kind            string     `json:"kind"`
	Body            string     `json:"body"`
	ProjectID       *string    `json:"projectId"`
	OwnerID         *string    `json:"ownerId"`
	Participants    []string   `json:"participants"`
	DueAt           *time.Time `json:"dueAt"`
	FollowUpAt      *time.Time `json:"followUpAt"`
	Private         bool       `json:"private"`
	ParentID        *string    `json:"parentId,omitempty"`
	GoalResult      *string    `json:"-"`
	DurationMinutes *int       `json:"durationMinutes,omitempty"`
	MeetingType     *string    `json:"meetingType,omitempty"`
}

type Entry struct {
	EntryFields
	ID              string     `json:"id"`
	ParentID        *string    `json:"parentId"`
	DoneAt          *time.Time `json:"doneAt"`
	CreatedAt       time.Time  `json:"createdAt"`
	UpdatedAt       time.Time  `json:"updatedAt"`
	Revision        int64      `json:"revision"`
	GoalResult      *string    `json:"goalResult,omitempty"`
	AttachmentCount int        `json:"attachmentCount,omitempty"`
}

type EntryVersion struct {
	ID       string `json:"id"`
	Revision int64  `json:"revision"`
}

type EntryCursor struct {
	Time time.Time
	ID   string
}

type EntryFilter struct {
	InboxGroup   string
	MeetingItems string
	Kind         *string
	Completed    *bool
	Private      bool
	ProjectID    *string
	PersonID     *string
	OwnerID      *string
}

const entryColumns = `
	e.id::text, e.kind, e.body, e.project_id::text, e.owner_id::text,
	CASE WHEN (NOT e.private OR NOT %[1]s) AND EXISTS (
		SELECT 1 FROM public.entries parent WHERE parent.id=e.parent_id AND parent.private
	) THEN NULL ELSE e.parent_id::text END, e.parent_id::text,
	e.private, e.due_at, e.follow_up_at, e.done_at, e.created_at, e.updated_at, e.revision,
	ARRAY(SELECT p.person_id::text FROM public.participants p WHERE p.entry_id=e.id ORDER BY p.person_id),
	CASE WHEN %[1]s AND e.private AND e.kind='goal' THEN (
		SELECT p.value #>> '{}' FROM public.preferences p WHERE p.key='system.entries.goalResult.' || e.id::text
	) END, e.duration_minutes, e.meeting_type,
    (SELECT count(*) FROM public.attachments a WHERE a.entry_id=e.id)`

type rowScanner interface {
	Scan(...any) error
}

func scanEntry(row rowScanner) (Entry, error) {
	var e Entry
	if err := row.Scan(&e.ID, &e.Kind, &e.Body, &e.ProjectID, &e.OwnerID, &e.ParentID, &e.EntryFields.ParentID, &e.Private,
		&e.DueAt, &e.FollowUpAt, &e.DoneAt, &e.CreatedAt, &e.UpdatedAt, &e.Revision, &e.Participants, &e.GoalResult, &e.DurationMinutes, &e.MeetingType, &e.AttachmentCount); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return Entry{}, ErrEntryNotFound
		}
		return Entry{}, err
	}
	if e.Participants == nil {
		e.Participants = []string{}
	}
	e.EntryFields.GoalResult = e.GoalResult
	e.CreatedAt, e.UpdatedAt = e.CreatedAt.UTC(), e.UpdatedAt.UTC()
	for _, value := range []*time.Time{e.DueAt, e.FollowUpAt, e.DoneAt} {
		if value != nil {
			*value = value.UTC()
		}
	}
	return e, nil
}

type rowQuerier interface {
	QueryRow(context.Context, string, ...any) pgx.Row
}

func readEntry(ctx context.Context, db rowQuerier, id string, privacy *bool, viewPrivate bool) (Entry, error) {
	query := "SELECT " + fmt.Sprintf(entryColumns, "$3::boolean") + " FROM public.entries e WHERE e.id=$1::uuid AND ($2::boolean IS NULL OR e.private=$2)"
	return scanEntry(db.QueryRow(ctx, query, id, privacy, viewPrivate))
}

func GetEntry(ctx context.Context, pool *pgxpool.Pool, id string, private bool) (Entry, error) {
	return readEntry(ctx, pool, id, &private, private)
}

func ListEntries(ctx context.Context, pool *pgxpool.Pool, filter EntryFilter, after *EntryCursor, limit int) ([]Entry, error) {
	var cursorTime *time.Time
	var cursorID *string
	if after != nil {
		cursorTime, cursorID = &after.Time, &after.ID
	}
	rows, err := pool.Query(ctx, "SELECT "+fmt.Sprintf(entryColumns, "$3::boolean")+`
		FROM public.entries e
		WHERE ($1::text IS NULL OR e.kind=$1)
		  AND ($2::boolean IS NULL OR (e.done_at IS NOT NULL)=$2)
		  AND e.private=$3
		  AND ($7::uuid IS NULL OR e.project_id=$7)
		  AND ($9::uuid IS NULL OR e.owner_id=$9)
          AND ($11::text = '' OR (e.kind='inbox' AND (
                ($11='attachments' AND EXISTS (SELECT 1 FROM public.attachments a WHERE a.entry_id=e.id))
                OR ($11='unassigned' AND e.owner_id IS NULL AND e.project_id IS NULL AND e.parent_id IS NULL
                    AND NOT EXISTS (SELECT 1 FROM public.participants p WHERE p.entry_id=e.id))
          )))
          AND ($10::text = '' OR (
             (($10='agreements' AND e.kind IN ('action','waiting')) OR ($10='decisions' AND e.kind='decision'))
             AND EXISTS (SELECT 1 FROM public.entries m WHERE m.id=e.parent_id AND m.kind='meeting' AND NOT m.private)
             AND NOT e.private
          ))
		  AND ($8::uuid IS NULL OR e.owner_id=$8 OR EXISTS (
			  SELECT 1 FROM public.participants ep WHERE ep.entry_id=e.id AND ep.person_id=$8
		  ) OR EXISTS (
			  SELECT 1 FROM public.entries parent JOIN public.participants ep ON ep.entry_id=parent.id
			  WHERE parent.id=e.parent_id AND parent.kind='meeting' AND parent.private=e.private AND ep.person_id=$8
		  ))
		  AND ($4::timestamptz IS NULL OR (e.created_at,e.id)<($4,$5::uuid))
		ORDER BY e.created_at DESC,e.id DESC
		LIMIT $6`, filter.Kind, filter.Completed, filter.Private, cursorTime, cursorID, limit, filter.ProjectID, filter.PersonID, filter.OwnerID, filter.MeetingItems, filter.InboxGroup)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]Entry, 0, limit)
	for rows.Next() {
		entry, err := scanEntry(rows)
		if err != nil {
			return nil, err
		}
		result = append(result, entry)
	}
	return result, rows.Err()
}

func CreateEntry(ctx context.Context, pool *pgxpool.Pool, id string, fields EntryFields) (EntryVersion, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return EntryVersion{}, err
	}
	defer tx.Rollback(ctx)
	if fields.ParentID != nil {
		if err := lockParents(ctx, tx); err != nil {
			return EntryVersion{}, err
		}
	}
	result, err := createEntryTx(ctx, tx, id, fields, true)
	if err != nil {
		return EntryVersion{}, err
	}
	return result, tx.Commit(ctx)
}

func createEntryTx(ctx context.Context, tx pgx.Tx, id string, fields EntryFields, retry bool) (EntryVersion, error) {
	key := fingerprintKey(id)
	fingerprint := entryFingerprint(fields)
	result := EntryVersion{ID: id}
	err := tx.QueryRow(ctx, `INSERT INTO public.entries
		(id,kind,body,project_id,owner_id,private,due_at,follow_up_at,parent_id,duration_minutes,meeting_type)
		VALUES ($1::uuid,$2,$3,$4::uuid,$5::uuid,$6,$7,$8,$9::uuid,$10,$11)
		ON CONFLICT (id) DO NOTHING RETURNING revision`,
		id, fields.Kind, fields.Body, fields.ProjectID, fields.OwnerID, fields.Private, fields.DueAt, fields.FollowUpAt, fields.ParentID, fields.DurationMinutes, fields.MeetingType).
		Scan(&result.Revision)
	if errors.Is(err, pgx.ErrNoRows) {
		if !retry {
			return EntryVersion{}, ErrEntryConflict
		}
		// Lock the existing row, including legacy rows with no creation fingerprint.
		if err := lockEntry(ctx, tx, id, nil); err != nil {
			return EntryVersion{}, err
		}
		existing, err := readEntry(ctx, tx, id, nil, false)
		if err != nil {
			return EntryVersion{}, err
		}
		var original string
		err = tx.QueryRow(ctx, "SELECT value #>> '{}' FROM public.preferences WHERE key=$1", key).Scan(&original)
		if errors.Is(err, pgx.ErrNoRows) {
			if existing.Revision != 1 {
				return EntryVersion{}, ErrEntryConflict
			}
			original = entryFingerprint(existing.EntryFields)
		} else if err != nil {
			return EntryVersion{}, err
		}
		if original != fingerprint {
			return EntryVersion{}, ErrEntryConflict
		}
		return EntryVersion{ID: id, Revision: existing.Revision}, nil
	}
	if err != nil {
		return EntryVersion{}, entryWriteError(err)
	}
	if err := checkEntryLinks(ctx, tx, EntryFields{}, fields); err != nil {
		return EntryVersion{}, err
	}
	if err := checkParent(ctx, tx, id, fields.ParentID, fields.Private); err != nil {
		return EntryVersion{}, err
	}
	if err := replaceParticipants(ctx, tx, id, fields.Participants); err != nil {
		return EntryVersion{}, err
	}
	item, err := readEntry(ctx, tx, id, nil, fields.Private)
	if err != nil {
		return EntryVersion{}, err
	}
	if err := CheckEntrySize(item); err != nil {
		return EntryVersion{}, err
	}
	if err := rememberCreation(ctx, tx, id, fingerprint); err != nil {
		return EntryVersion{}, err
	}
	if err := recordCommitment(ctx, tx, nil, item, ""); err != nil {
		return EntryVersion{}, err
	}
	return result, nil
}

func CheckEntrySize(item Entry) error {
	data, err := json.Marshal(item)
	if err != nil || len(data) > MaxEntryResultBytes {
		return ErrEntryOutput
	}
	return nil
}

func fingerprintKey(id string) string { return "system.entries.create." + id }

func rememberCreation(ctx context.Context, tx pgx.Tx, id, fingerprint string) error {
	_, err := tx.Exec(ctx, `INSERT INTO public.preferences(key,value)
		VALUES ($1,to_jsonb($2::text)) ON CONFLICT (key) DO NOTHING`, fingerprintKey(id), fingerprint)
	return err
}

func entryFingerprint(fields EntryFields) string {
	// The service canonicalizes the body before writing it. Leading code indentation
	// is part of the payload and must distinguish two different create requests.
	data, _ := json.Marshal(fields)
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func UpdateEntry(ctx context.Context, pool *pgxpool.Pool, id string, expected int64, private, changeParent bool, done *bool, result string,
	edit func(Entry) (EntryFields, error)) (Entry, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return Entry{}, err
	}
	defer tx.Rollback(ctx)
	updated, err := updateEntryTx(ctx, tx, id, expected, private, changeParent, done, result, edit)
	if err != nil {
		return Entry{}, err
	}
	return updated, tx.Commit(ctx)
}

func updateEntryTx(ctx context.Context, tx pgx.Tx, id string, expected int64, private, changeParent bool, done *bool, result string,
	edit func(Entry) (EntryFields, error)) (Entry, error) {
	if changeParent {
		if err := lockParents(ctx, tx); err != nil {
			return Entry{}, err
		}
	}
	if err := lockEntry(ctx, tx, id, &private); err != nil {
		return Entry{}, err
	}
	current, err := readEntry(ctx, tx, id, &private, private)
	if err != nil {
		return Entry{}, err
	}
	if current.Revision != expected {
		return Entry{}, ErrEntryConflict
	}
	if result != "" && (!current.sharedCommitment() || current.DoneAt != nil || done == nil || !*done) {
		return Entry{}, ErrEntryInvalid
	}
	if done != nil && (current.DoneAt != nil) == *done {
		if edit == nil {
			return current, nil
		}
		// A combined offline edit still changes the fields. Preserve the
		// existing completion timestamp and its history when the state agrees.
		done = nil
	}
	fields := current.EntryFields
	if edit != nil {
		fields, err = edit(current)
		if err != nil {
			return Entry{}, err
		}
	}
	if err := checkEntryLinks(ctx, tx, current.EntryFields, fields); err != nil {
		return Entry{}, err
	}
	if !sameID(current.EntryFields.ParentID, fields.ParentID) {
		if err := checkParent(ctx, tx, id, fields.ParentID, private && fields.Private); err != nil {
			return Entry{}, err
		}
	}
	if current.Revision == 1 {
		if err := rememberCreation(ctx, tx, id, entryFingerprint(current.EntryFields)); err != nil {
			return Entry{}, err
		}
	}
	var revision int64
	err = tx.QueryRow(ctx, `UPDATE public.entries SET kind=$3, body=$4, project_id=$5::uuid, owner_id=$6::uuid,
		private=$7,due_at=$8,follow_up_at=$9,parent_id=$11::uuid,duration_minutes=$12,meeting_type=$13,
		done_at=CASE WHEN $10::boolean IS NULL THEN done_at WHEN $10 THEN clock_timestamp() ELSE NULL END,
		revision=revision+1,updated_at=clock_timestamp()
		WHERE id=$1::uuid AND revision=$2 RETURNING revision`,
		id, expected, fields.Kind, fields.Body, fields.ProjectID, fields.OwnerID, fields.Private,
		fields.DueAt, fields.FollowUpAt, done, fields.ParentID, fields.DurationMinutes, fields.MeetingType).Scan(&revision)
	if err != nil {
		return Entry{}, entryWriteError(err)
	}
	if edit != nil && !slices.Equal(current.Participants, fields.Participants) {
		if err := replaceParticipants(ctx, tx, id, fields.Participants); err != nil {
			return Entry{}, err
		}
	}
	if !sameID(current.GoalResult, fields.GoalResult) {
		if err := updateGoalResult(ctx, tx, id, fields.GoalResult); err != nil {
			return Entry{}, err
		}
	}
	updated, err := readEntry(ctx, tx, id, nil, private)
	if err != nil {
		return Entry{}, err
	}
	if err := CheckEntrySize(updated); err != nil {
		return Entry{}, err
	}
	if err := recordCommitment(ctx, tx, &current, updated, result); err != nil {
		return Entry{}, err
	}
	return updated, nil
}

func updateGoalResult(ctx context.Context, tx pgx.Tx, id string, value *string) error {
	key := "system.entries.goalResult." + id
	if value == nil {
		_, err := tx.Exec(ctx, "DELETE FROM public.preferences WHERE key=$1", key)
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO public.preferences(key,value) VALUES ($1,to_jsonb($2::text))
		ON CONFLICT (key) DO UPDATE SET value=EXCLUDED.value`, key, value)
	return err
}

func lockEntry(ctx context.Context, tx pgx.Tx, id string, privacy *bool) error {
	var lock int
	err := tx.QueryRow(ctx, `SELECT 1 FROM public.entries
		WHERE id=$1::uuid AND ($2::boolean IS NULL OR private=$2) FOR UPDATE`, id, privacy).Scan(&lock)
	return directoryError(err)
}

func replaceParticipants(ctx context.Context, tx pgx.Tx, id string, participants []string) error {
	if _, err := tx.Exec(ctx, "DELETE FROM public.participants WHERE entry_id=$1::uuid", id); err != nil {
		return err
	}
	if len(participants) == 0 {
		return nil
	}
	_, err := tx.Exec(ctx, `INSERT INTO public.participants(entry_id,person_id)
		SELECT $1::uuid, person::uuid FROM unnest($2::text[]) AS u(person)`, id, participants)
	return entryWriteError(err)
}

func entryWriteError(err error) error {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		switch pgErr.Code {
		case "23503", "23514":
			return ErrEntryInvalid
		case "23505":
			return ErrEntryConflict
		}
	}
	return err
}
