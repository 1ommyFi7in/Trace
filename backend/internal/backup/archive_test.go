package backup

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestManifestRequiresExactKeysTypesAndUTC(t *testing.T) {
	good := `{"product":"Trace","format":1,"pg":17,"schema":1,"workspace":"00000000-0000-4000-8000-000000000001","created":"2027-01-02T03:04:05.123456789Z","sha256":"` + strings.Repeat("0", 64) + `"}`
	for _, valid := range []string{good, strings.Replace(good, "123456789Z", "1+00:00", 1)} {
		if _, err := parseManifest([]byte(valid), 1, 1); err != nil {
			t.Fatal(err)
		}
	}
	for _, invalid := range []string{
		good[:len(good)-1] + `,"schema":1}`,
		good[:len(good)-1] + `,"Schema":1}`,
		strings.Replace(good, `"format":1`, `"FORMAT":1`, 1),
		strings.Replace(good, `"format":1`, `"format":true`, 1),
		strings.Replace(good, `"schema":1`, `"schema":1.0`, 1),
		strings.Replace(good, `123456789Z`, `123456789+03:00`, 1),
		strings.Replace(good, `2027-01-02T03:04:05.123456789Z`, `not-a-time`, 1),
	} {
		if _, err := parseManifest([]byte(invalid), 1, 1); !errors.Is(err, ErrArchive) {
			t.Fatalf("accepted invalid manifest %s", invalid)
		}
	}
}

func TestArchiveRoundTripAndApproval(t *testing.T) {
	dir := t.TempDir()
	dump, err := os.Create(filepath.Join(dir, "dump"))
	if err != nil {
		t.Fatal(err)
	}
	defer dump.Close()
	payload := []byte("PGDMP\x00\xffСинтетика")
	_, err = dump.Write(payload)
	if err != nil {
		t.Fatal(err)
	}
	h := sha256.New()
	h.Write(payload)
	manifest := dumpManifest("00000000-0000-4000-8000-000000000001", 1, time.Now(), h)
	output := filepath.Join(dir, "copy.tracebackup")
	f, err := os.Create(output)
	if err != nil {
		t.Fatal(err)
	}
	if err := writeArchive(context.Background(), f, dump, manifest); err != nil {
		t.Fatal(err)
	}
	f.Close()
	raw, err := os.ReadFile(output)
	if err != nil {
		t.Fatal(err)
	}
	data, err := json.Marshal(manifest)
	if err != nil {
		t.Fatal(err)
	}
	if manifest.Format != 2 || len(raw) != 24+len(data)+len(payload)+sha256.Size ||
		string(raw[:8]) != "TRCEBKP\x00" || binary.BigEndian.Uint16(raw[8:]) != 2 ||
		binary.BigEndian.Uint16(raw[10:]) != 0 || binary.BigEndian.Uint32(raw[12:]) != uint32(len(data)) ||
		binary.BigEndian.Uint64(raw[16:]) != uint64(len(payload)) ||
		!bytes.Equal(raw[24:24+len(data)], data) || !bytes.Equal(raw[24+len(data):len(raw)-sha256.Size], payload) {
		t.Fatal("export must be a binary Trace v2 frame")
	}
	body := raw[:len(raw)-sha256.Size]
	digest := sha256.Sum256(body)
	if !bytes.Equal(digest[:], raw[len(body):]) {
		t.Fatal("trailer must cover the raw header, manifest and dump")
	}
	result, err := Read(context.Background(), output, nil, "", 1)
	if err != nil || result.Manifest != manifest {
		t.Fatalf("failed to inspect own archive: %v", err)
	}
	link := filepath.Join(dir, "link.tracebackup")
	if err := os.Symlink(output, link); err != nil {
		t.Fatal(err)
	}
	if _, err := Read(context.Background(), link, nil, "", 1); err == nil {
		t.Fatal("accepted a symbolic link to a valid archive")
	}
	dst, err := os.Create(filepath.Join(dir, "verified"))
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	if _, err := Read(context.Background(), output, dst, strings.Repeat("0", 64), 1); !errors.Is(err, ErrChanged) {
		t.Fatal("expected approval mismatch")
	}
	if _, err := Read(context.Background(), output, dst, result.Fingerprint, 1); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(dst.Name())
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatal("dump bytes changed")
	}
	if _, err := json.Marshal(result); err != nil {
		t.Fatal(err)
	}
}

