// Package rpc implements the Trace v1 line protocol.
package rpc

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"
)

const Version = 1
const MaxFrame = 1 << 20
const maxIDBytes = 1024

type Error struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	Retryable bool   `json:"retryable"`
}

var badRequest = &Error{Code: "BAD_REQUEST", Message: "Некорректный запрос"}
var cancelledBeforeStart = &Error{Code: "CANCELLED", Message: "Операция отменена до запуска"}

type Request struct {
	Method string
	Params map[string]json.RawMessage
}

type Handler func(context.Context, Request) (result any, problem *Error, stop bool)

type response struct {
	Version int     `json:"v"`
	ID      *string `json:"id"`
	OK      *bool   `json:"ok,omitempty"`
	Result  any     `json:"result,omitempty"`
	Error   *Error  `json:"error,omitempty"`
	Event   string  `json:"event,omitempty"`
	Stage   string  `json:"stage,omitempty"`
}

type progressKey struct{}

func Progress(ctx context.Context, stage string) {
	if emit, ok := ctx.Value(progressKey{}).(func(string)); ok {
		emit(stage)
	}
}

type input struct {
	request Request
	id      *string
	problem *Error
	cancel  bool
}

type dispatch struct {
	reply response
	stop  bool
}

func Serve(in io.Reader, out io.Writer, handle Handler) error {
	return ServeContext(context.Background(), in, out, handle)
}

// ServeContext keeps reading control frames while a single worker owns the service.
// Ordinary pipelined requests are queued with a bounded backlog.
func ServeContext(ctx context.Context, in io.Reader, out io.Writer, handle Handler) error {
	frames := make(chan input)
	readError := make(chan error, 1)
	var inputEnded atomic.Bool
	done := make(chan struct{})
	defer close(done)
	go readInputs(in, frames, readError, done, &inputEnded)

	const maxQueued = 8
	var queue []input
	for frames != nil || len(queue) != 0 {
		var next input
		if len(queue) > 0 {
			next, queue = queue[0], queue[1:]
		} else {
			select {
			case <-ctx.Done():
				return nil
			case frame, ok := <-frames:
				if !ok {
					return <-readError
				}
				next = frame
			}
		}
		if ctx.Err() != nil {
			return nil
		}
		if next.cancel {
			continue
		}
		maintenance := strings.HasPrefix(next.request.Method, "backup.")
		if maintenance && inputEnded.Load() {
			next.problem = cancelledBeforeStart
		}
		if next.problem != nil {
			if err := writeResponse(out, response{Version: Version, ID: next.id, Error: next.problem}); err != nil {
				return err
			}
			continue
		}

		timeout := 5 * time.Second
		if next.request.Method == "health" {
			timeout = 40 * time.Second
		}
		if maintenance {
			timeout = 30 * time.Minute
		}
		requestCtx, cancel := context.WithTimeout(ctx, timeout)
		events := make(chan dispatch, 8)
		progress := func(stage string) {
			select {
			case events <- dispatch{reply: response{Version: Version, ID: next.id, Event: "progress", Stage: stage}}:
			case <-requestCtx.Done():
			}
		}
		go func() {
			result, problem, stop := handle(context.WithValue(requestCtx, progressKey{}, progress), next.request)
			ok := problem == nil
			events <- dispatch{reply: response{Version: Version, ID: next.id, OK: &ok, Result: result, Error: problem}, stop: stop}
		}()

		var transportErr error
		for {
			select {
			case event := <-events:
				if transportErr == nil {
					transportErr = writeResponse(out, event.reply)
				}
				if event.reply.Event == "" {
					cancel()
					if transportErr != nil || event.stop {
						return transportErr
					}
					goto nextRequest
				}
				if transportErr != nil {
					cancel()
				}
			case frame, ok := <-frames:
				if !ok {
					frames = nil
					if err := <-readError; transportErr == nil {
						transportErr = err
					}
					if maintenance || transportErr != nil {
						cancel()
					}
				} else if frame.cancel {
					if frame.id != nil && *frame.id == *next.id {
						cancel()
					} else {
						for i := range queue {
							if queue[i].id != nil && *queue[i].id == *frame.id {
								queue[i].problem = cancelledBeforeStart
								break
							}
						}
					}
				} else if len(queue) < maxQueued {
					queue = append(queue, frame)
				} else if transportErr == nil {
					transportErr = writeResponse(out, response{Version: Version, ID: frame.id,
						Error: &Error{Code: "BUSY", Message: "Слишком много ожидающих запросов", Retryable: true}})
					if transportErr != nil {
						cancel()
					}
				}
			}
		}
	nextRequest:
	}
	return nil
}

