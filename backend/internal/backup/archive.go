// Package backup implements portable Trace backups and PostgreSQL transfer.
package backup

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"hash"
	"io"
	"os"
	"regexp"
	"strings"
	"syscall"
	"time"
)

const (
	MaxDump     = 8 * 1024 * 1024 * 1024
	MaxManifest = 8192
)

var (
	ErrArchive   = errors.New("invalid Trace archive")
	ErrSpace     = errors.New("insufficient space")
	ErrLimit     = errors.New("dump size outside limits")
	ErrChanged   = errors.New("archive changed after confirmation")
	ErrDocker    = errors.New("local Docker is unavailable")
	ErrUtility   = errors.New("PostgreSQL utility failed")
	ErrUncertain = errors.New("container utility completion could not be confirmed")

	workspaceID = regexp.MustCompile(`^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`)
	sha256Hex   = regexp.MustCompile(`^[0-9a-f]{64}$`)
	utcStamp    = regexp.MustCompile(`^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|\+00:00)$`)
)

type Manifest struct {
	Product   string `json:"product"`
	Format    int    `json:"format"`
	PG        int    `json:"pg"`
	Schema    int    `json:"schema"`
	Workspace string `json:"workspace"`
	Created   string `json:"created"`
	SHA256    string `json:"sha256"`
}

type Inspection struct {
	Manifest    Manifest `json:"manifest"`
	Fingerprint string   `json:"fingerprint"`
}

func (m Manifest) valid(format int) bool {
	if m.Product != "Trace" || m.Format != format || m.PG != 17 || m.Schema < 1 ||
		!workspaceID.MatchString(m.Workspace) || !sha256Hex.MatchString(m.SHA256) || !utcStamp.MatchString(m.Created) {
		return false
	}
	t, err := time.Parse(time.RFC3339Nano, m.Created)
	return err == nil && t.Year() >= 1
}

func newInspection(m Manifest) Inspection {
	data, _ := json.Marshal(m) // Manifest contains only primitive types.
	sum := sha256.Sum256(data)
	return Inspection{Manifest: m, Fingerprint: hex.EncodeToString(sum[:])}
}

// Read validates a Trace binary archive or legacy ZIP. dst must be a temporary
// file: its contents are safe to pass to pg_restore only after Read succeeds.
func Read(ctx context.Context, path string, dst *os.File, expected string, maxSchema int) (Inspection, error) {
	if err := ctx.Err(); err != nil {
		return Inspection{}, err
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return Inspection{}, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return Inspection{}, ErrArchive
	}
	var signature [8]byte
	if _, err := f.ReadAt(signature[:], 0); err != nil {
		return Inspection{}, ErrArchive
	}
	switch {
	case string(signature[:]) == binaryMagic:
		return readBinary(ctx, f, info.Size(), dst, expected, maxSchema)
	case string(signature[:4]) == "PK\x03\x04":
		return readLegacy(ctx, f, info.Size(), dst, expected, maxSchema)
	default:
		return Inspection{}, ErrArchive
	}
}

func readLegacy(ctx context.Context, f *os.File, size int64, dst *os.File, expected string, maxSchema int) (Inspection, error) {
	z, err := zip.NewReader(f, size)
	if err != nil || len(z.File) != 2 {
		return Inspection{}, ErrArchive
	}
	var manifest, dump *zip.File
	for _, member := range z.File {
		if member.Method != zip.Store || member.Flags&1 != 0 || member.FileInfo().IsDir() ||
			member.CompressedSize64 != member.UncompressedSize64 {
			return Inspection{}, ErrArchive
		}
		switch member.Name {
		case "manifest.json":
			manifest = member
		case "database.dump":
			dump = member
		default:
			return Inspection{}, ErrArchive
		}
	}
	if manifest == nil || dump == nil || manifest.UncompressedSize64 > MaxManifest ||
		dump.UncompressedSize64 == 0 || dump.UncompressedSize64 > MaxDump {
		return Inspection{}, ErrArchive
	}
	data, err := memberBytes(manifest)
	if err != nil {
		return Inspection{}, ErrArchive
	}
	m, err := parseManifest(data, maxSchema, 1)
	if err != nil {
		return Inspection{}, err
	}
	r, err := dump.Open()
	if err != nil {
		return Inspection{}, ErrArchive
	}
	defer r.Close()
	return verifyDump(ctx, r, dump.UncompressedSize64, dst, m, expected)
}

