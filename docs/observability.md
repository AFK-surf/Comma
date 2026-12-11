# Observability

Metric definitions, dashboards, and alert rules are the catalog (`systems/apps/systems_observability`, `observability/grafana`, `k8s/comma/chart/templates/monitoring.yaml`, `k8s/comma/cloud-monitoring`); this page does not copy them.

## Data planes and failure isolation

- Each BEAM VM serves cluster-only `/metrics` on port 9568 and sends OTLP traces to the Comma collector; JSON stdout goes to Cloud Logging. Telemetry outages never affect readiness or business results.
- ClickHouse holds business, usage, and billing facts; [TenantPurge](../systems/apps/salix_analytics/lib/salix_analytics/tenant_purge.ex) purges non-billing tables on account deletion.
- Labels are finite and normalized: never tenant, Session, Conversation, or user IDs, content, tokens, or secrets.
- Managed Prometheus treats a counter's first sample on a Pod as zero, so a counter or histogram an alert reads with `increase()` must list its label values in `zero_series` (`SystemsObservability.Metrics`).
- PodMonitoring: 30 s interval, 10 s timeout, 12,000 samples, 19 labels (≤ 5 application labels). Changing these needs cardinality evidence and review.

## Comma product analytics

[Comma.Analytics](../systems/apps/comma_core/lib/comma/analytics.ex) exports Users and activity by ID, never guests or content. Deletion runs PostHog Delete Person (`delete_events=true`); manual erasure: set `excluded_user_ids`, drain, delete PostHog data.
Request DNT suppresses route observations. Events record UTM slugs (≤ 64 chars), referrer host, page, and `locale`, never raw URLs, queries, content, click IDs, payment amounts, provider IDs, or channel handles. Desktop events count profiles, not installs. Marketing reports use full UTC+8 production days.

## Diagnosis order

Helm owns monitoring resources; never raw-apply or delete them as a rollback ([Release operations](release-operations.md)).
`salix_agent_message_*` ([MentionReplyLatency](../systems/apps/salix_im/lib/salix_im/mention_reply_latency.ex)) measures @mention to first confirmed reply; read pending age only from pods with coverage 1 and fresh `observed_at`. Missing telemetry never shows a mention was answered.
QQ timing: filter `msg="qq_delivery_timing"` by `correlation_id`. API success does not establish display.

## Encrypted Agent event archive

Archive at six seams: inbound input, provider request, provider response, tool dispatch, tool result, visible reply. Encrypt in the caller; no plaintext in archive mailboxes, logs, or metrics. Archive failure never fails the Agent's task.
A sequence hole proves loss only when later events arrive; tail or process loss can leave no signal. Never claim complete capture. A record proves the seam, not external receipt.

## Alert ownership

Cloud Monitoring and Grafana own evaluation and incident lifecycle. The notification router only formats and routes: it never triggers, merges, recovers, or closes a source incident, and a source CLOSED event does not verify recovery. Source-native fallback (Grafana direct Slack) stays independent of the router, and the router's own health alert bypasses it. `comma_alerting:comma_api_5xx` (P1) watches each `/v1/comma/*` route because `/health` can stay green while the API fails.

### Slack cards and investigation progress

Cards show value, place, threshold, impact, and first checks in UTC+8; a source closure says `指标已回落`, not recovered. `我来处理` claims an unassigned Incident; only the owner transfers it. Feedback (`需要行动`, `自愈`, `误报`) changes no source status or priority.

Configure the Alert Router Slack app:

1. Set `SLACK_SIGNING_SECRET`, `SLACK_TEAM_ID`, `SLACK_APP_ID` in `alert-router-slack-<environment>` (config `alert_router.slack.*` or `ALERT_ROUTER_SLACK_*`).
2. Events API URL `/v1/events/slack`; subscribe `message.channels` with `channels:history`.
3. Interactivity URL `/v1/interactions/slack`; join the alert channel.
4. Verify reports, claims, transfers, reminders, and cancellation in an approved test channel first.

Unsigned or stale (over 5 min) callbacks fail before parsing.

## Routine job queues

Generation uses the finite `comma_recommendations` queue label.
Deadlines and schedule reconciliation use `comma_recommendation_control`.
Existing Oban execution and backlog metrics expose those queues.
See [Routine generation](product-features.md#routine-generation) for deadlines and recovery limits.

## Cloud VM archive operations

`GET /v1/admin/vm/archive/operation?group_id=GROUP&operation=OPERATION` reads the current or last operation. Errors are in the Container stderr log. A Container that stops by itself loses its disk (`cloud_vm_container_lost`, `salix_vm_container_loss_total`, no `zero_series`).

## Sandbox operations

Sandbox metrics are `salix_sandbox_*` and `salix_station_tasks_*`; alerts `sandbox_start_failed`, `sandbox_lost`, `sandbox_start_slow`, `sandbox_checks_stalled`, and `station_task_stalled` (Grafana Salix Runtime, Sandbox row).
L4ES (`l4es.afk.surf`) is one production cluster for both environments. `l4es_ready_uptime` (P1) means new sandboxes, wakes, SSH, and web fail while running sandboxes continue. `l4es_cluster_uptime` (P2) and `l4es_capacity_low` (P3): on the control VM read `/var/lib/l4es/health/status.txt` and `sbx node ls`; [runbook](https://github.com/AFK-surf/l4h-sandbox/blob/main/deployments/latitude-sh-l4es/CLUSTER.md).

## Task Schedules

### Task Schedule lifecycle

| Task status at a due window | Answer | Effect |
| --- | --- | --- |
| `active` | `fired` | Command appended. |
| Any non-end status (`escalated`, `failed`, `ready_for_review`, …) | `paused` | Nothing appended; definition kept (`task_schedule_paused`). |
| `completed`, `cancelled`, unbound, or deleted | `inactive` | Definition deleted. |
| Bound to another Schedule | `settled` | This definition deleted. |

Deletions log `task_schedule_deleted` (`jsonPayload.event="task_schedule_deleted"`). A scheduled sandbox Task stays `active` between turns ([Station Tasks](salix/tasks-background-execution.md#station-tasks)).

### Rebuild a lost Task Schedule

An `active` Task with a `schedule_id` that never fires may have lost its definition. On a `comma-*` pod via `bin/comma rpc`:

```elixir
{:ok, task} = SalixIM.Conversations.get_group_conversation(group, conversation_id)
%{"status" => "active", "schedule" => %{"schedule_id" => schedule_id}} = task
SalixCluster.Schedules.get(schedule_id) # {:error, :not_found} = lost
{:ok, _task} = SalixCluster.TaskSchedules.update_task_schedule(group, conversation_id, %{"interval_minutes" => 180})
```

The first window is one interval after the rebuild.
