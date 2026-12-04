package commands

import "net/http"

func briefSwarmParam(field string, in paramIn) consoleParam {
	return consoleParam{Flag: "swarm", Aliases: []string{"project"}, Field: field, In: in, Help: "Agent Swarm id (UUID); default is the current daily brief Swarm"}
}

func dailyBriefMemberParam() consoleParam {
	return pathParam("member", "member", "daily brief member id")
}

func dailyBriefCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "get", Method: http.MethodGet, Path: "/orgs/{org}/daily-brief", Summary: "One Swarm's daily brief settings and members (owner/admin).", Params: withOrg(briefSwarmParam("project_id", inQuery))},
		{Name: "channels", Method: http.MethodGet, Path: "/orgs/{org}/daily-brief/channels", Summary: "Channels the daily brief can post to.", Params: withOrg(
			briefSwarmParam("project_id", inQuery),
			consoleParam{Flag: "provider", Field: "provider", In: inQuery, Help: "provider"},
			queryParam("connect", "connect_id", "connect id"),
		)},
		{Name: "update", Method: http.MethodPut, Path: "/orgs/{org}/daily-brief/settings", Summary: "Save daily brief settings.", Body: true, Params: withOrg(
			briefSwarmParam("project_id", inBody),
			bodyParam("provider", "provider", kindString, "provider"),
			bodyParam("connect", "connect_id", kindString, "connect id"),
			bodyParam("enabled", "enabled", kindBool, "daily brief on or off"),
			bodyParam("retention-days", "retention_days", kindNumber, "retention days"),
			bodyParam("team-channel", "team_channel_id", kindString, "team channel id"),
			bodyParam("team-post-at", "team_post_at", kindString, "team post time"),
		), Note: "team_names, off_days and work_days go in --body."},
		{Name: "members sync", Method: http.MethodPost, Path: "/orgs/{org}/daily-brief/members/sync", Summary: "Link members from the Swarm bot's people.", Params: withOrg(briefSwarmParam("project_id", inBody))},
		{Name: "members update", Method: http.MethodPut, Path: "/orgs/{org}/daily-brief/members/{member}", Summary: "Assign a member to a Swarm.", Params: withOrg(
			dailyBriefMemberParam(),
			consoleParam{Flag: "swarm", Aliases: []string{"project"}, Field: "project_id", In: inBody, Required: true, Help: "Agent Swarm id (UUID)"},
		)},
		{Name: "members send", Method: http.MethodPost, Path: "/orgs/{org}/daily-brief/members/{member}/send", Summary: "Request one member's brief now.", Params: withOrg(dailyBriefMemberParam(), briefSwarmParam("project_id", inBody))},
	}
}
