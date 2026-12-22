//go:build tracedev

package service

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

type developerState struct {
	fault  string
	events []string
}

type developerDiagnostics struct {
	CoreVersion     string   `json:"coreVersion"`
	Profile         string   `json:"profile"`
	Project         string   `json:"project"`
	PostgresVersion *int32   `json:"postgresVersion"`
	Schema          *int32   `json:"schema"`
	Connected       bool     `json:"connected"`
	LatencyMs       int64    `json:"latencyMs"`
	Events          []string `json:"events"`
}

func (s *Service) developerEnabled() bool {
	return s.profile.Name == "dev" || s.profile.Name == "test"
}

func (s *Service) developer(ctx context.Context, request rpc.Request) (any, *rpc.Error, bool) {
	unknown := &rpc.Error{Code: "UNKNOWN_METHOD", Message: "Команда не поддерживается"}
	if !s.developerEnabled() {
		return nil, unknown, false
	}
	invalid := &rpc.Error{Code: "BAD_REQUEST", Message: "Некорректные параметры режима разработки"}
	switch request.Method {
	case "dev.diagnostics":
		if len(request.Params) != 0 {
			return nil, invalid, false
		}
		start := time.Now()
		meta, err := s.inspect(ctx)
		result := developerDiagnostics{
			CoreVersion: s.build, Profile: s.profile.Name, Project: s.profile.Project,
			Connected: err == nil, LatencyMs: time.Since(start).Milliseconds(), Events: append([]string{}, s.events...),
		}
		if err == nil {
			result.PostgresVersion, result.Schema = &meta.PostgresVersion, &meta.Schema
		}
		return result, nil, false
	case "dev.fault":
		mode, ok := stringField(request.Params["mode"])
		if !ok || len(request.Params) != 1 || (mode != "off" && mode != "offline" && mode != "timeout") {
			return nil, invalid, false
		}
		s.fault = mode
		s.developerEvent("fault." + mode)
		if mode != "off" {
			s.closePool()
		}
		return map[string]string{"mode": mode}, nil, false
	case "dev.seed":
		if len(request.Params) != 0 {
			return nil, invalid, false
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, recordsProblem(err), false
		}
		created, err := store.SeedDemo(ctx, s.pool)
		if err != nil {
			return nil, demoProblem(err), false
		}
		s.developerEvent("demo.seed")
		return map[string]int{"created": created}, nil, false
	case "dev.clearDemo":
		var confirmed bool
		if len(request.Params) != 1 || json.Unmarshal(request.Params["confirmed"], &confirmed) != nil || !confirmed {
			return nil, invalid, false
		}
		if _, err := s.inspect(ctx); err != nil {
			return nil, recordsProblem(err), false
		}
		removed, err := store.ClearDemo(ctx, s.pool)
		if err != nil {
			return nil, demoProblem(err), false
		}
		s.developerEvent("demo.clear")
		return map[string]int{"removed": removed}, nil, false
	default:
		return nil, unknown, false
	}
}

func demoProblem(err error) *rpc.Error {
	if errors.Is(err, store.ErrEntryConflict) {
		return &rpc.Error{Code: "CONFLICT", Message: "Демонстрационные данные изменены или связаны с другими записями."}
	}
	return recordsProblem(err)
}

func (s *Service) developerEvent(event string) {
	if !s.developerEnabled() {
		return
	}
	if len(s.events) == 12 {
		s.events = s.events[1:]
	}
	s.events = append(s.events, event)
}

func (s *Service) developerFault(ctx context.Context) error {
	if !s.developerEnabled() {
		return nil
	}
	switch s.fault {
	case "offline":
		return errors.New("synthetic offline state")
	case "timeout":
		// Bound the synthetic wait even when the caller is in maintenance mode.
		timer := time.NewTimer(5 * time.Second)
		defer timer.Stop()
		select {
		case <-ctx.Done():
		case <-timer.C:
		}
		return context.DeadlineExceeded
	}
	return nil
}
