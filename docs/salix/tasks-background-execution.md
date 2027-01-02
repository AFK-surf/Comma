# Tasks and background execution

Lifecycle transitions, watches, and Loop admission are tested in `salix_im` and `salix_agent` (`loops`). This page keeps status semantics, external APIs, and limits.

## Canonical lifecycle

Task status is Conversation-owned; cards only project it. Provider cards and client timeouts never complete, cancel, or reopen a Task. `escalated` (clients: Needs input) means blocked work needs the initiator. A Worker ending a turn never sets review status by itself. Report failed status writes truthfully.

## Ordinary Tasks

One primary Worker and at most six Worker Sessions; Routers own delegation and status, Workers publish Messages. A Task and its first command commit together. `SalixIM.TaskWorkerWatch` reminds a silent Worker once (`task_worker_nudge`), then tells the initiator once (`task_worker_stopped`); clients hide these watch Messages.
A Worker that published a result and then settles a Router follow-up with `end_turn(outcome: "done", no_reply: true)` gets no reminder; the Router gets one `task_status_pending` for that result. A follow-up is a Message the Router wrote itself. A person's Message, a new Task command, or a runtime Message under the Router's name (such as `task_mail_followup`) still needs a result (owner decision, 2026-12-17).

For a final text answer in Comma, the Worker sends the full answer in a separate Task Message. It keeps execution notes in `end_turn.reason`. The Router reviews the answer before it sends. It can use the `task_message_text` parameter in `im_api.internal.send_message` to include the full text from its current input. The send must go to the Task's original Comma chat and reply to the resolved parent Message.

### Multi-session Tasks

`sessions` 1..6 with `initial_wake` `primary | all`, or `im_api.internal.task.add_session` (Router-only). Loop, Collaborative, Triage, Scheduled, and Task Graph Tasks return `:bad_request`. Secondary `target_key` matches `^[a-z0-9][a-z0-9_-]{0,31}$` excluding `all`, `router`, `delegator`, `lead`. Explicit `mentions` or a leading `@slot` wake only the addressed slots; otherwise (or `@all`) every other participant wakes. A station's notice about its own Session's turn (`task_turn_failed`, `task_run_blocked`, `task_turn_stopped`, or `station_notice`) wakes no Worker Session: it wakes only the other participants, such as the Router. `TaskExecution` grants apply only to the primary.

## Station Tasks

