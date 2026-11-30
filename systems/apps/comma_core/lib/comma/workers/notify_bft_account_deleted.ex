defmodule Comma.Workers.NotifyBftAccountDeleted do
  @moduledoc """
  Notifies BridgeForTeams and converges BillingCore after a Comma user with a
  non-suspended Team Comma Workspace deletes their personal Comma account.

  BFT is the sole authority for advancing `binding_version` (`v -> v + 1`).
  This worker NEVER fabricates a local version and NEVER skips
  `BillingCore.TeamWorkspacePools.suspend_member_cap/1` (even when no cap row
  exists yet, calling `suspend_member_cap/1` records the T1 pre-revocation
  watermark to prevent stale replays from resurrecting a cap).
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 12,
    unique: [period: :infinity, fields: [:worker, :queue, :args]]

  alias Comma.Ports.CftBridge

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{
          "org_id" => org_id,
          "bft_user_id" => bft_user_id,
          "comma_user_id" => comma_user_id,
          "workspace_id" => workspace_id,
          "binding_id" => binding_id,
          "binding_version" => binding_version
        }
      }) do
    if CftBridge.impl() == nil do
      {:error, :bft_subsystem_unavailable}
    else
      case CftBridge.notify_member_account_deleted(%{
             org_id: org_id,
             bft_user_id: bft_user_id,
             comma_user_id: comma_user_id,
             workspace_id: workspace_id,
             binding_id: binding_id,
             binding_version: binding_version
           }) do
        {:ok, %{"binding_version" => next_version}} when is_integer(next_version) ->
          suspend_billing_cap(org_id, bft_user_id, workspace_id, binding_id, next_version)

        {:ok, %{binding_version: next_version}} when is_integer(next_version) ->
          suspend_billing_cap(org_id, bft_user_id, workspace_id, binding_id, next_version)

        {:error, :bft_subsystem_unavailable} ->
          {:snooze, 30}

        {:error, :stale_binding_version} ->
          # BFT already advanced past this binding (e.g. rebind or prior revocation);
          # only treat as converged if the BillingCore cap for this workspace is not active.
          if billing_cap_not_active?(workspace_id) do
            :ok
          else
            {:error, :stale_binding_version}
          end

        {:error, reason} ->
          {:error, reason}

        other ->
          {:error, {:unexpected_bft_account_deleted_response, other}}
      end
    end
  end

  defp suspend_billing_cap(org_id, bft_user_id, workspace_id, binding_id, version) do
    case BillingCore.TeamWorkspacePools.suspend_member_cap(%{
           org_id: org_id,
           bft_user_id: bft_user_id,
           workspace_id: workspace_id,
           binding_id: binding_id,
           binding_version: version
         }) do
      :ok ->
        :ok

      {:error, :stale_binding_version} ->
        if billing_cap_not_active?(workspace_id),
          do: :ok,
          else: {:error, :stale_binding_version}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp billing_cap_not_active?(workspace_id) do
    member_ba_id = BillingCore.TeamWorkspacePools.member_billing_account_id(workspace_id)

    case BillingCore.TeamWorkspacePools.get_member_summary(member_ba_id) do
      {:ok, %{status: "suspended"}} -> true
      :not_team_member -> true
      _ -> false
    end
  end
end
