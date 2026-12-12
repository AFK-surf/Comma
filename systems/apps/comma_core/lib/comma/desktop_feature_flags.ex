defmodule Comma.DesktopFeatureFlags do
  @moduledoc "Desktop feature policy and per-user Debug settings."
  use Ecto.Schema
  use SystemsRuntime.Server
  import Ecto.Query
  alias Comma.Repo
  alias SystemsRuntime.Server

  @lists ~w(proactivity_user_ids proactive_image_user_ids proactive_demo_user_ids point_to_ask_user_ids)a
  @switches ~w(proactivity_enabled proactivity_lane_f_enabled proactivity_lane_tr_enabled
    proactive_image_enabled proactive_image_allow_tenant_pool proactive_demo_enabled point_to_ask_enabled)a
  @off ~w(proactivity_enabled proactive_image_allow_tenant_pool point_to_ask_enabled)a
  @keys @lists ++ @switches
  @names Map.new(@keys, &{Atom.to_string(&1), &1})
  @ttl 5_000

  schema "comma_desktop_feature_flags" do
    for key <- @lists, do: field(key, {:array, :string})
    for key <- @switches, do: field(key, :boolean)
    field(:revision, :integer)
    field(:updated_at, :utc_datetime_usec)
  end

  def start_link(_), do: Server.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  # Cache only overrides. Config values belong to the calling runtime context.
  def overrides do
    cached() || Server.call(__MODULE__, :load, 1_500)
  rescue
    ArgumentError -> %{}
  catch
    :exit, _ -> %{}
  end

  defp cached do
    now = SystemsClock.monotonic_time(:millisecond)

    case :ets.lookup(__MODULE__, :policy) do
      [{:policy, at, _, values}] when now >= at and now - at < @ttl -> values
      _ -> nil
    end
  end

  def invalidate, do: Server.call(__MODULE__, :invalidate)

  @impl true
  def handle_call(:invalidate, _, state) do
    :ets.delete(__MODULE__, :policy)
    {:reply, :ok, state}
  end

  def handle_call(:load, _, state) do
    {:reply, cached() || load(), state}
  end

  def handle_call({:publish, policy}, _, state) do
    case :ets.lookup(__MODULE__, :policy) do
      [{:policy, _, rev, _}] when rev > policy.revision -> :ok
      _ -> cache(policy.revision, policy.overrides)
    end

    {:reply, :ok, state}
  end

  defp load do
    case fetch() do
      {:ok, row} -> cache(row.revision, Map.take(row, @keys))
      _ -> cache(-1, %{})
    end
  end

  defp cache(revision, values) do
    :ets.insert(
      __MODULE__,
      {:policy, SystemsClock.monotonic_time(:millisecond), revision, values}
    )

    values
  end

  # The Admin command owns the outer transaction. The router publishes after it commits.
  def publish(policy) do
    unless Repo.in_transaction?(), do: Server.call(__MODULE__, {:publish, policy})
    {:ok, policy}
  end

  def value(values, key) when key in @keys do
    case Map.get(values, key) do
      nil -> config(key)
      v -> v
    end
  end

  @personal ~w(proactivity_enabled point_to_ask_enabled)
  @table "comma_user_desktop_flags"

  def update_personal(%{"kind" => "guest"}, _attrs), do: {:error, :forbidden}

  def update_personal(%{"id" => id}, attrs) when is_map(attrs) and map_size(attrs) in 1..2 do
    if Enum.all?(attrs, fn {key, v} -> key in @personal and is_boolean(v) end) do
      fields = Enum.map(Map.keys(attrs), &Map.fetch!(@names, &1))
      now = SystemsClock.timestamp(:utc_datetime_usec)

      # Serialize with account deletion and replace only the supplied switches.
      row =
        from(u in Comma.Accounts.User,
          where: u.id == ^id and u.kind == "registered" and u.status == "active",
          lock: "FOR SHARE",
          select: %{
            user_id: u.id,
            proactivity_enabled: ^Map.get(attrs, "proactivity_enabled", false),
            point_to_ask_enabled: ^Map.get(attrs, "point_to_ask_enabled", false),
            updated_at: ^now
          }
        )

      case Repo.insert_all(@table, row,
             conflict_target: :user_id,
             on_conflict: {:replace, [:updated_at | fields]}
           ) do
        {1, _} -> :ok
        {0, _} -> {:error, :forbidden}
      end
    else
      {:error, :invalid}
    end
  end

  def update_personal(_, _), do: {:error, :invalid}

  # An explicit false and a failed policy read both suspend personal access.
  # A successful read always includes the switch, even when it is null.
  def enabled_for?(flags, id, switch, users) do
    value(flags, switch) == true or
      (is_binary(id) and id != "" and
         (id in value(flags, users) or
            (Map.fetch(flags, switch) == {:ok, nil} and personal?(id, switch))))
  end

  defp personal?(id, switch) do
    query = from(f in @table, where: f.user_id == ^id, select: field(f, ^switch))
    Repo.one(query, mode: :savepoint, timeout: 1_000) == true
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, DBConnection.OwnershipError] -> false
  end

  defp config(key) when key in @lists,
    do: SystemsRuntime.get_env(:comma_core, key, []) |> List.wrap()

  defp config(key) when key in @off, do: SystemsRuntime.get_env(:comma_core, key, false) == true
  defp config(key), do: SystemsRuntime.get_env(:comma_core, key)

  defp fetch do
    case Repo.get(__MODULE__, 1, timeout: 1_000, mode: :savepoint) do
      nil -> {:error, :desktop_flags_unavailable}
      row -> {:ok, row}
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, DBConnection.OwnershipError, RuntimeError] ->
      {:error, :desktop_flags_unavailable}
  catch
    :exit, _ -> {:error, :desktop_flags_unavailable}
  end

  def get_policy do
    with {:ok, row} <- fetch(), do: {:ok, policy(row)}
  end

  defp policy(row) do
    overrides = Map.take(row, @keys)
    defaults = Map.new(@keys, &{&1, config(&1)})
    effective = Map.merge(defaults, overrides, fn _, d, v -> if is_nil(v), do: d, else: v end)

    %{
      overrides: overrides,
      config_defaults: defaults,
      effective: effective,
      revision: row.revision,
      updated_at: row.updated_at
    }
  end

  def update_policy(%{"expected_revision" => rev, "overrides" => changes} = attrs)
      when is_integer(rev) and rev in 0..2_147_483_646 and is_map(changes) and
             map_size(changes) > 0 do
    with true <- Enum.all?(changes, fn {name, v} -> valid?(@names[name], v) end),
         {:ok, before} <- fetch(),
         true <- before.revision == rev or {:error, :revision_conflict} do
      updates = Enum.map(changes, fn {name, v} -> {@names[name], v} end)
      query = from(r in __MODULE__, where: r.id == 1 and r.revision == ^rev, select: r)

      case Repo.update_all(query,
             set: [{:updated_at, SystemsClock.timestamp(:utc_datetime_usec)} | updates],
             inc: [revision: 1]
           ) do
        {1, [row]} ->
          if id = attrs["admin_command_id"] do
            audit = from(e in Comma.Admin.AuditEvent, where: e.id == ^id)

            evidence = %{"before" => Map.take(before, @keys), "after" => Map.take(row, @keys)}
            {1, _} = Repo.update_all(audit, set: [evidence: evidence])
          end

          publish(policy(row))

        _ ->
          {:error, :revision_conflict}
      end
    else
      false -> {:error, :invalid_desktop_flags}
      error -> error
    end
  end

  def update_policy(_), do: {:error, :invalid_desktop_flags}

  defp valid?(nil, _), do: false
  defp valid?(_, nil), do: true
  defp valid?(k, v) when k in @switches, do: is_boolean(v)

  defp valid?(_, ids) when is_list(ids),
    do:
      Enum.all?(
        ids,
        &(is_binary(&1) and byte_size(&1) in 1..255 and String.trim(&1) == &1 and
            not String.contains?(&1, <<0>>))
      )

  defp valid?(_, _), do: false
end
