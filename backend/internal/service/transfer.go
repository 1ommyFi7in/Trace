package service

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"syscall"

	"local/trace/internal/backup"
	"local/trace/internal/config"
	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

var (
	errConfirmation = errors.New("invalid transfer confirmation")
	errPrevious     = errors.New("database not in history")
	errActiveChange = errors.New("active database changed before maintenance")
	fingerprint     = regexp.MustCompile(`^[a-f0-9]{64}$`)
)

type switchedDatabase struct {
	Workspace string `json:"workspace"`
	Database  string `json:"database"`
}

func (s *Service) transfer(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	progress := func(stage string) { rpc.Progress(ctx, stage) }
	var result any
	var err error
	switch request.Method {
	case "backup.inspect":
		var params struct{ Path string }
		if !decodeTransfer(request.Params, &params, "path") || !filepath.IsAbs(params.Path) {
			err = errConfirmation
		} else {
			progress("verify")
			result, err = backup.Read(ctx, params.Path, nil, "", len(s.registry))
		}
	case "backup.export":
		var params struct{ Directory string }
		if !decodeTransfer(request.Params, &params, "directory") || !filepath.IsAbs(params.Directory) {
			err = errConfirmation
		} else {
			result, err = s.export(ctx, params.Directory, progress)
		}
	case "backup.restore":
		var params struct {
			Path        string
			Fingerprint string
			Confirmed   bool
		}
		if !decodeTransfer(request.Params, &params, "path", "fingerprint", "confirmed") ||
			!params.Confirmed || !filepath.IsAbs(params.Path) || !fingerprint.MatchString(params.Fingerprint) {
			err = errConfirmation
		} else {
			result, err = s.restore(ctx, params.Path, params.Fingerprint, progress)
		}
	case "backup.auto":
		if len(request.Params) != 0 {
			err = errConfirmation
		} else {
			result, err = s.autoBackup(ctx, progress)
		}
	case "backup.rollback":
		var params struct {
			Database  string
			Confirmed bool
		}
		if !decodeTransfer(request.Params, &params, "database", "confirmed") || !params.Confirmed || params.Database == "" {
			err = errConfirmation
		} else {
			result, err = s.rollback(ctx, params.Database, progress)
		}
	}
	if err != nil {
		if ctx.Err() != nil && !errors.Is(err, backup.ErrUncertain) {
			err = ctx.Err()
		}
		return nil, transferProblem(err), false
	}
	return result, nil, false
}

func decodeTransfer(params map[string]json.RawMessage, target any, keys ...string) bool {
	if len(params) != len(keys) {
		return false
	}
	for _, k := range keys {
		if _, found := params[k]; !found {
			return false
		}
	}
	data, err := json.Marshal(params)
	return err == nil && json.Unmarshal(data, target) == nil
}

func transferProblem(err error) *rpc.Error {
	switch {
	case errors.Is(err, context.Canceled), errors.Is(err, context.DeadlineExceeded):
		return &rpc.Error{Code: "CANCELLED", Message: "Операция прервана"}
	case errors.Is(err, errConfirmation):
		return &rpc.Error{Code: "BAD_REQUEST", Message: "Проверьте путь и подтверждение операции"}
	case errors.Is(err, backup.ErrChanged):
		return &rpc.Error{Code: "BAD_ARCHIVE", Message: "Архив изменился. Выберите и проверьте его заново."}
	case errors.Is(err, backup.ErrArchive), errors.Is(err, backup.ErrLimit):
		return &rpc.Error{Code: "BAD_ARCHIVE", Message: "Архив повреждён или несовместим"}
	case errors.Is(err, backup.ErrDocker):
		return &rpc.Error{Code: "DB_UNAVAILABLE", Message: "Текущий контейнер PostgreSQL недоступен в локальном Docker", Retryable: true}
	case errors.Is(err, config.ErrPointer), errors.Is(err, config.ErrPassword):
		return &rpc.Error{Code: "DB_UNAVAILABLE", Message: "Локальный профиль PostgreSQL недоступен", Retryable: true}
	case errors.Is(err, config.ErrBusy), errors.Is(err, errActiveChange), errors.Is(err, syscall.EWOULDBLOCK):
		return &rpc.Error{Code: "BUSY", Message: "Закройте другие копии Orbit и повторите операцию", Retryable: true}
	case errors.Is(err, store.ErrSchema):
		return &rpc.Error{Code: "INCOMPATIBLE_SCHEMA", Message: "Восстановленная база не прошла проверку схемы"}
	case errors.Is(err, errPrevious):
		return &rpc.Error{Code: "NOT_FOUND", Message: "Выбранной базы больше нет в истории"}
	case errors.Is(err, backup.ErrSpace), errors.Is(err, syscall.ENOSPC):
		return &rpc.Error{Code: "IO", Message: "Недостаточно места. Освободите место или выберите другой диск.", Retryable: true}
	case errors.Is(err, backup.ErrUncertain):
		return &rpc.Error{Code: "IO", Message: "Docker не подтвердил завершение операции. Проверьте состояние перед повтором."}
	case errors.Is(err, backup.ErrUtility):
		return &rpc.Error{Code: "IO", Message: "Утилита PostgreSQL завершилась с ошибкой"}
	default:
		return &rpc.Error{Code: "IO", Message: "Не удалось выполнить перенос"}
	}
}

