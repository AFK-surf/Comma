package accountproxy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	logrus "github.com/sirupsen/logrus"
)

type observationHook struct {
	events chan *logrus.Entry
	fail   bool
}

func (h *observationHook) Levels() []logrus.Level { return logrus.AllLevels }
func (h *observationHook) Fire(e *logrus.Entry) error {
	if h.fail {
		panic("PRIVATE_LOG_FAILURE")
	}
	if strings.HasPrefix(e.Message, "subscription_") {
		copy := e.Dup()
		copy.Message = e.Message
		h.events <- copy
	}
	return nil
}
func captureObservations(t *testing.T, fail bool) *observationHook {
	t.Helper()
	h := &observationHook{events: make(chan *logrus.Entry, 32), fail: fail}
	logger := logrus.StandardLogger()
	old := logger.ReplaceHooks(logrus.LevelHooks{})
	level := logger.GetLevel()
	logger.SetLevel(logrus.InfoLevel)
	logger.AddHook(h)
	t.Cleanup(func() { logger.ReplaceHooks(old); logger.SetLevel(level) })
	return h
}

// nextObservation waits for the next observation. The tests run in synctest
// bubbles, so an observation that can never come is a deadlock the bubble
// reports.
func nextObservation(t *testing.T, h *observationHook) *logrus.Entry {
	t.Helper()
	return <-h.events
}
func TestNativeBlockingCallReportsUpstreamBeforeHostData(t *testing.T) {
	// The transport's trace hooks need a real HTTP connection. Server, client
	// and transport live in the bubble, so the clock the code reads stands
	// still while bytes are in flight.
	synctest.Test(t, func(t *testing.T) {
		h := captureObservations(t, false)
		release := make(chan struct{})
		defer close(release)
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprint(w, ": upstream-started\n\n")
			fmt.Fprint(w, `data: {"type":"response.reasoning_summary_text.delta","delta":"PRIVATE_REASONING"}`+"\n\n")
			fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"object\":\"response\",\"status\":\"completed\",\"output\":[]}}\n\n")
			w.(http.Flusher).Flush()
			select {
			case <-release:
			case <-r.Context().Done():
				return
			}

		}))
		defer server.Close()
		transport := &http.Transport{}
		defer transport.CloseIdleConnections()
		u, _ := url.Parse(server.URL)
		parent, cancel := context.WithCancel(context.Background())
		defer cancel()
		ctx, finish := observeCall(context.WithValue(parent, "cliproxy.roundtripper", &rewriteTransport{url: u, handler: transport}), command{ID: "call-42", Op: "/v1/responses", Body: json.RawMessage(`{"input":"PRIVATE_PROMPT"}`)})
		data := make(chan []byte, 1)
		done := make(chan error, 1)
		go func() {
			err := execute(ctx, "/v1/responses", json.RawMessage(`{"model":"gpt-5.5","input":"PRIVATE_PROMPT"}`), Credential{Provider: "codex", Credentials: map[string]any{"access_token": "PRIVATE_TOKEN", "account_id": "PRIVATE_ACCOUNT"}}, func(b []byte) error { data <- b; return nil })
			finish(event{Type: "done"})
			done <- err
		}()
		// The transport reports a written request from its writer and the
		// response from its reader, two goroutines in no fixed order. Every
		// other observation follows the one before it.
		written := "subscription_upstream_request_written"
		sequence := []string{"subscription_sdk_call_start", "subscription_upstream_first_byte", "subscription_upstream_headers", "subscription_upstream_first_body", "subscription_upstream_first_event", "subscription_upstream_first_reasoning", "subscription_upstream_terminal", "subscription_upstream_response_metadata"}
		var got []string
		for range len(sequence) + 1 {
			e := nextObservation(t, h)
			if e.Data["worker_request_id"] != "call-42" {
				t.Fatalf("unexpected event: %v", e)
			}
			encoded, _ := json.Marshal(e.Data)
			if strings.Contains(string(encoded), "PRIVATE_") {
				t.Fatal("payload leaked")
			}
			got = append(got, e.Message)
		}
		at := slices.Index(got, written)
		if at < 1 || !slices.Equal(slices.Delete(slices.Clone(got), at, at+1), sequence) {
			t.Fatalf("observations %v", got)
		}
		select {
		case <-data:
			t.Fatal("blocking executor emitted before completion")
		default:
		}
		release <- struct{}{}
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		if len(<-data) == 0 {
			t.Fatal("empty result")
		}
		e := nextObservation(t, h)
		if e.Message != "subscription_upstream_body_end" || e.Data["reason"] != "eof" || e.Data["terminal_seen"] != true {
			t.Fatal(e)
		}
		e = nextObservation(t, h)
		if e.Message != "subscription_sdk_call_finish" || e.Data["outcome"] != "ok" {
			t.Fatal(e)
		}
	})
}
func TestObservationFailurePreservesWorkerResult(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		captureObservations(t, true)
		c := wire(t, func(context.Context, string, json.RawMessage, Credential, emitter) error { return nil })
		c.send(t, "call-43", "call", "/normalize")
		if result := c.next(t); result.Type != "done" {
			t.Fatal(result)
		}
	})
}
func TestObservationRejectsUntrustedOperationAndErrorText(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := captureObservations(t, false)
		_, finish := observeCall(context.Background(), command{ID: "PRIVATE_TOKEN?", Op: "PRIVATE_URL", Body: json.RawMessage(`{"secret":"PRIVATE_BODY"}`)})
		finish(event{Type: "error", Status: 429, Code: "PRIVATE_ERROR", Data: []byte("PRIVATE_RESPONSE")})
		for i := 0; i < 2; i++ {
			e := nextObservation(t, h)
			b, _ := json.Marshal(e.Data)
			if strings.Contains(string(b), "PRIVATE_") {
				t.Fatal("private data leaked")
			}
			if e.Data["worker_request_id"] != "invalid" || e.Data["operation"] != "unknown" {
				t.Fatal(e)
			}
		}
	})
}

