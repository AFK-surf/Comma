# Agent runtime

Mechanism invariants are checked by `tla/salix`, the [verified kernel](verification.md), and `systems/apps/salix_agent/test`. This page keeps the contracts those cannot state.

## Agent and Session

- Resolve configuration with the canonical Agent tenant, never a request-supplied owner.
- A live process or connector-run ID is never the stable Agent identity. Reclaim preserves Session identity and durable state.
- Role instructions grant no tool authority; the server authorizes every call ([Tools](tools-integrations.md)).

## Where a Task runs

Order: `runs_on`, the Worker's station binding, the Group's `default_task_place` (`salix`, `sandbox`, `station {device_id}`, `cloud_vm`), then [TaskPlacement](../systems/apps/salix_im/lib/salix_im/task_placement.ex). A Loop Task runs in Salix or an explicit sandbox. A Team Workspace Task never uses its retired Cloud VM ([boundaries](architecture/DOMAIN_CONCEPTS.md#team-workspace-runtime-boundaries)).
Where `SalixAgent.Sandboxes.cloud_vm_retired?/1` holds, `cloud_vm` placement is refused with `cloud_vm_retired`, and a retired Cloudflare VM is never woken or recreated ([Cloud VM stations](architecture/DOMAIN_CONCEPTS.md#cloud-vm-stations), [execution environments](compute-devices.md#execution-environments)).

### Cloud VM cutover

`SalixWeb.Migrations.CloudVMCutover` (`cloud_vm_cutover_v1`) runs once after core rollout when `SALIX_CLOUD_VM_RETIRED` is on. Missing L4ES configuration never reopens retired CF execution.

- Kept: Messages, Sessions, execution and billing records. Disposable: CF VM disks; R2 archives stay read-only for 30 days.
- Done means marker `complete` with `failed` 0; retry failed records with `run/1`. Residual CF resources after 55 min are `action_required` operator cleanup, not a release gate.
- Recovery: before cutover turn the switch off; afterwards repair forward.

## Tool calls from a Task's station

A [sandbox Task](compute-devices.md#coding-sandboxes) calls Salix tools as its Worker through `salix_tools`, `salix_call {tool, args}`, and `comma tools | describe <tool> | call <tool> [--json]` (`task.tools`, `task.tool_call`, [station protocol](../systems/station/docs/tasks.md)). No Comma or Salix credential enters the sandbox.
- Only the current sandbox device of the Task, on that Workload generation's connection, may call (`SalixWeb.StationTasks.tool_call/2`); other stations get no tools.
- The call acts for the Task's person, never the Worker (`SalixAgent.Principal.station_origin/2`); with no person, person-bound tools refuse.
- Bounds: 4 calls in flight per station, 1 MiB arguments and result, deadline the tool timeout plus 5 s, at most 19 min (`StationToolCalls.deadline_ms/2`). A timed-out call may still have taken effect.

## User dependency liveness

LLMs, tools, runtimes, and Connectors run in bounded lanes with deadlines, cancellation, and stale-result fences; none blocks core control or another tenant. Late results never revive a cancelled owner.
Model requests: 600 s with retries; Router rounds: 300 s; a stream fails after 120 s without a first SSE event or 30 s between events. A bounded dependency error is a valid terminal outcome; unbounded silent retry is not. A storage outage is retryable, not poison input.

## Input, handover, and continuation

Accepted input survives owner restart and handover and is never dropped by a late request. Recovery never reruns a tool; no exactly-once external effect is promised. Provider output stays gated until the durable fence commits. Handover: [Context handover](salix/README.md#context-handover).

### Activation sources

The kernel ledger (`activation_sources`) has one entry per place and thread where a person waits; bots, apps, Loops and agents open none.
The ACK moves only when no entry at or below it is open.
An entry closes by a confirmed send (egress fact) quoting one of its inputs or reaching only its place (`answered`); a Task naming its source (`handed_off`); a delivered Telegram prompt; `no_reply` naming its requests (`declined_source_message_ids`); an external runtime's turn; or a runtime notice. Input the reply's round missed (all, if compaction lost it) stays open.
`end_turn done` with an entry open is refused.
Each call is first bound (`:acting`) to the person its envelope names, whose entry its send answers, or the only one; else `:unnamed` (person-bound tools refuse) or nobody; nested calls keep it. Disclosure is the people's union. Only one Comma conversation gets a draft stream.

Two unsettled rounds in a row (not `guidance`) stop the activation (runaway). Guards stop at five same-result rounds or `input_round_cap` (120); guard wakes keep counters. Waits use no rounds.
A stopped activation (model failure, guard, runaway, exhausted repair, `blocked`) sends each waiting person one notice, or marks them `unreachable`. Queued input and accepted async work survive.

## Condensed Workspace

With `condensed_workspace_enabled`, internal Router and Worker Sessions keep the Group's [Condensed Workspace](architecture/DOMAIN_CONCEPTS.md) in context. A failed or over-budget check sends nothing. Cutoffs: `:salix_agent, :condensed_workspace`; limits: [`decide/limits.ex`](../systems/apps/salix_agent/lib/salix_agent/decide/limits.ex).
