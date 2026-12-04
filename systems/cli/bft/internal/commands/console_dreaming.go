package commands

import "net/http"

func proposalParam() consoleParam {
	return pathParam("proposal", "proposal", "Dreaming Skill proposal id")
}

func dreamingCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "get", Method: http.MethodGet, Path: "/orgs/{org}/dreaming", Summary: "The Dreaming schedule with its latest runs (owners).", Params: withOrg()},
		{Name: "update", Method: http.MethodPut, Path: "/orgs/{org}/dreaming", Summary: "Turn Dreaming on or off or change its period.", Params: withOrg(
			bodyParam("enabled", "enabled", kindBool, "schedule on or off"),
			bodyParam("period", "period", kindString, "schedule period"),
		)},
		{Name: "trigger", Method: http.MethodPost, Path: "/orgs/{org}/dreaming/runs", Summary: "Start one Dreaming window now.", Params: withOrg()},
		{Name: "skills list", Method: http.MethodGet, Path: "/orgs/{org}/dreaming-skills", Summary: "Dreaming Skill proposals.", Params: withOrg(
			queryParam("status", "status", "status filter"),
			queryParam("limit", "limit", "page size"),
			queryParam("offset", "offset", "page offset"),
		)},
		{Name: "skills show", Method: http.MethodGet, Path: "/orgs/{org}/dreaming-skills/{proposal}", Summary: "One proposal.", Params: withOrg(proposalParam())},
		{Name: "skills create", Method: http.MethodPost, Path: "/orgs/{org}/dreaming-skills", Summary: "Create a proposal.", Body: true, Params: withOrg(
			bodyParam("name", "skill_name", kindString, "skill name"),
			bodyParam("description", "skill_description", kindString, "skill description"),
			bodyParam("targets", "target_project_ids", kindList, "comma-separated target Swarm ids"),
			bodyParam("source-window", "source_window_key", kindString, "source window key"),
		), Note: "skill_body and evidence_refs go in --body."},
		{Name: "skills approve", Method: http.MethodPost, Path: "/orgs/{org}/dreaming-skills/{proposal}/approve", Summary: "Approve a proposal.", Params: withOrg(proposalParam())},
		{Name: "skills reject", Method: http.MethodPost, Path: "/orgs/{org}/dreaming-skills/{proposal}/reject", Summary: "Reject a proposal.", Params: withOrg(proposalParam())},
		{Name: "skills revoke", Method: http.MethodPost, Path: "/orgs/{org}/dreaming-skills/{proposal}/revoke", Summary: "Revoke an approved proposal.", Params: withOrg(proposalParam())},
	}
}
