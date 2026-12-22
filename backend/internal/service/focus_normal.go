//go:build !tracetest

package service

import (
	"context"

	"local/trace/internal/rpc"
)

func (s *Service) explainFocus(_ context.Context, _ fields) (any, *rpc.Error, bool) {
	return nil, &rpc.Error{Code: "UNKNOWN_METHOD", Message: "Команда не поддерживается"}, false
}
