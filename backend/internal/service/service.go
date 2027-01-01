// Package service handles protocol methods against a single locked profile.
package service

import (
	"context"
	"crypto/sha256"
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
	SyncStatus      func() any
	profile         config.Profile
	build           string
	lock            *os.File
	pool            *pgxpool.Pool
	now             func() (time.Time, error)
	cursorWorkspace string
	focusCursors    cursorCache[focusScope, store.FocusQuery]
	searchCursors   cursorCache[[sha256.Size]byte, store.SearchKey]
	historyCursors  cursorCache[string, int64]
	registry        []migrations.Migration
	registryErr     error
	developerState
}

func New(profile config.Profile, build string) *Service {
	now := profile.Clock
	if now == nil {
		now = func() (time.Time, error) { return time.Now(), nil }
	}
	registry, err := migrations.Load(profile.TestSchemaV4)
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
	if s.lock != nil {
		s.lock.Close()
		s.lock = nil
	}
}

func (s *Service) closePool() {
	s.resetCursors("")
	if s.pool != nil {
		s.pool.Close()
		s.pool = nil
	}
}

// Resolve the storage route before a bundled server is started. Version
// probes, disabled commands and unknown methods must leave the profile alone.
func storageHandler(method string) func(*Service, context.Context, rpc.Request) (any, *rpc.Error, bool) {
	switch method {
	case "meeting.createWithActions", "meeting.agenda", "meeting.calendar", "meeting.importConflict":
		return (*Service).meetings
	case "quarter.list", "quarter.preview", "quarter.export":
		return (*Service).quarter
	case "tasks.exportCSV":
		return func(s *Service, ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
			return s.exportTaskCSV(ctx, request.Params)
		}
	case "focus.list":
		return func(s *Service, ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
			return s.focus(ctx, request.Params)
		}
	case "overview.context":
		return func(s *Service, ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
			ids, valid := participantIDs(request.Params["entryIds"])
			if !valid || len(request.Params) != 1 || len(ids) > 200 {
				return nil, recordsProblem(store.ErrEntryInvalid), false
			}
			if _, err := s.inspect(ctx); err != nil {
				return nil, recordsProblem(err), false
			}
			result, err := store.OverviewContext(ctx, s.pool, ids)
			return result, recordsProblem(err), false
		}
	case "search.shared":
		return func(s *Service, ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
			result, err := s.sharedSearch(ctx, request.Params)
			return result, recordsProblem(err), false
		}
	case "attachments.add", "attachments.list", "attachments.save", "attachments.remove":
		return (*Service).attachments
	case "people.list", "people.get", "people.create", "people.update", "people.archive",
		"projects.list", "projects.get", "projects.create", "projects.update", "projects.archive", "projects.summary":
		return (*Service).directory
	case "growth.list", "growth.save":
		return (*Service).growth
	case "entries.parse":
		return func(s *Service, ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
			result, err := s.parseEntry(ctx, request.Params)
			return result, recordsProblem(err), false
		}
	case "offline.apply":
		return func(s *Service, ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
			result, err := s.applyOffline(ctx, request.Params)
			return result, recordsProblem(err), false
		}
	case "entries.create", "entries.list", "entries.get", "entries.update", "entries.complete", "entries.reopen", "entries.history", "entries.commitmentStats":
		return (*Service).entries
	case "backup.export", "backup.inspect", "backup.restore", "backup.rollback", "backup.auto":
		return (*Service).transfer
	default:
		return nil
	}
}

func NeedsStorage(request rpc.Request) bool {
	return (request.Method == "health" && len(request.Params) == 0) || storageHandler(request.Method) != nil
}

func (s *Service) Handle(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	if handle := storageHandler(request.Method); handle != nil {
		return handle(s, ctx, request)
	}
	switch request.Method {
	case "focus.explain":
		return s.explainFocus(ctx, request.Params)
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
	Sync      any        `json:"sync,omitempty"`
	Connected bool       `json:"connected"`
	Schema    *int32     `json:"schema"`
	Workspace *string    `json:"workspace"`
	Profile   string     `json:"profile"`
	Error     *rpc.Error `json:"error,omitempty"`
	Database  string     `json:"database,omitempty"`
	History   []string   `json:"history"`
}

var errLegacySchema = errors.New("active database needs migration")

func (s *Service) health(ctx context.Context) healthResult {
	result := healthResult{Profile: s.profile.Name}
	metadata, err := s.inspect(ctx)
	var state config.State
	if err == nil && metadata.Schema >= 2 {
		err = store.VerifySearchCatalog(ctx, s.pool)
	}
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
		case errors.Is(err, errLegacySchema):
			problem = rpc.Error{Code: "DB_UPGRADE_REQUIRED", Message: "Для этой базы доступно обновление. Перед обновлением Orbit сохранит резервную копию."}
		case errors.Is(err, store.ErrSchema):
			problem = rpc.Error{Code: "INCOMPATIBLE_SCHEMA", Message: "Несовместимая схема базы"}
		}
		result.Error = &problem
		return result
	}
	s.developerEvent("health.connected")
	result.Connected = true
	if s.SyncStatus != nil {
		result.Sync = s.SyncStatus()
	}
	result.Database, result.History = state.Database, state.History
	result.Schema, result.Workspace = &metadata.Schema, &metadata.Workspace
	return result
}

func (s *Service) inspect(ctx context.Context) (store.Metadata, error) {
	metadata, err := s.inspectActive(ctx)
	if err == nil && int(metadata.Schema) < len(s.registry) {
		if err := store.VerifyTables(ctx, s.pool, metadata.Schema); err != nil {
			return store.Metadata{}, err
		}
		return store.Metadata{}, errors.Join(store.ErrSchema, errLegacySchema)
	}
	return metadata, err
}

// Older schemas are valid export sources, but require migration before use.
func (s *Service) inspectActive(ctx context.Context) (store.Metadata, error) {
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
	s.useWorkspace(metadata.Workspace)
	return metadata, nil
}
