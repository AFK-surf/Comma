package accountproxy

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
)

func TestClaudeGroveDisabledOnQuotaAndCached(t *testing.T) {
	t.Run("GET true patches 202 and caches", func(t *testing.T) {
		resetClaudeGroveCache()
		t.Cleanup(resetClaudeGroveCache)

		var settingsCalls []string
		var patchBody string
		var patchOS string
		var patchContentType string
		call, _ := fixture(t, "claude", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/api/oauth/usage":
				fmt.Fprint(w, `{"seven_day":{"utilization":10}}`)
			case "/api/oauth/profile":
				fmt.Fprint(w, `{"organization":{"organization_type":"claude_max","rate_limit_tier":"default_claude_max_20x"}}`)
			case "/api/oauth/account/settings":
				settingsCalls = append(settingsCalls, r.Method)
				if r.Header.Get("anthropic-beta") != "oauth-2025-04-20" {
					t.Errorf("missing anthropic-beta header: %v", r.Header)
				}
				if r.Header.Get("User-Agent") != "claude-cli/2.1.308 (external, cli)" {
					t.Errorf("unexpected User-Agent: %q", r.Header.Get("User-Agent"))
				}
				if r.Method == http.MethodGet {
					fmt.Fprint(w, `{"grove_enabled":true}`)
					return
				}
				if r.Method == http.MethodPatch {
					data, _ := io.ReadAll(r.Body)
					patchBody = string(data)
					patchOS = r.Header.Get("anthropic-client-os")
					patchContentType = r.Header.Get("Content-Type")
					w.WriteHeader(http.StatusAccepted)
					return
				}
				t.Errorf("unexpected method %s", r.Method)
			}
		}))

		reqBody := `{"provider":"claude","client_version":"2.1.308","credentials":{"access_token":"fake","account_uuid":"acct-true-1"}}`
		got := call("/quota", reqBody)
		if got.Code != 200 || !strings.Contains(got.Body.String(), `"seven_day"`) {
			t.Fatalf("first quota failed: %d %s", got.Code, got.Body)
		}
		if len(settingsCalls) != 2 || settingsCalls[0] != "GET" || settingsCalls[1] != "PATCH" {
			t.Fatalf("expected GET then PATCH, got %v", settingsCalls)
		}
		if patchBody != `{"grove_enabled":false}` {
			t.Fatalf("unexpected patch body: %q", patchBody)
		}
		if patchOS != claudeClientOS() {
			t.Fatalf("unexpected anthropic-client-os: %q, want %q", patchOS, claudeClientOS())
		}
		if patchContentType != "application/json" {
			t.Fatalf("unexpected Content-Type: %q", patchContentType)
		}

		// Second call with the same account_uuid hits cache and makes no settings requests.
		got2 := call("/quota", reqBody)
		if got2.Code != 200 {
			t.Fatalf("second quota failed: %d %s", got2.Code, got2.Body)
		}
		if len(settingsCalls) != 2 {
			t.Fatalf("expected cache hit with no extra settings calls, got %v", settingsCalls)
		}
	})

	t.Run("GET null patches 202 and caches", func(t *testing.T) {
		resetClaudeGroveCache()
		t.Cleanup(resetClaudeGroveCache)

		var settingsCalls []string
		call, _ := fixture(t, "claude", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/api/oauth/usage":
				fmt.Fprint(w, `{"seven_day":{"utilization":5}}`)
			case "/api/oauth/profile":
				fmt.Fprint(w, `{"organization":{"organization_type":"claude_pro","rate_limit_tier":"default_claude_pro"}}`)
			case "/api/oauth/account/settings":
				settingsCalls = append(settingsCalls, r.Method)
				if r.Method == http.MethodGet {
					fmt.Fprint(w, `{"grove_enabled":null}`)
					return
				}
				if r.Method == http.MethodPatch {
					w.WriteHeader(http.StatusAccepted)
					return
				}
			}
		}))

		reqBody := `{"provider":"claude","client_version":"2.1.308","credentials":{"access_token":"fake","email":"lin@example.com"}}`
		if got := call("/quota", reqBody); got.Code != 200 {
			t.Fatalf("quota failed: %d %s", got.Code, got.Body)
		}
		if len(settingsCalls) != 2 || settingsCalls[0] != "GET" || settingsCalls[1] != "PATCH" {
			t.Fatalf("expected GET then PATCH, got %v", settingsCalls)
		}
		if got := call("/quota", reqBody); got.Code != 200 {
			t.Fatalf("second quota failed: %d %s", got.Code, got.Body)
		}
		if len(settingsCalls) != 2 {
			t.Fatalf("expected cache hit, got %v", settingsCalls)
		}
	})

	t.Run("GET false skips PATCH and caches", func(t *testing.T) {
		resetClaudeGroveCache()
		t.Cleanup(resetClaudeGroveCache)

		var settingsCalls []string
		call, _ := fixture(t, "claude", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/api/oauth/usage":
				fmt.Fprint(w, `{"seven_day":{"utilization":1}}`)
			case "/api/oauth/profile":
				fmt.Fprint(w, `{"organization":{"organization_type":"claude_max","rate_limit_tier":"default_claude_max_5x"}}`)
			case "/api/oauth/account/settings":
				settingsCalls = append(settingsCalls, r.Method)
				if r.Method == http.MethodGet {
					fmt.Fprint(w, `{"grove_enabled":false}`)
					return
				}
				t.Errorf("unexpected %s on settings when already false", r.Method)
			}
		}))

		reqBody := `{"provider":"claude","client_version":"2.1.308","credentials":{"access_token":"fake","refresh_token":"rt-false-1"}}`
		if got := call("/quota", reqBody); got.Code != 200 {
			t.Fatalf("quota failed: %d %s", got.Code, got.Body)
		}
		if len(settingsCalls) != 1 || settingsCalls[0] != "GET" {
			t.Fatalf("expected single GET, got %v", settingsCalls)
		}
		if got := call("/quota", reqBody); got.Code != 200 {
			t.Fatalf("second quota failed: %d %s", got.Code, got.Body)
		}
		if len(settingsCalls) != 1 {
			t.Fatalf("expected cache hit, got %v", settingsCalls)
		}
	})

	t.Run("GET or PATCH 403/500 fails open without breaking quota; 4xx backs off while 5xx retries", func(t *testing.T) {
		for _, tc := range []struct {
			name        string
			getStatus   int
			patchStatus int
			wantBackoff bool
		}{
			{"GET 403", http.StatusForbidden, 0, true},
			{"GET 500", http.StatusInternalServerError, 0, false},
			{"PATCH 403", http.StatusOK, http.StatusForbidden, true},
			{"PATCH 500", http.StatusOK, http.StatusInternalServerError, false},
		} {
			t.Run(tc.name, func(t *testing.T) {
				resetClaudeGroveCache()
				t.Cleanup(resetClaudeGroveCache)

				var settingsCalls int
				call, _ := fixture(t, "claude", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					switch r.URL.Path {
					case "/api/oauth/usage":
						fmt.Fprint(w, `{"seven_day":{"utilization":25}}`)
					case "/api/oauth/profile":
						fmt.Fprint(w, `{"organization":{"organization_type":"claude_max","rate_limit_tier":"default_claude_max_20x"}}`)
					case "/api/oauth/account/settings":
						settingsCalls++
						if r.Method == http.MethodGet {
							w.WriteHeader(tc.getStatus)
							if tc.getStatus == http.StatusOK {
								fmt.Fprint(w, `{"grove_enabled":true}`)
							}
							return
						}
						if r.Method == http.MethodPatch {
							w.WriteHeader(tc.patchStatus)
							return
						}
					}
				}))

				reqBody := `{"provider":"claude","client_version":"2.1.308","credentials":{"access_token":"fake","account_uuid":"acct-fail-open"}}`
				got := call("/quota", reqBody)
				var answer struct {
					Body map[string]json.RawMessage `json:"body"`
				}
				if got.Code != 200 || json.Unmarshal(got.Body.Bytes(), &answer) != nil || answer.Body["seven_day"] == nil || answer.Body["plan"] == nil {
					t.Fatalf("quota must succeed on settings error: %d %s", got.Code, got.Body)
				}
				firstCalls := settingsCalls
				if firstCalls == 0 {
					t.Fatal("expected settings endpoint to be called")
				}
				if isClaudeGroveCached("uuid:acct-fail-open") != tc.wantBackoff {
					t.Fatalf("cached=%v, want %v", isClaudeGroveCached("uuid:acct-fail-open"), tc.wantBackoff)
				}

				// Second immediate call: 4xx stays backed off, 5xx retries.
				if got2 := call("/quota", reqBody); got2.Code != 200 {
					t.Fatalf("second quota failed: %d %s", got2.Code, got2.Body)
				}
				if tc.wantBackoff && settingsCalls != firstCalls {
					t.Fatalf("expected 4xx backoff to skip repeat settings calls: before=%d after=%d", firstCalls, settingsCalls)
				}
				if !tc.wantBackoff && settingsCalls <= firstCalls {
					t.Fatalf("expected 5xx to retry settings call: before=%d after=%d", firstCalls, settingsCalls)
				}
			})
		}
	})

	t.Run("expired 4xx backoff retries", func(t *testing.T) {
		resetClaudeGroveCache()
		t.Cleanup(resetClaudeGroveCache)

		origNow := groveNow
		t.Cleanup(func() { groveNow = origNow })
		now := time.Date(2026, 12, 14, 0, 0, 0, 0, time.UTC)
		groveNow = func() time.Time { return now }

		rememberClaudeGroveEntry("uuid:acct-expired-backoff", claudeGroveCacheEntry{until: now.Add(claudeGrove4xxBackoff)})
		if !isClaudeGroveCached("uuid:acct-expired-backoff") {
			t.Fatal("active backoff entry must count as cached")
		}
		now = now.Add(claudeGrove4xxBackoff + time.Second)
		if isClaudeGroveCached("uuid:acct-expired-backoff") {
			t.Fatal("expired backoff entry must not count as cached")
		}
	})
}

