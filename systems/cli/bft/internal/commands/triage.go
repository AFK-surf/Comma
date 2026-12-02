package commands

import (
	"context"
	"fmt"
	"strings"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

var validTriageProviders = map[string]bool{
	"slack":    true,
	"feishu":   true,
	"lark":     true,
	"telegram": true,
}

func (rt runtime) triage(args []string) int {
	if len(args) == 0 {
		return output.RenderError(rt.stderr, rt.defaultOutputOptions(), output.Usage(
			"missing_triage_command",
			"Run bft triage status, chats, enable, disable, add, pause, resume, or timeline.",
			nil,
		))
	}
	switch args[0] {
	case "status":
		return rt.triageStatus(args[1:])
	case "chats":
		return rt.triageChats(args[1:])
	case "enable":
		return rt.triageSetSource(true, args[1:])
	case "disable":
		return rt.triageSetSource(false, args[1:])
	case "add":
		return rt.triageAddChats(args[1:])
	case "pause":
		return rt.triageSetChat(false, args[1:])
	case "resume":
		return rt.triageSetChat(true, args[1:])
	case "timeline":
		return rt.triageTimeline(args[1:])
	}
	return output.RenderError(rt.stderr, rt.fallbackOutputOptions(args), output.Usage(
		"unknown_triage_command",
		"Unknown triage command.",
		map[string]any{"command": args[0]},
	))
}

func (rt runtime) triageStatus(args []string) int {
	fs, opts := rt.newFlagSet("bft triage status")
	org := fs.String("org", "", "org id or slug")
	project := fs.String("project", "", "project id or slug (optional)")
	provider := fs.String("provider", "", "filter by provider: slack, feishu, lark, telegram")
	if err := parse(fs, args, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := require("org", *org); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	normalizedProvider, err := validateTriageProvider(*provider, false)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	query := map[string]string{"org": *org}
	if strings.TrimSpace(*project) != "" {
		query["project"] = strings.TrimSpace(*project)
	}
	if normalizedProvider != "" {
		query["provider"] = normalizedProvider
	}
	data, apiErr := api.Get(context.Background(), "/v1/cli/triage/status", query)
	if apiErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
	}
	return rt.render(opts.outputOptions(), data, func() string { return triageStatusText(data) }, output.ExitOK)
}

func (rt runtime) triageChats(args []string) int {
	fs, opts := rt.newFlagSet("bft triage chats")
	org := fs.String("org", "", "org id or slug")
	project := fs.String("project", "", "project id or slug")
	agent := fs.String("agent", "", "router agent id (optional when --project is set)")
	provider := fs.String("provider", "", "provider: slack, feishu, lark, telegram")
	connect := fs.String("connect", "", "connect id (optional when the swarm has one source for this provider)")
	chatID := fs.String("id", "", "specific chat id to look up (for Telegram)")
	cursor := fs.String("cursor", "", "pagination cursor (for Slack)")
	if err := parse(fs, args, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := require("org", *org); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := requireTriageTarget(*project, *agent); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	normalizedProvider, err := validateTriageProvider(*provider, true)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	query := map[string]string{"org": *org, "provider": normalizedProvider}
	if strings.TrimSpace(*project) != "" {
		query["project"] = strings.TrimSpace(*project)
	}
	if strings.TrimSpace(*agent) != "" {
		query["agent"] = strings.TrimSpace(*agent)
	}
	if strings.TrimSpace(*connect) != "" {
		query["connect_id"] = strings.TrimSpace(*connect)
	}
	if strings.TrimSpace(*chatID) != "" {
		query["id"] = strings.TrimSpace(*chatID)
	}
	if strings.TrimSpace(*cursor) != "" {
		query["cursor"] = strings.TrimSpace(*cursor)
	}
	data, apiErr := api.Get(context.Background(), "/v1/cli/triage/chats", query)
	if apiErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
	}
	return rt.render(opts.outputOptions(), data, func() string { return triageChatsText(data) }, output.ExitOK)
}

func (rt runtime) triageSetSource(enabled bool, args []string) int {
	action := "enable"
	if !enabled {
		action = "disable"
	}
	fs, opts := rt.newFlagSet("bft triage " + action)
	org := fs.String("org", "", "org id or slug")
	project := fs.String("project", "", "project id or slug")
	agent := fs.String("agent", "", "router agent id (optional when --project is set)")
	provider := fs.String("provider", "", "provider: slack, feishu, lark, telegram")
	connect := fs.String("connect", "", "connect id (optional when the swarm has one source for this provider)")
	confirm := fs.Bool("confirm-mutating", false, "confirm mutating write")
	if err := parse(fs, args, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := require("org", *org); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := requireTriageTarget(*project, *agent); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	normalizedProvider, err := validateTriageProvider(*provider, true)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if !*confirm {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage(
			"confirm_mutating_required",
			"Pass --confirm-mutating to "+action+" triage monitoring.",
			map[string]any{"command": "triage." + action},
		))
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	body := map[string]any{
		"org":      *org,
		"provider": normalizedProvider,
		"enabled":  enabled,
	}
	if strings.TrimSpace(*project) != "" {
		body["project"] = strings.TrimSpace(*project)
	}
	if strings.TrimSpace(*agent) != "" {
		body["agent"] = strings.TrimSpace(*agent)
	}
	if strings.TrimSpace(*connect) != "" {
		body["connect_id"] = strings.TrimSpace(*connect)
	}
	data, apiErr := api.Post(context.Background(), "/v1/cli/triage/source", body)
	if apiErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
	}
	return rt.render(opts.outputOptions(), data, func() string { return triageMutationText(data) }, output.ExitOK)
}

func (rt runtime) triageAddChats(args []string) int {
	fs, opts := rt.newFlagSet("bft triage add")
	org := fs.String("org", "", "org id or slug")
	project := fs.String("project", "", "project id or slug")
	agent := fs.String("agent", "", "router agent id (optional when --project is set)")
	provider := fs.String("provider", "", "provider: slack, feishu, lark, telegram")
	connect := fs.String("connect", "", "connect id (optional when the swarm has one source for this provider)")
	var chats stringList
	fs.Var(&chats, "chat", "chat or channel id to watch (optional id=name form); repeat for multiple")
	confirm := fs.Bool("confirm-mutating", false, "confirm mutating write")
	if err := parse(fs, args, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := require("org", *org); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := requireTriageTarget(*project, *agent); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	normalizedProvider, err := validateTriageProvider(*provider, true)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	places := parseTriagePlaces(chats)
	if len(places) == 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage(
			"missing_chat",
			"Pass at least one --chat <id> to add to triage.",
			map[string]any{"flag": "--chat"},
		))
	}
	if !*confirm {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage(
			"confirm_mutating_required",
			"Pass --confirm-mutating to add watched triage chats.",
			map[string]any{"command": "triage.add"},
		))
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	body := map[string]any{
		"org":      *org,
		"provider": normalizedProvider,
		"places":   places,
	}
	if strings.TrimSpace(*project) != "" {
		body["project"] = strings.TrimSpace(*project)
	}
	if strings.TrimSpace(*agent) != "" {
		body["agent"] = strings.TrimSpace(*agent)
	}
	if strings.TrimSpace(*connect) != "" {
		body["connect_id"] = strings.TrimSpace(*connect)
	}
	data, apiErr := api.Post(context.Background(), "/v1/cli/triage/chats/add", body)
	if apiErr.ExitCode != 0 {
		code := output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
		if !opts.outputOptions().JSON {
			if summary := formatAddErrorDetails(apiErr.Details); summary != "" {
				fmt.Fprint(rt.stderr, summary)
			}
		}
		return code
	}
	return rt.render(opts.outputOptions(), data, func() string { return triageMutationText(data) }, output.ExitOK)
}

