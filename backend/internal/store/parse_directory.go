package store

import (
	"context"

	"github.com/jackc/pgx/v5/pgxpool"
)

type ParseCard struct {
	ID, Name string
	Project  bool
	JiraKey  string
}

// VisitParseCards reads both directories from one statement snapshot.
func VisitParseCards(ctx context.Context, pool *pgxpool.Pool, visit func(ParseCard)) error {
	rows, err := pool.Query(ctx, `
		SELECT id::text, name, false, '' FROM public.people WHERE archived_at IS NULL
		UNION ALL
		SELECT id::text, title, true, COALESCE(jira_key, '') FROM public.projects WHERE archived_at IS NULL`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var card ParseCard
		if err := rows.Scan(&card.ID, &card.Name, &card.Project, &card.JiraKey); err != nil {
			return err
		}
		visit(card)
	}
	return rows.Err()
}
