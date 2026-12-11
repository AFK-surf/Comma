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

  Which tenants it serves is one Postgres fact (`slack_group_triage_tenants`,
  one row per tenant, named one by one): `rollout_status/1` for both engines,
  `enable_tenant/2` and `disable_tenant/2` to move a tenant, and the grant of
  every write to a channel checks it in its own statement.
  """

  alias SalixStore.GroupTriage, as: Store
  alias SalixStore.Repo

  @family [family: :slack]

  def providers, do: ["slack"]

  def list_group_sources(tenant_id, group_id),
    do: Store.list_group_sources(tenant_id, group_id, @family)

  def upsert_source(attrs, opts \\ []), do: Store.upsert_source(attrs, slack(opts))

  def retire_source(tenant_id, provider, connect_id, opts \\ []),
    do: Store.retire_source(tenant_id, provider, connect_id, slack(opts))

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

  defdelegate message_order(provider, message), to: Store
  defdelegate redact(text), to: Store
  defdelegate stored_text(text), to: Store

  @doc "Whether `tenant_id` names one tenant (non-empty and not the `\"*\"` wildcard)."
  @spec valid_tenant?(term()) :: boolean()
  def valid_tenant?(tenant_id), do: is_binary(tenant_id) and tenant_id not in ["", "*"]

  @doc """
  Whether Slack group triage serves `tenant_id` (and the older Slack triage
  does not). An unreadable store is `{:error, :unavailable}`, never `false`.
  """
  @spec rollout_status(String.t()) :: {:ok, boolean()} | {:error, :unavailable}
  def rollout_status(tenant_id) when is_binary(tenant_id) and tenant_id != "" do
    case Repo.query(
           "SELECT 1 FROM slack_group_triage_tenants WHERE tenant_id = $1",
           [tenant_id]
         ) do
      {:ok, %{rows: [_ | _]}} -> {:ok, true}
      {:ok, %{rows: []}} -> {:ok, false}
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _exception -> {:error, :unavailable}
  end

  def rollout_status(_tenant_id), do: {:ok, false}

  @doc """
  Puts `tenant_id` on Slack group triage in one
  transaction, after it adds the `sources` and `chats` (the attrs of
  `upsert_source/2` and `add_or_enable_chat/2`) that the tenant watched with
  the older Slack triage. Neither overwrites a record that exists.
  """
  @spec enable_tenant(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def enable_tenant(tenant_id, config, opts \\ [])

  def enable_tenant(tenant_id, config, opts)
      when is_binary(tenant_id) and tenant_id not in ["", "*"] do
    now = now(opts)

    Repo.transaction(fn ->
      Enum.each(Map.get(config, :sources, []), fn source ->
        Repo.query!(
          """
          INSERT INTO slack_group_triage_sources
            (tenant_id, provider, connect_id, group_id, router_agent_id, enabled, updated_by,
             inserted_at, updated_at)
          VALUES ($1, 'slack', $2, $3, $4, $5, $6, $7, $7)
          ON CONFLICT DO NOTHING
          """,
          [
            source.tenant_id,
            source.connect_id,
            source.group_id,
            source.router_agent_id,
            source.enabled == true,
            config[:updated_by],
            now
          ]
        )
      end)

      Enum.each(Map.get(config, :chats, []), fn chat ->
        Repo.query!(
          """
          INSERT INTO slack_group_triage_chats
            (tenant_id, provider, connect_id, chat_id, group_id, chat_name, enabled,
             inserted_at, updated_at)
          VALUES ($1, 'slack', $2, $3, $4, $5, $6, $7, $7)
          ON CONFLICT DO NOTHING
          """,
          [
            chat.tenant_id,
            chat.connect_id,
            chat.chat_id,
            chat.group_id,
            chat.chat_name || "",
            chat.enabled == true,
            now
          ]
        )
      end)

      Repo.query!(
        """
        INSERT INTO slack_group_triage_tenants (tenant_id, updated_by, inserted_at, updated_at)
        VALUES ($1, $2, $3, $3)
        ON CONFLICT (tenant_id) DO UPDATE SET
          updated_by = EXCLUDED.updated_by, updated_at = EXCLUDED.updated_at
        """,
        [tenant_id, config[:updated_by], now]
      )
    end)
    |> case do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  rescue
    exception -> {:error, exception}
  end

  def enable_tenant(_tenant_id, _config, _opts), do: {:error, :invalid_tenant}

  # The batches `disable_tenant/2` ends and `tenant_summary/1` counts: still
  # collecting or claimed, or delegated to a running investigation.
  @unsettled_batch """
  (state IN ('collecting', 'claimed')
   OR (state = 'applied' AND decision_kind = 'delegate' AND reason_code = 'investigating'))
  """

  @doc """
  Takes `tenant_id` off Slack group triage, and in the same
  transaction stales its unsettled batches and running investigations
  (`rollout_disabled`), so nothing it collected reaches a channel. The older
  Slack triage answers for it again at once.
  """
  @spec disable_tenant(String.t(), keyword()) :: :ok | {:error, term()}
  def disable_tenant(tenant_id, opts \\ [])

  def disable_tenant(tenant_id, opts) when is_binary(tenant_id) and tenant_id not in ["", "*"] do
    now = now(opts)

    Repo.transaction(fn ->
      Repo.query!("DELETE FROM slack_group_triage_tenants WHERE tenant_id = $1", [tenant_id])

      Repo.query!(
        """
        UPDATE slack_group_triage_batches b SET
          state = 'stale', reason_code = 'rollout_disabled', lease_holder = NULL,
          lease_until = NULL, settled_at = $2, updated_at = $2
        WHERE b.tenant_id = $1 AND #{@unsettled_batch}
        """,
        [tenant_id, now]
      )
    end)
    |> case do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  rescue
    exception -> {:error, exception}
  end

  def disable_tenant(_tenant_id, _opts), do: {:error, :invalid_tenant}

  @doc """
  What Slack group triage holds for `tenant_id`, for an operator: each source
  with its switch and its chats (enabled of all), and the batches a
  `disable_tenant/2` would end (`unsettled_batches`). Reads only.
  """
  @spec tenant_summary(String.t()) :: {:ok, map()} | {:error, term()}
  def tenant_summary(tenant_id) when is_binary(tenant_id) and tenant_id not in ["", "*"] do
    with {:ok, %{rows: sources}} <-
           Repo.query(
             """
             SELECT s.group_id, s.connect_id, s.enabled,
                    count(c.chat_id) FILTER (WHERE c.enabled)::int, count(c.chat_id)::int
             FROM slack_group_triage_sources s
             LEFT JOIN slack_group_triage_chats c
               ON c.tenant_id = s.tenant_id AND c.provider = s.provider
              AND c.connect_id = s.connect_id
             WHERE s.tenant_id = $1
             GROUP BY s.group_id, s.connect_id, s.enabled
             ORDER BY s.group_id, s.connect_id
             """,
             [tenant_id]
           ),
         {:ok, %{rows: [[unsettled]]}} <-
           Repo.query(
             """
             SELECT count(*)::int FROM slack_group_triage_batches
             WHERE tenant_id = $1 AND #{@unsettled_batch}
             """,
             [tenant_id]
           ) do
      {:ok,
       %{
         sources:
           for [group_id, connect_id, enabled, chats_enabled, chats] <- sources do
             %{
               group_id: group_id,
               connect_id: connect_id,
               enabled: enabled,
               chats_enabled: chats_enabled,
               chats: chats
             }
           end,
         unsettled_batches: unsettled
       }}
    end
  end

  def tenant_summary(_tenant_id), do: {:error, :invalid_tenant}

  @doc "The connects of `tenant_id` with a channel configured for the older Slack triage."
  @spec older_triage_connects(String.t()) :: {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def older_triage_connects(tenant_id) do
    case Repo.query(
           "SELECT DISTINCT group_id, connect_id FROM slack_triage_channels WHERE tenant_id = $1",
           [tenant_id]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &List.to_tuple/1)}
      {:error, _reason} = error -> error
    end
  end

  defp now(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = at -> DateTime.to_naive(at)
      nil -> DateTime.to_naive(SystemsClock.utc_now())
    end
  end

  defp slack(opts), do: Keyword.merge(opts, @family)
end
