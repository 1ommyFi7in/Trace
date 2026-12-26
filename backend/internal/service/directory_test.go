package service

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestDirectoryPageByteBudgetRetainsCursor(t *testing.T) {
	for _, kind := range []string{"people", "projects", "attachments"} {
		t.Run(kind, func(t *testing.T) {
			type item struct {
				ID   string `json:"id"`
				Text string `json:"text"`
			}
			items := make([]item, 25)
			for i := range items {
				items[i] = item{ID: fmt.Sprintf("%02d", i), Text: strings.Repeat("\u0001", 16000)}
			}
			page, err := paginateDirectory(items, len(items), func(item item) string { return item.ID })
			if err != nil || len(page.Items) == 0 || len(page.Items) >= len(items) || page.NextCursor == nil ||
				*page.NextCursor != page.Items[len(page.Items)-1].ID {
				t.Fatal("directory page did not retain the last delivered cursor")
			}
			encoded, err := json.Marshal(page)
			if err != nil || len(encoded) > rpc.MaxFrame {
				t.Fatal("directory page exceeds the frame limit")
			}
			items[0].Text = strings.Repeat("a", rpc.MaxFrame)
			if _, err := paginateDirectory(items, len(items), func(item item) string { return item.ID }); !errors.Is(err, store.ErrEntryOutput) {
				t.Fatal("oversized single row did not return IO")
			}
		})
	}
}

func TestProjectSummaryRejectsInvalidParamsBeforeStorage(t *testing.T) {
	service := &Service{}
	for _, input := range []string{
		`{}`, `{"id":null}`, `{"id":42}`, `{"id":"123"}`,
		`{"id":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","private":true}`,
	} {
		request := rpc.Request{Method: "projects.summary"}
		if err := json.Unmarshal([]byte(input), &request.Params); err != nil {
			t.Fatal(err)
		}
		_, problem, stop := service.Handle(t.Context(), request)
		if problem == nil || problem.Code != "VALIDATION" || stop {
			t.Fatalf("params %s: got %v, stop=%v", input, problem, stop)
		}
	}
}

func TestProjectSummaryJSON(t *testing.T) {
	summary := store.ProjectSummary{
		ProjectID: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
		AsOf:      time.Date(2026, 12, 26, 12, 0, 0, 123456000, time.UTC),
		Items:     []store.ProjectSummaryItem{},
	}
	const prefix = `{"projectId":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","asOf":"2026-12-26T12:00:00.123456Z",`
	empty, err := json.Marshal(summary)
	if err != nil || string(empty) != prefix+`"openActions":0,"openWaiting":0,"overdue":0,"nextMeeting":null,"items":[]}` {
		t.Fatalf("empty summary: %s, %v", empty, err)
	}
	summary.OpenActions = 1
	summary.Items = append(summary.Items, store.ProjectSummaryItem{
		ID: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", Kind: "action", Title: "Проверить",
	})
	result, err := json.Marshal(summary)
	const item = `{"id":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","kind":"action","title":"Проверить","ownerId":null,"ownerName":null,"dueAt":null,"followUpAt":null}`
	if err != nil || string(result) != prefix+`"openActions":1,"openWaiting":0,"overdue":0,"nextMeeting":null,"items":[`+item+`]}` {
		t.Fatalf("summary with undated item: %s, %v", result, err)
	}
}
