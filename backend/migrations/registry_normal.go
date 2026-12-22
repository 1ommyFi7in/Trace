//go:build !tracetest

package migrations

func appendTest(_ []Migration) ([]Migration, error) { return nil, ErrRegistry }
