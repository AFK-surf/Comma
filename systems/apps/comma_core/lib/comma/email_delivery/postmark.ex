defmodule Comma.EmailDelivery.Postmark do
  @moduledoc """
  Production Comma login-code delivery through the shared Postmark adapter.

  Postmark does not publish an official Elixir SDK. `SalixStore.Postmark`
  isolates the provider's single JSON endpoint and intentionally disables HTTP
  retries because an interrupted response can leave message acceptance unknown.
  """

  require Logger

  @behaviour Comma.EmailDelivery

  # Postmark documents 422/ErrorCode 406 as an inactive/suppressed recipient.
  # Other responses are not safely recipient-scoped: for example, 401/ErrorCode
  # 10 is an invalid token and several 422 codes describe sender, account, or
  # message-stream configuration. Keep unknown failures provider-wide so a new
  # provider code cannot silently bypass the outage circuit.
  @recipient_rejection_error_codes [406]

  @impl true
  def send_login_code(email, code, opts) do
    message = Comma.EmailDelivery.render(opts[:purpose] || opts["purpose"], code, opts)

    from_email()
    |> SalixStore.Postmark.send_email(
      [email],
      message.subject,
      message.text,
      html_body: message.html
    )
    |> normalize_result(:login_code)
  end

  @impl true
  def send_notice(email, subject, text, html) do
    from_email()
    |> SalixStore.Postmark.send_email([email], subject, text, html_body: html)
    |> normalize_result(:notice)
  end

  defp normalize_result(:ok, _operation), do: :ok

  defp normalize_result({:error, {:transport, reason}} = result, operation) do
    warn(operation, :transport_error, transport_reason: transport_reason(reason))
    result
  end

  defp normalize_result({:error, {:postmark, status, code}}, operation)
       when is_integer(status) and (is_integer(code) or is_nil(code)) do
    outcome =
      if status == 422 and code in @recipient_rejection_error_codes,
        do: :recipient_rejected,
        else: :provider_unavailable

    warn(operation, outcome, http_status: status, postmark_error_code: code)
    {:error, outcome}
  end

  defp normalize_result({:error, :not_configured}, operation) do
    warn(operation, :not_configured, [])
    {:error, :provider_unavailable}
  end

  defp normalize_result(_unknown_result, operation) do
    warn(operation, :provider_unavailable, [])
    {:error, :provider_unavailable}
  end

  defp warn(operation, outcome, details) do
    Logger.warning(
      "Postmark email delivery failed",
      [event: :email_delivery_failed, operation: operation, outcome: outcome] ++ details
    )
  end

  defp transport_reason(%{reason: reason})
       when reason in [:timeout, :closed, :econnrefused, :econnreset, :nxdomain],
       do: reason

  defp transport_reason(_reason), do: :other

  defp from_email do
    :comma_core
    |> SystemsRuntime.get_env(:mail, [])
    |> Keyword.get(:from, "")
    |> to_string()
    |> String.trim()
  end
end