func TestBodyObservationBoundsAndPreservesPrivateBytes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := captureObservations(t, false)
		payload := "data: " + strings.Repeat("PRIVATE_BODY", 10000) + "\n\ndata: {\"type\":\"PRIVATE_EVENT\"}\n\n"
		b := &observedBody{ReadCloser: io.NopCloser(strings.NewReader(payload)), fields: logrus.Fields{"worker_request_id": "bounded"}, started: time.Now(), lastProgress: time.Now(), sse: true}
		got, err := io.ReadAll(b)
		if err != nil || string(got) != payload {
			t.Fatal("observation changed body")
		}
		if b.oversized != 1 || cap(b.line) > 100000 {
			t.Fatalf("unbounded observer: %d", cap(b.line))
		}
		for len(h.events) > 0 {
			e := nextObservation(t, h)
			data, _ := json.Marshal(e.Data)
			if strings.Contains(string(data), "PRIVATE_") {
				t.Fatal("private content logged")
			}
		}
	})
}

func TestBodyObservationLoggingFailurePreservesBytes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		captureObservations(t, true)
		payload := "data: {\"type\":\"response.completed\"}\n\n"
		b := &observedBody{ReadCloser: io.NopCloser(strings.NewReader(payload)), fields: logrus.Fields{}, started: time.Now(), lastProgress: time.Now(), sse: true}
		got, err := io.ReadAll(b)
		if err != nil || string(got) != payload {
			t.Fatal("logging failure changed result")
		}
	})
}

