package store

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type TaskExportRow struct {
	Title     string
	Project   string
	Completed bool
	DueAt     *time.Time
}

// VisitExportTasks reads a single snapshot. Only the four exported values
// leave PostgreSQL, and a writer failure stops the scan immediately.
func VisitExportTasks(ctx context.Context, pool *pgxpool.Pool, visit func(TaskExportRow) error) error {
	rows, err := pool.Query(ctx, `
		SELECT left(split_part(e.body, E'\n', 1), 160), left(coalesce(p.title, ''), 160),
		       e.done_at IS NOT NULL, e.due_at
		FROM public.entries e
		LEFT JOIN public.projects p ON p.id = e.project_id
		WHERE e.kind = 'action' AND NOT e.private
		ORDER BY e.created_at DESC, e.id DESC`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var row TaskExportRow
		if err := rows.Scan(&row.Title, &row.Project, &row.Completed, &row.DueAt); err != nil {
			return err
		}
		if err := visit(row); err != nil {
			return err
		}
	}
	return rows.Err()
}
