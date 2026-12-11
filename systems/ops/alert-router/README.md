# Alert Router staging activation

Staging posts to `#comma-app-alerts` (`C0BJ1699HSN`) as the dedicated `Comma Alerts` bot; GCP email stays outside the Router and production does not use it. Shutdown approval follows the [rollout policy](../../../docs/release-operations.md#rollout-policy-and-human-shutdown-approval).

## One-time Slack app setup

1. Create the app from [`slack-app-manifest.yaml`](slack-app-manifest.yaml) (only `chat:write`, `channels:history`) and install it; invite `@Comma Alerts`.
2. Validate with `auth.test` and one read-only `conversations.history` for `C0BJ1699HSN`; no canary before deployment authorization.
3. Add the token as a new Secret Manager version of `alert-router-slack-staging` (`SLACK_BOT_TOKEN`); never in Terraform or Actions inputs, files, logs, or shell history.

If workspace policy rejects the app, stop: never broaden scopes or reuse another bot.

## Staging activation order

Active: `systems/ops/comma-release/environments/staging.json` sets `enabled=true`, `mode=live`, channel `C0BJ1699HSN`; the release validates `alert-router-staging` and `alert-router-slack-staging` first. Rollback: restore provider-direct Slack integrations, set `mode=disabled`, redeploy the previous reviewed artifact. Disabling provider bindings or rotating the token is a separate reviewed operation.
