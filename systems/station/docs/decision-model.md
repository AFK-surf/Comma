# 自动决策

默认关闭，只有 Workspace 管理员能保存配置或触发检查；各站只存 `automaticDecisions.completion.{enabled,model}`，凭据由 Profile 管理。

## 模型和连接

候选来自 Profile 能力发现，合成探针验证原生 Jev 概率或关闭 thinking 的单 token logprobs；模型名不证明可用，生成的"置信度"不当 logits。临时失败时换同模型的另一个 Profile，不换模型。OpenCode / OpenCode Go 每个请求带 `x-opencode-session: <uuid>`。来源：API 服务商 Profile 的 chat_completions（只有 Responses 或 Anthropic 接口的不行）、Codex Profile 的 API key 配置（订阅 OAuth token 不当 API key）、Jev（`TYPESAFE_API_KEY` / `JEV_API_KEY`，可选 `TYPESAFE_BASE_URL`，只用于自动决策）。

## 归档建议

`all_done` 后后台询问是否还有事要做，不阻塞 agent。策略存 `archive_policy` 表（默认见 [archive-policy.ts](../src/sessions/archive-policy.ts)）；推荐归档选项概率之和达到阈值才推荐（概率未校准）。推荐记在 `archive_suggestions`，chat 有新消息即失效；用户选「保留」的不显示。判断期间设置或消息变化则作废；结果写入 `decision_checks`，不存正文或凭据。客户端不轮询。
