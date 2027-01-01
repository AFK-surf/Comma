package accountproxy

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"testing/synctest"
)

func TestQuotaReturns401OnlyForClaudeAndCodexUnauthorized(t *testing.T) {
	for _, tc := range []struct {
		name       string
		provider   string
		status     int
		err        error
		wantStatus int
		wantCode   string
	}{
		{"claude 401", "claude", http.StatusUnauthorized, nil, 401, "authorization_unavailable"},
		{"codex 401", "codex", http.StatusUnauthorized, nil, 401, "authorization_unavailable"},
		{"claude 403", "claude", http.StatusForbidden, nil, 502, "quota_unavailable"},
		{"claude 429", "claude", http.StatusTooManyRequests, nil, 502, "quota_unavailable"},
		{"claude 503", "claude", http.StatusServiceUnavailable, nil, 502, "quota_unavailable"},
		{"codex 500", "codex", http.StatusInternalServerError, nil, 502, "quota_unavailable"},
		{"codex transport error", "codex", 0, errors.New("dial failed"), 502, "quota_unavailable"},
		{"grok 401 stays 502", "grok", http.StatusUnauthorized, nil, 502, "quota_unavailable"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				rt := refreshTransport(func(r *http.Request) (*http.Response, error) {
					if tc.err != nil {
						return nil, tc.err
					}
					return &http.Response{
						StatusCode: tc.status,
						Header:     http.Header{"Content-Type": []string{"application/json"}},
						Body:       io.NopCloser(strings.NewReader(`{"error":"rejected"}`)),
						Request:    r,
					}, nil
				})
				ctx := context.WithValue(context.Background(), "cliproxy.roundtripper", rt)

				payload, err := json.Marshal(Credential{
					Provider:      tc.provider,
					ClientVersion: defaultClaudeClientVersion,
					Credentials: map[string]any{
						"access_token":  "tok-" + tc.provider,
						"refresh_token": "ref-" + tc.provider,
					},
				})
				if err != nil {
					t.Fatal(err)
				}

				err = execute(ctx, "/quota", payload, Credential{}, func([]byte) error {
					t.Fatal("failed quota call emitted body")
					return nil
				})

				var oe *operationError
				if !errors.As(err, &oe) {
					t.Fatalf("err=%v, want *operationError", err)
				}
				if oe.status != tc.wantStatus || oe.code != tc.wantCode {
					t.Fatalf("operationError={%d, %q}, want {%d, %q}", oe.status, oe.code, tc.wantStatus, tc.wantCode)
				}
			})
		})
	}
}

func TestWorkerFramingPropagatesQuota401(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		rt := refreshTransport(func(r *http.Request) (*http.Response, error) {
			return &http.Response{
				StatusCode: http.StatusUnauthorized,
				Header:     http.Header{"Content-Type": []string{"application/json"}},
				Body:       io.NopCloser(strings.NewReader(`{"error":"unauthorized"}`)),
				Request:    r,
			}, nil
		})

		c := wire(t, func(ctx context.Context, op string, body json.RawMessage, cred Credential, emit emitter) error {
			return execute(context.WithValue(ctx, "cliproxy.roundtripper", rt), op, body, cred, emit)
		})

		body, err := json.Marshal(Credential{
			Provider:      "claude",
			ClientVersion: defaultClaudeClientVersion,
			Credentials: map[string]any{
				"access_token":  "revoked-access",
				"refresh_token": "revoked-refresh",
			},
		})
		if err != nil {
			t.Fatal(err)
		}

		cmd, err := json.Marshal(command{
			ID:   "quota-401-frame",
			Type: "call",
			Op:   "/quota",
			Body: body,
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := writeFrame(c.in, cmd); err != nil {
			t.Fatal(err)
		}

		ev := c.next(t)
		if ev.ID != "quota-401-frame" || ev.Type != "error" || ev.Status != 401 || ev.Code != "authorization_unavailable" {
			t.Fatalf("event=%+v, want error 401 authorization_unavailable", ev)
		}
	})
}
