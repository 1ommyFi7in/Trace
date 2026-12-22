package service

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestQuarterBoundsRespectLocalCalendar(t *testing.T) {
	input, err := parseQuarter(fields{
		"year": json.RawMessage("2027"), "quarter": json.RawMessage("1"),
		"timeZone": json.RawMessage(`"America/New_York"`),
	})
	if err != nil || input.Filter.From.Format(time.RFC3339) != "2027-01-01T05:00:00Z" ||
		input.Filter.Until.Format(time.RFC3339) != "2027-04-01T04:00:00Z" {
		t.Fatalf("wrong quarter: %v %v", input.Filter, err)
	}
}

func TestQuarterMarkdownLiteralAndConsent(t *testing.T) {
	text := "synthetic\r\n<script>\u2028[active link](https://example.invalid)"
	now := time.Date(2027, 1, 2, 9, 0, 0, 0, time.UTC)
	q := quarterInput{Year: 2027, Quarter: 1, Zone: time.UTC}
	entry := store.Entry{ID: "00000000-0000-4000-8000-000000000001", CreatedAt: now, Revision: 1,
		EntryFields: store.EntryFields{Body: text, Kind: "inbox"}}
	first := renderQuarter(q, []store.Entry{entry})
	if !strings.Contains(first.Markdown, "\n    <script>\n    [active link]") {
		t.Fatal("active Markdown or HTML input was not formatted literally")
	}
	entry.Revision++
	if renderQuarter(q, []store.Entry{entry}).Fingerprint == first.Fingerprint {
		t.Fatal("changed revision reused the preview fingerprint")
	}
	params, _ := rpc.Object([]byte(`{"year":2027,"quarter":1,"timeZone":"UTC","private":true,
		"directory":"/tmp","filename":"for-test.md","fingerprint":"` + strings.Repeat("0", 64) + `",
		"ids":["00000000-0000-4000-8000-000000000001"]}`))
	s := Service{}
	_, err := s.quarterRequest(context.Background(), rpc.Request{Method: "quarter.export", Params: params})
	if !errors.Is(err, errQuarterConfirm) {
		t.Fatalf("private export accessed the database without confirmation: %v", err)
	}
}
