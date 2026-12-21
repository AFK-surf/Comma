defmodule SalixStore.OAuth.LarkSuite.CapabilityPolicyAndHealthTest do
  use ExUnit.Case, async: false

  alias SalixStore.OAuth.LarkSuite.{AppScopes, OrgPolicy, ScopeCatalog}

  setup do
    AppScopes.create_cache()
    AppScopes.reset_cache()
    prev_fn = SystemsRuntime.get_env(:salix_store, :lark_app_scopes_fn)

    on_exit(fn ->
      AppScopes.reset_cache()

      if is_nil(prev_fn),
        do: SystemsRuntime.delete_env(:salix_store, :lark_app_scopes_fn),
        else: SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, prev_fn)
    end)

    :ok
  end

  test "disabled_only_scopes/1 excludes offline_access and scopes shared with enabled capabilities" do
    # `im_speak` scopes are exclusive to `im_speak`.
    assert Enum.sort(ScopeCatalog.disabled_only_scopes(["im_speak"])) ==
             ["im:message", "im:message.send_as_user"]

    # `routine` shares `im:chat:read`, `im:message.group_msg:get_as_user`,
    # `im:message.p2p_msg:get_as_user` with `im_read` and `calendar:calendar.event:read` with `calendar`.
    routine_only = ScopeCatalog.disabled_only_scopes(["routine"])
    refute "offline_access" in routine_only
    refute "im:chat:read" in routine_only
    refute "calendar:calendar.event:read" in routine_only
    assert "search:message" in routine_only

    # Even if every controllable capability is disabled, `offline_access` is never stripped.
    all_disabled = ScopeCatalog.disabled_only_scopes(ScopeCatalog.capabilities())
    refute "offline_access" in all_disabled
  end

  test "diagnose_app_scopes/3 computes per-capability status, directory lookup, and batch-import JSON" do
    all_user =
      ScopeCatalog.capabilities()
      |> Enum.flat_map(fn cap ->
        {:ok, scopes} = ScopeCatalog.capability_scopes(cap)
        scopes
      end)
      |> MapSet.new()

    # All enabled scopes present + tenant directory lookup present -> all_ok, nil JSON
    ok_diag =
      ScopeCatalog.diagnose_app_scopes(
        all_user,
        MapSet.new(["contact:user.id:readonly"]),
        disabled_capabilities: [],
        require_directory_email_match: true
      )

    assert ok_diag.all_ok == true
    assert ok_diag.missing_batch_import_json == nil

    assert ok_diag.directory_lookup == %{
             scope: "contact:user.id:readonly",
             granted: true,
             required_by_policy: true
           }

    assert Enum.all?(ok_diag.capabilities, &(&1.status == "ok" and &1.enabled == true))

    # Drop `im_speak` scopes and `docs_write` scopes, disable `docs_write`, drop tenant dir lookup
    partial_user =
      all_user
      |> MapSet.delete("im:message")
      |> MapSet.delete("im:message.send_as_user")
      |> MapSet.delete("docx:document")

    diag =
      ScopeCatalog.diagnose_app_scopes(
        partial_user,
        MapSet.new(),
        disabled_capabilities: ["docs_write"],
        require_directory_email_match: false
      )

    assert diag.all_ok == false
    assert diag.directory_lookup.granted == false

    im_speak = Enum.find(diag.capabilities, &(&1.id == "im_speak"))
    assert im_speak.status == "missing"
    assert im_speak.granted_count == 0
    assert im_speak.required_count == 2

    docs_write = Enum.find(diag.capabilities, &(&1.id == "docs_write"))
    assert docs_write.status == "disabled"
    assert docs_write.enabled == false

    decoded = Jason.decode!(diag.missing_batch_import_json)
    assert decoded["scopes"]["tenant"] == ["contact:user.id:readonly"]
    # `docx:document` is NOT included because `docs_write` is disabled!
    assert decoded["scopes"]["user"] == ["im:message", "im:message.send_as_user"]
  end

  test "fetch_app_scopes/3 supports refresh: true and keeps fetch_user_scopes/2 backwards-compatible" do
    counter = :atomics.new(1, [])

    SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn _provider, _app ->
      n = :atomics.add_get(counter, 1, 1)

      if n == 1 do
        {:ok, %{user: ["im:chat:read"], tenant: ["contact:user.id:readonly"]}}
      else
        {:ok, %{user: ["im:chat:read", "im:message"], tenant: ["contact:user.id:readonly"]}}
      end
    end)

    app = %{"client_id" => "cli_test", "client_secret" => "sec_test"}

    assert {:ok, %{user: u1, tenant: t1}} = AppScopes.fetch_app_scopes("feishu", app)
    assert MapSet.member?(u1, "im:chat:read")
    assert MapSet.member?(t1, "contact:user.id:readonly")
    assert :atomics.get(counter, 1) == 1

    # Cached hit
    assert {:ok, u_cached} = AppScopes.fetch_user_scopes("feishu", app)
    assert MapSet.equal?(u_cached, u1)
    assert :atomics.get(counter, 1) == 1

    # refresh: true bypasses and refreshes cache
    assert {:ok, %{user: u2}} = AppScopes.fetch_app_scopes("feishu", app, refresh: true)
    assert MapSet.member?(u2, "im:message")
    assert :atomics.get(counter, 1) == 2
  end

  test "resolve_and_negotiate/3 enforces disabled_capabilities on explicit and default flows" do
    app = %{"client_id" => "cli_test", "client_secret" => "sec_test"}

    SystemsRuntime.put_env(:salix_store, :lark_app_scopes_fn, fn _provider, _app ->
      {:ok, ScopeCatalog.desired_default_user_scopes()}
    end)

    # Explicit disabled capability -> precondition_failed
    assert {:error, {:precondition_failed, msg}} =
             AppScopes.resolve_and_negotiate("feishu", app,
               capabilities: ["im_speak"],
               disabled_capabilities: ["im_speak"]
             )

    assert msg =~ "im_speak"

    # Explicit disabled-only scope -> precondition_failed
    assert {:error, {:precondition_failed, msg2}} =
             AppScopes.resolve_and_negotiate("lark", app,
               scopes: ["im:message.send_as_user"],
               disabled_capabilities: ["im_speak"]
             )

    assert msg2 =~ "im_speak"

    # Default sign-in strips disabled-only scopes while keeping offline_access
    assert {:ok, %{effective: effective}} =
             AppScopes.resolve_and_negotiate("feishu", app, disabled_capabilities: ["im_speak"])

    assert "offline_access" in effective
    refute "im:message" in effective
    refute "im:message.send_as_user" in effective
    assert "docx:document:readonly" in effective
  end

  test "OrgPolicy.path_capability/2 maps /open-apis/ prefixes accurately" do
    assert OrgPolicy.path_capability("GET", "/open-apis/im/v1/chats") == "im_read"
    assert OrgPolicy.path_capability("POST", "/open-apis/search/v2/message") == "im_read"
    assert OrgPolicy.path_capability("GET", "/open-apis/bitable/v1/apps/x") == "tables_read"

    assert OrgPolicy.path_capability("GET", "/open-apis/sheets/v3/spreadsheets/x") ==
             "tables_read"

    assert OrgPolicy.path_capability("GET", "/open-apis/vc/v1/meetings/x") == "meetings_read"

    assert OrgPolicy.path_capability("GET", "/open-apis/minutes/v1/minutes/x") ==
             "meetings_read"

    assert OrgPolicy.path_capability("GET", "/open-apis/calendar/v4/calendars") == "calendar"
    assert OrgPolicy.path_capability("GET", "/open-apis/contact/v3/users") == "directory_read"

    assert OrgPolicy.path_capability("POST", "/open-apis/directory/v1/employees") ==
             "directory_read"

    assert OrgPolicy.path_capability("GET", "/open-apis/docx/v1/documents/abc") == "docs_read"
    assert OrgPolicy.path_capability("HEAD", "/open-apis/drive/v1/files") == "docs_read"

    assert OrgPolicy.path_capability("POST", "/open-apis/docx/v1/documents/abc/blocks") ==
             "docs_write"

    assert OrgPolicy.path_capability("PATCH", "/open-apis/wiki/v2/spaces/x") == "docs_write"
    assert OrgPolicy.path_capability("GET", "/open-apis/authen/v1/user_info") == :core

    assert OrgPolicy.path_capability("POST", "/open-apis/search/v2/doc_wiki/search") ==
             "docs_read"

    assert OrgPolicy.path_capability("GET", "/open-apis/suite/docs-api/meta") == "docs_read"
    assert OrgPolicy.path_capability("GET", "/open-apis/unknown/v1/resource") == nil
    assert OrgPolicy.path_capability("POST", "/open-apis/im/v1/messages") == "im_speak"
    assert OrgPolicy.path_capability("PUT", "/open-apis/im/v1/messages/om_1") == "im_speak"
    assert OrgPolicy.path_capability("POST", "/open-apis/message/v4/batch_send") == "im_speak"
    assert OrgPolicy.path_capability("GET", "/open-apis/message/v4/read_users") == "im_read"

    assert OrgPolicy.path_capability("POST", "/open-apis/vc/v1/meetings/x/message") == "im_speak"

    assert OrgPolicy.path_capability("GET", "/open-apis/vc/v1/meetings/x/message") ==
             "meetings_read"

    assert OrgPolicy.path_capability("POST", "/open-apis/im/v1/messages;bypass") == nil
    assert OrgPolicy.path_capability("POST", "/open-apis/im/v1/messages?x=1") == nil
    assert OrgPolicy.path_capability("POST", "/open-apis/im/v1/messages#frag") == nil
  end

  test "OrgPolicy enforces IM send gates, Slack RPC classification, and scope detection" do
    empty_policy = %{
      require_directory_email_match: false,
      personal_im_attribution_suffix: false,
      disabled_personal_im_capabilities: []
    }

    no_speak_policy = %{empty_policy | disabled_personal_im_capabilities: ["im_speak"]}
    no_read_policy = %{empty_policy | disabled_personal_im_capabilities: ["im_read"]}

    assert :ok = OrgPolicy.check_member_path(empty_policy, "GET", "/open-apis/im/v1/chats")

    assert {:error, :im_send_requires_personal_im_tool} =
             OrgPolicy.check_member_path(empty_policy, "POST", "/open-apis/im/v1/messages")

    assert {:error, {:capability_disabled, "im_speak"}} =
             OrgPolicy.check_member_path(no_speak_policy, "POST", "/open-apis/im/v1/messages")

    assert {:error, :invalid_member_path} =
             OrgPolicy.check_member_path(empty_policy, "POST", "/open-apis/im/v1/messages;x")

    assert :ok =
             OrgPolicy.check_slack_member_path(
               empty_policy,
               "GET",
               "slack.com",
               "/api/conversations.history"
             )

    assert :ok =
             OrgPolicy.check_slack_member_path(
               empty_policy,
               "GET",
               "slack.com",
               "/api/chat.getPermalink"
             )

    assert {:error, :im_send_requires_personal_im_tool} =
             OrgPolicy.check_slack_member_path(
               empty_policy,
               "POST",
               "slack.com",
               "/api/chat.getPermalink"
             )

    assert {:error, :im_send_requires_personal_im_tool} =
             OrgPolicy.check_slack_member_path(
               empty_policy,
               "GET",
               "slack.com",
               "/api/chat.postMessage"
             )

    assert {:error, {:capability_disabled, "im_speak"}} =
             OrgPolicy.check_slack_member_path(
               no_speak_policy,
               "POST",
               "slack.com",
               "/api/chat.postMessage"
             )

    assert {:error, {:capability_disabled, "im_read"}} =
             OrgPolicy.check_slack_member_path(
               no_read_policy,
               "GET",
               "slack.com",
               "/api/conversations.history"
             )

    assert :ok =
             OrgPolicy.check_slack_member_path(
               no_read_policy,
               "POST",
               "slack.com",
               "/api/auth.test"
             )

    assert :ok =
             OrgPolicy.check_slack_member_path(
               empty_policy,
               "GET",
               "files.slack.com",
               "/files-pri/T1/f.png"
             )

    assert {:error, :im_send_requires_personal_im_tool} =
             OrgPolicy.check_slack_member_path(
               empty_policy,
               "POST",
               "files.slack.com",
               "/files-pri/T1/f.png"
             )

    assert OrgPolicy.has_member_im_send_scope?("feishu", %{"scopes" => "im:message.send_as_user"})
    assert OrgPolicy.has_member_im_send_scope?("lark", %{"scopes" => ["im:message"]})
    refute OrgPolicy.has_member_im_send_scope?("feishu", %{"scopes" => ["im:message:readonly"]})
    assert OrgPolicy.has_member_im_send_scope?("slack", %{"scopes" => "channels:read,chat:write"})
    assert OrgPolicy.has_member_im_send_scope?("slack", %{"scopes" => ["reactions:write"]})
    refute OrgPolicy.has_member_im_send_scope?("slack", %{"scopes" => ["channels:read"]})
  end

  defmodule UnexpectedShapeWorkspaces do
    def get_by_group("grp_unexpected"), do: :unexpected_atom
    def get_by_group("grp_team_missing_org"), do: {:ok, %{"kind" => "team"}}
    def get_by_group("grp_personal"), do: {:ok, %{"kind" => "personal"}}
    def get_by_group(_), do: {:error, :not_found}
  end

  test "OrgPolicy.for_group/1 fails closed on unexpected return shapes and team workspaces missing org_id" do
    prev_ws = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, UnexpectedShapeWorkspaces)

    on_exit(fn ->
      if is_nil(prev_ws),
        do: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod),
        else: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws)
    end)

    assert {:error, :org_policy_unavailable} = OrgPolicy.for_group("grp_unexpected")
    assert {:error, :org_policy_unavailable} = OrgPolicy.for_group("grp_team_missing_org")
    assert {:ok, :not_team} = OrgPolicy.for_group("grp_personal")
    assert {:ok, :not_team} = OrgPolicy.for_group("grp_missing")

    assert {:error, :directory_email_verification_required} =
             OrgPolicy.check_member_connection("grp_unexpected", nil)

    assert {:error, :directory_email_verification_required} =
             OrgPolicy.check_member_connection("grp_unexpected", %{
               "verification_method" => "browser_oauth"
             })

    assert {:error, :org_policy_unavailable} =
             OrgPolicy.check_member_connection("grp_unexpected", %{
               "verification_method" => "device_directory_email"
             })
  end
end
