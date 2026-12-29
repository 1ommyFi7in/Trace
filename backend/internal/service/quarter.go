package service

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"local/trace/internal/attachments"
	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

type quarterInput struct {
	Year    int
	Quarter int
	Month   int
	Week    string
	Zone    *time.Location
	Filter  store.QuarterFilter
}

type quarterPreview struct {
	Markdown    string `json:"markdown"`
	Fingerprint string `json:"fingerprint"`
}

var (
	errQuarterChanged = errors.New("quarter preview changed")
	errQuarterConfirm = errors.New("private export needs explicit confirmation")
	quarterZoneName   = regexp.MustCompile(`^[A-Za-z0-9_+/-]{1,128}$`)
)

func (s *Service) quarter(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	result, err := s.quarterRequest(ctx, request)
	switch {
	case errors.Is(err, errQuarterChanged):
		return nil, &rpc.Error{Code: "CONFLICT", Message: "Выбранные записи изменились. Обновите предпросмотр."}, false
	case errors.Is(err, errQuarterConfirm):
		return nil, &rpc.Error{Code: "VALIDATION", Message: "Подтвердите отдельный экспорт личных записей."}, false
	case errors.Is(err, attachments.ErrExists):
		return nil, &rpc.Error{Code: "CONFLICT", Message: "Файл назначения уже существует."}, false
	case errors.Is(err, attachments.ErrName):
		return nil, &rpc.Error{Code: "VALIDATION", Message: "Недопустимое имя или каталог Markdown."}, false
	case errors.Is(err, errFileIO):
		return nil, &rpc.Error{Code: "IO", Message: "Не удалось сохранить Markdown."}, false
	default:
		return result, recordsProblem(err), false
	}
}

func (s *Service) quarterRequest(ctx context.Context, request rpc.Request) (any, error) {
	params := request.Params
	input, err := parseQuarter(params)
	if err != nil {
		return nil, err
	}
	if request.Method == "quarter.list" {
		var cursor *store.EntryCursor
		limit := 50
		for key, raw := range params {
			switch key {
			case "cursor":
				if string(raw) != "null" {
					cursor = decodeCursor(raw)
					if cursor == nil {
						return nil, store.ErrEntryInvalid
					}
				}
			case "limit":
				var valid bool
				limit, valid = pageLimit(raw)
				if !valid {
					return nil, store.ErrEntryInvalid
				}
			default:
				return nil, store.ErrEntryInvalid
			}
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, err
		}
		items, err := store.ListQuarter(ctx, s.pool, input.Filter, cursor, limit+1)
		if err != nil {
			return nil, err
		}
		return makeEntryPage(items, limit)
	}

	selection, ok := participantIDs(params["ids"])
	if !ok || len(selection) == 0 || len(selection) > 100 {
		return nil, store.ErrEntryInvalid
	}
	isExport := request.Method == "quarter.export"
	var directory, filename, fingerprint string
	if isExport {
		directory, _ = stringField(params["directory"])
		filename, _ = stringField(params["filename"])
		fingerprint, _ = stringField(params["fingerprint"])
		if !filepath.IsAbs(directory) || !attachments.ValidName(filename) || !strings.EqualFold(filepath.Ext(filename), ".md") {
			return nil, attachments.ErrName
		}
		validFingerprint, err := hex.DecodeString(fingerprint)
		if err != nil || len(validFingerprint) != sha256.Size {
			return nil, store.ErrEntryInvalid
		}
		var confirmation *bool
		if raw := params["confirmedPrivate"]; raw != nil && (json.Unmarshal(raw, &confirmation) != nil || confirmation == nil) {
			return nil, store.ErrEntryInvalid
		}
		if input.Filter.Private && (confirmation == nil || !*confirmation) {
			return nil, errQuarterConfirm
		}
	} else if len(params) != 1 {
		return nil, store.ErrEntryInvalid
	}
	for key := range params {
		if key == "ids" {
			continue
		}
		switch key {
		case "directory", "filename", "fingerprint", "confirmedPrivate":
			if isExport {
				continue
			}
		}
		return nil, store.ErrEntryInvalid
	}
	if _, err := s.inspect(ctx); err != nil {
		return nil, err
	}

	var result any
	err = store.WithQuarterEntries(ctx, s.pool, input.Filter, selection, func(items []store.Entry) error {
		preview := renderQuarter(input, items)
		encoded, err := json.Marshal(preview)
		if err != nil || len(encoded) > store.MaxEntryResultBytes {
			return store.ErrEntryOutput
		}
		if !isExport {
			result = preview
			return nil
		}
		if preview.Fingerprint != fingerprint {
			return errQuarterChanged
		}
		path, err := attachments.Save(ctx, directory, filename, []byte(preview.Markdown))
		if err != nil {
			return attachmentIO(err)
		}
		result = map[string]string{"path": path}
		return nil
	})
	return result, err
}

func parseQuarter(params fields) (quarterInput, error) {
	var input quarterInput
	private, ok := readPrivate(params)
	if !ok {
		return input, store.ErrEntryInvalid
	}
	input.Filter.Private = private
	if input.Filter.PersonID, ok = quarterFilterID(params, "personId"); !ok {
		return input, store.ErrEntryInvalid
	}
	if input.Filter.ProjectID, ok = quarterFilterID(params, "projectId"); !ok {
		return input, store.ErrEntryInvalid
	}
	zone, from, until, err := input.bounds(params)
	if err != nil {
		return input, err
	}
	delete(params, "year")
	delete(params, "quarter")
	delete(params, "month")
	delete(params, "week")
	delete(params, "timeZone")
	input.Zone = zone
	input.Filter.From, input.Filter.Until = from, until
	return input, nil
}

