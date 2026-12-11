# Comma 设计

Comma 是团队聊天里的 coding agent 服务：每个 Slack 或网页对话落到一个持久 agent 会话（Claude Code 或 Codex），会话在 hot / warm / cold / 归档之间流转，有新消息自动恢复。本文只记录约束，实现以源码为准。

## 1. 边界

- station 负责聊天接入、会话身份与状态、入站持久化、结束状态约定、后台任务、账号池、进程、workspace 与归档、可观测性；agent loop、上下文压缩、内置工具属于 Claude Code / Codex，Comma 不改写。
- still.fail cloud 只管人（账号、workspace、成员凭证）；客户端经 iroh 直连 station，不经业务服务器（[cloud.md](cloud.md)）。

## 2. 进程结构

TypeScript station（`src/`，随发布包 Node 运行）+ 三个预编译原生件：启动器 `comma-station`、每个 agent 一个 runner、iroh/图片 Node 插件（[station-ts.md](station-ts.md)、[station-ts-native.md](station-ts-native.md)）。由 launchd 或 systemd 用户服务托管；桌面端以 `--with-parent` 启动自带的一份。全程只用一个用户运行。

## 3. 聊天接入

- 入站事件**先写库再 ack**；写库失败不 ack，让 Slack 重投；按 thread + ts 去重。中途加入 thread 时先补记之前的消息（不投递）。
- 会话方式（多会话 / 单会话）见 [operations.md](operations.md)；每条消息都转给 agent，由 agent 判断相关性。

## 4. 会话

会话状态变更在其 actor 内串行。runtime、model、effort、profile 只能在 turn 之间改（`POST /sessions/:key/settings`），换 runtime 后另起运行时会话，key、thread、文件不变。输入：空闲 `prompt`，turn 中 `steer`，不能 steer 时留在待投递队列。

## 5. 运行时驱动

接口 `src/agents/runtime.ts`；turn 失败归一为认证失败、限流、模型错误、进程退出、其他。
- Claude：成败看 `result.is_error` 而非 `subtype`；第一个 401/403 的 `system/api_retry` 即判认证失败并中止。每会话一个 `claude -p` 进程。
- Codex：每账号一个共享 app-server；会话配置（MCP token 等）经 `thread/start` / `thread/resume` 的 `config` 按 thread 传，绝不放进进程环境；thread 必须以 `approvalPolicy: "never"` + `sandbox: "danger-full-access"` 启动，否则 MCP 调用被拒。
- 子进程 stdin 必须由驱动持有或显式关闭（两个 CLI 都读 stdin）。

## 6. 给 agent 的工具（MCP）

HTTP MCP（工具定义在 `src/tools/`），每会话独立 token，agent 不能冒充其他会话；`slack_api` 不能写别的会话所在 thread。Claude 经 `--mcp-config` + `COMMA_STATION_MCP_TOKEN`；Codex 经 thread `config`（`mcp_servers.comma-station.*`）。MCP 端点打开前不开始任何轮次。浏览器工具（`COMMA_BROWSER_MCP_CONFIG`，`src/agents/browser-mcp.ts`）是 stdio Playwright 例外。

## 7. 结束状态约定

- 最终回答不自动转发：agent 用 `chat_post`（`to` 指明 thread）发送，每个 turn 声明 `all_done` / `need_human` / `waiting`（旧 `final` / `block` 仍接受）；未声明最多提醒 `maxNudges` 次。
- 认证失败重开进程一次，用续写提示，不重放原请求；限流换 profile；其他失败说明后不自动重试。

## 8. 后台任务

`job_start` 在独立进程组执行，结束时通知 agent（`comma-job notify <文字>` 可随时通知）；带 `port` 的 web 服务退出后递增间隔重启，成员经 cloud 链接打开。station 重启后任务继续或重启并告知 agent。

## 9. 账号池

profile = 配置目录 + 接入方式 + 启用模型 + 登录与额度缓存。新会话只在启用所选模型且可用的 profile 中挑；已有会话尽量留在原账号。运行时会话记录按 runtime 放在共享目录，换账号 resume 不迁移（`runtime_sessions` 记顺序）。

## 10. 内存

hot（turn 中）绝不驱逐或暂停；warm 保留 `warmMinutes`；空闲 Claude 进程超过 `maxWarmClaude` 时按最久空闲回收。每个 runtime 进程独立进程组，进程组 ID 和启动时间记入 SQLite，启动时按启动时间确认后清理遗留（防 pid 复用）。

## 11. 磁盘

- 不重复存运行时原始事件；规范 clone 放 `<数据目录>/repos`，会话从它建 worktree。
- `autoArchiveDays` 自动归档（无运行、无后台任务、无待投递、不在 `need_human`、发起人无未读、无单会话连接）；布局见 [station-storage.md](station-storage.md)。删除会话不删运行时会话记录。
- resume 只依赖会话记录文件：Claude `$CLAUDE_CONFIG_DIR/projects/<cwd 编码>/<id>.jsonl`（路径编码 cwd，workspace 路径不得改变）；Codex `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-…-<id>.jsonl`。

## 12. 存储

SQLite `station.db`（[station-storage.md](station-storage.md)）；运行时记录在 `<数据目录>/transcripts/<runtime>`，各 profile 的 `projects/` / `sessions/` 链接到那里。

## 13. 可观测性

管理页经 iroh 连 station；不在 workspace 里的 station 不干活，`comma-station status` 说明原因。错误上报与追踪默认关闭（[telemetry.md](telemetry.md)）。
