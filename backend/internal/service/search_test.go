package service

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestParseSearch(t *testing.T) {
	for _, tt := range []struct {
		name, input, query string
		limit              int
	}{
		{"literal Cyrillic", `{"query":" \tЁЖ%_\\ "}`, "ёж%_\\", 20},
		{"whitespace", `{"query":" \u2003  ","cursor":null}`, "", 20},
		{"max limit", `{"query":"Ключ","limit":50}`, "ключ", 50},
		{"max query", `{"query":"` + strings.Repeat("Я", 160) + `"}`, strings.Repeat("я", 160), 20},
		{"empty params", `{}`, "", 0},
		{"null query", `{"query":null}`, "", 0},
		{"NUL query", `{"query":"\u0000"}`, "", 0},
		{"long query", `{"query":"` + strings.Repeat("Я", 161) + `"}`, "", 0},
		{"oversize limit", `{"query":"x","limit":51}`, "", 0},
		{"null limit", `{"query":"x","limit":null}`, "", 0},
		{"fractional limit", `{"query":"x","limit":1.2}`, "", 0},
		{"empty cursor", `{"query":"x","cursor":""}`, "", 0},
		{"unsupported filter", `{"query":"x","private":true}`, "", 0},
		{"null preview", `{"query":"x","preview":null}`, "", 0},
		{"string preview", `{"query":"x","preview":"true"}`, "", 0},
		{"null growth", `{"query":"x","includeGrowth":null}`, "", 0},
		{"string growth", `{"query":"x","includeGrowth":"true"}`, "", 0},
	} {
		t.Run(tt.name, func(t *testing.T) {
			params, ok := rpc.Object(json.RawMessage(tt.input))
			if !ok {
				t.Fatal("invalid test parameters")
			}
			input, err := parseSearch(params)
			if tt.limit == 0 {
				if !errors.Is(err, store.ErrEntryInvalid) {
					t.Fatalf("expected validation error, got %v", err)
				}
			} else if err != nil || input.Query != tt.query || input.Limit != tt.limit {
				t.Fatalf("unexpected parsed parameters: %+v, %v", input, err)
			}
		})
	}
}

func TestSearchGrowthOptIn(t *testing.T) {
	for _, raw := range []string{`{"query":"x"}`, `{"query":"x","includeGrowth":false}`, `{"query":"x","includeGrowth":true}`} {
		params, _ := rpc.Object(json.RawMessage(raw))
		input, err := parseSearch(params)
		if err != nil || input.IncludeGrowth != strings.Contains(raw, "true") {
			t.Fatalf("unexpected growth option for %s: %+v, %v", raw, input, err)
		}
	}
}

func TestSearchPreviewOptIn(t *testing.T) {
	for _, raw := range []string{`{"query":"x"}`, `{"query":"x","preview":false}`, `{"query":"x","preview":true}`} {
		params, _ := rpc.Object(json.RawMessage(raw))
		input, err := parseSearch(params)
		if err != nil || input.Preview != strings.Contains(raw, "true") {
			t.Fatalf("unexpected preview option for %s: %+v, %v", raw, input, err)
		}
	}
}

func TestSearchEmptyPage(t *testing.T) {
	service := new(Service)
	params, _ := rpc.Object(json.RawMessage(`{"query":" "}`))
	result, problem, stop := service.Handle(context.Background(), rpc.Request{Method: "search.shared", Params: params})
	if problem != nil || stop {
		t.Fatalf("unexpected handler response: %v, stop=%v", problem, stop)
	}
	response, err := json.Marshal(result)
	if err != nil || string(response) != `{"items":[]}` {
		t.Fatalf("unexpected empty result: %s, %v", response, err)
	}
}

func TestSearchCursorScopeAndLifetime(t *testing.T) {
	service := new(Service)
	hash := sha256.Sum256([]byte("ёж"))
	cursor, err := service.searchCursors.remember(hash, store.SearchKey{Rank: 2, Score: 0.125, Ordinal: 1}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := service.searchCursors[cursor]; !ok {
		t.Fatal("cursor missing from cache")
	}
	request := func(query, token string) error {
		encoded, _ := json.Marshal(map[string]string{"query": query, "cursor": token})
		params, _ := rpc.Object(encoded)
		_, err := service.sharedSearch(context.Background(), params)
		return err
	}
	if err := request("другой", cursor); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatalf("cursor accepted for a different query: %v", err)
	}
	params, _ := rpc.Object(json.RawMessage(`{"query":"ёж","includeGrowth":true,"cursor":"` + cursor + `"}`))
	if _, err := service.sharedSearch(context.Background(), params); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatalf("cursor accepted for a different growth scope: %v", err)
	}
	snapshot := service.searchCursors[cursor]
	snapshot.expires = time.Now().Add(-time.Minute)
	service.searchCursors[cursor] = snapshot
	if err := request("ёж", cursor); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatalf("expired cursor accepted: %v", err)
	}
}
