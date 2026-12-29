// Package migrations is the common on-disk registry used by Go and Python.
package migrations

import (
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io/fs"
)

//go:embed registry.json 001_init.sql 002_search.sql 003_work_details.sql
var production embed.FS

//go:embed verify_search.sql
var VerifySearchSQL string

//go:embed verify_work_details.sql
var VerifyWorkDetailsSQL string

var ErrRegistry = errors.New("migration registry checksum or sequence mismatch")

type Migration struct {
	Version int    `json:"version"`
	File    string `json:"file"`
	SHA256  string `json:"sha256"`
	SQL     string `json:"-"`
}

func Load(testV4 bool) ([]Migration, error) {
	list, err := load(production, "registry.json", 1)
	if err != nil || !testV4 {
		return list, err
	}
	return appendTest(list)
}

func load(files fs.FS, manifest string, start int) ([]Migration, error) {
	data, err := fs.ReadFile(files, manifest)
	if err != nil {
		return nil, ErrRegistry
	}
	var list []Migration
	if json.Unmarshal(data, &list) != nil || len(list) == 0 {
		return nil, ErrRegistry
	}
	for i := range list {
		item := &list[i]
		if item.Version != start+i {
			return nil, ErrRegistry
		}
		sql, err := fs.ReadFile(files, item.File)
		checksum := sha256.Sum256(sql)
		if err != nil || hex.EncodeToString(checksum[:]) != item.SHA256 {
			return nil, ErrRegistry
		}
		item.SQL = string(sql)
	}
	return list, nil
}
