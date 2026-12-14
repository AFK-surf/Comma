# Salix subscription SDK adapter

Salix owns subscription accounts, tenant access, encrypted credentials, OAuth attempts, quota, and selection; this Go worker only executes a supplied credential through native CLIProxyAPI executors (no database, listener, or background worker).

## Build and run

`mix compile` builds `priv/subscription_worker` (needs Go and Git) from the CLIProxyAPI commit pinned in `bootstrap.sh` plus `patches/embedded-sdk.patch`. After a patch change, delete `.upstream` and rerun `bootstrap.sh`.

```sh
./bootstrap.sh
go test -race ./...
```

Set `subscription_proxy.storage_key` (persistent 32-byte Base64) in Salix `config.json`, else `SALIX_SUBSCRIPTION_STORAGE_KEY`; without it subscription operations fail. Keep the key across deployments. Codex and Claude transports honor `HTTPS_PROXY`/`ALL_PROXY` and `NO_PROXY`.

## Subscription providers

| Provider         | Executor               | Sign-in                 | Inference protocol | Quota source                      |
| ---------------- | ---------------------- | ----------------------- | ------------------ | --------------------------------- |
| `codex`          | Codex                  | Callback or device code | Responses          | `wham/usage`                      |
| `claude`         | Claude                 | Callback                | Anthropic Messages | `api/oauth/usage`                 |
| `grok`           | xAI (Grok Build proxy) | Device code             | Responses          | `billing?format=credits`          |
| `kimi-code`      | Kimi                   | Device code             | Anthropic Messages | `coding/v1/usages`                |
| `github-copilot` | OpenAI-compatible      | Device code             | Chat Completions   | `copilot_internal/user`           |

`SalixAgent.AccountPool.route/1` maps a provider to its protocol and reserved base URL (e.g. `subscription://grok/v1`); the worker rejects a credential whose provider does not serve the protocol.
- Imported credentials keep identity and token fields only; endpoint fields (`base_url`, `token_endpoint`) are dropped so a tenant cannot steer a bearer token. Kimi keeps its device ID.
- Copilot: the GitHub OAuth token is the stored refresh token; only `*.githubcopilot.com` API hosts are accepted; reconnect matches `id:github:<id>` only; no GitHub Enterprise.
- Kimi, Grok, and Copilot quota readers have only synthetic tests: validate with real accounts before relying on them. Model discovery: Codex and Claude only. Grok uses Salix summary compaction.

## Reconnect an account

Imports and OAuth additions match by tenant, provider, and case-insensitive email (missing emails never match; email is not authorization). A match keeps the record ID and disabled flag, replaces credentials, bumps the version, and clears prepared state, quota, and cooldown.

## Codex reset credits

