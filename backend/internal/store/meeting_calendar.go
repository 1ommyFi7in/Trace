package store

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
)

type CalendarMeeting struct {
	ID              string    `json:"id"`
	Title           string    `json:"title"`
	ProjectTitle    *string   `json:"projectTitle"`
	At              time.Time `json:"at"`
	Scheduled       bool      `json:"scheduled"`
	Completed       bool      `json:"completed"`
	DurationMinutes *int      `json:"durationMinutes,omitempty"`
	MeetingType     *string   `json:"meetingType,omitempty"`
}

func ListCalendarMeetings(ctx context.Context, pool *pgxpool.Pool, from, until time.Time, after *EntryCursor, limit int) ([]CalendarMeeting, error) {
	var at *time.Time
	var id *string
	if after != nil {
		at, id = &after.Time, &after.ID
	}
	// Bound both text fields before transferring them from PostgreSQL.
	rows, err := pool.Query(ctx, `
		SELECT e.id::text, left(split_part(e.body, E'\n', 1), 160), left(p.title, 160),
		       coalesce(e.due_at,e.created_at), e.due_at IS NOT NULL, e.done_at IS NOT NULL,e.duration_minutes,e.meeting_type
		FROM public.entries e LEFT JOIN public.projects p ON p.id=e.project_id
		WHERE e.kind='meeting' AND NOT e.private
		  AND coalesce(e.due_at,e.created_at) >= $1 AND coalesce(e.due_at,e.created_at) < $2
		  AND ($3::timestamptz IS NULL OR (coalesce(e.due_at,e.created_at), e.id) > ($3, $4::uuid))
		ORDER BY coalesce(e.due_at,e.created_at), e.id LIMIT $5`, from, until, at, id, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]CalendarMeeting, 0, limit)
	for rows.Next() {
		var item CalendarMeeting
		if err := rows.Scan(&item.ID, &item.Title, &item.ProjectTitle, &item.At, &item.Scheduled, &item.Completed, &item.DurationMinutes, &item.MeetingType); err != nil {
			return nil, err
		}
		item.At = item.At.UTC()
		items = append(items, item)
	}
	return items, rows.Err()
}
