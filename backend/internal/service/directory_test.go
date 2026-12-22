package service

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestDirectoryPageByteBudgetRetainsCursor(t *testing.T) {
	for _, kind := range []string{"people", "projects", "attachments"} {
		t.Run(kind, func(t *testing.T) {
			type item struct {
				ID   string `json:"id"`
				Text string `json:"text"`
			}
			items := make([]item, 25)
			for i := range items {
				items[i] = item{ID: fmt.Sprintf("%02d", i), Text: strings.Repeat("\u0001", 16000)}
			}
			page, err := paginateDirectory(items, len(items), func(item item) string { return item.ID })
			if err != nil || len(page.Items) == 0 || len(page.Items) >= len(items) || page.NextCursor == nil ||
				*page.NextCursor != page.Items[len(page.Items)-1].ID {
				t.Fatal("directory page did not retain the last delivered cursor")
			}
			encoded, err := json.Marshal(page)
			if err != nil || len(encoded) > rpc.MaxFrame {
				t.Fatal("directory page exceeds the frame limit")
			}
			items[0].Text = strings.Repeat("a", rpc.MaxFrame)
			if _, err := paginateDirectory(items, len(items), func(item item) string { return item.ID }); !errors.Is(err, store.ErrEntryOutput) {
				t.Fatal("oversized single row did not return IO")
			}
		})
	}
}
