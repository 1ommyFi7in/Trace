package store

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// GrowthPrefix identifies one key per application for independent replica merges.
// These records never enter the entries index, reports or the activity feed.
const GrowthPrefix = "system.growth.v1."

type GrowthRequest struct {
	ID             string    `json:"id"`
	PersonID       string    `json:"personId"`
	GradeFrom      string    `json:"gradeFrom"`
	GradeTo        string    `json:"gradeTo"`
	ProfessionFrom string    `json:"professionFrom"`
	ProfessionTo   string    `json:"professionTo"`
	Status         string    `json:"status"`
	Link           string    `json:"link"`
	Notes          string    `json:"notes"`
	Materials      string    `json:"materials"`
	Revision       int64     `json:"revision"`
	UpdatedAt      time.Time `json:"updatedAt"`
}

func ListGrowth(ctx context.Context, pool *pgxpool.Pool, filter DirectoryFilter) ([]GrowthRequest, error) {
	after := GrowthPrefix
	if filter.After != nil {
		after += *filter.After
	}
	rows, err := pool.Query(ctx, `SELECT value FROM public.preferences
 WHERE key LIKE '`+GrowthPrefix+`%' AND key > $1 ORDER BY key LIMIT $2`, after, filter.Limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := make([]GrowthRequest, 0, filter.Limit)
	for rows.Next() {
		var item GrowthRequest
		if err := rows.Scan(&item); err != nil {
			return nil, err
		}
		items = append(items, item)
	}
	return items, rows.Err()
}

func SaveGrowth(ctx context.Context, pool *pgxpool.Pool, item GrowthRequest) (GrowthRequest, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return GrowthRequest{}, err
	}
	defer tx.Rollback(ctx)
	key := GrowthPrefix + item.ID
	var old GrowthRequest
	err = tx.QueryRow(ctx, `SELECT value FROM public.preferences WHERE key=$1 FOR UPDATE`, key).Scan(&old)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		if item.Revision != 0 {
			return GrowthRequest{}, ErrEntryNotFound
		}
	case err != nil:
		return GrowthRequest{}, err
	case old.ID != item.ID || old.Revision != item.Revision:
		// A retry after a lost response must not create another version.
		if old.ID == item.ID && old.Revision == item.Revision+1 && old.PersonID == item.PersonID &&
			old.GradeFrom == item.GradeFrom && old.GradeTo == item.GradeTo &&
			old.ProfessionFrom == item.ProfessionFrom && old.ProfessionTo == item.ProfessionTo &&
			old.Status == item.Status && old.Link == item.Link &&
			old.Notes == item.Notes && old.Materials == item.Materials {
			return old, nil
		}
		return GrowthRequest{}, ErrEntryConflict
	}
	if old.PersonID != item.PersonID {
		if err := checkActivePerson(ctx, tx, &item.PersonID); err != nil {
			return GrowthRequest{}, err
		}
	}
	item.Revision++
	item.UpdatedAt = time.Now().UTC()
	if item.Revision == 1 {
		_, err = tx.Exec(ctx, `INSERT INTO public.preferences (key,value) VALUES ($1,$2)`, key, item)
	} else {
		_, err = tx.Exec(ctx, `UPDATE public.preferences SET value=$2 WHERE key=$1`, key, item)
	}
	if err != nil {
		return GrowthRequest{}, entryWriteError(err)
	}
	return item, tx.Commit(ctx)
}
