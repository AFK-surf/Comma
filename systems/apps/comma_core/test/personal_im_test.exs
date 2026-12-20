defmodule Comma.PersonalIMTest do
  use SystemsClock.Case, async: false

  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.{Accounts, PersonalIM, Repo}

  defmodule FakeBridge do
    def member_im_policy(org_id) do
      case :persistent_term.get({__MODULE__, :policies}, %{}) |> Map.get(org_id) do
        nil ->
          {:ok, %{require_directory_email_match: false, personal_im_attribution_suffix: false}}

        {:error, _} = err ->
          err

        policy ->
          {:ok, policy}
      end
    end
  end

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    prev_bridge = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, FakeBridge)
    :persistent_term.put({FakeBridge, :policies}, %{})

    on_exit(fn ->
      :persistent_term.erase({FakeBridge, :policies})

      if prev_bridge,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_bridge),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  defp unique(prefix),
    do: "#{prefix}_#{SystemsRuntime.Proc.unique_integer([:positive])}"

  defp create_workspace(kind \\ "standard", org_id \\ nil) do
    {:ok, user} = Accounts.create_user(%{"email" => "#{unique("lin")}@example.com"})
    {:ok, session} = Accounts.create_session(user["id"])

    ws_id = unique("ws")
    tenant_id = unique("ten")
    group_id = "grp1_" <> unique("g")

    attrs = %{
      id: ws_id,
      owner_user_id: user["id"],
      salix_tenant_id: tenant_id,
      salix_group_id: group_id,
      group_generation: "gen1",
      salix_router_agent_id: unique("agt"),
      billing_owner_id: user["id"],
      kind: kind,
      org_id: org_id,
      name: "Lin Workspace",
      status: "active"
    }

    {:ok, ws} = %Workspace{} |> Workspace.changeset(attrs) |> Repo.insert()

    {:ok, _m} =
      %WorkspaceMembership{}
      |> WorkspaceMembership.changeset(%{
        workspace_id: ws.id,
        user_id: user["id"],
        role: "owner",
        status: "active"
      })
      |> Repo.insert()

    {user, session, ws}
  end

  test "settings validation, trusted_targets dedup & 50 limit, and org 3A override" do
    org_id = SystemsRuntime.Proc.uuid()
    {user, session, ws} = create_workspace("team", org_id)

    assert {:ok,
            %{
              "attribution_suffix_enabled" => false,
              "org_attribution_suffix_forced" => false,
              "effective_attribution_suffix" => false,
              "attribution_locale" => "zh_Hans",
              "trusted_targets" => []
            }} = PersonalIM.get_settings_for_group(user, session, ws.salix_group_id)

    # Org forces 3A suffix even when personal switch is false.
    :persistent_term.put({FakeBridge, :policies}, %{
      org_id => %{require_directory_email_match: false, personal_im_attribution_suffix: true}
    })

    assert {:ok,
            %{
              "attribution_suffix_enabled" => false,
              "org_attribution_suffix_forced" => true,
              "effective_attribution_suffix" => true
            }} = PersonalIM.get_settings_for_group(user, session, ws.salix_group_id)

    # Update personal settings with deduped trusted targets for both feishu and lark.
    assert {:ok, updated} =
             PersonalIM.update_settings(user, session, ws.salix_group_id, %{
               "attribution_suffix_enabled" => true,
               "attribution_locale" => "en",
               "trusted_targets" => [
                 %{
                   "provider" => "feishu",
                   "target_type" => "chat_id",
                   "target_id" => "oc_1",
                   "label" => "Team Chat"
                 },
                 %{
                   "provider" => "feishu",
                   "target_type" => "chat_id",
                   "target_id" => "oc_1",
                   "label" => "Duplicate"
                 },
                 %{
                   "provider" => "lark",
                   "target_type" => "open_id",
                   "target_id" => "ou_peer",
                   "label" => "Peer"
                 }
               ]
             })

    assert updated["attribution_locale"] == "en"
    assert length(updated["trusted_targets"]) == 2

    reloaded = Repo.get!(Workspace, ws.id)
    assert PersonalIM.trusted_target?(reloaded, "feishu", "chat_id", "oc_1")
    assert PersonalIM.trusted_target?(reloaded, "lark", "open_id", "ou_peer")
    refute PersonalIM.trusted_target?(reloaded, "lark", "chat_id", "oc_1")

    # Slack is now a supported provider; unknown providers / > 50 targets rejected.
    assert {:ok, slack_updated} =
             PersonalIM.update_settings(user, session, ws.salix_group_id, %{
               "trusted_targets" => [
                 %{
                   "provider" => "slack",
                   "target_type" => "chat_id",
                   "target_id" => "C0TEST123",
                   "label" => "#engineering"
                 }
               ]
             })

    assert length(slack_updated["trusted_targets"]) == 1

    assert PersonalIM.trusted_target?(
             Repo.get!(Workspace, ws.id),
             "slack",
             "chat_id",
             "C0TEST123"
           )

    assert {:error, {:bad_request, _}} =
             PersonalIM.update_settings(user, session, ws.salix_group_id, %{
               "trusted_targets" => [
                 %{"provider" => "discord", "target_type" => "chat_id", "target_id" => "C1"}
               ]
             })

    too_many =
      for i <- 1..51 do
        %{"provider" => "feishu", "target_type" => "chat_id", "target_id" => "oc_#{i}"}
      end

    assert {:error, {:bad_request, msg}} =
             PersonalIM.update_settings(user, session, ws.salix_group_id, %{
               "trusted_targets" => too_many
             })

    assert msg =~ "50"
  end

  test "immutable audit logging, read-only listing, and sole-owner enforcement" do
    org_id = SystemsRuntime.Proc.uuid()
    {user, session, ws} = create_workspace("team", org_id)
    {other_user, other_session, _other_ws} = create_workspace("team", SystemsRuntime.Proc.uuid())

    spec = %{
      "provider" => "feishu",
      "sender_open_id" => "ou_lin",
      "target_type" => "chat_id",
      "target_id" => "oc_audit",
      "reply_to_message_id" => nil,
      "reply_in_thread" => false,
      "text" => "Hello world",
      "attribution_applied" => true,
      "attribution_text" => "经 Comma 发送"
    }

    digest = PersonalIM.content_sha256(spec)
    assert byte_size(digest) == 64
    assert digest == PersonalIM.content_sha256(spec)
    refute digest == PersonalIM.content_sha256(Map.put(spec, "sender_open_id", "ou_other"))
    refute digest == PersonalIM.content_sha256(Map.put(spec, "reply_in_thread", true))

    # Team org policy RPC error fails closed in fetch_org_policy / get_settings_strict
    # for both :bft_subsystem_unavailable (real Erpc failure) and :timeout.
    team_org_id = SystemsRuntime.Proc.uuid()
    {_tuser, _tsess, team_ws} = create_workspace("team", team_org_id)

    for err <- [{:error, :bft_subsystem_unavailable}, {:error, :timeout}] do
      :persistent_term.put({FakeBridge, :policies}, %{team_org_id => err})
      assert {:error, :org_policy_unavailable} = PersonalIM.get_settings_strict(team_ws)
    end

    assert {:ok, row} =
             PersonalIM.record_send_audit(%{
               tenant_id: ws.salix_tenant_id,
               workspace_id: ws.id,
               group_id: ws.salix_group_id,
               actor_user_id: user["id"],
               sender_open_id: "ou_lin",
               provider: "feishu",
               target_type: "chat_id",
               target_id: "oc_audit",
               content_sha256: digest,
               attribution_applied: true,
               approval_mode: "card",
               request_id: "cap-1",
               status: "sent",
               provider_message_id: "om_1"
             })

    assert row.status == "sent"

    assert {:ok, [listed]} = PersonalIM.list_send_audits(user, session, ws.salix_group_id)
    assert listed["id"] == row.id
    assert listed["content_sha256"] == digest
    assert listed["provider_message_id"] == "om_1"

    # Non-owner cannot read settings or audits.
    assert {:error, _} =
             PersonalIM.get_settings_for_group(other_user, other_session, ws.salix_group_id)

    assert {:error, _} = PersonalIM.list_send_audits(other_user, other_session, ws.salix_group_id)

    # Adding a second active member turns it into a multi-member Workspace: even owner is refused!
    {:ok, _m2} =
      %WorkspaceMembership{}
      |> WorkspaceMembership.changeset(%{
        workspace_id: ws.id,
        user_id: other_user["id"],
        role: "member",
        status: "active"
      })
      |> Repo.insert()

    assert {:error, :forbidden} =
             PersonalIM.get_settings_for_group(user, session, ws.salix_group_id)

    assert {:error, :forbidden} = PersonalIM.list_send_audits(user, session, ws.salix_group_id)
  end

  test "remove_trusted_target/4 atomically removes a single entry, build_settings_view fails closed, and content_sha256 matches cross-language vectors" do
    org_id = SystemsRuntime.Proc.uuid()
    {user, session, ws} = create_workspace("team", org_id)

    assert {:ok, _} =
             PersonalIM.add_trusted_target(ws.id, %{
               "provider" => "feishu",
               "target_type" => "chat_id",
               "target_id" => "oc_keep",
               "label" => "Keep"
             })

    assert {:ok, _} =
             PersonalIM.add_trusted_target(ws.id, %{
               "provider" => "feishu",
               "target_type" => "chat_id",
               "target_id" => "oc_drop",
               "label" => "Drop"
             })

    assert {:ok, after_remove} =
             PersonalIM.remove_trusted_target(user, session, ws.salix_group_id, %{
               "provider" => "feishu",
               "target_type" => "chat_id",
               "target_id" => "oc_drop"
             })

    assert Enum.map(after_remove["trusted_targets"], & &1["target_id"]) == ["oc_keep"]

    # Fail closed when org policy RPC is unreachable.
    :persistent_term.put({FakeBridge, :policies}, %{org_id => {:error, :bft_down}})

    assert {:ok, unavailable_view} =
             PersonalIM.get_settings_for_group(user, session, ws.salix_group_id)

    assert unavailable_view["org_attribution_suffix_forced"] == true
    assert unavailable_view["effective_attribution_suffix"] == true
    assert unavailable_view["org_policy_unavailable"] == true

    # Deterministic SHA-256 vector for server-side content_sha256/1.
    assert PersonalIM.content_sha256(%{
             "provider" => "feishu",
             "sender_open_id" => "ou_1",
             "target_type" => "chat_id",
             "target_id" => "oc_1",
             "reply_to_message_id" => nil,
             "reply_in_thread" => false,
             "text" => "use \\ucafe or \\u00e9",
             "attribution_applied" => false,
             "attribution_text" => nil
           }) == "412c5b5e1a47e70f64f210652d5b1416272a7d622af53c9aa3ec9290486c2636"

    assert PersonalIM.content_sha256(%{
             "provider" => "feishu",
             "sender_open_id" => "ou_1",
             "target_type" => "chat_id",
             "target_id" => "oc_1",
             "reply_to_message_id" => nil,
             "reply_in_thread" => false,
             "text" => "line1\tcol2\r\n\"quoted\" \\ 汉字 🚀",
             "attribution_applied" => true,
             "attribution_text" => "经 Comma 发送"
           }) == "10606b5e5f1dca421c195dcea06ba40d50db346fa027e4b37a2e9ece0e244965"
  end

  test "personal Workspaces reject settings/audit APIs and allow direct audit" do
    for kind <- ["standard", "guest"] do
      {user, session, ws} = create_workspace(kind)

      assert {:ok, %Workspace{id: ws_id}} =
               PersonalIM.authorize_sole_owner(user, session, ws.salix_group_id)

      assert ws_id == ws.id

      assert {:error, :forbidden} =
               PersonalIM.get_settings_for_group(user, session, ws.salix_group_id)

      assert {:error, :forbidden} =
               PersonalIM.update_settings(user, session, ws.salix_group_id, %{
                 "attribution_locale" => "en"
               })

      assert {:error, :forbidden} =
               PersonalIM.remove_trusted_target(user, session, ws.salix_group_id, %{
                 "provider" => "feishu",
                 "target_type" => "chat_id",
                 "target_id" => "oc_1"
               })

      assert {:error, :forbidden} =
               PersonalIM.list_send_audits(user, session, ws.salix_group_id)

      assert {:ok, row} =
               PersonalIM.record_send_audit(%{
                 tenant_id: ws.salix_tenant_id,
                 workspace_id: ws.id,
                 group_id: ws.salix_group_id,
                 actor_user_id: user["id"],
                 sender_open_id: "ou_lin",
                 provider: "feishu",
                 target_type: "chat_id",
                 target_id: "oc_direct_#{kind}",
                 content_sha256: String.duplicate("a", 64),
                 attribution_applied: false,
                 approval_mode: "direct",
                 status: "sent",
                 provider_message_id: "om_direct_#{kind}"
               })

      assert row.approval_mode == "direct"
      assert row.attribution_applied == false
    end
  end
end