func TestLargeCompletionIsVisibleBeforeEOF(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := captureObservations(t, false)
		payload := "data: {\"type\":\"response.completed\",\"response\":{\"text\":\"" + strings.Repeat("PRIVATE_OUTPUT", 10000) + "\"}}\n\n"
		b := &observedBody{ReadCloser: io.NopCloser(strings.NewReader(payload)), fields: logrus.Fields{}, started: time.Now(), lastProgress: time.Now(), sse: true}
		got := make([]byte, len(payload))
		n, err := io.ReadFull(b, got)
		if err != nil || n != len(payload) || string(got) != payload || !b.terminal || b.ended {
			t.Fatal("large terminal not observed before EOF")
		}
		for len(h.events) > 0 {
			e := nextObservation(t, h)
			data, _ := json.Marshal(e.Data)
			if strings.Contains(string(data), "PRIVATE_") {
				t.Fatal("content leaked")
			}
			if e.Message == "subscription_upstream_response_metadata" && e.Data["response_metadata_complete"] != false {
				t.Fatal("oversized metadata was treated as complete")
			}
		}
	})
}

func TestContentProgressAndUsagePreserveBodyAndExcludeContent(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := captureObservations(t, false)
		payload := `data: {"type":"response.reasoning_summary_text.delta","delta":"PRIVATE_REASONING"}

	data: {"type":"response.function_call_arguments.delta","delta":"PRIVATE_TOOL"}

	data: {"type":"response.output_text.delta","delta":"PRIVATE_TEXT"}

	data: {"type":"response.completed","response":{"usage":{"input_tokens":100,"output_tokens":40,"input_tokens_details":{"cached_tokens":0},"output_tokens_details":{"reasoning_tokens":30}},"output":[{"type":"reasoning","encrypted_content":"PRIVATE_CIPHER"}]}}

	`
		b := &observedBody{ReadCloser: io.NopCloser(strings.NewReader(payload)), fields: logrus.Fields{}, started: time.Now(), lastProgress: time.Now(), sse: true}
		got, err := io.ReadAll(b)
		if err != nil || string(got) != payload {
			t.Fatal("changed body")
		}
		seen := map[string]bool{}
		for len(h.events) > 0 {
			e := nextObservation(t, h)
			seen[e.Message] = true
			encoded, _ := json.Marshal(e.Data)
			if strings.Contains(string(encoded), "PRIVATE_") {
				t.Fatal("content leaked")
			}
			if e.Message == "subscription_upstream_response_metadata" {
				if e.Data["reasoning_tokens"] != int64(30) || e.Data["cached_tokens_reported"] != true || e.Data["cached_tokens"] != int64(0) || e.Data["encrypted_reasoning_items"] != 1 {
					t.Fatal(e)
				}
			}
		}
		for _, name := range []string{"subscription_upstream_first_reasoning", "subscription_upstream_first_text", "subscription_upstream_first_tool_arguments", "subscription_upstream_response_metadata"} {
			if !seen[name] {
				t.Fatal("missing", name)
			}
		}
	})
}

