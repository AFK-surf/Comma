package commands

import "net/http"

func askParam() consoleParam {
	return pathParam("ask", "ask", "cross-Swarm ask id")
}

func dataPolicyCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "get", Method: http.MethodGet, Path: "/orgs/{org}/data-policy/{swarm}", Summary: "Memory writers, supervisors and inbound whitelist of one Swarm.", Params: withSwarm()},
		{Name: "update", Method: http.MethodPatch, Path: "/orgs/{org}/data-policy/{swarm}", Summary: "Change one policy part; the body has exactly one of memory_writers, supervisors or inbound_whitelist.", Body: true, BodyRequired: true, Params: withSwarm(),
			Example: "bft data-policy update --org acme --swarm <swarm_uuid> --body '{\"memory_writers\":{\"restricted\":true,\"writers\":[\"provider_user|conn_1|ou_1\"]}}' --confirm-mutating --json"},
		{Name: "people", Method: http.MethodGet, Path: "/orgs/{org}/data-policy/{swarm}/connects/{connect}/people", Summary: "Find people on one connect (--query) or describe ids (--ids).", Params: withSwarm(
			pathParam("connect", "connect", "connect id"),
			queryParam("query", "query", "name or email search"),
			queryParam("ids", "ids", "comma-separated person ids"),
		)},
		{Name: "asks settings", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/cross-swarm-asks/settings", Summary: "Cross-Swarm ask settings of one Swarm (Swarm leads, org owners).", Params: withSwarm()},
		{Name: "asks settings update", Method: http.MethodPatch, Path: "/orgs/{org}/projects/{swarm}/cross-swarm-asks/settings", Summary: "Change enabled or reply_mode.", Params: withSwarm(
			bodyParam("enabled", "enabled", kindBool, "accept cross-Swarm asks"),
			consoleParam{Flag: "reply-mode", Field: "reply_mode", In: inBody, Choices: []string{"lead_approval", "auto_reply"}, Help: "reply mode"},
		)},
		{Name: "asks list", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/cross-swarm-asks", Summary: "Asks to one Swarm.", Params: withSwarm(
			queryParam("status", "status", "status filter"),
			queryParam("limit", "limit", "page size"),
			queryParam("offset", "offset", "page offset"),
		)},
		{Name: "asks show", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/cross-swarm-asks/{ask}", Summary: "One ask with its draft answer.", Params: withSwarm(askParam())},
		{Name: "asks approve", Method: http.MethodPost, Path: "/orgs/{org}/projects/{swarm}/cross-swarm-asks/{ask}/approve", Summary: "Approve the draft answer.", Params: withSwarm(askParam())},
		{Name: "asks reject", Method: http.MethodPost, Path: "/orgs/{org}/projects/{swarm}/cross-swarm-asks/{ask}/reject", Summary: "Reject the ask.", Params: withSwarm(askParam())},
	}
}
