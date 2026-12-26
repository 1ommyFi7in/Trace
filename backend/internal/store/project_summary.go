package store

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type ProjectSummary struct {
	ProjectID   string               `json:"projectId"`
	AsOf        time.Time            `json:"asOf"`
	OpenActions int64                `json:"openActions"`
	OpenWaiting int64                `json:"openWaiting"`
	Overdue     int64                `json:"overdue"`
	NextMeeting *ProjectMeeting      `json:"nextMeeting"`
	Items       []ProjectSummaryItem `json:"items"`
}

type ProjectMeeting struct {
	ID    string    `json:"id"`
	Title string    `json:"title"`
	At    time.Time `json:"at"`
}

type ProjectSummaryItem struct {
	ID         string     `json:"id"`
	Kind       string     `json:"kind"`
	Title      string     `json:"title"`
	OwnerID    *string    `json:"ownerId"`
	OwnerName  *string    `json:"ownerName"`
	DueAt      *time.Time `json:"dueAt"`
	FollowUpAt *time.Time `json:"followUpAt"`
}

// One statement keeps the counts, meeting and priority list in the same snapshot.
// Fetch the bodies and historical owner names only after limiting the result.
func GetProjectSummary(ctx context.Context, pool *pgxpool.Pool, id string, asOf time.Time) (ProjectSummary, error) {
	rows, err := pool.Query(ctx, `
		WITH visible AS (
			SELECT id, kind, due_at, follow_up_at, owner_id
			FROM public.entries
			WHERE project_id=$1::uuid AND NOT private AND done_at IS NULL
			  AND kind IN ('action','waiting','meeting')
		), totals AS (
			SELECT count(*) FILTER (WHERE kind='action') AS actions,
			       count(*) FILTER (WHERE kind='waiting') AS waiting,
			       count(*) FILTER (WHERE kind IN ('action','waiting') AND due_at<$2) AS overdue
			FROM visible
		), meeting AS (
			SELECT id, due_at FROM visible
			WHERE kind='meeting' AND due_at >= $2
			ORDER BY due_at, id LIMIT 1
		), priority AS (
			SELECT *, CASE WHEN due_at<$2 THEN 0 ELSE 1 END AS bucket,
			       CASE WHEN due_at<$2 THEN due_at ELSE least(due_at, follow_up_at) END AS priority_at
			FROM visible WHERE kind IN ('action','waiting')
			ORDER BY bucket, priority_at NULLS LAST, id LIMIT 5
		)
		SELECT totals.actions, totals.waiting, totals.overdue,
		       meeting.id::text, left(split_part(m.body, E'\n', 1), 160), meeting.due_at,
		       priority.id::text, priority.kind, left(split_part(e.body, E'\n', 1), 160),
		       priority.owner_id::text, left(person.name, 160), priority.due_at, priority.follow_up_at
		FROM public.projects project CROSS JOIN totals
		LEFT JOIN meeting ON true
		LEFT JOIN public.entries m ON m.id=meeting.id
		LEFT JOIN priority ON true
		LEFT JOIN public.entries e ON e.id=priority.id
		LEFT JOIN public.people person ON person.id=priority.owner_id
		WHERE project.id=$1::uuid
		ORDER BY priority.bucket, priority.priority_at NULLS LAST, priority.id`, id, asOf)
	if err != nil {
		return ProjectSummary{}, err
	}
	defer rows.Close()

	var summary ProjectSummary
	for rows.Next() {
		var meetingID, meetingTitle, itemID, kind, title *string
		var meetingAt *time.Time
		var item ProjectSummaryItem
		if err := rows.Scan(&summary.OpenActions, &summary.OpenWaiting, &summary.Overdue,
			&meetingID, &meetingTitle, &meetingAt, &itemID, &kind, &title,
			&item.OwnerID, &item.OwnerName, &item.DueAt, &item.FollowUpAt); err != nil {
			return ProjectSummary{}, err
		}
		if summary.Items == nil {
			summary.ProjectID, summary.AsOf = id, asOf
			summary.Items = make([]ProjectSummaryItem, 0, 5)
			if meetingID != nil {
				summary.NextMeeting = &ProjectMeeting{ID: *meetingID, Title: *meetingTitle, At: meetingAt.UTC()}
			}
		}
		if itemID != nil {
			item.ID, item.Kind, item.Title = *itemID, *kind, *title
			normalizeTimestamp(item.DueAt)
			normalizeTimestamp(item.FollowUpAt)
			summary.Items = append(summary.Items, item)
		}
	}
	if err := rows.Err(); err != nil {
		return ProjectSummary{}, err
	}
	if summary.Items == nil {
		return ProjectSummary{}, ErrEntryNotFound
	}
	return summary, nil
}
