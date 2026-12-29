defmodule SalixAgent.PlatformServiceAccount do
  @moduledoc """
  A platform-paid external service (not a model provider) whose account
  refuses a call: out of credits or quota (`quota_exhausted`), or its key
  rejected (`credentials_rejected`). Retries repeat the refusal and members
  cannot fix it, so every refusal is reported for the
  `platform_service_account_failed` alert.

  `report/3` takes the HTTP status and body of one failed call. When they say
  the account itself refuses, it logs the `platform_service_account_failed`
  event (the alert reads it) and counts
  `salix.platform_service.failures.total{provider, reason}` (`provider` is
  the service). A rate limit, a
  bad request or a provider outage is not reported. Model provider accounts
  are `SalixAgent.LLM`'s (`platform_model_account_failed`).
  """

  require Logger

  @services ~w(exa asr decide media openai_voice twilio postmark)

  # Wording of an account that has run out, beyond the model providers'
  # markers in `SalixAgent.LLM.Error.provider_quota_exhausted?/1`.
  @quota_markers ["no_more_credits", "exceeded_current_quota_error"]

  @doc "The services whose refusals are reported."
  def services, do: @services

  @doc """
  The refusal class of a failed call: `"quota_exhausted"`,
  `"credentials_rejected"` or `nil` when the account did not refuse it.
  """
  @spec reason(term(), term()) :: String.t() | nil
  def reason(status, body) when is_integer(status) do
    text = body |> text() |> String.downcase()

    cond do
      SalixAgent.LLM.Error.provider_quota_exhausted?(%{status: status, body: text}) ->
        "quota_exhausted"

      status in 400..499 and Enum.any?(@quota_markers, &String.contains?(text, &1)) ->
        "quota_exhausted"

      status == 401 ->
        "credentials_rejected"

      true ->
        nil
    end
  end

  def reason(_status, _body), do: nil

  @doc "Reports one failed call of `service` when its account refused it. Never raises."
  @spec report(String.t(), term(), term()) :: :ok
  def report(service, status, body) do
    case reason(status, body) do
      nil -> :ok
      reason -> report_reason(service, reason, status)
    end
  rescue
    _ -> :ok
  end

  @doc """
  Reports one refusal of `service` already classed as `reason`
  (`"quota_exhausted"` or `"credentials_rejected"`), for a provider that says
  so without an HTTP status of its own (an error event, an error code in a
  2xx or 422 body). Never raises.
  """
  @spec report_reason(String.t(), String.t(), integer() | nil) :: :ok
  def report_reason(service, reason, http_status \\ nil) do
    Logger.error(
      "platform service account refused: service=#{service} reason=#{reason} http_status=#{http_status}",
      event: "platform_service_account_failed",
      component: "salix_agent",
      service: service,
      reason: reason,
      http_status: http_status
    )

    Salix.Telemetry.emit_platform_service_failure(service, reason)
  rescue
    _ -> :ok
  end

  defp text(body) when is_binary(body), do: body

  defp text(body) do
    case Jason.encode(body) do
      {:ok, json} -> json
      _ -> inspect(body)
    end
  end
end
