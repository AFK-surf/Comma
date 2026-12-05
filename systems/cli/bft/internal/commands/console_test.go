package commands

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/config"
	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

type recordedRequest struct {
	Method string
	Path   string
	Query  map[string][]string
	Body   map[string]any
	Raw    string
}

// consoleServer records every request and answers with respond, or with a
// {"ok": true} envelope echoing the path.
func consoleServer(t *testing.T, respond http.HandlerFunc) (*httptest.Server, *[]recordedRequest, string) {
	t.Helper()
	var mu sync.Mutex
	requests := []recordedRequest{}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer console-token" {
			t.Errorf("Authorization = %q", r.Header.Get("Authorization"))
		}
		raw, _ := io.ReadAll(r.Body)
		record := recordedRequest{Method: r.Method, Path: r.URL.EscapedPath(), Query: r.URL.Query(), Raw: string(raw)}
		if len(raw) > 0 {
			_ = json.Unmarshal(raw, &record.Body)
		}
		mu.Lock()
		requests = append(requests, record)
		mu.Unlock()
		if respond != nil {
			r.Body = io.NopCloser(bytes.NewReader(raw))
			respond(w, r)
			return
		}
		writeOK(w, map[string]any{"path": r.URL.Path})
	}))
	t.Cleanup(server.Close)
	configPath := filepath.Join(t.TempDir(), "cli.json")
	if err := config.Persist(configPath, func(string) string { return "" }, config.Config{APIBaseURL: server.URL, Token: "console-token"}); err != nil {
		t.Fatalf("persist config: %v", err)
	}
	return server, &requests, configPath
}

