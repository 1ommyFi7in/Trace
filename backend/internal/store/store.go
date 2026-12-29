// Package store connects to the local PostgreSQL workspace through pgx.
package store

import (
	"context"
	"errors"
	"fmt"

	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgtype"
	"github.com/jackc/pgx/v5/pgxpool"

	"local/trace/migrations"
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
	if schema >= 3 {
		if err := verifyWorkDetailsCatalog(ctx, pool); err != nil {
			return Metadata{}, err
		}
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

// VerifyTables checks required relations before publishing a restored snapshot.
func VerifyTables(ctx context.Context, pool *pgxpool.Pool, schema int32) error {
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
	if err != nil || schema < 2 {
		return schemaError(err)
	}
	if err := VerifySearch(ctx, pool); err != nil || schema < 3 {
		return err
	}
	return checkCatalog(ctx, pool, migrations.VerifyWorkDetailsSQL)
}

// Health must remain available when maintenance holds an exclusive table
// lock. pg_get_expr opens the relation, so check only catalog rows here.
func verifyWorkDetailsCatalog(ctx context.Context, pool *pgxpool.Pool) error {
	return checkCatalog(ctx, pool, `
		SELECT NOT EXISTS (
		  SELECT FROM (VALUES
		    ('public.entries', 'duration_minutes', 'integer'::regtype, false, 'entries_duration_minutes_check'),
		    ('public.entries', 'meeting_type', 'text'::regtype, false, 'entries_meeting_type_check'),
		    ('public.people', 'team', 'text'::regtype, true, 'people_team_check')
		  ) AS expected(relation, column_name, data_type, required, constraint_name)
		  WHERE NOT EXISTS (
		    SELECT FROM pg_catalog.pg_attribute AS col
		    JOIN pg_catalog.pg_constraint AS chk ON chk.conrelid = col.attrelid AND chk.conkey = ARRAY[col.attnum]
		    LEFT JOIN pg_catalog.pg_attrdef AS def ON def.adrelid = col.attrelid AND def.adnum = col.attnum
		    WHERE col.attrelid = to_regclass(expected.relation) AND col.attname = expected.column_name
		      AND col.atttypid = expected.data_type AND col.attnotnull = expected.required
		      AND col.atthasdef = expected.required AND NOT col.attisdropped
		      AND (def.adbin IS NOT NULL) = expected.required
		      AND chk.contype = 'c' AND chk.conname = expected.constraint_name AND chk.convalidated
		      AND chk.conbin IS NOT NULL
		  )
		);`)
}

func VerifySearchCatalog(ctx context.Context, pool *pgxpool.Pool) error {
	return checkCatalog(ctx, pool, `
		SELECT to_regprocedure('public.trace_search_hex(text)') IS NOT NULL
		   AND EXISTS (SELECT FROM pg_catalog.pg_extension WHERE extname = 'pg_trgm'
		               AND extnamespace = 'public'::regnamespace)
		   AND NOT EXISTS (
		     SELECT FROM (VALUES ('people'), ('projects'), ('entries')) AS docs(table_name)
		     CROSS JOIN (VALUES ('russian'), ('english'), ('literal')) AS modes(mode_name)
		     WHERE NOT EXISTS (
		       SELECT FROM pg_catalog.pg_index AS idx
		       JOIN pg_catalog.pg_class AS rel ON rel.oid = idx.indexrelid
		       JOIN pg_catalog.pg_am AS am ON am.oid = rel.relam
		       JOIN pg_catalog.pg_opclass AS ops ON ops.oid = idx.indclass[0]
		       WHERE idx.indrelid = to_regclass('public.' || docs.table_name)
		         AND rel.relname = docs.table_name || '_search_' || modes.mode_name
		         AND idx.indisvalid AND idx.indisready AND idx.indnatts = 1
		         AND idx.indpred IS NOT NULL AND idx.indexprs IS NOT NULL
		         AND am.amname = 'gin'
		         AND CASE WHEN modes.mode_name = 'literal' THEN
		               ops.opcnamespace = 'public'::regnamespace AND ops.opcname = 'gin_trgm_ops'
		             ELSE
		               ops.opcnamespace = 'pg_catalog'::regnamespace AND ops.opcname = 'tsvector_ops'
		             END
		     )
		   );`)
}

func VerifySearch(ctx context.Context, pool *pgxpool.Pool) error {
	return checkCatalog(ctx, pool, migrations.VerifySearchSQL)
}

func checkCatalog(ctx context.Context, pool *pgxpool.Pool, query string) error {
	var ready bool
	if err := pool.QueryRow(ctx, query).Scan(&ready); err != nil {
		return schemaError(err)
	}
	if !ready {
		return ErrSchema
	}
	return nil
}
