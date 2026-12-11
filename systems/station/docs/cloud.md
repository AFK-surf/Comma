# still.fail cloud：账号、workspace 与 station

客户端经 iroh 直连或 relay 到 station；控制面签发成员凭证，已授权的局域网连接在控制面离线时照常可用。控制面存账号、workspace、成员角色、邀请、station 名单与凭证签发吊销；station 存连接、运行时账号、会话、对话、记忆与 skills，只用邮箱记"谁"。

## 对象

| 对象 | 是什么 | 标识 |
|---|---|---|
| 账号 | 一个 Google 身份 | Google `sub` |
| 客户端 | 一个浏览器或 App 安装，持有一把 iroh 设备密钥，可以同时登录多个账号 | 设备公钥 |
| workspace | 一组人和一组 station。账号在其中的角色是 owner / admin / member | ULID |
| station | 一台 Comma 节点，属于一个 workspace | station 的 iroh 公钥 |

owner / admin 邀请成员、登记和移除 station；owner 改角色、删 workspace，至少保留一个 owner。邀请按邮箱；无 workspace 的账号登录后自动得到一个。

## 登录

Google OAuth（`openid email profile`）；access token 5 分钟；refresh token 轮换，闲置 7 天或最长 30 天过期，重放旧 refresh token 吊销整个会话。网页走授权码 + PKCE（`/v1/auth/google/start` → `/auth/callback?code=…`），回调只允许本域 `/auth/callback` 和 `127.0.0.1` 回环；token 不进 URL。

admin 生成一次性、1 小时有效的登记命令；station 用 iroh 密钥签名证明持有，控制面记下公钥；station 保存控制面 Ed25519 签名公钥，此后离线校验凭证。

## 连接 station 与成员凭证

`POST /v1/workspaces/:ws/credential {device}` 签发 Ed25519 JWT（`typ: stillfail-member+jwt`，兼容 `ember-member+jwt`），含账号、邮箱、名字、workspace、角色、设备公钥、`sid`，30 天有效。
- station 离线校验签名、workspace、设备公钥等于 iroh 对端、未过期、未吊销。设备缓存凭证（`credential/<账号>/<workspace>`），一天后换新，cloud 不可达时用到过期，被拒即换，退出即删。
- 吊销（`sub` 移除或改角色、`sid` 注销）经控制通道 `revoke` 帧推送，`state` 帧补带 31 天；station 拒绝签发时间不晚于吊销时间的凭证并断开连接。
- ALPN `comma-station/admin/1`（兼容 `ember/admin/1`）：首个流交换凭证，之后每流一个管理 API 请求（JSON 行头 + 体）。实现 `station/src/mesh/serve.ts`。

## Control planes (still.fail cloud, Comma)

`station/src/cloud/plane.ts`; per-provider differences in `cloud/provider.ts`; `cloud.json` `provider` (absent = `"stillfail"`), read at each use. Wire contract: "Station ↔ Comma control-plane contract (v1)".
- **Enrolling in Comma**: `comma-station station enroll <origin> <token> --provider comma` → `/v1/comma/stations/enroll` (`comma-station-enroll-v1`); presence `/v1/comma/stations/connect` (`comma-station-connect-v1`, `x-comma-station-*`), whose `state` carries `gateway_keys`; the station reports `{type: "reach", home_relay, addrs}` as dialing hints only (peers are still known by key). Notices: `/v1/comma/stations/notify`. Releases: `<origin>/stations`.
- **Credentials**: `typ: comma-member+jwt`, `iss: comma`. Role `viewer` is read-only everywhere (GET/HEAD and own read marks; else 403). Every other member may start and write Tasks on any station of the workspace, a Cloud VM's included (左子健, 2026-10-19).
- **Device tools** (`station/src/mesh/tools.ts`, `station/src/device/tools.ts`): pushed on the presence socket (`tool` / `tool_result`) or via ALPN `comma/tools/1` from ids in `gateway_keys` only; requests must name the station's own `context.workspace`.
  - `tools.access` in config.json (`off` default | `read` | `full`; `READ_OPS` lists reads) also governs the Salix device connection (`capabilities.access`). `PUT /tools/access` is for the computer's owner (`tools.owner`), else workspace owners and admins. `full` runs `exec`, `fs.write`, `process.*` as the station's user.
  - New VMM Station images start `full` only when no config file exists; existing files (explicit off/read, malformed) are kept. Physical stations default `off`.
  - Comma resolves the caller from the turn's sealed principal; only an ordinary Task's first Worker command inherits its creating request. Default working directories live under `home/.comma-work/` per Workspace key and conversation; `cwd` is coordination, not permission.
  - File ops and working directories always refuse the station's data directory, its config, and the machine's Claude/Codex logins, including through symlinks.
