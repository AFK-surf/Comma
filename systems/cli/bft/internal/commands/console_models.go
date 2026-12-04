package commands

import "net/http"

func modelAccountParam() consoleParam {
	return pathParam("account", "account", "model account id")
}

// accountVersionParam is the stored account version: an opaque string the
// server compares exactly.
func accountVersionParam(in paramIn) consoleParam {
	return consoleParam{Flag: "version", Field: "version", In: in, Required: true, Help: "stored account version (opaque string from bft models accounts)"}
}

func modelCommands() []consoleCommand {
	return []consoleCommand{
		{Name: "get", Method: http.MethodGet, Path: "/orgs/{org}/settings/models", Summary: "Allowed models and default router/task models.", Params: withOrg()},
		{Name: "update", Method: http.MethodPut, Path: "/orgs/{org}/settings/models", Summary: "Change allowed models or default router/task models; each model is a model choice object.", Body: true, BodyRequired: true, Params: withOrg(),
			Note:    "Body members (each optional): allowed_models (array of model choices; empty allows every model), default_router_model and default_task_model (a model choice, or null for the platform model). A model choice is {\"kind\":\"catalog\",\"model\":\"<id>\"} with optional reasoning_effort, or {\"kind\":\"runtime\",\"provider\":\"<provider>\",\"model\":\"<id>\"}. Read bft models get first and reuse its choices.",
			Example: "bft models update --org acme --body '{\"default_task_model\":{\"kind\":\"catalog\",\"model\":\"<model_id>\"}}' --confirm-mutating --json"},
		{Name: "accounts", Method: http.MethodGet, Path: "/orgs/{org}/settings/models/accounts", Summary: "Organization model accounts.", Params: withOrg(cursorParam())},
		{Name: "accounts create", Method: http.MethodPost, Path: "/orgs/{org}/settings/models/accounts", Summary: "Add a provider API key or subscription account; pass credentials only through --body @file or -.", Body: true, BodyRequired: true, Params: withOrg(),
			Note: "Body: {\"kind\":\"provider_api_key\",\"name\":...,\"connection\":...,\"credentials\":{...}} or {\"kind\":\"subscription\",\"provider\":\"codex|claude\",\"credentials\":{...}}."},
		{Name: "accounts update", Method: http.MethodPatch, Path: "/orgs/{org}/settings/models/accounts/{account}", Summary: "Enable, disable, rename or change an account; version must match.", Body: true, Params: withOrg(
			modelAccountParam(),
			accountVersionParam(inBody),
			bodyParam("disabled", "disabled", kindBool, "disable or enable"),
			bodyParam("name", "name", kindString, "account name"),
			bodyParam("use-credits", "use_credits", kindBool, "fall back to credits"),
		), Note: "The server applies one group per request: name/connection/credentials when name or connection is sent; else use_credits when sent; else disabled/credentials. Fields of another group are ignored, so change one group at a time."},
		{Name: "accounts delete", Method: http.MethodDelete, Path: "/orgs/{org}/settings/models/accounts/{account}", Summary: "Delete an account; version must match.", Params: withOrg(
			modelAccountParam(),
			accountVersionParam(inQuery),
		)},
		{Name: "accounts refresh", Method: http.MethodPost, Path: "/orgs/{org}/settings/models/accounts/{account}/quota", Summary: "Refresh an account's quota.", Params: withOrg(modelAccountParam())},
		{Name: "accounts reset", Method: http.MethodPost, Path: "/orgs/{org}/settings/models/accounts/{account}/reset", Summary: "Use one Codex reset credit; resend --request-id to check a pending attempt.", Params: withOrg(
			modelAccountParam(),
			accountVersionParam(inBody),
			consoleParam{Flag: "request-id", Field: "request_id", In: inBody, Required: true, Help: "attempt key, 16-128 of A-Z a-z 0-9 _ -; resend the same key to check a pending attempt"},
			consoleParam{Flag: "kind", Field: "kind", In: inBody, Choices: []string{"session", "weekly", "model", "full", "credit"}, Help: "which reset to use (default any)"},
		)},
		{Name: "accounts usage", Method: http.MethodGet, Path: "/orgs/{org}/settings/models/accounts/{account}/usage", Summary: "One page of an account's usage.", Params: withOrg(modelAccountParam(), cursorParam())},
	}
}
