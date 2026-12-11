defmodule SalixAnalytics.SessionHistoryIndexErrorLoggingTest do
  use SystemsClock.Case, async: false

  import ExUnit.CaptureLog

  alias SalixAnalytics.SessionHistoryIndex, as: Index

  defmodule FailingPlug do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_header("x-clickhouse-exception-code", "159")
      |> send_resp(500, "SECRET_QUERY_TOKEN timeout exceeded")
    end
  end

  setup do
    previous = SystemsRuntime.get_env(:salix_analytics, :clickhouse)
    start_supervised!({Finch, name: SalixAgent.SessionHistory.HTTP})

    on_exit(fn ->
      if previous == nil,
        do: SystemsRuntime.delete_env(:salix_analytics, :clickhouse),
        else: SystemsRuntime.put_env(:salix_analytics, :clickhouse, previous)
    end)

    :ok
  end

  test "logs status and clickhouse exception code on non-200 without leaking query or body" do
    bandit =
      start_supervised!(
        {Bandit,
         plug: FailingPlug,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: {__MODULE__, :bandit}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

    SystemsRuntime.put_env(:salix_analytics, :clickhouse,
      base_url: "http://127.0.0.1:#{port}/",
      database: "salix_test"
    )

    log =
      capture_log(fn ->
        assert {:error, :cold_unavailable} =
                 Index.search("agt-test", "ses-test", ["PRIVATE_TERM"], 10, 11, 0, 5)
      end)

    assert log =~ "session history clickhouse request failed"
    assert log =~ "status=500"
    assert log =~ "code=159"
    assert log =~ "body_bytes="
    refute log =~ "SECRET_QUERY_TOKEN"
    refute log =~ "PRIVATE_TERM"
  end

  test "logs transport error reason when clickhouse endpoint is unreachable" do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    SystemsRuntime.put_env(:salix_analytics, :clickhouse,
      base_url: "http://127.0.0.1:#{port}/",
      database: "salix_test"
    )

    log =
      capture_log(fn ->
        assert {:error, :cold_unavailable} =
                 Index.search("agt-test", "ses-test", ["needle"], 10, 11, 0, 5)
      end)

    assert log =~ "session history clickhouse transport error"
    assert log =~ "reason="
    refute log =~ "needle"
  end

  test "stays quiet when clickhouse base_url is unconfigured" do
    SystemsRuntime.put_env(:salix_analytics, :clickhouse, database: "salix_test")

    log =
      capture_log(fn ->
        assert {:error, :cold_unavailable} =
                 Index.search("agt-test", "ses-test", ["needle"], 10, 11, 0, 5)
      end)

    refute log =~ "session history clickhouse"
  end
end
