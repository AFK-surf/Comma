package accountproxy

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/config"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/oauth"
)

type Credential struct {
	ForceRefresh bool           `json:"force_refresh,omitempty"`
	Provider     string         `json:"provider"`
	Credentials  map[string]any `json:"credentials"`
	// The Claude Code version Salix runs. Claude's usage endpoint lists the
	// limit resets only to Claude Code of a version that has them.
	ClientVersion string `json:"client_version,omitempty"`
}

var errQuotaUnauthorized = errors.New("quota unauthorized")

type operationError struct {
	status int
	code   string
}

func (e *operationError) Error() string { return e.code }

// subscriptionFailure is a provider refusal before any output, or a stream
// that failed after output began. class is a closed sdkFailureClass value.
// The provider's text never leaves the worker.
type subscriptionFailure struct {
	operationError
	class string
}

func (e *subscriptionFailure) Unwrap() error { return &e.operationError }

type emitter func([]byte) error

func emitJSON(emit emitter, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return emit(data)
}
func execute(ctx context.Context, op string, body json.RawMessage, credential Credential, emit emitter) error {
	switch op {
	case "/subscription/seal":
		return sealSubscription(body, emit)
	case "/v1/responses", "/v1/responses/compact", "/v1/messages", "/v1/chat/completions", "/v1/images/generations", "/v1/images/edits":
		return inference(ctx, credential, op, body, emit)
	case "/oauth/device/begin":
		var in struct {
			Provider string `json:"provider"`
		}
		if len(body) > 0 && json.Unmarshal(body, &in) != nil {
			return &operationError{400, "invalid_request"}
		}
		attempt, err := beginDevice(ctx, in.Provider)
		if err != nil {
			return err
		}
		return emitJSON(emit, attempt)
	case "/oauth/device/poll":
		var in deviceAttempt
		if json.Unmarshal(body, &in) != nil || in.DeviceAuthID == "" || in.UserCode == "" {
			return &operationError{400, "invalid_request"}
		}
		result, err := pollDevice(ctx, in)
		if err != nil {
			return err
		}
		return emitJSON(emit, result)
	case "/oauth/begin":
		var in struct {
			Provider string `json:"provider"`
			State    string `json:"state"`
		}
		if json.Unmarshal(body, &in) != nil {
			return &operationError{400, "invalid_request"}
		}
		if !slices.Contains(callbackProviders, in.Provider) {
			return &operationError{400, "invalid_provider"}
		}
		a, err := oauth.Begin(&config.Config{}, executorIDs[in.Provider], in.State)
		if err != nil {
			return &operationError{400, "invalid_provider"}
		}
		// The host stores this attempt and later saves its credentials under the Salix provider ID.
		a.Provider = in.Provider
		return emitJSON(emit, a)
	case "/oauth/exchange":
		var in struct {
			Attempt oauth.Attempt `json:"attempt"`
			Code    string        `json:"code"`
		}
		if json.Unmarshal(body, &in) != nil || !slices.Contains(callbackProviders, in.Attempt.Provider) {
			return &operationError{400, "invalid_request"}
		}
		provider := in.Attempt.Provider
		in.Attempt.Provider = executorIDs[provider]
		metadata, err := oauth.Exchange(ctx, &config.Config{}, in.Attempt, in.Code)
		if err != nil {
			return &operationError{502, "exchange_failed"}
		}
		if provider == "claude" {
			if e, err := newExecutor("claude"); err == nil {
				ensureClaudeGroveDisabled(ctx, e, newAuth("claude", metadata), defaultClaudeClientVersion)
			}
		}
		return emitJSON(emit, map[string]any{"credentials": metadata, "email": accountEmail(metadata)})
	case "/normalize", "/prepare", "/quota", "/models", "/quota/reset":
		var c Credential
		if json.Unmarshal(body, &c) != nil {
			return &operationError{400, "invalid_request"}
		}
		metadata, err := cleanCredentials(c.Provider, c.Credentials)
		if err != nil {
			return &operationError{400, "invalid_credential"}
		}
		a := newAuth(c.Provider, metadata)
		e, err := newExecutor(c.Provider)
		if err != nil {
			return &operationError{400, "invalid_provider"}
		}
		switch op {
		case "/prepare":
			if c.ForceRefresh || needsRefresh(a, refreshLead) {
				a, err = e.Refresh(ctx, a)
			}
			if err == nil && a != nil {
				if p, ok := e.(auth.RequestAuthPreparer); ok && p.ShouldPrepareRequestAuth(a) {
					a, err = p.PrepareRequestAuth(ctx, a)
				}
			}
			if err != nil || a == nil {
				if refreshAuthenticationRejected(err) {
					return &operationError{401, "authorization_unavailable"}
				}
				return &operationError{502, "prepare_failed"}
			}
		case "/models":
			models, err := queryModels(ctx, e, a)
			if err != nil {
				return &operationError{502, "models_unavailable"}
			}
			return emitJSON(emit, models)
		case "/quota/reset":
			var input struct {
				RequestID string `json:"redeem_request_id"`
				Kind      string `json:"kind"`
			}
			if json.Unmarshal(body, &input) != nil || !resetRequestID.MatchString(input.RequestID) {
				return &operationError{400, "invalid_request"}
			}
			var result resetResult
			switch {
			case c.Provider == "codex":
				result, err = consumeReset(ctx, e, a, input.RequestID)
			case c.Provider == "claude" && claudeVersion.MatchString(c.ClientVersion) && (input.Kind == "" || slices.Contains(claudeResetKinds, input.Kind)):
				result, err = claudeReset(ctx, e, a, c.ClientVersion, input.RequestID, input.Kind)
			default:
				return &operationError{400, "invalid_provider"}
			}
			if err != nil {
				return &operationError{502, "reset_unavailable"}
			}
			return emitJSON(emit, result)
		case "/quota":
			b, err := queryQuota(ctx, c, e, a)
			if err != nil {
				if errors.Is(err, errQuotaUnauthorized) {
					return &operationError{401, "authorization_unavailable"}
				}
				return &operationError{502, "quota_unavailable"}
			}
			return emitJSON(emit, map[string]json.RawMessage{"body": b})
		}
		if op == "/normalize" && c.Provider == "github-copilot" {
			// An imported Copilot credential gets the same identity as a
			// sign-in, so a later sign-in or import finds the same account.
			github, _ := a.Metadata["refresh_token"].(string)
			identity, err := copilotIdentity(ctx, github)
			if err != nil {
				return &operationError{400, "invalid_credential"}
			}
			a.Metadata["email"] = identity
		}
		return emitJSON(emit, map[string]any{"credentials": a.Metadata, "email": accountEmail(a.Metadata)})
	default:
		return &operationError{404, "not_found"}
	}
}
func needsRefresh(a *auth.Auth, lead time.Duration) bool {
	token, _ := a.Metadata["refresh_token"].(string)
	raw, _ := a.Metadata["expired"].(string)
	expiry, err := time.Parse(time.RFC3339, raw)
	return token != "" && (err != nil || time.Until(expiry) < lead)
}

