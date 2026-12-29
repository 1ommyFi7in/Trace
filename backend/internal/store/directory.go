package store

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

type Person struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Role       string     `json:"role"`
	Team       string     `json:"team,omitempty"`
	ArchivedAt *time.Time `json:"archivedAt"`
}

type Project struct {
	ID         string     `json:"id"`
	Title      string     `json:"title"`
	LeadID     *string    `json:"leadId"`
	JiraKey    *string    `json:"jiraKey"`
	State      string     `json:"state"`
	TargetDate *string    `json:"targetDate"`
	ArchivedAt *time.Time `json:"archivedAt"`
}

type DirectoryFilter struct {
	IncludeArchived bool
	After           *string
	Limit           int
	ProjectID       *string
}

const personColumns = "p.id::text,p.name,p.role,p.team,p.archived_at"
const projectColumns = "p.id::text,p.title,p.lead_id::text,p.jira_key,p.state,to_char(p.target_date,'YYYY-MM-DD'),p.archived_at"

func scanPerson(row rowScanner) (Person, error) {
	var item Person
	err := row.Scan(&item.ID, &item.Name, &item.Role, &item.Team, &item.ArchivedAt)
	normalizeTimestamp(item.ArchivedAt)
	return item, directoryError(err)
}

func scanProject(row rowScanner) (Project, error) {
	var item Project
	err := row.Scan(&item.ID, &item.Title, &item.LeadID, &item.JiraKey, &item.State, &item.TargetDate, &item.ArchivedAt)
	normalizeTimestamp(item.ArchivedAt)
	return item, directoryError(err)
}

func normalizeTimestamp(value *time.Time) {
	if value != nil {
		*value = value.UTC()
	}
}

func directoryError(err error) error {
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrEntryNotFound
	}
	return entryWriteError(err)
}

func ListPeople(ctx context.Context, pool *pgxpool.Pool, filter DirectoryFilter) ([]Person, error) {
	rows, err := pool.Query(ctx, "SELECT "+personColumns+`
		FROM public.people p
		WHERE ($1 OR p.archived_at IS NULL) AND ($2::uuid IS NULL OR p.id>$2)
		AND ($3::uuid IS NULL OR EXISTS (
			SELECT 1 FROM public.projects j WHERE j.id=$3 AND j.lead_id=p.id
		) OR EXISTS (
			SELECT 1 FROM public.entries e WHERE e.project_id=$3 AND NOT e.private
			AND (e.owner_id=p.id OR EXISTS (
				SELECT 1 FROM public.participants ep WHERE ep.entry_id=e.id AND ep.person_id=p.id
			))
		))
		ORDER BY p.id LIMIT $4`, filter.IncludeArchived, filter.After, filter.ProjectID, filter.Limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]Person, 0, filter.Limit)
	for rows.Next() {
		item, err := scanPerson(rows)
		if err != nil {
			return nil, err
		}
		result = append(result, item)
	}
	return result, rows.Err()
}

func GetPerson(ctx context.Context, pool *pgxpool.Pool, id string) (Person, error) {
	return scanPerson(pool.QueryRow(ctx, "SELECT "+personColumns+" FROM public.people p WHERE p.id=$1::uuid", id))
}

func CreatePerson(ctx context.Context, pool *pgxpool.Pool, item Person) (Person, error) {
	return scanPerson(pool.QueryRow(ctx, `INSERT INTO public.people AS p (id,name,role,team)
		VALUES ($1::uuid,$2,$3,$4) RETURNING `+personColumns, item.ID, item.Name, item.Role, item.Team))
}

func UpdatePerson(ctx context.Context, pool *pgxpool.Pool, id string, name, role, team *string) (Person, error) {
	return scanPerson(pool.QueryRow(ctx, `UPDATE public.people p SET
		name=COALESCE($2,p.name),role=COALESCE($3,p.role),team=COALESCE($4,p.team)
		WHERE p.id=$1::uuid RETURNING `+personColumns, id, name, role, team))
}

func ArchivePerson(ctx context.Context, pool *pgxpool.Pool, id string) (Person, error) {
	return scanPerson(pool.QueryRow(ctx, `UPDATE public.people p
		SET archived_at=COALESCE(p.archived_at,clock_timestamp())
		WHERE p.id=$1::uuid RETURNING `+personColumns, id))
}

func ListProjects(ctx context.Context, pool *pgxpool.Pool, filter DirectoryFilter) ([]Project, error) {
	rows, err := pool.Query(ctx, "SELECT "+projectColumns+`
		FROM public.projects p WHERE ($1 OR p.archived_at IS NULL)
		AND ($2::uuid IS NULL OR p.id>$2) ORDER BY p.id LIMIT $3`,
		filter.IncludeArchived, filter.After, filter.Limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]Project, 0, filter.Limit)
	for rows.Next() {
		item, err := scanProject(rows)
		if err != nil {
			return nil, err
		}
		result = append(result, item)
	}
	return result, rows.Err()
}

func GetProject(ctx context.Context, pool *pgxpool.Pool, id string) (Project, error) {
	return scanProject(pool.QueryRow(ctx, "SELECT "+projectColumns+" FROM public.projects p WHERE p.id=$1::uuid", id))
}

func CreateProject(ctx context.Context, pool *pgxpool.Pool, item Project) (Project, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return Project{}, err
	}
	defer tx.Rollback(ctx)
	if err := checkActivePerson(ctx, tx, item.LeadID); err != nil {
		return Project{}, err
	}
	created, err := scanProject(tx.QueryRow(ctx, `INSERT INTO public.projects AS p (id,title,lead_id,jira_key,state,target_date)
		VALUES ($1::uuid,$2,$3::uuid,$4,$5,$6::text::date) RETURNING `+projectColumns,
		item.ID, item.Title, item.LeadID, item.JiraKey, item.State, item.TargetDate))
	if err != nil {
		return Project{}, err
	}
	return created, tx.Commit(ctx)
}

func UpdateProject(ctx context.Context, pool *pgxpool.Pool, id string, edit func(Project) Project) (Project, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return Project{}, err
	}
	defer tx.Rollback(ctx)
	current, err := scanProject(tx.QueryRow(ctx, "SELECT "+projectColumns+" FROM public.projects p WHERE p.id=$1::uuid FOR UPDATE", id))
	if err != nil {
		return Project{}, err
	}
	item := edit(current)
	if !sameID(current.LeadID, item.LeadID) {
		if err := checkActivePerson(ctx, tx, item.LeadID); err != nil {
			return Project{}, err
		}
	}
	updated, err := scanProject(tx.QueryRow(ctx, `UPDATE public.projects p SET
		title=$2,lead_id=$3::uuid,jira_key=$4,state=$5,target_date=$6::text::date
		WHERE p.id=$1::uuid RETURNING `+projectColumns,
		id, item.Title, item.LeadID, item.JiraKey, item.State, item.TargetDate))
	if err != nil {
		return Project{}, err
	}
	return updated, tx.Commit(ctx)
}

func ArchiveProject(ctx context.Context, pool *pgxpool.Pool, id string) (Project, error) {
	return scanProject(pool.QueryRow(ctx, `UPDATE public.projects p
		SET archived_at=COALESCE(p.archived_at,clock_timestamp())
		WHERE p.id=$1::uuid RETURNING `+projectColumns, id))
}