func quarterFilterID(params fields, key string) (*string, bool) {
	raw, present := params[key]
	if !present {
		return nil, true
	}
	delete(params, key)
	id, ok := entryID(raw)
	return &id, ok
}

func (input *quarterInput) bounds(params fields) (*time.Location, time.Time, time.Time, error) {
	invalid := store.ErrEntryInvalid
	if raw, present := params["week"]; present {
		if params["year"] != nil || params["quarter"] != nil || params["month"] != nil ||
			json.Unmarshal(raw, &input.Week) != nil {
			return nil, time.Time{}, time.Time{}, invalid
		}
		first, err := time.Parse(time.DateOnly, input.Week)
		if err != nil || first.Year() < 1 || first.Weekday() != time.Monday {
			return nil, time.Time{}, time.Time{}, invalid
		}
		return localDates(first, first.AddDate(0, 0, 7), params["timeZone"])
	}
	if json.Unmarshal(params["year"], &input.Year) != nil || input.Year < 1 || input.Year > 9999 {
		return nil, time.Time{}, time.Time{}, invalid
	}
	if raw, present := params["month"]; present {
		if params["quarter"] != nil || json.Unmarshal(raw, &input.Month) != nil || input.Month < 1 || input.Month > 12 {
			return nil, time.Time{}, time.Time{}, invalid
		}
		return localMonths(input.Year, time.Month(input.Month), 1, params["timeZone"])
	}
	if json.Unmarshal(params["quarter"], &input.Quarter) != nil || input.Quarter < 1 || input.Quarter > 4 {
		return nil, time.Time{}, time.Time{}, invalid
	}
	return localMonths(input.Year, time.Month((input.Quarter-1)*3+1), 3, params["timeZone"])
}

func localMonths(year int, month time.Month, count int, rawZone json.RawMessage) (*time.Location, time.Time, time.Time, error) {
	first := time.Date(year, month, 1, 0, 0, 0, 0, time.UTC)
	return localDates(first, first.AddDate(0, count, 0), rawZone)
}

func localDates(first, last time.Time, rawZone json.RawMessage) (*time.Location, time.Time, time.Time, error) {
	name, ok := stringField(rawZone)
	if !ok || name == "Local" || !quarterZoneName.MatchString(name) {
		return nil, time.Time{}, time.Time{}, store.ErrEntryInvalid
	}
	zone, err := time.LoadLocation(name)
	if err != nil {
		return nil, time.Time{}, time.Time{}, store.ErrEntryInvalid
	}
	from, err := firstLocalDate(first.Add(-36*time.Hour), first, zone)
	if err != nil {
		return nil, time.Time{}, time.Time{}, err
	}
	until, err := firstLocalDate(last.Add(-36*time.Hour), last, zone)
	return zone, from, until, err
}

func renderQuarter(q quarterInput, entries []store.Entry) quarterPreview {
	var report strings.Builder
	if q.Filter.Private {
		report.WriteString("# Личная фактура")
	} else {
		report.WriteString("# Фактура")
	}
	switch {
	case q.Week != "":
		fmt.Fprintf(&report, " — неделя с %s", q.Week)
	case q.Month != 0:
		fmt.Fprintf(&report, " — %d, месяц %02d", q.Year, q.Month)
	default:
		fmt.Fprintf(&report, " — %d, квартал %d", q.Year, q.Quarter)
	}
	fmt.Fprintf(&report, "\n\nКритерий: дата создания записи (%s).\n\n", q.Zone)
	for _, item := range entries {
		fmt.Fprintf(&report, "## %s — %s\n\n", item.CreatedAt.In(q.Zone).Format(time.DateOnly), entryKindTitle(item.Kind))
		markdownLiteral(&report, item.Body)
		if q.Filter.Private && item.GoalResult != nil {
			report.WriteString("Результат, записанный вручную:\n\n")
			markdownLiteral(&report, *item.GoalResult)
		}
	}
	markdown := report.String()
	// Bind the preview to the exact text and revisions of the selected rows.
	h := sha256.New()
	fmt.Fprintln(h, markdown)
	// Preserve legacy quarter fingerprints. A new filter must not approve
	// another selection merely because it rendered the same visible rows.
	if q.Filter.ProjectID != nil {
		fmt.Fprintf(h, "project:%s\n", *q.Filter.ProjectID)
	}
	if q.Filter.PersonID != nil {
		fmt.Fprintf(h, "person:%s\n", *q.Filter.PersonID)
	}
	for _, item := range entries {
		fmt.Fprintf(h, "%s:%d\n", item.ID, item.Revision)
	}
	return quarterPreview{Markdown: markdown, Fingerprint: hex.EncodeToString(h.Sum(nil))}
}

func markdownLiteral(report *strings.Builder, text string) {
	text = strings.NewReplacer("\r\n", "\n", "\r", "\n", "\u0085", "\n", "\u2028", "\n", "\u2029", "\n").Replace(text)
	for _, line := range strings.Split(text, "\n") {
		fmt.Fprintf(report, "    %s\n", line)
	}
	report.WriteByte('\n')
}

func entryKindTitle(kind string) string {
	kinds := []string{"inbox", "action", "waiting", "decision", "meeting", "feedback", "risk", "goal"}
	labels := []string{"Входящая запись", "Действие", "Ожидание", "Решение", "Встреча", "Обратная связь", "Риск", "Цель"}
	if index := slices.Index(kinds, kind); index >= 0 {
		return labels[index]
	}
	return "Запись"
}
