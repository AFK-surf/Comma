package accountproxy

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
)

func resetCodexVersionStateForTest(t *testing.T, url string) chan struct{} {
	t.Helper()
	ch := make(chan struct{}, 4)

	codexVersionMu.Lock()
	oldURL := codexNPMRegistryURL
	oldCached := cachedCodexClientVersion
	oldCancel := codexUpdaterCancel
	oldHook := codexVersionRefreshed
	if oldCancel != nil {
		oldCancel()
		codexUpdaterCancel = nil
	}
	codexNPMRegistryURL = url
	cachedCodexClientVersion = codexDiscoveryClientVersion
	codexVersionRefreshed = ch
	codexVersionMu.Unlock()

	t.Cleanup(func() {
		codexVersionMu.Lock()
		if codexUpdaterCancel != nil {
			codexUpdaterCancel()
		}
		codexNPMRegistryURL = oldURL
		cachedCodexClientVersion = oldCached
		codexUpdaterCancel = nil
		codexVersionRefreshed = oldHook
		codexVersionMu.Unlock()
	})
	return ch
}

func waitCodexRefresh(t *testing.T, ch <-chan struct{}) {
	t.Helper()
	select {
	case <-ch:
	case <-t.Context().Done():
		t.Fatal("timed out waiting for Codex CLI version refresh")
	}
}

func TestStartCodexVersionUpdaterRefreshesAndFeedsDiscovery(t *testing.T) {
	t.Setenv("COMMA_CODEX_DISCOVERY_CLIENT_VERSION", "")
	var published atomic.Value
	published.Store("0.185.2")

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, `{"name":"@openai/codex","version":%q}`, published.Load().(string))
	}))
	defer srv.Close()

	refreshed := resetCodexVersionStateForTest(t, srv.URL)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	StartCodexVersionUpdater(ctx)
	waitCodexRefresh(t, refreshed)

	if got := CodexDiscoveryClientVersion(); got != "0.185.2" {
		t.Fatalf("CodexDiscoveryClientVersion() = %q, want 0.185.2", got)
	}

	_, err := queryModelsWithRequester(context.Background(), &auth.Auth{Provider: "codex"},
		func(_ context.Context, _ *auth.Auth, req *http.Request) (*http.Response, error) {
			if got := req.URL.Query().Get("client_version"); got != "0.185.2" {
				t.Errorf("query client_version = %q, want 0.185.2", got)
			}
			if got := req.UserAgent(); got != "codex_cli_rs/0.185.2" {
				t.Errorf("User-Agent = %q, want codex_cli_rs/0.185.2", got)
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"models":[]}`))}, nil
		})
	if err != nil {
		t.Fatal(err)
	}

	// Explicit env override still takes precedence over cached npm version.
	t.Setenv("COMMA_CODEX_DISCOVERY_CLIENT_VERSION", "0.200.0")
	if got := CodexDiscoveryClientVersion(); got != "0.200.0" {
		t.Fatalf("env override = %q, want 0.200.0", got)
	}
}

func TestCodexVersionUpdaterIsMonotonicAndRejectsBadResponses(t *testing.T) {
	t.Setenv("COMMA_CODEX_DISCOVERY_CLIENT_VERSION", "")

	var status atomic.Int32
	var body atomic.Value
	status.Store(200)
	body.Store(`{"version":"0.190.0"}`)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		code := int(status.Load())
		if code >= 300 && code < 400 {
			w.Header().Set("Location", "https://example.com/other")
		}
		w.WriteHeader(code)
		fmt.Fprint(w, body.Load().(string))
	}))
	defer srv.Close()

	_ = resetCodexVersionStateForTest(t, srv.URL)

	// Upgrade to 0.190.0 succeeds.
	refreshCodexClientVersion(context.Background())
	if got := CodexDiscoveryClientVersion(); got != "0.190.0" {
		t.Fatalf("after upgrade = %q, want 0.190.0", got)
	}

	// Older version (even above floor) must never downgrade cached version.
	body.Store(`{"version":"0.180.0"}`)
	refreshCodexClientVersion(context.Background())
	if got := CodexDiscoveryClientVersion(); got != "0.190.0" {
		t.Fatalf("after downgrade attempt = %q, want 0.190.0", got)
	}

	// Prerelease, malformed, non-200, redirect, and oversized responses are ignored.
	cases := []struct {
		code int
		resp string
	}{
		{200, `{"version":"0.199.0-alpha.1"}`},
		{200, `{"version":"0.100.0"}`},
		{200, `not-json`},
		{500, `{"version":"0.199.0"}`},
		{302, `{"version":"0.199.0"}`},
		{200, `{"version":"0.199.0","pad":"` + strings.Repeat("a", maxCodexVersionResponseBytes) + `"}`},
	}
	for _, tc := range cases {
		status.Store(int32(tc.code))
		body.Store(tc.resp)
		refreshCodexClientVersion(context.Background())
		if got := CodexDiscoveryClientVersion(); got != "0.190.0" {
			t.Fatalf("bad response (code=%d) mutated cached version to %q", tc.code, got)
		}
	}

	// Higher version still upgrades cleanly after errors.
	status.Store(200)
	body.Store(`{"version":"0.191.0"}`)
	refreshCodexClientVersion(context.Background())
	if got := CodexDiscoveryClientVersion(); got != "0.191.0" {
		t.Fatalf("after recovery upgrade = %q, want 0.191.0", got)
	}
}

func TestCodexSemverComparison(t *testing.T) {
	if !semverGreater("0.177.10", "0.177.4") {
		t.Fatal("expected 0.177.10 > 0.177.4")
	}
	if !semverGreater("0.178.0", "0.177.99") {
		t.Fatal("expected 0.178.0 > 0.177.99")
	}
	if !semverGreater("1.0.0", "0.999.999") {
		t.Fatal("expected 1.0.0 > 0.999.999")
	}
	if semverGreater("0.177.4", "0.177.4") {
		t.Fatal("equal versions must not be greater")
	}
	if _, ok := parseSemver("999999999999999999999999999999.0.0"); ok {
		t.Fatal("overflowing semver component must be rejected")
	}
}
