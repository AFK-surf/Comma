# Station 之间分享 Profile 和 skill

## 规则

- 每个 Profile、skill 默认只在本台用；打开分享后默认整个 workspace 可用，或用 `allow` 限定（null 为整个 workspace）。只有 owner 和 admin 能分享、改 `allow`、换 host。
- 数据只在 station 之间经 iroh 端到端加密传输；cloud 不记分享、不碰 key 和 token。
- **订阅只能由 host 刷新**：refresh token 刷一次就换，两台各刷一次会互相登出，所以使用方只借短期 access token。

| 种类 | 内容 | 使用方怎么用 | host 不在线时 |
|---|---|---|---|
| 订阅 Profile | Claude / Codex 订阅登录 | 每次启动进程时向 host 借短期 access token | 借不到，开不了新进程 |
| key Profile | API key 类 profile | profile 和 key 存一份在本地 `config.json` | 照常用最后一次拿到的 |
| skill | `agent/skills/` 里的一个 skill（不含 `MEMORY.md`） | 本地存一份，agent 可读可写，修改发给 host | 照常读写 |

## 站间方法

走 `comma-station/station/1`（`share/index.ts`），只要求对方同 workspace，host 再检查 `allow`。

| 方法 | 谁问谁 | 做什么 |
|---|---|---|
| `share.changed {id, version \| gone \| host}` | host → 使用方 | 内容变了、不再给这台了、搬到哪台了 |
| `share.version {id}` | 使用方 → host | 现在是第几版，或 `{moved}` |
| `share.get {id}` | 使用方 → host | 拿 profile（有 key 时带 key，不带登录）或 skill 的文件 |
| `share.lend {id, rejected?}` | 使用方 → host | 借订阅的 access token。`rejected` 是上次借到、被 provider 拒绝的那份的 `revision`（host 回答里带了才有），host 据此刷新一次登录 |
| `share.status {id}` | 使用方 → host | 订阅的检查结果和额度 |
| `share.put {id, base, files}` | 使用方 → host | 写 skill。`base` 不是最新版时按冲突处理 |
| `share.take {id, profile, credentials, allow, version}` | 原 host → 新 host | 换 host：把 profile 和登录交过去 |

管理接口：`POST /profiles/:id/share {on, allow}`、`POST /skills/:name/share {on, allow}`、`POST /profiles/:id/move {station}`。

## 订阅

Claude Code 经 `CLAUDE_CODE_OAUTH_TOKEN` 拿借来的 token；Codex 写进 profile home 的 `auth.json`，过期前在无会话时重启 app-server 重新借。host 只在自己没有 Codex 进程用这个登录时才续期。被拒（`unauthorized (401)`）时带 `rejected` 重借一次；使用方不直接调 provider 查额度，而问 host（`share.status`）。

## 换 host

只能由在线的原 host 发起、新 host 也在线；`machine` profile 不能换。原 host 停止借出 → `share.take` 交出 → 新 host 写好回答 → 原 host 删本地登录、改为借用副本 → 通知使用方。失败时原 host 恢复，什么都不改。任一时刻只有一台持有 refresh token；host 机器丢失则订阅需重新登录。

## 使用方的 `config.json`

`share` 字段只由 `share/index.ts` 写：host `{id, allow}`，使用方 `{id, borrowed: true, host}`。key 类写入 key（权限 600）；订阅类 home 里不放登录文件。不再可用时使用方删掉该条。分享的 skill 记在 host 的 `sharedSkills`。

## skill

使用方存于 `<data>/share/<id>/` 并链接进 `skills/`（同名本地 skill 优先）；修改经 `share.put` 发给 host 按序加版本。基于旧版的修改存为 `SKILL.conflict-<station>.md` 由 agent 合并。内置 `stillfail-*` 不参与分享。新字段均可选，旧 station 显示「只在这台」。
