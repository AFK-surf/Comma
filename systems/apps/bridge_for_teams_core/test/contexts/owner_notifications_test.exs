defmodule BridgeForTeams.OwnerNotificationsTest do
  @moduledoc """
  Owner notifications: a Salix alert for a swarm becomes one email a day per
  subject, sent from a fixed template to the swarm's current owners through
  the teams Postmark server (a Bandit stand-in for Postmark).
  """
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Accounts, Memberships, Orgs, OwnerNotifications, Projects}
  alias BridgeForTeams.OwnerNotifications.Worker
  alias BridgeForTeams.Schema.OwnerNotification

  defmodule MockPostmark do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def start_link(_),
      do: Agent.start_link(fn -> %{requests: [], on_send: fn -> :ok end} end, name: __MODULE__)

    def child_spec(_), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}}
    def requests, do: __MODULE__ |> Agent.get(& &1.requests) |> Enum.reverse()
    @doc "Runs `fun` while each email is being sent."
    def on_send(fun), do: Agent.update(__MODULE__, &%{&1 | on_send: fun})

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%{method: "POST", request_path: "/email"} = conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      token = conn |> get_req_header("x-postmark-server-token") |> List.first()
      request = %{body: Jason.decode!(raw), token: token}
      Agent.update(__MODULE__, &%{&1 | requests: [request | &1.requests]})
      Agent.get(__MODULE__, & &1.on_send).()

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"ErrorCode" => 0, "MessageID" => "m-1"}))
    end
  end

  @env [
    {:salix_store, :postmark_base_url},
    {:bridge_for_teams_core, :teams_postmark_server_token},
    {:bridge_for_teams_core, :teams_from_email},
    {:bridge_for_teams_web, :public_base_url}
  ]

  setup do
    start_supervised!(MockPostmark)

    port = SalixIM.TestSupport.BanditServer.start_plug!(MockPostmark)

    saved = Enum.map(@env, fn {app, key} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    on_exit(fn ->
      Enum.each(Enum.reverse(saved), fn
        {app, key, nil} -> SystemsRuntime.delete_env(app, key)
        {app, key, value} -> SystemsRuntime.put_env(app, key, value)
      end)
    end)

    SystemsRuntime.put_env(:salix_store, :postmark_base_url, "http://127.0.0.1:#{port}")
    SystemsRuntime.put_env(:bridge_for_teams_core, :teams_postmark_server_token, "teams-token")
    SystemsRuntime.put_env(:bridge_for_teams_core, :teams_from_email, "teams@comma.test")
    SystemsRuntime.put_env(:bridge_for_teams_web, :public_base_url, "https://teams.comma.test")

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme"})
    {:ok, admin} = Accounts.create_user(%{email: "admin@acme.test"})
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    {:ok, member} = Accounts.create_user(%{email: "member@acme.test"})
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    {:ok, creator} = Accounts.create_user(%{email: "creator@acme.test"})

    {:ok, project} =
      Projects.create_project(org.id, %{name: "Research", slug: "research"},
        creator_user_id: creator.id
      )

    %{org: org, project: project}
  end

  test "an alert emails the swarm's owners once a day from the template", %{project: project} do
    facts = %{"agent_id" => "agt1_x", "category" => "provider", "status" => 503}

    :ok = OwnerNotifications.owner_alert(project.salix_group_id, "model_failing", "agt1_x", facts)
    :ok = OwnerNotifications.owner_alert(project.salix_group_id, "model_failing", "agt1_x", facts)

    assert {:ok, 1} = Worker.run_once()

    assert [%{body: body, token: "teams-token"}] = MockPostmark.requests()
    assert body["From"] == "teams@comma.test"
    assert body["To"] == "admin@acme.test,creator@acme.test"
    assert body["Subject"] =~ "Research"
    assert body["TextBody"] =~ "HTTP 503"
    assert body["TextBody"] =~ "https://teams.comma.test/orgs/acme/projects/#{project.id}/agents"

    assert [%OwnerNotification{status: "sent"}] = Repo.all(OwnerNotification)
    assert {:ok, 0} = Worker.run_once()
  end

  test "a reconnect alert names the connection and links to its page", %{project: project} do
    :ok =
      OwnerNotifications.owner_alert(
        project.salix_group_id,
        "reauthorization_required",
        "google/work",
        %{
          "provider" => "google",
          "alias" => "work"
        }
      )

    assert {:ok, 1} = Worker.run_once()
    assert [%{body: body}] = MockPostmark.requests()
    assert body["Subject"] =~ "reconnect Google"
    assert body["TextBody"] =~ "/projects/#{project.id}/connections"
  end

  defp burst(project, at, facts),
    do:
      OwnerNotifications.record(
        project,
        "external_message_burst",
        "group_triage",
        Map.merge(
          %{"limit" => 30, "window_seconds" => 60, "text" => "order 20261 lin@example.com"},
          facts
        ),
        now: at
      )

  # Within the UTC day, whatever the hour the test runs at. The rows and the
  # sender read the same clock.
  @noon ~U[2026-12-01 12:00:00.000000Z]

  defp mails, do: Enum.map(MockPostmark.requests(), & &1.body["TextBody"])

  test "a burst of external messages is one email that adds up every batch, and nothing one says",
       %{project: project} do
    for _ <- 1..41, do: :ok = burst(project, @noon, %{"deferred" => 1})
    for _ <- 1..17, do: :ok = burst(project, @noon, %{"shed" => 1})

    # It gathers for a while first.
    assert {:ok, 0} = Worker.run_once(now: @noon)
    assert {:ok, 1} = Worker.run_once(now: DateTime.add(@noon, 601, :second))
    assert [%{body: body}] = MockPostmark.requests()
    for count <- ~w(41 17 30), do: assert(body["TextBody"] =~ count)
    refute inspect(body) =~ "order 20261"
    refute inspect(Repo.all(OwnerNotification)) =~ "order 20261"
  end

  test "what is lost after the day's email is in the next day's, with no further batch", %{
    project: project
  } do
    :ok = burst(project, @noon, %{"deferred" => 1})
    assert {:ok, 1} = Worker.run_once(now: DateTime.add(@noon, 601, :second))

    later = DateTime.add(@noon, 602, :second)
    for _ <- 1..23, do: :ok = burst(project, later, %{"shed" => 1})
    assert {:ok, 0} = Worker.run_once(now: ~U[2026-12-01 23:59:59.000000Z])

    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-02 00:00:01.000000Z])
    assert [_today, tomorrow] = mails()
    assert tomorrow =~ "23"
    assert {:ok, 0} = Worker.run_once(now: ~U[2026-12-02 00:00:02.000000Z])
  end

  test "losses on both sides of midnight are one email of the day it leaves on", %{
    project: project
  } do
    :ok = burst(project, ~U[2026-12-01 23:55:00.000000Z], %{"shed" => 20})
    :ok = burst(project, ~U[2026-12-02 00:01:00.000000Z], %{"shed" => 17})

    assert {:ok, 0} = Worker.run_once(now: ~U[2026-12-02 00:04:59.000000Z])
    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-02 00:05:00.000000Z])
    assert {:ok, 0} = Worker.run_once(now: ~U[2026-12-02 00:11:00.000000Z])
    assert [body] = mails()
    assert body =~ "37"
  end

  test "an email due before midnight and sent after it leaves the day no second one", %{
    project: project
  } do
    :ok = burst(project, ~U[2026-12-01 23:49:30.000000Z], %{"shed" => 11})
    :ok = burst(project, ~U[2026-12-01 23:55:00.000000Z], %{"shed" => 22})

    # The sender comes by only after midnight.
    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-02 00:00:10.000000Z])
    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-02 00:05:10.000000Z])
    assert [first] = mails()
    assert first =~ "11"

    :ok = burst(project, ~U[2026-12-02 09:00:00.000000Z], %{"shed" => 33})
    assert {:ok, 0} = Worker.run_once(now: ~U[2026-12-02 23:59:59.000000Z])
    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-03 00:00:01.000000Z])
    assert [_first, second] = mails()
    assert second =~ "55"
    assert {:ok, 0} = Worker.run_once(now: ~U[2026-12-03 23:00:00.000000Z])
  end

  test "while one email of a subject is being sent, another node takes no second one", %{
    project: project
  } do
    :ok = burst(project, ~U[2026-12-01 23:49:30.000000Z], %{"shed" => 11})
    :ok = burst(project, ~U[2026-12-01 23:55:00.000000Z], %{"shed" => 22})
    both_due = [now: ~U[2026-12-02 00:05:10.000000Z], batch: 1]
    test = SystemsRuntime.Proc.self()

    MockPostmark.on_send(fn ->
      SystemsRuntime.Proc.send(test, {:meanwhile, Worker.run_once(both_due)})
    end)

    assert {:ok, 1} = Worker.run_once(both_due)
    assert_received {:meanwhile, {:ok, 0}}
    refute_received {:meanwhile, _handled}

    MockPostmark.on_send(fn -> :ok end)
    assert {:ok, 1} = Worker.run_once(both_due)
    assert {:ok, 0} = Worker.run_once(now: ~U[2026-12-02 23:59:59.000000Z])
    assert [first] = mails()
    assert first =~ "11"

    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-03 00:00:01.000000Z])
    assert [_first, second] = mails()
    assert second =~ "22"
  end

  test "an email that ends its send after midnight is that day's", %{project: project} do
    time = start_supervised!({Agent, fn -> ~U[2026-12-01 23:59:59.000000Z] end})

    MockPostmark.on_send(fn ->
      Agent.update(time, fn _ -> ~U[2026-12-02 00:00:01.000000Z] end)
    end)

    :ok = burst(project, ~U[2026-12-01 23:45:00.000000Z], %{"shed" => 11})
    assert {:ok, 1} = Worker.run_once(now: fn -> Agent.get(time, & &1) end)

    assert [%OwnerNotification{status: "sent", sent_at: ~U[2026-12-02 00:00:01.000000Z]}] =
             Repo.all(OwnerNotification)

    :ok = burst(project, ~U[2026-12-02 00:01:00.000000Z], %{"shed" => 22})
    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-02 00:11:00.000000Z])
    assert [_first] = mails()

    assert {:ok, 1} = Worker.run_once(now: ~U[2026-12-03 00:00:01.000000Z])
    assert [_first, second] = mails()
    assert second =~ "22"
  end

  test "a closed WeChat reply window emails nothing of the message that waited", %{
    project: project
  } do
    :ok =
      OwnerNotifications.owner_alert(project.salix_group_id, "reply_window_closed", "con_1", %{
        "provider" => "wechat",
        "text" => "order 20261 lin@example.com"
      })

    assert {:ok, 1} = Worker.run_once()
    assert [%{body: body}] = MockPostmark.requests()
    assert body["TextBody"] =~ "WeChat"
    refute inspect(body) =~ "order 20261"
    refute inspect(Repo.all(OwnerNotification)) =~ "order 20261"
  end

  test "alerts for groups that are not a live swarm, or of unknown kinds, are ignored", %{
    project: project
  } do
    :ok = OwnerNotifications.owner_alert("grp1_1_2", "model_failing", "agt1_x", %{})
    :ok = OwnerNotifications.owner_alert(project.salix_group_id, "free_text", "x", %{})
    {:ok, _} = Projects.archive_project(project)
    :ok = OwnerNotifications.owner_alert(project.salix_group_id, "model_failing", "agt1_x", %{})

    assert Repo.all(OwnerNotification) == []
  end

  test "nothing is sent while the teams sender is not configured", %{project: project} do
    SystemsRuntime.put_env(:bridge_for_teams_core, :teams_postmark_server_token, "")
    :ok = OwnerNotifications.owner_alert(project.salix_group_id, "model_failing", "agt1_x", %{})

    assert {:ok, 0} = Worker.run_once()
    assert MockPostmark.requests() == []
    assert [%OwnerNotification{status: "pending"}] = Repo.all(OwnerNotification)
  end
end
