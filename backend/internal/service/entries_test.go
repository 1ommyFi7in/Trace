package service

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestEntryPatchValidationAndNullableFields(t *testing.T) {
	owner := "00000000-0000-4000-8000-000000000001"
	original := store.EntryFields{Kind: "waiting", Body: "Синтетика", OwnerID: &owner}
	valid, _ := rpc.Object([]byte(`{"kind":"inbox","ownerId":null,"body":"  Текст 🗂\n","participants":[]}`))
	edited, err := applyPatch(original, valid)
	if err != nil || edited.OwnerID != nil || edited.Body != "Текст 🗂" || edited.Participants == nil {
		t.Fatalf("nullable patch or normalization failed: %v", err)
	}
	for _, input := range []string{
		`{"ownerId":null}`, `{"kind":"feedback","private":false}`, `{"private":null}`,
		`{"body":" \u00a0\t "}`, `{"body":"x\u0000y"}`, `{"parentId":"invalid"}`,
	} {
		params, _ := rpc.Object([]byte(input))
		if _, err := applyPatch(original, params); !errors.Is(err, store.ErrEntryInvalid) {
			t.Fatalf("invalid patch accepted: %s", input)
		}
	}
}

func TestEntryAndGoalPreserveMarkdownCodeAndHardBreaks(t *testing.T) {
	input, _ := rpc.Object([]byte(`{"body":"\r\n    # Комментарий  \r\n    вывод\r\n","goalResult":"   \tготово  ","private":true}`))
	edited, err := applyPatch(store.EntryFields{Kind: "goal", Private: true}, input)
	if err != nil || edited.Body != "    # Комментарий  \r\n    вывод\r\n" ||
		edited.GoalResult == nil || *edited.GoalResult != "   \tготово  " {
		t.Fatalf("markdown indentation or spaces were removed: %+v, %v", edited, err)
	}
	const prose = "  Строка  \n    - вложенный список  "
	if got := canonicalEntrySource(prose); got != "Строка  \n    - вложенный список" {
		t.Fatalf("expected historical outer trim and unchanged interior whitespace, got %q", got)
	}
}

func TestEntryPageByteLimitAndCursor(t *testing.T) {
	at, err := time.Parse(time.RFC3339Nano, "2027-01-02T03:04:05.123456Z")
	if err != nil {
		t.Fatal(err)
	}
	item := store.Entry{ID: "00000000-0000-4000-8000-000000000001", CreatedAt: at, UpdatedAt: at,
		EntryFields: store.EntryFields{Kind: "inbox", Body: strings.Repeat("\u0001", 16*1024)}}
	items := make([]store.Entry, 50)
	for index := range items {
		items[index] = item
	}
	page, err := makeEntryPage(items, len(items))
	if err != nil || len(page.Items) == 0 || len(page.Items) >= len(items) || page.NextCursor == nil {
		t.Fatalf("page did not honor byte limit: %v", err)
	}
	data, err := json.Marshal(page)
	if err != nil || len(data) >= rpc.MaxFrame {
		t.Fatal("page exceeds frame limit")
	}
	token, _ := json.Marshal(page.NextCursor)
	cursor := decodeCursor(token)
	if cursor == nil || !cursor.Time.Equal(at) || cursor.ID != item.ID {
		t.Fatal("cursor lost microseconds or ID")
	}
}
