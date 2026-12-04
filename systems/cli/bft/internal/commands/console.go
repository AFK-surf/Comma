package commands

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/client"
	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

// Console commands are thin wrappers over the dashboard JSON API
// (`/dashboard/api/v1/*`, BridgeForTeamsWeb.DashboardRouter). The server
// authorizes each call with the signed-in user's live org role and the CLI
// session's org grants; the CLI adds only input checks and the
// --confirm-mutating gate. Each domain file declares its commands as data.

const dashboardAPIPrefix = "/dashboard/api/v1"

// maxBodyInputBytes bounds a --body read from a file or stdin.
const maxBodyInputBytes = 16 << 20

// downloadTimeout bounds an export, which the server streams.
const downloadTimeout = 5 * time.Minute

type paramIn int

const (
	inPath paramIn = iota
	inQuery
	inBody
)

type paramKind int

const (
	kindString paramKind = iota
	// kindBool is unset, true or false; a bare flag means true.
	kindBool
	// kindNumber sends an integer when the value parses as one, else the text.
	kindNumber
	// kindJSON sends a parsed JSON value.
	kindJSON
	// kindList sends a JSON array of the comma-separated values.
	kindList
)

type consoleParam struct {
	Flag     string
	Aliases  []string
	Field    string
	In       paramIn
	Kind     paramKind
	Required bool
	Choices  []string
	Help     string
}

type consoleCommand struct {
	Group   string
	Name    string
	Method  string
	Path    string
	Summary string
	Params  []consoleParam
	// Fixed body members, set after --body and before flag values.
	Fixed map[string]any
	// Body accepts --body <json|@file|-> as the base request body.
	Body bool
	// BodyRequired fails without --body (the payload has no flag form).
	BodyRequired bool
	// Validate checks and may adjust the built body before the request.
	Validate func(body map[string]any) output.Error
	// Extract keeps only these top-level members of the response data.
	Extract []string
	// Download handles a non-JSON response and accepts --out.
	Download bool
	Example  string
	Note     string
}

func (c consoleCommand) mutates() bool { return c.Method != http.MethodGet }

func (c consoleCommand) fullName() string { return c.Group + " " + c.Name }

type consoleGroup struct {
	Summary  string
	Commands []consoleCommand
}

func consoleGroups() map[string]consoleGroup {
	return map[string]consoleGroup{
		"org":         {Summary: "Organization overview, health, audit, settings and billing.", Commands: orgCommands()},
		"swarms":      {Summary: "Agent Swarms (projects): list, create, settings, governance and read-only pages.", Commands: swarmCommands()},
		"members":     {Summary: "Organization members: list, invite, role, removal, credit cap and Comma binding.", Commands: memberCommands()},
		"departments": {Summary: "Departments: list, create, update and delete.", Commands: departmentCommands()},
		"models":      {Summary: "AI model settings and organization model accounts.", Commands: modelCommands()},
		"data-policy": {Summary: "Per-Swarm data policy and cross-Swarm asks.", Commands: dataPolicyCommands()},
		"daily-brief": {Summary: "Daily brief settings, channels and members.", Commands: dailyBriefCommands()},
		"dreaming":    {Summary: "Offline Dreaming schedule and Dreaming Skill proposals.", Commands: dreamingCommands()},
		"plugins":     {Summary: "Organization plugins and one Swarm's plugins.", Commands: pluginCommands()},
	}
}