func (rt runtime) triageSetChat(enabled bool, args []string) int {
	action := "resume"
	if !enabled {
		action = "pause"
	}
	fs, opts := rt.newFlagSet("bft triage " + action)
	org := fs.String("org", "", "org id or slug")
	project := fs.String("project", "", "project id or slug")
	agent := fs.String("agent", "", "router agent id (optional when --project is set)")
	provider := fs.String("provider", "", "provider: slack, feishu, lark, telegram")
	connect := fs.String("connect", "", "connect id (optional when the swarm has one source for this provider)")
	chat := fs.String("chat", "", "watched chat or channel id")
	confirm := fs.Bool("confirm-mutating", false, "confirm mutating write")
	if err := parse(fs, args, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := require("org", *org); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := requireTriageTarget(*project, *agent); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	normalizedProvider, err := validateTriageProvider(*provider, true)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := require("chat", *chat); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if !*confirm {
		return output.RenderError(rt.stderr, opts.outputOptions(), output.Usage(
			"confirm_mutating_required",
			"Pass --confirm-mutating to "+action+" a watched triage chat.",
			map[string]any{"command": "triage." + action},
		))
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	body := map[string]any{
		"org":      *org,
		"provider": normalizedProvider,
		"id":       strings.TrimSpace(*chat),
		"enabled":  enabled,
	}
	if strings.TrimSpace(*project) != "" {
		body["project"] = strings.TrimSpace(*project)
	}
	if strings.TrimSpace(*agent) != "" {
		body["agent"] = strings.TrimSpace(*agent)
	}
	if strings.TrimSpace(*connect) != "" {
		body["connect_id"] = strings.TrimSpace(*connect)
	}
	data, apiErr := api.Post(context.Background(), "/v1/cli/triage/chat", body)
	if apiErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
	}
	return rt.render(opts.outputOptions(), data, func() string { return triageMutationText(data) }, output.ExitOK)
}

func (rt runtime) triageTimeline(args []string) int {
	fs, opts := rt.newFlagSet("bft triage timeline")
	org := fs.String("org", "", "org id or slug")
	project := fs.String("project", "", "project id or slug")
	agent := fs.String("agent", "", "router agent id (optional when --project is set)")
	provider := fs.String("provider", "", "filter by provider: slack, feishu, lark, telegram")
	kind := fs.String("kind", "", "filter by decision kind (reply, reaction, silence, delegate [group], investigation [slack])")
	chat := fs.String("chat", "", "filter by chat or channel id")
	cursor := fs.String("cursor", "", "pagination cursor (requires --provider)")
	if err := parse(fs, args, opts); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := require("org", *org); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	if err := requireTriageTarget(*project, *agent); err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	normalizedProvider, err := validateTriageProvider(*provider, false)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	api, err := rt.apiClient(opts)
	if err.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), err)
	}
	query := map[string]string{"org": *org}
	if strings.TrimSpace(*project) != "" {
		query["project"] = strings.TrimSpace(*project)
	}
	if strings.TrimSpace(*agent) != "" {
		query["agent"] = strings.TrimSpace(*agent)
	}
	if normalizedProvider != "" {
		query["provider"] = normalizedProvider
	}
	if strings.TrimSpace(*kind) != "" {
		query["kind"] = strings.TrimSpace(*kind)
	}
	if strings.TrimSpace(*chat) != "" {
		query["place"] = strings.TrimSpace(*chat)
	}
	if strings.TrimSpace(*cursor) != "" {
		query["cursor"] = strings.TrimSpace(*cursor)
	}
	data, apiErr := api.Get(context.Background(), "/v1/cli/triage/timeline", query)
	if apiErr.ExitCode != 0 {
		return output.RenderError(rt.stderr, opts.outputOptions(), apiErr)
	}
	return rt.render(opts.outputOptions(), data, func() string { return triageTimelineText(data) }, output.ExitOK)
}

