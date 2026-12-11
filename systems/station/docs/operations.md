# 运行 Comma

## 安装与启动

在 [Comma web](https://app.still.fail) 的 workspace 设置里添加 station，运行页面生成的一次性命令：发布包装到 `~/.comma-station/app`，`stillfail` 链接进 `~/.local/bin`，注册 launchd / systemd 用户服务。`comma-station update` 更新，`comma-station status` 查看绑定与连接；默认空闲时自动更新（`"autoUpdate": false` 关闭）。station 必须加入 workspace 才工作。数据目录 `~/.comma-station`（`COMMA_STATION_DATA`，兼容 `EMBER_DATA`）；开发测试必须用独立数据目录，不碰有真实会话的 station。更新经启动器（`native/launcher`，SIGUSR2）原地交接，轮次、运行时和 job 不断。

## 管理界面

从 workspace 经客户端 core 带成员凭证连接（[cloud.md](cloud.md)）。本机 4760 只重定向到 cloud；4750 是 agent MCP 端点，绝不对公网暴露。

## config.json

改完需重启：

```json
{
  "connects": [
    { "id": "ds", "kind": "slack", "mode": "multi-session",
      "bind": { "runtime": "claude", "profile": "claude-ocg", "model": "deepseek-flash" },
      "slack": { "appToken": "xapp-…", "botToken": "xoxb-…" } },
    { "id": "ops", "kind": "slack", "mode": "single-session", "requireMention": false,
      "bind": { "runtime": "codex" }, "enabled": false }
  ],
  "profiles": [
    { "id": "claude-ocg", "name": "OpenCode Go（Claude Code）", "runtime": "claude", "home": "homes/claude-ocg",
      "access": { "kind": "opencode-go", "key": "…" } },
    { "id": "codex-main", "runtime": "codex", "home": "homes/codex-main", "access": { "kind": "subscription" } }
  ],
  "maxNudges": 2,
  "warmMinutes": 30,
  "maxWarmClaude": 4,
  "autoArchiveDays": 1,
  "telemetry": { "errors": false }
}
```

- 连接的 `id` 是会话记录的一部分，创建后不要改；`bind.profile` 省略时由账号池挑。`autoArchiveDays` 为 0 不自动归档。
- 订阅登录对 `home`（相对数据目录）登录一次：`CLAUDE_CONFIG_DIR=<home> claude` 或 `CODEX_HOME=<home> codex login`。`env` 里的 `{route}` 替换为会话路由 ID（Codex 为账号 ID）。
- `access`：`subscription`；`opencode-go`、`anthropic-api`（要 `key`）；`api-provider`（`provider` + `key`，Azure OpenAI、Cloudflare、`custom` 还要 `endpoint`）；`env`。只有 Chat Completions 的服务商不跑任何运行时。
- `mesh.port`（1–65535）：IPv4 QUIC 固定绑定 `0.0.0.0:<port>` 供防火墙放行；占用或非法时不上 mesh（日志 `mesh stopped`），更新交接时最多 40 秒连不上。
- `telemetry.errors` 默认关闭（[telemetry.md](telemetry.md)）。共享记忆和 skills 在 `<数据目录>/agent/`。

## 会话方式

- **多会话**（`multi-session`）：每个 thread 一个会话，@ 它开始；私聊直接开会话。
- **单会话**（`single-session`）：连接看到的所有 thread 进同一会话；`requireMention: true`（默认）时只进被 @ 的 thread。
- agent 回复必须用 `to=` 指明 thread，没有默认位置。Slack 中 `@名字 <任务>` 开始，`-stop` 中断当前 turn。

## 原生部分

预编译，见 `scripts/native.ts`。不要在不同检出路径之间共享 Cargo target：vendor 的 iroh 会按路径各编一份，rustc 报 E0308「multiple different versions of crate iroh_relay」。
