package service

import (
	"bytes"
	"context"
	"encoding/csv"
	"errors"
	"path/filepath"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"local/trace/internal/attachments"
	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

type taskCSVResult struct {
	Path  string `json:"path"`
	Count int    `json:"count"`
}

// Keep the entire export within the limit of the atomic file writer.
type taskCSVBuffer struct{ bytes.Buffer }

func (b *taskCSVBuffer) Write(data []byte) (int, error) {
	if len(data) > attachments.MaxSize-b.Len() {
		return 0, attachments.ErrSize
	}
	return b.Buffer.Write(data)
}

func taskCSVText(value string) string {
	// A title can come from older imports with CR or Unicode line breaks.
	if end := strings.IndexAny(value, "\r\n\u0085\u2028\u2029"); end >= 0 {
		value = value[:end]
	}
	// CSV quoting alone does not prevent spreadsheet formula evaluation.
	start := strings.TrimLeftFunc(value, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsControl(r) || unicode.Is(unicode.Cf, r)
	})
	first, _ := utf8.DecodeRuneInString(start)
	if strings.ContainsRune("=+-@＝＋－＠", first) {
		// Reserve one of the 160 characters for the protective apostrophe.
		text := []rune(value)
		return "'" + string(text[:min(len(text), 159)])
	}
	return value
}

func taskCSVRecord(row store.TaskExportRow) []string {
	status := "открыта"
	if row.Completed {
		status = "завершена"
	}
	var due string
	if row.DueAt != nil {
		due = row.DueAt.UTC().Format(time.RFC3339Nano)
	}
	return []string{taskCSVText(row.Title), taskCSVText(row.Project), status, due}
}

func (s *Service) exportTaskCSV(ctx context.Context, params fields) (any, *rpc.Error, bool) {
	path, ok := stringField(params["path"])
	if !ok || len(params) != 1 || !filepath.IsAbs(path) || filepath.Clean(path) != path ||
		!attachments.ValidName(filepath.Base(path)) || !strings.EqualFold(filepath.Ext(path), ".csv") ||
		strings.IndexFunc(path, unicode.IsControl) >= 0 {
		return nil, &rpc.Error{Code: "VALIDATION", Message: "Выберите абсолютный путь к новому файлу CSV."}, false
	}
	if _, err := s.inspect(ctx); err != nil {
		return nil, recordsProblem(err), false
	}
	var data taskCSVBuffer
	writer := csv.NewWriter(&data)
	writer.UseCRLF = true
	if err := writer.Write([]string{"Название", "Проект", "Статус", "Срок"}); err != nil {
		return nil, taskCSVProblem(err), false
	}
	var result taskCSVResult
	err := store.VisitExportTasks(ctx, s.pool, func(row store.TaskExportRow) error {
		result.Count++
		return writer.Write(taskCSVRecord(row))
	})
	if err != nil {
		return nil, taskCSVProblem(err), false
	}
	writer.Flush()
	if err := writer.Error(); err != nil {
		return nil, taskCSVProblem(err), false
	}
	result.Path, err = attachments.Save(ctx, filepath.Dir(path), filepath.Base(path), data.Bytes())
	if err != nil {
		return nil, taskCSVProblem(attachmentIO(err)), false
	}
	return result, nil, false
}

func taskCSVProblem(err error) *rpc.Error {
	switch {
	case errors.Is(err, attachments.ErrSize):
		return &rpc.Error{Code: "VALIDATION", Message: "Размер CSV превышает 10 МиБ."}
	case errors.Is(err, attachments.ErrExists):
		return &rpc.Error{Code: "CONFLICT", Message: "Файл назначения уже существует."}
	case errors.Is(err, errFileIO):
		return &rpc.Error{Code: "IO", Message: "Не удалось сохранить CSV."}
	default:
		return recordsProblem(err)
	}
}
