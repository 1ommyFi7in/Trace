//go:build tracetest

package service

import (
	"context"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func (s *Service) explainFocus(ctx context.Context, params fields) (any, *rpc.Error, bool) {
	input, err := parseFocus(params)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	query, err := s.focusQuery(input)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	if err := s.inspectPage(ctx, input.Cursor); err != nil {
		return nil, recordsProblem(err), false
	}
	plan, err := store.ExplainFocus(ctx, s.pool, query)
	if err != nil {
		return nil, recordsProblem(err), false
	}
	return plan, nil, false
}
