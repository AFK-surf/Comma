package commands

import (
	"context"
	"encoding/json"
	"flag"
	"net/http"
	"net/url"
	"strings"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

// api is the escape hatch: one dashboard API (or /v1 CLI API) request with
// the CLI session token. The server applies the same authorization as for
// every console command.
func (rt runtime) api(args []string) int {
	fs, opts := rt.newFlagSet("bft api")
	org := fs.String("org", "", "organization slug for a relative path")
	queries := &stringList{}
	fs.Var(queries, "query", "query parameter k=v (repeatable)")
	bodyFlag := fs.String("body", "", "request body: inline JSON, @file, or - for stdin")
	out := fs.String("out", "", "write the response body to this file")
	confirm := fs.Bool("confirm-mutating", false, "confirm a POST, PUT, PATCH, or DELETE request")

	positional, flagArgs, splitErr := splitPositionals(fs, args)
	if splitErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, rt.fallbackOutputOptions(args), splitErr)
	}
	if err := parse(fs, flagArgs, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if len(positional) == 1 && positional[0] == "help" {
		return rt.render(opts.outputOptions(), apiHelpData(), func() string { return apiHelpText() }, output.ExitOK)
	}
	if len(positional) != 2 {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage("invalid_api_arguments", "Run bft api <METHOD> <PATH> [--org <slug>] [--query k=v]... [--body <json|@file|->].", map[string]any{"args": positional}))
	}
	method := strings.ToUpper(strings.TrimSpace(positional[0]))
	switch method {
	case http.MethodGet, http.MethodPost, http.MethodPut, http.MethodPatch, http.MethodDelete:
	default:
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage("invalid_http_method", "Use GET, POST, PUT, PATCH, or DELETE.", map[string]any{"method": positional[0], "supported": []string{"GET", "POST", "PUT", "PATCH", "DELETE"}}))
	}
	path, query, pathErr := normalizeAPIPath(positional[1], *org)
	if pathErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), pathErr)
	}
	for _, pair := range *queries {
		key, value, ok := strings.Cut(pair, "=")
		if !ok || strings.TrimSpace(key) == "" {
			return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage("invalid_query", "Pass --query as key=value.", map[string]any{"query": pair}))
		}
		query.Add(strings.TrimSpace(key), value)
	}
	var body any
	if strings.TrimSpace(*bodyFlag) != "" {
		raw, err := rt.readBodyInput(*bodyFlag)
		if err.ExitCode != 0 {
			return output.RenderError(rt.stderr, opts.outputOptions(), err)
		}
		if !json.Valid(raw) {
			return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage("invalid_body", "Pass --body as valid JSON.", nil))
		}
		body = json.RawMessage(raw)
	}
	if method != http.MethodGet && !*confirm {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage("confirm_mutating_required", "Pass --confirm-mutating after reviewing this "+method+" "+path+" request.", map[string]any{
			"command": "api",
			"method":  method,
			"path":    path,
		}))
	}
	if method == http.MethodGet && body != nil {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage("body_not_allowed", "A GET request takes no --body; use --query.", nil))
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if strings.TrimSpace(*out) != "" {
		api.HTTPClient.Timeout = downloadTimeout
	}
	resp, apiErr := api.Request(context.Background(), method, path, query, body)
	if apiErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
	}
	return rt.renderAPIResponse(opts, resp, nil, *out)
}

