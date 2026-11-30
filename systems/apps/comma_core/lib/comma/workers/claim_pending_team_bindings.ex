defmodule Comma.Workers.ClaimPendingTeamBindings do
  @moduledoc """
  Asynchronously claims pending BFT organization member bindings after a user
  signs in or verifies their email (OTP, Google, Apple).

  BFT unavailability never blocks personal login: this job runs out-of-band on
  `:comma_external` and retries when the bridge is configured but transiently
  unreachable.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 5,
    unique: [period: 60, fields: [:worker, :queue, :args]]

  alias Comma.Ports.CftBridge

  @spec enqueue(String.t(), String.t()) :: :ok
  def enqueue(comma_user_id, verified_email)
      when is_binary(comma_user_id) and comma_user_id != "" and is_binary(verified_email) and
             verified_email != "" do
    if CftBridge.impl() != nil do
      _ =
        Oban.insert(
          Comma.Oban,
          new(%{
            "comma_user_id" => comma_user_id,
            "verified_email" => String.downcase(String.trim(verified_email))
          })
        )
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  def enqueue(_comma_user_id, _verified_email), do: :ok

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"comma_user_id" => comma_user_id, "verified_email" => verified_email}
      }) do
    if CftBridge.impl() == nil do
      :ok
    else
      case CftBridge.claim_pending_bindings(comma_user_id, verified_email) do
        {:ok, _bindings} -> :ok
        {:error, :bft_subsystem_unavailable} -> {:snooze, 30}
        {:error, reason} -> {:error, reason}
      end
    end
  end
end
