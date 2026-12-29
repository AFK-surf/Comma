defmodule SalixMedia.MockMedia do
  @moduledoc """
  A tiny Plug impersonating the media provider API for tests. The canned
  response is held in an Agent keyed by request path so a test can set the
  body before calling a client; the last decoded request is recorded for
  request-shape assertions (mirrors `SalixLlm.MockAnthropic`).
  """
  import Plug.Conn

  use Agent

  def start_link(_ \\ []),
    do:
      Agent.start_link(
        fn ->
          %{
            responses: %{},
            last_request: nil,
            last_raw_body: nil,
            last_content_type: nil,
            last_path: nil
          }
        end,
        name: __MODULE__
      )

  @doc "Set the canned JSON response for a given request path."
  def set(path, resp, status \\ 200),
    do: Agent.update(__MODULE__, fn s -> put_in(s, [:responses, path], {status, resp}) end)

  def last_request, do: Agent.get(__MODULE__, & &1.last_request)
  def last_raw_body, do: Agent.get(__MODULE__, & &1.last_raw_body)
  def last_content_type, do: Agent.get(__MODULE__, & &1.last_content_type)
  def last_path, do: Agent.get(__MODULE__, & &1.last_path)

  def init(opts), do: opts

  def call(conn, _opts) do
    {:ok, raw, conn} = read_body(conn)
    content_type = conn |> get_req_header("content-type") |> List.first() || ""

    req =
      if raw == "" or String.contains?(String.downcase(content_type), "multipart/form-data") do
        nil
      else
        Jason.decode!(raw)
      end

    path = conn.request_path

    Agent.update(__MODULE__, fn s ->
      %{
        s
        | last_request: req,
          last_raw_body: raw,
          last_content_type: content_type,
          last_path: path
      }
    end)

    {status, resp} = Agent.get(__MODULE__, fn s -> Map.get(s.responses, path, {200, %{}}) end)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(resp))
  end
end