func (s *Service) export(ctx context.Context, directory string, progress func(string)) (backup.ExportResult, error) {
	docker, err := backup.Discover(ctx, s.profile)
	if err != nil {
		return backup.ExportResult{}, err
	}
	metadata, err := s.inspectActive(ctx)
	if err != nil {
		return backup.ExportResult{}, err
	}
	state, err := s.profile.State()
	if err != nil {
		return backup.ExportResult{}, err
	}
	return backup.Export(ctx, docker, directory, state.Database, metadata.Workspace, backup.ExportOptions{Schema: int(metadata.Schema)}, progress)
}

func (s *Service) restore(ctx context.Context, source, approved string, progress func(string)) (switchedDatabase, error) {
	if err := s.AcquireLock(); err != nil {
		return switchedDatabase{}, err
	}
	original, err := s.profile.State()
	if err != nil {
		return switchedDatabase{}, err
	}
	docker, err := backup.Discover(ctx, s.profile)
	if err != nil {
		return switchedDatabase{}, err
	}
	dump, err := os.CreateTemp(s.profile.Home, ".trace-import-")
	if err != nil {
		return switchedDatabase{}, err
	}
	defer os.Remove(dump.Name())
	defer dump.Close()
	progress("verify")
	inspection, err := backup.Read(ctx, source, dump, approved, len(s.registry))
	if err != nil {
		return switchedDatabase{}, err
	}
	if _, err := dump.Seek(0, 0); err != nil {
		return switchedDatabase{}, err
	}
	if err := docker.List(ctx, dump); err != nil {
		return switchedDatabase{}, err
	}
	if _, err := dump.Seek(0, 0); err != nil {
		return switchedDatabase{}, err
	}
	return s.withExclusive(original, func() (switchedDatabase, error) {
		if inspection.Manifest.Schema < len(s.registry) {
			progress("preMigrationBackup")
			if _, err := s.automaticSnapshot(ctx, "", original.Database, progress); err != nil {
				return switchedDatabase{}, err
			}
		}
		progress("restore")
		candidate := backup.NewDatabase()
		if err := docker.Create(ctx, candidate); err != nil {
			return switchedDatabase{}, err
		}
		if err := docker.Restore(ctx, candidate, dump); err != nil {
			return switchedDatabase{}, err
		}

		progress("validate")
		metadata, err := s.migrateCandidate(ctx, candidate, inspection.Manifest.Schema, inspection.Manifest.Workspace, progress)
		if err != nil {
			return switchedDatabase{}, err
		}
		state := config.State{Database: candidate, History: append([]string{original.Database}, original.History...)}
		progress("publish")
		if err := backup.Publish(ctx, s.profile.Home, state); err != nil {
			return switchedDatabase{}, err
		}
		return switchedDatabase{Workspace: metadata.Workspace, Database: candidate}, nil
	})
}

