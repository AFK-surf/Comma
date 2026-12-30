defmodule SalixIM.Provider.Slack.AudiencePlacement do
  @moduledoc """
  Classifies a Slack user against an installation's workspace and enterprise.

  Channel checks read channel member IDs (`conversations.members`) live on
  every call, while both the workspace directory cache (`users.list`, up to 5
  pages of 1,000 members, single-flight coalesced per connect key with a
  15-second server-side deadline) and the single-user `users.info` cache have
  up to a 60-second TTL (measured from fetch start for the directory). Uncached
  external guests or members already marked external are blocked immediately;
  role changes for cached members take up to 60 seconds to reflect.
  """

  use SystemsRuntime.Server

  alias SalixIM.Provider.Slack.API

  @table :salix_im_conversation_audience_slack_users
  @slots 4096
  @ttl_ms 60_000
  @directory_table :salix_im_conversation_audience_slack_directory
  @directory_slots 512
  @directory_ttl_ms 60_000
  @directory_page_limit 1000
  @directory_max_pages 5
  @directory_fetch_timeout_ms 15_000

  def start_link(_opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    {:ok, %{inflight: %{}, refs: %{}}}
  end

  def create_table! do
    SystemsRuntime.ETS.new(@table, [:named_table, :public, :set, read_concurrency: true])

    SystemsRuntime.ETS.new(@directory_table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true
    ])
  end

  @spec classify_user(map(), map()) :: :internal | :external | :unknown
  def classify_user(connect, user) when is_map(connect) and is_map(user) do
    enterprise = user["enterprise_user"]

    pairs = [
      {connect["workspace_id"], user["team_id"]},
      {connect["enterprise_id"], if(is_map(enterprise), do: enterprise["enterprise_id"])}
    ]

    own_dimensions = Enum.filter(pairs, fn {ours, _theirs} -> id?(ours) end)

    cond do
      Enum.any?(~w(is_restricted is_ultra_restricted is_stranger), &(user[&1] == true)) ->
        :external

      user["deleted"] == true or user["is_invited_user"] == true ->
        :unknown

      Enum.any?(own_dimensions, fn {ours, theirs} -> ours == theirs end) ->
        :internal

      own_dimensions != [] and Enum.all?(own_dimensions, fn {_ours, theirs} -> id?(theirs) end) ->
        :external

      true ->
        :unknown
    end
  end

  def classify_user(_connect, _user), do: :unknown

  @doc """
  Classifies a Slack user as a channel member.

  Deactivated users (`deleted: true`, including former guests and uninstalled
  bots) return `:inactive` so multi-member channel checks ignore accounts that
  can no longer sign in or read messages. Single-user / DM checks
  (`classify_user/2`) keep returning `:unknown` for deactivated users.
  """
  @spec classify_channel_member(map(), map()) :: :internal | :external | :inactive | :unknown
  def classify_channel_member(connect, user) when is_map(connect) and is_map(user) do
    cond do
      user["deleted"] == true ->
        :inactive

      Enum.any?(~w(is_restricted is_ultra_restricted is_stranger), &(user[&1] == true)) ->
        :external

      true ->
        classify_user(connect, user)
    end
  end

  def classify_channel_member(_connect, _user), do: :unknown

  @doc false
  def lookup_user(connect, user_id, on_miss \\ &read_user/2) do
    key = user_cache_key(connect, user_id)
    slot = :erlang.phash2(key, @slots)
    now = SystemsClock.monotonic_time(:millisecond)
    table = SystemsRuntime.ETS.whereis(@table)

    case cached(table, slot) do
      [{^slot, ^key, expires_at, placement}] when expires_at > now ->
        placement

      _miss ->
        placement = on_miss.(connect, user_id)

        # A collision only evicts the old entry. Keep conclusive users.info answers.
        if table != :undefined and placement in [:internal, :external] do
          SystemsRuntime.ETS.insert(table, {slot, key, now + @ttl_ms, placement})
        end

        placement
    end
  end

  @doc false
  def lookup_channel_member(connect, user_id, on_miss \\ &read_channel_member/2) do
    lookup_user(connect, user_id, on_miss)
  end

  @doc false
  def read_user(connect, user_id, opts \\ []) do
    case API.request_form(API.installation(connect), "users.info", [user: user_id], opts) do
      %{"user" => %{"id" => ^user_id} = user} -> classify_user(connect, user)
      _ -> :read_failed
    end
  rescue
    error in API.Error -> read_error(error)
  end

  @doc false
  def read_channel_member(connect, user_id, opts \\ []) do
    case API.request_form(API.installation(connect), "users.info", [user: user_id], opts) do
      %{"user" => %{"id" => ^user_id} = user} -> classify_channel_member(connect, user)
      _ -> :read_failed
    end
  rescue
    error in API.Error -> read_error(error)
  end

  @doc """
  Returns a compact `%{user_id => :internal | :external | :inactive | :unknown}`
  map for the connect's workspace from `users.list`, cached in ETS for 60s.

  Reads up to #{@directory_max_pages} pages of #{@directory_page_limit} members.
  If a workspace exceeds #{@directory_max_pages} pages, the fetched pages are
  still cached and returned so members within them resolve in O(1) while
  callers bound fallback `users.info` lookups for misses. Concurrent cold
  misses for the same connect key coalesce into a single in-flight fetch.
  """
  @spec workspace_directory(map(), keyword()) :: {:ok, map()} | :error
  def workspace_directory(connect, opts \\ []) when is_map(connect) do
    key = directory_cache_key(connect)

    case cached_directory(key) do
      {:ok, directory} ->
        {:ok, directory}

      :miss ->
        if SystemsRuntime.Proc.whereis(__MODULE__) != nil do
          try do
            SystemsRuntime.Server.call(
              __MODULE__,
              {:fetch_directory, key, connect, opts},
              @directory_fetch_timeout_ms + 1_000
            )
          catch
            :exit, _reason -> :error
          end
        else
          started_at = SystemsClock.monotonic_time(:millisecond)

          case fetch_workspace_directory(connect, nil, 1, %{}, opts) do
            {:ok, directory} ->
              maybe_cache_directory(key, directory, started_at)
              {:ok, directory}

            :error ->
              :error
          end
        end
    end
  end

  @impl true
  def handle_call({:fetch_directory, key, connect, opts}, from, state) do
    case cached_directory(key) do
      {:ok, directory} ->
        {:reply, {:ok, directory}, state}

      :miss ->
        case Map.get(state.inflight, key) do
          %{waiters: waiters} = entry ->
            inflight = Map.put(state.inflight, key, %{entry | waiters: [from | waiters]})
            {:noreply, %{state | inflight: inflight}}

          nil ->
            server = self()
            started_at = SystemsClock.monotonic_time(:millisecond)

            {pid, ref} =
              SystemsRuntime.Proc.spawn_monitor(fn ->
                timer_ref =
                  SystemsClock.send_after(
                    server,
                    {:directory_timeout, key, self()},
                    @directory_fetch_timeout_ms
                  )

                result = fetch_workspace_directory(connect, nil, 1, %{}, opts)
                _ = SystemsClock.cancel_timer(timer_ref)
                send(server, {:directory_result, key, self(), started_at, result})
              end)

            entry = %{pid: pid, ref: ref, waiters: [from]}

            {:noreply,
             %{
               state
               | inflight: Map.put(state.inflight, key, entry),
                 refs: Map.put(state.refs, ref, key)
             }}
        end
    end
  end

  @impl true
  def handle_info({:directory_result, key, pid, started_at, result}, state) do
    case Map.get(state.inflight, key) do
      %{pid: ^pid, ref: ref, waiters: waiters} ->
        SystemsRuntime.Proc.demonitor(ref, [:flush])

        if match?({:ok, _}, result) do
          {:ok, directory} = result
          maybe_cache_directory(key, directory, started_at)
        end

        Enum.each(waiters, &SystemsRuntime.Server.reply(&1, result))

        {:noreply,
         %{
           state
           | inflight: Map.delete(state.inflight, key),
             refs: Map.delete(state.refs, ref)
         }}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({:directory_timeout, key, pid}, state) do
    case Map.get(state.inflight, key) do
      %{pid: ^pid, ref: ref, waiters: waiters} ->
        SystemsRuntime.Proc.demonitor(ref, [:flush])
        SystemsRuntime.Proc.exit(pid, :kill)
        Enum.each(waiters, &SystemsRuntime.Server.reply(&1, :error))

        {:noreply,
         %{
           state
           | inflight: Map.delete(state.inflight, key),
             refs: Map.delete(state.refs, ref)
         }}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.refs, ref) do
      {nil, refs} ->
        {:noreply, %{state | refs: refs}}

      {key, refs} ->
        {entry, inflight} = Map.pop(state.inflight, key)

        if is_map(entry) do
          Enum.each(entry.waiters, &SystemsRuntime.Server.reply(&1, :error))
        end

        {:noreply, %{state | inflight: inflight, refs: refs}}
    end
  end

  defp cached_directory(key) do
    slot = :erlang.phash2(key, @directory_slots)
    now = SystemsClock.monotonic_time(:millisecond)
    table = SystemsRuntime.ETS.whereis(@directory_table)

    case cached(table, slot) do
      [{^slot, ^key, expires_at, directory}] when expires_at > now -> {:ok, directory}
      _miss -> :miss
    end
  end

  defp maybe_cache_directory(key, directory, started_at) do
    expires_at = started_at + @directory_ttl_ms
    now = SystemsClock.monotonic_time(:millisecond)
    table = SystemsRuntime.ETS.whereis(@directory_table)

    if table != :undefined and now < expires_at do
      slot = :erlang.phash2(key, @directory_slots)
      SystemsRuntime.ETS.insert(table, {slot, key, expires_at, directory})
    end

    :ok
  end

  defp fetch_workspace_directory(connect, cursor, page_num, acc, opts) do
    fields =
      [limit: @directory_page_limit] ++
        if(is_binary(cursor) and cursor != "", do: [cursor: cursor], else: [])

    case API.request_form(API.installation(connect), "users.list", fields, opts) do
      %{"members" => members} = page when is_list(members) ->
        updated =
          Enum.reduce(members, acc, fn
            %{"id" => user_id} = user, map when is_binary(user_id) ->
              if id?(user_id),
                do: Map.put(map, user_id, classify_channel_member(connect, user)),
                else: map

            _other, map ->
              map
          end)

        next = get_in(page, ["response_metadata", "next_cursor"])

        cond do
          next in [nil, ""] or page_num >= @directory_max_pages ->
            {:ok, updated}

          is_binary(next) ->
            fetch_workspace_directory(connect, next, page_num + 1, updated, opts)

          true ->
            :error
        end

      _other ->
        :error
    end
  rescue
    _error in [API.Error, ArgumentError] -> :error
  catch
    _kind, _reason -> :error
  end

  defp user_cache_key(connect, user_id) do
    {connect["tenant_id"], connect["group_id"], connect["connect_id"],
     connect["connect_generation"], connect["workspace_id"], connect["enterprise_id"], user_id}
  end

  defp directory_cache_key(connect) do
    {connect["tenant_id"], connect["group_id"], connect["connect_id"],
     connect["connect_generation"], connect["workspace_id"], connect["enterprise_id"]}
  end

  @doc false
  def read_error(%API.Error{status: 429}), do: :rate_limited
  def read_error(%API.Error{message: "missing_scope"}), do: :scope_missing
  def read_error(%API.Error{status: 403}), do: :scope_missing
  def read_error(%API.Error{}), do: :read_failed

  defp id?(value), do: is_binary(value) and String.trim(value) != ""

  defp cached(:undefined, _slot), do: []
  defp cached(table, slot), do: SystemsRuntime.ETS.lookup(table, slot)
end