func TestConsoleCommandsSendTheDashboardRoutes(t *testing.T) {
	const swarm = "7f1c2a4e-0000-4000-8000-000000000001"
	cases := []struct {
		name   string
		args   []string
		method string
		path   string
		query  map[string]string
		body   map[string]any
	}{
		{"org overview", []string{"org", "overview", "--org", "acme"}, "GET", "/dashboard/api/v1/orgs/acme/overview", nil, nil},
		{"org audit cursor", []string{"org", "audit", "--org", "acme", "--cursor", "c1"}, "GET", "/dashboard/api/v1/orgs/acme/audit", map[string]string{"cursor": "c1"}, nil},
		{"org settings update", []string{"org", "settings", "update", "--org", "acme", "--name", "Acme Inc", "--default-locale", "zh", "--confirm-mutating"}, "PATCH", "/dashboard/api/v1/orgs/acme/settings/general", nil, map[string]any{"name": "Acme Inc", "default_locale": "zh"}},
		{"org billing controls", []string{"org", "billing", "controls", "--org", "acme"}, "GET", "/dashboard/api/v1/orgs/acme/billing/controls", nil, nil},
		{"org billing controls update", []string{"org", "billing", "controls", "update", "--org", "acme", "--body", `{"monthly_cap_credits":100}`, "--confirm-mutating"}, "PATCH", "/dashboard/api/v1/orgs/acme/billing/controls", nil, map[string]any{"monthly_cap_credits": float64(100)}},
		{"org usage audit filters", []string{"org", "billing", "usage-audit", "--org", "acme", "--source", "swarm", "--swarm", swarm, "--member", "u1", "--from", "2026-11-01T00:00:00Z"}, "GET", "/dashboard/api/v1/orgs/acme/billing/usage-audit", map[string]string{"source": "swarm", "project_id": swarm, "member_user_id": "u1", "from": "2026-11-01T00:00:00Z"}, nil},
		{"swarms list", []string{"swarms", "list", "--org", "acme", "--query", "sup"}, "GET", "/dashboard/api/v1/orgs/acme/projects", map[string]string{"query": "sup"}, nil},
		{"swarms create", []string{"swarms", "create", "--org", "acme", "--name", "Support", "--kind", "standard", "--confirm-mutating"}, "POST", "/dashboard/api/v1/orgs/acme/projects", nil, map[string]any{"name": "Support", "kind": "standard"}},
		{"org sandbox seats", []string{"org", "sandboxes", "list", "--org", "acme"}, "GET", "/dashboard/api/v1/orgs/acme/sandboxes/always-on", nil, nil},
		{"org sandbox release", []string{"org", "sandboxes", "release", "--org", "acme", "--workload", "wl_acme", "--confirm-mutating"}, "POST", "/dashboard/api/v1/orgs/acme/sandboxes/always-on/wl_acme/release", nil, map[string]any{}},
		{"task keepalive status", []string{"swarms", "tasks", "keepalive", "status", "--org", "acme", "--swarm", swarm, "--task", "cnv_acme"}, "GET", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/tasks/cnv_acme/keepalive", nil, nil},
		{"task keepalive default", []string{"swarms", "tasks", "keepalive", "set", "--org", "acme", "--swarm", swarm, "--task", "cnv_acme", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/tasks/cnv_acme/keepalive", nil, map[string]any{"days": 7}},
		{"task keepalive explicit days", []string{"swarms", "tasks", "keepalive", "set", "--org", "acme", "--swarm", swarm, "--task", "cnv_acme", "--days", "14", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/tasks/cnv_acme/keepalive", nil, map[string]any{"days": 14}},
		{"task keepalive release", []string{"swarms", "tasks", "keepalive", "release", "--org", "acme", "--swarm", swarm, "--task", "cnv_acme", "--confirm-mutating"}, "DELETE", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/tasks/cnv_acme/keepalive", nil, nil},
		{"swarms tasks via --project alias", []string{"swarms", "tasks", "--org", "acme", "--project", swarm}, "GET", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/tasks", nil, nil},
		{"swarms governance off", []string{"swarms", "governance", "update", "--org", "acme", "--strict=false", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/settings/swarm-governance", nil, map[string]any{"strict_swarm_governance": false}},
		{"members update role", []string{"members", "update", "--org", "acme", "--user", "u1", "--role", "admin", "--confirm-mutating"}, "PATCH", "/dashboard/api/v1/orgs/acme/members/u1", nil, map[string]any{"role": "admin"}},
		{"members remove", []string{"members", "remove", "--org", "acme", "--user", "u1", "--confirm-mutating"}, "DELETE", "/dashboard/api/v1/orgs/acme/members/u1", nil, nil},
		{"members credit cap", []string{"members", "credit-cap", "--org", "acme", "--user", "u1", "--credits", "5000", "--confirm-mutating"}, "PATCH", "/dashboard/api/v1/orgs/acme/members/u1/credit-cap", nil, map[string]any{"cap_credits": float64(5000)}},
		{"members comma bind", []string{"members", "comma", "bind", "--org", "acme", "--user", "u1", "--email", "lin@example.com", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/members/u1/comma-binding", nil, map[string]any{"comma_email": "lin@example.com"}},
		{"departments create", []string{"departments", "create", "--org", "acme", "--name", "Sales", "--targets", `[{"kind":"department","id":"d2"}]`, "--confirm-mutating"}, "POST", "/dashboard/api/v1/orgs/acme/departments", nil, map[string]any{"name": "Sales", "targets": []any{map[string]any{"kind": "department", "id": "d2"}}}},
		{"departments delete", []string{"departments", "delete", "--org", "acme", "--department", "d1", "--confirm-mutating"}, "DELETE", "/dashboard/api/v1/orgs/acme/departments/d1", nil, nil},
		{"models update", []string{"models", "update", "--org", "acme", "--body", `{"allowed_models":[{"kind":"catalog","model":"gpt-6"}],"default_task_model":{"kind":"catalog","model":"gpt-6"}}`, "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/settings/models", nil, map[string]any{"allowed_models": []any{map[string]any{"kind": "catalog", "model": "gpt-6"}}, "default_task_model": map[string]any{"kind": "catalog", "model": "gpt-6"}}},
		{"models account update keeps the opaque version", []string{"models", "accounts", "update", "--org", "acme", "--account", "acc1", "--version", "0123456789", "--disabled", "--confirm-mutating"}, "PATCH", "/dashboard/api/v1/orgs/acme/settings/models/accounts/acc1", nil, map[string]any{"version": "0123456789", "disabled": true}},
		{"models account delete", []string{"models", "accounts", "delete", "--org", "acme", "--account", "acc1", "--version", "AbC_x-9", "--confirm-mutating"}, "DELETE", "/dashboard/api/v1/orgs/acme/settings/models/accounts/acc1", map[string]string{"version": "AbC_x-9"}, nil},
		{"models account reset", []string{"models", "accounts", "reset", "--org", "acme", "--account", "acc1", "--version", "42", "--request-id", "reset-attempt-0001", "--kind", "weekly", "--confirm-mutating"}, "POST", "/dashboard/api/v1/orgs/acme/settings/models/accounts/acc1/reset", nil, map[string]any{"version": "42", "request_id": "reset-attempt-0001", "kind": "weekly"}},
		{"swarms settings department", []string{"swarms", "settings", "department", "--org", "acme", "--swarm", swarm, "--department", "d1", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/settings/department", nil, map[string]any{"department_id": "d1"}},
		{"swarms settings department clear", []string{"swarms", "settings", "department", "--org", "acme", "--swarm", swarm, "--clear", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/settings/department", nil, map[string]any{"department_id": nil}},
		{"swarms settings search-grants", []string{"swarms", "settings", "search-grants", "--org", "acme", "--swarm", swarm, "--targets", `[{"kind":"all_departments"}]`, "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/settings/search-grants", nil, map[string]any{"targets": []any{map[string]any{"kind": "all_departments"}}}},
		{"models account usage", []string{"models", "accounts", "usage", "--org", "acme", "--account", "acc1"}, "GET", "/dashboard/api/v1/orgs/acme/settings/models/accounts/acc1/usage", nil, nil},
		{"data-policy update", []string{"data-policy", "update", "--org", "acme", "--swarm", swarm, "--body", `{"supervisors":["s1"]}`, "--confirm-mutating"}, "PATCH", "/dashboard/api/v1/orgs/acme/data-policy/" + swarm, nil, map[string]any{"supervisors": []any{"s1"}}},
		{"data-policy asks approve", []string{"data-policy", "asks", "approve", "--org", "acme", "--swarm", swarm, "--ask", "ask1", "--confirm-mutating"}, "POST", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/cross-swarm-asks/ask1/approve", nil, map[string]any{}},
		{"data-policy asks settings update", []string{"data-policy", "asks", "settings", "update", "--org", "acme", "--swarm", swarm, "--reply-mode", "auto_reply", "--confirm-mutating"}, "PATCH", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/cross-swarm-asks/settings", nil, map[string]any{"reply_mode": "auto_reply"}},
		{"daily-brief get", []string{"daily-brief", "get", "--org", "acme", "--swarm", swarm}, "GET", "/dashboard/api/v1/orgs/acme/daily-brief", map[string]string{"project_id": swarm}, nil},
		{"daily-brief members update", []string{"daily-brief", "members", "update", "--org", "acme", "--member", "m1", "--swarm", swarm, "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/daily-brief/members/m1", nil, map[string]any{"project_id": swarm}},
		{"dreaming update", []string{"dreaming", "update", "--org", "acme", "--enabled=false", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/dreaming", nil, map[string]any{"enabled": false}},
		{"dreaming trigger", []string{"dreaming", "trigger", "--org", "acme", "--confirm-mutating"}, "POST", "/dashboard/api/v1/orgs/acme/dreaming/runs", nil, map[string]any{}},
		{"dreaming skills revoke", []string{"dreaming", "skills", "revoke", "--org", "acme", "--proposal", "p1", "--confirm-mutating"}, "POST", "/dashboard/api/v1/orgs/acme/dreaming-skills/p1/revoke", nil, map[string]any{}},
		{"plugins update", []string{"plugins", "update", "--org", "acme", "--plugin", "pl1", "--name", "Docs", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/plugins/pl1", nil, map[string]any{"name": "Docs"}},
		{"plugins swarm disable", []string{"plugins", "swarm", "disable", "--org", "acme", "--swarm", swarm, "--plugin", "pl1", "--confirm-mutating"}, "PUT", "/dashboard/api/v1/orgs/acme/projects/" + swarm + "/plugins/pl1/enablement", nil, map[string]any{"enabled": false}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, requests, configPath := consoleServer(t, nil)
			exitCode, stdout, stderr := runCLI(t, append(tc.args, "--config", configPath, "--json"), nil)
			if exitCode != output.ExitOK {
				t.Fatalf("exit = %d stdout=%s stderr=%s", exitCode, stdout, stderr)
			}
			if len(*requests) != 1 {
				t.Fatalf("requests = %#v", *requests)
			}
			got := (*requests)[0]
			if got.Method != tc.method || got.Path != tc.path {
				t.Fatalf("request = %s %s, want %s %s", got.Method, got.Path, tc.method, tc.path)
			}
			for key, want := range tc.query {
				if values := got.Query[key]; len(values) != 1 || values[0] != want {
					t.Fatalf("query %s = %#v, want %q (query %#v)", key, values, want, got.Query)
				}
			}
			if len(got.Query) != len(tc.query) {
				t.Fatalf("query = %#v, want %#v", got.Query, tc.query)
			}
			wantBody, _ := json.Marshal(tc.body)
			gotBody, _ := json.Marshal(got.Body)
			if tc.body == nil && got.Raw != "" || tc.body != nil && string(wantBody) != string(gotBody) {
				t.Fatalf("body = %s, want %s", got.Raw, wantBody)
			}
		})
	}
}

func TestConsoleWritesNeedConfirmationAndValidInput(t *testing.T) {
	_, requests, configPath := consoleServer(t, nil)
	cases := []struct {
		args []string
		code string
	}{
		{[]string{"swarms", "tasks", "keepalive", "set", "--org", "acme", "--swarm", "swarm-acme", "--task", "cnv_acme", "--days", "0", "--confirm-mutating"}, "invalid_days"},
		{[]string{"swarms", "tasks", "keepalive", "set", "--org", "acme", "--swarm", "swarm-acme", "--task", "cnv_acme", "--days", "31", "--confirm-mutating"}, "invalid_days"},
		{[]string{"swarms", "tasks", "keepalive", "set", "--org", "acme", "--swarm", "swarm-acme", "--task", "cnv_acme", "--days", "7.5", "--confirm-mutating"}, "invalid_days"},
		{[]string{"org", "sandboxes", "release", "--org", "acme", "--workload", "wl_acme"}, "confirm_mutating_required"},
		{[]string{"members", "remove", "--org", "acme", "--user", "u1"}, "confirm_mutating_required"},
		{[]string{"members", "remove", "--org", "acme", "--user", "../admin", "--confirm-mutating"}, "invalid_user"},
		{[]string{"members", "update", "--org", "acme", "--user", "u1", "--role", "root", "--confirm-mutating"}, "invalid_role"},
		{[]string{"members", "invite", "--org", "acme", "--confirm-mutating"}, "missing_email"},
		{[]string{"org", "billing", "controls", "update", "--org", "acme", "--confirm-mutating"}, "missing_body"},
		{[]string{"data-policy", "update", "--org", "acme", "--swarm", "s", "--body", "[1]", "--confirm-mutating"}, "invalid_body"},
		{[]string{"members", "frobnicate", "--org", "acme"}, "unknown_members_command"},
		{[]string{"swarms", "settings", "department", "--org", "acme", "--swarm", "s", "--confirm-mutating"}, "missing_department"},
		{[]string{"swarms", "settings", "department", "--org", "acme", "--swarm", "s", "--clear=false", "--confirm-mutating"}, "missing_department"},
		{[]string{"swarms", "settings", "department", "--org", "acme", "--swarm", "s", "--department", "d1", "--clear", "--confirm-mutating"}, "conflicting_department"},
		{[]string{"swarms", "settings", "search-grants", "--org", "acme", "--swarm", "s", "--confirm-mutating"}, "missing_targets"},
		{[]string{"models", "update", "--org", "acme", "--confirm-mutating"}, "missing_body"},
		{[]string{"models", "accounts", "reset", "--org", "acme", "--account", "a", "--version", "1", "--confirm-mutating"}, "missing_request_id"},
		{[]string{"org", "overview"}, "missing_org"},
	}
	for _, tc := range cases {
		exitCode, _, stderr := runCLI(t, append(tc.args, "--config", configPath, "--json"), nil)
		if exitCode != output.ExitUsage {
			t.Fatalf("%v exit = %d stderr=%s", tc.args, exitCode, stderr)
		}
		var body map[string]any
		decodeJSON(t, stderr, &body)
		if code := body["error"].(map[string]any)["code"]; code != tc.code {
			t.Fatalf("%v code = %v, want %s", tc.args, code, tc.code)
		}
	}
	if len(*requests) != 0 {
		t.Fatalf("rejected input must not reach the API: %#v", *requests)
	}
}

func TestEveryConsoleCommandDispatchesToItsDeclaredRoute(t *testing.T) {
	_, requests, configPath := consoleServer(t, nil)
	for _, command := range allConsoleCommands() {
		args := append([]string{command.Group}, strings.Fields(command.Name)...)
		for _, param := range command.Params {
			if param.Required {
				value := "v-" + param.Field
				if param.Kind == kindBool {
					value = "true"
				} else if param.Kind == kindJSON {
					value = "[]"
				} else if len(param.Choices) > 0 {
					value = param.Choices[0]
				}
				args = append(args, "--"+param.Flag+"="+value)
			}
		}
		if command.BodyRequired {
			args = append(args, "--body", "{}")
		}
		if command.fullName() == "swarms settings department" {
			args = append(args, "--clear")
		}
		if command.mutates() {
			args = append(args, "--confirm-mutating")
		}
		before := len(*requests)
		exitCode, stdout, stderr := runCLI(t, append(args, "--config", configPath, "--json"), nil)
		if exitCode != output.ExitOK || len(*requests) != before+1 {
			t.Fatalf("%s: exit=%d stdout=%s stderr=%s", command.fullName(), exitCode, stdout, stderr)
		}
		got := (*requests)[before]
		if got.Method != command.Method || !strings.HasPrefix(got.Path, "/dashboard/api/v1/orgs/v-org") || strings.Contains(got.Path, "{") {
			t.Fatalf("%s sent %s %s, declared %s %s", command.fullName(), got.Method, got.Path, command.Method, command.Path)
		}
	}
}

func TestDepartmentsListKeepsOnlyDepartmentFields(t *testing.T) {
	_, _, configPath := consoleServer(t, func(w http.ResponseWriter, r *http.Request) {
		writeOK(w, map[string]any{
			"departments":       []any{map[string]any{"id": "d1", "name": "Sales"}},
			"department_counts": map[string]any{"d1": 2},
			"unassigned_count":  1,
			"projects":          []any{map[string]any{"id": "p1"}},
		})
	})
	exitCode, stdout, stderr := runCLI(t, []string{"departments", "list", "--org", "acme", "--config", configPath, "--json"}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("exit = %d stderr=%s", exitCode, stderr)
	}
	var body map[string]any
	decodeJSON(t, stdout, &body)
	data := body["data"].(map[string]any)
	if data["projects"] != nil || data["departments"] == nil || data["unassigned_count"] != float64(1) {
		t.Fatalf("data = %#v", data)
	}
}

func TestBillingAuditExportHandlesCSV(t *testing.T) {
	_, requests, configPath := consoleServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/csv")
		w.Header().Set("X-Billing-Usage-Export-Row-Limit", "100000")
		_, _ = io.WriteString(w, "occurred_at,credits\n2026-11-02,12\n")
	})

	exitCode, stdout, stderr := runCLI(t, []string{"org", "billing", "audit-export", "--org", "acme", "--from", "2026-11-01T00:00:00Z", "--config", configPath, "--output", "text"}, nil)
	if exitCode != output.ExitOK || stdout != "occurred_at,credits\n2026-11-02,12\n" {
		t.Fatalf("text exit=%d stdout=%q stderr=%s", exitCode, stdout, stderr)
	}
	if got := (*requests)[0]; got.Path != "/dashboard/api/v1/orgs/acme/billing/usage-audit/export" || got.Query["from"][0] != "2026-11-01T00:00:00Z" {
		t.Fatalf("request = %#v", got)
	}

	exitCode, stdout, _ = runCLI(t, []string{"org", "billing", "audit-export", "--org", "acme", "--config", configPath, "--json"}, nil)
	var body map[string]any
	decodeJSON(t, stdout, &body)
	data := body["data"].(map[string]any)
	if exitCode != output.ExitOK || data["body"] != "occurred_at,credits\n2026-11-02,12\n" || data["row_limit"] != "100000" {
		t.Fatalf("json data = %#v", data)
	}

	out := filepath.Join(t.TempDir(), "usage.csv")
	exitCode, stdout, _ = runCLI(t, []string{"org", "billing", "audit-export", "--org", "acme", "--out", out, "--config", configPath, "--json"}, nil)
	written, err := os.ReadFile(out)
	if exitCode != output.ExitOK || err != nil || string(written) != "occurred_at,credits\n2026-11-02,12\n" {
		t.Fatalf("out exit=%d err=%v written=%q stdout=%s", exitCode, err, written, stdout)
	}
}

func TestAPIPathNormalization(t *testing.T) {
	ok := []struct{ raw, org, want, query string }{
		{"/dashboard/api/v1/orgs/acme/overview", "", "/dashboard/api/v1/orgs/acme/overview", ""},
		{"/orgs/acme/settings/models", "", "/dashboard/api/v1/orgs/acme/settings/models", ""},
		{"/session", "", "/dashboard/api/v1/session", ""},
		{"overview", "acme", "/dashboard/api/v1/orgs/acme/overview", ""},
		{"/settings/models/accounts?cursor=c1", "acme", "/dashboard/api/v1/orgs/acme/settings/models/accounts", "cursor=c1"},
		{"/orgs/acme/members", "acme", "/dashboard/api/v1/orgs/acme/members", ""},
		{"/v1/cli/orgs", "", "/v1/cli/orgs", ""},
	}
	for _, tc := range ok {
		path, query, err := normalizeAPIPath(tc.raw, tc.org)
		if err.ExitCode != 0 || path != tc.want || query.Encode() != tc.query {
			t.Fatalf("normalize(%q, %q) = %q %q %#v", tc.raw, tc.org, path, query.Encode(), err)
		}
	}
	bad := []struct{ raw, org, code string }{
		{"/orgs/acme/../admin", "", "invalid_api_path"},
		{"/orgs/acme/%2e%2e/admin", "", "invalid_api_path"},
		{"https://evil.example/orgs/acme", "", "invalid_api_path"},
		{"//evil.example/x", "", "invalid_api_path"},
		{"/orgs/acme/x\x00", "", "invalid_api_path"},
		{"/orgs/acme\\x", "", "invalid_api_path"},
		{"overview", "", "missing_org"},
		{"/orgs/other/overview", "acme", "org_mismatch"},
		{"overview", "ac/me", "invalid_org"},
	}
	for _, tc := range bad {
		if _, _, err := normalizeAPIPath(tc.raw, tc.org); err.Code != tc.code || err.ExitCode != output.ExitUsage {
			t.Fatalf("normalize(%q, %q) err = %#v, want %s", tc.raw, tc.org, err, tc.code)
		}
	}
}

func TestAPICommandSendsQueryAndBody(t *testing.T) {
	_, requests, configPath := consoleServer(t, nil)

	exitCode, stdout, stderr := runCLI(t, []string{"api", "get", "billing/usage-audit", "--org", "acme", "--query", "source=swarm", "--query", "limit=5", "--config", configPath, "--json"}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("exit = %d stdout=%s stderr=%s", exitCode, stdout, stderr)
	}
	got := (*requests)[0]
	if got.Method != "GET" || got.Path != "/dashboard/api/v1/orgs/acme/billing/usage-audit" || got.Query["source"][0] != "swarm" || got.Query["limit"][0] != "5" {
		t.Fatalf("request = %#v", got)
	}

	exitCode, _, stderr = runCLI(t, []string{"api", "PATCH", "/orgs/acme/settings/general", "--body", `{"name":"Acme"}`, "--config", configPath, "--json"}, nil)
	if exitCode != output.ExitUsage || !strings.Contains(stderr, "confirm_mutating_required") || len(*requests) != 1 {
		t.Fatalf("unconfirmed write: exit=%d stderr=%s requests=%d", exitCode, stderr, len(*requests))
	}

	bodyFile := filepath.Join(t.TempDir(), "body.json")
	if err := os.WriteFile(bodyFile, []byte(`{"name":"From File"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	exitCode, _, stderr = runCLI(t, []string{"api", "PATCH", "/orgs/acme/settings/general", "--body", "@" + bodyFile, "--confirm-mutating", "--config", configPath, "--json"}, nil)
	if exitCode != output.ExitOK || (*requests)[1].Method != "PATCH" || (*requests)[1].Body["name"] != "From File" {
		t.Fatalf("file body: exit=%d stderr=%s request=%#v", exitCode, stderr, (*requests)[1])
	}

	var stdout2, stderr2 bytes.Buffer
	exitCode = runWithInput([]string{"api", "PUT", "settings/models", "--org", "acme", "--body", "-", "--confirm-mutating", "--config", configPath, "--json"},
		strings.NewReader(`{"default_task_model":"gpt-6"}`), &stdout2, &stderr2, func(string) string { return "" })
	if exitCode != output.ExitOK || (*requests)[2].Method != "PUT" || (*requests)[2].Path != "/dashboard/api/v1/orgs/acme/settings/models" || (*requests)[2].Body["default_task_model"] != "gpt-6" {
		t.Fatalf("stdin body: exit=%d stderr=%s request=%#v", exitCode, stderr2.String(), (*requests)[2])
	}

	for _, args := range [][]string{
		{"api", "TRACE", "/orgs/acme/overview"},
		{"api", "GET", "/orgs/acme/../x"},
		{"api", "POST", "/orgs/acme/x", "--body", "{bad", "--confirm-mutating"},
	} {
		if exitCode, _, _ := runCLI(t, append(args, "--config", configPath, "--json"), nil); exitCode != output.ExitUsage {
			t.Fatalf("%v exit = %d", args, exitCode)
		}
	}
	if len(*requests) != 3 {
		t.Fatalf("rejected input must not reach the API: %d requests", len(*requests))
	}
}

func TestAPICommandPassesThroughSessionErrors(t *testing.T) {
	_, _, configPath := consoleServer(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "/cli/device-login/") {
			writeAPIError(w, http.StatusForbidden, "cli_session_not_allowed", "A BFT CLI session cannot use this endpoint. Use the BFT dashboard.")
			return
		}
		writeAPIError(w, http.StatusNotFound, "org_not_found", "Organization not found.")
	})
	cases := []struct {
		path string
		exit int
		code string
	}{
		{"/dashboard/api/v1/cli/device-login/ABCD", output.ExitUsage, "cli_session_not_allowed"},
		{"/orgs/not-granted/overview", output.ExitNotFound, "org_not_found"},
	}
	for _, tc := range cases {
		exitCode, _, stderr := runCLI(t, []string{"api", "GET", tc.path, "--config", configPath, "--json"}, nil)
		var body map[string]any
		decodeJSON(t, stderr, &body)
		apiErr := body["error"].(map[string]any)
		if exitCode != tc.exit || apiErr["code"] != tc.code || apiErr["details"].(map[string]any)["http_status"] == nil {
			t.Fatalf("%s: exit=%d stderr=%s", tc.path, exitCode, stderr)
		}
	}
}

func TestSchemaAndHelpListConsoleCommands(t *testing.T) {
	exitCode, stdout, _ := runCLI(t, []string{"schema", "--json"}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("exit = %d", exitCode)
	}
	var body map[string]any
	decodeJSON(t, stdout, &body)
	names := map[string]map[string]any{}
	for _, raw := range body["data"].(map[string]any)["commands"].([]any) {
		command := raw.(map[string]any)
		names[command["name"].(string)] = command
	}
	if names["api"] == nil || names["orgs list"] == nil {
		t.Fatalf("schema lost api or legacy commands")
	}
	for _, command := range allConsoleCommands() {
		entry := names[command.fullName()]
		if entry == nil {
			t.Fatalf("schema lacks %s", command.fullName())
		}
		if strings.Contains(entry["example"].(string), "<role>") {
			t.Fatalf("%s example uses a placeholder for a choice: %s", command.fullName(), entry["example"])
		}
		if command.mutates() && (entry["requires_confirm"] != true || !strings.Contains(entry["example"].(string), "--confirm-mutating")) {
			t.Fatalf("%s must advertise its mutation gate: %#v", command.fullName(), entry)
		}
	}

	_, helpOut, _ := runCLI(t, []string{"help"}, nil)
	for _, group := range consoleGroupNames() {
		if !strings.Contains(helpOut, "bft "+group) {
			t.Fatalf("help lacks %s", group)
		}
	}
	exitCode, stdout, _ = runCLI(t, []string{"agent", "help", "admin", "--json"}, nil)
	if exitCode != output.ExitOK || !strings.Contains(stdout, "bft org overview") {
		t.Fatalf("agent help admin: exit=%d stdout=%s", exitCode, stdout)
	}
	exitCode, stdout, _ = runCLI(t, []string{"dreaming", "help", "--json"}, nil)
	if exitCode != output.ExitOK || !strings.Contains(stdout, "/dashboard/api/v1/orgs/{org}/dreaming/runs") {
		t.Fatalf("group help: exit=%d stdout=%s", exitCode, stdout)
	}
}

func TestConsoleOutputKeepsUsageCountsAndRedactsSecrets(t *testing.T) {
	_, _, configPath := consoleServer(t, func(w http.ResponseWriter, r *http.Request) {
		writeOK(w, map[string]any{
			"token_totals": map[string]any{"input": 1200, "output": 300},
			"api_token":    "sk-live-secret",
		})
	})
	exitCode, stdout, stderr := runCLI(t, []string{"org", "overview", "--org", "acme", "--config", configPath, "--json"}, nil)
	if exitCode != output.ExitOK {
		t.Fatalf("exit = %d stderr=%s", exitCode, stderr)
	}
	var body map[string]any
	decodeJSON(t, stdout, &body)
	data := body["data"].(map[string]any)
	if totals, _ := data["token_totals"].(map[string]any); totals["input"] != float64(1200) {
		t.Fatalf("token_totals = %#v", data["token_totals"])
	}
	if data["api_token"] != "[REDACTED]" || strings.Contains(stdout, "sk-live-secret") {
		t.Fatalf("secret leaked: %s", stdout)
	}
}
