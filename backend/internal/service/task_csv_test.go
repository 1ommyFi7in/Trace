package service

import (
	"context"
	"encoding/csv"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"

	"local/trace/internal/attachments"
	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestTaskCSVRecord(t *testing.T) {
	due := time.Date(2027, 2, 1, 0, 15, 0, 123456000, time.FixedZone("local", 3*3600))
	row := store.TaskExportRow{Title: "План, \"этап\"\nЗаметки", Project: "=проект", DueAt: &due}
	want := []string{`План, "этап"`, "'=проект", "открыта", "2027-01-31T21:15:00.123456Z"}
	if result := taskCSVRecord(row); !slices.Equal(result, want) {
		t.Fatalf("unexpected CSV fields: %q", result)
	}
	row = store.TaskExportRow{Title: "Задача\rСкрыть", Completed: true}
	if result := taskCSVRecord(row); !slices.Equal(result, []string{"Задача", "", "завершена", ""}) {
		t.Fatalf("unexpected CSV fields: %q", result)
	}
	for _, value := range []string{"=1+1", " +1", "\t-1", "\u200b@name", "\ufeff=1", "＝1"} {
		if got := taskCSVText(value); got != "'"+value {
			t.Errorf("unsafe CSV cell: %q", got)
		}
	}
}

func TestTaskCSVFormulaWithinFieldLimit(t *testing.T) {
	row := store.TaskExportRow{
		Title:   "=" + strings.Repeat("Я", 159),
		Project: "@" + strings.Repeat("🗂", 159),
	}
	want := []string{"'=" + strings.Repeat("Я", 158), "'@" + strings.Repeat("🗂", 158)}
	if got := taskCSVRecord(row)[:2]; !slices.Equal(got, want) {
		t.Fatal("formula protection must fit within 160 Unicode characters in both fields")
	}
}

func TestTaskCSVLimit(t *testing.T) {
	var data taskCSVBuffer
	if _, err := data.Write(make([]byte, attachments.MaxSize)); err != nil {
		t.Fatal(err)
	}
	writer := csv.NewWriter(&data)
	if err := writer.Write([]string{"ещё"}); err != nil {
		t.Fatal(err)
	}
	writer.Flush()
	if !errors.Is(writer.Error(), attachments.ErrSize) || data.Len() != attachments.MaxSize {
		t.Fatal("buffered write exceeded the file limit")
	}
}

func TestTaskCSVInvalidPath(t *testing.T) {
	for _, raw := range []string{
		`{}`, `{"path":null}`, `{"path":"file.csv"}`, `{"path":"/tmp/../file.csv"}`,
		`{"path":"/tmp/file.txt"}`, `{"path":"/tmp/file.csv","private":true}`,
	} {
		params, _ := rpc.Object(json.RawMessage(raw))
		result, problem, stop := new(Service).Handle(context.Background(), rpc.Request{Method: "tasks.exportCSV", Params: params})
		if result != nil || problem == nil || problem.Code != "VALIDATION" || stop {
			t.Fatalf("unexpected result for %s: %v, %v", raw, result, problem)
		}
	}
}
