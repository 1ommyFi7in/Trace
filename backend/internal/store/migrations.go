package store

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"local/trace/migrations"
)

const makeLedgerSQL = `CREATE TABLE public.trace_migrations (
	version integer PRIMARY KEY CHECK (version > 0),
	sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
	applied_at timestamptz NOT NULL DEFAULT clock_timestamp()
)`

type ledgerDatabase interface {
	rowQuerier
	Query(context.Context, string, ...any) (pgx.Rows, error)
}

// CheckLedger verifies the exact applied prefix. A schema 1 database from an
// older release may lack a ledger, but later versions must have one.
func CheckLedger(ctx context.Context, db ledgerDatabase, current int, registry []migrations.Migration) (bool, error) {
	if current < 1 || current > len(registry) {
		return false, ErrSchema
	}
	var exists bool
	if err := db.QueryRow(ctx, "SELECT to_regclass('public.trace_migrations') IS NOT NULL").Scan(&exists); err != nil {
		return false, err
	}
	if !exists {
		if current != 1 {
			return false, ErrSchema
		}
		return false, nil
	}
	rows, err := db.Query(ctx, "SELECT version,sha256 FROM public.trace_migrations ORDER BY version")
	if err != nil {
		return false, schemaError(err)
	}
	defer rows.Close()
	count := 0
	for rows.Next() {
		var version int
		var sum string
		if err := rows.Scan(&version, &sum); err != nil {
			return false, ErrSchema
		}
		if count >= current || version != registry[count].Version || sum != registry[count].SHA256 {
			return false, ErrSchema
		}
		count++
	}
	if err := rows.Err(); err != nil {
		return false, err
	}
	if count != current {
		return false, ErrSchema
	}
	return true, nil
}

// MigrateCandidate is called only for a restored, validated, inactive database
// while the caller owns the profile's exclusive maintenance lock.
func MigrateCandidate(ctx context.Context, pool *pgxpool.Pool, current int, registry []migrations.Migration, failTest bool) error {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	exists, err := CheckLedger(ctx, tx, current, registry)
	if err != nil {
		return err
	}
	if !exists {
		if _, err := tx.Exec(ctx, makeLedgerSQL); err != nil {
			return err
		}
		if err := recordMigration(ctx, tx, registry[0]); err != nil {
			return err
		}
	}
	for _, step := range registry[current:] {
		if _, err := tx.Exec(ctx, step.SQL); err != nil {
			return errors.Join(ErrSchema, err)
		}
		if failTest && step.Version == len(registry) {
			return ErrSchema
		}
		tag, err := tx.Exec(ctx, "UPDATE public.trace_meta SET schema_version=$1 WHERE singleton AND schema_version=$2",
			step.Version, step.Version-1)
		if err != nil || tag.RowsAffected() != 1 {
			return ErrSchema
		}
		if err := recordMigration(ctx, tx, step); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}

func recordMigration(ctx context.Context, tx pgx.Tx, item migrations.Migration) error {
	_, err := tx.Exec(ctx, "INSERT INTO public.trace_migrations(version,sha256) VALUES ($1,$2)",
		item.Version, item.SHA256)
	return err
}