func TestProviderFailuresRemainDistinguishableWithoutPrivateBodies(t *testing.T) {
	for _, tc := range []struct {
		name, contentType, body, class string
		status                         int
	}{
		{"terminal_failure", "application/octet-stream", `data: {"type":"response.failed","response":{"error":{"code":"server_error","message":"PRIVATE_RESPONSE"}}}` + "\n\n", "server_error", 502},
		{"unknown_failure", "PRIVATE_HEADER", `data: {"type":"response.failed","response":{"error":{"code":"PRIVATE_ERROR_CODE","type":"PRIVATE_ERROR_TYPE","message":"PRIVATE_RESPONSE"}}}` + "\n\n", "unclassified", 502},
		{"empty_incomplete", "text/event-stream", `data: {"type":"response.incomplete","response":{"status":"incomplete","output":[],"usage":{"input_tokens":0,"output_tokens":0}}}` + "\n\n", "empty_incomplete_response", 502},
		{"missing_terminal", "text/html; PRIVATE_HEADER", "PRIVATE_RESPONSE", "stream_missing_terminal", 408},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				h := captureObservations(t, false)
				upstream := memoryTransport{http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					w.Header().Set("Content-Type", tc.contentType)
					fmt.Fprint(w, tc.body)
				})}
				u, _ := url.Parse("http://upstream.test")
				ctx, _ := observeCall(context.WithValue(context.Background(), "cliproxy.roundtripper", &rewriteTransport{url: u, handler: upstream}), command{ID: "diagnostic", Op: "/v1/responses"})
				err := execute(ctx, "/v1/responses", json.RawMessage(`{"model":"gpt-5.5","input":"PRIVATE_PROMPT"}`), Credential{Provider: "codex", Credentials: map[string]any{"access_token": "PRIVATE_TOKEN"}}, func([]byte) error { t.Fatal("failed request emitted output"); return nil })
				var oe *operationError
				if !errors.As(err, &oe) || oe.status != tc.status || oe.code != "subscription_request_failed" {
					t.Fatalf("unexpected public result: %v", err)
				}
				// Every observation of the call is made once its goroutines are blocked.
				synctest.Wait()
				found := false
				for len(h.events) > 0 {
					e := <-h.events
					encoded, _ := json.Marshal(e.Data)
					if strings.Contains(string(encoded), "PRIVATE_") {
						t.Fatal("private data escaped")
					}
					if e.Message == "subscription_sdk_failure" {
						found = true
						if e.Data["failure_class"] != tc.class {
							t.Fatalf("wrong failure class: %v", e.Data)
						}
					}
					if e.Message == "subscription_upstream_headers" && e.Data["response_content_type"] == nil {
						t.Fatal("missing normalized content type")
					}
				}
				if !found {
					t.Fatal("missing SDK failure classification")
				}
			})
		})
	}
}

// A stream that ends without its terminal event after output began keeps its
// closed class for the host and the observation log.
func TestInterruptedStreamKeepsClosedClass(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := captureObservations(t, false)
		upstream := memoryTransport{http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprint(w, `data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress","output":[]}}`+"\n\n")
			fmt.Fprint(w, `data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"delta":"PRIVATE_RESPONSE"}`+"\n\n")
		})}
		u, _ := url.Parse("http://upstream.test")
		ctx, _ := observeCall(context.WithValue(context.Background(), "cliproxy.roundtripper", &rewriteTransport{url: u, handler: upstream}), command{ID: "interrupted", Op: "/v1/responses"})
		wrote := false
		err := execute(ctx, "/v1/responses", json.RawMessage(`{"model":"gpt-5.5","input":"PRIVATE_PROMPT","stream":true}`), Credential{Provider: "codex", Credentials: map[string]any{"access_token": "PRIVATE_TOKEN"}}, func([]byte) error { wrote = true; return nil })
		var failure *subscriptionFailure
		if !wrote || !errors.As(err, &failure) || failure.status != 503 || failure.code != "upstream_stream_failed" || failure.class != "stream_missing_terminal" {
			t.Fatalf("unexpected result after output %v: %v", wrote, err)
		}
		synctest.Wait()
		found := false
		for len(h.events) > 0 {
			e := <-h.events
			encoded, _ := json.Marshal(e.Data)
			if strings.Contains(string(encoded), "PRIVATE_") {
				t.Fatal("private data escaped")
			}
			if e.Message == "subscription_sdk_failure" {
				found = true
				if e.Data["failure_class"] != "stream_missing_terminal" || e.Data["http_status"] != 503 {
					t.Fatalf("wrong observation: %v", e.Data)
				}
			}
		}
		if !found {
			t.Fatal("missing SDK failure classification")
		}
	})
}

