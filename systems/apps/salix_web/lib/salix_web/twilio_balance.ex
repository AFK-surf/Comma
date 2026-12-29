defmodule SalixWeb.TwilioBalance do
  @moduledoc """
  The prepaid balance of the platform's Twilio account (voice calls and SMS
  verification, `SalixVoice.Settings`), published as the gauge
  `salix.llm.platform_account.balance{provider: "twilio", kind}` that the
  `platform_model_account_low_balance` alert reads. Twilio suspends an account
  whose balance runs out, which stops calls and phone verification for every
  member.

  Every 5 minutes each node reads `GET /2010-04-01/Accounts/<sid>/Balance.json`
  once. A failed read, a currency other than USD or settings without the
  account publish nothing: the gauge keeps its last value. A refused read
  (key rejected) is reported by `SalixWeb.TwilioClient` to
  `platform_service_account_failed`.
  """

  use SystemsRuntime.Server

  @interval_ms 300_000

  def start_link(opts), do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: {:ok, schedule()}

  @impl true
  def handle_info(:poll, _state) do
    emit()
    {:noreply, schedule()}
  end

  defp schedule, do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :poll, @interval_ms)

  @doc "Read the balance and publish it. Returns the published `{currency, balance}` or nil."
  @spec emit() :: {String.t(), float()} | nil
  def emit do
    with {:ok, settings} <- SalixVoice.Settings.get(),
         {:ok, {"usd", balance}} <- SalixWeb.TwilioClient.balance(settings) do
      SystemsRuntime.Telemetry.execute(
        [:salix, :llm, :platform_account_balance],
        %{balance: balance},
        %{provider: "twilio", kind: "usd"}
      )

      {"usd", balance}
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end
end