- **Workspace renames**: `state` carries `workspace` and `workspace_was`; the first id (`workspaceKey`) keys everything stored, while inbound credentials, peer requests, and tool contexts may name any id (`workspaceIds`). A station unaware of `workspace_was` treats a rename as a new workspace, so the control plane renames only when every station reports a version that knows it.

## 网页版、relay 与发现

station 必须加入 workspace 才干活，不提供页面；本机端口（默认 4760）只把旧 `/admin` 302 到 cloud。浏览器 iroh（wasm）只走 relay；设备密钥存 IndexedDB，清站点数据即新客户端，重新申请凭证无需审批。
relay 是 Cloudflare Container 里的官方 `iroh-relay`，由 Worker `stillfail-relay`（`cloud/src/relay-worker.ts`）转发；RelayBudget 只在建连时检查。station 以 Comma relay 为家，全部不通时临时加入 iroh 公共 relay（`station/src/mesh/relays.ts`）。发现：局域网 mDNS（只 station 广播）、公网 Mainline DHT。QUIC 端口默认随机，防火墙需要时设 `mesh.port`（[operations.md](operations.md#configjson)）。
workspace 自己的 relay：`PUT /v1/workspaces/:id/relays {relays: [url]}`（https，网页版需公开签发证书）；只给该 workspace 用，云不探测可达性，relay 只转发端到端加密 QUIC。iroh 修补见 [vendor/README.md](../vendor/README.md)。

## 推送通知

`POST/DELETE /v1/push` 登记设备；station 签名后发 `POST /v1/stations/notify`，cloud 只推给被点名且属于该 workspace 的成员（[notifications.md](notifications.md)）。无 VAPID 则无 Web Push（`/v1/push/key` 404），无服务账号则不推安卓。
- `vapid.json`（`{public, private, subject}`）只生成一次，换了会作废所有浏览器订阅：`node -e 'const j=require("crypto").generateKeyPairSync("ec",{namedCurve:"P-256"}).privateKey.export({format:"jwk"});console.log(JSON.stringify({public:Buffer.concat([Buffer.from([4]),Buffer.from(j.x,"base64url"),Buffer.from(j.y,"base64url")]).toString("base64url"),private:j.d,subject:"mailto:<运维邮箱>"}))' > "$COMMA_STATION_DEPLOY_DIR/vapid.json"`
- `fcm-service-account.json`：Firebase 服务账号 JSON。

## 部署

| Worker | 是什么 | 在哪 |
|---|---|---|
| `stillfail-cloud` | API（`cloud/src/index.ts`） | `app.still.fail/v1/*`、`admin.still.fail/v1/*`、`/healthz`、`/install.sh`、`/releases/*`、`/.well-known/*` |
| `stillfail-relay` | relay 及其容器 | `app.still.fail/relay`、`/ping`、`/generate_204`、`/v1/admin/relay/*` |
| `stillfail-web` | 网页版，纯静态 | `app.still.fail`（Custom Domain） |
| `stillfail-admin` | 管理后台，纯静态 | `admin.still.fail`（Custom Domain） |
| `stillfail-preview` | 预览页，纯静态 | `preview.still.fail`（Custom Domain） |
| `still-fail-site` | 官网，纯静态（`pnpm build:site`，`python3 cloud/deploy.py site`） | `Comma`（Custom Domain） |

`cloud/deploy.py [api relay web admin preview]`（需 `wrangler login` 和 docker），只部署改动的 Worker；只有部署 relay 会断开 relay 连接。部署目录 `~/stillfail-deploy`（`COMMA_STATION_DEPLOY_DIR`）：`google-oauth.json`、`keys.json`（丢失会让所有人重新登录、所有 station 重新加入）、`posthog.json`、`axiom.json`（[telemetry.md](telemetry.md)）。本地联调：`cloud/test/dev.ts`（miniflare）配 `iroh-relay --dev`。
