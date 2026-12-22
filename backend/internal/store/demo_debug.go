//go:build tracedev

package store

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

const demoKey = "system.dev.demo.v1"
const demoSeedSQL = `
	INSERT INTO public.people(id,name,role) VALUES
	 ('09900000-0000-4000-8000-000000000001','Пример: участник','Синтетика');
	INSERT INTO public.projects(id,title,lead_id) VALUES
	 ('09900000-0000-4000-8000-000000000002','Пример: проект','09900000-0000-4000-8000-000000000001');
	INSERT INTO public.entries(id,kind,body,project_id,owner_id,due_at) VALUES
	 ('09900000-0000-4000-8000-000000000003','inbox','Пример: собрать вопросы','09900000-0000-4000-8000-000000000002',NULL,NULL),
	 ('09900000-0000-4000-8000-000000000004','action','Пример: подготовить план','09900000-0000-4000-8000-000000000002',NULL,NULL),
	 ('09900000-0000-4000-8000-000000000005','waiting','Пример: дождаться ответа','09900000-0000-4000-8000-000000000002','09900000-0000-4000-8000-000000000001',NULL),
	 ('09900000-0000-4000-8000-000000000006','decision','Пример: сохранить решение','09900000-0000-4000-8000-000000000002',NULL,NULL);
`

var (
	demoPerson  = "09900000-0000-4000-8000-000000000001"
	demoProject = "09900000-0000-4000-8000-000000000002"
	demoEntries = []string{"09900000-0000-4000-8000-000000000003", "09900000-0000-4000-8000-000000000004",
		"09900000-0000-4000-8000-000000000005", "09900000-0000-4000-8000-000000000006"}
)

func beginDemo(ctx context.Context, pool *pgxpool.Pool) (pgx.Tx, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return nil, err
	}
	if _, err := tx.Exec(ctx, "SELECT pg_advisory_xact_lock(748854284,9)"); err != nil {
		_ = tx.Rollback(ctx)
		return nil, err
	}
	return tx, nil
}

func SeedDemo(ctx context.Context, pool *pgxpool.Pool) (int, error) {
	tx, err := beginDemo(ctx, pool)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx)
	fingerprint, exists, err := readDemoMarker(ctx, tx)
	if err != nil {
		return 0, err
	}
	if exists {
		if err := verifyDemo(ctx, tx, fingerprint); err != nil {
			return 0, err
		}
		return 0, nil
	}
	if _, err := tx.Exec(ctx, demoSeedSQL); err != nil {
		return 0, entryWriteError(err)
	}
	fingerprint, err = demoFingerprint(ctx, tx)
	if err != nil {
		return 0, err
	}
	if _, err := tx.Exec(ctx, "INSERT INTO public.preferences(key,value) VALUES ($1,to_jsonb($2::text))", demoKey, fingerprint); err != nil {
		return 0, err
	}
	return len(demoEntries) + 2, tx.Commit(ctx)
}

func ClearDemo(ctx context.Context, pool *pgxpool.Pool) (int, error) {
	tx, err := beginDemo(ctx, pool)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback(ctx)
	fingerprint, exists, err := readDemoMarker(ctx, tx)
	if err != nil || !exists {
		return 0, err
	}
	if err := verifyDemo(ctx, tx, fingerprint); err != nil {
		return 0, err
	}
	if _, err := tx.Exec(ctx, "DELETE FROM public.entries WHERE id=ANY($1::text[]::uuid[])", demoEntries); err != nil {
		return 0, err
	}
	if _, err := tx.Exec(ctx, "DELETE FROM public.projects WHERE id=$1::uuid", demoProject); err != nil {
		return 0, err
	}
	if _, err := tx.Exec(ctx, "DELETE FROM public.people WHERE id=$1::uuid", demoPerson); err != nil {
		return 0, err
	}
	if _, err := tx.Exec(ctx, "DELETE FROM public.preferences WHERE key=$1", demoKey); err != nil {
		return 0, err
	}
	return len(demoEntries) + 2, tx.Commit(ctx)
}

func readDemoMarker(ctx context.Context, tx pgx.Tx) (string, bool, error) {
	var value string
	err := tx.QueryRow(ctx, "SELECT value #>> '{}' FROM public.preferences WHERE key=$1 FOR UPDATE", demoKey).Scan(&value)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", false, nil
	}
	return value, err == nil, err
}

func demoFingerprint(ctx context.Context, tx pgx.Tx) (string, error) {
	var data string
	err := tx.QueryRow(ctx, `SELECT jsonb_build_array(
		(SELECT to_jsonb(p) FROM public.people p WHERE id=$1::uuid),
		(SELECT to_jsonb(p) FROM public.projects p WHERE id=$2::uuid),
		(SELECT jsonb_agg(to_jsonb(e) ORDER BY id) FROM public.entries e WHERE id=ANY($3::text[]::uuid[]))
	)::text`, demoPerson, demoProject, demoEntries).Scan(&data)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(data))
	return hex.EncodeToString(sum[:]), nil
}

func verifyDemo(ctx context.Context, tx pgx.Tx, fingerprint string) error {
	// Lock every parent row before inspecting references. New FK references
	// need key-share locks on these rows and cannot race the subsequent delete.
	for _, item := range []struct{ query, id string }{
		{"SELECT 1 FROM public.projects WHERE id=$1::uuid FOR UPDATE", demoProject},
		{"SELECT 1 FROM public.people WHERE id=$1::uuid FOR UPDATE", demoPerson},
	} {
		var one int
		if err := tx.QueryRow(ctx, item.query, item.id).Scan(&one); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return ErrEntryConflict
			}
			return err
		}
	}
	for _, id := range demoEntries {
		if err := lockEntry(ctx, tx, id, nil); err != nil {
			if errors.Is(err, ErrEntryNotFound) {
				return ErrEntryConflict
			}
			return err
		}
	}
	actual, err := demoFingerprint(ctx, tx)
	if err != nil {
		return err
	}
	if fingerprint != actual {
		return ErrEntryConflict
	}
	var linked bool
	err = tx.QueryRow(ctx, `SELECT
		EXISTS(SELECT 1 FROM public.attachments WHERE entry_id=ANY($3::text[]::uuid[]))
		OR EXISTS(SELECT 1 FROM public.participants WHERE person_id=$1::uuid OR entry_id=ANY($3::text[]::uuid[]))
		OR EXISTS(SELECT 1 FROM public.projects WHERE lead_id=$1::uuid AND id<>$2::uuid)
		OR EXISTS(SELECT 1 FROM public.entries
		  WHERE NOT(id=ANY($3::text[]::uuid[])) AND (owner_id=$1::uuid OR project_id=$2::uuid OR parent_id=ANY($3::text[]::uuid[])))`,
		demoPerson, demoProject, demoEntries).Scan(&linked)
	if err != nil {
		return err
	}
	if linked {
		return ErrEntryConflict
	}
	return nil
}
