package accountproxy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"testing/synctest"

	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/usage"
)

// Salix keeps only the classes its SubscriptionLog lists and records any other
// as unclassified, so a class the worker adds must be added there too.
func TestHostKnowsEveryFailureClass(t *testing.T) {
	src, err := os.ReadFile("../apps/salix_agent/lib/salix_agent/subscription_log.ex")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`@failure_classes ~w\(([^)]*)\)`).FindSubmatch(src)
	if m == nil {
		t.Fatal("subscription_log.ex has no @failure_classes")
	}
	host := strings.Fields(string(m[1]))
	worker := append([]string{"stream_missing_terminal", "empty_incomplete_response", "stream_missing_message_stop", "unclassified"}, structuredFailureClasses...)
	slices.Sort(host)
	slices.Sort(worker)
	if !slices.Equal(host, worker) {
		t.Fatalf("salix_agent lists %v, the worker returns %v", host, worker)
	}
}

// A Claude stream that fails after output began keeps a closed class for the
// error the upstream reported, for the caller and the observation log. Its
// message never leaves the worker.
func TestClaudeStreamFailureKeepsClosedClass(t *testing.T) {
	// The Claude executor publishes usage, and the first publish starts the
	// SDK's usage manager, which never exits. Start it outside the bubbles.
	usage.StartDefault(context.Background())
	start := "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-sonnet-4-6\",\"content\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}\n\n" +
		"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" +
		"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"PRIVATE_RESPONSE\"}}\n\n"
	for _, tc := range []struct{ name, tail, class string }{
		{"overloaded", "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"PRIVATE_DETAIL\"}}\n\n", "overloaded_error"},
		{"api_error", "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"PRIVATE_DETAIL\"}}\n\n", "api_error"},
		{"missing_stop", "", "stream_missing_message_stop"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				h := captureObservations(t, false)
				upstream := memoryTransport{http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					w.Header().Set("Content-Type", "text/event-stream")
					fmt.Fprint(w, start+tc.tail)
				})}
				u, _ := url.Parse("http://upstream.test")
				rt := &rewriteTransport{url: u, handler: upstream}
				ctx, _ := observeCall(context.WithValue(context.Background(), "cliproxy.roundtripper", rt), command{ID: "claude-failed", Op: "/v1/messages"})
				c := Credential{Provider: "claude", Credentials: map[string]any{"access_token": "PRIVATE_TOKEN", "account_uuid": "11111111-1111-4111-8111-111111111111", "claude_device_ids": []string{strings.Repeat("a", 64)}}}
				wrote := false
				err := execute(ctx, "/v1/messages",
					json.RawMessage(`{"model":"claude-sonnet-4-6","max_tokens":64,"stream":true,"messages":[{"role":"user","content":"PRIVATE_PROMPT"}]}`), c,
					func([]byte) error { wrote = true; return nil })
				var failure *subscriptionFailure
				if !wrote || !errors.As(err, &failure) || failure.code != "upstream_stream_failed" || failure.class != tc.class {
					t.Fatalf("after output %v: %#v", wrote, err)
				}
				if strings.Contains(err.Error(), "PRIVATE_") {
					t.Fatal("provider text reached the caller in the error")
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
						if e.Data["failure_class"] != tc.class {
							t.Fatalf("wrong observation: %v", e.Data)
						}
					}
				}
				if !found {
					t.Fatal("missing SDK failure classification")
				}
			})
		})
	}
}

// The non-streaming Claude path reads the upstream stream whole and reports a
// stream without its message completion in its own words.
func TestClaudeBufferedStreamEndKeepsClosedClass(t *testing.T) {
	err := errors.New("claude executor: upstream stream response ended before message completion")
	if got := sdkFailureClass(err); got != "stream_missing_message_stop" {
		t.Fatalf("class %q", got)
	}
}
