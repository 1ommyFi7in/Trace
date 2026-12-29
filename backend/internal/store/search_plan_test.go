//go:build tracetest

package store

import (
	"fmt"
	"os"
	"testing"
)

// The acceptance test prepares the exact production statement on its
// disposable cluster. No connection or user query is supplied to Go.
func TestSearchPlanSQL(t *testing.T) {
	switch os.Getenv("TRACE_TEST_SEARCH_PLAN") {
	case "1":
		fmt.Printf("BEGIN_SEARCH_SQL\n%s\nEND_SEARCH_SQL\n", sharedSearchSQL)
	case "preview":
		fmt.Printf("BEGIN_SEARCH_SQL\n%s\nEND_SEARCH_SQL\n", sharedSearchPreviewSQL)
	}
}
