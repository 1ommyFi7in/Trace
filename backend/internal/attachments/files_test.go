package attachments

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestSaveRejectsTraversalAndDoesNotOverwrite(t *testing.T) {
	root := t.TempDir()
	dir := filepath.Join(root, "target")
	child := filepath.Join(root, "outside", "child")
	for _, path := range []string{dir, child} {
		if err := os.MkdirAll(path, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(child, link); err != nil {
		t.Fatal(err)
	}
	for _, destination := range []struct{ directory, name string }{
		{dir, "../escape"}, {link + "/..", "escape"}, {dir, `..\escape`},
	} {
		if _, err := Save(context.Background(), destination.directory, destination.name, []byte("escape")); !errors.Is(err, ErrName) {
			t.Fatalf("unsafe destination accepted: %v", err)
		}
	}
	name := "binary.dat"
	want := []byte{0, 255, 10}
	path, err := Save(context.Background(), dir, name, want)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Save(context.Background(), dir, name, []byte("replace")); !errors.Is(err, ErrExists) {
		t.Fatalf("existing file accepted: %v", err)
	}
	data, err := os.ReadFile(path)
	if err != nil || !bytes.Equal(data, want) {
		t.Fatal("destination was overwritten")
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 2 {
		t.Fatal("staging was not removed")
	}
}
