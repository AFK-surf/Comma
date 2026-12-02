defmodule CommaWeb.CmftTransportTest do
  use ExUnit.Case, async: true

  alias CommaWeb.CmftTransport

  # A workspace's station calls the MCP endpoint only on the origin of its
  # `comma <server> <token>` line, which may be a WebSocket URL with a path.
  test "the MCP origin of a connector server URL is its HTTP scheme, host and port" do
    assert CmftTransport.http_origin("wss://example.com:8443/v1/connect") <>
             "/v1/comma/stations/mcp" == "https://example.com:8443/v1/comma/stations/mcp"

    assert CmftTransport.http_origin("ws://127.0.0.1:4000/v1/connect") == "http://127.0.0.1:4000"
    assert CmftTransport.http_origin("wss://api.comma.test/") == "https://api.comma.test"
    assert CmftTransport.http_origin("https://api.comma.test:443") == "https://api.comma.test"
  end
end