func TestLegacyZIPCannotClaimBinaryFormat(t *testing.T) {
	dir := t.TempDir()
	data := []byte("legacy payload")
	h := sha256.New()
	h.Write(data)
	m := dumpManifest("00000000-0000-4000-8000-000000000001", 1, time.Now(), h)
	for _, format := range []int{1, 2} {
		m.Format = format
		manifest, err := json.Marshal(m)
		if err != nil {
			t.Fatal(err)
		}
		var buf bytes.Buffer
		z := zip.NewWriter(&buf)
		for name, payload := range map[string][]byte{"manifest.json": manifest, "database.dump": data} {
			part, err := z.CreateHeader(&zip.FileHeader{Name: name, Method: zip.Store})
			if err != nil {
				t.Fatal(err)
			}
			if _, err := part.Write(payload); err != nil {
				t.Fatal(err)
			}
		}
		if err := z.Close(); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(dir, "legacy.tracebackup")
		if err := os.WriteFile(path, buf.Bytes(), 0600); err != nil {
			t.Fatal(err)
		}
		got, err := Read(t.Context(), path, nil, newInspection(m).Fingerprint, 1)
		if format == 1 && (err != nil || got.Manifest != m) {
			t.Fatalf("legacy backup rejected: %v", err)
		}
		if format == 2 && !errors.Is(err, ErrArchive) {
			t.Fatalf("ZIP with v2 manifest must fail: %v", err)
		}
	}
}

func TestBinaryFrameValidation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "synthetic.tracebackup")
	payload := []byte("PGDMP test")
	h := sha256.New()
	h.Write(payload)
	m := dumpManifest("00000000-0000-4000-8000-000000000001", 2, time.Now(), h)
	// Make a frame independently of the exporter. Whitespace must participate
	// in the outer checksum without changing the approval fingerprint.
	frame := func(m Manifest, dump []byte) []byte {
		data, err := json.MarshalIndent(m, "", "  ")
		if err != nil {
			t.Fatal(err)
		}
		raw := []byte("TRCEBKP\x00\x00\x02\x00\x00")
		raw = binary.BigEndian.AppendUint32(raw, uint32(len(data)))
		raw = binary.BigEndian.AppendUint64(raw, uint64(len(dump)))
		raw = append(raw, data...)
		raw = append(raw, dump...)
		sum := sha256.Sum256(raw)
		return append(raw, sum[:]...)
	}
	check := func(name string, raw []byte, want error) {
		t.Helper()
		if err := os.WriteFile(path, raw, 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := Read(t.Context(), path, nil, "", 2); !errors.Is(err, want) {
			t.Fatalf("%s: got %v, want %v", name, err, want)
		}
	}
	raw := frame(m, payload)
	check("valid", raw, nil)
	if _, err := Read(t.Context(), path, nil, newInspection(m).Fingerprint, 2); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := Read(ctx, path, nil, "", 2); !errors.Is(err, context.Canceled) {
		t.Fatalf("read ignored cancellation: %v", err)
	}
	if _, err := Read(t.Context(), path, nil, "", 1); !errors.Is(err, ErrArchive) {
		t.Fatalf("accepted newer schema: %v", err)
	}
	for name, offset := range map[string]int{
		"magic": 7, "version": 9, "flags": 11, "manifest limit": 12, "dump limit": 16,
		"trailer": len(raw) - 1,
	} {
		corrupt := bytes.Clone(raw)
		corrupt[offset] ^= 0xff
		check(name, corrupt, ErrArchive)
	}
	check("short header", raw[:22], ErrArchive)
	check("truncated trailer", raw[:len(raw)-1], ErrArchive)
	check("trailing bytes", append(bytes.Clone(raw), 0), ErrArchive)
	check("inner checksum", frame(m, []byte("PGDMP modified")), ErrArchive)
	m.Format = 1
	check("legacy manifest", frame(m, payload), ErrArchive)
	m.Format = 2
	notDump := []byte("not a PG dump")
	m.SHA256 = fmt.Sprintf("%x", sha256.Sum256(notDump))
	check("missing PGDMP", frame(m, notDump), ErrArchive)
}
