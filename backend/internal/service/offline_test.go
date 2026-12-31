package service

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"local/trace/internal/rpc"
)

func offlineParams() fields {
	params, _ := rpc.Object([]byte(`{"workspace":"34000000-0000-4000-8000-000000000001",
        "database":"trace_0123456789abcdef","id":"34000000-0000-4000-8000-000000000002",
        "expectedRevision":0,"kind":"action","body":" Сверить макет ","dueAt":null,"completed":false}`))
	return params
}

func TestOfflineApplyRejectsMalformedRequestsBeforeOpeningProfile(t *testing.T) {
	reject := func(test string, params fields) {
		t.Helper()
		_, problem, stop := new(Service).Handle(context.Background(), rpc.Request{Method: "offline.apply", Params: params})
		if problem == nil || problem.Code != "VALIDATION" || stop {
			t.Fatalf("%s: expected validation before accessing profile, got %+v", test, problem)
		}
	}
	for key := range offlineParams() {
		params := offlineParams()
		delete(params, key)
		reject("missing "+key, params)
	}
	for key, values := range map[string][]string{
		"private": {"false"}, "ownerId": {"null"}, "result": {`"отчёт"`},
		"workspace": {`"test"`, "null"}, "database": {`"other"`, `"trace_0123456789ABCDEF"`, "null"},
		"id": {`"test"`, "null"}, "expectedRevision": {"null", "-1", "0.5", `"0"`},
		"kind": {`"waiting"`, `"risk"`, `"meeting"`, `"goal"`, `"feedback"`, `"unknown"`},
		"body": {"null", `"    "`, `"x\u0000y"`, `"` + strings.Repeat("Б", 8193) + `"`},
		"dueAt": {`"2031-02-20"`, `"2031-02-20T19:00:00"`, `"2031-02-30T00:00:00Z"`, "true",
			`"2031-02-20T8:00:00Z"`, `"2031-02-20T19:00:00+24:00"`, `"2031-02-20T19:00:00+03:60"`},
		"completed": {"null", "0", `"true"`},
	} {
		for _, raw := range values {
			params := offlineParams()
			params[key] = json.RawMessage(raw)
			reject("invalid "+key, params)
		}
	}
}

func TestOfflineApplyParsesOnlySupportedKindsAndCanonicalizesFields(t *testing.T) {
	for _, kind := range []string{"action", "inbox", "meeting", "waiting", "decision", "risk"} {
		params := offlineParams()
		params["kind"], _ = json.Marshal(kind)
		if kind == "inbox" || kind == "action" {
			created, err := parseOfflineApply(params)
			if err != nil || created.ExpectedRevision != 0 || created.DueAt != nil || created.Completed ||
				created.Body != "Сверить макет" || created.Kind != kind {
				t.Fatalf("invalid create for %s: %+v, %v", kind, created, err)
			}
		}
		params["expectedRevision"] = json.RawMessage("5")
		params["body"] = json.RawMessage(`"\n    пример кода  \n"`)
		params["dueAt"] = json.RawMessage(`"2031-02-20T19:30:00.123456789+03:00"`)
		params["completed"] = json.RawMessage("true")
		change, err := parseOfflineApply(params)
		want := time.Date(2031, 2, 20, 16, 30, 0, 123456000, time.UTC)
		if err != nil || change.ExpectedRevision != 5 || change.DueAt == nil || *change.DueAt != want ||
			!change.Completed || change.Body != "    пример кода  \n" || change.Kind != kind {
			t.Fatalf("invalid update for %s: %+v, %v", kind, change, err)
		}
	}
}