// The host receives the closed class of a stream that failed after its data
// frames, and no log record has a stream field.
func TestInterruptedStreamReachesHostWithClosedClass(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		h := captureObservations(t, false)
		upstream := memoryTransport{http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprint(w, `data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress","output":[]}}`+"\n\n")
			fmt.Fprint(w, `data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"delta":"PRIVATE_RESPONSE"}`+"\n\n")
		})}
		u, _ := url.Parse("http://upstream.test")
		rt := &rewriteTransport{url: u, handler: upstream}
		input, writer := io.Pipe()
		reader, output := io.Pipe()
		go func() {
			_ = run(context.Background(), input, output, func(ctx context.Context, op string, body json.RawMessage, c Credential, emit emitter) error {
				return execute(context.WithValue(ctx, "cliproxy.roundtripper", rt), op, body, c, emit)
			})
			_ = output.Close()
		}()
		defer func() { _ = writer.Close(); _ = reader.Close() }()
		cmd, _ := json.Marshal(map[string]any{"id": "interrupted", "type": "call", "op": "/v1/responses",
			"body":       map[string]any{"model": "gpt-5.5", "input": "PRIVATE_PROMPT", "stream": true},
			"credential": map[string]any{"provider": "codex", "credentials": map[string]any{"access_token": "PRIVATE_TOKEN"}}})
		if err := writeFrame(writer, cmd); err != nil {
			t.Fatal(err)
		}
		ack, _ := json.Marshal(map[string]any{"id": "interrupted", "type": "ack"})
		data := 0
		var got map[string]any
		for {
			frame, err := readFrame(reader)
			if err != nil {
				t.Fatal(err)
			}
			got = nil
			_ = json.Unmarshal(frame, &got)
			if got["type"] != "data" {
				if strings.Contains(string(frame), "PRIVATE_") {
					t.Fatal("provider text reached the host in the error")
				}
				break
			}
			data++
			if err := writeFrame(writer, ack); err != nil {
				t.Fatal(err)
			}
		}
		if data == 0 || got["type"] != "error" || got["status"] != float64(503) || got["code"] != "upstream_stream_failed" || got["failure_class"] != "stream_missing_terminal" {
			t.Fatalf("host event after %d data frames: %v", data, got)
		}
		synctest.Wait()
		for len(h.events) > 0 {
			if e := <-h.events; e.Data["stream"] != nil {
				t.Fatalf("%s has a stream field", e.Message)
			}
		}
	})
}

// A refusal in a started stream keeps its own class, and a local emit failure
// keeps its own result without a provider failure observation.
func TestStartedStreamFailuresKeepTheirCause(t *testing.T) {
	created := `data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress","output":[]}}` + "\n\n"
	delta := `data: {"type":"response.output_text.delta","item_id":"msg_1","output_index":0,"content_index":0,"delta":"PRIVATE_RESPONSE"}` + "\n\n"
	tooLarge := &operationError{502, "response_too_large"}
	for _, tc := range []struct {
		name, body string
		emitErr    error
		status     int
		code       string
		class      string
	}{
		{"usage_limit", created + delta + `data: {"type":"response.failed","response":{"error":{"type":"usage_limit_reached","message":"PRIVATE_RESPONSE"}}}` + "\n\n", nil, 503, "upstream_stream_failed", "usage_limit_reached"},
		{"response_too_large", created + delta, tooLarge, 502, "response_too_large", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				h := captureObservations(t, false)
				upstream := memoryTransport{http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					w.Header().Set("Content-Type", "text/event-stream")
					fmt.Fprint(w, tc.body)
				})}
				u, _ := url.Parse("http://upstream.test")
				// The worker cancels a finished call, which stops the SDK's stream reader.
				callCtx, cancel := context.WithCancel(context.Background())
				defer cancel()
				ctx, _ := observeCall(context.WithValue(callCtx, "cliproxy.roundtripper", &rewriteTransport{url: u, handler: upstream}), command{ID: "started", Op: "/v1/responses"})
				emitted := 0
				err := execute(ctx, "/v1/responses", json.RawMessage(`{"model":"gpt-5.5","input":"PRIVATE_PROMPT","stream":true}`), Credential{Provider: "codex", Credentials: map[string]any{"access_token": "PRIVATE_TOKEN"}}, func([]byte) error {
					if emitted++; emitted > 1 && tc.emitErr != nil {
						return tc.emitErr
					}
					return nil
				})
				var oe *operationError
				if !errors.As(err, &oe) || oe.status != tc.status || oe.code != tc.code {
					t.Fatalf("unexpected result: %v", err)
				}
				var failure *subscriptionFailure
				if errors.As(err, &failure) != (tc.class != "") || failure != nil && failure.class != tc.class {
					t.Fatalf("unexpected failure class: %#v", err)
				}
				cancel()
				synctest.Wait()
				observed := false
				for len(h.events) > 0 {
					e := <-h.events
					encoded, _ := json.Marshal(e.Data)
					if strings.Contains(string(encoded), "PRIVATE_") {
						t.Fatal("private data escaped")
					}
					if e.Message == "subscription_sdk_failure" {
						observed = true
						if e.Data["failure_class"] != tc.class {
							t.Fatalf("wrong observation: %v", e.Data)
						}
					}
				}
				if observed != (tc.class != "") {
					t.Fatalf("SDK failure observed: %v", observed)
				}
			})
		})
	}
}

