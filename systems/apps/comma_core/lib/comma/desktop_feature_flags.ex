defmodule Comma.DesktopFeatureFlags do
  @moduledoc "Desktop feature policy and per-user Debug settings."
  use Ecto.Schema
  use SystemsRuntime.Server
  import Ecto.Query
  alias Comma.Repo
  alias SystemsRuntime.Server

  @lists ~w(proactivity_user_ids proactive_image_user_ids proactive_demo_user_ids point_to_ask_user_ids home_spaces_user_ids)a
  @switches ~w(proactivity_enabled proactivity_lane_f_enabled proactivity_lane_tr_enabled
    proactive_image_enabled proactive_image_allow_tenant_pool proactive_demo_enabled point_to_ask_enabled
    home_spaces_enabled)a
  @off ~w(proactivity_enabled proactive_image_allow_tenant_pool point_to_ask_enabled home_spaces_enabled)a
  @keys @lists ++ @switches
  @names Map.new(@keys, &{Atom.to_string(&1), &1})
  @ttl 5_000
  @max_entries 4_096
  @table "comma_user_desktop_flags"
  @fetch_errors [
    RuntimeError,
    Postgrex.Error,
    DBConnection.ConnectionError,
    DBConnection.TransactionError
  ]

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
    cached(:policy) || Server.call(__MODULE__, :load, 1_500)
  rescue
    ArgumentError -> %{}
  catch
    :exit, _ -> %{}
  end

  defp now, do: SystemsClock.monotonic_time(:millisecond)

  defp cached(key) do
    t = now()

    case :ets.lookup(__MODULE__, key) do
      [{:policy, at, _, values}] when t >= at and t - at < @ttl -> values
      [{{:personal, _}, at, pair}] when t >= at and t - at < @ttl -> pair
      [{{:group_owner, _}, at, owner_id}] when t >= at and t - at < @ttl -> {:ok, owner_id}
      _ -> nil
    end
  end

  def invalidate, do: Server.call(__MODULE__, :invalidate)

  @impl true
  def handle_call(:invalidate, _, s), do: {:reply, :ets.delete_all_objects(__MODULE__) && :ok, s}
  def handle_call({:drop, id}, _, s), do: {:reply, :ets.delete(__MODULE__, {:personal, id}), s}
  def handle_call(:load, _, s), do: {:reply, cached(:policy) || load(), s}

  def handle_call({:personal, id}, _, s),
    do: {:reply, cached({:personal, id}) || load_user(id), s}

  def handle_call({:group_owner, group_id}, _, s) do
    owner_id =
      case cached({:group_owner, group_id}) do
        {:ok, id} -> id
        nil -> load_group_owner(group_id)
      end

    {:reply, owner_id, s}
  end

  def handle_call({:publish, policy}, _, state) do
    case :ets.lookup(__MODULE__, :policy) do
      [{:policy, _, rev, _}] when rev > policy.revision -> :ok
      _ -> cache(policy.revision, policy.overrides)
    end

    {:reply, :ok, state}
  end

  defp load do
    case fetch_raw() do
      {:ok, row} -> cache(row.revision, Map.take(row, @keys))
      # Do not negative-cache test sandbox ownership errors in the node-global table.
      {:error, :ownership_error} -> %{}
      _ -> cache(-1, %{})
    end
  rescue
    DBConnection.OwnershipError -> %{}
    _ -> cache(-1, %{})
  catch
    _, _ -> cache(-1, %{})
  end

  defp fetch_personal(id) do
    q =
      from(f in @table,
        where: f.user_id == ^id,
        select: {f.proactivity_enabled, f.point_to_ask_enabled, f.home_spaces_enabled}
      )

    with {p, a, h} <- read(&Repo.one(q, &1)),
         do: {:ok, {p == true, a == true, h == true}},
         else: (_ -> {:ok, {false, false, false}})
  rescue
    DBConnection.OwnershipError -> {:error, :ownership_error}
    _ -> {:ok, {false, false, false}}
  catch
    _, _ -> {:ok, {false, false, false}}
  end

  defp query_personal(id) do
    case fetch_personal(id) do
      {:ok, pair} -> pair
      {:error, :ownership_error} -> {false, false, false}
    end
  end

  defp load_user(id) do
    case fetch_personal(id) do
      {:ok, pair} ->
        t = now()
        evict_if_full(t, {:personal, id})
        :ets.insert(__MODULE__, {{:personal, id}, t, pair})
        pair

      {:error, :ownership_error} ->
        {false, false, false}
    end
  end

  defp fetch_group_owner(group_id) do
    q =
      from(w in "comma_workspaces",
        where: w.salix_group_id == ^group_id,
        select: w.owner_user_id,
        limit: 1
      )

    {:ok, read(&Repo.one(q, &1))}
  rescue
    DBConnection.OwnershipError -> {:error, :ownership_error}
    _ -> {:ok, nil}
  catch
    _, _ -> {:ok, nil}
  end

  defp load_group_owner(group_id) do
    case fetch_group_owner(group_id) do
      {:ok, owner_id} ->
        t = now()
        evict_if_full(t, {:group_owner, group_id})
        :ets.insert(__MODULE__, {{:group_owner, group_id}, t, owner_id})
        owner_id

      {:error, :ownership_error} ->
        nil
    end
  end

  defp evict_if_full(t, incoming_key) do
    if :ets.info(__MODULE__, :size) >= @max_entries do
      :ets.select_delete(__MODULE__, [
        {{{:personal, :_}, :"$1", :_}, [{:orelse, {:"=<", :"$1", t - @ttl}, {:>, :"$1", t}}],
         [true]},
        {{{:group_owner, :_}, :"$1", :_}, [{:orelse, {:"=<", :"$1", t - @ttl}, {:>, :"$1", t}}],
         [true]}
      ])

      if :ets.info(__MODULE__, :size) >= @max_entries and
           not :ets.member(__MODULE__, incoming_key) do
        with {[key], _} <-
               :ets.select(__MODULE__, [{{:"$1", :_, :_}, [{:is_tuple, :"$1"}], [:"$1"]}], 1),
             do: :ets.delete(__MODULE__, key)
      end
    end
  end

  defp invalidate_personal(id) do
    unless Repo.in_transaction?(), do: Server.call(__MODULE__, {:drop, id}, 1_500)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp cache(revision, values) do
    :ets.insert(__MODULE__, {:policy, now(), revision, values})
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

  @personal ~w(proactivity_enabled point_to_ask_enabled home_spaces_enabled)

  def home_spaces_enabled?(user_or_id),
    do: Comma.HomeSpaces.Availability.enabled_for?(user_or_id)

  @doc "Cached lookup of `comma_workspaces.owner_user_id` for a `salix_group_id`."
  @spec group_owner_id(String.t() | nil) :: String.t() | nil
  def group_owner_id(group_id) when is_binary(group_id) and group_id != "" do
    if Repo.in_transaction?() do
      case fetch_group_owner(group_id) do
        {:ok, owner_id} -> owner_id
        {:error, :ownership_error} -> nil
      end
    else
      case cached({:group_owner, group_id}) do
        {:ok, owner_id} -> owner_id
        nil -> Server.call(__MODULE__, {:group_owner, group_id}, 1_500)
      end
    end
  rescue
    ArgumentError -> nil
  catch
    :exit, _ -> nil
  end

  def group_owner_id(_), do: nil

  def update_personal(%{"kind" => "guest"}, _attrs), do: {:error, :forbidden}

  def update_personal(%{"id" => id}, attrs) when is_map(attrs) and map_size(attrs) in 1..3 do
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
            home_spaces_enabled: ^Map.get(attrs, "home_spaces_enabled", false),
            updated_at: ^now
          }
        )

      case Repo.insert_all(@table, row,
             conflict_target: :user_id,
             on_conflict: {:replace, [:updated_at | fields]}
           ) do
        {1, _} -> invalidate_personal(id)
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
    {p, a, h} =
      if Repo.in_transaction?(),
        do: query_personal(id),
        else: cached({:personal, id}) || Server.call(__MODULE__, {:personal, id}, 1_500)

    case switch do
      :proactivity_enabled -> p
      :point_to_ask_enabled -> a
      :home_spaces_enabled -> h
      _ -> false
    end
  rescue
    ArgumentError -> false
  catch
    :exit, _ -> false
  end

  # Use a savepoint only in a transaction or Sandbox; run plainly in prod non-tx paths.
  defp read(fun) do
    if Repo.in_transaction?() or Repo.config()[:pool] == Ecto.Adapters.SQL.Sandbox,
      do: fun.(mode: :savepoint, timeout: 1_000),
      else: fun.(timeout: 1_000)
  rescue
    _ in DBConnection.TransactionError -> fun.(timeout: 1_000)
  end

  defp config(key) when key in @lists,
    do: SystemsRuntime.get_env(:comma_core, key, []) |> List.wrap()

  defp config(key) when key in @off, do: SystemsRuntime.get_env(:comma_core, key, false) == true
  defp config(key), do: SystemsRuntime.get_env(:comma_core, key)

  defp fetch_raw do
    case read(&Repo.get(__MODULE__, 1, &1)) do
      nil -> {:error, :desktop_flags_unavailable}
      row -> {:ok, row}
    end
  rescue
    DBConnection.OwnershipError -> {:error, :ownership_error}
    _ in @fetch_errors -> {:error, :desktop_flags_unavailable}
  catch
    :exit, _ -> {:error, :desktop_flags_unavailable}
  end

  defp fetch do
    case fetch_raw() do
      {:error, :ownership_error} -> {:error, :desktop_flags_unavailable}
      result -> result
    end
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
