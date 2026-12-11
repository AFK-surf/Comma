# Task 跨 Station

Task 是放在一个 Station（host，Salix 或设备 station）上的一段对话；Message 只存在 host 上，Session 和其执行历史只存在它所在的 Station 上。请求走 station transport（`src/jobs/remote.ts` 的 `handle`），只要求同 workspace，不需要 `remoteJobs.allow`；host 是 Salix 时走 connector 连接。`task` 是 host 上的地址（station 上 `EMBER/<ts>`），`session` 是参与方 Session 的 key。

## Station 之间的请求

| 请求 | 方向 | 要点 |
| --- | --- | --- |
| `task.invite` | host → Station | `start`（`requester`、`runtime`、`model`、`effort`、`title`，编码 Task 另有 `repo`）、`answered`、`replace`、`links`、多席 `slot`/`join`。回 `session`、`thread`；跑不了回错误 |
| `task.put` | host → 参与方 | `messages`（`seq`、`author`、`text`、`declared`、`at`、`files`、`milestones`、`id`）、`through`、`answered`（多席 `answered_by_slot`、`deliver_to_slots`、`visible_to_slots`、`roster`）、`links`。回 `through`；无 thread 回 `unknown`，Session 都结束回 `gone` |
| `task.post` | 参与方 → host | `text`、`key`（同 key 只写一条）、`declared`、`milestones`、`files`、`cannot_start`、`turn_failed`（`failed`、`exited`、`oom`、`auth`、`rate_limit`、`no_result`）。写进 Task 才回 `seq` |
| `task.post_file` / `task.posted_file` / `task.file` | 双向 | 分段 base64 ≤ 256 KiB，按 offset 续传；一条 post ≤ 20 个文件、合计 1 GiB；以声明长度为准，不合格回复保留已验证部分重试 |
| `task.leave` | host → 参与方 | 中断并离开 thread，之后的 post 被拒；`release_worktree` 时分离 HEAD、保留提交和文件 |
| `task.history` | Salix → 参与方 | `before`、`limit`（≤ 200）；回最新一页 transcript（≤ ~600 KB）和按模型、账号的 `usage` |
| `task.hello` | 参与方 → host | `tasks: [{task, fetched}]`，连上时发一次 |
| `task.status` | host → 参与方 | 只读：`state`（`running`、`waiting`、`idle`、`cannot_start`、`gone`）、`pending`、`for_ms`（时长）、`last_failure`；编码 Task 另回 `dirty`、`unpushed`；多席 `{all: true}` |
| `task.diff` / `task.pull_request` | Salix → 编码 Station | 相对 `base_ref` 合并基点的改动（补丁 ≤ 2 MiB、≤ 1000 文件、提交 ≤ 100）；推送后 `gh pr create` |
| `task.tools` / `task.tool_call` | 沙箱 → Salix | 见 [agent runtime](../../../docs/agent-runtime.md#tool-calls-from-a-tasks-station)；只在 `tasks.offerSalixTools` 的平台沙箱上（否则 `not_a_sandbox`） |
| `task.read` / `task.say` | Salix → 本 station | 仅经本 station 的 connector，读写它托管的 Task（`station:<station_id>:<thread>`） |

- 编码 Task（[coding sandboxes](../../../docs/compute-devices.md#coding-sandboxes)，`src/tasks/coding.ts`）：worktree 建好前不起任何一轮；Station 从不自动提交或推送。沙箱里没有 GitHub token：git 和 gh 只读 L4ES 每次启动换新的 `/run/sbx/secrets/SBX_GITHUB_TOKEN`，不进任何进程环境。
- 换模型或换地方（Salix `SalixIM.TaskRun`，station `POST /threads/:id/run`）：先邀请新位置，失败则什么都不变；成功后原参与方收到 `task.leave`。Salix Worker 正在跑一轮时不换（`task_running`）；有 repo 的 coding Task 不换。

## 送达规则

- **Message 进了 Task 就一定送到**：host 按参与 Session 记 `sent`，对方回答才前移；触发于新 Message、host 启动、拿到名册、`task.hello`。无定时轮询、无期限、不丢。
- 连不上就等 `task.hello`；Group Cloud VM 每次给时请求一次唤醒；启动中的沙箱先收到 `station_profiles` 再标 `ready` 后才给（最多重试 3 次）。读不出是否需要唤醒时不唤醒也不丢，按 `PUT_AGAIN_MAX_MS` 退避重读。
- 参与方按 seq 去重；runtime 起不来时 Message 留在待处理并退避重试（`startAgain`），有待处理时 Station 不算空闲。
- `fetched` 小于 `sent` 时回退重给；`unknown` 时用存下的 `start` 重新邀请并从头给。
- **答过的不再答**：host 每次给都带 `answered`（多席 `answered_by_slot`），Station 把不超过它的未听投递记为已听，多席绝不跨席清除；Session 发出结束一轮的 Message（`all_done`、`need_help`）才推进。旧版本一方从存档恢复后可能重答。
- 人的已读记在 host 上，与 `sent` 无关。

## 在 station 上的样子

host 的 Task 即自己的 chat；参与方为 Task 开 thread（`TASK/<ts>`，surface `task`），ts 用 host 的 seq。带文件的 Message 先记 `task_arrivals` 再取齐文件后按序交给 Session。Salix 侧用户文件经 Router VFS 绑定（每条 ≤ 64 个），用户填写的 blob 引用不能授权读取。所有 Task 都不支持卡片；milestone（每条 ≤ 80 字符、每条 Message ≤ 20 个）只进 Activity，不交给 Session、不算未读。
