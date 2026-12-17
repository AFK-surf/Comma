defmodule SalixStore.SlackGroupTriage do
  @moduledoc """
  Postgres storage of Slack group triage (`SalixIM.GroupTriage.Slack`): the
  same sources, chats and batches as `SalixStore.GroupTriage`, with the same
  rules, in Slack's own tables (`slack_group_triage_*`). Nothing here reads or
  writes `lark_suite_triage_*` or the older Slack triage tables.

  Two rules are Slack's own:

  * Messages and batches are ordered by `sent_at_ms`, then by the Slack `ts`
    (`<seconds>.<microseconds>`) as a pair of numbers
    (`SalixStore.GroupTriage.message_order/2`, `superseded?/2`).
  * A batch writes to its channel at most once per claim:
    `confirm_send_authority/2` records `effect_started_at` in the statement
    that grants the write, and a claim that lapses after it is settled
    `failed` (`effect_unknown`) instead of being claimed again
    (`claim_due_batches/3`), so a node that stops after Slack accepted a
    message never makes another node send it again.
  """

  alias SalixStore.GroupTriage, as: Store

  @family [family: :slack]

  def providers, do: ["slack"]

  def list_group_sources(tenant_id, group_id),
    do: Store.list_group_sources(tenant_id, group_id, @family)

  def upsert_source(attrs, opts \\ []), do: Store.upsert_source(attrs, slack(opts))

  def retire_source(tenant_id, provider, connect_id, opts \\ []),
    do: Store.retire_source(tenant_id, provider, connect_id, slack(opts))

  def resync_connect_authority(tenant_id, provider, connect_id, epoch, opts \\ []),
    do: Store.resync_connect_authority(tenant_id, provider, connect_id, epoch, slack(opts))

  def reconcile_channel_authorities(resolve_project_fn, cutover_at_ms, opts \\ []),
    do: Store.reconcile_channel_authorities(resolve_project_fn, cutover_at_ms, slack(opts))

  def reconcile_channel_authorities_page(
        resolve_project_fn,
        cutover_at_ms,
        cursor \\ nil,
        opts \\ []
      ),
      do:
        Store.reconcile_channel_authorities_page(
          resolve_project_fn,
          cutover_at_ms,
          cursor,
          slack(opts)
        )

  def add_or_enable_chat(attrs, opts \\ []), do: Store.add_or_enable_chat(attrs, slack(opts))

  def set_chat_enabled(tenant_id, provider, connect_id, chat_id, enabled, opts \\ []),
    do: Store.set_chat_enabled(tenant_id, provider, connect_id, chat_id, enabled, slack(opts))

  def active_source_for_chat(tenant_id, provider, connect_id, chat_id),
    do: Store.active_source_for_chat(tenant_id, provider, connect_id, chat_id, @family)

  def append_ambient_message(context, message, opts \\ []),
    do: Store.append_ambient_message(context, message, slack(opts))

  def claim_due_batches(holder, limit, opts \\ []),
    do: Store.claim_due_batches(holder, limit, slack(opts))

  def superseded?(batch), do: Store.superseded?(batch, @family)

  def confirm_send_authority(batch, opts \\ []),
    do: Store.confirm_send_authority(batch, slack(opts))

  def complete_batch(batch_id, holder, outcome, opts \\ []),
    do: Store.complete_batch(batch_id, holder, outcome, slack(opts))

  def settle_investigation(group_id, batch_id, task_conversation_id, result, opts \\ []),
    do: Store.settle_investigation(group_id, batch_id, task_conversation_id, result, slack(opts))

  def take_investigations(limit, opts \\ []), do: Store.take_investigations(limit, slack(opts))

  def list_activity(tenant_id, router_agent_id, opts \\ []),
    do: Store.list_activity(tenant_id, router_agent_id, slack(opts))

  def get_batch_for_reveal(tenant_id, router_agent_id, batch_id),
    do: Store.get_batch_for_reveal(tenant_id, router_agent_id, batch_id, @family)

  def count_recent_operator_bot_wakes(
        tenant_id,
        provider,
        connect_id,
        chat_id,
        since_naive,
        opts \\ []
      ),
      do:
        Store.count_recent_operator_bot_wakes(
          tenant_id,
          provider,
          connect_id,
          chat_id,
          since_naive,
          slack(opts)
        )

  defdelegate message_order(provider, message), to: Store
  defdelegate redact(text), to: Store
  defdelegate stored_text(text), to: Store

  defp slack(opts), do: Keyword.merge(opts, @family)
end
