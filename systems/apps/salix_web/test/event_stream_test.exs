defmodule SalixWeb.EventStreamTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixWeb.EventStream"]

  import Plug.Conn
  import Plug.Test, only: [conn: 2]

  alias SalixWeb.EventStream
  alias SystemsRuntime.Registry

  test "a request during drain receives 503 before any event stream opens" do
    start_supervised!(EventStream.registry_child(__MODULE__))
    :ok = EventStream.drain(__MODULE__)

    conn =
      EventStream.open(conn(:get, "/events"), __MODULE__, fn _conn ->
        flunk("event stream opened during drain")
      end)

    assert conn.status == 503
    assert ["1"] = get_resp_header(conn, "retry-after")
    assert ["close"] = get_resp_header(conn, "connection")
    assert [] = get_resp_header(conn, "content-type")
  end

  test "drain gives up waiting for a stream that cannot finish" do
    start_supervised!(EventStream.registry_child(__MODULE__))
    {:ok, _} = Registry.register(__MODULE__, :streams, nil)

    started = SystemsClock.monotonic_time(:millisecond)
    assert :ok = EventStream.drain(__MODULE__)

    assert_received {EventStream, :draining}
    assert SystemsClock.monotonic_time(:millisecond) - started == 250
    assert Registry.count(__MODULE__) == 1
  end
end
