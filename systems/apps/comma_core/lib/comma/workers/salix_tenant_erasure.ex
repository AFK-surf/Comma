defmodule Comma.Workers.SalixTenantErasure do
  @moduledoc """
  Bounded, resumable Oban worker that erases a deleted personal (`kind == "standard"`)
  Workspace's Salix Tenant storage through `Salix.Control.TenantErasure`.

  Separated from `ExternalOperation` so large tenants never trip the 5-minute
  operation claim timeout or 12-attempt terminal failure cliff: each step works
  against live parent records as the cursor and returns `{:snooze, seconds}`
  while forward progress is being made. Once the primary pass completes,
  schedules one delayed second pass (`second_pass`) to sweep any late S3 writes
  from in-flight runtime ticks.

  Stall detection tracks consecutive zero-progress steps (never total snooze
  count), backoff is capped at 5 minutes independent of snooze-inflated
  `attempt`, and final failures are durably recorded in `salix_tenant_purge_queue`.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 25,
    unique: [
      period: :infinity,
      keys: [:tenant_id, :pass],
      states: :incomplete
    ]

  import Ecto.Query

  require Logger

  alias Comma.Data.Workspace
  alias Comma.Repo

  @snooze_seconds 3
  @backfill_wait_seconds 300
  @second_pass_delay_seconds 300
  @max_stalled_steps 20
  @max_backoff_seconds 300

  @doc "Builds a primary-pass erasure job for a deleted personal workspace."
  def enqueue_for_workspace(workspace, opts \\ [])

  def enqueue_for_workspace(%Workspace{kind: "standard", status: "deleted"} = workspace, opts) do
    extra_groups = Keyword.get(opts, :extra_group_ids, [])

    group_ids =
      [workspace.salix_group_id | List.wrap(extra_groups)]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    Oban.insert(
      Comma.Oban,
      new(%{
        "workspace_id" => workspace.id,
        "tenant_id" => workspace.salix_tenant_id,
        "group_ids" => group_ids,
        "pass" => "primary"
      })
    )
  end

  def enqueue_for_workspace(_workspace, _opts), do: {:ok, :skipped}

  @impl Oban.Worker
  def backoff(%Oban.Job{meta: meta}) do
    # Snoozes increment `attempt` on every step without representing failures,
    # so compute bounded exponential backoff from consecutive error count
    # persisted in `meta`, capped at 5 minutes (never multi-day default backoff).
    errors =
      case meta do
        %{"error_count" => count} when is_integer(count) and count >= 0 -> count
        _ -> 0
      end

    min(@max_backoff_seconds, 15 * trunc(:math.pow(2, min(errors, 5))))
  end

  @impl Oban.Worker
  def perform(
        %Oban.Job{
          args: %{"workspace_id" => workspace_id, "tenant_id" => tenant_id} = args
        } = job
      )
      when is_binary(workspace_id) and is_binary(tenant_id) and tenant_id != "" do
    pass = Map.get(args, "pass", "primary")
    group_ids = List.wrap(Map.get(args, "group_ids", []))

    case Repo.get(Workspace, workspace_id) do
      %Workspace{kind: "standard", status: "deleted", salix_tenant_id: ^tenant_id} = workspace ->
        merged_groups =
          [workspace.salix_group_id | group_ids]
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq()

        payload = %{
          "workspace_id" => workspace.id,
          "salix_tenant_id" => tenant_id,
          "group_ids" => merged_groups,
          "second_pass" => pass == "second_pass"
        }

        case Comma.Salix.Client.erase_tenant_step(payload) do
          {:ok, _summary} ->
            if pass == "primary" do
              case Oban.insert(
                     Comma.Oban,
                     new(
                       %{
                         "workspace_id" => workspace.id,
                         "tenant_id" => tenant_id,
                         "group_ids" => merged_groups,
                         "pass" => "second_pass"
                       },
                       schedule_in: @second_pass_delay_seconds
                     )
                   ) do
                {:ok, _job} ->
                  :ok

                {:error, reason} ->
                  handle_error(job, tenant_id, "second_pass_enqueue:" <> inspect(reason))
              end
            else
              :ok
            end

          {:defer, :blob_backfill_incomplete} ->
            Logger.warning(
              "salix_tenant_erasure deferred until forwarded_blob_isolation_v1 completes",
              workspace_id: workspace_id,
              tenant_id: tenant_id
            )

            {:snooze, @backfill_wait_seconds}

          {:more, progress} ->
            handle_more(job, workspace_id, tenant_id, progress)

          {:error, :salix_client_not_configured} ->
            :ok

          {:error, reason} when reason in [:invalid_tenant_id, :protected_tenant] ->
            Logger.warning("salix_tenant_erasure skipped protected or invalid tenant",
              workspace_id: workspace_id,
              tenant_id: tenant_id,
              reason: inspect(reason)
            )

            {:discard, reason}

          {:error, reason} ->
            handle_error(job, tenant_id, inspect(reason))
        end

      _other ->
        # Workspace is not a deleted standard personal workspace: never erase.
        :ok
    end
  end

  def perform(%Oban.Job{}), do: {:discard, :invalid_args}

  defp handle_more(%Oban.Job{meta: meta} = job, workspace_id, tenant_id, progress) do
    meta = if is_map(meta), do: meta, else: %{}
    sig = progress_signature(progress)

    made_progress? =
      (is_integer(progress[:deleted]) and progress[:deleted] > 0) or
        sig != Map.get(meta, "last_progress")

    if made_progress? do
      new_meta =
        meta
        |> Map.put("last_progress", sig)
        |> Map.put("stalled_steps", 0)
        |> Map.put("error_count", 0)

      persist_meta(job, new_meta)
      {:snooze, @snooze_seconds}
    else
      stalled = (Map.get(meta, "stalled_steps") || 0) + 1

      if stalled >= @max_stalled_steps do
        Logger.error("salix_tenant_erasure stalled with no forward progress",
          workspace_id: workspace_id,
          tenant_id: tenant_id,
          stalled_steps: stalled,
          progress: inspect(progress)
        )

        # Reset stalled_steps so the next retry (after bounded backoff) gets a fresh
        # convergence window before counting another stall error.
        handle_error(
          %Oban.Job{job | meta: Map.put(meta, "stalled_steps", 0)},
          tenant_id,
          "stalled:" <> sig
        )
      else
        new_meta =
          meta
          |> Map.put("last_progress", sig)
          |> Map.put("stalled_steps", stalled)

        persist_meta(job, new_meta)
        {:snooze, @snooze_seconds}
      end
    end
  end

  defp handle_error(
         %Oban.Job{meta: meta, attempt: attempt, max_attempts: max_attempts} = job,
         tenant_id,
         detail
       ) do
    meta = if is_map(meta), do: meta, else: %{}
    errors = (Map.get(meta, "error_count") || 0) + 1
    persist_meta(job, Map.put(meta, "error_count", errors))

    message = "salix_tenant_erasure:" <> detail

    if is_integer(attempt) and is_integer(max_attempts) and attempt >= max_attempts do
      _ = Comma.Salix.Client.record_tenant_erasure_failure(tenant_id, message)
    end

    {:error, message}
  end

  defp persist_meta(%Oban.Job{id: id}, meta) when is_integer(id) and is_map(meta) do
    Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [meta: meta])
    :ok
  end

  defp persist_meta(_job, _meta), do: :ok

  defp progress_signature(progress) when is_map(progress) do
    [
      stage: Map.get(progress, :stage),
      remaining: Map.get(progress, :remaining),
      group_id: Map.get(progress, :group_id),
      agent_id: Map.get(progress, :agent_id),
      prefix: Map.get(progress, :prefix)
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Enum.map_join(",", fn {k, v} -> "#{k}=#{v}" end)
  end

  defp progress_signature(other), do: inspect(other)
end
