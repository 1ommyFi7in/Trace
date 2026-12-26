package backup

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestManifestRequiresExactKeysTypesAndUTC(t *testing.T) {
	good := `{"product":"Trace","format":1,"pg":17,"schema":1,"workspace":"00000000-0000-4000-8000-000000000001","created":"2027-01-02T03:04:05.123456789Z","sha256":"` + strings.Repeat("0", 64) + `"}`
	for _, valid := range []string{good, strings.Replace(good, "123456789Z", "1+00:00", 1)} {
		if _, err := parseManifest([]byte(valid), 1); err != nil {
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
		if _, err := parseManifest([]byte(invalid), 1); !errors.Is(err, ErrArchive) {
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
