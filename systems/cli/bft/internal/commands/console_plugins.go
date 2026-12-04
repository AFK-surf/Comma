package commands

import "net/http"

func pluginParam() consoleParam {
	return pathParam("plugin", "plugin", "plugin id")
}

func pluginDefinitionParams(nameRequired bool) []consoleParam {
	return []consoleParam{
		{Flag: "name", Field: "name", In: inBody, Required: nameRequired, Help: "plugin name"},
		bodyParam("description", "description", kindString, "plugin description"),
		bodyParam("refs", "refs", kindJSON, "capability refs as a JSON object of arrays"),
		bodyParam("setup-destination", "setup_destination", kindString, "setup destination"),
	}
}

func pluginCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "list", Method: http.MethodGet, Path: "/orgs/{org}/plugins", Summary: "Organization and system plugins.", Params: withOrg()},
		{Name: "create", Method: http.MethodPost, Path: "/orgs/{org}/plugins", Summary: "Create an organization plugin (owner/admin).", Body: true, Params: withOrg(pluginDefinitionParams(true)...)},
		{Name: "update", Method: http.MethodPut, Path: "/orgs/{org}/plugins/{plugin}", Summary: "Update an organization plugin; without refs its capabilities stay.", Body: true, Params: withOrg(append([]consoleParam{pluginParam()}, pluginDefinitionParams(false)...)...)},
		{Name: "swarm list", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/plugins", Summary: "One Swarm's plugins.", Params: withSwarm()},
		{Name: "swarm show", Method: http.MethodGet, Path: "/orgs/{org}/projects/{swarm}/plugins/{plugin}", Summary: "One Swarm plugin with its connections.", Params: withSwarm(pluginParam())},
		{Name: "swarm create", Method: http.MethodPost, Path: "/orgs/{org}/projects/{swarm}/plugins", Summary: "Create a Swarm plugin.", Body: true, Params: withSwarm(pluginDefinitionParams(true)...)},
		{Name: "swarm update", Method: http.MethodPut, Path: "/orgs/{org}/projects/{swarm}/plugins/{plugin}", Summary: "Update a Swarm plugin.", Body: true, Params: withSwarm(append([]consoleParam{pluginParam()}, pluginDefinitionParams(false)...)...)},
		{Name: "swarm enable", Method: http.MethodPut, Path: "/orgs/{org}/projects/{swarm}/plugins/{plugin}/enablement", Summary: "Enable a plugin on the Swarm.", Fixed: map[string]any{"enabled": true}, Params: withSwarm(pluginParam())},
		{Name: "swarm disable", Method: http.MethodPut, Path: "/orgs/{org}/projects/{swarm}/plugins/{plugin}/enablement", Summary: "Disable a plugin on the Swarm.", Fixed: map[string]any{"enabled": false}, Params: withSwarm(pluginParam())},
	}
}