func consoleGroupNames() []string {
	names := make([]string, 0, len(consoleGroups()))
	for name := range consoleGroups() {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}

// allConsoleCommands lists every console command in a stable order.
func allConsoleCommands() []consoleCommand {
	groups := consoleGroups()
	all := []consoleCommand{}
	for _, name := range consoleGroupNames() {
		for _, command := range groups[name].Commands {
			command.Group = name
			all = append(all, command)
		}
	}
	return all
}

// Shared parameters.

func orgParam() consoleParam {
	return consoleParam{Flag: "org", Field: "org", In: inPath, Required: true, Help: "organization slug"}
}

func swarmParam() consoleParam {
	return consoleParam{Flag: "swarm", Aliases: []string{"project"}, Field: "swarm", In: inPath, Required: true, Help: "Agent Swarm id (UUID)"}
}

func pathParam(flagName, field, help string) consoleParam {
	return consoleParam{Flag: flagName, Field: field, In: inPath, Required: true, Help: help}
}

func queryParam(flagName, field, help string) consoleParam {
	return consoleParam{Flag: flagName, Field: field, In: inQuery, Help: help}
}

func bodyParam(flagName, field string, kind paramKind, help string) consoleParam {
	return consoleParam{Flag: flagName, Field: field, In: inBody, Kind: kind, Help: help}
}

func cursorParam() consoleParam {
	return queryParam("cursor", "cursor", "continue from the previous next_cursor")
}

func withOrg(params ...consoleParam) []consoleParam {
	return append([]consoleParam{orgParam()}, params...)
}

func withSwarm(params ...consoleParam) []consoleParam {
	return append([]consoleParam{orgParam(), swarmParam()}, params...)
}

// optionalBool is a tri-state flag: unset, true or false.
type optionalBool struct {
	set   bool
	value bool
}

func (b *optionalBool) String() string {
	if b == nil || !b.set {
		return ""
	}
	return strconv.FormatBool(b.value)
}

func (b *optionalBool) Set(raw string) error {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "true", "on", "yes", "1":
		b.value = true
	case "false", "off", "no", "0":
		b.value = false
	default:
		return fmt.Errorf("invalid boolean %q (use true or false)", raw)
	}
	b.set = true
	return nil
}

func (b *optionalBool) IsBoolFlag() bool { return true }

func (rt runtime) console(group string, args []string) int {
	spec := consoleGroups()[group]
	words := leadingWords(args)
	if len(words) == 0 || words[0] == "help" {
		data := consoleGroupHelpData(group, spec)
		if len(words) == 0 {
			return output.RenderError(rt.stderr, rt.fallbackOutputOptions(args), output.Usage(
				"missing_"+strings.ReplaceAll(group, "-", "_")+"_command",
				"Run bft "+group+" <command>; see bft "+group+" help.",
				map[string]any{"supported": data["commands"]},
			))
		}
		return rt.render(rt.fallbackOutputOptions(args), data, func() string { return consoleGroupHelpText(group, spec) }, output.ExitOK)
	}
	var match *consoleCommand
	matched := 0
	for i := range spec.Commands {
		nameWords := strings.Fields(spec.Commands[i].Name)
		if len(nameWords) > len(words) || len(nameWords) <= matched {
			continue
		}
		if strings.Join(words[:len(nameWords)], " ") == spec.Commands[i].Name {
			match = &spec.Commands[i]
			matched = len(nameWords)
		}
	}
	if match == nil {
		return output.RenderError(rt.stderr, rt.fallbackOutputOptions(args), output.Usage(
			"unknown_"+strings.ReplaceAll(group, "-", "_")+"_command",
			"Unknown command: bft "+group+" "+strings.Join(words, " ")+".",
			map[string]any{"command": strings.Join(words, " "), "supported": consoleGroupHelpData(group, spec)["commands"]},
		))
	}
	command := *match
	command.Group = group
	return rt.runConsoleCommand(command, args[matched:])
}

// leadingWords returns the positional words before the first flag.
func leadingWords(args []string) []string {
	words := []string{}
	for _, arg := range args {
		if strings.HasPrefix(arg, "-") {
			break
		}
		words = append(words, arg)
	}
	return words
}

type consoleFlags struct {
	strings map[string]*string
	bools   map[string]*optionalBool
	body    *string
	out     *string
	query   *stringList
	confirm *bool
}