`quota.reset_credits.available_count` comes from `GET /wham/usage` (missing means unknown, not zero). A reset posts one `redeem_request_id` to `/wham/rate-limit-reset-credits/consume`; the backend chooses the credit ([upstream](https://github.com/openai/codex/blob/654b0a77d0d2f81aa21f61caf7af4be88fe550bb/codex-rs/backend-client/src/client/rate_limit_resets.rs)).

## Claude limit resets

Resets list via `GET /api/oauth/usage?at_wall=1&skip_spend=1` with Claude Code's `User-Agent` and the version from `systems/runtime-images/runtime-dependencies.lock.json`; claims post to `/api/organizations/<organization>/reset_rate_limits`.
`AccountPool.reset_quota/3` takes `version`, `request_id`, optional `kind`, saving a pending `reset_attempt` first; retries reuse its key and transport errors leave it pending. Outcomes: `reset`, `already_redeemed`, `no_credit`, `nothing_to_reset`, `unavailable`. Local allowance is never set to 100%; a failed follow-up read returns `quota_refreshed: false`. A real reset consumes account rights and needs separate operator approval.

## Claude account training opt-out

On Claude `/oauth/exchange` and `/quota`, the worker best-effort reads `GET /api/oauth/account/settings` and sends `PATCH /api/oauth/account/settings` with `{"grove_enabled": false}` when `grove_enabled` is not explicitly `false`. Any `2xx` response (including `202`) counts as success. The check uses a 2-second timeout and is strictly fail-open so errors never affect OAuth exchange or quota reads. Confirmed accounts are cached in-process (bounded to 4096 entries); `4xx` responses back off for 10 minutes, while `5xx` and transport errors are not cached.

## Codex plan credits

An account with a used-up window is a candidate only with owner-set `use_credits: true` (Codex only, default off) and reported `quota.credits`; it ranks after ready accounts. Otherwise `quota_exhausted` names it with `funding.credits: true`.

## Subprocess protocol

`SalixAgent.SubscriptionWorker` runs one Go subprocess per node: 4-byte big-endian length + JSON frames on stdout (logs on stderr), data Base64-encoded, one unacknowledged data frame per call (`ack`, `cancel`). Limits live in `worker.go` and `subscription_worker.ex`; excess calls get `429 worker_busy` without rotating accounts.

| Operation                | Result                                                                             |
| ------------------------ | ---------------------------------------------------------------------------------- |
| `/normalize`             | Normalized imported credentials and email                                          |
| `/prepare`               | Refreshed credentials and native account metadata                                  |
| `/quota`                 | The provider's quota answer (`body`), as it gave it                                |
| `/quota/reset`           | Result of one Codex reset-credit request                                           |
| `/oauth/begin`           | Authorization URL and private PKCE context                                         |
| `/oauth/exchange`        | Provider credentials                                                               |
| `/oauth/device/begin`    | Private device code and context, user code, verification URL, and polling interval |
| `/oauth/device/poll`     | One provider check: pending status, optional `slow_down`, or normal credentials    |
| `/v1/responses`          | Native Codex or Grok JSON or SSE bytes                                             |
| `/v1/responses/compact`  | Native Codex compaction result                                                     |
| `/v1/messages`           | Native Claude or Kimi JSON or SSE bytes                                            |
| `/v1/chat/completions`   | Chat Completions JSON or SSE bytes from Copilot                          |
| `/v1/images/generations` | Codex image generation through the SDK image adapter                               |
| `/v1/images/edits`       | Codex image edits through the SDK JSON image adapter                               |

The worker never chooses another account or saves refreshes; Salix strips refresh and ID tokens before inference. Only host code can supply the transport function; serialized templates cannot.

## Routing and billing

The private-template resolver injects its tenant and `subscription://worker`, dropping user endpoints, headers, and credential references; the route has no network destination, and only it is billing-exempt. Triage records the encoded request before dispatch and never tries another account afterwards.

## Salix ownership

Credentials and OAuth context are AES-GCM encrypted with tenant and record IDs as AAD: this protects against file disclosure and ciphertext relocation, not an operator holding both process and key. Credential queries disable parameter logging.
- Preparation claims the row by versioned update; a late result never overwrites a replacement or restores a deleted record.
- `SubscriptionStore.candidates/3` returns at most three enabled accounts (ordered by `systems/profiles` `pool.rs`). Only Codex and Claude recover from a 401 before output, once per account.
- A partial stream is never replayed on another account; the first nonempty chunk stops fallback. Context overflow crosses as `context_length_exceeded`; other errors carry no raw provider text.
- Subscription traffic charges no Comma model credits.

## Diagnostic logs

Logs never include credentials, OAuth codes, authorization URLs, prompts, completions, raw provider errors, or SQL parameters. Filter Cloud Logging by `jsonPayload.worker_request_id` (local to one BEAM instance) or `jsonPayload.session_id`.

| Event                                   | Meaning                                                        |
| --------------------------------------- | -------------------------------------------------------------- |
| `subscription_worker_call_start`        | Host starts a worker request                                   |
| `subscription_sdk_call_start`           | Go starts the operation                                        |
| `subscription_upstream_request_written` | First successful HTTP request write                            |
| `subscription_upstream_first_byte`      | First observed HTTP response byte, which can belong to headers |
| `subscription_sdk_call_finish`          | Go operation completes or fails                                |
| `subscription_worker_call_finish`       | Host consumer completes or fails                               |

A first-byte event or a missing completion event proves neither progress nor failure.

## Local cutover

Stop the old Go writer, copy its encrypted directory, back up source and key separately, then run `SalixAgent.SubscriptionImport.run/3` (copy, tenant ID, old raw key). Identical imports repeat; divergent destinations fail closed. After new mutations, recover forward; never restart the old writer.

## Release integration

Step `salix-20260910000001` creates `subscription_accounts` and `subscription_oauth_attempts` (durable encrypted data: never run a down migration after accounts exist). The release reads the environment's GitHub `SALIX_CONFIG_JSON` secret; a local JSON file does not update it.

1. Preserve the storage key; update staging `SALIX_CONFIG_JSON` through the secret-management procedure.
2. Merge after CI; deploy the mainline image and chart; confirm the schema step completed.
3. Connect a Codex and a Claude subscription; verify import, authorization, quota refresh, an Agent reply, and survival across a Salix restart (real, user-authorized test accounts only).

## Subscription model discovery

`/models` accepts a prepared Codex or Claude credential, calls only fixed provider endpoints, rejects redirects (`models_unavailable`), and returns IDs and names only. Image input comes only from `input_modalities` (Codex) or `capabilities.image_input.supported` (Claude); names never imply capabilities.

## Diagnose compaction latency

Actor events: `compaction_job_pending`, `compaction_execute_start`/`finish`, `compaction_job_result`/`timeout`/`down`, `compaction_commit_start`/`finish`; account events `subscription_retry_next`, `subscription_retry_stopped`. HTTP transport events `subscription_upstream_<suffix>`:

| Event suffix after `subscription_upstream_` | Meaning                                                   |
| ------------------------------------------- | --------------------------------------------------------- |
| `headers`                                   | HTTP response headers and status received                 |
| `first_body`                                | First response body bytes read                            |
| `first_event`                               | First bounded SSE data line observed                      |
| `terminal`                                  | First recognized completion, failure, or stream-end event |
| `progress`                                  | Body bytes read since the previous progress report        |
| `body_end`                                  | EOF, read failure, cancellation, deadline, or early close |

`subscription_sdk_failure` records `failure_class` from structured `error.code`/`error.type` only (else `unclassified`) and changes no selection or public code. Go logs use `app_stream`, never a top-level `stream` field (the GKE agent drops the whole flush). The observer reads a bounded line prefix, so a missing terminal event proves nothing.

### Response diagnostics

`prompt_cache_key_present` reports presence only (one key per session, `SalixAgent.LLM.prompt_cache_key/1`). `subscription_upstream_response_metadata` logs token counters and encrypted-reasoning counts, never ciphertext. ClickHouse `usage_reported`, `prompt_tokens_reported`, `completion_tokens_reported`, `cache_read_tokens_reported`: NULL means unavailable, false means not received, zero means explicit zero. The requested model stays the billing SKU.
