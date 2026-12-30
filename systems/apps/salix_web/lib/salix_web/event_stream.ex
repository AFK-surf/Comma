defmodule SalixWeb.EventStream do
  @moduledoc """
  Admission and shutdown for reconnectable event streams belonging to one HTTP application.
  """

  import Plug.Conn

  alias SystemsRuntime.Registry

  @drain_budget_ms 250
  @drain_poll_ms 10

  def registry_child(name) do
    {SystemsRuntime.Registry, keys: :duplicate, name: name, meta: [draining: false]}
  end

  @doc "What `drain/2` sends to each registered process."
  def drain_message, do: {__MODULE__, :draining}

  @doc """
  Refuses new streams, tells the open ones to end, and waits for them up to
  `budget_ms`.
  """
  def drain(registry, budget_ms \\ @drain_budget_ms) do
    :ok = Registry.put_meta(registry, :draining, true)

    deadline = SystemsClock.monotonic_time(:millisecond) + budget_ms

    Registry.dispatch(registry, :streams, fn streams ->
      Enum.each(streams, fn {pid, _} -> SystemsRuntime.Proc.send(pid, drain_message()) end)
    end)

    await_empty(registry, deadline)
  end

  defp await_empty(registry, deadline) do
    remaining = deadline - SystemsClock.monotonic_time(:millisecond)

    if remaining > 0 and Registry.count(registry) > 0 do
      SystemsClock.sleep(min(remaining, @drain_poll_ms))
      await_empty(registry, deadline)
    else
      :ok
    end
  end

  def open(conn, registry, stream) do
    case Registry.meta(registry, :draining) do
      {:ok, false} -> open_registered(conn, registry, stream)
      {:ok, true} -> unavailable(conn)
    end
  end

  defp open_registered(conn, registry, stream) do
    {:ok, _} = Registry.register(registry, :streams, nil)

    try do
      # Register before checking again so a racing drain either finds us
      # during dispatch or leaves the draining flag for us to observe.
      case Registry.meta(registry, :draining) do
        {:ok, false} ->
          conn
          |> put_resp_header("x-accel-buffering", "no")
          |> put_resp_content_type("text/event-stream")
          |> send_chunked(200)
          |> stream.()

        {:ok, true} ->
          unavailable(conn)
      end
    after
      # Bandit commits the final chunk after Plug returns. Its HTTP/2 stream
      # process exits after that commit, so keep the registration until exit.
      # HTTP/1 runs in the reusable connection process and releases it here.
      if get_http_protocol(conn) != :"HTTP/2", do: Registry.unregister(registry, :streams)
    end
  end

  defp unavailable(conn) do
    conn =
      if get_http_protocol(conn) == :"HTTP/2",
        do: delete_resp_header(conn, "connection"),
        else: put_resp_header(conn, "connection", "close")

    conn
    |> put_resp_header("retry-after", "1")
    |> send_resp(503, "")
  end

  def forward_shutdown(conn, exit_message) do
    # A Plug running in Bandit's HTTP/1 connection process must let the
    # GenServer observe its supervisor's original exit after returning.
    SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), exit_message)
    conn
  end
end
