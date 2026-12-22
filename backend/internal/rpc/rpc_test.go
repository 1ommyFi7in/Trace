package rpc

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"strings"
	"testing"
	"time"
)

func TestServeFrameLimitsAndEOF(t *testing.T) {
	request := `{"v":1,"id":"request","method":"hello","params":{}}`
	atLimit := request + strings.Repeat(" ", MaxFrame-len(request))
	input := strings.NewReader(atLimit + "\n" + atLimit + " \n" + request + "\n" + request)
	var output bytes.Buffer
	var calls int
	err := Serve(input, &output, func(ctx context.Context, req Request) (any, *Error, bool) {
		calls++
		if req.Method != "hello" || req.Params == nil {
			t.Fatal("request not preserved")
		}
		if _, ok := ctx.Deadline(); !ok {
			t.Fatal("request has no deadline")
		}
		return true, nil, false
	})
	if err != nil || calls != 2 {
		t.Fatalf("Serve returned %v after %d handler calls", err, calls)
	}
	decoder := json.NewDecoder(&output)
	for i, wantOK := range []bool{true, false, true} {
		var got response
		if err := decoder.Decode(&got); err != nil {
			t.Fatalf("response %d: %v", i, err)
		}
		if got.OK == nil || *got.OK != wantOK || got.Version != Version {
			t.Fatalf("response %d has wrong status or version", i)
		}
		if wantOK {
			if got.ID == nil || *got.ID != "request" || got.Result != true {
				t.Fatalf("response %d missing id or result", i)
			}
		} else if got.ID != nil || got.Error == nil || got.Error.Code != "BAD_REQUEST" {
			t.Fatalf("response %d missing frame error", i)
		}
	}
	if err := decoder.Decode(new(response)); err != io.EOF {
		t.Fatalf("unexpected response after the last complete frame: %v", err)
	}
}

func TestParseInvalidRequests(t *testing.T) {
	tests := []struct {
		name, frame, id, code string
	}{
		{"bad JSON", `{"id":"a",`, "", "BAD_REQUEST"},
		{"array", `[]`, "", "BAD_REQUEST"},
		{"trailing value", `{"id":"a"} {}`, "", "BAD_REQUEST"},
		{"numeric id", `{"v":1,"id":10,"method":"hello","params":{}}`, "", "BAD_REQUEST"},
		{"empty id", `{"v":1,"id":"","method":"hello","params":{}}`, "", "BAD_REQUEST"},
		{"id too long", `{"v":1,"id":"` + strings.Repeat("я", 512) + `a","method":"shutdown","params":{}}`, "", "BAD_REQUEST"},
		{"duplicate id", `{"v":1,"id":"a","id":"b","method":"hello","params":{}}`, "", "BAD_REQUEST"},
		{"null version", `{"v":null,"id":"a","method":"hello","params":{}}`, "a", "BAD_REQUEST"},
		{"fractional version", `{"v":1.0,"id":"a","method":"hello","params":{}}`, "a", "BAD_REQUEST"},
		{"future version", `{"v":2,"id":"a","method":"hello","params":{}}`, "a", "UNSUPPORTED_VERSION"},
		{"missing method", `{"v":1,"id":"a","params":{}}`, "a", "BAD_REQUEST"},
		{"null params", `{"v":1,"id":"a","method":"hello","params":null}`, "a", "BAD_REQUEST"},
		{"array params", `{"v":1,"id":"a","method":"hello","params":[]}`, "a", "BAD_REQUEST"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, id, problem := parse([]byte(tc.frame))
			if tc.id == "" && id != nil || tc.id != "" && (id == nil || *id != tc.id) {
				t.Fatal("wrong request id")
			}
			if problem == nil || problem.Code != tc.code {
				t.Fatalf("expected %s, got %v", tc.code, problem)
			}
		})
	}
}

func TestWaitingMaintenanceDoesNotRunAfterCancelOrEOF(t *testing.T) {
	for _, cancelFrame := range []bool{true, false} {
		t.Run(fmt.Sprintf("cancel=%v", cancelFrame), func(t *testing.T) {
			reader, writer := io.Pipe()
			defer reader.Close()
			defer writer.Close()
			runHealth := make(chan struct{})
			enteredHealth := make(chan struct{})
			var output bytes.Buffer
			finished := make(chan error, 1)
			go func() {
				finished <- Serve(reader, &output, func(_ context.Context, req Request) (any, *Error, bool) {
					if req.Method == "health" {
						close(enteredHealth)
						<-runHealth
					}
					return req.Method, nil, req.Method == "shutdown"
				})
			}()
			fmt.Fprintln(writer, `{"v":1,"id":"h","method":"health","params":{}}`)
			<-enteredHealth
			fmt.Fprintln(writer, `{"v":1,"id":"x","method":"backup.restore","params":{}}`)
			if cancelFrame {
				fmt.Fprintln(writer, `{"v":1,"id":"x","event":"cancel"}`)
				// The parser can't accept this third request until it has delivered cancel.
				fmt.Fprintln(writer, `{"v":1,"id":"last","method":"shutdown","params":{}}`)
			} else {
				writer.Close()
				// Let Serve observe closure while health is in flight.
				time.Sleep(20 * time.Millisecond)
			}
			close(runHealth)
			select {
			case err := <-finished:
				if err != nil {
					t.Fatal(err)
				}
			case <-time.After(time.Second):
				t.Fatal("dispatcher did not finish")
			}
			decoder := json.NewDecoder(&output)
			var health, backup response
			if decoder.Decode(&health) != nil || decoder.Decode(&backup) != nil {
				t.Fatal("missing queued replies")
			}
			if backup.ID == nil || *backup.ID != "x" || backup.Error == nil || backup.Error.Code != "CANCELLED" {
				t.Fatalf("queued maintenance ran: %+v", backup)
			}
		})
	}
}
