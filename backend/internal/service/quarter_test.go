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

func TestReportPeriodsAndFilters(t *testing.T) {
	const id = "00000000-0000-4000-8000-000000000001"
	for _, test := range []struct{ period, from, until string }{
		{`"week":"2027-03-08"`, "2027-03-08T05:00:00Z", "2027-03-15T04:00:00Z"},
		{`"week":"2027-11-01"`, "2027-11-01T04:00:00Z", "2027-11-08T05:00:00Z"},
		{`"year":2024,"month":2`, "2024-02-01T05:00:00Z", "2024-03-01T05:00:00Z"},
	} {
		params, _ := rpc.Object([]byte(`{"timeZone":"America/New_York","personId":"` + id +
			`","projectId":"` + id + `","private":true,` + test.period + `}`))
		input, err := parseQuarter(params)
		if err != nil || len(params) != 0 || !input.Filter.Private ||
			input.Filter.PersonID == nil || *input.Filter.PersonID != id ||
			input.Filter.ProjectID == nil || *input.Filter.ProjectID != id ||
			input.Filter.From.Format(time.RFC3339) != test.from ||
			input.Filter.Until.Format(time.RFC3339) != test.until {
			t.Fatalf("wrong period %s: %v %v", test.period, input.Filter, err)
		}
	}
	for _, invalid := range []string{
		`"week":"2027-03-09"`, `"week":"2027-02-29"`, `"week":null`, `"week":"2027-03-08","year":2027`,
		`"year":2027,"month":13`, `"year":2027,"month":1,"quarter":1`, `"month":1`,
		`"year":2027,"quarter":1,"projectId":null`, `"year":2027,"quarter":1,"personId":"bad"`,
	} {
		params, _ := rpc.Object([]byte(`{"timeZone":"UTC",` + invalid + `}`))
		if _, err := parseQuarter(params); !errors.Is(err, store.ErrEntryInvalid) {
			t.Fatalf("accepted invalid report: %s", invalid)
		}
	}
}

func TestReportFingerprintIncludesFilter(t *testing.T) {
	q := quarterInput{Year: 2027, Quarter: 1, Zone: time.UTC}
	entry := store.Entry{ID: "00000000-0000-4000-8000-000000000001", CreatedAt: time.Unix(0, 0), Revision: 1}
	legacy := renderQuarter(q, []store.Entry{entry})
	if !strings.HasPrefix(legacy.Markdown, "# Фактура — 2027, квартал 1\n\nКритерий: дата создания записи (UTC).") {
		t.Fatal("legacy quarterly text changed")
	}
	q.Filter.ProjectID = &entry.ID
	filtered := renderQuarter(q, []store.Entry{entry})
	q.Filter.PersonID = &entry.ID
	if legacy.Fingerprint == filtered.Fingerprint || filtered.Fingerprint == renderQuarter(q, []store.Entry{entry}).Fingerprint {
		t.Fatal("filter change reused the old preview")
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