A Task with `runs_on` runs its Worker Session on that station ([sandbox](../compute-devices.md#coding-sandboxes)) through `SalixWeb.StationTasks` (`task.put`, `task.post`). `SalixIM.StationTaskWatch` replaces the Worker watch there; thresholds live in `config :salix_im, :station_task_watch`:

| Stage | Meaning | Default |
| --- | --- | --- |
| `vm_not_ready` | Cloud VM or sandbox not ready | 10 min |
| `station_offline` | Station offline | 10 min |
| `not_given` | Delegation not delivered | 10 min |
| `running` | Session working; never reminded | 2 h (info) |
| `idle_no_reply` | Idle without reply: one nudge, then `task_worker_stopped` | 10 min |
| `cannot_start` | Turn cannot start (`last_failure`) | 10 min, immediate for sign-in, quota, billing |
| `given_no_reply` | Delivered, status unknown | 30 min |

Logs `station_task_stalled` and `salix.station_tasks.stalled.total{phase, kind}`; `comma_alerting:station_task_stalled` (P2) fires for `cloud_vm` and `sandbox` except `running` and `given_no_reply`. A Task's own sandbox (not a member's shared one) whose start billing refused in its current generation, after the Task was told, is checked again and not logged as stalled while the refused work covers the delegation (`billing_refused_seq >= epoch`).

## Continuation and containment

Follow-ups target the intended Task, not the latest active one. An overdue schedule trigger never causes unbounded fan-out. A non-`active` Task skips windows and keeps its Schedule ([rules](../observability.md#task-schedule-lifecycle)).

## Background loops

A Loop is Agent-owned C run by spinfoam on its lease holder ([SalixAgent.Loops](../../systems/apps/salix_agent/lib/salix_agent/loops.ex)); [Loop Tasks](../architecture/DOMAIN_CONCEPTS.md#loop-tasks). `loop.create` pins path and SHA-256; a changed or deleted file fails the load. Product-bound Loops wait to load until `:loop_authorization_adapter` registers so their pinned dynamic tools are included. Faults — and non-zero exits whose last failed built-in host call was a transient store, delivery, or control-plane error — reload at most 3 times per hour, then `failed`. Incarnation checks distinguish transient store outages from real incarnation mismatches, and polling proactive watches bind each dedup key to its observation hash, replay failed checkpoint commits without re-notifying, and back off up to 6 consecutive failed cycles.
- Trigger `every_minutes` or `cron` + IANA `timezone`; limits `max_runs`, `ends_at`, `stop_condition`.
- Closed capability allowlist: `agent.notify`, `loop.state.*`, `loop.ack`, `loop.log`, `loop.next_run`, `safety: read` tools, `env.*`, `device.*`, `ssh.*` (`ssh.download` only to `/drive`), `im_api.internal.read_conversation`, Feishu/Lark `loop_read` reads, Slack `get_channel_history` and `get_thread_replies` (`loop_read`; before each page, `conversations.info` must show a non-archived channel the bot is in, not a DM or group DM, else fail closed), `composio.execute`, `web.http_request`, `decide`, and `im_api.internal.task.create` once the Cloud VM retires. No other writes. Calls carry the principal `schedule|loop:<id>|<creator>`. Setting `read_only: true` restricts only guest capabilities to `agent.notify`, `loop.*`, `safety: read` tools (excluding `env.*`, `device.*`, `ssh.*`, `live_activity.*`), `im_api.internal.read_conversation`, and `loop_read` reads, with no pinned dynamic tools (the woken Worker still runs with its own turn permissions); replacing a Task Loop keeps `read_only: true`. Enforcement runs on the node executing this release.
- Task Loop replacement and `pause_until_device` both refuse a Loop paused by `user` or `admin` (`:user_paused`) until resumed explicitly; an `admin` pause cannot be downgraded to `user`.
- Budgets: `agent.notify` 6 wakes per 10 min, `im_api.*` reads (Feishu, Lark and Slack together) 300 per 15 min; a full hour exhausted pauses (`budget`). Tool replies ≤ 16 KiB (`truncated: true`).

Events: `POST /v1/agent-groups/:group_id/loops/:loop_id/events` (group key) or `POST /v1/loop-webhooks/:secret` (`loop.webhook` enable/rotate/revoke; JSON ≤ 2 MiB, Composio ≤ 512 KiB, no Authorization header; unknown secret `404`). `202` means stored, not run. Payloads are data and never widen authority; `_webhook` is server-reserved; larger payloads compact to ≤ 12 KiB. Event ID: `Idempotency-Key`, else `X-GitHub-Delivery` / `X-Delivery-Id` (≤ 128 B; invalid `422`).
At most 32 pending events per Loop and 50 MiB per Group; 60 requests/min per Loop and 6,000 globally (`429` with `Retry-After`, outages `503`). Without `loop.ack` for 15 minutes the Loop fails and keeps pending events. External effects are not exactly-once; use stable dedup keys. `loop.subscribe` supports `meeting.completed`. [Composio triggers](../identity-security.md#composio-trigger-authorization).
A Worker settles an unchanged run wake of its Task's Loop with `end_turn(outcome: "done", no_reply: true)`; an external-runtime (CMFT) Worker calls `loop.quiet` last instead. Call `loop.quiet` only after you verify that the turn holds only unchanged run wakes. The server checks only the inputs that the call reports, and records only the wakes that its dispatch token signs. Check all earlier run wakes first; recording a later wake can suppress reminders for earlier run wakes. When a faultless (`issue == nil`) `task_worker_nudge` covers only unchanged Loop run wakes (with the 200-message hot window covering the last settled floor and no open `worker_obligations`), the Worker may use the same quiet exit (`end_turn(outcome: "done", no_reply: true)` on Salix Cloud, `loop.quiet` on external CMFT) to record the original wake's `seq` in `metadata.task_loop_quiet`, and `StationTaskWatch.decide_check/3` settles any explicit `quiet >= epoch` as quiet.

## Decision capability design

Scripts reach tools, including `decide`, through `salix.call` with normal disclosure and admission. `decide` returns `choice`, `noul`, or `score` answers over caller-supplied candidates; it reads no source, runs no tool, and grants no authority. Uncertainty is a successful answer; Jev [confidence](https://docs.typesafe.ai/confidence) is not correctness. Provider config `decide.api_key`, `endpoint`, `model`, `provider` comes only from `config.json` (Cloudflare Clef: model `clef`, provider `cloudflare`); absent key disables it, invalid config returns `not_configured`. Responses over 64 KiB fail.

## Archive

Archive is read-only and keeps Messages, history, and resources; it unbinds a Task Schedule and restore does not rebind it.

## Telegram topics

Enable BotFather Threaded Mode and disallow user-created threads. Bound topics enter their Task; `telegram.open_task_topic` binds one. Uncertain creation and sends are never retried automatically.

## Graph retirement release

1. Follow [human shutdown approval](../release-operations.md).
2. Inspect affected Tasks with bounded reads; back up Conversation and participant storage with restore evidence.
3. Run `SalixIM.Release.retire_task_graphs(confirm_no_writers: true)` in an approved mainline release; keep writers stopped (2,100 s, pages ≤ 500 keys).

Before conversion restore the snapshot if needed; afterwards repair forward. Never use the old runtime.
