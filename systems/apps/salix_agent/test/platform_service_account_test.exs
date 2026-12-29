defmodule SalixAgent.PlatformServiceAccountTest do
  @moduledoc """
  A platform-paid external service whose account refuses a call reaches the
  `platform_service_account_failed` alert: the log event it reads and the
  `salix.platform_service.failures.total` count. Exa (web search and page
  reads) and the Jev decision provider are exercised at their HTTP seam; a
  rate limit or an outage is not reported.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.Web

  defmodule EventLog do
    @moduledoc false
    def log(%{meta: %{event: "platform_service_account_failed"} = meta}, %{
          config: %{owner: owner}
        }),
        do:
          SystemsRuntime.Proc.send(
            owner,
            {:refusal_logged, Map.take(meta, [:service, :reason, :http_status])}
          )

    def log(_event, _config), do: :ok
  end

  setup do
    owner = SystemsRuntime.Proc.self()
    id = {__MODULE__, SystemsRuntime.Proc.make_ref()}
    previous_key = SystemsRuntime.get_env(:salix_agent, :exa_api_key)
    SystemsRuntime.put_env(:salix_agent, :exa_api_key, "exa-test-key")

    :ok =
      SystemsRuntime.Telemetry.attach(
        id,
        [:salix, :platform_service, :failure],
        fn _event, _measurements, metadata, _ ->
          if SystemsRuntime.Proc.self() == owner,
            do: SystemsRuntime.Proc.send(owner, {:refusal_counted, metadata})
        end,
        nil
      )

    handler = :"platform_service_account_test_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    :ok = :logger.add_handler(handler, EventLog, %{config: %{owner: owner}})

    on_exit(fn ->
      SystemsRuntime.Telemetry.detach(id)
      :logger.remove_handler(handler)

      if previous_key,
        do: SystemsRuntime.put_env(:salix_agent, :exa_api_key, previous_key),
        else: SystemsRuntime.delete_env(:salix_agent, :exa_api_key)
    end)

    :ok
  end

  defp exa_answers(status, body) do
    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)

    [plug: {Req.Test, __MODULE__}, retry: false]
  end

  test "an Exa search out of credits is logged and counted as quota_exhausted" do
    opts =
      exa_answers(402, %{
        "requestId" => "r-1",
        "error" => "You have run out of credits",
        "tag" => "NO_MORE_CREDITS"
      })

    assert {:error, {:http, 402}} = Web.search("comma", opts)

    assert_received {:refusal_counted, %{service: "exa", reason: "quota_exhausted"}}

    assert_received {:refusal_logged,
                     %{service: "exa", reason: "quota_exhausted", http_status: 402}}
  end

  test "Exa page reads with a rejected key are counted as credentials_rejected" do
    opts = exa_answers(401, %{"error" => "Invalid API key"})

    assert {:error, {:http, 401}} = Web.contents(["https://example.com/a"], opts)
    assert_received {:refusal_counted, %{service: "exa", reason: "credentials_rejected"}}
  end

  test "a 402 body tag counts even when the provider answers another 4xx" do
    opts = exa_answers(403, %{"tag" => "NO_MORE_CREDITS"})

    assert {:error, {:http, 403}} = Web.search("comma", opts)
    assert_received {:refusal_counted, %{service: "exa", reason: "quota_exhausted"}}
  end

  test "a rate limit or an outage is not an account refusal" do
    for {status, body} <- [{429, %{"error" => "rate limited"}}, {503, %{"error" => "down"}}] do
      assert {:error, {:http, ^status}} = Web.search("comma", exa_answers(status, body))
    end

    refute_received {:refusal_counted, _}
    refute_received {:refusal_logged, _}
  end

  defmodule ProviderStub do
    @moduledoc false
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, {status, body}) do
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end
  end

  defp serve(status, body) do
    server =
      start_supervised!(
        {Bandit, plug: {ProviderStub, {status, body}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}"
  end

  test "web.read_pages reports Exa credit exhaustion before direct fetch" do
    previous = SystemsRuntime.get_env(:salix_agent, :exa_base_url)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :exa_base_url, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :exa_base_url)
    end)

    SystemsRuntime.put_env(:salix_agent, :exa_base_url, serve(402, %{"tag" => "NO_MORE_CREDITS"}))

    assert_raise RuntimeError, ~r/web.read_pages: failed: http 402/, fn ->
      Web.exa_contents(%{"urls" => ["http://127.0.0.1:1/a"]}, %{})
    end

    assert_received {:refusal_counted, %{service: "exa", reason: "quota_exhausted"}}

    assert_received {:refusal_logged,
                     %{service: "exa", reason: "quota_exhausted", http_status: 402}}
  end

  defp decide(status, error) do
    SalixAgent.Decide.Provider.request(%{"questions" => []}, %{
      endpoint: serve(status, %{"error" => error}) <> "/v1/systemone",
      api_key: "decide-key",
      model: "jev-test"
    })
  end

  test "the decision provider out of balance is counted for decide" do
    assert {:error, _} = decide(402, %{"code" => "insufficient_balance"})
    assert_received {:refusal_counted, %{service: "decide", reason: "quota_exhausted"}}
  end

  test "Decide reports insufficient quota on a 429" do
    assert {:error, %{decide_error: :rate_limited}} =
             decide(429, %{"code" => "insufficient_quota"})

    assert_received {:refusal_counted, %{service: "decide", reason: "quota_exhausted"}}

    assert_received {:refusal_logged,
                     %{service: "decide", reason: "quota_exhausted", http_status: 429}}
  end

  test "an ordinary Decide rate limit does not trigger an account alert" do
    assert {:error, %{decide_error: :rate_limited}} =
             decide(429, %{"message" => "rate limit exceeded"})

    refute_received {:refusal_counted, _}
    refute_received {:refusal_logged, _}
  end
end