func (rt runtime) runConsoleCommand(command consoleCommand, args []string) int {
	fs, opts := rt.newFlagSet("bft " + command.fullName())
	flags := consoleFlags{strings: map[string]*string{}, bools: map[string]*optionalBool{}}
	for _, param := range command.Params {
		if param.Kind == kindBool {
			value := &optionalBool{}
			flags.bools[param.Flag] = value
			fs.Var(value, param.Flag, param.Help)
			for _, alias := range param.Aliases {
				fs.Var(value, alias, "alias for --"+param.Flag)
			}
			continue
		}
		value := new(string)
		flags.strings[param.Flag] = value
		fs.StringVar(value, param.Flag, "", param.Help)
		for _, alias := range param.Aliases {
			fs.StringVar(value, alias, "", "alias for --"+param.Flag)
		}
	}
	flags.query = &stringList{}
	fs.Var(flags.query, "param", "extra query parameter k=v (repeatable)")
	if command.Body {
		flags.body = fs.String("body", "", "request body: inline JSON, @file, or - for stdin")
	}
	if command.Download {
		flags.out = fs.String("out", "", "write the downloaded body to this file")
	}
	if command.mutates() {
		flags.confirm = fs.Bool("confirm-mutating", false, "confirm this write")
	}
	if err := parse(fs, args, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}

	path, query, body, buildErr := rt.buildConsoleRequest(command, flags)
	if buildErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), buildErr)
	}
	if command.mutates() && !*flags.confirm {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage("confirm_mutating_required", "Pass --confirm-mutating after reviewing this "+command.Method+" "+path+" request.", map[string]any{
			"command": strings.ReplaceAll(command.fullName(), " ", "."),
			"method":  command.Method,
			"path":    path,
		}))
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if command.Download {
		api.HTTPClient.Timeout = downloadTimeout
	}
	var requestBody any
	if body != nil {
		requestBody = body
	}
	resp, apiErr := api.Request(context.Background(), command.Method, path, query, requestBody)
	if apiErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
	}
	out := ""
	if flags.out != nil {
		out = *flags.out
	}
	return rt.renderAPIResponse(opts, resp, command.Extract, out)
}

func (rt runtime) buildConsoleRequest(command consoleCommand, flags consoleFlags) (string, url.Values, map[string]any, output.Error) {
	query := url.Values{}
	var body map[string]any
	pathValues := map[string]string{}

	if command.Body && strings.TrimSpace(*flags.body) != "" {
		raw, err := rt.readBodyInput(*flags.body)
		if err.ExitCode != 0 {
			return "", nil, nil, err
		}
		var parsed any
		if jsonErr := json.Unmarshal(raw, &parsed); jsonErr != nil {
			return "", nil, nil, output.Usage("invalid_body", "Pass --body as a JSON object.", map[string]any{"reason": jsonErr.Error()})
		}
		object, ok := parsed.(map[string]any)
		if !ok {
			return "", nil, nil, output.Usage("invalid_body", "Pass --body as a JSON object.", nil)
		}
		body = object
	} else if command.BodyRequired {
		return "", nil, nil, output.Usage("missing_body", "Pass --body with the JSON request body (inline, @file, or - for stdin).", map[string]any{"flag": "--body"})
	}
	if len(command.Fixed) > 0 {
		if body == nil {
			body = map[string]any{}
		}
		for key, value := range command.Fixed {
			body[key] = value
		}
	}

	for _, param := range command.Params {
		var value any
		present := false
		if param.Kind == kindBool {
			if flag := flags.bools[param.Flag]; flag.set {
				value, present = flag.value, true
			}
		} else if raw := strings.TrimSpace(*flags.strings[param.Flag]); raw != "" {
			present = true
			if len(param.Choices) > 0 && !containsString(param.Choices, raw) {
				return "", nil, nil, output.Usage("invalid_"+strings.ReplaceAll(param.Flag, "-", "_"), "Pass --"+param.Flag+" as one of: "+strings.Join(param.Choices, ", ")+".", map[string]any{"flag": "--" + param.Flag, "value": raw, "supported": param.Choices})
			}
			switch param.Kind {
			case kindNumber:
				if number, err := strconv.ParseInt(raw, 10, 64); err == nil {
					value = number
				} else {
					value = raw
				}
			case kindJSON:
				var parsed any
				if err := json.Unmarshal([]byte(raw), &parsed); err != nil {
					return "", nil, nil, output.Usage("invalid_"+strings.ReplaceAll(param.Flag, "-", "_"), "Pass --"+param.Flag+" as JSON.", map[string]any{"flag": "--" + param.Flag, "reason": err.Error()})
				}
				value = parsed
			case kindList:
				items := []any{}
				for _, item := range strings.Split(raw, ",") {
					if item = strings.TrimSpace(item); item != "" {
						items = append(items, item)
					}
				}
				value = items
			default:
				value = raw
			}
		}
		if !present {
			if param.Required {
				return "", nil, nil, require(param.Flag, "")
			}
			continue
		}
		switch param.In {
		case inPath:
			text := fmt.Sprint(value)
			if err := validatePathSegment(param.Flag, text); err.ExitCode != 0 {
				return "", nil, nil, err
			}
			pathValues[param.Field] = text
		case inQuery:
			query.Set(param.Field, fmt.Sprint(value))
		case inBody:
			if body == nil {
				body = map[string]any{}
			}
			body[param.Field] = value
		}
	}
	for _, pair := range *flags.query {
		key, value, ok := strings.Cut(pair, "=")
		if !ok || strings.TrimSpace(key) == "" {
			return "", nil, nil, output.Usage("invalid_param", "Pass --param as key=value.", map[string]any{"param": pair})
		}
		query.Add(strings.TrimSpace(key), value)
	}
	if command.mutates() && command.Method != http.MethodDelete && body == nil {
		body = map[string]any{}
	}
	if command.Validate != nil {
		if err := command.Validate(body); err.ExitCode != 0 {
			return "", nil, nil, err
		}
	}

	path := command.Path
	for field, value := range pathValues {
		path = strings.ReplaceAll(path, "{"+field+"}", url.PathEscape(value))
	}
	if strings.Contains(path, "{") {
		return "", nil, nil, output.Error{ExitCode: output.ExitSoftware, Code: "unresolved_path", Message: "Command path has an unresolved parameter.", Details: map[string]any{"path": path}}
	}
	return dashboardAPIPrefix + path, query, body, output.Error{}
}

