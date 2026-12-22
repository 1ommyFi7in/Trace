package store

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

type Attachment struct {
	ID          string `json:"id"`
	EntryID     string `json:"entryId"`
	Filename    string `json:"filename"`
	ContentType string `json:"contentType"`
	Size        int    `json:"size"`
}

const attachmentColumns = "a.id::text,a.entry_id::text,a.filename,a.content_type,octet_length(a.content)"

func ScanAttachment(row rowScanner) (Attachment, error) {
	var item Attachment
	err := row.Scan(&item.ID, &item.EntryID, &item.Filename, &item.ContentType, &item.Size)
	return item, directoryError(err)
}

func AddAttachment(ctx context.Context, pool *pgxpool.Pool, item Attachment, private bool, data []byte) (Attachment, error) {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return Attachment{}, err
	}
	defer tx.Rollback(ctx)
	if err := lockEntry(ctx, tx, item.EntryID, &private); err != nil {
		return Attachment{}, err
	}
	saved, err := ScanAttachment(tx.QueryRow(ctx, `INSERT INTO public.attachments AS a
		(id,entry_id,filename,content_type,content) VALUES ($1::uuid,$2::uuid,$3,$4,$5)
		ON CONFLICT (id) DO NOTHING RETURNING `+attachmentColumns,
		item.ID, item.EntryID, item.Filename, item.ContentType, data))
	if errors.Is(err, ErrEntryNotFound) {
		saved, err = ScanAttachment(tx.QueryRow(ctx, "SELECT "+attachmentColumns+`
			FROM public.attachments a WHERE a.id=$1::uuid AND a.entry_id=$2::uuid
			AND a.filename=$3 AND a.content_type=$4 AND a.content=$5`,
			item.ID, item.EntryID, item.Filename, item.ContentType, data))
		if errors.Is(err, ErrEntryNotFound) {
			return Attachment{}, ErrEntryConflict
		}
	} else if err != nil {
		return Attachment{}, err
	}
	if err != nil {
		return Attachment{}, err
	}
	return saved, tx.Commit(ctx)
}

func ListAttachments(ctx context.Context, pool *pgxpool.Pool, entry string, private bool, after *string, limit int) ([]Attachment, error) {
	tx, err := pool.BeginTx(ctx, pgx.TxOptions{AccessMode: pgx.ReadOnly, IsoLevel: pgx.RepeatableRead})
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	var exists bool
	if err := tx.QueryRow(ctx, "SELECT EXISTS(SELECT 1 FROM public.entries WHERE id=$1::uuid AND private=$2)", entry, private).
		Scan(&exists); err != nil {
		return nil, err
	}
	if !exists {
		return nil, ErrEntryNotFound
	}
	rows, err := tx.Query(ctx, "SELECT "+attachmentColumns+` FROM public.attachments a
		WHERE a.entry_id=$1::uuid AND ($2::uuid IS NULL OR a.id>$2)
		ORDER BY a.id LIMIT $3`, entry, after, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	result := make([]Attachment, 0, limit)
	for rows.Next() {
		item, err := ScanAttachment(rows)
		if err != nil {
			return nil, err
		}
		result = append(result, item)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return result, tx.Commit(ctx)
}

func AttachmentContent(ctx context.Context, pool *pgxpool.Pool, entry, id string, private bool) (string, []byte, error) {
	var name string
	var data []byte
	err := pool.QueryRow(ctx, `SELECT a.filename,a.content FROM public.attachments a
		JOIN public.entries e ON e.id=a.entry_id WHERE a.id=$1::uuid AND e.id=$2::uuid AND e.private=$3`,
		id, entry, private).Scan(&name, &data)
	return name, data, directoryError(err)
}

func RemoveAttachment(ctx context.Context, pool *pgxpool.Pool, entry, id string, private bool) error {
	tx, err := pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if err := lockEntry(ctx, tx, entry, &private); err != nil {
		return err
	}
	result, err := tx.Exec(ctx, "DELETE FROM public.attachments WHERE id=$1::uuid AND entry_id=$2::uuid", id, entry)
	if err != nil {
		return err
	}
	if result.RowsAffected() == 0 {
		return ErrEntryNotFound
	}
	return tx.Commit(ctx)
}
