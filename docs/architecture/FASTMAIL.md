# Fastmail MCP plugin

Optional hosted MCP plugin for `https://api.fastmail.com/mcp` (Streamable HTTP), disabled by default (`default_enabled: false`). It adds no OAuth provider, Routine source, push ingestion, JMAP, attachments, or calendar sync.

## Connect

Enter a Fastmail API token of **Type: MCP** (not JMAP; Basic plans have none) in the Comma credential form only, as the group-scoped secret `FASTMAIL_MCP_TOKEN`. It travels only in `Authorization: Bearer`, never in URLs or tool arguments, and is redacted by `SalixMCP`. A shared Workspace connection grants that Workspace, not a personal source.
Fastmail tiers: Read data, Make changes, Send email; grant the lowest tier needed. Tools come from `tools/list`; a token tier never authorizes a specific send or destructive action.

## Disconnect and errors

Disconnecting deletes only the local binding. Revoke at Fastmail in **Settings > Privacy & Security > Connected apps & API tokens > Manage API tokens > Remove access**.
- 401/403: `not_authorized` (Bearer challenge without `error=`), `reauthorization_required` (`invalid_token`/`expired_token`), `auth_failed` (no challenge). Setup rejects all as `:plugin_credential_rejected`; at runtime the state becomes `not_connected`.
- 429: `plugin_connection_unavailable` at setup, `protocol_error` in calls. Never retry a send without checking its outcome.

References: [MCP guide](https://www.fastmail.help/hc/en-us/articles/15869557281295), [API tokens](https://www.fastmail.help/hc/en-us/articles/5254602856719).