func readInputs(in io.Reader, frames chan<- input, readError chan<- error, done <-chan struct{}, inputEnded *atomic.Bool) {
	defer close(frames)
	reader := bufio.NewReader(in)
	for {
		frame, oversized, err := readFrame(reader)
		if err != nil {
			inputEnded.Store(true)
			if errors.Is(err, io.EOF) {
				err = nil
			}
			readError <- err
			return
		}
		var next input
		if oversized {
			next.problem = &Error{Code: "BAD_REQUEST", Message: "Запрос превышает лимит размера"}
		} else if id := parseCancel(frame); id != nil {
			next.id, next.cancel = id, true
		} else {
			next.request, next.id, next.problem = parse(frame)
		}
		select {
		case frames <- next:
		case <-done:
			return
		}
	}
}

func parseCancel(frame []byte) *string {
	if !utf8.Valid(frame) || !json.Valid(frame) {
		return nil
	}
	fields, unique := requestFields(frame)
	if !unique || len(fields) != 3 {
		return nil
	}
	var event, id string
	var version int
	if json.Unmarshal(fields["event"], &event) != nil || event != "cancel" ||
		json.Unmarshal(fields["v"], &version) != nil || version != Version ||
		json.Unmarshal(fields["id"], &id) != nil || id == "" || len(id) > maxIDBytes {
		return nil
	}
	return &id
}

// readFrame consumes through LF even if the accumulated frame exceeds the limit.
func readFrame(reader *bufio.Reader) ([]byte, bool, error) {
	var frame []byte
	var oversized bool
	for {
		chunk, err := reader.ReadSlice('\n')
		if err == nil {
			chunk = chunk[:len(chunk)-1]
		}
		if !oversized {
			if len(frame)+len(chunk) > MaxFrame {
				oversized = true
				frame = nil
			} else {
				frame = append(frame, chunk...)
			}
		}
		if !errors.Is(err, bufio.ErrBufferFull) {
			return frame, oversized, err
		}
	}
}

func parse(frame []byte) (Request, *string, *Error) {
	if !utf8.Valid(frame) || !json.Valid(frame) {
		return Request{}, nil, badRequest
	}
	fields, unique := requestFields(frame)
	if !unique {
		return Request{}, nil, badRequest
	}

	var id string
	if json.Unmarshal(fields["id"], &id) != nil || id == "" || len(id) > maxIDBytes {
		return Request{}, nil, badRequest
	}
	var version *int
	if json.Unmarshal(fields["v"], &version) != nil || version == nil {
		return Request{}, &id, badRequest
	}
	if *version != Version {
		return Request{}, &id, &Error{Code: "UNSUPPORTED_VERSION", Message: "Версия протокола не поддерживается"}
	}
	params, valid := Object(fields["params"])
	var request Request
	if len(fields) != 4 || !valid ||
		json.Unmarshal(fields["method"], &request.Method) != nil || request.Method == "" {
		return Request{}, &id, badRequest
	}
	request.Params = params
	return request, &id, nil
}

// Object decodes a JSON object without accepting duplicate keys.
func Object(data []byte) (map[string]json.RawMessage, bool) {
	if !json.Valid(data) {
		return nil, false
	}
	return requestFields(data)
}

func requestFields(frame []byte) (map[string]json.RawMessage, bool) {
	decoder := json.NewDecoder(bytes.NewReader(frame))
	token, err := decoder.Token()
	if err != nil || token != json.Delim('{') {
		return nil, false
	}
	fields := make(map[string]json.RawMessage, 4)
	for decoder.More() {
		token, err := decoder.Token()
		name, isString := token.(string)
		if err != nil || !isString {
			return nil, false
		}
		if _, duplicate := fields[name]; duplicate {
			return nil, false
		}
		var value json.RawMessage
		if err := decoder.Decode(&value); err != nil {
			return nil, false
		}
		fields[name] = value
	}
	return fields, true
}

func writeResponse(out io.Writer, reply response) error {
	if reply.Event == "" && reply.OK == nil {
		ok := false
		reply.OK = &ok
	}
	data, err := json.Marshal(reply)
	if err != nil || len(data) > MaxFrame {
		ok := false
		data, err = json.Marshal(response{Version: Version, OK: &ok, Error: &Error{
			Code: "INTERNAL", Message: "Не удалось сформировать ответ",
		}})
		if err != nil {
			return err
		}
	}
	_, err = out.Write(append(data, '\n'))
	return err
}
