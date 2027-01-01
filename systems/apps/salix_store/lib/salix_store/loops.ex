defmodule SalixStore.Loops do
  @moduledoc """
  Postgres data access for Agent background Loop definitions
  (docs/salix/tasks-background-execution.md, "Background loops").

  Records cross this boundary as string-keyed maps; every timestamp is a unix
  millisecond integer. Domain rules (quotas, capability allowlists, notify
  budgets, incarnation fencing) live in `SalixAgent.Loops`; this module only
  persists rows and applies the owner predicates atomically.

  Every mutating entry point that has an owner takes the owner as part of its
  predicate (`agent_id`), so one Agent's request can never touch another
  Agent's row. Incarnation-fenced writes take the incarnation the caller
  observed and write nothing when the row has moved on.

  Store faults surface as `{:error, :unavailable}` on every entry point.
  """

  import Ecto.Query

  alias SalixStore.Repo

  defmodule JsonValue do
    @moduledoc """
    Any JSON value in a `jsonb` column: an object, an array, a string, a
    number, a boolean or null. A Loop checkpoint is whatever the program
    put, so a scalar is as valid as an object.
    """
    use Ecto.Type

    @impl true
    def type, do: :map

    @impl true
    def cast(value), do: {:ok, value}

    @impl true
    def load(value), do: {:ok, value}

    @impl true
    def dump(value), do: {:ok, value}
  end

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "agent_loops" do
      field(:id, :string, primary_key: true)
      field(:tenant_id, :string)
      field(:group_id, :string)
      field(:agent_id, :string)
      field(:session_id, :string)
      field(:name, :string)
      field(:webhook_secret, :string, redact: true)
      field(:composio_trigger, :map)
      field(:product_event, :string)
      field(:task_conversation_id, :string)
      field(:trigger, :map)
      field(:max_runs, :integer)
      field(:ends_at, :integer)
      field(:stop_condition, :string)
      field(:run_count, :integer)
      field(:last_run_at, :integer)
      field(:last_run_source, :string)
      field(:next_run_at, :integer)
      field(:started_at, :integer)
      field(:ended_at, :integer)
      field(:ended_reason, :string)
      field(:task_settle_pending, :boolean)
      field(:elf_sha256, :string)
      field(:elf_path, :string)
      field(:config, :map)
      field(:status, :string)
      field(:paused_by, :string)
      field(:failure, :string)
      field(:exit_code, :integer)
      field(:checkpoint, JsonValue)
      field(:pending_events, :map)
      field(:incarnation, :integer)
      field(:incarnation_node, :string)
      field(:incarnation_session, :string)
      field(:object_id, :string)
      field(:notify_window_start_ms, :integer)
      field(:notify_window_count, :integer)
      field(:notify_limited_since_ms, :integer)
      field(:restart_window_start_ms, :integer)
      field(:restart_count, :integer)
      field(:ifc, :map)
      field(:created_at, :integer)
      field(:updated_at, :integer)
      field(:last_notified_at, :integer)
    end
  end

  defmodule AckRow do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "agent_loop_acks" do
      field(:loop_id, :string, primary_key: true)
      field(:event_id, :string, primary_key: true)
      field(:acked_at, :integer)
    end
  end

  @summary_fields Row.__schema__(:fields) -- [:pending_events]

  # What the Task feed shows of a Task's Loop (`SalixStore.TaskFeed.sync_loop!/3`).
  @task_feed_fields ~w(group_id task_conversation_id trigger)

  @doc false
  def summary_fields, do: @summary_fields

  @type loop_record :: %{optional(String.t()) => term()}

  @statuses ~w(pending active paused failed ended)

  @doc "Statuses a Loop row can hold."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @spec get(String.t()) :: {:ok, loop_record()} | {:error, :not_found} | {:error, :unavailable}
  def get(id) when is_binary(id) do
    case Repo.get(Row, id) do
      nil -> {:error, :not_found}
      %Row{} = row -> {:ok, to_record(row)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Point read scoped to the owning Agent. Another owner's row reads as missing."
  @spec get_agent_owned(String.t(), String.t()) ::
          {:ok, loop_record()} | {:error, :not_found} | {:error, :unavailable}
  def get_agent_owned(id, agent_id) when is_binary(id) and is_binary(agent_id) do
    case Repo.one(from(r in Row, where: r.id == ^id and r.agent_id == ^agent_id)) do
      nil -> {:error, :not_found}
      %Row{} = row -> {:ok, to_record(row)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Point read scoped to a Group, for the external event ingress."
  @spec get_group_owned(String.t(), String.t()) ::
          {:ok, loop_record()} | {:error, :not_found} | {:error, :unavailable}
  def get_group_owned(id, group_id) when is_binary(id) and is_binary(group_id) do
    case Repo.one(from(r in Row, where: r.id == ^id and r.group_id == ^group_id)) do
      nil -> {:error, :not_found}
      %Row{} = row -> {:ok, to_record(row)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Finds the most recent non-ended Loop bound to `task_conversation_id` within `group_id`."
  @spec find_by_task_conversation(String.t(), String.t()) ::
          {:ok, loop_record()} | {:error, :not_found} | {:error, :unavailable}
  def find_by_task_conversation(group_id, task_conversation_id)
      when is_binary(group_id) and group_id != "" and is_binary(task_conversation_id) and
             task_conversation_id != "" do
    query =
      from(r in Row,
        where:
          r.group_id == ^group_id and r.task_conversation_id == ^task_conversation_id and
            r.status in ["active", "paused", "pending"],
        order_by: [desc: r.updated_at, desc: r.created_at],
        limit: 1
      )

    case Repo.one(query) do
      nil -> {:error, :not_found}
      %Row{} = row -> {:ok, to_record(row)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def find_by_task_conversation(_group_id, _task_conversation_id), do: {:error, :not_found}

  @doc "Lists non-ended Loop IDs bound to `task_conversation_id` strictly within `group_id`."
  @spec list_active_ids_by_task_conversation(String.t(), String.t()) ::
          {:ok, [String.t()]} | {:error, :unavailable}
  def list_active_ids_by_task_conversation(group_id, task_conversation_id)
      when is_binary(group_id) and group_id != "" and is_binary(task_conversation_id) and
             task_conversation_id != "" do
    ids =
      from(r in Row,
        where:
          r.group_id == ^group_id and r.task_conversation_id == ^task_conversation_id and
            r.status in ["active", "paused", "pending"],
        order_by: [desc: r.updated_at, desc: r.created_at],
        select: r.id,
        limit: 10
      )
      |> Repo.all()

    {:ok, ids}
  rescue
    _ -> {:error, :unavailable}
  end

  def list_active_ids_by_task_conversation(_group_id, _task_conversation_id), do: {:ok, []}

  @doc "Resolve a secret URL to its Loop with an indexed point read."
  def get_by_webhook_secret(secret) when is_binary(secret) and byte_size(secret) == 43 do
    case Repo.one(from(r in Row, where: r.webhook_secret == ^secret), log: false) do
      nil -> {:error, :not_found}
      %Row{} = row -> {:ok, to_record(row)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  def get_by_webhook_secret(_secret), do: {:error, :not_found}

  @doc "Bind one provider trigger to its owning Loop. Nil removes the binding."
  def bind_composio_trigger(id, agent_id, binding) do
    __MODULE__.update(id, fn row ->
      if row["agent_id"] == agent_id,
        do: {:ok, Map.put(row, "composio_trigger", binding)},
        else: {:error, :not_found}
    end)
  end

  @doc "Indexed active subscribers. A Group admits at most 100 active Loops."
  def composio_subscribers(group_id, trigger_id) do
    rows =
      Repo.all(
        from(r in Row,
          where:
            r.group_id == ^group_id and r.status == "active" and
              fragment("?->>'trigger_id'", r.composio_trigger) == ^trigger_id,
          select: struct(r, ^@summary_fields),
          limit: 101
        )
      )

    if length(rows) > 100,
      do: {:error, :subscriber_limit},
      else: {:ok, Enum.map(rows, &to_record/1)}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  Whether any active or paused Loop in `group_id` still references `trigger_id`.
  Fails safe (`true`) on store error so a shared provider trigger is never
  deleted while a Loop might depend on it.
  """
  def composio_trigger_in_use?(group_id, trigger_id)
      when is_binary(group_id) and is_binary(trigger_id) and trigger_id != "" do
    Repo.exists?(
      from(r in Row,
        where:
          r.group_id == ^group_id and r.status in ["active", "paused"] and
            fragment("?->>'trigger_id'", r.composio_trigger) == ^trigger_id
      )
    )
  rescue
    _ -> true
  end

  def composio_trigger_in_use?(_group_id, _trigger_id), do: false

  @doc """
  Whether any active or paused Loop in `group_id` binds a trigger on
  `connected_account_id`. Fails safe (`true`) on store error so a Loop's
  connected account is never removed underneath it.
  """
  def composio_account_in_use?(group_id, connected_account_id)
      when is_binary(group_id) and is_binary(connected_account_id) and connected_account_id != "" do
    Repo.exists?(
      from(r in Row,
        where:
          r.group_id == ^group_id and r.status in ["active", "paused"] and
            fragment("?->>'connected_account_id'", r.composio_trigger) == ^connected_account_id
      )
    )
  rescue
    _ -> true
  end

  def composio_account_in_use?(_group_id, _connected_account_id), do: false

  @doc "Indexed active subscribers of one product event. A Group admits at most 100 active Loops."
  def product_event_subscribers(group_id, event) when is_binary(group_id) and is_binary(event) do
    rows =
      Repo.all(
        from(r in Row,
          where:
            r.group_id == ^group_id and r.status == "active" and not is_nil(r.product_event) and
              r.product_event == ^event,
          select: struct(r, ^@summary_fields),
          limit: 101
        )
      )

    if length(rows) > 100,
      do: {:error, :subscriber_limit},
      else: {:ok, Enum.map(rows, &to_record/1)}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Every Loop owned by `agent_id`, oldest first. ELF bytes are omitted."
  @spec list_by_agent(String.t()) :: {:ok, [loop_record()]} | {:error, :unavailable}
  def list_by_agent(agent_id) when is_binary(agent_id) do
    rows =
      from(r in Row,
        where: r.agent_id == ^agent_id,
        order_by: [asc: r.created_at, asc: r.id],
        select: struct(r, ^@summary_fields)
      )
      |> Repo.all()
      |> Enum.map(&to_record/1)

    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "One page of the Loops of `group_id` paused by `paused_by`, by id, after `after_id`."
  @spec list_paused_by(String.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, [loop_record()]} | {:error, :unavailable}
  def list_paused_by(group_id, paused_by, after_id, limit)
      when is_binary(group_id) and is_binary(paused_by) and is_binary(after_id) and limit > 0 do
    rows =
      from(r in Row,
        where:
          r.group_id == ^group_id and r.status == "paused" and r.paused_by == ^paused_by and
            r.id > ^after_id,
        order_by: [asc: r.id],
        limit: ^limit,
        select: struct(r, ^@summary_fields)
      )
      |> Repo.all()
      |> Enum.map(&to_record/1)

    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  The Loops of the Tasks `conversation_ids` in `group_id`, read through the
  Task index. A Task has at most one Loop, so the result holds at most one
  row per id. The caller bounds the id list.
  """
  @spec list_by_tasks(String.t(), [String.t()]) ::
          {:ok, [loop_record()]} | {:error, :unavailable}
  def list_by_tasks(group_id, conversation_ids)
      when is_binary(group_id) and is_list(conversation_ids) do
    rows =
      from(r in Row,
        where: r.group_id == ^group_id and r.task_conversation_id in ^conversation_ids,
        select: struct(r, ^@summary_fields)
      )
      |> Repo.all()
      |> Enum.map(&to_record/1)

    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  The newest `limit` Loops owned by any of `agent_ids` or held by `group_id`,
  newest first: the admin dashboard's read of one Swarm. Both disjuncts are
  index-backed (`agent_loops_agent_id_index`, `agent_loops_group_id_index`),
  so the read never scans the table, and unrelated rows are neither queried
  nor transferred. Each row carries only the listed fields: no program
  config, checkpoint, pending events or webhook secret. `creator` is the
  encoded principal the row records, and `proactive` marks a product monitor
  (`CommaWeb.ProactiveWatch`).
  """
  @spec list_for_owners(
          [String.t()],
          String.t() | nil,
          pos_integer() | keyword() | nil
        ) ::
          {:ok, [loop_record()]} | {:error, :unavailable}
  def list_for_owners(agent_ids, group_id, limit_or_opts \\ nil)
      when is_list(agent_ids) and (is_binary(group_id) or is_nil(group_id)) and
             (is_nil(limit_or_opts) or is_list(limit_or_opts) or
                (is_integer(limit_or_opts) and limit_or_opts > 0 and limit_or_opts <= 500)) do
    {limit, live_only?} = parse_owner_list_opts!(limit_or_opts)

    try do
      live = owners_query(agent_ids, group_id, limit, :live) |> Repo.all()

      ended =
        cond do
          live_only? ->
            []

          is_nil(limit) ->
            owners_query(agent_ids, group_id, nil, :ended) |> Repo.all()

          length(live) < limit ->
            owners_query(agent_ids, group_id, limit - length(live), :ended) |> Repo.all()

          true ->
            []
        end

      {:ok, Enum.map(live ++ ended, &stringify_keys/1)}
    rescue
      _ -> {:error, :unavailable}
    end
  end

  defp parse_owner_list_opts!(opts) when is_list(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError,
            "expected keyword list for list_for_owners/3 options, got: #{inspect(opts)}"
    end

    keys = Keyword.keys(opts)

    if length(keys) != length(Enum.uniq(keys)) do
      raise ArgumentError, "duplicate options for list_for_owners/3: #{inspect(opts)}"
    end

    Keyword.validate!(opts, [:limit, :live_only])

    limit =
      case Keyword.get(opts, :limit) do
        nil ->
          nil

        n when is_integer(n) and n > 0 and n <= 500 ->
          n

        other ->
          raise ArgumentError,
                "invalid :limit option for list_for_owners/3: #{inspect(other)} (expected nil or integer 1..500)"
      end

    live_only? =
      case Keyword.get(opts, :live_only, false) do
        val when is_boolean(val) ->
          val

        other ->
          raise ArgumentError,
                "invalid :live_only option for list_for_owners/3: #{inspect(other)} (expected boolean)"
      end

    {limit, live_only?}
  end

  defp parse_owner_list_opts!(limit), do: {limit, false}

  @doc false
  # Access-plan probe for the regression suite: the EXPLAIN of exactly the
  # query `list_for_owners/3` executes.
  def explain_list_for_owners(agent_ids, group_id, limit \\ nil, part \\ :live) do
    Ecto.Adapters.SQL.explain(Repo, :all, owners_query(agent_ids, group_id, limit, part))
  end

  # Live Loops (not ended) newest first, then ended ones latest ended
  # first: an ended Loop never pushes a live one out of the page.
  defp owners_query(agent_ids, group_id, limit, part) do
    query =
      case group_id do
        nil -> from(r in Row, where: r.agent_id in ^agent_ids)
        group_id -> from(r in Row, where: r.agent_id in ^agent_ids or r.group_id == ^group_id)
      end

    query =
      case part do
        :live ->
          from(r in query, where: r.status != "ended", order_by: [desc: r.created_at, desc: r.id])

        :ended ->
          from(r in query,
            where: r.status == "ended",
            order_by: [desc_nulls_last: r.ended_at, desc: r.id]
          )
      end

    query = if is_integer(limit), do: from(r in query, limit: ^limit), else: query

    from(r in query,
      select: %{
        id: r.id,
        group_id: r.group_id,
        agent_id: r.agent_id,
        name: r.name,
        task_conversation_id: r.task_conversation_id,
        trigger: r.trigger,
        product_event: r.product_event,
        max_runs: r.max_runs,
        ends_at: r.ends_at,
        run_count: r.run_count,
        last_run_at: r.last_run_at,
        next_run_at: r.next_run_at,
        status: r.status,
        paused_by: r.paused_by,
        ended_at: r.ended_at,
        ended_reason: r.ended_reason,
        created_at: r.created_at,
        updated_at: r.updated_at,
        creator: fragment("?->>'creator'", r.ifc),
        origin_chat: fragment("?->'origin_chat'", r.ifc),
        proactive:
          fragment(
            "(?->'comma_proactive' IS NOT NULL OR ?->'comma_mail' IS NOT NULL)",
            r.config,
            r.config
          )
      }
    )
  end

  @doc """
  Whether `group_id` already has a non-ended built-in preset Task Loop for
  `cadence` (excluding `exclude_id` when given). Requires a non-null
  `task_conversation_id` and JSONB boolean `config->'preset' = true` so
  user-created Agent Loops cannot spoof built-in presets.
  """
  @spec live_preset_exists?(String.t(), String.t(), String.t() | nil) :: boolean()
  def live_preset_exists?(group_id, cadence, exclude_id \\ nil)
      when is_binary(group_id) and is_binary(cadence) do
    query =
      from(r in Row,
        where:
          r.group_id == ^group_id and
            not is_nil(r.task_conversation_id) and
            r.status != "ended" and
            fragment("?->'preset' = 'true'::jsonb", r.config) and
            fragment("?->>'cadence' = ?", r.config, ^cadence)
      )

    query =
      if is_binary(exclude_id),
        do: from(r in query, where: r.id != ^exclude_id),
        else: query

    Repo.exists?(query, log: false)
  end

  @doc """
  Cadences from `cadences` that currently have a live (non-ended) built-in
  preset Task Loop in `group_id`.
  """
  @spec live_preset_cadences(String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, :unavailable}
  def live_preset_cadences(group_id, cadences)
      when is_binary(group_id) and is_list(cadences) do
    if cadences == [] do
      {:ok, []}
    else
      rows =
        from(r in Row,
          where:
            r.group_id == ^group_id and
              not is_nil(r.task_conversation_id) and
              r.status != "ended" and
              fragment("?->'preset' = 'true'::jsonb", r.config) and
              fragment("?->>'cadence' = ANY(?)", r.config, ^cadences),
          distinct: true,
          select: fragment("?->>'cadence'", r.config)
        )
        |> Repo.all(log: false)

      {:ok, Enum.reject(rows, &is_nil/1)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp stringify_keys(map), do: Map.new(map, fn {key, value} -> {Atom.to_string(key), value} end)

  @doc "The Task whose Loop the Session `session_id` of `agent_id` runs, or nil."
  @spec session_task(String.t(), String.t()) :: {:ok, String.t() | nil} | {:error, :unavailable}
  def session_task(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    {:ok,
     Repo.one(
       from(r in Row,
         where:
           r.agent_id == ^agent_id and r.session_id == ^session_id and
             not is_nil(r.task_conversation_id),
         select: r.task_conversation_id,
         limit: 1
       )
     )}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  One bounded page of ended Task Loops whose Task has not yet taken the end
  (`task_settle_pending`), after `after_id`.
  """
  def unsettled_task_ends(after_id, limit) when limit > 0 and limit <= 200 do
    query =
      from(r in Row,
        where: r.task_settle_pending == true,
        order_by: [asc: r.id],
        select: struct(r, ^@summary_fields),
        limit: ^limit
      )

    query = if after_id, do: from(r in query, where: r.id > ^after_id), else: query
    {:ok, Repo.all(query) |> Enum.map(&to_record/1)}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "At most `limit` Task Loops paused as `undeliverable` with an id after `after_id`, by id."
  def undeliverable_task_loops(after_id, limit) when limit > 0 and limit <= 200 do
    query =
      from(r in Row,
        where:
          r.status == "paused" and r.paused_by == "undeliverable" and
            not is_nil(r.task_conversation_id),
        order_by: [asc: r.id],
        select: struct(r, ^@summary_fields),
        limit: ^limit
      )

    query = if after_id, do: from(r in query, where: r.id > ^after_id), else: query
    {:ok, Repo.all(query) |> Enum.map(&to_record/1)}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "At most `limit` active Loops whose `ends_at` is at or before `now_ms`."
  def past_end(now_ms, limit) when is_integer(now_ms) and limit > 0 and limit <= 200 do
    rows =
      from(r in Row,
        where: r.status == "active" and not is_nil(r.ends_at) and r.ends_at <= ^now_ms,
        order_by: [asc: r.ends_at, asc: r.id],
        select: struct(r, ^@summary_fields),
        limit: ^limit
      )
      |> Repo.all()
      |> Enum.map(&to_record/1)

    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  At most `limit` Loops paused due to `widget_archived` whose pause timestamp
  is at or before `cutoff_ms` (after the Undo grace period) and that have zero
  active HomeWidget references.
  """
  @spec list_widget_archived_expired(integer(), pos_integer()) ::
          {:ok, [loop_record()]} | {:error, :unavailable}
  def list_widget_archived_expired(cutoff_ms, limit \\ 20)
      when is_integer(cutoff_ms) and limit > 0 and limit <= 200 do
    rows =
      from(r in Row,
        where:
          r.status == "paused" and r.paused_by == "widget_archived" and
            fragment(
              "coalesce((? ->> 'paused_at')::bigint, ?) <= ?",
              r.config,
              r.updated_at,
              ^cutoff_ms
            ) and
            fragment(
              "NOT EXISTS (SELECT 1 FROM home_widgets w WHERE w.workspace_id = ? AND w.loop_id = ? AND w.archived_at IS NULL)",
              r.group_id,
              r.id
            ),
        order_by: [asc: r.updated_at, asc: r.id],
        select: struct(r, ^@summary_fields),
        limit: ^limit
      )
      |> Repo.all()
      |> Enum.map(&to_record/1)

    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "At most 16 product monitors per Router, including accepted mail bindings."
  def proactive_monitors(agent_id) do
    rows =
      from(r in Row,
        where:
          r.agent_id == ^agent_id and
            fragment(
              "(?->'comma_proactive' IS NOT NULL OR ?->'comma_mail' IS NOT NULL)",
              r.config,
              r.config
            ),
        order_by: [desc: r.created_at],
        limit: 17,
        select: struct(r, ^@summary_fields)
      )
      |> Repo.all()
      |> Enum.map(&to_record/1)

    if length(rows) <= 16, do: {:ok, rows}, else: {:error, :mail_monitor_capacity}
  rescue
    _ -> {:error, :unavailable}
  end

  def get_by_agent_path(agent_id, path) do
    case Repo.one(
           from(r in Row,
             where: r.agent_id == ^agent_id and r.elf_path == ^path,
             order_by: [asc: r.created_at],
             limit: 1
           )
         ) do
      nil -> {:error, :not_found}
      row -> {:ok, to_record(row)}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Reserve one paused product program through the existing Group admission lock."
  def create_paused_by_path(%{"status" => "paused"} = record) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
        "agent_loops:" <> record["group_id"]
      ])

      result =
        case get_by_agent_path(record["agent_id"], record["elf_path"]) do
          {:ok, row} ->
            {:ok, row}

          {:error, :not_found} ->
            with :ok <- mail_binding_capacity(record), do: create(record)

          error ->
            error
        end

      case result do
        {:ok, row} -> row
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Bind mail within the same bounded settings admission as product setup."
  def update_mail_binding(id, fun) do
    with {:ok, row} <- get(id) do
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
          "agent_loops:" <> row["group_id"]
        ])

        result =
          __MODULE__.update(id, fn current ->
            with :ok <- mail_binding_capacity(current), do: fun.(current)
          end)

        case result do
          {:ok, updated} -> updated
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp mail_binding_capacity(row) do
    case proactive_monitors(row["agent_id"]) do
      {:ok, rows} ->
        if length(rows) < 16 or Enum.any?(rows, &(&1["id"] == row["id"])),
          do: :ok,
          else: {:error, :mail_monitor_capacity}

      error ->
        error
    end
  end

  @doc "The active Loops of `agent_id`, for adoption."
  @spec list_active_by_agent(String.t()) :: {:ok, [loop_record()]} | {:error, :unavailable}
  def list_active_by_agent(agent_id) when is_binary(agent_id) do
    rows =
      from(r in Row,
        where: r.agent_id == ^agent_id and r.status == "active",
        select: struct(r, ^@summary_fields),
        order_by: [asc: r.created_at, asc: r.id]
      )
      |> Repo.all()
      |> Enum.map(&to_record/1)

    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  Distinct `agent_id`s that own at least one `status = "active"` Loop in
  `group_id` (bounded by `limit`, ordered deterministically by `agent_id`).
  """
  @spec list_active_agent_ids_by_group(String.t(), pos_integer()) ::
          {:ok, [String.t()]} | {:error, :unavailable}
  def list_active_agent_ids_by_group(group_id, limit \\ 200)
      when is_binary(group_id) and group_id != "" and is_integer(limit) and limit > 0 and
             limit <= 500 do
    rows =
      from(r in Row,
        where: r.group_id == ^group_id and r.status == "active" and not is_nil(r.agent_id),
        distinct: r.agent_id,
        order_by: [asc: r.agent_id],
        limit: ^limit,
        select: r.agent_id
      )
      |> Repo.all()

    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "How many active Loops `agent_id` and its Group hold: `{agent_count, group_count}`."
  @spec active_counts(String.t(), String.t()) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | {:error, :unavailable}
  def active_counts(agent_id, group_id) when is_binary(agent_id) and is_binary(group_id) do
    {:ok, active_counts!(agent_id, group_id)}
  rescue
    _ -> {:error, :unavailable}
  end

  # `except` is a row the count leaves out: a mutation of a Loop that is
  # already active (a Task Loop's new program) does not add one.
  defp active_counts!(agent_id, group_id, except \\ nil) do
    agent =
      Repo.one(
        from(r in Row,
          where: r.agent_id == ^agent_id and r.status == "active",
          where: ^except_row(except),
          select: count(r.id)
        )
      )

    group =
      Repo.one(
        from(r in Row,
          where: r.group_id == ^group_id and r.status == "active",
          where: ^except_row(except),
          select: count(r.id)
        )
      )

    {agent, group}
  end

  defp except_row(nil), do: dynamic(true)
  defp except_row(id), do: dynamic([r], r.id != ^id)

  @doc "Whether `agent_id` holds at least one active Loop."
  @spec any_active?(String.t()) :: boolean()
  def any_active?(agent_id) when is_binary(agent_id) do
    Repo.exists?(from(r in Row, where: r.agent_id == ^agent_id and r.status == "active"))
  rescue
    _ -> false
  end

  @typedoc "Keyset position in the stranded traversal: the last row examined."
  @type stranded_cursor :: {updated_at_ms :: integer(), id :: String.t()} | nil

  @doc """
  Active Loops with no live incarnation: no object attached, or attached on
  a node outside `live_nodes`. Ordered by `(updated_at, id)`, at most
  `limit` rows strictly after `cursor` (`nil` starts from the beginning).
  The Reconciler's recovery pass walks the whole set one
  page per sweep through this keyset, so a page that cannot make progress
  never hides the rows behind it.
  """
  @spec list_active_stranded([String.t()], pos_integer(), stranded_cursor()) ::
          {:ok, [loop_record()]} | {:error, :unavailable}
  def list_active_stranded(live_nodes, limit, cursor \\ nil)
      when is_list(live_nodes) and is_integer(limit) and limit > 0 do
    query =
      from(r in Row,
        where:
          r.status == "active" and
            (is_nil(r.object_id) or r.incarnation_node not in ^live_nodes),
        order_by: [asc: r.updated_at, asc: r.id],
        select: struct(r, ^@summary_fields),
        limit: ^limit
      )

    query =
      case cursor do
        {updated_at, id} when is_integer(updated_at) and is_binary(id) ->
          from(r in query,
            where: r.updated_at > ^updated_at or (r.updated_at == ^updated_at and r.id > ^id)
          )

        _ ->
          query
      end

    rows = query |> Repo.all() |> Enum.map(&to_record/1)
    {:ok, rows}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Create-once insert."
  @spec create(loop_record()) ::
          {:ok, loop_record()} | {:error, :already_exists} | {:error, :unavailable}
  def create(%{"id" => id} = record) when is_binary(id) do
    case Repo.insert_all(Row, [row_map(record)],
           on_conflict: :nothing,
           conflict_target: [:id],
           log: false
         ) do
      {1, _} -> get(id)
      {0, _} -> {:error, :already_exists}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @typedoc "A mutation `admit_active/4` applies once the quota admits it."
  @type admitted_mutation ::
          {:create, loop_record()}
          | {:update, String.t(), (loop_record() -> {:ok, loop_record()} | {:error, term()})}

  @doc """
  Shared Loop activation state transformation used by both `SalixAgent.Loops.resume/2`
  and in-transaction HomeWidget Undo/rebind reactivation.

  Bumps `incarnation`, clears `paused_by`/`object_id`, resets notify and `im_read`
  windows, and extends all `pending_events` deadlines by 15 minutes from `now_ms`.
  """
  @spec activate_record(loop_record(), integer(), map()) :: loop_record()
  def activate_record(current, now_ms, extra \\ %{})
      when is_map(current) and is_integer(now_ms) and is_map(extra) do
    current
    |> Map.merge(%{
      "status" => "active",
      "paused_by" => nil,
      "object_id" => nil,
      "incarnation" => (current["incarnation"] || 0) + 1,
      "notify_window_start_ms" => nil,
      "notify_window_count" => 0,
      "notify_limited_since_ms" => nil,
      "ifc" => Map.delete(current["ifc"] || %{}, "im_read"),
      "updated_at" => now_ms,
      "pending_events" =>
        Map.new(current["pending_events"] || %{}, fn {id, event} ->
          {id, Map.put(event, "deadline_ms", now_ms + :timer.minutes(15))}
        end)
    })
    |> Map.merge(extra)
  end

  @doc """
  Reactivate a `widget_archived`-paused Loop inside an existing caller PG transaction
  (lock order: workspace -> group advisory lock -> Loop row FOR UPDATE).

  - Preserves `pending` when `config["paused_from_status"] == "pending"`.
  - Refuses activation if the owning Agent is archived (marks `paused_by = "archive"`).
  - Enforces per-agent and per-group active Loop quotas; when full, marks the Loop
    `paused(quota)` without rolling back the caller's widget transaction.
  - Otherwise runs `activate_record/3` (bumping `incarnation`, extending `pending_events`
    deadlines, clearing windows) and updates `owned_by_widget_id` to `widget_id`.
  """
  @spec resume_widget_archived_in_tx(String.t(), String.t(), String.t(), integer()) ::
          {:unchanged, nil}
          | {:agent_archived, loop_record()}
          | {:quota, :agent | :group, pos_integer(), loop_record()}
          | {:resumed_pending, loop_record()}
          | {:resumed_active, loop_record()}
  def resume_widget_archived_in_tx(loop_id, group_id, widget_id, now_ms)
      when is_binary(loop_id) and is_binary(group_id) and is_binary(widget_id) and
             is_integer(now_ms) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["agent_loops:" <> group_id])

    case Repo.one(
           from(r in Row,
             where: r.id == ^loop_id and r.group_id == ^group_id,
             lock: "FOR UPDATE"
           )
         ) do
      %Row{status: "paused", paused_by: "widget_archived"} = row ->
        current = to_record(row)
        cfg = current["config"] || %{}
        paused_from = cfg["paused_from_status"]

        cleaned_cfg =
          cfg
          |> Map.drop(["pause_reason", "paused_at", "paused_by_widget_id", "paused_from_status"])
          |> Map.put("owned_by_widget_id", widget_id)
          |> Map.put("owned_by_workspace_id", group_id)

        cond do
          agent_archived?(current["agent_id"]) ->
            updated =
              Map.merge(current, %{
                "status" => "paused",
                "paused_by" => "archive",
                "config" => cleaned_cfg,
                "updated_at" => now_ms
              })

            write_loop_in_tx!(current, updated)
            {:agent_archived, updated}

          paused_from == "pending" ->
            updated =
              Map.merge(current, %{
                "status" => "pending",
                "paused_by" => nil,
                "object_id" => nil,
                "incarnation" => (current["incarnation"] || 0) + 1,
                "config" => cleaned_cfg,
                "updated_at" => now_ms
              })

            write_loop_in_tx!(current, updated)
            {:resumed_pending, updated}

          true ->
            max_agent = SystemsRuntime.get_env(:salix_agent, :loops_max_active_per_agent, 20)
            max_group = SystemsRuntime.get_env(:salix_agent, :loops_max_active_per_group, 100)
            {agent_count, group_count} = active_counts!(current["agent_id"], group_id, loop_id)

            cond do
              agent_count >= max_agent ->
                updated =
                  Map.merge(current, %{
                    "status" => "paused",
                    "paused_by" => "quota",
                    "config" => cleaned_cfg,
                    "updated_at" => now_ms
                  })

                write_loop_in_tx!(current, updated)
                {:quota, :agent, max_agent, updated}

              group_count >= max_group ->
                updated =
                  Map.merge(current, %{
                    "status" => "paused",
                    "paused_by" => "quota",
                    "config" => cleaned_cfg,
                    "updated_at" => now_ms
                  })

                write_loop_in_tx!(current, updated)
                {:quota, :group, max_group, updated}

              true ->
                updated = activate_record(current, now_ms, %{"config" => cleaned_cfg})
                write_loop_in_tx!(current, updated)
                {:resumed_active, updated}
            end
        end

      _ ->
        {:unchanged, nil}
    end
  end

  defp agent_archived?(agent_id) when is_binary(agent_id) do
    case Repo.query!(
           "SELECT 1 FROM salix_agents WHERE agent_id = $1 AND archived_at IS NOT NULL LIMIT 1",
           [agent_id]
         ) do
      %{num_rows: n} when n > 0 -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp agent_archived?(_), do: false

  defp write_loop_in_tx!(current, updated) do
    updates = updated |> row_map() |> Map.drop([:id]) |> Map.to_list()

    {1, _} =
      Repo.update_all(from(r in Row, where: r.id == ^updated["id"]), [set: updates], log: false)

    if Map.take(updated, @task_feed_fields) != Map.take(current, @task_feed_fields),
      do: maybe_sync_task_feed_loop!(updated)

    :ok
  end

  @doc """
  Admit one transition into `active` against the quota, atomically.

  Takes the Group's advisory transaction lock, counts the active Loops of
  `agent_id` and `group_id`, and applies `mutation` only while both counts
  are below `{max_agent, max_group}`. The count leaves out the row an
  `:update` mutates, so a Loop that is already active is not counted twice
  and is not refused by its own place. Concurrent admissions for the same
  Group serialize on the lock, so the count they read is the count they
  commit against. A refused admission is `{:error, {:quota, :agent | :group,
  limit}}`; an error from the mutation rolls the transaction back.

  A created Loop that belongs to a Task is refused with
  `{:error, {:task_loop_exists, loop_id}}` while that Task has a Loop.
  """
  @spec admit_active(
          String.t(),
          String.t(),
          {pos_integer(), pos_integer()},
          admitted_mutation()
        ) :: {:ok, loop_record()} | {:error, term()}
  def admit_active(agent_id, group_id, limits, mutation)
      when is_binary(agent_id) and is_binary(group_id) do
    Repo.transaction(fn ->
      admit_active_in_tx(agent_id, group_id, limits, mutation)
    end)
  rescue
    _ -> {:error, :unavailable}
  end

  @doc false
  @spec admit_active_in_tx(
          String.t(),
          String.t(),
          {pos_integer(), pos_integer()},
          admitted_mutation()
        ) :: loop_record()
  def admit_active_in_tx(agent_id, group_id, {max_agent, max_group}, mutation)
      when is_binary(agent_id) and is_binary(group_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["agent_loops:" <> group_id])
    {agent_count, group_count} = active_counts!(agent_id, group_id, mutated_id(mutation))

    cond do
      agent_count >= max_agent ->
        Repo.rollback({:quota, :agent, max_agent})

      group_count >= max_group ->
        Repo.rollback({:quota, :group, max_group})

      true ->
        apply_mutation!(mutation)
    end
  end

  defp mutated_id({:update, id, _fun}), do: id
  defp mutated_id(_mutation), do: nil

  defp apply_mutation!({:create, %{"id" => id} = record}) do
    one_loop_per_task!(record)

    case Repo.insert_all(Row, [row_map(record)],
           on_conflict: :nothing,
           conflict_target: [:id],
           log: false
         ) do
      {1, _} ->
        case Repo.one(from(r in Row, where: r.id == ^id)) do
          %Row{} = row -> to_record(row)
          nil -> Repo.rollback(:not_found)
        end

      {0, _} ->
        Repo.rollback(:already_exists)
    end
  end

  defp apply_mutation!({:update, id, fun}) when is_binary(id) and is_function(fun, 1),
    do: locked_update!(id, fun)

  # A Task runs one Loop. Every creation holds the Group lock, so this check
  # and the insert cannot interleave with another creation for the Task; the
  # unique Task index holds the same rule in the table.
  defp one_loop_per_task!(%{"group_id" => group_id, "task_conversation_id" => task})
       when is_binary(task) do
    case Repo.one(
           from(r in Row,
             where: r.group_id == ^group_id and r.task_conversation_id == ^task,
             select: r.id,
             limit: 1
           )
         ) do
      nil -> :ok
      existing -> Repo.rollback({:task_loop_exists, existing})
    end
  end

  defp one_loop_per_task!(_record), do: :ok

  @doc """
  Serialized read-modify-write under a row lock. `fun` receives the current
  record and returns `{:ok, record}` to write, `{:unchanged, record}` to
  write nothing, or `{:error, reason}` to abort.
  """
  @spec update(String.t(), (loop_record() ->
                              {:ok, loop_record()}
                              | {:unchanged, loop_record()}
                              | {:error, term()})) ::
          {:ok, loop_record()} | {:error, :not_found} | {:error, term()}
  def update(id, fun) when is_binary(id) and is_function(fun, 1) do
    Repo.transaction(fn -> locked_update!(id, fun) end)
  rescue
    _ -> {:error, :unavailable}
  end

  # Inside a transaction: the row under FOR UPDATE through `fun`, written
  # back when it returns `{:ok, record}`; errors roll the transaction back.
  defp locked_update!(id, fun) do
    case Repo.one(from(r in Row, where: r.id == ^id, lock: "FOR UPDATE")) do
      nil ->
        Repo.rollback(:not_found)

      %Row{} = row ->
        current = to_record(row)

        case fun.(current) do
          {:ok, record} ->
            updates = record |> row_map() |> Map.drop([:id]) |> Map.to_list()

            {1, _} =
              Repo.update_all(from(r in Row, where: r.id == ^id), [set: updates], log: false)

            # The Task feed shows only the Loop's Task and trigger kind: a
            # write of counters or the checkpoint leaves it as it is.
            if Map.take(record, @task_feed_fields) != Map.take(current, @task_feed_fields),
              do: maybe_sync_task_feed_loop!(record)

            record

          {:unchanged, record} ->
            record

          {:error, reason} ->
            Repo.rollback(reason)
        end
    end
  end

  @doc "Delete one Loop and its acknowledgements."
  def delete_agent_owned(id, agent_id) when is_binary(id) and is_binary(agent_id) do
    case Repo.transaction(fn ->
           case Repo.one(
                  from(r in Row,
                    where: r.id == ^id and r.agent_id == ^agent_id,
                    lock: "FOR UPDATE"
                  )
                ) do
             nil ->
               Repo.rollback(:not_found)

             row ->
               Repo.delete_all(from(a in AckRow, where: a.loop_id == ^id))
               Repo.delete!(row)
               :ok
           end
         end) do
      {:ok, :ok} -> :ok
      error -> error
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc """
  Give the Task `record["task_conversation_id"]` its requested Loop: a
  `pending` row that the Task's Worker later binds to a program. Under the
  Group lock, a Task that has no Loop, or whose Loop has ended, gets
  `record`; the ended row and its acknowledgements are deleted. A Task whose
  Loop is still pending keeps it, so a repeated request answers the same
  row. A Task whose Loop runs is refused with `{:error, {:task_loop_exists,
  loop_id}}`.
  """
  @spec put_task_request(loop_record(), keyword()) :: {:ok, loop_record()} | {:error, term()}
  def put_task_request(
        %{"group_id" => group_id, "task_conversation_id" => task, "status" => "pending"} = record,
        opts \\ []
      )
      when is_binary(group_id) and is_binary(task) and is_list(opts) do
    Repo.transaction(fn ->
      %{loop: row} = put_task_request_in_tx(record, opts)
      row
    end)
  rescue
    _ -> {:error, :unavailable}
  end

  @doc false
  @spec put_task_request_in_tx(loop_record(), keyword()) :: %{
          loop: loop_record(),
          old_ended_id: String.t() | nil,
          old_owner_widget_id: String.t() | nil
        }
  def put_task_request_in_tx(
        %{"group_id" => group_id, "task_conversation_id" => task, "status" => "pending"} = record,
        opts \\ []
      )
      when is_binary(group_id) and is_binary(task) and is_list(opts) do
    detach_widget? = Keyword.get(opts, :detach_widget, false)
    strict_pending? = Keyword.get(opts, :strict_pending_match, false) == true
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["agent_loops:" <> group_id])

    case Repo.one(
           from(r in Row,
             where: r.group_id == ^group_id and r.task_conversation_id == ^task,
             lock: "FOR UPDATE"
           )
         ) do
      %Row{status: "pending"} = row ->
        existing_cfg = row.config || %{}
        incoming_cfg = record["config"] || %{}
        existing_widget = present_str(existing_cfg["owned_by_widget_id"])
        incoming_widget = present_str(incoming_cfg["owned_by_widget_id"])

        widget_compatible? =
          cond do
            detach_widget? -> is_nil(existing_widget)
            is_binary(incoming_widget) -> existing_widget == incoming_widget
            true -> true
          end

        spec_compatible? =
          not strict_pending? or
            (row.trigger == record["trigger"] and
               row.max_runs == record["max_runs"] and
               row.ends_at == record["ends_at"] and
               row.stop_condition == record["stop_condition"])

        if widget_compatible? and spec_compatible? do
          %{
            loop: to_record(row),
            old_ended_id: nil,
            old_owner_widget_id: nil
          }
        else
          Repo.rollback({:conflict, :already_bound})
        end

      %Row{status: "ended", id: old_id} = row ->
        old_cfg = row.config || %{}
        old_owner = present_str(old_cfg["owned_by_widget_id"])

        Repo.delete_all(from(a in AckRow, where: a.loop_id == ^old_id))
        Repo.delete!(row)

        %{
          loop: insert_new!(record),
          old_ended_id: old_id,
          old_owner_widget_id: old_owner
        }

      %Row{id: existing} ->
        Repo.rollback({:task_loop_exists, existing})

      nil ->
        %{
          loop: insert_new!(record),
          old_ended_id: nil,
          old_owner_widget_id: nil
        }
    end
  end

  defp present_str(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_str(_), do: nil

  defp insert_new!(%{"id" => id} = record) do
    {1, _} = Repo.insert_all(Row, [row_map(record)], log: false)
    maybe_sync_task_feed_loop!(record)
    to_record(Repo.one!(from(r in Row, where: r.id == ^id)))
  end

  defp maybe_sync_task_feed_loop!(%{
         "group_id" => group_id,
         "task_conversation_id" => task_id,
         "trigger" => trigger
       })
       when is_binary(group_id) and is_binary(task_id) and task_id != "" do
    loop_kind =
      case trigger do
        %{"every_minutes" => _} -> "every_minutes"
        %{"cron" => _} -> "cron"
        %{"events" => _} -> "events"
        _other -> nil
      end

    SalixStore.TaskFeed.sync_loop!(group_id, task_id, loop_kind)
  end

  defp maybe_sync_task_feed_loop!(_record), do: :ok

  @doc """
  Bulk status transition for one Agent: every row in `from_status` becomes
  `to_status` with `paused_by`. Returns the number of rows written. Used by
  archive (active -> paused/archive) and unarchive (paused/archive -> active).
  """
  @spec transition_by_agent(
          String.t(),
          String.t(),
          String.t() | nil,
          String.t(),
          String.t() | nil,
          integer()
        ) ::
          {:ok, non_neg_integer()} | {:error, :unavailable}
  def transition_by_agent(agent_id, from_status, from_paused_by, to_status, to_paused_by, now_ms)
      when is_binary(agent_id) and is_binary(from_status) and is_binary(to_status) and
             is_integer(now_ms) do
    query = from(r in Row, where: r.agent_id == ^agent_id and r.status == ^from_status)

    query =
      case from_paused_by do
        nil -> query
        value -> from(r in query, where: r.paused_by == ^value)
      end

    {count, _} =
      Repo.update_all(query,
        set: [status: to_status, paused_by: to_paused_by, updated_at: now_ms]
      )

    {:ok, count}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Persist an admitted event under the Loop lock before replying to its sender."
  def admit_event(observed, event, now_ms, limit, deadline_ms) do
    id = observed["id"]
    event_id = event["event_id"]

    Repo.transaction(fn ->
      case Repo.one(from(r in Row, where: r.id == ^id, lock: "FOR UPDATE")) do
        nil ->
          Repo.rollback(:not_found)

        row ->
          current = to_record(row)
          pending = current["pending_events"] || %{}

          cond do
            current["status"] != "active" ->
              Repo.rollback({:not_active, current["status"]})

            Enum.any?(
              ~w(agent_id group_id webhook_secret composio_trigger product_event),
              &(current[&1] != observed[&1])
            ) ->
              Repo.rollback(:binding_changed)

            Map.has_key?(pending, event_id) ->
              %{"accepted" => true, "duplicate" => true, "pending" => true}

            Repo.exists?(from(a in AckRow, where: a.loop_id == ^id and a.event_id == ^event_id)) ->
              %{"accepted" => true, "duplicate" => true, "pending" => false}

            map_size(pending) >= limit ->
              Repo.rollback(:mailbox_full)

            true ->
              entry = Map.put(event, "deadline_ms", now_ms + deadline_ms)
              pending = Map.put(pending, event_id, entry)

              Repo.update_all(
                from(r in Row, where: r.id == ^id),
                [set: [pending_events: pending, updated_at: now_ms]],
                log: false
              )

              %{"accepted" => true, "duplicate" => false, "pending" => true}
          end
      end
    end)
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Acknowledge and remove pending data atomically, fenced by the current guest."
  def settle_event(loop_id, incarnation, event_id, now_ms) do
    Repo.transaction(fn ->
      case Repo.one(from(r in Row, where: r.id == ^loop_id, lock: "FOR UPDATE")) do
        %Row{incarnation: ^incarnation, status: "active"} = row ->
          Repo.insert_all(AckRow, [%{loop_id: loop_id, event_id: event_id, acked_at: now_ms}],
            on_conflict: :nothing,
            conflict_target: [:loop_id, :event_id]
          )

          pending = Map.delete(row.pending_events || %{}, event_id)

          Repo.update_all(
            from(r in Row, where: r.id == ^loop_id),
            [set: [pending_events: pending, updated_at: now_ms]],
            log: false
          )

          :ok

        _ ->
          Repo.rollback(:stale_incarnation)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      error -> error
    end
  rescue
    _ -> {:error, :unavailable}
  end

  # ---- acknowledgements --------------------------------------------------

  @spec acked?(String.t(), String.t()) :: boolean()
  def acked?(loop_id, event_id) when is_binary(loop_id) and is_binary(event_id) do
    Repo.exists?(from(a in AckRow, where: a.loop_id == ^loop_id and a.event_id == ^event_id))
  rescue
    _ -> false
  end

  @doc "Drop acknowledgements older than `before_ms`. Returns the number removed."
  @spec prune_acks(integer()) :: {:ok, non_neg_integer()} | {:error, :unavailable}
  def prune_acks(before_ms) when is_integer(before_ms) do
    {count, _} = Repo.delete_all(from(a in AckRow, where: a.acked_at < ^before_ms))
    {:ok, count}
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Drop the acknowledgements of one deleted Loop."
  @spec delete_acks(String.t()) :: :ok | {:error, :unavailable}
  def delete_acks(loop_id) when is_binary(loop_id) do
    _ = Repo.delete_all(from(a in AckRow, where: a.loop_id == ^loop_id))
    :ok
  rescue
    _ -> {:error, :unavailable}
  end

  # ---- codecs --------------------------------------------------------------

  @fields ~w(id tenant_id group_id agent_id session_id name webhook_secret composio_trigger product_event task_conversation_id trigger max_runs ends_at stop_condition run_count last_run_at last_run_source next_run_at started_at ended_at ended_reason task_settle_pending elf_sha256 elf_path config status paused_by failure exit_code checkpoint pending_events incarnation incarnation_node incarnation_session object_id notify_window_start_ms notify_window_count notify_limited_since_ms restart_window_start_ms restart_count ifc created_at updated_at last_notified_at)

  @doc false
  def fields, do: @fields

  @doc false
  def to_record(%Row{} = row) do
    Enum.reduce(@fields, %{}, fn field, acc ->
      Map.put(acc, field, Map.get(row, String.to_existing_atom(field)))
    end)
  end

  @doc false
  def row_map(record) do
    %{
      id: record["id"],
      tenant_id: record["tenant_id"],
      group_id: record["group_id"],
      agent_id: record["agent_id"],
      session_id: record["session_id"],
      name: record["name"],
      webhook_secret: record["webhook_secret"],
      composio_trigger: record["composio_trigger"],
      product_event: record["product_event"],
      task_conversation_id: record["task_conversation_id"],
      trigger: record["trigger"],
      max_runs: record["max_runs"],
      ends_at: record["ends_at"],
      stop_condition: record["stop_condition"],
      run_count: record["run_count"] || 0,
      last_run_at: record["last_run_at"],
      last_run_source: record["last_run_source"],
      next_run_at: record["next_run_at"],
      started_at: record["started_at"],
      ended_at: record["ended_at"],
      ended_reason: record["ended_reason"],
      task_settle_pending: record["task_settle_pending"] == true,
      elf_sha256: record["elf_sha256"],
      elf_path: record["elf_path"],
      config: record["config"] || %{},
      status: record["status"] || "active",
      paused_by: record["paused_by"],
      failure: record["failure"],
      exit_code: record["exit_code"],
      checkpoint: record["checkpoint"],
      pending_events: record["pending_events"] || %{},
      incarnation: record["incarnation"] || 0,
      incarnation_node: record["incarnation_node"],
      incarnation_session: record["incarnation_session"],
      object_id: record["object_id"],
      notify_window_start_ms: record["notify_window_start_ms"],
      notify_window_count: record["notify_window_count"] || 0,
      notify_limited_since_ms: record["notify_limited_since_ms"],
      restart_window_start_ms: record["restart_window_start_ms"],
      restart_count: record["restart_count"] || 0,
      ifc: record["ifc"] || %{},
      created_at: record["created_at"],
      updated_at: record["updated_at"] || record["created_at"],
      last_notified_at: record["last_notified_at"]
    }
  end
end
