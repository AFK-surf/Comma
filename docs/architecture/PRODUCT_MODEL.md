# Comma 核心产品概念模型

产品概念与关系的语义入口；领域实体与实现链接见 [DOMAIN_CONCEPTS.md](DOMAIN_CONCEPTS.md)，图见 [架构导览](README.md)。模块名、进程名和表名不能反过来定义产品概念。

## 核心概念

| 概念                | 面向用户/产品的定义                                    | 关键关系                                                                                        |
| ------------------- | ------------------------------------------------------ | ----------------------------------------------------------------------------------------------- |
| 用户                | 登录产品、获得授权并发起工作的人                       | 用户通过 Owner 或 Membership 获得范围访问权；用户不是 Agent，也不是 Runtime Session 的 Owner    |
| 账户与授权范围      | 决定用户能看见和管理什么                               | Comma 中是 Workspace；BFT 中是 Organization + Membership                                          |
| Agent 工作范围      | 一组 Agent、Conversation、能力和运行环境共同工作的范围 | Comma 中仍是 Workspace；BFT 中是 Agent Swarm；账户范围可以尚未创建任何 Agent 工作范围             |
| Router              | 配置后成为工作范围内唯一的当前协调 Agent               | 一般状态为 0..1；只有 chat-ready / active execution scope 才要求恰好一个 Router                 |
| Worker              | 完成具体任务的 Agent                                   | 每个范围可以有多个 Worker；同一 Worker 可以处理多个独立 Task                                    |
| Assistant Chat      | 用户与当前 Router 的长期可见对话                       | Comma: one fixed Router Conversation per current Group. BFT has no dashboard Assistant Chat.                                                         |
| Agent Task          | Router 或 Worker 委派的独立、可持久工作对象            | 对应一个 `agent_task` Conversation；当前 Router `im_api.internal.task.create` assigns one responsible Worker |
| Task lifecycle      | Task 对外可见的粗粒度生命周期                          | 只有 Conversation `status` 一份权威；Gate progress 不是第二套 Task 状态                         |
| Gate / Progress     | Gate 定义阶段；Progress 是 Gate 的一次具体 activation  | 每次 activation 只指向一个普通 Agent Participant；可分叉、汇合和有界循环                        |
| Human review        | 人类接受自己实际审阅过的 Task 结果                     | 自动化成功停在 `ready_for_review`；精确 version 验证后才能进入 `completed`                      |
| Conversation        | 用户和 Agent 可见的协作消息事实边界                    | `user_chat` 和 `agent_task` 是主要 kind；一个范围内可以有很多 Conversation                      |
| Message             | Conversation 中有序保存的可见事实                      | sender 是具体用户、Agent 或 Provider 身份                                                       |
| Participant         | Conversation 的接收目标                                | 决定消息通知谁；Participant 不是 Message sender 的同义词                                        |
| Runtime Session     | Agent 处理输入、执行模型和工具的上下文                 | Session 属于 Agent runtime；已配置 Router 是 1:1，Worker 是 0:N                                 |
| 工作结果 / Artifact | Task 或主动工作产生的可见结果                          | 由 Task 产生，可以继续被用户或 Agent 使用                                                       |
| Comma Center Recommendation | 当前 Workspace 成员的结构化 briefing 产品 projection | 不是 Conversation Message；prompt action 只把文本暂存到 composer，用户手动发送才进入 Assistant Chat path |

## Comma 与 BFT 的产品命名

| 稳定抽象            | Comma                                                | BridgeForTeams                             |
| ------------------- | -------------------------------------------------- | ------------------------------------------ |
| 产品用户            | Comma User                                           | BFT User                                   |
| 账户与授权范围      | Workspace，同时承担 Agent 工作范围                 | Organization，通过 Membership/RBAC 授权    |
| Agent 工作范围      | Workspace 对应的当前 Salix Group                   | Agent Swarm；当前代码历史名为 `Project`    |
| 当前 Assistant Chat | 当前 Group 共用一条固定 Router Conversation | 无（My Space 已移除）                      |
| Agent 团队          | 0..1 当前 Router + 默认/后续 Worker                | 0..1 当前 Router + 0..N Worker Agent       |

BFT `Project` 在产品语言里是 Agent Swarm，不是项目管理对象。Comma Workspace 同时是授权范围和 Agent 工作范围。

## Task delegation

Task 是一个 `agent_task` Conversation，只有一个 responsible Worker；Router 用 `im_api.internal.task.create`（`agent_id` + 自包含 `content`）创建，Worker 发结果 Message，Router 拥有 status。`completed` 不等于人工接受：人工接受是单独的 exact-version 操作。详见 [Tasks](../salix/tasks-background-execution.md)。

