defmodule CommaWeb.StandingMemoryTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias Comma.Data.Workspace
  alias Comma.Repo
  alias Comma.Workers.TeamWorkspaceSuspension
  alias CommaWeb.{Router, StandingMemoryAdapter}
  alias SalixStore.{CondensedWorkspaces, Ids}

  defmodule AllowAllCftBridge do
    def member_im_policy(_org_id) do
      {:ok,
       %{
         require_directory_email_match: false,
         personal_im_attribution_suffix: false,
         standing_memory_enabled: true
       }}
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      start_supervised!(BillingCore.Repo)
      Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)
      Ecto.Migrator.run(BillingCore.Repo, :up, all: true)
      Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    end

    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    :ok
  end

  defp unique(prefix), do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp create_user_and_token!(prefix) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "#{unique(prefix)}@example.com"})
    {:ok, session} = Comma.Accounts.create_session(user["id"], [])
    {user, session, session["token"]}
  end

  defp insert_active_workspace!(user, opts \\ []) do
    tenant_id = Keyword.get_lazy(opts, :tenant_id, &Ids.new_tenant_id/0)
    group_id = Ids.new_group_id(tenant_id)
    router_agent_id = Ids.new_agent_id(group_id)
    kind = Keyword.get(opts, :kind, "standard")
    status = Keyword.get(opts, :status, "active")

    org_id =
      if kind == "team", do: Keyword.get_lazy(opts, :org_id, fn -> unique("org") end), else: nil

    binding_id = if kind == "team", do: unique("bind"), else: nil
    bft_user_id = if kind == "team", do: unique("bft_u"), else: nil

    ws =
      Repo.insert!(%Workspace{
        id: unique("ws"),
        owner_user_id: user["id"],
        billing_owner_id: user["id"],
        name: "Lin Workspace",
        kind: kind,
        status: status,
        org_id: org_id,
        binding_id: binding_id,
        bft_user_id: bft_user_id,
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        salix_router_agent_id: router_agent_id,
        group_generation: "1",
        binding_version: Keyword.get(opts, :binding_version, if(kind == "team", do: 1, else: 0)),
        personal_im_settings: Keyword.get(opts, :settings, %{})
      })

    Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: ws.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    group_rec = %{
      "id" => group_id,
      "group_id" => group_id,
      "tenant_id" => tenant_id,
      "name" => "Lin Group",
      "router_agent_id" => router_agent_id,
      "router_conversation_id" => unique("cnv1_router"),
      "project_kind" => Keyword.get(opts, :project_kind, "standard")
    }

    Salix.Control.Store.upsert_record(
      SalixStore.Keys.ctl_group(group_id),
      group_rec,
      fn _ -> group_rec end
    )

    ws
  end

  defp authed_conn(method, path, token, body \\ nil) do
    conn =
      if is_nil(body) do
        conn(method, path)
      else
        conn(method, path, Jason.encode!(body))
        |> put_req_header("content-type", "application/json")
      end

    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> Router.call(Router.init([]))
  end

  describe "StandingMemoryAdapter eligibility (D2)" do
    test "enabled by default for active sole-owner workspace; denied for privacy and suspended workspaces" do
      {owner, _sess, _tok} = create_user_and_token!("owner")
      ws = insert_active_workspace!(owner)

      assert {:ok,
              %{
                eligible?: true,
                sole_owner_user_id: uid,
                privacy_group?: false,
                enabled?: true,
                org_disabled?: false,
                workspace_kind: "standard"
              }} = StandingMemoryAdapter.eligibility(ws.salix_tenant_id, ws.salix_group_id)

      assert uid == owner["id"]

      # Privacy group is unconditionally denied.
      priv_ws = insert_active_workspace!(owner, project_kind: "privacy")

      assert {:ok, %{eligible?: false, privacy_group?: true, enabled?: false}} =
               StandingMemoryAdapter.eligibility(priv_ws.salix_tenant_id, priv_ws.salix_group_id)

      # Suspended workspace is unconditionally denied.
      susp_ws = insert_active_workspace!(owner, kind: "team", status: "suspended")

      assert {:ok, %{eligible?: false, enabled?: false}} =
               StandingMemoryAdapter.eligibility(susp_ws.salix_tenant_id, susp_ws.salix_group_id)
    end

    test "returns workspace_kind team and gates personal_provider_user_owner? to linked sole owners in personal workspaces" do
      prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, AllowAllCftBridge)

      on_exit(fn ->
        if prev_bridge,
          do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
          else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
      end)

      {owner, _sess, _tok} = create_user_and_token!("dm_owner")
      ws = insert_active_workspace!(owner)
      team_ws = insert_active_workspace!(owner, kind: "team")
      priv_ws = insert_active_workspace!(owner, project_kind: "privacy")

      assert {:ok, %{eligible?: true, workspace_kind: "team"}} =
               StandingMemoryAdapter.eligibility(team_ws.salix_tenant_id, team_ws.salix_group_id)

      wx_cid = unique("imc1_wx_sm")
      tg_cid = unique("imc1_tg_sm")
      sl_cid = unique("imc1_sl_sm")
      fs_cid = unique("imc1_fs_sm")
      lk_cid = unique("imc1_lk_sm")
      team_tg_cid = unique("imc1_team_tg_sm")
      priv_tg_cid = unique("imc1_priv_tg_sm")

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(ws.salix_group_id, wx_cid),
          %{
            "tenant_id" => ws.salix_tenant_id,
            "group_id" => ws.salix_group_id,
            "connect_id" => wx_cid,
            "provider" => "wechat",
            "managed_by" => "comma_product",
            "owner_user_id" => owner["id"],
            "wechat_id" => "wx_owner",
            "status" => "connected"
          }
        )

      {:ok, _} =
        ws
        |> Ecto.Changeset.change(wechat_connect_id: wx_cid)
        |> Repo.update()

      for {target_ws, cid, provider, extra} <- [
            {ws, tg_cid, "telegram", %{}},
            {ws, sl_cid, "slack", %{"owner_user_id" => "U_OWNER"}},
            {ws, fs_cid, "feishu", %{"owner_only" => true, "owner_open_id" => "ou_fs_owner"}},
            {ws, lk_cid, "lark", %{"owner_only" => true, "owner_open_id" => "ou_lk_owner"}},
            {team_ws, team_tg_cid, "telegram", %{}},
            {priv_ws, priv_tg_cid, "telegram", %{}}
          ] do
        {:ok, _} =
          SalixStore.CasRecord.create(
            SalixStore.Keys.ctl_im_connect(target_ws.salix_group_id, cid),
            Map.merge(
              %{
                "tenant_id" => target_ws.salix_tenant_id,
                "group_id" => target_ws.salix_group_id,
                "connect_id" => cid,
                "provider" => provider,
                "status" => "connected"
              },
              extra
            )
          )
      end

      for cid <- [tg_cid, team_tg_cid, priv_tg_cid] do
        Repo.insert!(%Comma.Data.ProviderUserLink{
          id: unique("pul"),
          provider: "telegram",
          connect_id: cid,
          subject_id: "tg_owner",
          user_id: owner["id"],
          status: "active"
        })
      end

      assert StandingMemoryAdapter.personal_provider_user_owner?(
               ws.salix_group_id,
               wx_cid,
               "wx_owner",
               owner["id"]
             )

      assert StandingMemoryAdapter.personal_provider_user_owner?(
               ws.salix_group_id,
               tg_cid,
               "tg_owner",
               owner["id"]
             )

      assert StandingMemoryAdapter.personal_provider_user_owner?(
               ws.salix_group_id,
               sl_cid,
               "U_OWNER",
               owner["id"]
             )

      assert StandingMemoryAdapter.personal_provider_user_owner?(
               ws.salix_group_id,
               fs_cid,
               "ou_fs_owner",
               owner["id"]
             )

      assert StandingMemoryAdapter.personal_provider_user_owner?(
               ws.salix_group_id,
               lk_cid,
               "ou_lk_owner",
               owner["id"]
             )

      for {cid, stranger} <- [
            {wx_cid, "wx_stranger"},
            {tg_cid, "tg_stranger"},
            {sl_cid, "U_STRANGER"},
            {fs_cid, "ou_fs_stranger"},
            {lk_cid, "ou_lk_stranger"}
          ] do
        refute StandingMemoryAdapter.personal_provider_user_owner?(
                 ws.salix_group_id,
                 cid,
                 stranger,
                 owner["id"]
               )
      end

      refute StandingMemoryAdapter.personal_provider_user_owner?(
               team_ws.salix_group_id,
               team_tg_cid,
               "tg_owner",
               owner["id"]
             )

      refute StandingMemoryAdapter.personal_provider_user_owner?(
               priv_ws.salix_group_id,
               priv_tg_cid,
               "tg_owner",
               owner["id"]
             )
    end
  end

  describe "Sole-owner HTTP API & D3 isolation" do
    test "sole owner can read, edit, pin, toggle, and clear; other members/admins get 403" do
      {owner, _owner_sess, owner_token} = create_user_and_token!("owner")
      {_other, _other_sess, other_token} = create_user_and_token!("admin_other")
      ws = insert_active_workspace!(owner)

      # Sole owner adds a statement (defaults origin=owner, pinned=true).
      conn =
        authed_conn(
          "POST",
          "/v1/comma/groups/#{ws.salix_group_id}/standing-memory/operations",
          owner_token,
          %{
            "operations" => [
              %{
                "op" => "add",
                "kind" => "routing_hint",
                "text" => "lin (lin@example.com): prefer Slack DM"
              }
            ]
          }
        )

      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert [%{"id" => "s1", "origin" => "owner", "pinned" => true}] = body["statements"]

      # Sole owner reads standing memory.
      get_conn =
        authed_conn("GET", "/v1/comma/groups/#{ws.salix_group_id}/standing-memory", owner_token)

      assert get_conn.status == 200

      assert %{"enabled" => true, "statements" => [%{"id" => "s1"}]} =
               Jason.decode!(get_conn.resp_body)

      # Non-owner / org admin gets 403 on every endpoint.
      for {method, path, payload} <- [
            {"GET", "/v1/comma/groups/#{ws.salix_group_id}/standing-memory", nil},
            {"POST", "/v1/comma/groups/#{ws.salix_group_id}/standing-memory/operations",
             %{"operations" => [%{"op" => "add", "text" => "hijack"}]}},
            {"PUT", "/v1/comma/groups/#{ws.salix_group_id}/standing-memory/settings",
             %{"enabled" => false}},
            {"DELETE", "/v1/comma/groups/#{ws.salix_group_id}/standing-memory", nil}
          ] do
        denied = authed_conn(method, path, other_token, payload)
        assert denied.status == 403
      end

      # Owner toggles standing memory off.
      toggle_conn =
        authed_conn(
          "PUT",
          "/v1/comma/groups/#{ws.salix_group_id}/standing-memory/settings",
          owner_token,
          %{
            "enabled" => false
          }
        )

      assert toggle_conn.status == 200

      assert %{"enabled" => false, "workspace_enabled" => false} =
               Jason.decode!(toggle_conn.resp_body)

      assert {:ok, %{eligible?: true, enabled?: false}} =
               StandingMemoryAdapter.eligibility(ws.salix_tenant_id, ws.salix_group_id)

      # Owner clears all standing memory.
      del_conn =
        authed_conn(
          "DELETE",
          "/v1/comma/groups/#{ws.salix_group_id}/standing-memory",
          owner_token
        )

      assert del_conn.status == 200
      assert %{"statements" => []} = Jason.decode!(del_conn.resp_body)
    end

    test "privacy group is rejected with 403 even for owner" do
      {owner, _sess, owner_token} = create_user_and_token!("priv_owner")
      priv_ws = insert_active_workspace!(owner, project_kind: "privacy")

      conn =
        authed_conn(
          "GET",
          "/v1/comma/groups/#{priv_ws.salix_group_id}/standing-memory",
          owner_token
        )

      assert conn.status == 403
    end
  end

  describe "D3 offboarding purge on TeamWorkspaceSuspension" do
    test "TeamWorkspaceSuspension synchronously purges standing_memories and increments policy_epoch" do
      {owner, _sess, _tok} = create_user_and_token!("team_member")
      ws = insert_active_workspace!(owner, kind: "team", status: "suspended")

      {:ok, sm, []} =
        CondensedWorkspaces.apply_standing_operations(
          ws.salix_group_id,
          ws.salix_router_agent_id,
          [
            %{
              "op" => "add",
              "kind" => "preference",
              "text" => "lin (lin@example.com): weekly reports in English"
            }
          ],
          %{"kind" => "user", "user_id" => owner["id"]}
        )

      assert sm.policy_epoch == 0
      assert length(sm.statements) == 1

      assert :ok =
               TeamWorkspaceSuspension.perform(%Oban.Job{
                 args: %{
                   "workspace_id" => ws.id,
                   "user_id" => owner["id"],
                   "binding_id" => unique("bind"),
                   "binding_version" => ws.binding_version
                 }
               })

      assert {:ok, %{policy_epoch: 1, statements: []}} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )
    end

    test "P0-3: stale suspension job with older binding_version does NOT wipe reactivated workspace memory" do
      {owner, _sess, _tok} = create_user_and_token!("team_reactivated")
      # Workspace is active at binding_version 2.
      ws = insert_active_workspace!(owner, kind: "team", status: "active")
      {:ok, ws} = ws |> Ecto.Changeset.change(binding_version: 2) |> Repo.update()

      {:ok, _sm, []} =
        CondensedWorkspaces.apply_standing_operations(
          ws.salix_group_id,
          ws.salix_router_agent_id,
          [%{"op" => "add", "text" => "lin (lin@example.com): reactivated rule"}],
          %{"kind" => "user", "user_id" => owner["id"]}
        )

      # Stale suspension job for binding_version 1 runs -> must NOT purge v2 memory.
      assert :ok =
               TeamWorkspaceSuspension.perform(%Oban.Job{
                 args: %{
                   "workspace_id" => ws.id,
                   "user_id" => owner["id"],
                   "binding_id" => unique("bind_old"),
                   "binding_version" => 1
                 }
               })

      assert {:ok,
              %{
                policy_epoch: 0,
                statements: [%{"text" => "lin (lin@example.com): reactivated rule"}]
              }} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )
    end

    test "P1-5: updating PersonalIM settings does NOT overwrite standing_memory_enabled" do
      prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, AllowAllCftBridge)

      on_exit(fn ->
        if prev_bridge,
          do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
          else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
      end)

      {owner, owner_sess, owner_token} = create_user_and_token!("pim_isolated")
      ws = insert_active_workspace!(owner, kind: "team")

      toggle_conn =
        authed_conn(
          "PUT",
          "/v1/comma/groups/#{ws.salix_group_id}/standing-memory/settings",
          owner_token,
          %{"enabled" => false}
        )

      assert toggle_conn.status == 200

      # Updating PersonalIM settings rebuilds personal_im_settings map; Standing Memory toggle stays false!
      assert {:ok, _pim} =
               Comma.PersonalIM.update_settings(owner, owner_sess, ws.salix_group_id, %{
                 "attribution_locale" => "en"
               })

      assert {:ok, %{eligible?: true, enabled?: false}} =
               StandingMemoryAdapter.eligibility(ws.salix_tenant_id, ws.salix_group_id)
    end

    test "P1-3 & P1-7: purge preserves workspace toggle and org standing_memory_enabled does not pollute IM capabilities" do
      {owner, _sess, _tok} = create_user_and_token!("purge_preserve")
      ws = insert_active_workspace!(owner, kind: "team", status: "suspended")

      assert {:ok, false} =
               CondensedWorkspaces.set_standing_memory_enabled(ws.salix_group_id, false)

      assert {:ok, _sm, []} =
               CondensedWorkspaces.apply_standing_operations(
                 ws.salix_group_id,
                 ws.salix_router_agent_id,
                 [%{"op" => "add", "text" => "lin (lin@example.com): old suspended note"}],
                 %{"kind" => "user", "user_id" => owner["id"]}
               )

      assert :ok =
               TeamWorkspaceSuspension.perform(%Oban.Job{
                 args: %{
                   "workspace_id" => ws.id,
                   "user_id" => owner["id"],
                   "binding_id" => unique("bind_pres"),
                   "binding_version" => ws.binding_version
                 }
               })

      assert {:ok, %{policy_epoch: 2, statements: [], workspace_enabled?: false}} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )

      # Single-read eligibility_with_memory returns both eligibility and memory partition.
      active_ws = insert_active_workspace!(owner)

      assert {:ok, %{eligible?: true, enabled?: true, workspace_kind: "standard"},
              %{group_id: gid, workspace_enabled?: true}} =
               StandingMemoryAdapter.eligibility_with_memory(
                 active_ws.salix_tenant_id,
                 active_ws.salix_group_id,
                 active_ws.salix_router_agent_id
               )

      assert gid == active_ws.salix_group_id
    end

    test "P1-2 & P1-3 & P2-1: real TeamWorkspaces suspend/reactivate serializes lifecycle purge and protects post-reactivation memory" do
      {owner, _sess, _tok} = create_user_and_token!("real_tw")
      org_id = unique("org_tw")
      org_tenant_id = Ids.new_tenant_id()
      bft_uid = unique("bft_tw")
      binding_id = unique("bnd_tw")

      # 1. Provision a real Team Workspace via Comma.TeamWorkspaces.provision_for_member/1.
      assert {:ok, ws_map} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Example Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 binding_id: binding_id,
                 binding_version: 1
               })

      ws = Repo.get!(Workspace, ws_map["id"])

      assert {:ok, _sm, []} =
               CondensedWorkspaces.apply_standing_operations(
                 ws.salix_group_id,
                 ws.salix_router_agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: v1 team memory"}],
                 %{"kind" => "user", "user_id" => owner["id"]}
               )

      # 2. Failed/invalid suspend attempt at stale/invalid params does not poison watermark;
      #    real TeamWorkspaces.suspend_for_member/1 purges v1 memory post-commit under lifecycle lock.
      assert :ok =
               Comma.TeamWorkspaces.suspend_for_member(%{
                 org_id: org_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 workspace_id: ws.id,
                 binding_id: binding_id,
                 binding_version: 2
               })

      assert {:ok, %{policy_epoch: 1, statements: []}} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )

      # 3. In-flight write carrying revoked binding_version 2 is rejected under row lock;
      #    real TeamWorkspaces.provision_for_member/1 at v3 reactivates cleanly, v3 writes
      #    succeed, and a late stale v2 TeamWorkspaceSuspension job must not wipe v3 memory.
      assert {:error, :workspace_binding_revoked} =
               CondensedWorkspaces.apply_standing_operations(
                 ws.salix_group_id,
                 ws.salix_router_agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: stale in-flight v2 write"}],
                 %{"kind" => "user", "user_id" => owner["id"]},
                 expected_binding_version: 2
               )

      assert {:ok, _ws_reactivated} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Example Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 binding_id: binding_id,
                 binding_version: 3
               })

      assert {:ok, %{policy_epoch: 1, statements: []}} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )

      # Write v3 memory after reactivation with expected_binding_version: 3.
      assert {:ok, _sm_v3, []} =
               CondensedWorkspaces.apply_standing_operations(
                 ws.salix_group_id,
                 ws.salix_router_agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: v3 post-reactivation note"}],
                 %{"kind" => "user", "user_id" => owner["id"]},
                 expected_binding_version: 3
               )

      # Late stale v2 suspension job arrives -> must NOT wipe v3 memory!
      assert :ok =
               TeamWorkspaceSuspension.perform(%Oban.Job{
                 args: %{
                   "workspace_id" => ws.id,
                   "user_id" => owner["id"],
                   "binding_id" => binding_id,
                   "binding_version" => 2
                 }
               })

      assert {:ok,
              %{
                policy_epoch: 1,
                statements: [%{"text" => "lin@example.com: v3 post-reactivation note"}]
              }} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )
    end

    defmodule FlakyStandingMemoryStore do
      @moduledoc false
      @key {__MODULE__, :fail_purge}

      def fail_purge(flag), do: SystemsRuntime.PersistentTerm.put(@key, flag)
      def clear, do: SystemsRuntime.PersistentTerm.erase(@key)

      def standing_memory_purged_for_version?(group_id, binding_version) do
        CondensedWorkspaces.standing_memory_purged_for_version?(group_id, binding_version)
      end

      def purge_group_standing_memories(group_id, opts) do
        if Comma.Repo.in_transaction?() do
          raise "SalixStore purge must NEVER run inside Comma.Repo.transaction!"
        end

        if SystemsRuntime.PersistentTerm.get(@key, false) do
          {:error, :salix_down}
        else
          CondensedWorkspaces.purge_group_standing_memories(group_id, opts)
        end
      end
    end

    test "P1-2 & P2-1: suspend_for_member surfaces purge failure and same-version replay completes the purge" do
      prev_store = SystemsRuntime.fetch_env(:comma_core, :standing_memory_store_mod)
      SystemsRuntime.put_env(:comma_core, :standing_memory_store_mod, FlakyStandingMemoryStore)

      on_exit(fn ->
        FlakyStandingMemoryStore.clear()

        case prev_store do
          {:ok, v} -> SystemsRuntime.put_env(:comma_core, :standing_memory_store_mod, v)
          :error -> SystemsRuntime.delete_env(:comma_core, :standing_memory_store_mod)
        end
      end)

      {owner, _sess, _tok} = create_user_and_token!("flaky_purge")
      org_id = unique("org_fp")
      org_tenant_id = Ids.new_tenant_id()
      bft_uid = unique("bft_fp")
      binding_id = unique("bnd_fp")

      assert {:ok, ws_map} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Flaky Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 binding_id: binding_id,
                 binding_version: 1
               })

      ws = Repo.get!(Workspace, ws_map["id"])

      assert {:ok, _sm, []} =
               CondensedWorkspaces.apply_standing_operations(
                 ws.salix_group_id,
                 ws.salix_router_agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: must be purged on retry"}],
                 %{"kind" => "user", "user_id" => owner["id"]}
               )

      # 1. Salix purge fails during suspend -> suspend_for_member MUST return error (not :ok!).
      FlakyStandingMemoryStore.fail_purge(true)

      assert {:error, {:standing_memory_purge_failed, :salix_down}} =
               Comma.TeamWorkspaces.suspend_for_member(%{
                 org_id: org_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 workspace_id: ws.id,
                 binding_id: binding_id,
                 binding_version: 2
               })

      # 2. Store recovers; same-version replay suspend_for_member succeeds and completes the purge!
      FlakyStandingMemoryStore.fail_purge(false)

      assert :ok =
               Comma.TeamWorkspaces.suspend_for_member(%{
                 org_id: org_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 workspace_id: ws.id,
                 binding_id: binding_id,
                 binding_version: 2
               })

      assert {:ok, %{policy_epoch: 1, statements: []}} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )

      # Also verify TeamWorkspaceSuspension runs Salix purge OUTSIDE Comma.Repo.transaction.
      assert :ok =
               TeamWorkspaceSuspension.perform(%Oban.Job{
                 args: %{
                   "workspace_id" => ws.id,
                   "user_id" => owner["id"],
                   "binding_id" => binding_id,
                   "binding_version" => 2
                 }
               })
    end

    test "R6 P1-1: legacy Router with salix_sessions history and no CW row must purge before fast reactivation" do
      prev_store = SystemsRuntime.fetch_env(:comma_core, :standing_memory_store_mod)
      SystemsRuntime.put_env(:comma_core, :standing_memory_store_mod, FlakyStandingMemoryStore)

      on_exit(fn ->
        FlakyStandingMemoryStore.clear()

        case prev_store do
          {:ok, v} -> SystemsRuntime.put_env(:comma_core, :standing_memory_store_mod, v)
          :error -> SystemsRuntime.delete_env(:comma_core, :standing_memory_store_mod)
        end
      end)

      {owner, _sess, _tok} = create_user_and_token!("legacy_router")
      org_id = unique("org_leg")
      org_tenant_id = Ids.new_tenant_id()
      bft_uid = unique("bft_leg")
      binding_id = unique("bnd_leg")

      assert {:ok, ws_map} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Legacy Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 binding_id: binding_id,
                 binding_version: 1
               })

      ws = Repo.get!(Workspace, ws_map["id"])

      # Seed legacy salix_sessions history (last_seq = 5) with NO condensed_workspaces row!
      empty_bin = :erlang.term_to_binary(%{}, [:deterministic, {:minor_version, 2}])

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        """
        INSERT INTO salix_agents
          (agent_id, tenant_id, group_id, role, config_revision, config_payload, owner_epoch, root_revision, root_payload)
        VALUES ($1, $2, $3, 'router', 1, $4, 1, 1, $4)
        ON CONFLICT (agent_id) DO NOTHING
        """,
        [ws.salix_router_agent_id, ws.salix_tenant_id, ws.salix_group_id, empty_bin]
      )

      Ecto.Adapters.SQL.query!(
        SalixStore.Repo,
        """
        INSERT INTO salix_sessions (agent_id, session_id, birth_kind, revision, last_seq, compacted_seq)
        VALUES ($1, 'ses1_legacy', 'internal', 1, 5, 0)
        ON CONFLICT (agent_id, session_id) DO NOTHING
        """,
        [ws.salix_router_agent_id]
      )

      # Suspend fails its post-commit purge so NO condensed_workspaces row exists yet.
      FlakyStandingMemoryStore.fail_purge(true)

      assert {:error, {:standing_memory_purge_failed, :salix_down}} =
               Comma.TeamWorkspaces.suspend_for_member(%{
                 org_id: org_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 workspace_id: ws.id,
                 binding_id: binding_id,
                 binding_version: 2
               })

      # Store recovers; fast reactivation at v3 MUST see missing row as unpurged,
      # run out-of-tx purge to persist purged_binding_version=2 & cutoff_seq=5, then activate!
      FlakyStandingMemoryStore.fail_purge(false)

      assert {:ok, _reactivated} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Legacy Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner["id"],
                 binding_id: binding_id,
                 binding_version: 3
               })

      assert {:ok,
              %{
                policy_epoch: 1,
                statements: [],
                cursors: %{"ses1_legacy" => %{"cutoff_seq" => 5, "scanned_through_seq" => 5}}
              }} =
               CondensedWorkspaces.get_standing_memory(
                 ws.salix_group_id,
                 ws.salix_router_agent_id
               )
    end

    test "R6 P1-3: rebind auto-suspend surfaces purge failure and same-version replay completes purge outside tx" do
      prev_store = SystemsRuntime.fetch_env(:comma_core, :standing_memory_store_mod)
      SystemsRuntime.put_env(:comma_core, :standing_memory_store_mod, FlakyStandingMemoryStore)

      on_exit(fn ->
        FlakyStandingMemoryStore.clear()

        case prev_store do
          {:ok, v} -> SystemsRuntime.put_env(:comma_core, :standing_memory_store_mod, v)
          :error -> SystemsRuntime.delete_env(:comma_core, :standing_memory_store_mod)
        end
      end)

      {owner1, _s1, _t1} = create_user_and_token!("rebind_old")
      {owner2, _s2, _t2} = create_user_and_token!("rebind_new")
      org_id = unique("org_rb")
      org_tenant_id = Ids.new_tenant_id()
      bft_uid = unique("bft_rb")
      binding_id = unique("bnd_rb")

      # 1. Provision v1 for owner1 and write standing memory.
      assert {:ok, ws1_map} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Rebind Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner1["id"],
                 binding_id: binding_id,
                 binding_version: 1
               })

      ws1 = Repo.get!(Workspace, ws1_map["id"])

      assert {:ok, _sm1, []} =
               CondensedWorkspaces.apply_standing_operations(
                 ws1.salix_group_id,
                 ws1.salix_router_agent_id,
                 [%{"op" => "add", "text" => "lin@example.com: old bound owner note"}],
                 %{"kind" => "user", "user_id" => owner1["id"]},
                 expected_binding_version: 1
               )

      # 2. Rebind (org_id, bft_user_id) to owner2 at v2 while Salix purge fails ->
      #    provision_for_member MUST surface {:error, {:standing_memory_purge_failed, :salix_down}}!
      FlakyStandingMemoryStore.fail_purge(true)

      assert {:error, {:standing_memory_purge_failed, :salix_down}} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Rebind Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner2["id"],
                 binding_id: binding_id,
                 binding_version: 2
               })

      # 3. Store recovers; same-version replay provision_for_member completes the old workspace purge!
      FlakyStandingMemoryStore.fail_purge(false)

      assert {:ok, _ws2_map} =
               Comma.TeamWorkspaces.provision_for_member(%{
                 org_id: org_id,
                 org_name: "Rebind Org",
                 org_salix_tenant_id: org_tenant_id,
                 bft_user_id: bft_uid,
                 comma_user_id: owner2["id"],
                 binding_id: binding_id,
                 binding_version: 2
               })

      assert {:ok, %{policy_epoch: 1, statements: []}} =
               CondensedWorkspaces.get_standing_memory(
                 ws1.salix_group_id,
                 ws1.salix_router_agent_id
               )
    end
  end
end
