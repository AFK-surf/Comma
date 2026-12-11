defmodule Comma.Analytics.ExportTest do
  use Comma.DataCase, async: false
  alias Comma.Analytics.{Export, ProfileSweep, Worker}

  alias Comma.AnalyticsTestSupport.Collector

  setup do
    previous = SystemsRuntime.get_env(:comma_core, :analytics)
    status = start_supervised!({Agent, fn -> 200 end})

    server =
      start_supervised!(
        {Bandit,
         plug: {Collector, owner: SystemsRuntime.Proc.self(), status: status},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    SystemsRuntime.put_env(:comma_core, :analytics,
      api_key: "phc_test",
      host: "http://127.0.0.1:#{port}",
      environment: "test"
    )

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:comma_core, :analytics, previous),
        else: SystemsRuntime.delete_env(:comma_core, :analytics)
    end)

    %{status: status}
  end

  test "profiles join the client identity and export canonical email without profile content" do
    worker = start_supervised!({Worker, flush_ms: 60_000})

    {:ok, user} =
      Comma.Accounts.create_user(%{"email" => "  Alice@Example.COM ", "name" => "Private name"})

    SystemsRuntime.Proc.send(worker, :flush)
    :sys.get_state(worker)
    assert_received {:posthog, "/batch/", %{"api_key" => "phc_test", "batch" => events}}
    profile = Enum.find(events, &(&1["event"] == "$identify"))
    assert profile["distinct_id"] == user["id"]
    assert profile["properties"]["$set"]["email"] == "alice@example.com"
    refute Jason.encode!(events) =~ "Private name"
    registration = Enum.find(events, &(&1["event"] == "comma_user_registered"))

    assert registration["timestamp"] ==
             DateTime.to_iso8601(Repo.get!(Comma.Accounts.User, user["id"]).created_at)

    refute Map.has_key?(registration["properties"], "email")

    assert {:ok, nil} = Export.page()
    assert_received {:posthog, _, %{"batch" => repeated}}
    assert [refreshed] = repeated
    assert refreshed["properties"] == profile["properties"]
    assert refreshed["uuid"] != profile["uuid"]
    assert :ok = Export.entries([%{user_id: user["id"], event: :profile}])
    assert_received {:posthog, _, %{"batch" => [identified]}}
    assert identified["properties"] == profile["properties"]
  end

  test "excluded and missing users cannot reappear through queued observations" do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "excluded@example.com"})

    guest =
      Repo.insert!(%Comma.Accounts.User{
        id: Comma.Accounts.User.new_id(),
        kind: "guest",
        email: "g-abc123@guest.comma.invalid"
      })

    config = Comma.Analytics.config() |> Keyword.put(:excluded_user_ids, [user["id"]])
    SystemsRuntime.put_env(:comma_core, :analytics, config)
    assert {:ok, nil} = Export.page()

    assert :ok =
             Export.entries([
               %{user_id: user["id"], event: :profile},
               %{user_id: "usr_missing", event: :profile},
               %{user_id: guest.id, event: :profile}
             ])

    refute_received {:posthog, _, _}
  end

  test "the worker retries unchanged events then stops after three failures", %{status: status} do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "retry@example.com"})
    worker = start_supervised!({Worker, flush_ms: 60_000})
    Agent.update(status, fn _ -> 503 end)

    assert :ok =
             Comma.Analytics.capture(user["id"], "comma_user_message_committed", "msg-1", %{
               "workspace_id" => "wsp-1",
               "content" => "private prompt",
               "email" => "private@example.com"
             })

    requests =
      for attempt <- 1..3 do
        SystemsRuntime.Proc.send(worker, :flush)
        :sys.get_state(worker)
        assert_received {:posthog, _, %{"batch" => [event]}}

        if attempt == 1 do
          Comma.Analytics.capture(user["id"], "comma_task_review_accepted", "review-next", %{})
        end

        event
      end

    assert length(Enum.uniq(requests)) == 1
    refute Jason.encode!(requests) =~ "private"

    for _ <- 1..3 do
      SystemsRuntime.Proc.send(worker, :flush)
      :sys.get_state(worker)
      assert_received {:posthog, _, %{"batch" => [%{"event" => "comma_task_review_accepted"}]}}
    end

    SystemsRuntime.Proc.send(worker, :flush)
    :sys.get_state(worker)
    refute_received {:posthog, _, _}
  end

  test "DNT suppresses task observations and ordinary task observations still enqueue" do
    start_supervised!({Worker, flush_ms: 60_000})
    Process.put(:comma_analytics_suppressed, true)
    Comma.Analytics.task_created("group", "conversation", SystemsClock.system_time(:millisecond))
    assert :ets.info(Worker, :size) == 2
    Process.delete(:comma_analytics_suppressed)
    Comma.Analytics.task_created("group", "conversation", SystemsClock.system_time(:millisecond))
    assert :ets.info(Worker, :size) == 3
  end

  test "ProfileSweep skips deleted users while one-shot identify follows person_deletion_configured?" do
    {:ok, active} = Comma.Accounts.create_user(%{"email" => "active-sweep@example.com"})
    {:ok, deleted} = Comma.Accounts.create_user(%{"email" => "deleted-sweep@example.com"})

    Repo.get!(Comma.Accounts.User, deleted["id"])
    |> Ecto.Changeset.change(
      status: "deleted",
      email: "d-0123456789abcdef01234567@deleted.comma.invalid"
    )
    |> Repo.update!()

    # Sweep page never re-creates or refreshes deleted users.
    assert {:ok, nil} = Export.page()
    assert_received {:posthog, "/batch/", %{"batch" => swept}}
    swept_ids = Enum.map(swept, & &1["distinct_id"])
    assert active["id"] in swept_ids
    refute deleted["id"] in swept_ids

    # Without personal_api_key, one-shot :profile still overwrites the PostHog
    # person with the placeholder email.
    refute Comma.Analytics.person_deletion_configured?()
    assert :ok = Export.entries([%{user_id: deleted["id"], event: :profile}])
    assert_received {:posthog, "/batch/", %{"batch" => [anon]}}
    assert anon["distinct_id"] == deleted["id"]

    assert anon["properties"]["$set"]["email"] ==
             "d-0123456789abcdef01234567@deleted.comma.invalid"

    # Once personal_api_key + project_id are configured, deleted users are
    # never re-identified so Delete Person cannot be raced or resurrected.
    config =
      Comma.Analytics.config()
      |> Keyword.merge(personal_api_key: "phx_test_personal", project_id: "42")

    SystemsRuntime.put_env(:comma_core, :analytics, config)
    assert Comma.Analytics.person_deletion_configured?()

    assert :ok = Export.entries([%{user_id: deleted["id"], event: :profile}])
    refute_received {:posthog, "/batch/", _}
  end

  test "delete_person lists and deletes matching PostHog persons across pages and handles errors" do
    parent = SystemsRuntime.Proc.self()
    mode = start_supervised!({Agent, fn -> :ok end}, id: :posthog_delete_mode)

    plug = fn conn, _opts ->
      conn = Plug.Conn.fetch_query_params(conn)
      auth = Plug.Conn.get_req_header(conn, "authorization")

      SystemsRuntime.Proc.send(
        parent,
        {:posthog_admin, conn.method, conn.request_path, conn.query_string, auth}
      )

      case {Agent.get(mode, & &1), conn.method, conn.request_path, conn.query_params} do
        {:ok, "GET", "/api/projects/42/persons/", %{"distinct_id" => "usr_del_1"}} ->
          port = conn.port

          body =
            Jason.encode!(%{
              "results" => [%{"id" => 101}],
              "next" => "http://127.0.0.1:#{port}/api/projects/42/persons/?cursor=p2"
            })

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, body)

        {:ok, "GET", "/api/projects/42/persons/", %{"cursor" => "p2"}} ->
          body = Jason.encode!(%{"results" => [%{"id" => 102}], "next" => nil})

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, body)

        {:ok, "DELETE", "/api/projects/42/persons/101/", %{"delete_events" => "true"}} ->
          Plug.Conn.send_resp(conn, 202, "")

        {:ok, "DELETE", "/api/projects/42/persons/102/", %{"delete_events" => "true"}} ->
          # 404 is treated as idempotent success.
          Plug.Conn.send_resp(conn, 404, "")

        {:bad_next, "GET", "/api/projects/42/persons/", _} ->
          body =
            Jason.encode!(%{
              "results" => [],
              "next" => "https://evil.example.invalid/api/projects/42/persons/?cursor=leak"
            })

          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, body)

        {:unavailable, "GET", _, _} ->
          Plug.Conn.send_resp(conn, 503, "busy")

        {:list_not_found, "GET", _, _} ->
          Plug.Conn.send_resp(conn, 404, "not found")

        _ ->
          Plug.Conn.send_resp(conn, 500, "unexpected")
      end
    end

    server =
      start_supervised!(
        {Bandit,
         plug: plug, port: 0, startup_log: false, thousand_island_options: [num_acceptors: 2]},
        id: :posthog_delete_person_mock
      )

    {:ok, {_addr, port}} = ThousandIsland.listener_info(server)

    SystemsRuntime.put_env(:comma_core, :analytics,
      api_key: "phc_test",
      host: "https://ingest-unused.example.invalid",
      api_host: "http://127.0.0.1:#{port}",
      environment: "test",
      personal_api_key: "phx_secret_key",
      project_id: "42"
    )

    assert :ok = Comma.Analytics.delete_person("usr_del_1")

    assert_received {:posthog_admin, "GET", "/api/projects/42/persons/", "distinct_id=usr_del_1",
                     ["Bearer phx_secret_key"]}

    assert_received {:posthog_admin, "DELETE", "/api/projects/42/persons/101/",
                     "delete_events=true", ["Bearer phx_secret_key"]}

    assert_received {:posthog_admin, "GET", "/api/projects/42/persons/", "cursor=p2",
                     ["Bearer phx_secret_key"]}

    assert_received {:posthog_admin, "DELETE", "/api/projects/42/persons/102/",
                     "delete_events=true", ["Bearer phx_secret_key"]}

    Agent.update(mode, fn _ -> :bad_next end)
    assert {:error, :posthog_invalid_next_url} = Comma.Analytics.delete_person("usr_del_1")

    Agent.update(mode, fn _ -> :list_not_found end)
    assert {:error, {:posthog_rejected, 404}} = Comma.Analytics.delete_person("usr_del_1")

    Agent.update(mode, fn _ -> :unavailable end)
    assert {:error, :posthog_unavailable} = Comma.Analytics.delete_person("usr_del_1")
  end
end
