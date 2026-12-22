package backup

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"

	"local/trace/internal/config"
)

// Publish replaces the pointer only after the candidate has been verified.
func Publish(ctx context.Context, directory string, state config.State) error {
	f, err := os.CreateTemp(directory, ".trace-active-")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	defer f.Close()
	if err := json.NewEncoder(f).Encode(state); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	config.RenameFault("before")
	if err := os.Rename(f.Name(), filepath.Join(directory, "active.json")); err != nil {
		return err
	}
	config.RenameFault("after")
	return nil
}
