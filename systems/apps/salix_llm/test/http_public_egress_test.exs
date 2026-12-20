defmodule SalixLlm.HttpPublicEgressTest do
  @moduledoc """
  `SalixLlm.Http` refuses a provider endpoint that is not a public
  destination (Garden security finding #21) and never follows redirects.

  The suite's test config turns the salix_llm gate off for the loopback mock
  listeners and stands a permissive destination in for the real policy; this
  suite binds both back on, and exercises the platform exemption beside.
  """

  use SystemsClock.Case, async: true

  alias SalixLlm.Http

  # A one-shot HTTP proxy: reports the request head of the first connection and
  # refuses it. Closing the returned listener reports :proxy_idle instead when
  # nothing connected.
  setup do
    SystemsRuntime.Test.put_env(:salix_llm, :llm_public_egress_only, true)
    SystemsRuntime.Test.put_env(:salix_agent, :egress_destination, SalixAgent.Egress.Destination)
    :ok
  end

  defp assert_refused!(url) do
    case Http.post(%{}, url, retry: false) do
      {:error, %ArgumentError{message: message}} ->
        assert message =~ "not a public destination", "expected #{url} to be refused, got #{message}"

      other ->
        flunk("expected #{url} to be refused, got #{inspect(other)}")
    end
  end

  test "loopback, RFC1918 and metadata IP literals are refused" do
    assert_refused!("http://127.0.0.1:9/v1/messages")
    assert_refused!("https://10.0.0.1/v1/messages")
    assert_refused!("https://192.168.0.1/v1/messages")
    assert_refused!("https://172.16.0.1/v1/messages")
    assert_refused!("https://169.254.169.254/latest/meta-data/")
  end

  test "IPv6 internal literals are refused, including mapped IPv4" do
    assert_refused!("https://[::1]/v1/messages")
    assert_refused!("https://[::ffff:127.0.0.1]/v1/messages")
    assert_refused!("https://[64:ff9b::192.168.0.1]/v1/messages")
    assert_refused!("https://[fe80::1]/v1/messages")
  end

  test "internal host names are refused, in every casing and dot form" do
    assert_refused!("https://localhost/v1/messages")
    assert_refused!("https://api.internal/v1/messages")
    assert_refused!("https://db.svc/v1/messages")
    assert_refused!("https://metadata.cluster.local/latest/meta-data/")
    assert_refused!("https://LOCALHOST./v1/messages")
  end

  test "a hostless URL is refused" do
    assert_refused!("/v1/messages")
  end

  test "a platform route may sit on the cluster's own network" do
    # The platform's own routes (ProviderConfig.public_egress_only): an
    # internal gateway is the platform's to name, and the gate stands aside.
    # The connection itself fails (nothing listens there), which is the
    # proof the request left the gate.
    assert {:error, reason} = Http.post(%{public_egress_only: false}, "http://127.0.0.1:9/v1", retry: false)
    refute is_struct(reason, ArgumentError), inspect(reason)
  end

  test "a name that only resolves inward is refused" do
    # The gate resolves: a public-looking name whose records live inside the
    # network (the static-DNS spelling of the SSRF the literals already
    # cover) is no provider endpoint either.
    SystemsRuntime.Test.put_env(:salix_agent, :resolver, ResolvesInward)

    assert_refused!("https://inward.example.test/v1/messages")
  end

  test "a deployment turns the gate off in its own configuration" do
    SystemsRuntime.Test.put_env(:salix_llm, :llm_public_egress_only, false)

    assert {:error, reason} = Http.post(%{}, "http://127.0.0.1:9/v1", retry: false)
    refute is_struct(reason, ArgumentError), inspect(reason)
  end

  defmodule ResolvesInward do
    @moduledoc "A test resolver that answers every name from loopback."

    def getaddrs(_host, _family), do: {:ok, [{127, 0, 0, 1}]}
  end

  defmodule Redirect do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn
      |> put_resp_header("location", "http://127.0.0.1:9/moved")
      |> send_resp(302, "")
    end
  end

  test "a redirect answer is returned, not followed, whatever a caller's opts say" do
    # Gate off for this one call (the redirect policy applies regardless):
    # the redirect stays the answer — had it been followed, the landing page
    # would answer 200 — and a caller's redirect: true cannot turn it off.
    SystemsRuntime.Test.put_env(:salix_llm, :llm_public_egress_only, false)

    port = start_bandit_retry!(fn p -> {Bandit, plug: Redirect, port: p} end)

    assert {:ok, %Req.Response{status: 302}} =
             Http.post(%{}, "http://127.0.0.1:#{port}/v1/messages", retry: false)

    assert {:ok, %Req.Response{status: 302}} =
             Http.post(%{}, "http://127.0.0.1:#{port}/v1/messages", retry: false, redirect: true)
  end

  # Bind Bandit on a random port, retrying on collisions across suites.
  defp start_bandit_retry!(spec_fun) do
    Enum.find_value(1..10, fn _ ->
      p = 40000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 20000)

      case ExUnit.Callbacks.start_supervised(spec_fun.(p), id: {:bandit_retry, p}) do
        {:ok, _pid} -> p
        {:error, _} -> nil
      end
    end) || raise "could not bind a test port after 10 attempts"
  end
end
