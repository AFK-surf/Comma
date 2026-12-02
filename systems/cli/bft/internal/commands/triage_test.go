package commands

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/config"
	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

func TestTriageStatusChatsMutationsAndTimeline(t *testing.T) {
	var sourceBody, addBody, chatBody map[string]any
	var lastStatusQuery, lastChatsQuery, lastTimelineQuery string

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/cli/triage/status":
			lastStatusQuery = r.URL.RawQuery
			writeOK(w, map[string]any{
				"mode": "triage_status",
				"swarms": []map[string]any{
					{
						"agent_id":     "agt_1",
						"agent_name":   "Support",
						"project_id":   "prj_1",
						"project_name": "Support",
						"sources": []map[string]any{
							{
								"provider":   "telegram",
								"connect_id": "con_tg_1",
								"name":       "RelayHelperBot",
								"enabled":    true,
								"places": []map[string]any{
									{"id": "-100999", "name": "中转站答疑群", "enabled": true},
								},
							},
						},
					},
				},
				"unavailable": []string{},
			})
		case "/v1/cli/triage/chats":
			lastChatsQuery = r.URL.RawQuery
			writeOK(w, map[string]any{
				"mode":       "triage_chats",
				"provider":   "telegram",
				"connect_id": "con_tg_1",
				"places": []map[string]any{
					{"id": "-100888", "name": "VIP 用户群"},
				},
				"complete": true,
			})
		case "/v1/cli/triage/source":
			if err := json.NewDecoder(r.Body).Decode(&sourceBody); err != nil {
				t.Fatalf("decode source body: %v", err)
			}
			writeOK(w, map[string]any{
				"mode":       "triage_source",
				"provider":   sourceBody["provider"],
				"connect_id": "con_tg_1",
				"enabled":    sourceBody["enabled"],
				"notice":     "Group chat triage enabled for this connection.",
			})
		case "/v1/cli/triage/chats/add":
			if err := json.NewDecoder(r.Body).Decode(&addBody); err != nil {
				t.Fatalf("decode add body: %v", err)
			}
			writeOK(w, map[string]any{
				"mode":       "triage_chats_add",
				"provider":   addBody["provider"],
				"connect_id": "con_tg_1",
				"added":      []string{"-100888"},
				"rejected":   []string{"-100777"},
				"notice":     "1 group chat added; 1 rejected.",
			})
		case "/v1/cli/triage/chat":
			if err := json.NewDecoder(r.Body).Decode(&chatBody); err != nil {
				t.Fatalf("decode chat body: %v", err)
			}
			writeOK(w, map[string]any{
				"mode":       "triage_chat",
				"provider":   chatBody["provider"],
				"connect_id": "con_tg_1",
				"id":         chatBody["id"],
				"enabled":    chatBody["enabled"],
				"notice":     "Group chat paused.",
			})
		case "/v1/cli/triage/timeline":
			lastTimelineQuery = r.URL.RawQuery
			writeOK(w, map[string]any{
				"mode": "triage_timeline",
				"items": []map[string]any{
					{
						"id":            "ltb_1",
						"provider":      "telegram",
						"place":         map[string]any{"id": "-100999", "name": "中转站答疑群"},
						"state":         "applied",
						"kind":          "reply",
						"message_count": 2,
					},
				},
			})
		default:
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
	}))
	defer server.Close()

	configPath := filepath.Join(t.TempDir(), "cli.json")
	if err := config.Persist(configPath, func(string) string { return "" }, config.Config{
		APIBaseURL: server.URL,
		Token:      "test-cli-token",
	}); err != nil {
		t.Fatalf("persist config: %v", err)
	}

	// 1. status (text output)
	exitCode, stdout, stderr := runCLI(t, []string{
		"triage", "status", "--org", "acme", "--project", "support", "--provider", "telegram",
		"--output", "text", "--config", configPath,
	}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("status exit=%d stdout=%s stderr=%s", exitCode, stdout, stderr)
	}
	if !strings.Contains(lastStatusQuery, "provider=telegram") || !strings.Contains(stdout, "RelayHelperBot") || !strings.Contains(stdout, "-100999") {
		t.Fatalf("status query=%s stdout=%s", lastStatusQuery, stdout)
	}

	// 2. chats
	exitCode, stdout, stderr = runCLI(t, []string{
		"triage", "chats", "--org", "acme", "--project", "support", "--provider", "telegram",
		"--id", "-100888", "--output", "text", "--config", configPath,
	}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("chats exit=%d stdout=%s stderr=%s", exitCode, stdout, stderr)
	}
	if !strings.Contains(lastChatsQuery, "id=-100888") || !strings.Contains(stdout, "VIP 用户群 (-100888)") {
		t.Fatalf("chats query=%s stdout=%s", lastChatsQuery, stdout)
	}

	// 3. enable requires --confirm-mutating
	unconfirmed := []string{"triage", "enable", "--org", "acme", "--project", "support", "--provider", "telegram", "--config", configPath}
	if code, _, _ := runCLI(t, unconfirmed, nil); code == output.ExitOK || sourceBody != nil {
		t.Fatalf("expected unconfirmed enable to fail: code=%d body=%#v", code, sourceBody)
	}

	exitCode, stdout, stderr = runCLI(t, append(unconfirmed, "--confirm-mutating", "--output", "text"), nil)
	if exitCode != output.ExitOK {
		t.Fatalf("enable exit=%d stdout=%s stderr=%s", exitCode, stdout, stderr)
	}
	if sourceBody["enabled"] != true || sourceBody["provider"] != "telegram" {
		t.Fatalf("enable body=%#v", sourceBody)
	}
	if !strings.Contains(stdout, "enabled") {
		t.Fatalf("enable stdout=%s", stdout)
	}

	// 4. add supports both bare id and id=name
	exitCode, stdout, stderr = runCLI(t, []string{
		"triage", "add", "--org", "acme", "--project", "support", "--provider", "telegram",
		"--chat", "-100888", "--chat", "-100777=VIP 群", "--confirm-mutating", "--output", "text", "--config", configPath,
	}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("add exit=%d stdout=%s stderr=%s", exitCode, stdout, stderr)
	}
	places, _ := addBody["places"].([]any)
	if len(places) != 2 {
		t.Fatalf("add places=%#v", addBody)
	}
	secondPlace, _ := places[1].(map[string]any)
	if secondPlace["id"] != "-100777" || secondPlace["name"] != "VIP 群" {
		t.Fatalf("second place=%#v", secondPlace)
	}
	if !strings.Contains(stdout, "Added: -100888") || !strings.Contains(stdout, "Rejected: -100777") {
		t.Fatalf("add stdout missing added/rejected: %s", stdout)
	}

	// 5. pause
	exitCode, stdout, stderr = runCLI(t, []string{
		"triage", "pause", "--org", "acme", "--project", "support", "--provider", "telegram",
		"--chat", "-100999", "--confirm-mutating", "--output", "text", "--config", configPath,
	}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("pause exit=%d stdout=%s stderr=%s", exitCode, stdout, stderr)
	}
	if chatBody["id"] != "-100999" || chatBody["enabled"] != false {
		t.Fatalf("pause body=%#v", chatBody)
	}

	// 6. timeline
	exitCode, stdout, stderr = runCLI(t, []string{
		"triage", "timeline", "--org", "acme", "--project", "support", "--provider", "telegram",
		"--kind", "reply", "--chat", "-100999", "--output", "text", "--config", configPath,
	}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("timeline exit=%d stdout=%s stderr=%s", exitCode, stdout, stderr)
	}
	if !strings.Contains(lastTimelineQuery, "place=-100999") || !strings.Contains(stdout, "[telegram] ltb_1 kind=reply") {
		t.Fatalf("timeline query=%s stdout=%s", lastTimelineQuery, stdout)
	}
}

