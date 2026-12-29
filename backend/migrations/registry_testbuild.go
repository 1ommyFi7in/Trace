//go:build tracetest

package migrations

import "embed"

//go:embed testdata/registry.json testdata/004_test.sql
var fixtures embed.FS

func appendTest(initial []Migration) ([]Migration, error) {
	test, err := load(fixtures, "testdata/registry.json", len(initial)+1)
	if err != nil {
		return nil, err
	}
	return append(initial, test...), nil
}
