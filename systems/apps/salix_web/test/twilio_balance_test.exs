defmodule SalixWeb.TwilioBalanceTest do
  @moduledoc """
  The platform Twilio account's balance reaches the low-balance alert's gauge
  (`provider: "twilio"`), read with the account in `SalixVoice.Settings`; a
  rejected account is reported to `platform_service_account_failed` instead.
  """
  use SystemsClock.Case, async: false

  defmodule BalanceStub do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {status, reply} = SystemsRuntime.fetch_env!(:salix_web, :twilio_balance_stub_reply)

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :twilio_balance_stub_pid),
        {:twilio, conn.request_path, get_req_header(conn, "authorization")}
      )

      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(reply))
    end
  end

  setup do
    owner = SystemsRuntime.Proc.self()
    previous_base = SystemsRuntime.get_env(:salix_web, :twilio_api_base_url)
    SystemsRuntime.put_env(:salix_web, :twilio_balance_stub_pid, owner)

    SystemsRuntime.put_env(
      :salix_web,
      :twilio_api_base_url,
      SalixIM.TestSupport.BanditServer.serve_plug!(BalanceStub)
    )

    SalixStore.S3.Fake.reset()

    {:ok, _} =
      SalixVoice.Settings.update(%{"twilio_account_sid" => "AC123", "twilio_auth_token" => "tok"})

    id = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    :ok =
      SystemsRuntime.Telemetry.attach_many(
        id,
        [[:salix, :llm, :platform_account_balance], [:salix, :platform_service, :failure]],
        fn event, measurements, metadata, _ ->
          if SystemsRuntime.Proc.self() == owner,
            do: SystemsRuntime.Proc.send(owner, {event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn ->
      SystemsRuntime.Telemetry.detach(id)
      SystemsRuntime.delete_env(:salix_web, :twilio_balance_stub_pid)
      SystemsRuntime.delete_env(:salix_web, :twilio_balance_stub_reply)

      if previous_base,
        do: SystemsRuntime.put_env(:salix_web, :twilio_api_base_url, previous_base),
        else: SystemsRuntime.delete_env(:salix_web, :twilio_api_base_url)
    end)

    :ok
  end

  test "publishes the account's USD balance read with its credentials" do
    SystemsRuntime.put_env(
      :salix_web,
      :twilio_balance_stub_reply,
      {200, %{"account_sid" => "AC123", "balance" => "17.42", "currency" => "USD"}}
    )

    assert {"usd", 17.42} == SalixWeb.TwilioBalance.emit()

    assert_received {:twilio, "/2010-04-01/Accounts/AC123/Balance.json",
                     ["Basic " <> credentials]}

    assert Base.decode64!(credentials) == "AC123:tok"

    assert_received {[:salix, :llm, :platform_account_balance], %{balance: 17.42},
                     %{provider: "twilio", kind: "usd"}}
  end

  test "a rejected account publishes no balance and is reported as an account refusal" do
    SystemsRuntime.put_env(
      :salix_web,
      :twilio_balance_stub_reply,
      {401, %{"code" => 20003, "message" => "Authenticate"}}
    )

    assert nil == SalixWeb.TwilioBalance.emit()
    refute_received {[:salix, :llm, :platform_account_balance], _, _}

    assert_received {[:salix, :platform_service, :failure], _,
                     %{service: "twilio", reason: "credentials_rejected"}}
  end

  test "an inactive Twilio account reports exhausted quota without a balance" do
    SystemsRuntime.put_env(
      :salix_web,
      :twilio_balance_stub_reply,
      {400, %{"code" => 20005, "message" => "Account not active"}}
    )

    assert nil == SalixWeb.TwilioBalance.emit()
    refute_received {[:salix, :llm, :platform_account_balance], _, _}

    assert_received {[:salix, :platform_service, :failure], _,
                     %{service: "twilio", reason: "quota_exhausted"}}
  end
end
