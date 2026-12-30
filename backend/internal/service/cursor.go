package service

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"time"

	"local/trace/internal/store"
)

const (
	cursorBytes = 16
	cursorLimit = 128
	cursorTTL   = 10 * time.Minute
)

func parsePageCursor(raw json.RawMessage) (string, error) {
	if string(raw) == "null" {
		return "", nil
	}
	token, ok := stringField(raw)
	if !ok || len(token) != base64.RawURLEncoding.EncodedLen(cursorBytes) {
		return "", store.ErrEntryInvalid
	}
	if decoded, err := base64.RawURLEncoding.DecodeString(token); err != nil || len(decoded) != cursorBytes {
		return "", store.ErrEntryInvalid
	}
	return token, nil
}

type cursorEntry[S comparable, V any] struct {
	scope   S
	value   V
	expires time.Time
}

// RPC dispatch completes one request before starting the next. Each method
// owns a separate cache, with a lifetime independent of the Focus clock.
type cursorCache[S comparable, V any] map[string]cursorEntry[S, V]

func (cache cursorCache[S, V]) lookup(token string, scope S, now time.Time) (V, error) {
	entry, ok := cache[token]
	if !ok || entry.scope != scope || !entry.expires.After(now) {
		var zero V
		return zero, store.ErrEntryInvalid
	}
	return entry.value, nil
}

func (cache *cursorCache[S, V]) remember(scope S, value V, now time.Time) (string, error) {
	var id [cursorBytes]byte
	if _, err := rand.Read(id[:]); err != nil {
		return "", err
	}
	token := base64.RawURLEncoding.EncodeToString(id[:])
	if *cache == nil {
		*cache = make(cursorCache[S, V])
	}
	var oldest string
	for key, entry := range *cache {
		if !entry.expires.After(now) {
			delete(*cache, key)
		} else if oldest == "" || entry.expires.Before((*cache)[oldest].expires) {
			oldest = key
		}
	}
	if len(*cache) >= cursorLimit {
		delete(*cache, oldest)
	}
	(*cache)[token] = cursorEntry[S, V]{scope: scope, value: value, expires: now.Add(cursorTTL)}
	return token, nil
}

func (s *Service) useWorkspace(workspace string) {
	if s.cursorWorkspace != workspace {
		s.resetCursors(workspace)
	}
}

func (s *Service) resetCursors(workspace string) {
	s.cursorWorkspace = workspace
	s.focusCursors = nil
	s.searchCursors = nil
	s.historyCursors = nil
}

// Validate the token before opening a connection, then ensure inspection
// hasn't switched workspaces since the snapshot was read.
func (s *Service) inspectPage(ctx context.Context, token string) error {
	workspace := s.cursorWorkspace
	metadata, err := s.inspect(ctx)
	if err != nil {
		return err
	}
	if token != "" && metadata.Workspace != workspace {
		return store.ErrEntryInvalid
	}
	return nil
}
