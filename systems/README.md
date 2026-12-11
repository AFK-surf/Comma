# Comma Systems

One Elixir/Mix umbrella, one release (`mix release comma`). Subsystems and their OTP apps: [release subsystem map](apps/comma/lib/comma.ex).

### Selecting subsystems per node

See [subsystem selection](DEPLOYMENT.md#subsystem-selection). `mix run`/`mix test` start everything. When `comma_product` and `bridge_for_teams` run in separate pods, set `COMMA_DEPLOYED_SUBSYSTEMS` (e.g. `comma_product,bridge_for_teams,salix`) on every pod so a missing peer fails closed. Across CMFT station-generation changes, upgrade `:comma_product` before `:bridge_for_teams` (or drain `/v1/comma/stations/enroll`), then run `comma-release finish-agent-configuration`.

---

## Salix

Contracts: [storage](../docs/storage-search.md), [Agent runtime](../docs/agent-runtime.md); deployment: [DEPLOYMENT.md](DEPLOYMENT.md), [production requirements](DEPLOYMENT.md#object-storage-requirements), [startup configuration](config/runtime.exs).

### Getting started

Needs Docker Desktop or OrbStack; the Dev Container pins the toolchain.

```sh
make dev-backend            # services, migrations, seed; returns when APIs are healthy
make dev-container-status
make dev-container-shell
make dev-container-restart  # recompile changed source, wait for health
make dev-systems-logs
make dev-systems-down       # keep volumes
make dev-container-rebuild  # only for Dockerfile/toolchain changes
pnpm --dir clients install  # first host setup
make dev                    # backend + host Web on :5174
make dev-electron           # backend + Electron
curl http://127.0.0.1:4000/health && curl http://127.0.0.1:4200/health && nc -vz 127.0.0.1 4400
```

| Service | Local address |
| --- | --- |
| Salix API/dashboard | `http://127.0.0.1:4000` |
| Comma product API | `http://127.0.0.1:4200` |
| Salix transfer | `127.0.0.1:4400` |
| Mailpit inbox / SMTP | `http://127.0.0.1:8025` / `127.0.0.1:1025` |
| MinIO API / console | `http://127.0.0.1:19000` / `http://127.0.0.1:19001` |
| Postgres | `127.0.0.1:15432` |
| ClickHouse HTTP | `http://127.0.0.1:18123` |

The dev bootstrap runs the Comma schema cutover only on an empty local database (`MIX_ENV=dev`, `COMMA_ENVIRONMENT=local`); release containers use `comma-migrate`.

#### Run isolated Salix-only sandboxes in parallel

```sh
make salix-dev-up      # per-worktree project; SALIX_DEV_ID, SALIX_DEV_HTTP_PORT, SALIX_DEV_TRANSFER_PORT override (repeat on every command)
make salix-dev-info
make salix-dev-rebuild # no source watcher: rebuild after changes
make salix-dev-logs | salix-dev-status | salix-dev-psql | salix-dev-shell
make salix-dev-down    # keep data
make salix-dev-reset   # delete this worktree's containers and volumes
```

Generated config lives in `.local/salix-dev/`; an optional `compose.override.yml` there applies to every command.

#### Inspect the complete Salix system prompt

```sh
cd systems && mix salix.prompt.dump [--role worker --runtime script --no-skill] [--agent-prompt "..."]
bin/comma eval 'SalixAgent.Release.dump_system_prompt()'   # in a release
```

#### Local seed data

`make dev-systems-seed` (idempotent) creates `comma-local@example.com`, its Workspace, Router, Worker, credit grant, and Chat, and prints a session token. `make dev-electron` signs in with `.local/comma-dev-session.json`; Web uses passwordless login (code in Mailpit). `COMMA_LOCAL_CREDIT_GRANT_GENERATION=2 make dev-systems-seed` issues one more grant.
The seed rejects a non-loopback `COMMA_LOCAL_API_BASE_URL`; never set `COMMA_LOCAL_DEV_SEED_ALLOW_NON_LOOPBACK` for local work. `COMMA_LOCAL_RECOMMENDATION_MOCK=true` builds the recommendation mock (toggle in **Settings > Debug**).

#### Validate passwordless authentication locally

```sh
make dev-backend
pnpm --dir clients dev:web
pnpm --dir clients smoke:auth:local
pnpm --dir clients smoke:auth:electron:local   # opt-in
```

Optional real Google canary: one Web OAuth client per environment (Local `http://127.0.0.1:5174`, Staging `https://app-staging.comma.surf`, Production `https://app.comma.surf`); production lives in its own Google project and never lists localhost or staging origins. Never mix `localhost` and `127.0.0.1` in one flow.

```sh
COMMA_GOOGLE_WEB_CLIENT_ID="YOUR_DEV_WEB_CLIENT_ID" make dev
COMMA_GOOGLE_ELECTRON_CLIENT_ID="..." COMMA_GOOGLE_ELECTRON_CLIENT_SECRET="..." make dev-electron
```

The Desktop client secret stays in server config, never in Electron. See [GIS setup](https://developers.google.com/identity/gsi/web/guides/get-google-api-clientid).

#### Local LLM

The default deterministic LLM replies `LOCAL_CHAT_OK`; `LOCAL_CREATE_TASK` creates a Task that completes with `LOCAL_TASK_DONE`.

#### Use a real LLM locally

Never put a key in tracked config or a Template; Templates reference `api_key_env`.

```sh
mkdir -p .local
cp systems/config/compose-dev.json .local/compose-dev-real-llm.json   # edit llm.default_template only
echo 'COMMA_REAL_LLM_API_KEY=YOUR_LOCAL_PROVIDER_KEY' > .local/comma-real-llm.env
chmod 600 .local/compose-dev-real-llm.json .local/comma-real-llm.env
make dev-real-llm   # or make dev-electron-real-llm
```

Template example: `{"template_id": "comma-local-dev", "model": "YOUR_MODEL", "provider": "openai", "provider_config": {"protocol": "responses", "base_url": "...", "api_key_env": "COMMA_REAL_LLM_API_KEY"}}`. The volume keeps the old Template: reset local data (below) before switching. Never print the rendered Compose config (it expands secrets).

#### Client processes and local data

Web uses `5174`, Electron Forge `5173`; with the backend up, use `pnpm --dir clients dev:web` / `dev:electron`. Quit other `Comma Dev` Electron processes before an Electron smoke. Reset all local data:

```sh
docker compose -f systems/docker-compose.dev.yml -f systems/docker-compose.devcontainer.yml down -v
make dev-systems-up
```

Default scope is `salix,comma_product`; no BFT dashboard or real providers. Agent configuration handoff: [Local model switching](../docs/development.md#local-model-switching).

#### Host-native setup

Needs libsodium, Opus, libsrtp2 headers, `pkg-config`, and Rust (`brew install libsodium opus srtp pkg-config rustup`).

```sh
minio server /tmp/minio --address :19000 &
aws --endpoint-url http://127.0.0.1:19000 s3 mb s3://salix-dev
aws --endpoint-url http://127.0.0.1:19000 s3 mb s3://salix-test
mix deps.get
mix test
mix run --no-halt   # API :4000, transfer :4400
mix run --no-halt -- --log-file salix.jsonl   # verbose JSONL (release: log.file)
```

Config: `/etc/salix/config.json`, `systems/config.json` (private, `0600`, untracked), or `SALIX_CONFIG_PATH`; examples in [config.example.json](config/config.example.json). Platform VM config is `ctl/vm/default_config.json` (`/v1/admin/vm/default-config`); a BFT tenant's own VM config wins unless `vm.config_source` is `"platform"`. Real rounds need provider config in the Template; there is no cluster-wide fallback key. The deployment bearer is for tooling; human admins use [Comma Admin](../docs/identity-security.md).

### Salix emergency agent recovery

Break-glass, from a trusted shell on a prod release node, internal-runtime agents only:

```elixir
SalixAgent.force_recover("agent_...", session_id: "...", timeout: 5_000)   # omit session_id for all; wake: false to skip the wake
```

It repairs durable session state, appends an operator message, and wakes the session; it never archives, cancels, or deletes the agent.

### BridgeForTeams system-admin shell operations

Run on a trusted release node; the secret is returned once, never persist it.

```elixir
{:ok, %{code: code}} = BridgeForTeams.OrgCreationInvites.create_invite_code(org_name: "Acme Co", org_slug: "acme-co", note: "...")
{:ok, %{url: url}} = BridgeForTeams.AccountRecovery.create_recovery_link("owner@example.com", base_url: "https://teams.example.com", note: "...")
```

Staging invites: workflow `Comma Staging Bootstrap Invite` from `main` (`org_name`, `org_slug`, `note`, `ttl_seconds`); the artifact's `signup_url` is a short-lived secret. Recovery links sign in once at `/auth/recovery`.

### BridgeForTeams CLI

```sh
go build -o /tmp/bft ./cli/bft/cmd/bft && /tmp/bft commands --json
go test -C cli/bft ./...
cli/bft/scripts/build-release.sh
```

`BFT CLI Release` publishes to `${CLOUDFLARE_R2_PUBLIC_BASE_URL}/bft-cli` (`:bft_cli_artifact_base_url`, `:bft_cli_release_id`). Non-TTY output is JSON (`--output json|text`, `--limit`, `--filter`, `--fields`). Exit codes: `0` ok, `2` manual step, `64` usage, `66` not found, `69` unavailable, `70` backend error (test with the built binary; `go run` maps them to `1`). Pass secrets by env reference (`--app-secret-env`).

### Telegram bot

1. Create a bot with @BotFather; keep privacy mode on and never make it a group admin (every received message starts a Router turn).
2. Connect on the Swarm Connections page or `bft telegram connect` (polls `getUpdates`; no callback).
3. Add it to a group and allow the group there or with `bft telegram chats` (`--chat <id>` for a private chat).
4. Turn off `/setjoingroups` afterwards.

A CFT connect serves only `allowed_chat_ids`; a tenant-API connect without it serves every chat. One bot, one connect.

### QQ bot

1. Create a bot on the QQ open platform; connect it on the Swarm Connections page or `bft qq connect`.
2. Choose Webhook delivery with `<public base URL>/v1/im/qq/events?app_id=<AppID>` (HTTPS on 80, 443, 8080, or 8443); subscribe to private chat, group, interaction, and group member events.
3. Add the deployment's egress addresses to any IP allowlist.

Proactive group messages need "机器人主动在群聊内发言"; full group records need "获取群内全部消息". A console command panel replaces the Swarm menu (`bft qq menu`). `qq.list_members`/`qq.get_member` need QQ's allowlist (else error 11253). Records: `qq_mirror_outbox`, ClickHouse `qq_messages`; `qq_mirror.enabled: false` disables.

### WeCom bot

1. In 工作台 → 智能机器人 create an API-mode bot with 使用长连接 (by a super admin, so `userid` is the org account); set 可见范围.
2. Connect on the Swarm Connections page or `bft wecom connect`.

One long connection per bot: never run it elsewhere (including the console's 调试). Outbound only to `openws.work.weixin.qq.com:443` and `*.myqcloud.com`. Limits: 30 messages/min and 1000/hour per chat.
Data abilities (`wecom-msg`, `-mail`, `-doc`, `-todo`, `-schedule`, `-meeting`, `-disk`, `-contact`): grant in 可使用权限, then paste that ability's key or address on the Swarm Plugins page. The data is the bot creator's and serves the whole Swarm, and write tools reach people outside it: connect only where everyone may read it. Grants expire after 7 days (`credential_invalid`).

### Lark bot

1. Create a Lark custom app with the Bot capability; connect on the Swarm Connections page or `bft lark connect`.
2. Events & Callbacks: request URL `<public base URL>/v1/im/lark/events?app_id=<App ID>`; subscribe `im.message.receive_v1`, `im.message.recalled_v1`, `im.chat.member.bot.added_v1`, and callback `card.action.trigger`.
3. Import scopes (**Copy JSON** or `bft lark scopes --output text`); without `im:message.group_msg` only mentions arrive. For external chats enable External Sharing (history reads still fail with 230027).
4. Publish a version, then **Run checks** or `bft lark checks --org <org> --project <project>` (`mix bridge_for_teams.run_checks --surface lark_bot`).

**Scan to connect** (or the Comma Lark/Feishu plugin) creates and publishes the app by QR and uses a long connection (`"events" => "socket"`); a Comma-made connect accepts only its owner's messages. Missing scopes are named on the dashboard; **Scan to update** grants more. The device code is a credential.
Security: callbacks must prove the Encrypt Key or Verification Token. Documents and Minutes are read as the app first, then as the asking person's signed-in account (OAuth `/v1/oauth/lark/callback`); writes as a person need their consent. Meeting invites need `vc:meeting.bot.join:write`, `vc:meeting.message:write`, and events `vc.bot.meeting_invited_v1`, `vc.bot.meeting_ended_v1`. Records: `lark_mirror_outbox`, `lark_messages`, `lark_mirror.enabled`; no pre-connect history.

#### Lark plugin

System plugin `lark` holds the Swarm's `lark-im` connect and `im_api.lark.*`, on by default in BFT. It does not bind remote `remote:lark` MCP (Lark accepts only loopback redirects).

#### Sign-in with Lark

**Settings → Single sign-on → Lark**: enter App ID and App Secret (write-only), add the page's Redirect URI (`<public base URL>/auth/callback`) in the app's Security Settings, **Run checks** (`bft sso checks --org <org>`), then test at `/login?o=<slug>`.
The login key is `union_id` (else `open_id`), never `user_id`, and never matches Feishu or email identities; switching provider re-creates members. Tenant binding: set `provider_config["tenant_key"]` with `BridgeForTeams.Orgs.upsert_sso_connection/3`; a mismatch denies sign-in (`lark_tenant_mismatch`). Without it there is no tenant check.

### Bridge ToB local acceptance

See [Feishu](../docs/bridge-for-teams/design.md#feishu).

```sh
systems/scripts/bridge_tob_acceptance_harness.sh --print-env-template
systems/scripts/bridge_tob_acceptance_harness.sh
cd systems
mix run --no-start scripts/bridge_tob_feishu_live_smoke.exs                       # read-only
BRIDGE_TOB_LIVE_FEISHU_SEND=true mix run --no-start scripts/bridge_tob_feishu_live_smoke.exs
BRIDGE_TOB_LIVE_FEISHU_TARGET_CHAT_NAME="..." BRIDGE_TOB_LIVE_FEISHU_TARGET_CHAT_ID_PREFIX=oc_... \
BRIDGE_TOB_LIVE_FEISHU_BASE_MESSAGE_COUNT=26 BRIDGE_TOB_LIVE_FEISHU_MARKER_PREFIX=bridge-tob-live-real-xxxx \
  mix run --no-start scripts/bridge_tob_feishu_live_smoke.exs
BRIDGE_TOB_LIVE_FEISHU_CREATE_DEDICATED_GROUP=true mix run --no-start scripts/bridge_tob_feishu_live_smoke.exs   # external side effect
```

A first-message pass needs a real Feishu user message and the reply in the same group.

### Test matrix

| Command | What |
| --- | --- |
| `mix test` | full suite |
| `mix test --include multinode` | two real BEAM nodes (`epmd -daemon` first) |
| `mix test --include clickhouse` | ClickHouse at `127.0.0.1:8123` |
| `SALIX_E2E_LLM_API_KEY=... mix test apps/salix_agent/test/live_llm*_e2e_test.exs --include live_llm --only live_llm` | real provider; `SALIX_LIVE_LLM_S3_BACKEND=aws` uses MinIO |

CI: `.github/workflows/systems-ci.yml`.

### Production

`mix release comma`; `Dockerfile` builds the image; config via `config/runtime.exs`. See [DEPLOYMENT.md](DEPLOYMENT.md).

## Platform telemetry

[`systems_observability` guide](apps/systems_observability/GUIDE.md), [Observability](../docs/observability.md).
