defmodule Comma.Workers.SynchronicityProvision do
  @moduledoc "Provisions Drive independently of Workspace readiness."

  use Oban.Worker,
    queue: :comma_drive,
    max_attempts: 12,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      states: :incomplete
    ]

  import Ecto.Query

  alias Comma.Data.Workspace
  alias Comma.{Repo, Synchronicity}
  alias Comma.Synchronicity.Singleflight

  @worker_name "Comma.Workers.SynchronicityProvision"

  @impl Oban.Worker
  def timeout(_job), do: run_budget_ms()

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"workspace_id" => workspace_id} = args}) do
    if Synchronicity.configured?() do
      deadline_ms = SystemsClock.monotonic_time(:millisecond) + run_budget_ms()
      prev_deadline = Process.put(:synchronicity_http_deadline_ms, deadline_ms)

      try do
        if earlier_executing_job?(job_id, workspace_id) do
          {:snooze, 1}
        else
          if args["recheck"] == true do
            Singleflight.invalidate({:provision_workspace, workspace_id})
          end

          case Repo.get(Workspace, workspace_id) do
            %Workspace{status: "active", kind: "standard"} = workspace ->
              provision(workspace, deadline_ms)

            _ ->
              :ok
          end
        end
      after
        if is_nil(prev_deadline),
          do: Process.delete(:synchronicity_http_deadline_ms),
          else: Process.put(:synchronicity_http_deadline_ms, prev_deadline)
      end
    else
      :ok
    end
  end

  defp run_budget_ms do
    lease_ms = SystemsRuntime.get_env(:comma_core, :operation_claim_timeout_ms, 300_000)
    max(min(div(lease_ms, 2), 120_000), 1_000)
  end

  defp earlier_executing_job?(job_id, workspace_id) when is_integer(job_id) do
    lease_ms = SystemsRuntime.get_env(:comma_core, :operation_claim_timeout_ms, 300_000)
    cutoff = DateTime.add(SystemsClock.utc_now(), -lease_ms, :millisecond)

    Repo.exists?(
      from(j in Oban.Job,
        where:
          j.worker == @worker_name and
            j.state == "executing" and
            j.id < ^job_id and
            fragment("?->>'workspace_id' = ?", j.args, ^workspace_id) and
            fragment(
              "COALESCE(?, ?, ?) >= ?",
              j.attempted_at,
              j.scheduled_at,
              j.inserted_at,
              ^cutoff
            )
      )
    )
  end

  defp earlier_executing_job?(_job_id, _workspace_id), do: false

  defp provision(workspace, deadline_ms) do
    with :ok <- check_deadline(deadline_ms),
         {:ok, provisioned} <- Synchronicity.provision_workspace(workspace),
         :ok <- check_deadline(deadline_ms),
         {:ok, _} <- Synchronicity.ensure_agent_key(workspace, provisioned) do
      :ok
    else
      {:error, :explicit_link_required} ->
        {:cancel, :synchronicity_link_required}

      {:error, :auth} ->
        {:cancel, :synchronicity_auth}

      {:error, reason} when reason in [:owner_not_found, :workspace_not_found] ->
        {:cancel, reason}

      {:error, {:invalid, _}} ->
        {:cancel, :synchronicity_invalid}

      {:error, _} ->
        {:error, :synchronicity_unavailable}
    end
  rescue
    _exception -> {:error, :synchronicity_unavailable}
  end

  defp check_deadline(deadline_ms) do
    if SystemsClock.monotonic_time(:millisecond) >= deadline_ms,
      do: {:error, :timeout},
      else: :ok
  end
end
