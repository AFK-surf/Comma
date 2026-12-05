package commands

import "net/http"

// billingFilterParams are the BillingAudit filters (BridgeForTeams.BillingAudit.prepare/3).
func billingFilterParams() []consoleParam {
	return []consoleParam{
		queryParam("from", "from", "window start (ISO 8601)"),
		queryParam("to", "to", "window end (ISO 8601)"),
		{Flag: "source", Field: "source", In: inQuery, Choices: []string{"all", "team_workspace", "swarm"}, Help: "usage source"},
		queryParam("member", "member_user_id", "member user id (UUID)"),
		{Flag: "swarm", Aliases: []string{"project"}, Field: "project_id", In: inQuery, Help: "Agent Swarm id (UUID)"},
		queryParam("provider", "provider", "provider text filter"),
		queryParam("model", "model", "model text filter"),
		queryParam("resource-kind", "resource_kind", "resource kind text filter"),
	}
}

func orgCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "overview", Method: http.MethodGet, Path: "/orgs/{org}/overview", Summary: "Organization home summary: Swarms, usage, members, runners, attention items.", Params: withOrg()},
		{Name: "context", Method: http.MethodGet, Path: "/orgs/{org}/context", Summary: "Organization context for the signed-in user.", Params: withOrg()},
		{Name: "health", Method: http.MethodGet, Path: "/orgs/{org}/health", Summary: "Organization health (owner/admin).", Params: withOrg()},
		{Name: "audit", Method: http.MethodGet, Path: "/orgs/{org}/audit", Summary: "One page of the organization audit log (owner/admin).", Params: withOrg(cursorParam())},
		{Name: "sandboxes list", Method: http.MethodGet, Path: "/orgs/{org}/sandboxes/always-on", Summary: "List always-on sandbox seats and leases (owner/admin).", Params: withOrg()},
		{Name: "sandboxes release", Method: http.MethodPost, Path: "/orgs/{org}/sandboxes/always-on/{workload}/release", Summary: "Release a sandbox's always-on leases (owner/admin).", Params: withOrg(
			pathParam("workload", "workload", "sandbox workload id"),
		)},
		{Name: "group-coverage", Method: http.MethodGet, Path: "/orgs/{org}/group-coverage/chats", Summary: "Group chats and which Swarm covers each.", Params: withOrg(
			queryParam("provider", "provider", "provider filter"),
			consoleParam{Flag: "swarm", Aliases: []string{"project"}, Field: "project", In: inQuery, Help: "Agent Swarm filter"},
			queryParam("boundary", "boundary", "coverage boundary filter"),
			cursorParam(),
		)},
		{Name: "group-coverage refresh", Method: http.MethodPost, Path: "/orgs/{org}/group-coverage/refresh", Summary: "Start a group coverage refresh (202).", Params: withOrg()},
		{Name: "settings get", Method: http.MethodGet, Path: "/orgs/{org}/settings/general", Summary: "General organization settings.", Params: withOrg()},
		{Name: "settings update", Method: http.MethodPatch, Path: "/orgs/{org}/settings/general", Summary: "Change name, slug, icon or default_locale.", Body: true, Params: withOrg(
			bodyParam("name", "name", kindString, "organization name"),
			bodyParam("slug", "slug", kindString, "new organization slug"),
			bodyParam("icon", "icon", kindString, "icon"),
			bodyParam("default-locale", "default_locale", kindString, "default locale, for example en or zh"),
		)},
		{Name: "settings task-handoff", Method: http.MethodGet, Path: "/orgs/{org}/settings/task-handoff", Summary: "Task handoff policy.", Params: withOrg()},
		{Name: "settings task-handoff update", Method: http.MethodPut, Path: "/orgs/{org}/settings/task-handoff", Summary: "Replace the task handoff policy.", Body: true, BodyRequired: true, Params: withOrg()},
		{Name: "settings cxo-global-read", Method: http.MethodGet, Path: "/orgs/{org}/settings/cxo-global-read", Summary: "CXO global read switch.", Params: withOrg()},
		{Name: "settings cxo-global-read update", Method: http.MethodPut, Path: "/orgs/{org}/settings/cxo-global-read", Summary: "Turn the CXO global read on or off (owners).", Body: true, Params: withOrg(bodyParam("enabled", "enabled", kindBool, "on or off"))},
		{Name: "billing overview", Method: http.MethodGet, Path: "/orgs/{org}/billing/overview", Summary: "Prepaid balance, auto top-up and payment method.", Params: withOrg()},
		{Name: "billing controls", Method: http.MethodGet, Path: "/orgs/{org}/billing/controls", Summary: "Organization billing controls (owner/admin).", Params: withOrg()},
		{Name: "billing controls update", Method: http.MethodPatch, Path: "/orgs/{org}/billing/controls", Summary: "Change billing controls; the body is the patch.", Body: true, BodyRequired: true, Params: withOrg()},
		{Name: "billing usage-audit", Method: http.MethodGet, Path: "/orgs/{org}/billing/usage-audit", Summary: "One page of billed usage (owner/admin).", Params: withOrg(append(billingFilterParams(),
			queryParam("limit", "limit", "page size"),
			cursorParam(),
		)...)},
		{Name: "billing audit-export", Method: http.MethodGet, Path: "/orgs/{org}/billing/usage-audit/export", Summary: "Export billed usage as CSV (default) or JSON (owner/admin).", Download: true, Params: withOrg(append([]consoleParam{
			{Flag: "format", Field: "format", In: inQuery, Choices: []string{"csv", "json"}, Help: "export format"},
		}, billingFilterParams()...)...),
			Example: "bft org billing audit-export --org acme --from 2026-11-01T00:00:00Z --to 2026-12-01T00:00:00Z --out usage.csv --json"},
	}
}