func requireTriageTarget(project, agent string) output.Error {
	if strings.TrimSpace(project) == "" && strings.TrimSpace(agent) == "" {
		return output.Usage("missing_project", "Pass --project <project-id-or-slug> or --agent <agent-id>.", map[string]any{"flag": "--project"})
	}
	return output.Error{}
}

func validateTriageProvider(raw string, required bool) (string, output.Error) {
	trimmed := strings.ToLower(strings.TrimSpace(raw))
	if trimmed == "" {
		if required {
			return "", output.Usage("missing_provider", "Pass --provider slack, feishu, lark, or telegram.", map[string]any{"flag": "--provider"})
		}
		return "", output.Error{}
	}
	if !validTriageProviders[trimmed] {
		return "", output.Usage("invalid_provider", "Unsupported triage provider: "+raw+". Use slack, feishu, lark, or telegram.", map[string]any{"provider": raw})
	}
	return trimmed, output.Error{}
}

func parseTriagePlaces(values []string) []map[string]any {
	places := make([]map[string]any, 0, len(values))
	for _, raw := range values {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		id, name, hasName := strings.Cut(raw, "=")
		id = strings.TrimSpace(id)
		if id == "" {
			continue
		}
		place := map[string]any{"id": id}
		if hasName && strings.TrimSpace(name) != "" {
			place["name"] = strings.TrimSpace(name)
		}
		places = append(places, place)
	}
	return places
}

