defmodule SalixCluster.PresetReflectionCoordinator do
  @moduledoc """
  Single-point Salix coordinator for built-in preset reflection Loops
  (`seed` and admin `restore`).

  Uses one indexed range query over `salix_conversation_create_requests`
  joined with `salix_conversations` and `agent_loops` under a per-`{group_id, cadence}`
  advisory lock so that:

  - Unpublished in-flight reservations are distinguished from deleted Tasks
    and never skipped to a higher generation (`{:error, :in_progress}`).
  - Pending half-created Tasks are reused in place (no orphan Tasks).
  - Live instances (`active`/`paused`/`failed`) are refused with
    `{:error, :already_exists}`.
  - Historical ended/deleted Tasks allocate `max_gen + 1` with no fixed
    lifetime attempt cap, while `"seed"` mode skips once any prior request
    exists so upgrades never resurrect ended or deleted presets.
  """

  alias SalixAgent.Loops, as: AgentLoops
  alias SalixCluster.TaskSchedules
  alias SalixIM.TaskPlacement
  alias SalixStore.{Loops, Repo}

  # Reservations without a published conversation are treated as in-flight only
  # within this bounded window (well above the 15 s ERPC timeout). Once expired
  # (or when created_at is null), they represent hard-deleted or abandoned tasks
  # and advance to max_gen + 1 instead of wedging restore permanently.
  @inflight_reservation_ttl_ms 120_000

  @doc "Return live preset cadences for `group_id` so callers can detect missing presets safely across rolling upgrades."
  @spec status(String.t(), [String.t()]) :: {:ok, map()} | {:error, term()}
  def status(group_id, cadences) when is_binary(group_id) and is_list(cadences) do
    with {:ok, live} <- Loops.live_preset_cadences(group_id, cadences) do
      {:ok, %{"live_cadences" => live, "supported" => true}}
    end
  end

  @doc "Coordinate a built-in preset reflection Loop install (`mode`: `\"restore\"` or `\"seed\"`)."
  @spec coordinate(map()) :: {:ok, map()} | {:error, term()}
  def coordinate(%{
        "group_id" => group_id,
        "router_id" => router_id,
        "cadence" => cadence,
        "name" => name,
        "trigger" => trigger,
        "mode" => mode
      })
      when is_binary(group_id) and is_binary(router_id) and is_binary(cadence) and
             is_binary(name) and is_map(trigger) and mode in ["restore", "seed"] do
    with {:ok, plan} <- plan(group_id, cadence, mode) do
      execute_plan(plan, group_id, router_id, cadence, name, trigger, mode)
    end
  end

  def coordinate(_attrs), do: {:error, :invalid_preset_request}

  @doc false
  @spec plan(String.t(), String.t(), String.t(), keyword()) ::
          {:ok,
           {:create, String.t()}
           | {:reuse, String.t(), String.t()}
           | {:seed_skip, atom()}}
          | {:error, :already_exists | :in_progress | :unavailable | term()}
  def plan(group_id, cadence, mode, opts \\ [])
      when is_binary(group_id) and is_binary(cadence) and mode in ["restore", "seed"] and
             is_list(opts) do
    base_key = "cft-preset-loop-#{cadence}:#{group_id}"
    range_start = base_key <> ":r"
    range_end = base_key <> ":s"
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> SystemsClock.system_time(:millisecond) end)

    Repo.transaction(fn ->
      Repo.query!(
        "SELECT pg_advisory_xact_lock(hashtext($1))",
        ["preset_reflection:" <> group_id <> ":" <> cadence],
        log: false
      )

      if Loops.live_preset_exists?(group_id, cadence) do
        if mode == "restore", do: {:already_exists}, else: {:seed_skip, :already_exists}
      else
        %{rows: rows} =
          Repo.query!(
            """
            SELECT
              r.request_identity,
              r.conversation_id,
              r.created_at,
              c.conversation_id IS NOT NULL AS published,
              c.deleted_at IS NOT NULL AS deleted,
              l.id AS loop_id,
              l.status AS loop_status
            FROM salix_conversation_create_requests r
            LEFT JOIN salix_conversations c
              ON c.group_id = r.group_id AND c.conversation_id = r.conversation_id
            LEFT JOIN agent_loops l
              ON l.group_id = r.group_id AND l.task_conversation_id = r.conversation_id
            WHERE r.group_id = $1
              AND (
                r.request_identity = $2
                OR (
                  r.request_identity >= $3
                  AND r.request_identity < $4
                )
              )
            """,
            [group_id, base_key, range_start, range_end],
            log: false
          )

        classify_rows(rows, base_key, mode, now_ms)
      end
    end)
    |> case do
      {:ok, {:already_exists}} -> {:error, :already_exists}
      {:ok, {:in_progress}} -> {:error, :in_progress}
      {:ok, plan} -> {:ok, plan}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp classify_rows(rows, base_key, mode, now_ms) do
    parsed =
      Enum.flat_map(rows, fn [
                               req_id,
                               conv_id,
                               created_at,
                               published,
                               deleted,
                               loop_id,
                               loop_status
                             ] ->
        case parse_gen(req_id, base_key) do
          {:ok, gen} ->
            [
              %{
                request_identity: req_id,
                conversation_id: conv_id,
                created_at: created_at,
                published: published == true,
                deleted: deleted == true,
                loop_id: loop_id,
                loop_status: loop_status,
                gen: gen
              }
            ]

          :ignore ->
            []
        end
      end)

    inflight_cutoff = now_ms - @inflight_reservation_ttl_ms

    cond do
      Enum.any?(
        parsed,
        &(&1.published and not &1.deleted and &1.loop_status in ["active", "paused", "failed"])
      ) ->
        if mode == "restore", do: {:already_exists}, else: {:seed_skip, :already_exists}

      Enum.any?(
        parsed,
        &(not &1.published and is_integer(&1.created_at) and &1.created_at >= inflight_cutoff)
      ) ->
        if mode == "restore", do: {:in_progress}, else: {:seed_skip, :in_progress}

      pending =
          Enum.find(
            parsed,
            &(&1.published and not &1.deleted and &1.loop_status == "pending")
          ) ->
        {:reuse, pending.conversation_id, pending.request_identity}

      mode == "seed" and parsed != [] ->
        # Never auto-resurrect a preset once any prior request (ended/deleted/restored) exists.
        {:seed_skip, :already_attempted}

      parsed == [] ->
        {:create, base_key}

      true ->
        max_gen = parsed |> Enum.map(& &1.gen) |> Enum.max()
        {:create, "#{base_key}:r#{max_gen + 1}"}
    end
  end

  defp parse_gen(req_id, base_key) when req_id == base_key, do: {:ok, 0}

  defp parse_gen(req_id, base_key) do
    prefix = base_key <> ":r"

    case String.replace_prefix(req_id, prefix, "") do
      ^req_id ->
        :ignore

      suffix ->
        case Integer.parse(suffix) do
          {n, ""} when n > 0 ->
            if Integer.to_string(n) == suffix, do: {:ok, n}, else: :ignore

          _ ->
            :ignore
        end
    end
  end

  defp execute_plan({:seed_skip, reason}, _group_id, _router_id, _cadence, _name, _trigger, _mode) do
    {:ok, %{"status" => "skipped", "reason" => Atom.to_string(reason)}}
  end

  defp execute_plan({:reuse, conv_id, key}, group_id, _router_id, cadence, name, _trigger, mode) do
    install_and_settle(group_id, conv_id, key, cadence, name, mode)
  end

  defp execute_plan({:create, key}, group_id, router_id, cadence, name, trigger, mode) do
    task_attrs = %{
      "client_request_id" => key,
      "title" => name,
      "content" => name,
      "conversation_metadata" => %{
        "proactive_reflection" => %{"preset" => true, "cadence" => cadence}
      },
      "loop" => %{"cadence" => trigger}
    }

    case TaskPlacement.create_preset_reflection_task(
           group_id,
           router_id,
           task_attrs,
           &TaskSchedules.create_preset_reflection_task/4
         ) do
      {:ok, %{"conversation_id" => conv_id}} when is_binary(conv_id) and conv_id != "" ->
        install_and_settle(group_id, conv_id, key, cadence, name, mode)

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_create_reply, other}}
    end
  end

  defp install_and_settle(group_id, conv_id, key, cadence, name, mode) do
    case AgentLoops.install_preset_task_loop(group_id, conv_id, cadence, name, detailed: true) do
      {:ok, :installed} ->
        {:ok,
         %{
           "status" => "installed",
           "conversation_id" => conv_id,
           "client_request_id" => key
         }}

      {:ok, :already_active} ->
        if mode == "restore",
          do: {:error, :already_exists},
          else: {:ok, %{"status" => "skipped", "reason" => "already_exists"}}

      {:error, :preset_already_exists} ->
        # A concurrent restore won under admit_active's group lock; clean up
        # our stray pending Loop so no orphan remains.
        cleanup_stray_pending_loop(group_id, conv_id)

        if mode == "restore",
          do: {:error, :already_exists},
          else: {:ok, %{"status" => "skipped", "reason" => "already_exists"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp cleanup_stray_pending_loop(group_id, conv_id) do
    case Loops.list_by_tasks(group_id, [conv_id]) do
      {:ok, [%{"id" => loop_id, "status" => "pending"}]} ->
        _ = AgentLoops.end_loop(loop_id, "cancelled", true)
        :ok

      _ ->
        :ok
    end
  end
end
