# 遥测

**什么都不带内容**：聊天文字、引用、文件名、提示词、agent 输出、对话标题、邮箱一律不发，只发动作、计数、耗时和错误。

## 错误：PostHog

`src/ops/telemetry.ts`，默认关闭，由 station 管理者在 `config.json` 打开 `{ "telemetry": { "errors": true } }`（立即生效）。只发 error 日志的那句话和错误信息（家目录路径换成 `~`、去掉引号内容），不发字段。公开 key 从发布包 `dist/admin/posthog.json` 读，不进仓库。

## 链路追踪

`{ "telemetry": { "traces": true } }`（重启生效，默认关闭；关闭时仍传递 `traceparent`）。OTLP JSON span 每请求流一个（`src/mesh/traces.ts`），属性只有方法、路由化 `url.path`、状态码、大小、`stillfail.*`、`error.type`；`service.name` 为 `comma-station-mesh`。批量签名发往 still.fail cloud `POST /v1/telemetry/traces`（签 `<prefix>-station-telemetry-v1:<origin>:<station>:<ts>:<body sha256>`），失败直接丢弃；Comma 控制面不收。Axiom token 只在 cloud。
