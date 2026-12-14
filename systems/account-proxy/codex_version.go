package accountproxy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	log "github.com/sirupsen/logrus"
)

const (
	// The provider selects the Codex catalog by client version; older versions
	// omit newer models. Inference keeps the SDK executor's own User-Agent.
	// This compiled-in version serves as both the fallback and minimum floor.
	codexDiscoveryClientVersion = "0.177.4"
	// Periodic npm check: one process-wide request per interval (O(1) per pod,
	// independent of tenant/profile count), matching Grok's CLI version refresh.
	codexVersionRefreshInterval  = 3 * time.Hour
	codexVersionFetchTimeout     = 10 * time.Second
	maxCodexVersionResponseBytes = 1 << 20
)

var (
	codexDiscoveryVersionPattern = regexp.MustCompile(`^\d+\.\d+\.\d+$`)

	codexVersionMu           sync.RWMutex
	codexNPMRegistryURL      = "https://registry.npmjs.org/@openai/codex/latest"
	cachedCodexClientVersion = codexDiscoveryClientVersion
	codexUpdaterCancel       context.CancelFunc
	codexVersionRefreshed    chan struct{}
)

// CodexDiscoveryClientVersion returns the Codex CLI version sent to OpenAI's
// model discovery endpoint. An explicit COMMA_CODEX_DISCOVERY_CLIENT_VERSION
// override takes precedence; otherwise it returns the highest valid version
// discovered from npm (at least the compiled-in floor).
func CodexDiscoveryClientVersion() string {
	version := os.Getenv("COMMA_CODEX_DISCOVERY_CLIENT_VERSION")
	if codexDiscoveryVersionPattern.MatchString(version) {
		return version
	}
	codexVersionMu.RLock()
	defer codexVersionMu.RUnlock()
	return cachedCodexClientVersion
}

// StartCodexVersionUpdater starts a background goroutine that periodically
// checks npm for the latest @openai/codex release so model discovery does not
// fall behind OpenAI's client_version gates when new models launch.
func StartCodexVersionUpdater(ctx context.Context) {
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancel := context.WithCancel(ctx)

	codexVersionMu.Lock()
	if codexUpdaterCancel != nil {
		codexUpdaterCancel()
	}
	codexUpdaterCancel = cancel
	codexVersionMu.Unlock()

	go runCodexVersionUpdater(runCtx)
}

func runCodexVersionUpdater(ctx context.Context) {
	refreshCodexClientVersion(ctx)

	ticker := time.NewTicker(codexVersionRefreshInterval)
	defer ticker.Stop()

	log.Infof("periodic Codex CLI discovery version refresh started (interval=%s)", codexVersionRefreshInterval)

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			refreshCodexClientVersion(ctx)
		}
	}
}

func refreshCodexClientVersion(ctx context.Context) {
	defer notifyCodexVersionRefreshed()

	version, err := fetchCodexNPMLatestVersion(ctx, nil)
	if err != nil {
		log.WithError(err).Warn("failed to fetch latest Codex CLI version from npm, keeping cached version")
		return
	}

	codexVersionMu.Lock()
	changed := semverGreater(version, cachedCodexClientVersion)
	if changed {
		cachedCodexClientVersion = version
	}
	codexVersionMu.Unlock()

	if changed {
		log.WithField("version", version).Info("updated Codex CLI discovery client version from npm")
	}
}

func fetchCodexNPMLatestVersion(ctx context.Context, client *http.Client) (string, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	fetchCtx, cancel := context.WithTimeout(ctx, codexVersionFetchTimeout)
	defer cancel()

	codexVersionMu.RLock()
	registryURL := codexNPMRegistryURL
	codexVersionMu.RUnlock()

	req, err := http.NewRequestWithContext(fetchCtx, http.MethodGet, registryURL, nil)
	if err != nil {
		return "", fmt.Errorf("create npm registry request: %w", err)
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "salix-account-proxy")

	if client == nil {
		client = &http.Client{
			Timeout: codexVersionFetchTimeout,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		}
	}

	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("npm registry request failed: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("npm registry returned HTTP %d", resp.StatusCode)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxCodexVersionResponseBytes+1))
	if err != nil {
		return "", fmt.Errorf("read npm registry response: %w", err)
	}
	if len(body) > maxCodexVersionResponseBytes {
		return "", errors.New("npm registry response exceeded size limit")
	}

	var payload struct {
		Version string `json:"version"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		return "", fmt.Errorf("decode npm registry response: %w", err)
	}
	version := strings.TrimSpace(payload.Version)
	if _, ok := parseSemver(version); !ok {
		return "", fmt.Errorf("npm registry returned invalid Codex CLI version %s", strconv.Quote(version))
	}
	if !semverAtLeast(version, codexDiscoveryClientVersion) {
		return "", fmt.Errorf("npm registry returned Codex CLI version %s below floor %s", version, codexDiscoveryClientVersion)
	}
	return version, nil
}

func parseSemver(s string) ([3]int, bool) {
	if !codexDiscoveryVersionPattern.MatchString(s) {
		return [3]int{}, false
	}
	parts := strings.Split(s, ".")
	var out [3]int
	for i := 0; i < 3; i++ {
		n, err := strconv.Atoi(parts[i])
		if err != nil || n < 0 {
			return [3]int{}, false
		}
		out[i] = n
	}
	return out, true
}

func semverGreater(a, b string) bool {
	av, aok := parseSemver(a)
	bv, bok := parseSemver(b)
	if !aok || !bok {
		return false
	}
	for i := 0; i < 3; i++ {
		if av[i] != bv[i] {
			return av[i] > bv[i]
		}
	}
	return false
}

func semverAtLeast(a, b string) bool {
	av, aok := parseSemver(a)
	bv, bok := parseSemver(b)
	if !aok || !bok {
		return false
	}
	for i := 0; i < 3; i++ {
		if av[i] != bv[i] {
			return av[i] > bv[i]
		}
	}
	return true
}

func notifyCodexVersionRefreshed() {
	codexVersionMu.RLock()
	ch := codexVersionRefreshed
	codexVersionMu.RUnlock()
	if ch == nil {
		return
	}
	select {
	case ch <- struct{}{}:
	default:
	}
}