func TestTriageValidationErrors(t *testing.T) {
	if code, _, stderr := runCLI(t, []string{"triage", "status", "--org", "acme", "--provider", "discord", "--json"}, nil); code != output.ExitUsage || !strings.Contains(stderr, "invalid_provider") {
		t.Fatalf("expected invalid_provider: code=%d stderr=%s", code, stderr)
	}
	if code, _, stderr := runCLI(t, []string{"triage", "enable", "--org", "acme", "--project", "support", "--json"}, nil); code != output.ExitUsage || !strings.Contains(stderr, "missing_provider") {
		t.Fatalf("expected missing_provider: code=%d stderr=%s", code, stderr)
	}
	if code, _, stderr := runCLI(t, []string{"triage", "add", "--org", "acme", "--project", "support", "--provider", "slack", "--json"}, nil); code != output.ExitUsage || !strings.Contains(stderr, "missing_chat") {
		t.Fatalf("expected missing_chat: code=%d stderr=%s", code, stderr)
	}
	if code, _, stderr := runCLI(t, []string{"triage", "unknown", "--json"}, nil); code != output.ExitUsage || !strings.Contains(stderr, "unknown_triage_command") {
		t.Fatalf("expected unknown_triage_command: code=%d stderr=%s", code, stderr)
	}
}

func TestTriageTextSurfacesDegradedStatusAndTruncation(t *testing.T) {
	statusOut := triageStatusText(map[string]any{
		"unavailable": []any{"group_chat"},
		"swarms": []any{
			map[string]any{
				"agent_id":     "agt_1",
				"project_name": "Support",
				"state":        "partial",
				"sources":      []any{},
			},
			map[string]any{
				"agent_id":     "agt_2",
				"project_name": "Finance",
				"state":        "unavailable",
				"sources":      []any{},
			},
		},
	})
	if !strings.Contains(statusOut, "Warning: unavailable=group_chat") {
		t.Fatalf("expected unavailable warning: %s", statusOut)
	}
	if !strings.Contains(statusOut, "Swarm: Support (agent=agt_1) [partial]") {
		t.Fatalf("expected partial marker: %s", statusOut)
	}
	if !strings.Contains(statusOut, "(triage posture unavailable)") {
		t.Fatalf("expected unavailable placeholder: %s", statusOut)
	}

	timelineOut := triageTimelineText(map[string]any{
		"unavailable": []any{"slack"},
		"truncated":   true,
		"items": []any{
			map[string]any{
				"id":            "ltb_1",
				"provider":      "telegram",
				"place":         map[string]any{"id": "-100999", "name": "答疑群"},
				"state":         "applied",
				"kind":          "reply",
				"message_count": float64(1),
			},
		},
	})
	if !strings.Contains(timelineOut, "Warning: unavailable=slack") ||
		!strings.Contains(timelineOut, "pass --provider to paginate") {
		t.Fatalf("expected warning and truncation notice: %s", timelineOut)
	}

	errDetail := formatAddErrorDetails(map[string]any{
		"added":       []any{"C_OK"},
		"rejected":    []any{"C_BAD"},
		"unconfirmed": []any{"C_TIMEOUT"},
	})
	if !strings.Contains(errDetail, "Added: C_OK") ||
		!strings.Contains(errDetail, "Rejected: C_BAD") ||
		!strings.Contains(errDetail, "Unconfirmed: C_TIMEOUT") {
		t.Fatalf("expected all three per-id buckets: %s", errDetail)
	}
}