func (s *Service) rollback(ctx context.Context, database string, progress func(string)) (switchedDatabase, error) {
	if err := s.AcquireLock(); err != nil {
		return switchedDatabase{}, err
	}
	original, err := s.profile.State()
	if err != nil {
		return switchedDatabase{}, err
	}
	index := slices.Index(original.History, database)
	if index < 0 {
		return switchedDatabase{}, errPrevious
	}
	return s.withExclusive(original, func() (switchedDatabase, error) {
		progress("validate")
		metadata, err := s.verifyCandidate(ctx, database)
		if err != nil {
			return switchedDatabase{}, err
		}
		progress("publish")
		history := append([]string{}, original.History[index+1:]...)
		if err := backup.Publish(ctx, s.profile.Home, config.State{Database: database, History: history}); err != nil {
			return switchedDatabase{}, err
		}
		return switchedDatabase{Workspace: metadata.Workspace, Database: database}, nil
	})
}

func (s *Service) withExclusive(original config.State, operation func() (switchedDatabase, error)) (switchedDatabase, error) {
	s.Close()
	lock, err := s.profile.ExclusiveLock()
	if err != nil {
		_ = s.AcquireLock()
		return switchedDatabase{}, err
	}
	defer func() {
		if err := config.Downgrade(lock); err != nil {
			_ = lock.Close()
			_ = s.AcquireLock()
		} else {
			s.lock = lock
		}
		if s.lock != nil {
			// Subsequent requests must use the current on-disk pointer and a new pool.
			_, _ = s.profile.State()
		}
	}()
	now, err := s.profile.State()
	if err != nil {
		return switchedDatabase{}, err
	}
	if now.Database != original.Database || !slices.Equal(now.History, original.History) {
		return switchedDatabase{}, errActiveChange
	}
	return operation()
}

func (s *Service) verifyCandidate(ctx context.Context, database string) (store.Metadata, error) {
	password, err := s.profile.Password()
	if err != nil {
		return store.Metadata{}, err
	}
	pool, err := store.Open(ctx, s.profile.Port, database, password)
	if err != nil {
		return store.Metadata{}, err
	}
	defer pool.Close()
	metadata, err := store.Inspect(ctx, pool)
	if err != nil {
		return store.Metadata{}, err
	}
	if err := store.VerifyTables(ctx, pool, metadata.Schema); err != nil {
		return store.Metadata{}, err
	}
	if _, err := store.CheckLedger(ctx, pool, int(metadata.Schema), s.registry); err != nil {
		return store.Metadata{}, err
	}
	return metadata, nil
}

func (s *Service) migrateCandidate(ctx context.Context, database string, sourceSchema int, workspace string, progress func(string)) (store.Metadata, error) {
	password, err := s.profile.Password()
	if err != nil {
		return store.Metadata{}, err
	}
	pool, err := store.Open(ctx, s.profile.Port, database, password)
	if err != nil {
		return store.Metadata{}, err
	}
	defer pool.Close()
	metadata, err := store.Inspect(ctx, pool)
	if err != nil {
		return store.Metadata{}, err
	}
	if int(metadata.Schema) != sourceSchema || sourceSchema > len(s.registry) {
		return store.Metadata{}, store.ErrSchema
	}
	if metadata.Workspace != workspace {
		return store.Metadata{}, backup.ErrArchive
	}
	if err := store.VerifyTables(ctx, pool, metadata.Schema); err != nil {
		return store.Metadata{}, err
	}
	if sourceSchema < len(s.registry) {
		progress("migrate")
	}
	if err := store.MigrateCandidate(ctx, pool, sourceSchema, s.registry, s.profile.TestMigrationFail); err != nil {
		return store.Metadata{}, err
	}
	metadata, err = store.Inspect(ctx, pool)
	if err != nil {
		return store.Metadata{}, err
	}
	if metadata.Workspace != workspace || int(metadata.Schema) != len(s.registry) {
		return store.Metadata{}, store.ErrSchema
	}
	if _, err := store.CheckLedger(ctx, pool, int(metadata.Schema), s.registry); err != nil {
		return store.Metadata{}, err
	}
	return metadata, store.VerifyTables(ctx, pool, metadata.Schema)
}