// validatePathSegment rejects a path parameter that could leave its segment.
func validatePathSegment(flagName, value string) output.Error {
	if value == "." || value == ".." || strings.ContainsAny(value, "/\\?#") || strings.ContainsRune(value, 0) {
		return output.Usage("invalid_"+strings.ReplaceAll(flagName, "-", "_"), "Pass --"+flagName+" as one id or slug, without /, \\, ?, # or dot segments.", map[string]any{"flag": "--" + flagName, "value": value})
	}
	return output.Error{}
}

func (rt runtime) readBodyInput(value string) ([]byte, output.Error) {
	value = strings.TrimSpace(value)
	var reader io.Reader
	source := "inline"
	switch {
	case value == "-":
		if rt.stdin == nil {
			return nil, output.Usage("missing_stdin", "No stdin is available for --body -.", nil)
		}
		reader, source = rt.stdin, "stdin"
	case strings.HasPrefix(value, "@"):
		path := strings.TrimPrefix(value, "@")
		file, err := os.Open(path)
		if err != nil {
			return nil, output.Usage("body_file_unreadable", "Could not read the --body file.", map[string]any{"path": path, "reason": err.Error()})
		}
		defer file.Close()
		reader, source = file, "file"
	default:
		return []byte(value), output.Error{}
	}
	raw, err := io.ReadAll(io.LimitReader(reader, maxBodyInputBytes+1))
	if err != nil {
		return nil, output.Usage("body_unreadable", "Could not read the request body.", map[string]any{"source": source, "reason": err.Error()})
	}
	if len(raw) > maxBodyInputBytes {
		return nil, output.Usage("body_too_large", "The request body is larger than the CLI sends.", map[string]any{"source": source, "max_bytes": maxBodyInputBytes})
	}
	return raw, output.Error{}
}

