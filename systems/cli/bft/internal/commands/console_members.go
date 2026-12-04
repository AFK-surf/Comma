package commands

import "net/http"

func memberUserParam() consoleParam {
	return pathParam("user", "user", "member user id")
}

func memberCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "list", Method: http.MethodGet, Path: "/orgs/{org}/members", Summary: "Members, roles, pending invites and Comma bindings.", Params: withOrg()},
		{Name: "invite", Method: http.MethodPost, Path: "/orgs/{org}/members", Summary: "Invite or add a member by email (owner/admin).", Params: withOrg(
			consoleParam{Flag: "email", Field: "email", In: inBody, Required: true, Help: "member email"},
			consoleParam{Flag: "role", Field: "role", In: inBody, Choices: []string{"member", "admin", "owner"}, Help: "role (default member)"},
		)},
		{Name: "update", Method: http.MethodPatch, Path: "/orgs/{org}/members/{user}", Summary: "Change one member's role (owner/admin; owner changes need an owner).", Params: withOrg(
			memberUserParam(),
			consoleParam{Flag: "role", Field: "role", In: inBody, Required: true, Choices: []string{"admin", "member", "owner"}, Help: "new role"},
		)},
		{Name: "remove", Method: http.MethodDelete, Path: "/orgs/{org}/members/{user}", Summary: "Remove one member from the organization.", Params: withOrg(memberUserParam())},
		{Name: "credit-cap", Method: http.MethodPatch, Path: "/orgs/{org}/members/{user}/credit-cap", Summary: "Set a member's monthly Team Comma Workspace credit cap.", Params: withOrg(
			memberUserParam(),
			bodyParam("credits", "cap_credits", kindNumber, "cap in credits (non-negative integer)"),
			bodyParam("usd", "cap_usd", kindString, "cap in USD (non-negative decimal)"),
			bodyParam("reset-to-default", "reset_to_default", kindBool, "return to the organization default"),
		)},
		{Name: "comma bind", Method: http.MethodPut, Path: "/orgs/{org}/members/{user}/comma-binding", Summary: "Bind a member to a Comma account email.", Params: withOrg(
			memberUserParam(),
			consoleParam{Flag: "email", Field: "comma_email", In: inBody, Required: true, Help: "Comma account email"},
		)},
		{Name: "comma unbind", Method: http.MethodDelete, Path: "/orgs/{org}/members/{user}/comma-binding", Summary: "Remove a member's Comma binding.", Params: withOrg(memberUserParam())},
		{Name: "comma resend-invite", Method: http.MethodPost, Path: "/orgs/{org}/members/{user}/comma-binding/invite/resend", Summary: "Resend the Comma binding invite.", Params: withOrg(memberUserParam())},
		{Name: "comma revoke-invite", Method: http.MethodDelete, Path: "/orgs/{org}/members/{user}/comma-binding/invite", Summary: "Revoke the pending Comma binding invite.", Params: withOrg(memberUserParam())},
	}
}

func departmentParam() consoleParam {
	return pathParam("department", "department", "department id")
}

func departmentCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "list", Method: http.MethodGet, Path: "/orgs/{org}/projects", Summary: "Departments with Swarm counts (read from the Swarm index).", Params: withOrg(queryParam("query", "query", "Swarm name filter")),
			Extract: []string{"departments", "department_counts", "unassigned_count", "viewer", "next_cursor"}},
		{Name: "create", Method: http.MethodPost, Path: "/orgs/{org}/departments", Summary: "Create a department (owners; admins unless strict governance).", Body: true, Params: withOrg(
			consoleParam{Flag: "name", Field: "name", In: inBody, Required: true, Help: "department name"},
			bodyParam("targets", "targets", kindJSON, "initial search targets as a JSON array"),
		)},
		{Name: "update", Method: http.MethodPatch, Path: "/orgs/{org}/departments/{department}", Summary: "Rename a department or replace its search targets.", Body: true, Params: withOrg(
			departmentParam(),
			bodyParam("name", "name", kindString, "department name"),
			bodyParam("targets", "targets", kindJSON, "search targets as a JSON array"),
		)},
		{Name: "delete", Method: http.MethodDelete, Path: "/orgs/{org}/departments/{department}", Summary: "Delete a department; its Swarms become unassigned.", Params: withOrg(departmentParam())},
	}
}