[Loop Task](DOMAIN_CONCEPTS.md#loop-tasks)：一个 cadence、一个交付承诺。Router 在同一次 `task.create` 传 `loop`（`cron` + IANA `timezone`、`every_minutes` 或 ≤ 32 字符的 `events`），不为每次运行建 Task，不用 `schedule`，不自己调 `loop.build`/`loop.create`。`max_runs`、`ends_at`、`until` 只来自用户明说；无 cadence 时先问一次。服务端只校验 `loop` 值与位置（Salix 或 sandbox）。
Loop Task 在两次运行间保持 `active`；Loop 未结束时拒绝 `ready_for_review`；到次数或截止时间服务端结束 Loop、完成 Task；完成、取消、失败或归档永久结束 Loop；`task.update` 带 `loop` 和 `command` 可给已结束的 Loop Task 新 Loop。

## Single Session

每个已配置的当前 Group Router Agent 只有一个 canonical Agent Runtime Session（不是整个产品只有一个 Session）。

| 关系                                                               | Cardinality | 含义                                                                                                                         |
| ------------------------------------------------------------------ | ----------- | ---------------------------------------------------------------------------------------------------------------------------- |
| 账户与授权范围 → Agent 工作范围                                    | 0:N         | BFT Organization 可以尚未创建 Agent Swarm                                                                                    |
| Agent 工作范围 → 当前 Router                                       | 0..1        | 未配置/准备中的范围允许没有 Router；chat-ready 范围恰好 1 个                                                                 |
| 已配置的当前 Router → Router Runtime Session                       | 1:1         | `router_session_id` 持久化在 Router agent control record 上                                                                  |
| 带当前 Router Participant 的 Conversation → Router Runtime Session | N:1         | 多个用户 Chat、Task 通知和其它 Router 入口共享同一个长期执行上下文；没有 Router Participant 的 Conversation 不进入该 Session |
| Comma Group → 固定 Router Conversation                               | 0..1        | chat-ready Group 恰好一条；同 Group 用户复用该 Conversation，不再建立 Comma User×Group Chat                                   |
| Worker → Worker Runtime Session                                    | 0:N         | 目标 Worker 按 Task 使用新 Session；Worker 委派者可以复用 origin Session                                                     |

- 所有用户可见回复都由 Agent 显式调用 `im_api.internal.send_message`，经 `ConversationServer -> ConversationActor` 追加；`end_turn` 和 assistant 文本不写 Message，读接口也不从 Runtime transcript 投影消息。
- 控制面改 `router_agent_id` 是低频显式操作，不是负载均衡或故障转移；Comma 在下一次发送前 reconcile Router Participant，此前 activity 流 fail closed。
- 例外：Router-bound Slack、Feishu、Telegram、WeChat、Signal 直接入站不落 Conversation Message，但仍进入同一个 canonical Router Session。

## “Session”同名概念消歧

| 名称                           | Owner / 用途                                     | 是否是 Single Session 所指对象             |
| ------------------------------ | ------------------------------------------------ | ------------------------------------------ |
| Comma/BFT Auth Session           | 产品身份、Cookie/Bearer、登录与撤销              | 否                                         |
| Electron Session / Lease       | Main 中的凭证 custody 和桌面并发隔离             | 否                                         |
| Salix Agent Runtime Session    | Agent 的模型、Tool、Wait、Runtime state 上下文   | 是                                         |
| `work_session` Conversation    | BFT 展示一次工作日志的 Conversation kind         | 否                                         |
| Provider native thread/session | Connector 本机用于 Codex/Pi/Kimi 恢复的 identity | 否；它只能映射到一个 Salix Runtime Session |

## Compute 与 Service Route

Comma Workspace 与 BFT Agent Swarm 是 Compute Environment 唯一的产品 owner；普通成员不能选择 Cloudflare 或 Agent VMM。共享 Compute SSOT（`SalixStore.Compute`）以 exact revision、generation、connection epoch 拒绝迟到结果。Service Route 是 capability-gated authority，每次访问都重查两端 generation、Environment authority、capability 与 expiry，不支持的能力 fail closed。

## Comma Center Recommendation

`Member × Workspace` 的产品 projection（`Comma.Recommendations`），不是 Conversation Message。`send_to_comma` 与 `open_task_form` 只把文本暂存到 composer，用户手动发送才进入 Assistant Chat。客户端只注册 `text-list@1` 和 `media-list@1`；远程图片只经 Electron Main 的 `recommendationMedia.load`（credential-free HTTPS、DNS pin、重编码 PNG），Web 不做远程图片 fallback。

## 维护

产品概念与关系由维护者按真实用户路径和代码语义维护，不能由依赖图推导。`pnpm architecture:validate` 只发现锚点漂移，语义须由独立架构评审确认。Comma/BFT 只允许 internal Router 是产品约束，不是 Salix 平台不变量。