// renderAPIResponse prints one dashboard API answer. JSON data renders in
// the normal envelope. A download (CSV) prints as is in text mode, goes to
// --out when given, and otherwise renders as {content_type, body} in JSON.
func (rt runtime) renderAPIResponse(opts *commonOptions, resp client.Response, extract []string, out string) int {
	outputOpts := opts.outputOptions()
	if strings.TrimSpace(out) != "" {
		content := resp.Raw
		if content == nil && resp.Data != nil {
			encoded, err := json.MarshalIndent(resp.Data, "", "  ")
			if err != nil {
				return output.RenderError(rt.stderr, outputOpts, output.Error{ExitCode: output.ExitSoftware, Code: "json_encode_failed", Message: "Could not encode the response.", Details: map[string]any{"reason": err.Error()}})
			}
			content = append(encoded, '\n')
		}
		if err := os.WriteFile(out, content, 0o600); err != nil {
			return output.RenderError(rt.stderr, outputOpts, output.Usage("out_file_unwritable", "Could not write the --out file.", map[string]any{"path": out, "reason": err.Error()}))
		}
		data := map[string]any{"path": out, "bytes": len(content), "content_type": resp.ContentType, "http_status": resp.Status}
		if limit := resp.Header.Get("X-Billing-Usage-Export-Row-Limit"); limit != "" {
			data["row_limit"] = limit
		}
		return rt.render(outputOpts, data, func() string { return fmt.Sprintf("Wrote %d bytes to %s.\n", len(content), out) }, output.ExitOK)
	}
	if resp.Raw != nil {
		if !outputOpts.JSON {
			_, _ = rt.stdout.Write(resp.Raw)
			return output.ExitOK
		}
		data := map[string]any{"content_type": resp.ContentType, "http_status": resp.Status, "body": string(resp.Raw)}
		if limit := resp.Header.Get("X-Billing-Usage-Export-Row-Limit"); limit != "" {
			data["row_limit"] = limit
		}
		return rt.render(outputOpts, data, nil, output.ExitOK)
	}
	if !resp.JSON() {
		data := map[string]any{"http_status": resp.Status, "empty": true}
		return rt.render(outputOpts, data, func() string { return fmt.Sprintf("Done (HTTP %d).\n", resp.Status) }, output.ExitOK)
	}
	data := resp.Data
	if len(extract) > 0 {
		data = output.ProjectFields(data, extract)
	}
	return rt.render(outputOpts, data, func() string { return prettyJSON(data) }, output.ExitOK)
}

func prettyJSON(value any) string {
	encoded, err := json.MarshalIndent(output.Redact(value), "", "  ")
	if err != nil {
		return fmt.Sprint(value) + "\n"
	}
	return string(encoded) + "\n"
}

func containsString(values []string, value string) bool {
	for _, item := range values {
		if item == value {
			return true
		}
	}
	return false
}

func consoleCommandFlags(command consoleCommand) []string {
	flags := []string{}
	for _, param := range command.Params {
		label := "--" + param.Flag
		if param.Kind != kindBool {
			label += " <" + strings.ReplaceAll(param.Flag, "-", "_") + ">"
		}
		if !param.Required {
			label = "[" + label + "]"
		}
		flags = append(flags, label)
	}
	if command.Body {
		if command.BodyRequired {
			flags = append(flags, "--body <json|@file|->")
		} else {
			flags = append(flags, "[--body <json|@file|->]")
		}
	}
	if command.Download {
		flags = append(flags, "[--out <file>]")
	}
	if command.mutates() {
		flags = append(flags, "--confirm-mutating")
	}
	return flags
}

func consoleCommandExample(command consoleCommand) string {
	if command.Example != "" {
		return command.Example
	}
	parts := []string{"bft", command.Group, command.Name}
	for _, param := range command.Params {
		if !param.Required {
			continue
		}
		if param.Kind == kindBool {
			parts = append(parts, "--"+param.Flag+"=true")
			continue
		}
		parts = append(parts, "--"+param.Flag, exampleValue(param))
	}
	if command.BodyRequired {
		parts = append(parts, "--body", "@payload.json")
	}
	if command.mutates() {
		parts = append(parts, "--confirm-mutating")
	}
	return strings.Join(append(parts, "--json"), " ")
}

func exampleValue(param consoleParam) string {
	if len(param.Choices) > 0 {
		return param.Choices[0]
	}
	switch param.Flag {
	case "org":
		return "acme"
	case "swarm":
		return "<swarm_uuid>"
	default:
		return "<" + strings.ReplaceAll(param.Flag, "-", "_") + ">"
	}
}