// The provider's answer as it gave it: Salix reads it with the Profiles' logic
// (systems/profiles quota.rs), as a station reads its own.
func queryQuota(ctx context.Context, c Credential, e auth.ProviderExecutor, a *auth.Auth) ([]byte, error) {
	provider := c.Provider
	if provider == "github-copilot" {
		return copilotQuota(ctx, a)
	}
	method, endpoint := "GET", ""
	var body io.Reader
	switch provider {
	case "codex":
		endpoint = "https://chatgpt.com/backend-api/wham/usage"
	case "claude":
		endpoint = "https://api.anthropic.com" + claudeUsagePath
	case "grok":
		endpoint = "https://cli-chat-proxy.grok.com/v1/billing?format=credits"
	case "kimi-code":
		endpoint = "https://api.kimi.com/coding/v1/usages"
	default:
		return nil, fmt.Errorf("quota unsupported")
	}
	req, err := http.NewRequestWithContext(ctx, method, endpoint, body)
	if err != nil {
		return nil, err
	}
	switch provider {
	case "claude":
		setClaudeHeaders(req, c.ClientVersion)
	case "codex":
		if id, ok := a.Metadata["account_id"].(string); ok {
			req.Header.Set("Chatgpt-Account-Id", id)
		}
	case "grok":
		// Grok Build CLI headers for its billing endpoint.
		req.Header.Set("X-XAI-Token-Auth", "xai-grok-cli")
		req.Header.Set("x-grok-client-version", cliproxy.XAIClientVersion())
		if sub, ok := a.Metadata["sub"].(string); ok && sub != "" {
			req.Header.Set("x-userid", sub)
		}
	}
	resp, err := e.HttpRequest(ctx, a, req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		if resp.StatusCode == http.StatusUnauthorized && (provider == "claude" || provider == "codex") {
			return nil, errQuotaUnauthorized
		}
		return nil, fmt.Errorf("quota HTTP %d", resp.StatusCode)
	}
	b, err := readQuotaBody(resp.Body)
	if err != nil || provider != "claude" {
		return b, err
	}
	ensureClaudeGroveDisabled(ctx, e, a, c.ClientVersion)
	return withClaudePlan(ctx, e, a, c.ClientVersion, b), nil
}

// The pinned SDK exposes OAuth refresh responses through error text, without
// a public status/code type. Match its exact response envelope and known OAuth
// rejection codes. Unknown errors remain transient and never revoke a login.
func refreshAuthenticationRejected(err error) bool {
	if err == nil {
		return false
	}
	const prefix = "token refresh failed with status "
	_, response, found := strings.Cut(err.Error(), prefix)
	if !found {
		return false
	}
	code, body, found := strings.Cut(response, ": ")
	if !found {
		return false
	}
	status, parseErr := strconv.Atoi(code)
	if parseErr != nil {
		return false
	}
	if status == http.StatusUnauthorized {
		return true
	}
	if status != http.StatusBadRequest {
		return false
	}
	var payload struct {
		Error json.RawMessage `json:"error"`
	}
	if json.Unmarshal([]byte(body), &payload) != nil {
		return false
	}
	var reason string
	if json.Unmarshal(payload.Error, &reason) != nil {
		var detail struct {
			Code string `json:"code"`
		}
		if json.Unmarshal(payload.Error, &detail) != nil {
			return false
		}
		reason = detail.Code
	}
	return slices.Contains([]string{"invalid_grant", "refresh_token_reused", "refresh_token_expired", "refresh_token_invalidated", "token_revoked"}, reason)
}
