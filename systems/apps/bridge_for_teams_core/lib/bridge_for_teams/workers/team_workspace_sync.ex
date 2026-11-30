defmodule BridgeForTeams.Workers.TeamWorkspaceSync do
  @moduledoc """
  Crash-recoverable cross-database revocation/sync worker for Team Comma
  Workspace bindings (team-workspace-design-v3.md §2.3.3).

  Enqueued inside the initiating `BridgeForTeams.Repo.transaction` via
  `BridgeForTeams.Outbox` (`reconcile_outbox`, op `"team_workspace_sync"`) so
  even if the process crashes immediately after committing the binding version
  bump, `BridgeForTeams.Salix.Reconciler` retries until both
  `BillingCore.TeamWorkspacePools.suspend_member_cap/1` and
  `BridgeForTeams.Ports.CommaTeamWorkspace.suspend_member_workspace/1`
  converge.
  """

  import Ecto.Query

  alias BridgeForTeams.{Outbox, Repo}
  alias BridgeForTeams.Ports.CommaTeamWorkspace
  alias BridgeForTeams.Schema.ReconcileOutbox

  @aggregate "team_workspace_binding"
  @op "team_workspace_sync"

  @doc """
  Insert a durable retry row in `reconcile_outbox`. Must be called inside the
  enclosing `BridgeForTeams.Repo.transaction`.
  """
  @spec enqueue_suspend(map()) :: {:ok, ReconcileOutbox.t()} | {:error, Ecto.Changeset.t()}
  def enqueue_suspend(
        %{
          binding_id: binding_id,
          binding_version: binding_version,
          org_id: org_id,
          bft_user_id: bft_user_id
        } = params
      )
      when is_binary(binding_id) and is_integer(binding_version) and binding_version >= 1 do
    payload = %{
      "op" => "suspend",
      "binding_id" => binding_id,
      "binding_version" => binding_version,
      "revoked_from_version" => Map.get(params, :revoked_from_version),
      "org_id" => org_id,
      "bft_user_id" => bft_user_id,
      "target_workspace_id" => Map.get(params, :target_workspace_id),
      "target_comma_user_id" => Map.get(params, :target_comma_user_id),
      "idempotency_key" =>
        Map.get(params, :idempotency_key) || "bft:suspend:#{binding_id}:v#{binding_version}"
    }

    Outbox.enqueue(@aggregate, binding_id, @op, payload)
  end

  @doc """
  Execute the two-sided online cutover (BillingCore cap suspension + Comma
  workspace suspension) for a sync payload.

  Never raises on BillingCore or Comma transport/DB failures: any non-`:ok` /
  non-`:stale_binding_version` failure returns `{:error, {:transient, reason}}`
  so `BridgeForTeams.Salix.Reconciler` keeps the row pending for retry without
  rolling back the batch transaction or marking a transient outage as permanent.
  """
  @spec perform(map()) :: {:ok, :converged} | {:error, term()}
  def perform(%{} = raw_payload) do
    payload = stringify_keys(raw_payload)

    case payload["op"] do
      "suspend" ->
        perform_suspend(payload)

      other ->
        {:error, {:unknown_sync_op, other}}
    end
  end

  @doc """
  Run the sync immediately after transaction commit and mark the outbox row
  `"done"` if both sides converge online. If either side is transiently
  unavailable, leaves the outbox row `"pending"` for background retry and
  returns `{:pending_sync, reason}`.
  """
  @spec settle_after_commit(ReconcileOutbox.t() | nil, map()) ::
          :converged | {:pending_sync, term()}
  def settle_after_commit(outbox_row, payload) do
    case perform(payload) do
      {:ok, :converged} ->
        mark_outbox_done(outbox_row)
        :converged

      {:error, {:transient, reason}} ->
        {:pending_sync, reason}

      {:error, reason} ->
        {:pending_sync, reason}
    end
  end

  @doc "Safely invoke `BillingCore.TeamWorkspacePools.suspend_member_cap/1` without raising."
  @spec safe_suspend_member_cap(map()) :: :ok | {:error, {:transient, term()}}
  def safe_suspend_member_cap(%{} = params) do
    # Settle any uncommitted credit-cap updates for this binding before
    # suspending its BillingCore cap; rows already `billing_committed: true`
    # (only waiting for audit backfill) do not block suspension.
    with :ok <-
           BridgeForTeams.TeamWorkspaceBindings.settle_pending_credit_caps(params[:binding_id]) do
      result =
        try do
          BillingCore.TeamWorkspacePools.suspend_member_cap(params)
        rescue
          e -> {:error, {:billing_exception, e.__struct__}}
        catch
          kind, reason -> {:error, {:billing_exit, {kind, reason}}}
        end

      case accept_idempotent_suspend(result) do
        :ok -> :ok
        {:error, reason} -> {:error, {:transient, reason}}
      end
    end
  end

  defp perform_suspend(payload) do
    org_id = payload["org_id"]
    bft_user_id = payload["bft_user_id"]
    binding_id = payload["binding_id"]
    binding_version = payload["binding_version"]
    workspace_id = blank_to_nil(payload["target_workspace_id"])
    comma_user_id = blank_to_nil(payload["target_comma_user_id"])

    billing_workspace_id =
      if Map.has_key?(payload, "billing_workspace_id"),
        do: blank_to_nil(payload["billing_workspace_id"]),
        else: workspace_id

    idempotency_key =
      payload["idempotency_key"] || "bft:suspend:#{binding_id}:v#{binding_version}"

    billing_params = %{
      org_id: org_id,
      bft_user_id: bft_user_id,
      workspace_id: billing_workspace_id,
      binding_id: binding_id,
      binding_version: binding_version
    }

    with :ok <- safe_suspend_member_cap(billing_params) do
      if is_nil(workspace_id) and is_nil(comma_user_id) do
        # Unbinding a pending_signup record that never had a Comma user or workspace.
        {:ok, :converged}
      else
        comma_result =
          try do
            CommaTeamWorkspace.impl().suspend_member_workspace(%{
              org_id: org_id,
              bft_user_id: bft_user_id,
              comma_user_id: comma_user_id,
              workspace_id: workspace_id,
              binding_id: binding_id,
              binding_version: binding_version,
              idempotency_key: idempotency_key
            })
          rescue
            e -> {:error, {:comma_exception, e.__struct__}}
          catch
            kind, reason -> {:error, {:comma_exit, {kind, reason}}}
          end

        case accept_idempotent_suspend(comma_result) do
          :ok -> {:ok, :converged}
          {:error, reason} -> {:error, {:transient, reason}}
        end
      end
    end
  end

  defp accept_idempotent_suspend(:ok), do: :ok
  defp accept_idempotent_suspend({:ok, _}), do: :ok
  # A newer binding_version already won the watermark on the target side.
  defp accept_idempotent_suspend({:error, :stale_binding_version}), do: :ok
  defp accept_idempotent_suspend({:error, _} = err), do: err
  defp accept_idempotent_suspend(other), do: {:error, {:unexpected_suspend_result, other}}

  defp mark_outbox_done(%ReconcileOutbox{id: id}) when is_binary(id) do
    now = SystemsClock.utc_now()

    from(r in ReconcileOutbox, where: r.id == ^id and r.status == "pending")
    |> Repo.update_all(
      set: [status: "done", processed_at: now, attempts: 1],
      inc: []
    )

    :ok
  end

  defp mark_outbox_done(_), do: :ok

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp stringify_keys(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end
end
