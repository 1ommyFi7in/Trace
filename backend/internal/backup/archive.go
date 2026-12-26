// Package backup implements the portable Trace v1 archive and PostgreSQL transfer.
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

func (m Manifest) valid(maxSchema int) bool {
	if m.Product != "Trace" || m.Format != 1 || m.PG != 17 || m.Schema < 1 || m.Schema > maxSchema ||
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

// Read validates both ZIP members. If dst is supplied, it receives the same
// verified dump bytes that are subsequently handed to pg_restore.
func Read(ctx context.Context, path string, dst *os.File, expected string, maxSchema int) (Inspection, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return Inspection{}, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return Inspection{}, ErrArchive
	}
	z, err := zip.NewReader(f, info.Size())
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
	m, err := parseManifest(data, maxSchema)
	if err != nil {
		return Inspection{}, err
	}
	result := newInspection(m)
	if expected != "" && result.Fingerprint != expected {
		return Inspection{}, ErrChanged
	}
	r, err := dump.Open()
	if err != nil {
		return Inspection{}, ErrArchive
	}
	defer r.Close()
	sum := sha256.New()
	var out io.Writer = sum
	if dst != nil {
		if err := checkSpace(dst.Name(), dump.UncompressedSize64); err != nil {
			return Inspection{}, err
		}
		out = io.MultiWriter(dst, sum)
	}
	writer := &limitedWriter{ctx: ctx, out: out, remaining: int64(dump.UncompressedSize64)}
	count, err := io.Copy(writer, r)
	if err != nil {
		if isArchiveReadError(err) {
			return Inspection{}, ErrArchive
		}
		return Inspection{}, err
	}
	if count != int64(dump.UncompressedSize64) || hex.EncodeToString(sum.Sum(nil)) != m.SHA256 {
		return Inspection{}, ErrArchive
	}
	return result, nil
}

func parseManifest(data []byte, maxSchema int) (Manifest, error) {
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
	if count != len(fields) || json.Unmarshal(data, &m) != nil || !m.valid(maxSchema) {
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

func writeArchive(ctx context.Context, dst, dump *os.File, m Manifest) error {
	z := zip.NewWriter(dst)
	data, err := json.Marshal(m)
	if err != nil {
		return err
	}
	member, err := z.CreateHeader(&zip.FileHeader{Name: "manifest.json", Method: zip.Store})
	if err != nil {
		return err
	}
	if _, err := member.Write(data); err != nil {
		return err
	}
	member, err = z.CreateHeader(&zip.FileHeader{Name: "database.dump", Method: zip.Store})
	if err != nil {
		return err
	}
	if _, err := dump.Seek(0, io.SeekStart); err != nil {
		return err
	}
	if _, err := io.Copy(&limitedWriter{ctx: ctx, out: member, remaining: MaxDump}, dump); err != nil {
		return err
	}
	return z.Close()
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
		Product: "Trace", Format: 1, PG: 17, Schema: schema, Workspace: workspace,
		Created: strings.Replace(timestamp.UTC().Format(time.RFC3339Nano), "Z", "+00:00", 1),
		SHA256:  hex.EncodeToString(hash.Sum(nil)),
	}
}
