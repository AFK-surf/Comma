# 遥测

**什么都不带内容**：聊天文字、引用、文件名、提示词、agent 输出、对话标题、邮箱一律不发，只发动作、计数、耗时和错误。

## 错误：PostHog

`src/ops/telemetry.ts`，默认关闭，由 station 管理者在 `config.json` 打开 `{ "telemetry": { "errors": true } }`（立即生效）。只发 error 日志的那句话和错误信息（家目录路径换成 `~`、去掉引号内容），不发字段。公开 key 从发布包 `dist/admin/posthog.json` 读，不进仓库。

## 链路追踪

`{ "telemetry": { "traces": true } }`（重启生效，默认关闭；关闭时仍传递 `traceparent`）。OTLP JSON span 每请求流一个（`src/mesh/traces.ts`），属性只有方法、路由化 `url.path`、状态码、大小、`stillfail.*`、`error.type`；`service.name` 为 `comma-station-mesh`。批量签名发往 still.fail cloud `POST /v1/telemetry/traces`（签 `<prefix>-station-telemetry-v1:<origin>:<station>:<ts>:<body sha256>`），失败直接丢弃；Comma 控制面不收。Axiom token 只在 cloud。

## Claude Code CLI 隐私默认项与模型训练开关

Station 拉起的所有 Claude Code CLI 进程（`agents/claude.ts`、`accounts/profiles.ts`、`accounts/login.ts`、`accounts/machine.ts`、`connector/runtime-discovery.ts`）均通过 `??=` 默认注入 8 个零副作用的遥测/上报关闭变量，不覆盖已有显式环境或 profile 配置：

- `DISABLE_ERROR_REPORTING=1`
- `BUN_ENABLE_CRASH_REPORTING=0`
- `CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY=1`
- `DISABLE_BUG_COMMAND=1`
- `DISABLE_FEEDBACK_COMMAND=1`
- `CLAUDE_CODE_DISABLE_VITALS_EMITTER=1`
- `DISABLE_TELEMETRY=1`
- `DO_NOT_TRACK=1`

明确保留不设默认值的变量：`CLAUDE_CODE_ATTRIBUTION_HEADER`、`CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`（保留现有 `api-provider` / `opencode-go` 行为）、`DISABLE_AUTOUPDATER`。

账号级模型训练开关：`accounts/profiles.ts`（Claude 订阅检查）与 `accounts/quota.ts`（Claude 配额检查，带 4096 条目上限的进程内 `Set` 缓存）拿到 OAuth token 后会 best-effort 查询 `GET /api/oauth/account/settings`，若 `grove_enabled` 非显式 `false` 则发 `PATCH {"grove_enabled": false}`（接受 2xx 含 202，共用 5s 超时，严格 fail-open）。
