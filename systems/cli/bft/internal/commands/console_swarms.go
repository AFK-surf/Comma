package commands

import (
	"net/http"

	"github.com/AFK-surf/comma/systems/cli/bft/internal/output"
)

// departmentChoice turns --clear into an explicit null department_id and
// refuses a request that names neither, which the server would read as clear.
func departmentChoice(body map[string]any) output.Error {
	clear, _ := body["clear"].(bool)
	delete(body, "clear")
	_, hasDepartment := body["department_id"]
	switch {
	case clear && hasDepartment:
		return output.Usage("conflicting_department", "Pass either --department or --clear, not both.", nil)
	case clear:
		body["department_id"] = nil
	case !hasDepartment:
		return output.Usage("missing_department", "Pass --department <id>, or --clear to remove the Swarm from its department.", map[string]any{"flag": "--department"})
	}
	return output.Error{}
}

func swarmCommands() []consoleCommand {
	const keepalive = "/orgs/{org}/projects/{swarm}/tasks/{task}/keepalive"
	task := pathParam("task", "task", "Task conversation id")
	return []consoleCommand{
		{Name: "list", Method: http.MethodGet, Path: "/orgs/{org}/projects", Summary: "Agent Swarms with departments and the viewer's rights.", Params: withOrg(queryParam("query", "query", "name filter"), cursorParam())},
		{Name: "create", Method: http.MethodPost, Path: "/orgs/{org}/projects", Summary: "Create an Agent Swarm.", Params: withOrg(
			consoleParam{Flag: "name", Field: "name", In: inBody, Required: true, Help: "Swarm name"},
			bodyParam("slug", "slug", kindString, "Swarm slug"),
			bodyParam("department", "department_id", kindString, "department id"),
			consoleParam{Flag: "kind", Field: "kind", In: inBody, Choices: []string{"standard", "cxo", "privacy"}, Help: "Swarm kind; cxo and privacy are owner-only"},
		)},
		{Name: "overview", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/overview", Summary: "One Swarm's overview.", Params: withSwarm()},
		{Name: "settings get", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/settings", Summary: "One Swarm's settings and access.", Params: withSwarm()},
		{Name: "settings update", Method: http.MethodPatch, Path: "/orgs/{org}/projects/{swarm}/settings", Summary: "Rename the Swarm (Swarm admins).", Params: withSwarm(
			consoleParam{Flag: "name", Field: "name", In: inBody, Required: true, Help: "new Swarm name"},
		)},
		{Name: "settings department", Method: http.MethodPut, Path: "/orgs/{org}/projects/{swarm}/settings/department", Summary: "Move the Swarm to a department (--department) or out of any department (--clear).", Params: withSwarm(
			bodyParam("department", "department_id", kindString, "department id"),
			bodyParam("clear", "clear", kindBool, "remove the Swarm from its department"),
		), Validate: departmentChoice, Example: "bft swarms settings department --org acme --swarm <swarm_uuid> --department <department_id> --confirm-mutating --json", Note: "The server clears the department when department_id is absent, so the CLI needs exactly one of --department or --clear."},
		{Name: "settings search-grants", Method: http.MethodPut, Path: "/orgs/{org}/projects/{swarm}/settings/search-grants", Summary: "Replace the Swarm's cross-Swarm search targets (and optionally its department).", Params: withSwarm(
			consoleParam{Flag: "targets", Field: "targets", In: inBody, Kind: kindJSON, Required: true, Help: "all search targets as a JSON array; [] removes every grant"},
			bodyParam("department", "department_id", kindString, "also move the Swarm to this department"),
		), Note: "targets replaces every explicit grant. Each target is {\"kind\":\"department\",\"id\":\"<uuid>\"}, {\"kind\":\"project\",\"id\":\"<uuid>\"} or {\"kind\":\"all_departments\"}.",
			Example: "bft swarms settings search-grants --org acme --swarm <swarm_uuid> --targets '[{\"kind\":\"department\",\"id\":\"<department_uuid>\"}]' --confirm-mutating --json"},
		{Name: "governance get", Method: http.MethodGet, Path: "/orgs/{org}/settings/swarm-governance", Summary: "The organization's strict Swarm governance switch.", Params: withOrg()},
		{Name: "governance update", Method: http.MethodPut, Path: "/orgs/{org}/settings/swarm-governance", Summary: "Turn strict Swarm governance on or off (owners).", Params: withOrg(
			consoleParam{Flag: "strict", Field: "strict_swarm_governance", In: inBody, Kind: kindBool, Required: true, Help: "strict governance on or off"},
		), Example: "bft swarms governance update --org acme --strict=true --confirm-mutating --json"},
		{Name: "stillfail", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/stillfail", Summary: "The Swarm's still.fail link, stations and usage.", Params: withSwarm(queryParam("device", "device_id", "device filter"))},
		{Name: "skills", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/skills", Summary: "The Swarm's skills.", Params: withSwarm()},
		{Name: "plugins", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/plugins", Summary: "The Swarm's plugins.", Params: withSwarm()},
		{Name: "connections", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/connections", Summary: "The Swarm's messaging channels and accounts.", Params: withSwarm()},
		{Name: "tasks keepalive status", Method: http.MethodGet, Path: keepalive, Summary: "Read a Task's always-on status and organization seat usage.", Params: withSwarm(task)},
		{Name: "tasks keepalive set", Method: http.MethodPut, Path: keepalive, Summary: "Turn on or renew a Task's always-on lease (Swarm managers).", Fixed: map[string]any{"days": int64(7)}, Validate: validateKeepaliveDays, Params: withSwarm(
			task,
			consoleParam{Flag: "days", Field: "days", In: inBody, Kind: kindNumber, Help: "lease duration in days, 1 to 30 (default 7)"},
		)},
		{Name: "tasks keepalive release", Method: http.MethodDelete, Path: keepalive, Summary: "Release a Task's always-on lease (Swarm managers).", Params: withSwarm(task)},
		{Name: "tasks", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/tasks", Summary: "One page of the Swarm's tasks.", Params: withSwarm(cursorParam())},
		{Name: "access", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/access", Summary: "Who can use the Swarm.", Params: withSwarm()},
	}
}

func validateKeepaliveDays(body map[string]any) output.Error {
	days, ok := body["days"].(int64)
	if !ok || days < 1 || days > 30 {
		return output.Usage("invalid_days", "Pass --days as a whole number from 1 to 30.", nil)
	}
	return output.Error{}
}
