defmodule BridgeForTeams.TeamWorkspaceInvites.Delivery do
  @moduledoc """
  Email seam for Team Comma Workspace invitations
  (`BridgeForTeams.TeamWorkspaceInvites`).

  The default implementation sends through `BridgeForTeams.TeamsMail`. Tests
  inject `BridgeForTeams.TeamWorkspaceInvites.Delivery.Fake` via
  `config :bridge_for_teams_core, :team_workspace_invite_delivery, ...`.
  """

  @doc "Whether the email can be sent at all (token + From configured)."
  @callback configured?() :: boolean()

  @doc "Send one invitation email to one recipient."
  @callback deliver_invite(email :: String.t(), subject :: String.t(), body :: String.t()) ::
              {:ok, %{provider_message_id: String.t() | nil}}
              | {:error, SalixStore.Postmark.send_error()}

  defmodule Postmark do
    @moduledoc false
    @behaviour BridgeForTeams.TeamWorkspaceInvites.Delivery

    @impl true
    def configured?, do: BridgeForTeams.TeamsMail.configured?()

    @impl true
    def deliver_invite(email, subject, body) do
      case BridgeForTeams.TeamsMail.send_message(email, subject, body) do
        {:ok, %{message_id: message_id}} -> {:ok, %{provider_message_id: message_id}}
        {:error, _reason} = error -> error
      end
    end
  end
end