// The host stores the class with the failed call. The provider's text stays in
// the worker, and log records keep the GKE agent's stream field free.
func TestRefusalReachesHostWithClosedClass(t *testing.T) {
	for _, tc := range []struct{ name, body, class string }{
		{"model_not_found", `{"error":{"type":"invalid_request_error","code":"model_not_found","message":"The model gpt-5.5 does not exist or you do not have access to it. PRIVATE_DETAIL"}}`, "model_not_found"},
		{"cyber_policy", `{"error":{"type":"invalid_request","code":"cyber_policy","message":"PRIVATE_DETAIL"}}`, "cyber_policy"},
		{"unknown", `{"error":{"code":"PRIVATE_CODE","type":"PRIVATE_TYPE","message":"PRIVATE_DETAIL"}}`, "unclassified"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				h := captureObservations(t, false)
				upstream := memoryTransport{http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					w.Header().Set("Content-Type", "application/json")
					w.WriteHeader(http.StatusBadRequest)
					fmt.Fprint(w, tc.body)
				})}
				u, _ := url.Parse("http://upstream.test")
				rt := &rewriteTransport{url: u, handler: upstream}
				input, writer := io.Pipe()
				reader, output := io.Pipe()
				go func() {
					_ = run(context.Background(), input, output, func(ctx context.Context, op string, body json.RawMessage, c Credential, emit emitter) error {
						return execute(context.WithValue(ctx, "cliproxy.roundtripper", rt), op, body, c, emit)
					})
					_ = output.Close()
				}()
				defer func() { _ = writer.Close(); _ = reader.Close() }()
				cmd, _ := json.Marshal(map[string]any{"id": "refusal", "type": "call", "op": "/v1/responses",
					"body":       map[string]any{"model": "gpt-5.5", "input": "PRIVATE_PROMPT", "stream": true},
					"credential": map[string]any{"provider": "codex", "credentials": map[string]any{"access_token": "PRIVATE_TOKEN"}}})
				if err := writeFrame(writer, cmd); err != nil {
					t.Fatal(err)
				}
				frame, err := readFrame(reader)
				if err != nil {
					t.Fatal(err)
				}
				if strings.Contains(string(frame), "PRIVATE_") {
					t.Fatal("provider text reached the host")
				}
				var got map[string]any
				_ = json.Unmarshal(frame, &got)
				if got["type"] != "error" || got["status"] != float64(400) || got["code"] != "subscription_request_failed" || got["failure_class"] != tc.class {
					t.Fatalf("host event %v", got)
				}
				synctest.Wait()
				for len(h.events) > 0 {
					if e := <-h.events; e.Data["stream"] != nil {
						t.Fatalf("%s has a stream field", e.Message)
					}
				}
			})
		})
	}
}