func consoleSchemaEntry(command consoleCommand) map[string]any {
	params := []map[string]any{}
	for _, param := range command.Params {
		entry := map[string]any{"flag": "--" + param.Flag, "field": param.Field, "in": [...]string{"path", "query", "body"}[param.In], "required": param.Required}
		if len(param.Aliases) > 0 {
			aliases := []string{}
			for _, alias := range param.Aliases {
				aliases = append(aliases, "--"+alias)
			}
			entry["aliases"] = aliases
		}
		if len(param.Choices) > 0 {
			entry["choices"] = param.Choices
		}
		params = append(params, entry)
	}
	entry := map[string]any{
		"name":    command.fullName(),
		"example": consoleCommandExample(command),
		"mutates": command.mutates(),
		"method":  command.Method,
		"path":    dashboardAPIPrefix + command.Path,
		"summary": command.Summary,
		"params":  params,
	}
	if command.mutates() {
		entry["requires_confirm"] = true
	}
	if command.Body {
		entry["body"] = map[string]any{"accepted": true, "required": command.BodyRequired, "forms": []string{"inline JSON", "@file", "- (stdin)"}}
	}
	if command.Note != "" {
		entry["note"] = command.Note
	}
	return entry
}

func consoleGroupHelpData(group string, spec consoleGroup) map[string]any {
	commands := []map[string]any{}
	for _, command := range spec.Commands {
		command.Group = group
		commands = append(commands, map[string]any{
			"name":    command.fullName(),
			"method":  command.Method,
			"path":    dashboardAPIPrefix + command.Path,
			"summary": command.Summary,
			"usage":   "bft " + command.fullName() + " " + strings.Join(consoleCommandFlags(command), " "),
			"mutates": command.mutates(),
		})
	}
	return map[string]any{"mode": "console_help", "group": group, "summary": spec.Summary, "commands": commands}
}

func consoleGroupHelpText(group string, spec consoleGroup) string {
	lines := []string{"bft " + group + ": " + spec.Summary, ""}
	for _, command := range spec.Commands {
		command.Group = group
		lines = append(lines, "  bft "+command.fullName()+" "+strings.Join(consoleCommandFlags(command), " "))
		lines = append(lines, "      "+command.Method+" "+dashboardAPIPrefix+command.Path+" - "+command.Summary)
	}
	lines = append(lines, "", "Writes need --confirm-mutating. Add --json for the machine-readable result.")
	return strings.Join(lines, "\n") + "\n"
}

// consoleHelpSection is the console part of bft help.
func consoleHelpSection() string {
	lines := []string{"Console (dashboard API, same login):"}
	for _, name := range consoleGroupNames() {
		lines = append(lines, fmt.Sprintf("  bft %-12s %s", name, consoleGroups()[name].Summary))
	}
	lines = append(lines,
		"  bft <group> help     list one group's commands, routes and flags",
		"  bft api GET overview --org acme --json",
		"  bft api PATCH /orgs/acme/settings/general --body '{\"name\":\"Acme\"}' --confirm-mutating --json",
	)
	return strings.Join(lines, "\n") + "\n"
}

func consoleCompletionWords() []string {
	seen := map[string]bool{"api": true}
	words := []string{"api", "--body", "--query", "--param", "--out", "--swarm"}
	for _, command := range allConsoleCommands() {
		for _, word := range append([]string{command.Group}, strings.Fields(command.Name)...) {
			if !seen[word] {
				seen[word] = true
				words = append(words, word)
			}
		}
		for _, param := range command.Params {
			flagName := "--" + param.Flag
			if !seen[flagName] {
				seen[flagName] = true
				words = append(words, flagName)
			}
		}
	}
	return words
}

// flagTakesValue reports whether a parsed flag set expects a value for arg.
func flagTakesValue(fs *flag.FlagSet, arg string) bool {
	name := strings.TrimLeft(strings.SplitN(arg, "=", 2)[0], "-")
	defined := fs.Lookup(name)
	if defined == nil {
		return false
	}
	if boolFlag, ok := defined.Value.(interface{ IsBoolFlag() bool }); ok && boolFlag.IsBoolFlag() {
		return false
	}
	return true
}
