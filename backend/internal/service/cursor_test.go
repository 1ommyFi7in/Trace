package service

import (
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"testing"
	"time"

	"local/trace/internal/store"
)

func TestPageCursorFormat(t *testing.T) {
	for _, raw := range []string{`""`, `123`, `"foo"`, `"!!!!!!!!!!!!!!!!!!!!!!"`, `"AAAAAAAAAAAAAAAAAAAAAAA"`, `"AAAAAAAAAAAAAAAAAAAA\r\n"`} {
		if _, err := parsePageCursor([]byte(raw)); !errors.Is(err, store.ErrEntryInvalid) {
			t.Fatalf("accepted malformed token %q", raw)
		}
	}
	if token, err := parsePageCursor([]byte("null")); err != nil || token != "" {
		t.Fatal("null should start a new page")
	}
}

func TestCursorExpiryAndReuse(t *testing.T) {
	var cache cursorCache[string, int]
	start := time.Unix(100, 0)
	token, err := cache.remember("scope", 42, start)
	if err != nil {
		t.Fatal(err)
	}
	decoded, err := base64.RawURLEncoding.DecodeString(token)
	if err != nil || len(decoded) != 16 || len(token) != 22 {
		t.Fatal("invalid token format")
	}
	for _, invalid := range []string{"", "garbage", "!!!!!!!!!!!!!!!!!!!!!!", "AAAAAAAAAAAAAAAAAAAAAA"} {
		if _, err := cache.lookup(invalid, "scope", start); !errors.Is(err, store.ErrEntryInvalid) {
			t.Fatal("accepted invalid token")
		}
	}
	if _, err := cache.lookup(token, "other", start); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatal("accepted different scope")
	}
	expires := start.Add(10 * time.Minute)
	for _, now := range []time.Time{start, expires.Add(-time.Nanosecond)} {
		if got, err := cache.lookup(token, "scope", now); err != nil || got != 42 {
			t.Fatalf("repeated lookup failed: %v, %v", got, err)
		}
	}
	if _, err := cache.lookup(token, "scope", expires); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatal("accepted expired cursor")
	}
	if _, err := cache.remember("scope", 43, expires); err != nil || len(cache) != 1 {
		t.Fatal("expired cursor was not removed")
	}
}

func TestCursorLimitAndIsolation(t *testing.T) {
	var s Service
	now := time.Unix(100, 0)
	scope := focusScope{Zone: "UTC"}
	focusToken, err := s.focusCursors.remember(scope, store.FocusQuery{}, now)
	if err != nil {
		t.Fatal(err)
	}
	hash := sha256.Sum256([]byte("test"))
	key := store.SearchKey{Rank: 1, Score: 0.125, Ordinal: 3, ID: "00000000-0000-4000-8000-000000000001"}
	var tokens []string
	for i := range 128 {
		token, err := s.searchCursors.remember(hash, key, now.Add(time.Duration(i)*time.Second))
		if err != nil {
			t.Fatal(err)
		}
		tokens = append(tokens, token)
	}
	if _, err := s.searchCursors.lookup(tokens[0], hash, now); err != nil {
		t.Fatal("oldest cursor evicted at capacity")
	}
	if _, err := s.searchCursors.remember(hash, key, now.Add(128*time.Second)); err != nil {
		t.Fatal(err)
	}
	if len(s.searchCursors) != 128 {
		t.Fatal("search cache exceeded capacity")
	}
	if _, err := s.searchCursors.lookup(tokens[0], hash, now); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatal("oldest cursor survived eviction")
	}
	if got, err := s.searchCursors.lookup(tokens[1], hash, now); err != nil || got != key {
		t.Fatal("lost the next cursor or its full ranking key")
	}
	if _, err := s.focusCursors.lookup(focusToken, scope, now); err != nil {
		t.Fatal("search evicted a focus cursor")
	}
	if _, err := s.focusCursors.lookup(tokens[1], scope, now); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatal("accepted a search cursor in focus")
	}
}

func TestCursorWorkspaceAndPoolReset(t *testing.T) {
	for _, tc := range []struct {
		name  string
		reset func(*Service)
	}{
		{"workspace", func(s *Service) { s.useWorkspace("other") }},
		{"pool", (*Service).closePool},
		{"close", (*Service).Close},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var s Service
			s.useWorkspace("initial")
			now := time.Unix(100, 0)
			scope := focusScope{Zone: "UTC"}
			hash := sha256.Sum256([]byte("test"))
			focusToken, err := s.focusCursors.remember(scope, store.FocusQuery{}, now)
			if err != nil {
				t.Fatal(err)
			}
			searchToken, err := s.searchCursors.remember(hash, store.SearchKey{}, now)
			if err != nil {
				t.Fatal(err)
			}
			s.useWorkspace("initial")
			if len(s.focusCursors) != 1 || len(s.searchCursors) != 1 {
				t.Fatal("inspection of the same workspace cleared cursors")
			}
			tc.reset(&s)
			s.useWorkspace("initial")
			if _, err := s.focusCursors.lookup(focusToken, scope, now); !errors.Is(err, store.ErrEntryInvalid) {
				t.Fatal("focus cursor survived reset")
			}
			if _, err := s.searchCursors.lookup(searchToken, hash, now); !errors.Is(err, store.ErrEntryInvalid) {
				t.Fatal("search cursor survived reset")
			}
		})
	}
}
