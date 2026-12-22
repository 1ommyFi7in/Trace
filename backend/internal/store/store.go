// Package store connects to the local PostgreSQL workspace through pgx.
package store

import (
	"context"
	"errors"
	"fmt"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"
)

var ErrSchema = errors.New("incompatible schema")

type Metadata struct {
	Schema          int32
	Workspace       string
	PostgresVersion int32
}

// Open takes explicit settings. The helper clears inherited PG* settings before
// calling it because pgx parses them before applying connection string overrides.
func Open(ctx context.Context, port uint16, database, password string) (*pgxpool.Pool, error) {
	cfg, err := pgxpool.ParseConfig("host=127.0.0.1 sslmode=disable passfile=/dev/null connect_timeout=4 pool_max_conns=4")
	if err != nil {
		return nil, err
	}
	cfg.ConnConfig.Port = port
	cfg.ConnConfig.Database = database
	cfg.ConnConfig.User = "trace_app"
	cfg.ConnConfig.Password = password
	return pgxpool.NewWithConfig(ctx, cfg)
}

func Inspect(ctx context.Context, pool *pgxpool.Pool) (Metadata, error) {
	var version int32
	if err := pool.QueryRow(ctx, "SELECT current_setting('server_version_num')::integer").Scan(&version); err != nil {
		return Metadata{}, err
	}
	if version/10000 != 17 {
		return Metadata{}, ErrSchema
	}

	rows, err := pool.Query(ctx, "SELECT singleton, product, schema_version, workspace_id FROM public.trace_meta")
	if err != nil {
		return Metadata{}, schemaError(err)
	}
	defer rows.Close()
	if !rows.Next() {
		if err := rows.Err(); err != nil {
			return Metadata{}, schemaError(err)
		}
		return Metadata{}, ErrSchema
	}
	var singleton bool
	var product string
	var schema int32
	var workspace pgtype.UUID
	if err := rows.Scan(&singleton, &product, &schema, &workspace); err != nil {
		return Metadata{}, fmt.Errorf("%w: trace_meta columns", ErrSchema)
	}
	if !singleton || product != "Trace" || schema < 1 || !workspace.Valid || rows.Next() {
		return Metadata{}, ErrSchema
	}
	if err := rows.Err(); err != nil {
		return Metadata{}, schemaError(err)
	}
	return Metadata{Schema: schema, Workspace: workspace.String(), PostgresVersion: version}, nil
}

func schemaError(err error) error {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		switch pgErr.Code {
		case "42P01", "42703", "42501": // undefined table/column or insufficient privilege
			return ErrSchema
		}
	}
	return err
}

// VerifyTables checks the base v1 relations before publishing a restored snapshot.
func VerifyTables(ctx context.Context, pool *pgxpool.Pool) error {
	_, err := pool.Exec(ctx, `
		SELECT e.id, e.kind, e.body, e.project_id, e.owner_id, e.parent_id, e.private,
		       e.due_at, e.follow_up_at, e.done_at, e.created_at, e.updated_at, e.revision,
		       p.id, p.name, p.role, p.archived_at,
		       j.id, j.title, j.lead_id, j.jira_key, j.state, j.target_date, j.archived_at,
		       t.entry_id, t.person_id,
		       a.id, a.entry_id, a.filename, a.content_type, a.content,
		       f.key, f.value
		FROM public.entries AS e
		CROSS JOIN public.people AS p
		CROSS JOIN public.projects AS j
		CROSS JOIN public.participants AS t
		CROSS JOIN public.attachments AS a
		CROSS JOIN public.preferences AS f
		LIMIT 0;`)
	return schemaError(err)
}
