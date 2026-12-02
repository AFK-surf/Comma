defmodule Comma.Workers.EraseCftPersonalLinks do
  @moduledoc """
  After a Comma account is deleted, ends its personal links in every Comma for
  Teams organization (`Comma.Ports.CftBridge.erase_personal_links/1`), whether
  or not it had a Team Workspace. Enqueued in the deletion transaction
  (`Comma.AccountDeletion`) of a deployment with Comma for Teams. Until Comma
  for Teams answers, it waits and tries again; repeating it is harmless, as
  an account with no link left clears nothing.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 20,
    unique: [period: :infinity, fields: [:worker, :queue, :args]]

  alias Comma.Ports.CftBridge

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"comma_user_id" => comma_user_id}})
      when is_binary(comma_user_id) and comma_user_id != "" do
    case CftBridge.erase_personal_links(comma_user_id) do
      {:ok, _cleared} -> :ok
      {:error, :bft_subsystem_unavailable} -> {:snooze, 30}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_erase_personal_links_response, other}}
    end
  end

  def perform(%Oban.Job{}), do: {:cancel, :invalid_args}
end