func verifyDump(ctx context.Context, r io.Reader, size uint64, dst *os.File, m Manifest, expected string) (Inspection, error) {
	result := newInspection(m)
	if expected != "" && result.Fingerprint != expected {
		return Inspection{}, ErrChanged
	}
	sum := sha256.New()
	var out io.Writer = sum
	if dst != nil {
		if err := checkSpace(dst.Name(), size); err != nil {
			return Inspection{}, err
		}
		out = io.MultiWriter(dst, sum)
	}
	writer := &limitedWriter{ctx: ctx, out: out, remaining: int64(size)}
	count, err := io.Copy(writer, r)
	if err != nil {
		if isArchiveReadError(err) {
			return Inspection{}, ErrArchive
		}
		return Inspection{}, err
	}
	if err := ctx.Err(); err != nil {
		return Inspection{}, err
	}
	if count != int64(size) || hex.EncodeToString(sum.Sum(nil)) != m.SHA256 {
		return Inspection{}, ErrArchive
	}
	return result, nil
}

func parseManifest(data []byte, maxSchema, format int) (Manifest, error) {
	var m Manifest
	if !json.Valid(data) {
		return m, ErrArchive
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	start, err := decoder.Token()
	if err != nil || start != json.Delim('{') {
		return m, ErrArchive
	}
	fields := map[string]bool{
		"product": false, "format": false, "pg": false, "schema": false,
		"workspace": false, "created": false, "sha256": false,
	}
	count := 0
	for decoder.More() {
		token, err := decoder.Token()
		name, isString := token.(string)
		seen, valid := fields[name]
		if err != nil || !isString || !valid || seen {
			return m, ErrArchive
		}
		fields[name] = true
		count++
		var value json.RawMessage
		if decoder.Decode(&value) != nil {
			return m, ErrArchive
		}
	}
	if count != len(fields) || json.Unmarshal(data, &m) != nil || !m.valid(format) || m.Schema > maxSchema {
		return m, ErrArchive
	}
	return m, nil
}

func memberBytes(member *zip.File) ([]byte, error) {
	r, err := member.Open()
	if err != nil {
		return nil, err
	}
	defer r.Close()
	return io.ReadAll(io.LimitReader(r, MaxManifest+1))
}

func isArchiveReadError(err error) bool {
	return errors.Is(err, zip.ErrChecksum) || errors.Is(err, zip.ErrFormat) ||
		errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, ErrLimit)
}

type limitedWriter struct {
	ctx       context.Context
	out       io.Writer
	remaining int64
	writeErr  error
}

func (w *limitedWriter) Write(p []byte) (int, error) {
	if err := w.ctx.Err(); err != nil {
		w.writeErr = err
		return 0, err
	}
	if int64(len(p)) > w.remaining {
		w.writeErr = ErrLimit
		return 0, ErrLimit
	}
	n, err := w.out.Write(p)
	w.remaining -= int64(n)
	w.writeErr = err
	return n, err
}

func checkSpace(path string, needed uint64) error {
	var fs syscall.Statfs_t
	if err := syscall.Statfs(path, &fs); err != nil {
		return err
	}
	if int64(fs.Bavail) < 0 || uint64(fs.Bavail)*uint64(fs.Bsize) < needed {
		return ErrSpace
	}
	return nil
}

func dumpManifest(workspace string, schema int, timestamp time.Time, hash hash.Hash) Manifest {
	return Manifest{
		Product: "Trace", Format: binaryFormat, PG: 17, Schema: schema, Workspace: workspace,
		Created: strings.Replace(timestamp.UTC().Format(time.RFC3339Nano), "Z", "+00:00", 1),
		SHA256:  hex.EncodeToString(hash.Sum(nil)),
	}
}
