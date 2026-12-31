package replica

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"maps"
	"slices"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

type Result struct {
	LocalChanged  bool
	RemoteChanged bool
	Conflicts     int
}

// Merge runs with the caller's verified pair of databases. Workspace metadata
// and migration ledgers stay local. The baseline contains only digests, lives
// in the local DB and is deliberately excluded from portable backups.
func Merge(ctx context.Context, local, remote *pgxpool.Pool, binding string) (Result, error) {
	if local == nil || remote == nil || local == remote || binding == "" {
		return Result{}, errors.New("invalid replica pair")
	}
	var tx [2]pgx.Tx
	for side, pool := range []*pgxpool.Pool{local, remote} {
		db, err := pool.Begin(ctx)
		if err != nil {
			return Result{}, err
		}
		defer db.Rollback(ctx)
		tx[side] = db
		// Freeze writers, not readers. Read committed obtains the snapshot
		// after any writers ahead of us have committed. Keep lock waits short.
		if _, err := db.Exec(ctx, `
			SET LOCAL lock_timeout='2s';
			SET LOCAL search_path=pg_catalog;
			SET LOCAL TimeZone='UTC';
			SET LOCAL DateStyle='ISO, YMD';
			LOCK TABLE public.trace_meta,public.people,public.projects,public.entries,
				public.participants,public.attachments,public.preferences IN SHARE ROW EXCLUSIVE MODE`); err != nil {
			return Result{}, err
		}
		var workspace string
		if err := db.QueryRow(ctx, `SELECT workspace_id::text FROM public.trace_meta
				WHERE singleton AND product='Trace' AND schema_version=3`).Scan(&workspace); err != nil {
			return Result{}, err
		}
		binding += "\x00" + workspace
	}
	binding = digest([]byte(binding))
	base, err := readBase(ctx, tx[0], binding)
	if err != nil {
		return Result{}, err
	}
	var data [2]snapshot
	for i, db := range tx {
		data[i], err = readSnapshot(ctx, db)
		if err != nil {
			return Result{}, err
		}
	}
	p := reconcile(data[0], data[1], base)
	result := Result{Conflicts: p.conflicts()}
	for i, changed := range []*bool{&result.LocalChanged, &result.RemoteChanged} {
		*changed, err = p.apply(ctx, tx[i], tx[1-i], i)
		if err != nil {
			return Result{}, err
		}
	}
	if err := p.saveBase(ctx, tx[0], binding, base); err != nil {
		return Result{}, err
	}
	// Deliberate order: if either commit fails, no baseline is advanced
	// before its data. A retry reconciles any already committed remote rows
	// against the same ancestor; it never relies on a "last synced" clock.
	if err := tx[1].Commit(ctx); err != nil {
		return Result{}, err
	}
	if err := tx[0].Commit(ctx); err != nil {
		return Result{}, err
	}
	return result, nil
}

func readSnapshot(ctx context.Context, tx pgx.Tx) (snapshot, error) {
	s := snapshot{}
	for _, source := range []struct{ table, query string }{
		{"people", "SELECT id::text, to_jsonb(t) FROM public.people t"},
		{"projects", "SELECT id::text, to_jsonb(t) FROM public.projects t"},
		{"entries", "SELECT id::text, to_jsonb(t) FROM public.entries t"},
		{"participants", "SELECT entry_id::text||'/'||person_id::text, to_jsonb(t) FROM public.participants t"},
		{"preferences", "SELECT key, to_jsonb(t) FROM public.preferences t"},
		// Do not transfer or materialize all binary payloads in the helper.
		{"attachments", `SELECT id::text, jsonb_build_object('id',id,'entry_id',entry_id,
			'filename',filename,'content_type',content_type,'hash',encode(sha256(content),'hex'))
			FROM public.attachments`},
	} {
		rows, err := tx.Query(ctx, source.query)
		if err != nil {
			return nil, err
		}
		var id string
		var r row
		_, err = pgx.ForEachRow(rows, []any{&id, &r}, func() error {
			// A Go-generated history event must fingerprint exactly like the
			// same object read back from jsonb, including numeric precision.
			if v := r["value"]; len(v) != 0 && (v[0] == '{' || v[0] == '[') {
				dec := json.NewDecoder(bytes.NewReader(v))
				dec.UseNumber()
				var value any
				if err := dec.Decode(&value); err != nil {
					return err
				}
				r["value"], err = json.Marshal(value)
				if err != nil {
					return err
				}
			}
			s[key{source.table, id}] = r
			r = nil
			return nil
		})
		if err != nil {
			return nil, err
		}
	}
	return s, nil
}

func readBase(ctx context.Context, tx pgx.Tx, binding string) (baseline, error) {
	if _, err := tx.Exec(ctx, `
		CREATE SCHEMA IF NOT EXISTS trace_replica;
		CREATE TABLE IF NOT EXISTS trace_replica.ancestor (
			binding text NOT NULL, item text NOT NULL, fields jsonb NOT NULL,
			PRIMARY KEY(binding,item))`); err != nil {
		return nil, err
	}
	rows, err := tx.Query(ctx, "SELECT item,fields FROM trace_replica.ancestor WHERE binding=$1", binding)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	b := baseline{}
	for rows.Next() {
		var id string
		var m marks
		if err := rows.Scan(&id, &m); err != nil {
			return nil, err
		}
		b[id] = m
	}
	return b, rows.Err()
}

func (p plan) saveBase(ctx context.Context, tx pgx.Tx, binding string, old baseline) error {
	type state struct {
		Item   string `json:"item"`
		Fields marks  `json:"fields"`
	}
	var updates []state
	for k, c := range p {
		id := k.digest()
		if c.blocked() {
			delete(old, id) // keep the common ancestor through every conflict
		} else if c.target != nil {
			if m := fingerprint(c.target); !maps.Equal(m, old[id]) {
				updates = append(updates, state{id, m})
			}
			delete(old, id)
		}
	}
	if len(old) != 0 {
		if _, err := tx.Exec(ctx, "DELETE FROM trace_replica.ancestor WHERE binding=$1 AND item=ANY($2::text[])",
			binding, slices.Collect(maps.Keys(old))); err != nil {
			return err
		}
	}
	for batch := range slices.Chunk(updates, 256) {
		if _, err := tx.Exec(ctx, `INSERT INTO trace_replica.ancestor(binding,item,fields)
			SELECT $1,item,fields FROM jsonb_to_recordset($2::jsonb) AS t(item text,fields jsonb)
			ON CONFLICT(binding,item) DO UPDATE SET fields=excluded.fields`, binding, batch); err != nil {
			return err
		}
	}
	return nil
}
