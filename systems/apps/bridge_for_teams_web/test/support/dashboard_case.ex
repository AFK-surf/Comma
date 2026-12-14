defmodule BridgeForTeamsWeb.DashboardCase do
  @moduledoc """
  Test case for the dashboard (port 4101 endpoint). Provides
  `Phoenix.ConnTest` against `BridgeForTeamsWeb.DashboardEndpoint`, checks out the Ecto SQL sandbox (the
  dashboard drives `bridge_for_teams_core`'s repo), and exposes:

    * `log_in_user(conn, user)` — creates a REAL session via
      `BridgeForTeams.Auth.Sessions` and writes the opaque token into the signed
      dashboard session cookie (same key the `fetch_current_user` plug reads).
    * `register_and_log_in_user/1` (setup tag) — creates user+org+membership and
      logs in.
    * fixtures: `user_fixture/1`, `org_fixture/1`, `org_with_owner_fixture/1`,
      `bare_project_fixture/1`.

  The OIDC provider is injected in tests. Salix calls go through the real erpc
  boundary against the in-process Salix apps.
  """
  use ExUnit.CaseTemplate

  import Phoenix.ConnTest, only: [get: 2, json_response: 2]
  require SystemsRuntime.Proc

  @endpoint BridgeForTeamsWeb.DashboardEndpoint

  using do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: BridgeForTeamsWeb.DashboardEndpoint,
        router: BridgeForTeamsWeb.DashboardRouter

      import Plug.Conn
      import Phoenix.ConnTest
      import BridgeForTeamsWeb.DashboardCase

      @endpoint BridgeForTeamsWeb.DashboardEndpoint
    end
  end

  # A synchronous test stops what it leaves running when it ends.
  setup {SystemsClock.Case, :isolate}

  alias BridgeForTeams.{Accounts, Memberships, Orgs}
  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeamsWeb.Dashboard.Auth, as: DashAuth

  setup tags do
    # `@tag ownership_timeout: ms` lets one long test hold its connections
    # that long; every other test keeps the sandbox default.
    sandbox =
      [shared: not tags[:async]] ++
        if(tags[:ownership_timeout], do: [ownership_timeout: tags[:ownership_timeout]], else: [])

    bridge_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BridgeForTeams.Repo, sandbox)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, sandbox)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(bridge_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  @doc "Counts BridgeForTeams repo queries issued by a successful dashboard GET."
  def query_count(conn, path) do
    test_pid = SystemsRuntime.Proc.self()
    handler = "dashboard-query-count-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler,
        [:bridge_for_teams, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if SystemsRuntime.Proc.self() == test_pid,
            do: SystemsRuntime.Proc.send(test_pid, :repo_query)
        end,
        nil
      )

    try do
      conn |> get(path) |> json_response(200)
      count_repo_queries(0)
    after
      SystemsRuntime.Telemetry.detach(handler)
    end
  end

  defp count_repo_queries(count) do
    SystemsRuntime.Proc.receive do
      :repo_query -> count_repo_queries(count + 1)
    after
      0 -> count
    end
  end

  @doc """
  Creates a real session for `user` and stores its opaque token in the signed
  dashboard session cookie (the same `comma_session` key the
  `fetch_current_user` plug reads).

  Also marks the user's first-run onboarding completed so the first-run gate
  doesn't bounce the test to `/onboarding`; pass
  `onboarded: false` to log in a fresh user and exercise the gate itself.
  """
  @spec log_in_user(Plug.Conn.t(), map(), keyword()) :: Plug.Conn.t()
  def log_in_user(conn, user, opts \\ []) do
    if Keyword.get(opts, :onboarded, true), do: complete_onboarding(user)

    {:ok, %{token: token}} = Sessions.create(user, [])

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session(DashAuth.session_token_key(), token)
  end

  @doc """
  Gives `org` an enabled subscription account of each source in `sources`
  (`"codex"`, `"claude"`…), so its catalog models count as served: swarm
  model pickers offer only those (`BridgeForTeams.Models.offered/4`).
  Returns the accounts.
  """
  def serve_models!(org, sources \\ ["codex", "claude"]) do
    alias SalixAgent.SubscriptionStore, as: Store

    for source <- sources do
      id = Store.id()
      {:ok, cipher} = Store.seal(org.salix_tenant_id, id, %{"access_token" => "test"})

      {:ok, account} =
        Store.create(org.salix_tenant_id, %{
          "id" => id,
          "credential" => "subscription",
          "source" => source,
          "status" => "ok",
          "prepared" => true,
          "disabled" => false,
          "credentials" => cipher
        })

      account
    end
  end

  @doc """
  Binds Salix's Group port to the product binding (`Salix.App.configure/0`)
  for the calling test and restores the earlier one on exit. An AI
  colleague's schedule fires read its pause through this port; a fixture of
  an earlier test in the same VM may have left a test port bound that cannot
  answer it.
  """
  def bind_product_group_port! do
    previous = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    end)

    :ok
  end

  @doc "Setup helper: create user + org + owner membership and log in. Returns %{conn, user, org}."
  def register_and_log_in_user(%{conn: conn}) do
    %{user: user, org: org} = org_with_owner_fixture()
    %{conn: log_in_user(conn, user), user: user, org: org}
  end

  @doc "Mark `user`'s first-run onboarding as completed (passes the first-run gate)."
  def complete_onboarding(user) do
    {:ok, onboarding} = BridgeForTeams.UserOnboardings.ensure_onboarding(user.id)
    {:ok, onboarding} = BridgeForTeams.UserOnboardings.complete(onboarding)
    onboarding
  end

  # ---- fixtures ----

  @doc "Create a user (default active)."
  def user_fixture(attrs \\ %{}) do
    email = attrs[:email] || "user-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
    {:ok, user} = Accounts.create_user(%{"email" => email, "name" => attrs[:name] || "Test User"})
    user
  end

  @doc "Create an org."
  def org_fixture(attrs \\ %{}) do
    n = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, org} =
      Orgs.create_org(%{
        "name" => attrs[:name] || "Org #{n}",
        "slug" => attrs[:slug] || "org-#{n}"
      })

    org
  end

  @doc "Create an org + user + owner membership. Returns %{org, user, membership}."
  def org_with_owner_fixture(attrs \\ %{}) do
    user = user_fixture(attrs[:user] || %{})
    org = org_fixture(attrs[:org] || %{})
    {:ok, membership} = Memberships.put_org_member(org.id, user.id, "owner")
    %{org: org, user: user, membership: membership}
  end

  @doc """
  Insert a bare project row (no Salix group or agent provisioning) — the swarm
  a board task/pref can reference when the test only needs the Postgres model.
  Use `BridgeForTeams.Projects.create_project/2` instead when the test needs a
  provisioned router agent.
  """
  def bare_project_fixture(org, attrs \\ %{}) do
    n = SystemsRuntime.Proc.unique_integer([:positive])

    BridgeForTeams.Repo.insert!(%BridgeForTeams.Schema.Project{
      org_id: org.id,
      name: attrs[:name] || "Project #{n}",
      slug: attrs[:slug] || "project-#{n}",
      salix_group_id: SalixStore.Ids.new_group_id(org.salix_tenant_id)
    })
  end
end
