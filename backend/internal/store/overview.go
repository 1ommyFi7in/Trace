package store

import (
	"context"

	"github.com/jackc/pgx/v5/pgxpool"
)

// OverviewData is computed from a single snapshot. Names are resolved only
// through visible entries, never by trusting a client-supplied directory ID.
type OverviewData struct {
	InboxCount int               `json:"inboxCount"`
	Owners     map[string]string `json:"owners"`
	Projects   map[string]string `json:"projects"`
}

func OverviewContext(ctx context.Context, pool *pgxpool.Pool, ids []string) (OverviewData, error) {
	var data OverviewData
	err := pool.QueryRow(ctx, `
        WITH relevant AS MATERIALIZED (
            SELECT e.project_id, e.owner_id FROM public.entries e
            WHERE NOT e.private AND e.id=ANY($1::uuid[])
        )
        SELECT
            (SELECT count(*) FROM public.entries WHERE NOT private AND kind='inbox' AND done_at IS NULL),
            COALESCE((SELECT jsonb_object_agg(p.id::text,left(p.name,160))
                FROM public.people p WHERE p.archived_at IS NULL
                    AND p.id IN (SELECT owner_id FROM relevant)), '{}'::jsonb),
            COALESCE((SELECT jsonb_object_agg(p.id::text,left(p.title,160))
                FROM public.projects p WHERE p.archived_at IS NULL
                    AND p.id IN (SELECT project_id FROM relevant)), '{}'::jsonb)`, ids,
	).Scan(&data.InboxCount, &data.Owners, &data.Projects)
	return data, err
}
