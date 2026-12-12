defmodule Comma.AuthChallengeStore.RedisTest do
  use SystemsClock.Case, async: false

  alias Comma.AuthChallengeStore.Redis
  alias Comma.Auth.GoogleLoginAttempts

  @redis_url System.get_env("COMMA_TEST_REDIS_URL", "redis://127.0.0.1:6379/0")

  setup do
    previous_auth = SystemsRuntime.get_env(:comma_core, :auth)
    prefix = "comma:test:auth:#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}"

    SystemsRuntime.put_env(
      :comma_core,
      :auth,
      Keyword.merge(previous_auth || [], redis_url: @redis_url, redis_key_prefix: prefix)
    )

    start_supervised!({Redix, {@redis_url, [name: Redis.connection_name(), sync_connect: true]}})

    {:ok, connection} = Redix.start_link(@redis_url)
    assert {:ok, "PONG"} = Redix.command(connection, ["PING"])

    on_exit(fn ->
      {:ok, cleanup_connection} = Redix.start_link(@redis_url)
      delete_test_keys(cleanup_connection, prefix)
      GenServer.stop(cleanup_connection)
      restore_env(:comma_core, :auth, previous_auth)
    end)

    %{connection: connection, prefix: prefix}
  end

  test "the auth Redis owner uses its configured URL despite conflicting Redis environment", %{
    connection: connection,
    prefix: prefix
  } do
    previous = for name <- ["REDIS_URL", "COMMA_REDIS_URL"], do: {name, System.get_env(name)}

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    System.put_env("REDIS_URL", "redis://127.0.0.1:1/0")
    System.put_env("COMMA_REDIS_URL", "redis://127.0.0.1:2/0")
    stop_supervised!(Redix)
    start_supervised!({Redis, []})
    assert {:ok, "PONG"} = Redix.command(Redis.connection_name(), ["PING"])
    assert :ok = Redis.reserve(challenge("json-owner", "json-email"), 60, request_opts())
    assert {:ok, saved} = Redix.command(connection, ["GET", "#{prefix}:challenge:json-owner"])
    assert Jason.decode!(saved)["id"] == "json-owner"
  end

  test "request reservation atomically enforces email cooldown and fixed windows" do
    cooldown_opts = request_opts(resend_cooldown_seconds: 30)

    assert :ok = Redis.reserve(challenge("cooldown-1", "email-a"), 60, cooldown_opts)

    assert {:error, :rate_limited, retry_after} =
             Redis.reserve(challenge("cooldown-2", "email-a"), 60, cooldown_opts)

    assert retry_after in 1..30

    email_opts = request_opts(email_request_limit: 2)
    assert :ok = Redis.reserve(challenge("email-1", "email-b"), 60, email_opts)
    assert :ok = Redis.reserve(challenge("email-2", "email-b"), 60, email_opts)

    assert {:error, :rate_limited, retry_after} =
             Redis.reserve(challenge("email-3", "email-b"), 60, email_opts)

    assert retry_after in 1..60

    ip_opts = request_opts(ip_request_limit: 2, ip_fingerprint: "shared-ip")
    assert :ok = Redis.reserve(challenge("ip-1", "email-c"), 60, ip_opts)
    assert :ok = Redis.reserve(challenge("ip-2", "email-d"), 60, ip_opts)

    assert {:error, :rate_limited, retry_after} =
             Redis.reserve(challenge("ip-3", "email-e"), 60, ip_opts)

    assert retry_after in 1..60
  end

  test "Google attempt peer limits are atomic and Redis stores only the HMAC fingerprint", %{
    connection: connection,
    prefix: prefix
  } do
    raw_ip = "203.0.113.88"
    rate_limit_secret = "redis-google-attempt-rate-limit-secret"
    current_auth = SystemsRuntime.fetch_env!(:comma_core, :auth)

    SystemsRuntime.put_env(
      :comma_core,
      :auth,
      current_auth
      |> Keyword.put(:challenge_store, Redis)
      |> Keyword.put(:rate_limit_secret, rate_limit_secret)
      |> Keyword.put(:ip_request_limit, 5)
      |> Keyword.put(:ip_request_window_seconds, 60)
    )

    tasks =
      Enum.map(1..16, fn _index ->
        SystemsRuntime.Task.async(fn ->
          GoogleLoginAttempts.create("web", %{"remote_ip" => raw_ip})
        end)
      end)

    results = SystemsRuntime.Task.await_many(tasks, :infinity)

    assert Enum.count(results, &match?({:ok, %{"attempt_id" => "gla_" <> _}}, &1)) == 5

    assert Enum.count(results, &match?({:error, :rate_limited, _retry_after}, &1)) ==
             11

    expected_fingerprint =
      :crypto.mac(:hmac, :sha256, rate_limit_secret, "google_attempt_peer:" <> raw_ip)
      |> Base.url_encode64(padding: false)

    keys = scan_keys(connection, prefix)

    stored_values =
      Enum.map(keys, fn key ->
        assert {:ok, value} = Redix.command(connection, ["GET", key])
        value || ""
      end)

    stored = Enum.join(keys ++ stored_values, "\n")

    refute stored =~ raw_ip
    assert stored =~ expected_fingerprint
    assert Enum.count(keys, &String.contains?(&1, ":google_attempt:peer:")) == 1
    assert Enum.count(keys, &String.contains?(&1, ":challenge:gla_")) == 5
  end

  test "verification failures cannot be bypassed with a second challenge" do
    assert :ok = Redis.reserve(challenge("verify-1", "same-email"), 60, request_opts())
    assert :ok = Redis.reserve(challenge("verify-2", "same-email"), 60, request_opts())

    opts = verification_opts(verification_failure_limit: 2)

    assert {:error, :invalid_code} = Redis.verify("verify-1", "wrong", 5, opts)

    assert {:error, :rate_limited, retry_after} =
             Redis.verify("verify-2", "wrong", 5, opts)

    assert retry_after in 1..60
    assert {:error, :rate_limited, _retry_after} = Redis.verify("verify-2", "correct", 5, opts)

    assert :ok = Redis.reserve(challenge("attempts", "another-email"), 60, request_opts())
    assert {:error, :invalid_code} = Redis.verify("attempts", "wrong", 2, verification_opts())

    assert {:error, :too_many_attempts} =
             Redis.verify("attempts", "still-wrong", 2, verification_opts())

    assert {:error, :not_found} =
             Redis.verify("attempts", "correct", 2, verification_opts())
  end

  test "concurrent verification consumes a challenge exactly once" do
    assert :ok = Redis.reserve(challenge("concurrent", "email-f"), 60, request_opts())

    tasks =
      Enum.map(1..16, fn _index ->
        SystemsRuntime.Task.async(fn ->
          Redis.verify("concurrent", "correct", 5, verification_opts())
        end)
      end)

    results = SystemsRuntime.Task.await_many(tasks, :infinity)

    assert Enum.count(results, &match?({:ok, %{"id" => "concurrent"}}, &1)) == 1
    assert Enum.count(results, &match?({:error, :not_found}, &1)) == 15
  end

  test "expired challenges cannot be verified or restored" do
    assert :ok = Redis.reserve(challenge("expires", "email-expiry"), 1, request_opts())

    SystemsRuntime.Proc.sleep(1_100)

    assert {:error, :not_found} =
             Redis.verify("expires", "correct", 5, verification_opts())

    assert {:error, :not_found} =
             Redis.verify("expires", "correct", 5, verification_opts())
  end

  test "missing supervised connection fails closed without opening a temporary connection" do
    assert :ok = stop_supervised(Redix)
    assert SystemsRuntime.Proc.whereis(Redis.connection_name()) == nil

    assert {:error, :redis_unavailable} =
             Redis.reserve_attempt(
               challenge("offline-attempt", "unused"),
               60,
               %{
                 ip_fingerprint: "offline-peer",
                 ip_request_limit: 5,
                 ip_request_window_seconds: 60
               }
             )

    assert SystemsRuntime.Proc.whereis(Redis.connection_name()) == nil
  end

  test "Redis challenge keys contain no raw email or IP", %{
    connection: connection,
    prefix: prefix
  } do
    raw_email = "peng+comma@gmail.com"
    raw_ip = "203.0.113.42"

    opts = request_opts(ip_fingerprint: "hmac-ip-fingerprint")

    assert :ok =
             Redis.reserve(
               challenge("redaction", "hmac-email-fingerprint", raw_email),
               60,
               opts
             )

    keys = scan_keys(connection, prefix)
    joined_keys = Enum.join(keys, "\n")

    refute joined_keys =~ raw_email
    refute joined_keys =~ raw_ip
    assert joined_keys =~ "hmac-email-fingerprint"
    assert joined_keys =~ "hmac-ip-fingerprint"
  end

  defp challenge(id, email_fingerprint, email \\ "person@example.com") do
    %{
      "id" => id,
      "purpose" => "email_login",
      "email" => email,
      "email_fingerprint" => email_fingerprint,
      "code_hash" => "correct",
      "attempts" => 0
    }
  end

  defp request_opts(overrides \\ []) do
    Map.merge(
      %{
        ip_fingerprint: "ip-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        resend_cooldown_seconds: 0,
        email_request_limit: 100,
        email_request_window_seconds: 60,
        ip_request_limit: 100,
        ip_request_window_seconds: 60
      },
      Map.new(overrides)
    )
  end

  defp verification_opts(overrides \\ []) do
    Map.merge(
      %{verification_failure_limit: 100, verification_failure_window_seconds: 60},
      Map.new(overrides)
    )
  end

  defp scan_keys(connection, prefix, cursor \\ "0", acc \\ []) do
    {:ok, [next_cursor, keys]} =
      Redix.command(connection, ["SCAN", cursor, "MATCH", "#{prefix}:*", "COUNT", "100"])

    acc = keys ++ acc
    if next_cursor == "0", do: acc, else: scan_keys(connection, prefix, next_cursor, acc)
  end

  defp delete_test_keys(connection, prefix) do
    case scan_keys(connection, prefix) do
      [] -> :ok
      keys -> Redix.command(connection, ["UNLINK" | keys])
    end
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
