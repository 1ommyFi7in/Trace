package backup

import (
	"context"
	"crypto/sha256"
	"errors"
	"io"
	"os"
	"path/filepath"
	"time"
)

type ExportResult struct {
	Path     string   `json:"path"`
	Manifest Manifest `json:"manifest"`
}

type ExportOptions struct {
	Schema        int
	Automatic     bool
	BeforePublish func() error
}

func Export(ctx context.Context, docker Docker, directory, database, workspace string, options ExportOptions, progress func(string)) (ExportResult, error) {
	stage, err := os.MkdirTemp(directory, ".trace-export-")
	if err != nil {
		return ExportResult{}, err
	}
	defer os.RemoveAll(stage)
	if err := checkSpace(stage, 16384); err != nil {
		return ExportResult{}, err
	}
	dump, err := os.CreateTemp(stage, "dump-")
	if err != nil {
		return ExportResult{}, err
	}
	defer dump.Close()

	progress("dump")
	sum := sha256.New()
	writer := &limitedWriter{ctx: ctx, out: io.MultiWriter(dump, sum), remaining: MaxDump}
	err = docker.Dump(ctx, database, writer)
	if writer.writeErr != nil && !errors.Is(err, ErrUncertain) {
		return ExportResult{}, writer.writeErr
	}
	if err != nil {
		return ExportResult{}, err
	}
	size := MaxDump - writer.remaining
	if size == 0 {
		return ExportResult{}, ErrLimit
	}
	if err := checkSpace(stage, uint64(size)+MaxManifest+1024); err != nil {
		return ExportResult{}, err
	}

	progress("pack")
	now := time.Now().UTC()
	manifest := dumpManifest(workspace, options.Schema, now, sum)
	packed, err := os.CreateTemp(stage, "archive-")
	if err != nil {
		return ExportResult{}, err
	}
	defer packed.Close()
	if err := writeArchive(ctx, packed, dump, manifest); err != nil {
		return ExportResult{}, err
	}

	progress("verify")
	if _, err := Read(ctx, packed.Name(), nil, newInspection(manifest).Fingerprint, options.Schema); err != nil {
		return ExportResult{}, err
	}
	if err := packed.Sync(); err != nil {
		return ExportResult{}, err
	}
	prefix := "Trace-"
	if options.Automatic {
		prefix = "Trace-Auto-"
	}
	name := filepath.Join(directory, prefix+now.Format("20060102-150405Z")+"-"+randomID()+".tracebackup")
	// The final archive has an independent random name, in the same target volume.
	if _, err := os.Lstat(name); !errors.Is(err, os.ErrNotExist) {
		return ExportResult{}, os.ErrExist
	}
	if err := ctx.Err(); err != nil {
		return ExportResult{}, err
	}
	if options.BeforePublish != nil {
		if err := options.BeforePublish(); err != nil {
			return ExportResult{}, err
		}
	}
	if err := os.Rename(packed.Name(), name); err != nil {
		return ExportResult{}, err
	}
	return ExportResult{Path: name, Manifest: manifest}, nil
}
