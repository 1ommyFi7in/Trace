// Package service handles protocol methods against a single locked profile.
package service

import (
	"context"
	"errors"
	"os"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"local/trace/internal/config"
	"local/trace/internal/rpc"
	"local/trace/internal/store"
	"local/trace/migrations"
)

type Service struct {
	profile       config.Profile
	build         string
	lock          *os.File
	pool          *pgxpool.Pool
	now           func() (time.Time, error)
	focusCursors  map[string]focusCursor
	searchCursors map[string]searchCursor
	registry      []migrations.Migration
	registryErr   error
	developerState
}

func New(profile config.Profile, build string) *Service {
	now := profile.Clock
	if now == nil {
		now = func() (time.Time, error) { return time.Now(), nil }
	}
	registry, err := migrations.Load(profile.TestSchemaV2)
	return &Service{profile: profile, build: build, now: now, registry: registry, registryErr: err}
}

func (s *Service) AcquireLock() error {
	if s.lock != nil {
		return nil
	}
	lock, err := s.profile.Lock()
	if err == nil {
		s.lock = lock
	}
	return err
}

func (s *Service) Close() {
	s.closePool()
	s.focusCursors = nil
	if s.lock != nil {
		s.lock.Close()
		s.lock = nil
	}
}

func (s *Service) closePool() {
	s.searchCursors = nil
	if s.pool != nil {
		s.pool.Close()
		s.pool = nil
	}
}

func (s *Service) Handle(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	switch request.Method {
	case "meeting.createWithActions", "meeting.agenda", "meeting.calendar", "meeting.importConflict":
		return s.meetings(ctx, request)
	case "quarter.list", "quarter.preview", "quarter.export":
		return s.quarter(ctx, request)
	case "focus.list":
		return s.focus(ctx, request.Params)
	case "focus.explain":
		return s.explainFocus(ctx, request.Params)
	case "search.shared":
		result, err := s.sharedSearch(ctx, request.Params)
		return result, recordsProblem(err), false
	case "attachments.add", "attachments.list", "attachments.save", "attachments.remove":
		return s.attachments(ctx, request)
	case "people.list", "people.get", "people.create", "people.update", "people.archive",
		"projects.list", "projects.get", "projects.create", "projects.update", "projects.archive", "projects.summary":
		return s.directory(ctx, request)
	case "entries.parse":
		result, err := s.parseEntry(ctx, request.Params)
		return result, recordsProblem(err), false
	case "entries.create", "entries.list", "entries.get", "entries.update", "entries.complete", "entries.reopen":
		return s.entries(ctx, request)
	case "backup.export", "backup.inspect", "backup.restore", "backup.rollback", "backup.auto":
		return s.transfer(ctx, request)
	case "hello", "health", "shutdown":
		if len(request.Params) != 0 {
			return nil, &rpc.Error{Code: "BAD_REQUEST", Message: "Ожидается пустой объект params"}, false
		}
	default:
		return s.developer(ctx, request)
	}

	switch request.Method {
	case "hello":
		return map[string]any{"protocol": rpc.Version, "build": s.build, "profile": s.profile.Name}, nil, false
	case "health":
		return s.health(ctx), nil, false
	default: // shutdown
		return map[string]bool{"acknowledged": true}, nil, true
	}
}

type healthResult struct {
	Connected bool       `json:"connected"`
	Schema    *int32     `json:"schema"`
	Workspace *string    `json:"workspace"`
	Profile   string     `json:"profile"`
	Error     *rpc.Error `json:"error,omitempty"`
	Database  string     `json:"database,omitempty"`
	History   []string   `json:"history"`
}

func (s *Service) health(ctx context.Context) healthResult {
	result := healthResult{Profile: s.profile.Name}
	metadata, err := s.inspect(ctx)
	var state config.State
	if err == nil {
		state, err = s.profile.State()
	}
	if err != nil {
		s.developerEvent("health.unavailable")
		s.closePool()
		problem := rpc.Error{Code: "DB_UNAVAILABLE", Message: "PostgreSQL недоступен", Retryable: true}
		switch {
		case errors.Is(err, config.ErrBusy):
			problem = rpc.Error{Code: "BUSY", Message: "Выполняется обслуживание базы", Retryable: true}
		case errors.Is(err, config.ErrPointer):
			problem.Message = "Отсутствует или повреждён active.json"
		case errors.Is(err, config.ErrPassword):
			problem.Message = "Локальный пароль отсутствует или недействителен"
		case errors.Is(err, store.ErrSchema):
			problem = rpc.Error{Code: "INCOMPATIBLE_SCHEMA", Message: "Несовместимая схема базы"}
		}
		result.Error = &problem
		return result
	}
	s.developerEvent("health.connected")
	result.Connected = true
	result.Database, result.History = state.Database, state.History
	result.Schema, result.Workspace = &metadata.Schema, &metadata.Workspace
	return result
}

func (s *Service) inspect(ctx context.Context) (store.Metadata, error) {
	if s.registryErr != nil {
		return store.Metadata{}, store.ErrSchema
	}
	if err := s.developerFault(ctx); err != nil {
		return store.Metadata{}, err
	}

	if err := s.AcquireLock(); err != nil {
		return store.Metadata{}, err
	}
	if s.pool == nil {
		database, password, err := s.profile.Connection()
		if err != nil {
			return store.Metadata{}, err
		}
		pool, err := store.Open(ctx, s.profile.Port, database, password)
		if err != nil {
			return store.Metadata{}, err
		}
		s.pool = pool
	}
	metadata, err := store.Inspect(ctx, s.pool)
	if err != nil {
		return store.Metadata{}, err
	}
	if _, err := store.CheckLedger(ctx, s.pool, int(metadata.Schema), s.registry); err != nil {
		return store.Metadata{}, err
	}
	return metadata, nil
}
