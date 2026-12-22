//go:build !tracedev

package service

import (
	"context"

	"local/trace/internal/rpc"
)

type developerState struct{}

func (s *Service) developer(_ context.Context, _ rpc.Request) (any, *rpc.Error, bool) {
	return nil, &rpc.Error{Code: "UNKNOWN_METHOD", Message: "Команда не поддерживается"}, false
}
func (s *Service) developerEvent(_ string)                {}
func (s *Service) developerFault(_ context.Context) error { return nil }
