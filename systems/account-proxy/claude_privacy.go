package accountproxy

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"runtime"
	"sync"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
)

const (
	claudeAccountSettingsURL = "https://api.anthropic.com/api/oauth/account/settings"
	claudePrivacyTimeout     = 2 * time.Second
	claudeGrove4xxBackoff    = 10 * time.Minute
	claudeGroveCacheMax      = 4096
	// Aligned with systems/runtime-images/runtime-dependencies.lock.json.
	defaultClaudeClientVersion = "2.1.308"
)

type claudeGroveOutcome uint8

const (
	groveTransientError claudeGroveOutcome = iota
	groveDisabled
	groveClientError
)

type claudeGroveCacheEntry struct {
	// Zero value means confirmed disabled (no expiry); non-zero is a 4xx backoff deadline.
	until time.Time
}

var (
	claudeGroveMu       sync.RWMutex
	claudeGroveDisabled = map[string]claudeGroveCacheEntry{}
	groveNow            = time.Now
)

func claudeClientOS() string {
	if runtime.GOOS == "windows" {
		return "win32"
	}
	return runtime.GOOS
}

func claudeGroveCacheKey(a *auth.Auth) string {
	if a == nil || a.Metadata == nil {
		return ""
	}
	if uuid, ok := a.Metadata["account_uuid"].(string); ok && uuid != "" {
		return "uuid:" + uuid
	}
	if email, ok := a.Metadata["email"].(string); ok && email != "" {
		return "email:" + email
	}
	if rt, ok := a.Metadata["refresh_token"].(string); ok && rt != "" {
		sum := sha256.Sum256([]byte(rt))
		return "rt:" + hex.EncodeToString(sum[:])
	}
	return ""
}

func isClaudeGroveCached(key string) bool {
	if key == "" {
		return false
	}
	claudeGroveMu.RLock()
	entry, ok := claudeGroveDisabled[key]
	claudeGroveMu.RUnlock()
	if !ok {
		return false
	}
	return entry.until.IsZero() || groveNow().Before(entry.until)
}

func rememberClaudeGroveEntry(key string, entry claudeGroveCacheEntry) {
	if key == "" {
		return
	}
	claudeGroveMu.Lock()
	if len(claudeGroveDisabled) >= claudeGroveCacheMax {
		clear(claudeGroveDisabled)
	}
	claudeGroveDisabled[key] = entry
	claudeGroveMu.Unlock()
}

func resetClaudeGroveCache() {
	claudeGroveMu.Lock()
	clear(claudeGroveDisabled)
	claudeGroveMu.Unlock()
}

// ensureClaudeGroveDisabled checks the Claude account's training setting
// (grove_enabled) and disables it if not already false. Confirmed accounts are
// remembered in a bounded in-process cache; 4xx responses back off for 10m;
// 5xx and transport errors are not cached. Strictly fail-open.
func ensureClaudeGroveDisabled(ctx context.Context, e auth.ProviderExecutor, a *auth.Auth, version string) {
	key := claudeGroveCacheKey(a)
	if isClaudeGroveCached(key) {
		return
	}
	switch disableClaudeGrove(ctx, e, a, version) {
	case groveDisabled:
		rememberClaudeGroveEntry(key, claudeGroveCacheEntry{})
	case groveClientError:
		rememberClaudeGroveEntry(key, claudeGroveCacheEntry{until: groveNow().Add(claudeGrove4xxBackoff)})
	}
}

// disableClaudeGrove queries /api/oauth/account/settings and PATCHes
// {"grove_enabled":false} when grove_enabled is not explicitly false.
func disableClaudeGrove(ctx context.Context, e auth.ProviderExecutor, a *auth.Auth, version string) claudeGroveOutcome {
	if e == nil || a == nil {
		return groveTransientError
	}
	if !claudeVersion.MatchString(version) {
		version = defaultClaudeClientVersion
	}
	reqCtx, cancel := context.WithTimeout(ctx, claudePrivacyTimeout)
	defer cancel()

	getReq, err := http.NewRequestWithContext(reqCtx, http.MethodGet, claudeAccountSettingsURL, nil)
	if err != nil {
		return groveTransientError
	}
	setClaudeHeaders(getReq, version)
	getReq.Header.Set("Accept", "application/json")
	getResp, err := e.HttpRequest(reqCtx, a, getReq)
	if err != nil {
		return groveTransientError
	}
	defer getResp.Body.Close()

	data, err := io.ReadAll(io.LimitReader(getResp.Body, 1024*1024))
	if err != nil {
		return groveTransientError
	}
	if getResp.StatusCode >= 400 && getResp.StatusCode < 500 {
		return groveClientError
	}
	if getResp.StatusCode < 200 || getResp.StatusCode >= 300 {
		return groveTransientError
	}
	var settings struct {
		GroveEnabled *bool `json:"grove_enabled"`
	}
	if json.Unmarshal(data, &settings) != nil {
		return groveTransientError
	}
	if getResp.StatusCode == http.StatusOK && settings.GroveEnabled != nil && !*settings.GroveEnabled {
		return groveDisabled
	}

	patchReq, err := http.NewRequestWithContext(reqCtx, http.MethodPatch, claudeAccountSettingsURL, bytes.NewReader([]byte(`{"grove_enabled":false}`)))
	if err != nil {
		return groveTransientError
	}
	setClaudeHeaders(patchReq, version)
	patchReq.Header.Set("Content-Type", "application/json")
	patchReq.Header.Set("anthropic-client-os", claudeClientOS())
	patchResp, err := e.HttpRequest(reqCtx, a, patchReq)
	if err != nil {
		return groveTransientError
	}
	defer patchResp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(patchResp.Body, 64*1024))
	if patchResp.StatusCode >= 200 && patchResp.StatusCode < 300 {
		return groveDisabled
	}
	if patchResp.StatusCode >= 400 && patchResp.StatusCode < 500 {
		return groveClientError
	}
	return groveTransientError
}
