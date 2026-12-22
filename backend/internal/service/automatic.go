package service

import (
	"context"
	"errors"
	"time"

	"local/trace/internal/backup"
)

func (s *Service) autoBackup(ctx context.Context, progress func(string)) (backup.AutoStatus, error) {
	if err := s.AcquireLock(); err != nil {
		return backup.AutoStatus{}, err
	}
	state, err := s.profile.State()
	if err != nil {
		return backup.AutoStatus{}, err
	}
	now, err := s.now()
	if err != nil {
		return backup.AutoStatus{}, err
	}
	return s.automaticSnapshot(ctx, now.In(time.Local).Format(time.DateOnly), state.Database, progress)
}

func (s *Service) automaticSnapshot(ctx context.Context, day, database string, progress func(string)) (backup.AutoStatus, error) {
	return backup.Automatic(ctx, s.profile.Home, day, func(directory string) (backup.ExportResult, error) {
		docker, err := backup.Discover(ctx, s.profile)
		if err != nil {
			return backup.ExportResult{}, err
		}
		metadata, err := s.verifyCandidate(ctx, database)
		if err != nil {
			return backup.ExportResult{}, err
		}
		options := backup.ExportOptions{Schema: int(metadata.Schema), Automatic: true}
		if s.profile.TestAutoFail {
			options.BeforePublish = func() error { return errors.New("synthetic publication failure") }
		}
		return backup.Export(ctx, docker, directory, database, metadata.Workspace, options, progress)
	})
}
