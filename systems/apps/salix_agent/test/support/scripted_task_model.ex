defmodule SalixAgent.ScriptedTaskModel do
  @moduledoc """
  A Chat Completions provider on this machine that answers as a model which
  does a fixed list of file writes, for tests of the path between a worker and
  its provider that need no real model.

  Each answer to a request that offers tools is one tool call: the next
  `fs.write_file` of the list (through the worker's `call` tool), by how many
  the request already carries, and after the last an `end_turn` that reports
  the work done. A request that offers no tools gets a short text.

  A write that the runtime reports as failed after a restart does not count:
  the model asks for it again, as a model that reads the report does.
  """
  @behaviour Plug

  import Plug.Conn

  @usage %{"prompt_tokens" => 100, "completion_tokens" => 10, "total_tokens" => 110}

  @doc """
  Starts the provider under the test's supervisor. `writes` is a list of
  `{path, content}`.

  Options:

    * `:before_write` - a function of the path, run before each answer that
      asks for a write. The worker gets the answer after the function returns.
  """
  def start!(writes, opts \\ []) do
    before_write = Keyword.get(opts, :before_write, fn _path -> :ok end)

    server =
      ExUnit.Callbacks.start_supervised!(
        Supervisor.child_spec(
          {Bandit,
           plug: {__MODULE__, {writes, before_write}},
           port: 0,
           ip: :loopback,
           startup_log: false,
           thousand_island_options: [num_acceptors: 2]},
          id: {__MODULE__, make_ref()}
        )
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}"}
  end

  @impl Plug
  def init(script), do: script

  @impl Plug
  def call(conn, {writes, before_write}) do
    {:ok, body, conn} = read_body(conn, length: 20_000_000)
    request = Jason.decode!(body)
    answer = answer(request, writes)

    with {:tool, _id, "call", %{"params" => %{"path" => path}}} <- answer,
         do: before_write.(path)

    if request["stream"], do: stream(conn, answer), else: whole(conn, answer)
  end

  defp answer(%{"tools" => [_ | _], "messages" => messages}, writes) do
    failed = failed_calls(messages)

    written =
      for %{"tool_calls" => calls} <- messages,
          %{"id" => id, "function" => %{"name" => "call"}} <- calls,
          id not in failed,
          do: :written

    id = "scripted_#{length(messages)}"

    case Enum.at(writes, length(written)) do
      {path, content} ->
        params = %{"path" => path, "content" => content}
        {:tool, id, "call", %{"tool" => "fs.write_file", "params" => params}}

      nil ->
        {:tool, id, "end_turn", %{"outcome" => "done", "no_reply" => true}}
    end
  end

  defp answer(_request, _writes), do: {:text, "ok"}

  # The calls a runtime message lists as failed after a restart.
  defp failed_calls(messages) do
    for %{"role" => "tool", "content" => content} <- messages,
        is_binary(content),
        {:ok, %{"failed_tool_calls" => calls}} <- [Jason.decode(content)],
        %{"tool_call_id" => id} <- calls,
        do: id
  end

  defp stream(conn, answer) do
    events =
      [
        %{"choices" => [%{"index" => 0, "delta" => %{"role" => "assistant", "content" => ""}}]},
        %{"choices" => [%{"index" => 0, "delta" => delta(answer)}]},
        %{
          "choices" => [%{"index" => 0, "delta" => %{}, "finish_reason" => finish(answer)}],
          "usage" => @usage
        }
      ]

    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    conn =
      Enum.reduce(events, conn, fn event, conn ->
        {:ok, conn} = chunk(conn, "data: " <> Jason.encode!(event) <> "\n\n")
        conn
      end)

    {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
    conn
  end

  defp whole(conn, answer) do
    message = Map.merge(%{"role" => "assistant", "content" => nil}, delta(answer))

    body = %{
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => finish(answer)}],
      "usage" => @usage
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  defp delta({:text, text}), do: %{"content" => text}

  defp delta({:tool, id, name, arguments}) do
    function = %{"name" => name, "arguments" => Jason.encode!(arguments)}
    %{"tool_calls" => [%{"index" => 0, "id" => id, "type" => "function", "function" => function}]}
  end

  defp finish({:text, _text}), do: "stop"
  defp finish({:tool, _id, _name, _arguments}), do: "tool_calls"
end
