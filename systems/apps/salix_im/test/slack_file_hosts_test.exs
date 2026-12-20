defmodule SalixIM.SlackFileHostsTest do
  # The workspace's bot token rides a Slack file download, so the download
  # reaches only Slack's own https hosts — or the configured files base with
  # the scheme it was given (a test's local listener) — and nothing else, not
  # a plaintext Slack host, not a subdomain look-alike, not the bare dotted
  # suffix, and no redirect is followed: a caller's opts cannot turn either
  # off.
  use ExUnit.Case, async: true

  alias SalixIM.Provider.Slack.API
  alias SalixIM.TestSupport.BanditServer

  @token "xoxb-test-token"

  # A local function cannot ride a module attribute: attributes are inlined
  # when the test is defined, and only remote functions escape.
  defp into_fn(_chunk, acc), do: {:cont, acc}

  defmodule Redirect do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      case conn.request_path do
        "/redirect" -> conn |> put_resp_header("location", "/landed") |> send_resp(302, "redirecting")
        _ -> send_resp(conn, 200, "landed")
      end
    end
  end

  test "a file URL outside Slack's own hosts is refused before any request" do
    for url <- [
          # A plaintext request to a Slack host: the token never rides http.
          "http://files.slack.com/files-pri/x",
          # A host Slack never named.
          "https://attacker.example/files-pri/x",
          # The bare dotted suffix is no host of anyone's.
          "https://.slack.com/files-pri/x",
          # Userinfo breaks the plain-host shape.
          "https://user@files.slack.com/files-pri/x",
          # The Web API hosts are not file hosts: a fetch that reaches one
          # with the bot token would be an authenticated API call.
          "https://api.slack.com/files-pri/x",
          "https://slack.com/files-pri/x",
          "https://hooks.slack.com/files-pri/x"
        ] do
      assert {:error, :slack_file_url_not_allowed} = API.stream_file(@token, url, &into_fn/2),
             url
    end
  end

  test "the configured files base keeps its scheme and host" do
    # The test configuration names a local listener (systems/config/test.exs):
    # the host check passes and the connection itself fails, not the policy.
    assert {:error, reason} = API.stream_file(@token, "http://127.0.0.1:1/files-pri/x", &into_fn/2)
    refute reason == :slack_file_url_not_allowed
  end

  test "an external file carries no downloadable URL" do
    # An external file's URL is another service's, not ours to fetch with
    # the workspace token.
    alias SalixIM.SlackFiles

    assert SlackFiles.download_url(%{
             "is_external" => true,
             "url_private" => "https://elsewhere.example/f",
             "url_private_download" => "https://elsewhere.example/f?download=1"
           }) == ""

    assert SlackFiles.download_url(%{
             "is_external" => false,
             "url_private" => "https://files.slack.com/f",
             "url_private_download" => "https://files.slack.com/f?download=1"
           }) == "https://files.slack.com/f?download=1"
  end

  defmodule LyingSize do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_header("content-length", "8")
      |> send_chunked(200)
      |> chunk(:binary.copy("0123456789abcdef", 32))
      |> case do
        {:ok, conn} -> conn
      end
    end
  end

  test "the streamed bytes are capped cumulatively, whatever the headers said" do
    # A body that lies about its size still stops at the staging ceiling:
    # the counter follows the chunks that arrive, not the declared length.
    alias SalixIM.SlackFiles

    SystemsRuntime.Test.put_env(:salix_im, :slack_file_max_bytes, 64)
    base = BanditServer.serve_plug!(LyingSize)

    assert {:error, "slack file exceeds the staging ceiling"} =
             SlackFiles.stream_to_blob("agent-slack-files-test", @token, base <> "/big")
  end

  test "no redirect is followed, whatever a caller's opts say" do
    base = BanditServer.serve_plug!(Redirect)

    # The redirect stays the answer: had it been followed, the landing page
    # would answer 200 "landed". The caller's redirect: true cannot turn the
    # refusal off.
    assert {:ok, %Req.Response{status: 302}} =
             API.stream_file(@token, base <> "/redirect", &into_fn/2, redirect: true)

    assert {:ok, %Req.Response{status: 302}} = API.stream_file(@token, base <> "/redirect", &into_fn/2)
  end
end