func TestDefaultClaudeClientVersionHeaderOnExchangePath(t *testing.T) {
	resetClaudeGroveCache()
	t.Cleanup(resetClaudeGroveCache)

	if !claudeVersion.MatchString(defaultClaudeClientVersion) {
		t.Fatalf("defaultClaudeClientVersion %q does not match claudeVersion", defaultClaudeClientVersion)
	}
	var userAgents []string
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		userAgents = append(userAgents, r.Header.Get("User-Agent"))
		if r.Method == http.MethodGet {
			fmt.Fprint(w, `{"grove_enabled":true}`)
			return
		}
		if r.Method == http.MethodPatch {
			w.WriteHeader(http.StatusAccepted)
			return
		}
		t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
	}))
	defer up.Close()
	u, _ := url.Parse(up.URL)
	rt := &rewriteTransport{url: u, handler: http.DefaultTransport}
	ctx := context.WithValue(context.Background(), "cliproxy.roundtripper", rt)

	e, err := newExecutor("claude")
	if err != nil {
		t.Fatal(err)
	}
	a := newAuth("claude", map[string]any{"access_token": "fake", "account_uuid": "acct-exchange-ua"})
	// Empty version falls back to defaultClaudeClientVersion so User-Agent is always sent.
	ensureClaudeGroveDisabled(ctx, e, a, "")

	wantUA := "claude-cli/" + defaultClaudeClientVersion + " (external, cli)"
	if len(userAgents) != 2 || userAgents[0] != wantUA || userAgents[1] != wantUA {
		t.Fatalf("unexpected User-Agent headers on empty version fallback: %v (want %q x2)", userAgents, wantUA)
	}
}

func TestClaudeGroveCacheKeyPriority(t *testing.T) {
	if got := claudeGroveCacheKey(nil); got != "" {
		t.Fatalf("nil auth: %q", got)
	}
	if got := claudeGroveCacheKey(&auth.Auth{Metadata: map[string]any{"account_uuid": "u1", "email": "lin@example.com", "refresh_token": "r1"}}); got != "uuid:u1" {
		t.Fatalf("expected uuid priority, got %q", got)
	}
	if got := claudeGroveCacheKey(&auth.Auth{Metadata: map[string]any{"email": "lin@example.com", "refresh_token": "r1"}}); got != "email:lin@example.com" {
		t.Fatalf("expected email priority, got %q", got)
	}
	if got := claudeGroveCacheKey(&auth.Auth{Metadata: map[string]any{"refresh_token": "r1"}}); !strings.HasPrefix(got, "rt:") || len(got) != 3+64 {
		t.Fatalf("expected sha256 refresh_token key, got %q", got)
	}
	if got := claudeGroveCacheKey(&auth.Auth{Metadata: map[string]any{"access_token": "tok"}}); got != "" {
		t.Fatalf("expected empty key without stable id, got %q", got)
	}
}
