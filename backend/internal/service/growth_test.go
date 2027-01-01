package service

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"local/trace/internal/rpc"
	"local/trace/internal/store"
)

func TestGrowthGradesAndProfessions(t *testing.T) {
	params, _ := rpc.Object(json.RawMessage(`{
		"id":"37000000-0000-4000-8000-000000000004","personId":"37000000-0000-4000-8000-000000000001",
		"status":"draft","link":"","notes":"","materials":"","expectedRevision":0
	}`))
	if _, err := parseGrowth(params); !errors.Is(err, store.ErrEntryInvalid) {
		t.Fatal("accepted draft without grades")
	}
	params["gradeFrom"] = json.RawMessage(`"  G1 "`)
	params["gradeTo"] = json.RawMessage(`" G2  "`)
	item, err := parseGrowth(params)
	if err != nil || item.GradeFrom != "G1" || item.GradeTo != "G2" || item.ProfessionFrom != "" || item.ProfessionTo != "" {
		t.Fatalf("grades without professions: %+v, %v", item, err)
	}
	for _, name := range []string{"gradeFrom", "gradeTo", "professionFrom", "professionTo"} {
		t.Run(name, func(t *testing.T) {
			max := 128
			if strings.HasPrefix(name, "profession") {
				max = 512
			}
			original := params[name]
			defer func() {
				if original == nil {
					delete(params, name)
				} else {
					params[name] = original
				}
			}()
			exact := strings.Repeat("я", max/2)
			params[name], _ = json.Marshal(" " + exact + " ")
			if _, err := parseGrowth(params); err != nil {
				t.Fatalf("rejected exact byte limit: %v", err)
			}
			for _, invalid := range []string{`null`, `123`, `"a\u0000b"`, `"` + exact + `x"`} {
				params[name] = json.RawMessage(invalid)
				if _, err := parseGrowth(params); !errors.Is(err, store.ErrEntryInvalid) {
					t.Fatalf("accepted invalid %s", invalid)
				}
			}
			if max == 128 {
				params[name] = json.RawMessage(`"  "`)
				if _, err := parseGrowth(params); !errors.Is(err, store.ErrEntryInvalid) {
					t.Fatal("accepted blank grade")
				}
			}
		})
	}
}

func TestGrowthRejectsProjectID(t *testing.T) {
	params, _ := rpc.Object(json.RawMessage(`{
		"id":"37000000-0000-4000-8000-000000000004","personId":"37000000-0000-4000-8000-000000000001",
		"status":"draft","link":"","notes":"","materials":"","expectedRevision":0,
		"gradeFrom":"G1","gradeTo":"G2"
	}`))
	for _, value := range []string{`null`, `"37000000-0000-4000-8000-000000000002"`} {
		params["projectId"] = json.RawMessage(value)
		if _, err := parseGrowth(params); !errors.Is(err, store.ErrEntryInvalid) {
			t.Fatalf("accepted projectId %s: %v", value, err)
		}
	}
}

func TestGrowthLegacyRead(t *testing.T) {
	var item store.GrowthRequest
	err := json.Unmarshal([]byte(`{"id":"g","personId":"p","status":"draft","revision":2}`), &item)
	if err != nil || item.Revision != 2 || item.GradeFrom != "" || item.GradeTo != "" ||
		item.ProfessionFrom != "" || item.ProfessionTo != "" {
		t.Fatalf("legacy request: %+v, %v", item, err)
	}
}