// normalizeAPIPath resolves the PATH argument of bft api to an absolute
// API path and its query. It accepts:
//   - /dashboard/api/v1/... and /v1/... as is;
//   - /orgs/... and /session with the /dashboard/api/v1 prefix added;
//   - with --org, a relative path such as overview or /settings/models,
//     under /dashboard/api/v1/orgs/<org>/.
//
// It rejects full URLs, dot segments (also percent-encoded), backslashes,
// NUL bytes, and fragments.
func normalizeAPIPath(raw, org string) (string, url.Values, output.Error) {
	invalid := func(reason string) (string, url.Values, output.Error) {
		return "", nil, output.Usage("invalid_api_path", "Pass an API path such as /orgs/acme/overview, or a relative path with --org.", map[string]any{"path": raw, "reason": reason})
	}
	value := strings.TrimSpace(raw)
	if value == "" {
		return invalid("empty")
	}
	if strings.ContainsRune(value, 0) {
		return invalid("nul_byte")
	}
	lower := strings.ToLower(value)
	if strings.Contains(lower, "://") || strings.HasPrefix(lower, "//") || strings.HasPrefix(lower, "http:") || strings.HasPrefix(lower, "https:") {
		return invalid("full_url")
	}
	if strings.ContainsAny(value, "\\#") {
		return invalid("forbidden_character")
	}
	pathPart, rawQuery, _ := strings.Cut(value, "?")
	query, err := url.ParseQuery(rawQuery)
	if err != nil {
		return invalid("bad_query")
	}
	decoded, err := url.PathUnescape(pathPart)
	if err != nil {
		return invalid("bad_escape")
	}
	if strings.ContainsRune(decoded, 0) || strings.Contains(decoded, "\\") {
		return invalid("forbidden_character")
	}
	for _, segment := range strings.Split(decoded, "/") {
		if segment == ".." || segment == "." {
			return invalid("dot_segment")
		}
	}

	org = strings.TrimSpace(org)
	if org != "" {
		if err := validatePathSegment("org", org); err.ExitCode != 0 {
			return "", nil, err
		}
	}
	trimmed := strings.TrimLeft(pathPart, "/")
	switch {
	case pathPart == dashboardAPIPrefix || strings.HasPrefix(pathPart, dashboardAPIPrefix+"/"):
		return pathPart, query, output.Error{}
	case strings.HasPrefix(pathPart, "/v1/"):
		return pathPart, query, output.Error{}
	case trimmed == "session" || strings.HasPrefix(trimmed, "orgs/"):
		if org != "" && strings.HasPrefix(trimmed, "orgs/") {
			embedded := strings.SplitN(strings.TrimPrefix(trimmed, "orgs/"), "/", 2)[0]
			if unescaped, err := url.PathUnescape(embedded); err == nil && unescaped != org {
				return "", nil, output.Usage("org_mismatch", "The path names another organization than --org.", map[string]any{"path": raw, "org": org, "path_org": unescaped})
			}
		}
		return dashboardAPIPrefix + "/" + trimmed, query, output.Error{}
	case org != "":
		if trimmed == "" {
			return dashboardAPIPrefix + "/orgs/" + url.PathEscape(org), query, output.Error{}
		}
		return dashboardAPIPrefix + "/orgs/" + url.PathEscape(org) + "/" + trimmed, query, output.Error{}
	default:
		return "", nil, output.Usage("missing_org", "Pass --org for a relative path, or an absolute path such as /orgs/acme/overview.", map[string]any{"path": raw})
	}
}

// splitPositionals separates positional arguments from flags, using fs to
// know which flags take a value. "--" ends flag parsing.
func splitPositionals(fs *flag.FlagSet, args []string) ([]string, []string, output.Error) {
	positional := []string{}
	flagArgs := []string{}
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			positional = append(positional, args[i+1:]...)
			break
		}
		if !strings.HasPrefix(arg, "-") || arg == "-" {
			positional = append(positional, arg)
			continue
		}
		flagArgs = append(flagArgs, arg)
		if !strings.Contains(arg, "=") && flagTakesValue(fs, arg) {
			if i+1 >= len(args) {
				return nil, nil, output.Usage("invalid_arguments", "flag needs an argument: "+arg, map[string]any{"flag": arg})
			}
			i++
			flagArgs = append(flagArgs, args[i])
		}
	}
	return positional, flagArgs, output.Error{}
}

func apiHelpData() map[string]any {
	return map[string]any{
		"mode":    "api_help",
		"usage":   "bft api <METHOD> <PATH> [--org <slug>] [--query k=v]... [--body <json|@file|->] [--out <file>] [--confirm-mutating]",
		"methods": []string{"GET", "POST", "PUT", "PATCH", "DELETE"},
		"paths": []string{
			"/dashboard/api/v1/... (used as is)",
			"/orgs/<org>/... or /session (the /dashboard/api/v1 prefix is added)",
			"<relative> with --org <slug> (becomes /dashboard/api/v1/orgs/<slug>/<relative>)",
			"/v1/... (CLI API, used as is)",
		},
		"rules": []string{
			"Writes (POST, PUT, PATCH, DELETE) need --confirm-mutating.",
			"Full URLs, dot segments, backslashes, NUL bytes and fragments are rejected.",
			"Browser-only routes (cli/device-login, personal-link*, settings/cli-sessions, onboarding) answer 403 cli_session_not_allowed.",
			"An org not granted to this CLI session answers 404 org_not_found; run bft auth orgs add.",
		},
	}
}

func apiHelpText() string {
	data := apiHelpData()
	lines := []string{"Usage: " + data["usage"].(string), "", "Paths:"}
	for _, path := range data["paths"].([]string) {
		lines = append(lines, "  "+path)
	}
	lines = append(lines, "", "Rules:")
	for _, rule := range data["rules"].([]string) {
		lines = append(lines, "  "+rule)
	}
	return strings.Join(lines, "\n") + "\n"
}
