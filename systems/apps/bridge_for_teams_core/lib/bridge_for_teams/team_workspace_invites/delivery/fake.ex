defmodule BridgeForTeams.TeamWorkspaceInvites.Delivery.Fake do
  @moduledoc """
  In-memory `BridgeForTeams.TeamWorkspaceInvites.Delivery` for tests: no
  network. Records deliveries in the calling process's dictionary, so it only
  sees sends made in that process (`Reconciler.drain_once/1` runs in the
  caller). `script_result/1` makes later sends return a given result.
  """
  @behaviour BridgeForTeams.TeamWorkspaceInvites.Delivery

  @deliveries_key {__MODULE__, :deliveries}
  @result_key {__MODULE__, :result}

  @doc "Deliveries recorded in the current process, oldest first."
  @spec deliveries() :: [
          %{
            email: String.t(),
            subject: String.t(),
            body: String.t(),
            html: String.t(),
            attachments: [map()]
          }
        ]
  def deliveries, do: Enum.reverse(Process.get(@deliveries_key, []))

  @doc "Override what later sends in the current process return."
  @spec script_result({:ok, map()} | {:error, term()} | nil) :: :ok
  def script_result(nil) do
    Process.delete(@result_key)
    :ok
  end

  def script_result(result) do
    Process.put(@result_key, result)
    :ok
  end

  @impl true
  def configured?, do: true

  @impl true
  def deliver_invite(email, %{subject: subject, text: body, html: html} = message) do
    case Process.get(@result_key) do
      {:error, _reason} = error ->
        error

      _ ->
        entry = %{
          email: email,
          subject: subject,
          body: body,
          html: html,
          attachments: Map.get(message, :attachments, [])
        }

        Process.put(@deliveries_key, [entry | Process.get(@deliveries_key, [])])
        {:ok, %{provider_message_id: "fake-invite-#{length(deliveries())}"}}
    end
  end
end
