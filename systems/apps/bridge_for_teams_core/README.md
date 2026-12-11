# BridgeForTeamsCore

Bridge For Teams owns commercial and billing facts in Postgres. Salix owns device runtime state.

`BridgeForTeams.RateLimit` uses Redis. Global security limits fail closed when
Redis is unavailable. There is no ETS fallback.

**Agent Swarm** is the user-facing name for the internal `Project` model. Keep
internal names such as `projects`, `Project`, and `BridgeForTeams.Projects`
unless a separate internal rename explicitly requests it.

`BridgeForTeams.Release` is the migration entrypoint for releases.

See [the current BridgeForTeams architecture](../../../docs/bridge-for-teams/design.md).