func triageStatusText(data map[string]any) string {
	var lines []string
	if unavail, _ := data["unavailable"].([]any); len(unavail) > 0 {
		names := make([]string, 0, len(unavail))
		for _, item := range unavail {
			if s, ok := item.(string); ok && s != "" {
				names = append(names, s)
			}
		}
		if len(names) > 0 {
			lines = append(lines, "Warning: unavailable="+strings.Join(names, ","))
		}
	}
	swarms, _ := data["swarms"].([]any)
	if len(swarms) == 0 {
		lines = append(lines, "No triage swarms found.")
	}
	for _, rawSwarm := range swarms {
		swarm, _ := rawSwarm.(map[string]any)
		label := firstNonEmpty(stringField(swarm, "project_name"), stringField(swarm, "agent_name"), stringField(swarm, "agent_id"))
		header := fmt.Sprintf("Swarm: %s (agent=%s)", label, stringField(swarm, "agent_id"))
		if swarmState := stringField(swarm, "state"); swarmState == "partial" || swarmState == "unavailable" {
			header += " [" + swarmState + "]"
		}
		lines = append(lines, header)
		sources, _ := swarm["sources"].([]any)
		if len(sources) == 0 {
			if stringField(swarm, "state") == "unavailable" {
				lines = append(lines, "  (triage posture unavailable)")
			} else {
				lines = append(lines, "  (no triage sources)")
			}
			continue
		}
		for _, rawSource := range sources {
			source, _ := rawSource.(map[string]any)
			state := "paused"
			if enabled, _ := source["enabled"].(bool); enabled {
				state = "enabled"
			}
			lines = append(lines, fmt.Sprintf("  - [%s] %s (%s) state=%s",
				stringField(source, "provider"),
				firstNonEmpty(stringField(source, "name"), stringField(source, "connect_id")),
				stringField(source, "connect_id"),
				state,
			))
			places, _ := source["places"].([]any)
			for _, rawPlace := range places {
				place, _ := rawPlace.(map[string]any)
				placeState := "paused"
				if enabled, _ := place["enabled"].(bool); enabled {
					placeState = "active"
				}
				name := stringField(place, "name")
				if name != "" {
					lines = append(lines, fmt.Sprintf("      * %s (%s) [%s]", name, stringField(place, "id"), placeState))
				} else {
					lines = append(lines, fmt.Sprintf("      * %s [%s]", stringField(place, "id"), placeState))
				}
			}
		}
	}
	return strings.Join(lines, "\n") + "\n"
}

func triageChatsText(data map[string]any) string {
	places, _ := data["places"].([]any)
	if len(places) == 0 {
		return "No candidate triage chats found.\n"
	}
	lines := []string{fmt.Sprintf("Candidate %s chats (%s):", stringField(data, "provider"), stringField(data, "connect_id"))}
	for _, rawPlace := range places {
		place, _ := rawPlace.(map[string]any)
		name := stringField(place, "name")
		if name != "" {
			lines = append(lines, fmt.Sprintf("  - %s (%s)", name, stringField(place, "id")))
		} else {
			lines = append(lines, fmt.Sprintf("  - %s", stringField(place, "id")))
		}
	}
	return strings.Join(lines, "\n") + "\n"
}

func triageMutationText(data map[string]any) string {
	var lines []string
	if notice := stringField(data, "notice"); notice != "" {
		lines = append(lines, notice)
	} else {
		lines = append(lines, fmt.Sprintf("Updated %s triage (%s).", stringField(data, "provider"), stringField(data, "connect_id")))
	}
	if summary := formatAddErrorDetails(data); summary != "" {
		return strings.Join(lines, "\n") + "\n" + summary
	}
	return strings.Join(lines, "\n") + "\n"
}

func formatAddErrorDetails(details map[string]any) string {
	if details == nil {
		return ""
	}
	var lines []string
	for _, entry := range []struct {
		key   string
		label string
	}{
		{"added", "Added"},
		{"rejected", "Rejected"},
		{"unconfirmed", "Unconfirmed"},
	} {
		if raw, _ := details[entry.key].([]any); len(raw) > 0 {
			ids := make([]string, 0, len(raw))
			for _, item := range raw {
				if s, ok := item.(string); ok && s != "" {
					ids = append(ids, s)
				}
			}
			if len(ids) > 0 {
				lines = append(lines, entry.label+": "+strings.Join(ids, ", "))
			}
		}
	}
	if len(lines) == 0 {
		return ""
	}
	return strings.Join(lines, "\n") + "\n"
}

func triageTimelineText(data map[string]any) string {
	var lines []string
	if unavail, _ := data["unavailable"].([]any); len(unavail) > 0 {
		names := make([]string, 0, len(unavail))
		for _, item := range unavail {
			if s, ok := item.(string); ok && s != "" {
				names = append(names, s)
			}
		}
		if len(names) > 0 {
			lines = append(lines, "Warning: unavailable="+strings.Join(names, ","))
		}
	}
	items, _ := data["items"].([]any)
	if len(items) == 0 {
		lines = append(lines, "No triage timeline items.")
		return strings.Join(lines, "\n") + "\n"
	}
	for _, rawItem := range items {
		item, _ := rawItem.(map[string]any)
		place, _ := item["place"].(map[string]any)
		placeLabel := firstNonEmpty(stringField(place, "name"), stringField(place, "id"), "-")
		lines = append(lines, fmt.Sprintf("[%s] %s kind=%s state=%s place=%s msgs=%d",
			stringField(item, "provider"),
			stringField(item, "id"),
			firstNonEmpty(stringField(item, "kind"), "-"),
			firstNonEmpty(stringField(item, "state"), "-"),
			placeLabel,
			intField(item, "message_count", 0),
		))
	}
	if truncated, _ := data["truncated"].(bool); truncated && stringField(data, "next_cursor") == "" {
		lines = append(lines, "(more items available; pass --provider to paginate)")
	}
	return strings.Join(lines, "\n") + "\n"
}
