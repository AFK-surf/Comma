defmodule BridgeForTeams.CmftTest do
  use BridgeForTeams.DataCase, async: false

  import Ecto.Query

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias SalixAgent.SubscriptionStore

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    def start_agent do
      {:ok, pid} =
        Elixir.Agent.start_link(fn -> %{calls: [], stop_resp: :ok, get_state: "running"} end)

      Process.put(:fake_l4es_pid, pid)
      pid
    end

    def calls do
      case Process.get(:fake_l4es_pid) do
        nil -> []
        pid -> Elixir.Agent.get(pid, &Enum.reverse(&1.calls))
      end
    end

    def set_stop_resp(resp) do
      pid = Process.get(:fake_l4es_pid)
      Elixir.Agent.update(pid, &Map.put(&1, :stop_resp, resp))
    end

    def set_get_state(state) do
      pid = Process.get(:fake_l4es_pid)
      Elixir.Agent.update(pid, &Map.put(&1, :get_state, state))
    end

    defp record(call) do
      case Process.get(:fake_l4es_pid) do
        nil -> :ok
        pid -> Elixir.Agent.update(pid, &Map.update!(&1, :calls, fn c -> [call | c] end))
      end
    end

    @impl true
    def create_sandbox(group_id, name, opts) do
      record({:create, group_id, name, opts})
      {:ok, %{"name" => name, "state" => "running"}}
    end

    @impl true
    def get_sandbox(group_id, name) do
      record({:get, group_id, name})

      state =
        case Process.get(:fake_l4es_pid) do
          nil -> "running"
          pid -> Elixir.Agent.get(pid, & &1.get_state)
        end

      {:ok, %{"name" => name, "state" => state}}
    end

    @impl true
    def stop_sandbox(group_id, name) do
      record({:stop, group_id, name})

      case Process.get(:fake_l4es_pid) do
        nil -> :ok
        pid -> Elixir.Agent.get(pid, & &1.stop_resp)
      end
    end

    @impl true
    def delete_sandbox(group_id, name) do
      record({:delete, group_id, name})
      :ok
    end
  end

  defmodule TestRoster do
    def start_agent do
      {:ok, pid} = Elixir.Agent.start_link(fn -> %{stations: %{}, remove_error: nil} end)
      SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_test_roster_pid, pid)
      pid
    end

    def put_station(station_id, tenant_id, group_id) do
      pid = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_test_roster_pid)

      Elixir.Agent.update(pid, fn s ->
        put_in(s, [:stations, station_id], %{
          id: station_id,
          tenant_id: tenant_id,
          group_id: group_id
        })
      end)
    end

    def set_remove_error(err) do
      pid = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_test_roster_pid)
      Elixir.Agent.update(pid, &Map.put(&1, :remove_error, err))
    end

    def active_station(station_id) do
      pid = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_test_roster_pid)

      case Elixir.Agent.get(pid, &Map.get(&1.stations, station_id)) do
        nil -> {:error, :station_removed}
        row -> {:ok, row}
      end
    end

    def remove(_tenant_id, _group_id, station_id) do
      pid = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_test_roster_pid)

      case Elixir.Agent.get(pid, & &1.remove_error) do
        nil ->
          Elixir.Agent.update(pid, fn s -> %{s | stations: Map.delete(s.stations, station_id)} end)

          :ok

        err ->
          {:error, err}
      end
    end
  end

  setup do
    prev_l4es = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_l4es_client)
    prev_roster = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_station_roster_mod)
    prev_sub_key = SystemsRuntime.get_env(:salix_agent, :subscription_storage_key)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_station_roster_mod, TestRoster)

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_storage_key,
      SystemsRuntime.Proc.random_bytes(32)
    )

    pid = FakeL4ES.start_agent()
    roster_pid = TestRoster.start_agent()
    cleanup_cmft_salix_store()

    on_exit(fn ->
      stop_if_alive(pid)
      stop_if_alive(roster_pid)
      SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_test_roster_pid)
      cleanup_cmft_salix_store()
      restore_env(:bridge_for_teams_core, :cmft_l4es_client, prev_l4es)
      restore_env(:bridge_for_teams_core, :cmft_station_roster_mod, prev_roster)
      restore_env(:salix_agent, :subscription_storage_key, prev_sub_key)
    end)

    org = insert_org!("acme-org")
    project = insert_project!(org, "eng-swarm")
    router_agent = insert_router_agent!(project)

    {:ok, org: org, project: project, router_agent: router_agent}
  end

  test "sandbox lifecycle uses cmft- prefix, STILLFAIL_MANAGED_PROFILES=1, single-use enroll token, preserves image on restart, propagates stop errors, and handles stopping state",
       %{org: org, project: project} do
    {:ok, sbx} =
      Cmft.create_sandbox(project.id, %{
        "enroller_user_id" => "admin-1",
        "cloud_origin" => "https://api.comma.test",
        "image" => "ghcr.io/afk-surf/cmft-custom:v1"
      })

    assert String.starts_with?(sbx["sandbox_name"], "cmft-")
    assert String.length(sbx["sandbox_name"]) <= 63
    assert sbx["state"] == "running"
    assert sbx["image"] == "ghcr.io/afk-surf/cmft-custom:v1"

    assert [{:create, group_id, name, opts}] = FakeL4ES.calls()
    assert group_id == project.salix_group_id
    assert name == sbx["sandbox_name"]
    assert opts[:image] == "ghcr.io/afk-surf/cmft-custom:v1"
    assert opts[:env]["STILLFAIL_MANAGED_PROFILES"] == "1"
    assert opts[:env]["CMFT_PROJECT_ID"] == project.id
    token = opts[:secrets]["CMFT_ENROLL_TOKEN"]
    assert ["cmft", tenant_id, tok_group_id, token_id, secret] = String.split(token, ".")
    assert tok_group_id == project.salix_group_id

    assert {:ok, grant} = Cmft.consume_enroll_token(tenant_id, tok_group_id, token_id, secret)
    assert grant["sandbox_id"] == sbx["id"]
    assert grant["project_id"] == project.id

    assert {:error, :token_expired_or_used} =
             Cmft.consume_enroll_token(tenant_id, tok_group_id, token_id, secret)

    TestRoster.put_station("st_cmft_1", org.salix_tenant_id, project.salix_group_id)
    assert :ok = Cmft.register_managed_station(sbx["id"], "st_cmft_1")
    assert Cmft.is_managed_station?("st_cmft_1")

    assert {:ok, stopped} = Cmft.stop_sandbox(sbx["id"])
    assert stopped["state"] == "stopped"

    # start_sandbox preserves explicit image and injects fresh enroll token
    assert {:ok, started} = Cmft.start_sandbox(sbx["id"])
    assert started["state"] == "running"

    create_calls =
      Enum.filter(FakeL4ES.calls(), fn
        {:create, _, _, _} -> true
        _ -> false
      end)

    assert length(create_calls) == 2
    {:create, _, _, start_opts} = List.last(create_calls)
    assert start_opts[:image] == "ghcr.io/afk-surf/cmft-custom:v1"
    assert is_binary(start_opts[:secrets]["CMFT_ENROLL_TOKEN"])
    assert start_opts[:secrets]["CMFT_ENROLL_TOKEN"] != token

    # restart_sandbox propagates stop errors instead of swallowing them
    FakeL4ES.set_stop_resp({:error, :upstream_502})
    assert {:error, {:l4es_error, :upstream_502}} = Cmft.restart_sandbox(sbx["id"])
    FakeL4ES.set_stop_resp(:ok)

    # restart_sandbox returns :sandbox_stopping when VM stays in stopping state
    FakeL4ES.set_get_state("stopping")
    assert {:error, :sandbox_stopping} = Cmft.restart_sandbox(sbx["id"], stopping_polls: 0)
    FakeL4ES.set_get_state("running")

    # restart_sandbox succeeds once not stopping and preserves explicit image
    assert {:ok, restarted} = Cmft.restart_sandbox(sbx["id"], stopping_polls: 0)
    assert restarted["state"] == "running"

    assert {:ok, synced} = Cmft.sync_sandbox(sbx["id"])
    assert synced["state"] == "running"

    assert {:ok, deleted} = Cmft.delete_sandbox(sbx["id"])
    assert deleted["state"] == "deleted"
    refute Cmft.is_managed_station?("st_cmft_1")
  end

  test "default image stores nil and passes image: nil to L4ES on both create_sandbox and start_sandbox",
       %{project: project} do
    prev_default_image = SystemsRuntime.get_env(:bridge_for_teams_core, :cmft_default_image)
    SystemsRuntime.delete_env(:bridge_for_teams_core, :cmft_default_image)

    on_exit(fn ->
      restore_env(:bridge_for_teams_core, :cmft_default_image, prev_default_image)
    end)

    {:ok, sbx} =
      Cmft.create_sandbox(project.id, %{
        "enroller_user_id" => "admin-1",
        "cloud_origin" => "https://api.comma.test"
      })

    assert sbx["image"] == nil
    assert is_nil(BridgeForTeams.Repo.get!(BridgeForTeams.Schema.CmftSandbox, sbx["id"]).image)

    assert [{:create, _gid, _name, create_opts}] = FakeL4ES.calls()
    assert create_opts[:image] == nil
    refute Keyword.has_key?(create_opts, :image)

    assert {:ok, _stopped} = Cmft.stop_sandbox(sbx["id"])
    assert {:ok, started} = Cmft.start_sandbox(sbx["id"])
    assert started["image"] == nil

    assert {:ok, restarted} = Cmft.restart_sandbox(sbx["id"], stopping_polls: 0)
    assert restarted["image"] == nil

    create_calls =
      Enum.filter(FakeL4ES.calls(), fn
        {:create, _, _, _} -> true
        _ -> false
      end)

    assert length(create_calls) == 3

    Enum.each(create_calls, fn {:create, _gid, _name, opts} ->
      assert opts[:image] == nil
      refute Keyword.has_key?(opts, :image)
    end)
  end

  test "delete_sandbox removes roster before L4ES delete and preserves station_id on roster failure",
       %{org: org, project: project} do
    {:ok, sbx} = Cmft.create_sandbox(project.id)
    TestRoster.put_station("st_del_retry", org.salix_tenant_id, project.salix_group_id)
    assert :ok = Cmft.register_managed_station(sbx["id"], "st_del_retry")

    TestRoster.set_remove_error(:db_unavailable)

    assert {:error, {:roster_remove_failed, :db_unavailable}} = Cmft.delete_sandbox(sbx["id"])
    refute Enum.any?(FakeL4ES.calls(), &match?({:delete, _, _}, &1))
    assert Cmft.is_managed_station?("st_del_retry")

    TestRoster.set_remove_error(nil)
    assert {:ok, deleted} = Cmft.delete_sandbox(sbx["id"])
    assert deleted["state"] == "deleted"
    assert Enum.any?(FakeL4ES.calls(), &match?({:delete, _, _}, &1))
    refute Cmft.is_managed_station?("st_del_retry")
  end

  test "eligible_station_ids picks only online sandboxes with enabled subscription accounts", %{
    org: org,
    project: project
  } do
    {:ok, sbx_a} = Cmft.create_sandbox(project.id)
    {:ok, sbx_b} = Cmft.create_sandbox(project.id)
    TestRoster.put_station("st_a", org.salix_tenant_id, project.salix_group_id)
    TestRoster.put_station("st_b", org.salix_tenant_id, project.salix_group_id)
    :ok = Cmft.register_managed_station(sbx_a["id"], "st_a")
    :ok = Cmft.register_managed_station(sbx_b["id"], "st_b")

    assert [] == Cmft.eligible_station_ids(project.id, online_station_ids: ["st_a", "st_b"])

    assert {:error, :no_eligible_cmft_station} =
             Cmft.set_execution_mode(project.id, "cmft", online_station_ids: ["st_a", "st_b"])

    {:ok, pool} = Cmft.create_pool(%{"name" => "Anthropic Pool", "provider" => "anthropic"})

    {:ok, acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "claude-sub-1",
        "auth_kind" => "oauth_token",
        "credential" => "sk-ant-oat-secret-123"
      })

    assert {:ok, assigned} = Cmft.assign_account(acct["id"], sbx_b["id"])
    assert assigned["sandbox_id"] == sbx_b["id"]

    assert ["st_b"] == Cmft.eligible_station_ids(project.id, online_station_ids: ["st_a", "st_b"])

    assert {:ok, status} =
             Cmft.set_execution_mode(project.id, "cmft", online_station_ids: ["st_a", "st_b"])

    assert status["execution_mode"] == "cmft"
    assert status["eligible_station_ids"] == ["st_b"]
    assert status["mcp_revision"] == 2

    assert {:ok, mcp_frame} = Cmft.managed_mcp_servers_frame("st_b", "https://api.comma.test")
    assert mcp_frame["type"] == "managed_mcp_servers"
    assert mcp_frame["revision"] == 2

    assert mcp_frame["servers"]["cft"] == %{
             "type" => "http",
             "url" => "https://api.comma.test/v1/comma/stations/mcp",
             "auth" => "station_ed25519",
             "authScope" => "comma-station-mcp-v1"
           }

    assert {:ok, cloud_status} =
             Cmft.set_execution_mode(project.id, "cloud", online_station_ids: ["st_a", "st_b"])

    assert cloud_status["execution_mode"] == "cloud"
    assert cloud_status["mcp_revision"] == 3

    assert {:ok, empty_mcp} = Cmft.managed_mcp_servers_frame("st_b", "https://api.comma.test")
    assert empty_mcp["revision"] == 3
    assert empty_mcp["servers"] == %{}
  end

  test "native SubscriptionStore Profile schema, OAuth handover lock, and AccountPool quota exclusion",
       %{org: org, project: project} do
    {:ok, sbx_a} = Cmft.create_sandbox(project.id)
    {:ok, sbx_b} = Cmft.create_sandbox(project.id)
    TestRoster.put_station("st_move_a", org.salix_tenant_id, project.salix_group_id)
    TestRoster.put_station("st_move_b", org.salix_tenant_id, project.salix_group_id)
    :ok = Cmft.register_managed_station(sbx_a["id"], "st_move_a")
    :ok = Cmft.register_managed_station(sbx_b["id"], "st_move_b")

    {:ok, pool} = Cmft.create_pool(%{"name" => "OpenAI Pool", "provider" => "openai"})
    {:ok, gem_pool} = Cmft.create_pool(%{"name" => "Gemini Pool", "provider" => "gemini"})

    {:ok, oauth_acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "codex-1",
        "auth_kind" => "oauth_token",
        "credential" =>
          Jason.encode!(%{"access_token" => "oauth-secret-xyz", "refresh_token" => "ref-1"}),
        "sandbox_id" => sbx_a["id"]
      })

    {:ok, api_acct} =
      Cmft.add_account(gem_pool["id"], %{
        "label" => "agy-api-1",
        "auth_kind" => "api_key",
        "credential" => "sk-gem-api-key",
        "sandbox_id" => sbx_a["id"]
      })

    # Verify native SubscriptionStore Profile fields & public/1 + wire_kind/1 compatibility
    assert {:ok, raw_oauth} =
             SubscriptionStore.get(SalixStore.Ids.cmft_pool_tenant_id(), oauth_acct["id"])

    assert raw_oauth["managed_by"] == "cmft_station"
    assert raw_oauth["credential"] == "subscription"
    assert raw_oauth["source"] == "codex"
    assert raw_oauth["name"] == "codex-1"
    assert raw_oauth["disabled"] == false
    assert raw_oauth["status"] == "ok"
    assert SubscriptionStore.wire_kind(raw_oauth) == "subscription_oauth"
    pub_oauth = SubscriptionStore.public(raw_oauth)
    assert pub_oauth["credential_kind"] == "subscription_oauth"
    assert pub_oauth["name"] == "codex-1"
    refute Map.has_key?(pub_oauth, "credentials")

    # Cloud AccountPool.quota/2 explicitly excludes cmft_station profiles
    assert {:error, :invalid_input} =
             SalixAgent.AccountPool.quota(SalixStore.Ids.cmft_pool_tenant_id(), oauth_acct["id"])

    assert {:ok, frame_a1} = Cmft.managed_profiles_frame("st_move_a")
    assert frame_a1["type"] == "managed_profiles"
    assert length(frame_a1["profiles"]) == 2

    codex_prof = Enum.find(frame_a1["profiles"], &(&1["id"] == oauth_acct["id"]))
    assert codex_prof["name"] == "codex-1"
    assert codex_prof["runtime"] == "codex"
    assert codex_prof["enabled"] == true
    assert codex_prof["access"]["kind"] == "subscription"
    assert codex_prof["access"]["access_token"] == "oauth-secret-xyz"
    assert codex_prof["access"]["refresh_token"] == "ref-1"

    agy_prof = Enum.find(frame_a1["profiles"], &(&1["id"] == api_acct["id"]))
    assert agy_prof["runtime"] == "agy"

    assert agy_prof["access"] == %{
             "kind" => "api-provider",
             "provider" => "gemini",
             "key" => "sk-gem-api-key"
           }

    # OAuth account cannot be moved to sbx_b after handover until credentials are rotated
    assert {:error, :oauth_handover_requires_reimport} =
             Cmft.assign_account(oauth_acct["id"], sbx_b["id"])

    # Rotating credentials clears handover lock and allows move A -> B
    assert {:ok, _} =
             Cmft.update_account(oauth_acct["id"], %{
               "credential" =>
                 Jason.encode!(%{"access_token" => "oauth-fresh-2", "refresh_token" => "ref-2"})
             })

    assert {:ok, _} = Cmft.assign_account(oauth_acct["id"], sbx_b["id"])
    assert {:ok, _} = Cmft.assign_account(api_acct["id"], sbx_b["id"])

    assert {:ok, frame_a2} = Cmft.managed_profiles_frame("st_move_a")
    assert frame_a2["profiles"] == []

    assert {:ok, frame_b2} = Cmft.managed_profiles_frame("st_move_b")
    assert length(frame_b2["profiles"]) == 2

    # Native Monoid camelCase managed_profiles_status report
    assert :ok =
             Cmft.record_managed_profiles_status("st_move_b", %{
               "applied_revision" => frame_b2["revision"],
               "profiles" => [
                 %{
                   "id" => oauth_acct["id"],
                   "quota" => %{
                     "state" => "ok",
                     "plan" => "Pro",
                     "tier" => "tier_2",
                     "email" => "lin@example.com",
                     "credits" => %{"remaining" => 100},
                     "extra" => %{"org" => "demo"},
                     "windows" => [
                       %{
                         "id" => "5h",
                         "label" => "5h",
                         "usedPercent" => 42.5,
                         "resetsAt" => 1_796_200_000_000,
                         "windowMinutes" => 300,
                         "scope" => "all"
                       }
                     ],
                     "updatedAt" => 1_796_150_000_000,
                     "checkedAt" => 1_796_150_001_000,
                     "stale" => false
                   },
                   "rate_limit_until_ms" => nil
                 }
               ]
             })

    %{"pools" => pools} = Cmft.list_pools()
    listed_pool = Enum.find(pools, &(&1["id"] == pool["id"]))
    [listed_acct] = listed_pool["accounts"]
    assert listed_acct["quota"]["state"] == "ok"
    assert listed_acct["quota"]["plan"] == "Pro"
    assert listed_acct["quota"]["email"] == "lin@example.com"
    assert listed_acct["last_reported_at"] != nil
    refute Map.has_key?(listed_acct, "health_status")
    refute Map.has_key?(listed_acct, "used_percent")

    assert {:error, :pool_not_empty} = Cmft.delete_pool(pool["id"])
    assert :ok = Cmft.delete_account(oauth_acct["id"])
    assert :ok = Cmft.delete_pool(pool["id"])
    assert :ok = Cmft.delete_account(api_acct["id"])
    assert :ok = Cmft.delete_pool(gem_pool["id"])
  end

  test "concurrent OAuth handover on A vs A->B assign never delivers the same credential to both sandboxes",
       %{org: org, project: project} do
    {:ok, sbx_a} = Cmft.create_sandbox(project.id)
    {:ok, sbx_b} = Cmft.create_sandbox(project.id)
    TestRoster.put_station("st_race_a", org.salix_tenant_id, project.salix_group_id)
    TestRoster.put_station("st_race_b", org.salix_tenant_id, project.salix_group_id)
    :ok = Cmft.register_managed_station(sbx_a["id"], "st_race_a")
    :ok = Cmft.register_managed_station(sbx_b["id"], "st_race_b")

    {:ok, pool} = Cmft.create_pool(%{"name" => "Race Pool", "provider" => "anthropic"})

    {:ok, oauth_acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "race-oauth",
        "auth_kind" => "oauth_token",
        "credential" => "sk-ant-race-secret",
        "sandbox_id" => sbx_a["id"]
      })

    # Race atomic FOR UPDATE handover on sbx_a against FOR UPDATE assign_account(-> sbx_b)
    t_handover =
      Task.async(fn -> SalixAgent.CmftProfiles.managed_profiles_for_sandbox(sbx_a["id"]) end)

    t_move =
      Task.async(fn -> SalixAgent.CmftProfiles.assign_account(oauth_acct["id"], sbx_b["id"]) end)

    res_a = Task.await(t_handover, :infinity)
    res_move = Task.await(t_move, :infinity)

    case {res_a, res_move} do
      {{:ok, [_prof_a]}, {:error, :oauth_handover_requires_reimport}} ->
        # A locked & reserved first -> B move rejected, B never gets credential
        assert {:ok, []} = SalixAgent.CmftProfiles.managed_profiles_for_sandbox(sbx_b["id"])

      {{:ok, []}, {:ok, _, _}} ->
        # B moved first -> A got empty frame and never saw credential; B can now take exclusive handover
        assert {:ok, [_prof_b]} =
                 SalixAgent.CmftProfiles.managed_profiles_for_sandbox(sbx_b["id"])

      other ->
        flunk(
          "OAuth credential leaked to both sandboxes or unexpected race outcome: #{inspect(other)}"
        )
    end
  end

  test "fail-closed when subscription_storage_key is missing or rotated", %{
    org: org,
    project: project
  } do
    {:ok, sbx} = Cmft.create_sandbox(project.id)
    TestRoster.put_station("st_kek_1", org.salix_tenant_id, project.salix_group_id)
    :ok = Cmft.register_managed_station(sbx["id"], "st_kek_1")
    {:ok, pool} = Cmft.create_pool(%{"name" => "KEK Pool", "provider" => "anthropic"})

    {:ok, _acct} =
      Cmft.add_account(pool["id"], %{
        "label" => "kek-acct",
        "auth_kind" => "api_key",
        "credential" => "sk-secret-kek",
        "sandbox_id" => sbx["id"]
      })

    SystemsRuntime.delete_env(:salix_agent, :subscription_storage_key)

    assert {:error, :not_configured} =
             Cmft.add_account(pool["id"], %{
               "label" => "no-kek",
               "auth_kind" => "api_key",
               "credential" => "sk-should-fail"
             })

    assert {:error, :credential_open_failed} = Cmft.managed_profiles_frame("st_kek_1")

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_storage_key,
      SystemsRuntime.Proc.random_bytes(32)
    )

    assert {:error, :credential_open_failed} = Cmft.managed_profiles_frame("st_kek_1")
  end

  test "list_projects and list_pools support limit and offset pagination", %{org: org} do
    _p2 = insert_project!(org, "swarm-2")
    _p3 = insert_project!(org, "swarm-3")

    page1 = Cmft.list_projects(org_id: org.id, limit: 2, offset: 0)
    assert length(page1["projects"]) == 2
    assert page1["total"] == 3
    assert page1["limit"] == 2
    assert page1["offset"] == 0
    assert page1["has_more"] == true

    page2 = Cmft.list_projects(org_id: org.id, limit: 2, offset: 2)
    assert length(page2["projects"]) == 1
    assert page2["has_more"] == false

    {:ok, _} = Cmft.create_pool(%{"name" => "Pool 1", "provider" => "anthropic"})
    {:ok, _} = Cmft.create_pool(%{"name" => "Pool 2", "provider" => "openai"})
    {:ok, _} = Cmft.create_pool(%{"name" => "Pool 3", "provider" => "gemini"})

    pool_page1 = Cmft.list_pools(limit: 2, offset: 0)
    assert length(pool_page1["pools"]) == 2
    assert pool_page1["total"] >= 3
    assert pool_page1["has_more"] == true
  end

  test "channel_threads authorization enforces same-project isolation, Roster group_id match, and cmft mode",
       %{
         org: org,
         project: project_a
       } do
    project_b = insert_project!(org, "other-swarm")
    _router_b = insert_router_agent!(project_b)

    {:ok, sbx_a} = Cmft.create_sandbox(project_a.id)
    {:ok, sbx_b} = Cmft.create_sandbox(project_b.id)
    TestRoster.put_station("st_iso_a", org.salix_tenant_id, project_a.salix_group_id)
    TestRoster.put_station("st_iso_b", org.salix_tenant_id, project_b.salix_group_id)
    :ok = Cmft.register_managed_station(sbx_a["id"], "st_iso_a")
    :ok = Cmft.register_managed_station(sbx_b["id"], "st_iso_b")

    {:ok, _} = Cmft.set_execution_mode(project_a.id, "cmft", force: true)
    {:ok, _} = Cmft.set_execution_mode(project_b.id, "cmft", force: true)

    assert :ok =
             Cmft.record_channel_thread("cft:conv_a_1", project_a.id, project_a.salix_group_id, %{
               conversation_id: "conv_a_1",
               last_source_message_id: "msg_1"
             })

    assert {:ok, auth} = Cmft.authorize_channel_outbound("st_iso_a", "cft:conv_a_1")
    assert auth.project_id == project_a.id
    assert auth.conversation_id == "conv_a_1"

    # Station B from Project B cannot reply to Project A's thread
    assert {:error, :cross_project_thread_forbidden} =
             Cmft.authorize_channel_outbound("st_iso_b", "cft:conv_a_1")

    # If st_iso_a moves to project_b's group in Roster, Project A can no longer authorize it
    TestRoster.put_station("st_iso_a", org.salix_tenant_id, project_b.salix_group_id)
    assert :not_managed = Cmft.managed_profiles_frame("st_iso_a")
    assert :not_managed = Cmft.managed_mcp_servers_frame("st_iso_a", "https://api.comma.test")

    assert {:error, :station_group_mismatch} =
             Cmft.authorize_channel_outbound("st_iso_a", "cft:conv_a_1")

    # Restore group and verify cloud rollback blocks outbound
    TestRoster.put_station("st_iso_a", org.salix_tenant_id, project_a.salix_group_id)
    {:ok, _} = Cmft.set_execution_mode(project_a.id, "cloud")

    assert {:error, :cmft_mcp_not_enabled} =
             Cmft.authorize_channel_outbound("st_iso_a", "cft:conv_a_1")
  end

  defp cleanup_cmft_salix_store do
    tenant_id = SalixStore.Ids.cmft_pool_tenant_id()

    SalixStore.Repo.delete_all(
      from(a in "subscription_accounts", where: a.tenant_id == ^tenant_id)
    )

    SalixStore.Repo.delete_all(from(c in "tenant_configs", where: c.tenant_id == ^tenant_id))
  rescue
    _ -> :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, val), do: SystemsRuntime.put_env(app, key, val)

  defp insert_org!(slug) do
    %Organization{}
    |> Organization.changeset(%{
      name: "Org #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      billing_account_id: SystemsRuntime.Proc.uuid(),
      salix_tenant_id: "tnt_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    })
    |> Repo.insert!()
  end

  defp insert_project!(org, slug) do
    %Project{}
    |> Project.changeset(%{
      org_id: org.id,
      name: "Swarm #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      salix_group_id: "grp_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    })
    |> Repo.insert!()
  end

  defp insert_router_agent!(project) do
    %Agent{}
    |> Agent.changeset(%{
      project_id: project.id,
      salix_agent_id: "agt_router_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      name: "Router",
      role: "router"
    })
    |> Repo.insert!()
  end

  defp stop_if_alive(pid) when is_pid(pid) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end
end
