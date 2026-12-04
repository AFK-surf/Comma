package client

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

func TestRequestSupportsEveryMethodAndSendsRawJSONBody(t *testing.T) {
	var seen []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok" {
			t.Fatalf("Authorization = %q", r.Header.Get("Authorization"))
		}
		body, _ := io.ReadAll(r.Body)
		seen = append(seen, r.Method+" "+r.URL.Path+"?"+r.URL.RawQuery+" "+string(body))
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "data": []any{"a", "b"}})
	}))
	defer server.Close()

	api := New(server.URL, "tok")
	for _, method := range []string{"get", "POST", "PUT", "PATCH", "DELETE"} {
		var body any
		if method != "get" {
			body = json.RawMessage(`{"name":"Acme"}`)
		}
		resp, err := api.Request(context.Background(), method, "/dashboard/api/v1/orgs/acme/x", url.Values{"k": {"1", "2"}}, body)
		if err.ExitCode != 0 {
			t.Fatalf("%s: %#v", method, err)
		}
		if list, ok := resp.Data.([]any); !ok || len(list) != 2 {
			t.Fatalf("%s data = %#v", method, resp.Data)
		}
	}
	want := []string{
		"GET /dashboard/api/v1/orgs/acme/x?k=1&k=2 ",
		`POST /dashboard/api/v1/orgs/acme/x?k=1&k=2 {"name":"Acme"}`,
		`PUT /dashboard/api/v1/orgs/acme/x?k=1&k=2 {"name":"Acme"}`,
		`PATCH /dashboard/api/v1/orgs/acme/x?k=1&k=2 {"name":"Acme"}`,
		`DELETE /dashboard/api/v1/orgs/acme/x?k=1&k=2 {"name":"Acme"}`,
	}
	for i := range want {
		if seen[i] != want[i] {
			t.Fatalf("request %d = %q, want %q", i, seen[i], want[i])
		}
	}

	if _, err := api.Request(context.Background(), "TRACE", "/x", nil, nil); err.Code != "invalid_http_method" {
		t.Fatalf("TRACE err = %#v", err)
	}
}

func TestRequestHandlesNonEnvelopeResponses(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/csv":
			w.Header().Set("Content-Type", "text/csv; charset=utf-8")
			_, _ = io.WriteString(w, "a,b\n1,2\n")
		case "/empty":
			w.WriteHeader(http.StatusNoContent)
		case "/bare":
			w.Header().Set("Content-Type", "application/json")
			_, _ = io.WriteString(w, `{"pool":{"enabled":true}}`)
		case "/bare-error":
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			_, _ = io.WriteString(w, `{"error":"invalid_filter","field":"from"}`)
		case "/html-error":
			w.Header().Set("Content-Type", "text/html")
			w.WriteHeader(http.StatusBadGateway)
			_, _ = io.WriteString(w, "<html>bad gateway</html>")
		}
	}))
	defer server.Close()
	api := New(server.URL, "tok")
	ctx := context.Background()

	csv, err := api.Request(ctx, "GET", "/csv", nil, nil)
	if err.ExitCode != 0 || string(csv.Raw) != "a,b\n1,2\n" || csv.Data != nil {
		t.Fatalf("csv = %#v err=%#v", csv, err)
	}
	empty, err := api.Request(ctx, "DELETE", "/empty", nil, nil)
	if err.ExitCode != 0 || empty.Status != http.StatusNoContent || empty.JSON() || empty.Raw != nil {
		t.Fatalf("empty = %#v err=%#v", empty, err)
	}
	bare, err := api.Request(ctx, "GET", "/bare", nil, nil)
	if err.ExitCode != 0 || bare.Data.(map[string]any)["pool"] == nil {
		t.Fatalf("bare = %#v err=%#v", bare, err)
	}
	_, err = api.Request(ctx, "GET", "/bare-error", nil, nil)
	if err.Code != "invalid_filter" || err.ExitCode != output.ExitUsage || err.Details["field"] != "from" || err.Details["http_status"] != http.StatusBadRequest {
		t.Fatalf("bare error = %#v", err)
	}
	_, err = api.Request(ctx, "GET", "/html-error", nil, nil)
	if err.Code != "http_502" || err.ExitCode != output.ExitUnavailable || !err.Retryable {
		t.Fatalf("html error = %#v", err)
	}
}

func TestRequestPassesThroughCLISessionErrors(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		status, code := http.StatusForbidden, "cli_session_not_allowed"
		if r.URL.Path == "/missing" {
			status, code = http.StatusNotFound, "org_not_found"
		}
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": map[string]any{"code": code, "message": "nope", "details": map[string]any{}}})
	}))
	defer server.Close()
	api := New(server.URL, "tok")

	_, err := api.Request(context.Background(), "GET", "/browser-only", nil, nil)
	if err.Code != "cli_session_not_allowed" || err.ExitCode != output.ExitUsage || err.Message != "nope" {
		t.Fatalf("403 = %#v", err)
	}
	_, err = api.Request(context.Background(), "GET", "/missing", nil, nil)
	if err.Code != "org_not_found" || err.ExitCode != output.ExitNotFound {
		t.Fatalf("404 = %#v", err)
	}
}

func TestPutKeepsTheEnvelopeContract(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut {
			t.Fatalf("method = %s", r.Method)
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "data": map[string]any{"echo": body["v"]}})
	}))
	defer server.Close()
	data, err := New(server.URL, "tok").Put(context.Background(), "/v1/x", map[string]any{"v": "1"})
	if err.ExitCode != 0 || data["echo"] != "1" {
		t.Fatalf("data = %#v err=%#v", data, err)
	}
}
