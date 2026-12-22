defmodule CommaWeb.ProactiveRoutineSourcesTest do
  use Comma.DataCase, async: false

  alias Comma.Data.MemberSourceState
  alias CommaWeb.ProactiveNotebook
  alias Salix.Control.{Groups, OAuthBindings, Tenants}

  defmodule PolicyStub do
    def get_by_group(group_id) do
      case :persistent_term.get({__MODULE__, :workspace, group_id}, :not_found) do
        :not_found -> {:error, :not_found}
        ws -> {:ok, ws}
      end
    end

    def member_im_policy(org_id) do
      case :persistent_term.get({__MODULE__, :policy, org_id}, :missing) do
        :missing -> {:error, :unavailable}
        policy -> {:ok, policy}
      end
    end
  end

  setup do
    prev_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_ws_mod = SystemsRuntime.get_env(:salix_agent, :workspaces_mod)
    prev_cft_mod = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    assert {:ok, tenant} = Tenants.create(%{"name" => "Routine sources test"})
    assert {:ok, group} = Groups.create(%{"name" => "Routine sources test"}, tenant["tenant_id"])

    on_exit(fn ->
      for key <- [:workspace, :policy] do
        :persistent_term.erase({PolicyStub, key, group["group_id"]})
      end

      :persistent_term.erase({PolicyStub, :policy, "org_routine_test"})

      if prev_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)

      if prev_ws_mod,
        do: SystemsRuntime.put_env(:salix_agent, :workspaces_mod, prev_ws_mod),
        else: SystemsRuntime.delete_env(:salix_agent, :workspaces_mod)

      if prev_cft_mod,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, prev_cft_mod),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    owner = "usr_routine_owner"

    %{
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      owner: owner,
      owner_principal: SalixAgent.Principal.encode!({:comma_user, owner}),
      other_principal: SalixAgent.Principal.encode!({:comma_user, "usr_other"}),
      workspace: %{
        "id" => "wsp-routine-test",
        "owner_user_id" => owner,
        "salix_tenant_id" => tenant["tenant_id"],
        "default_group_id" => group["group_id"],
        "members" => [%{"user_id" => owner}]
      }
    }
  end

  defp put_conn!(ctx, provider, alias_name, attrs) do
    conn_id = "#{ctx.group_id}-#{provider}-#{alias_name}"

    :ok =
      SalixStore.OAuth.put(
        conn_id,
        Map.merge(
          %{
            "connection_id" => conn_id,
            "tenant" => ctx.tenant_id,
            "provider" => provider,
            "access_token" => "tok",
            "status" => "active"
          },
          attrs
        )
      )

    {:ok, binding, nil} =
      OAuthBindings.put(ctx.tenant_id, ctx.group_id, provider, alias_name, conn_id)

    binding
  end

  defp by_provider(rows), do: Map.new(rows, &{&1["provider"], &1})

  test "reports missing, alias_mismatch, connected, reconnect, and disabled symmetrically", ctx do
    # Initial: every provider is missing (none silently omitted).
    initial = by_provider(ProactiveNotebook.routine_sources(ctx.workspace, ctx.owner, []))

    for provider <- ~w(github linear notion slack feishu lark) do
      assert initial[provider]["status"] == "missing"
    end

    assert initial["feishu"]["expected_alias"] == "feishu-member"
    assert initial["lark"]["expected_alias"] == "lark-member"
    assert initial["slack"]["expected_alias"] == "slack"

    # Non-canonical personal feishu/lark bindings surface alias_mismatch with found_aliases.
    put_conn!(ctx, "feishu", "feishu", %{"owner" => ctx.owner_principal})
    put_conn!(ctx, "lark", "lark-alt", %{"owner" => ctx.owner_principal})
    # Foreign owner binding must never leak into this owner's status.
    put_conn!(ctx, "github", "github-other", %{"owner" => ctx.other_principal})

    # Canonical slack active + MemberSourceState reconnect warning.
    put_conn!(ctx, "slack", "slack", %{"owner" => ctx.owner_principal})
    # Canonical linear revoked.
    put_conn!(ctx, "linear", "linear", %{
      "owner" => ctx.owner_principal,
      "status" => "reauthorization_required"
    })

    # Canonical notion disabled.
    notion_binding = put_conn!(ctx, "notion", "notion", %{"owner" => ctx.owner_principal})

    assert {:ok, _} =
             OAuthBindings.update(ctx.group_id, notion_binding["binding_id"], %{
               "enabled" => false
             })

    now = ~U[2026-12-22 06:00:00Z]

    states = [
      %MemberSourceState{
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        collected_at: DateTime.add(now, -3600, :second),
        attempted_at: now,
        failure: %{"class" => "reconnect"}
      }
    ]

    result = by_provider(ProactiveNotebook.routine_sources(ctx.workspace, ctx.owner, states))

    assert result["feishu"]["status"] == "alias_mismatch"
    assert result["feishu"]["found_aliases"] == ["feishu"]
    assert result["lark"]["status"] == "alias_mismatch"
    assert result["lark"]["found_aliases"] == ["lark-alt"]
    assert result["github"]["status"] == "missing"
    assert result["slack"]["status"] == "reconnect"
    assert result["slack"]["reason"] == "reconnect"
    assert result["linear"]["status"] == "reconnect"
    assert result["linear"]["reason"] == "reauthorization_required"
    assert result["notion"]["status"] == "disabled"
    assert result["notion"]["reason"] == "binding_disabled"

    # Adding canonical feishu-member and lark-member transitions both to connected.
    put_conn!(ctx, "feishu", "feishu-member", %{"owner" => ctx.owner_principal})
    put_conn!(ctx, "lark", "lark-member", %{"owner" => ctx.owner_principal})
    # Shared feishu/lark binding never satisfies member_only? on its own.
    connected = by_provider(ProactiveNotebook.routine_sources(ctx.workspace, ctx.owner, []))
    assert connected["feishu"]["status"] == "connected"
    assert connected["lark"]["status"] == "connected"
    refute Map.has_key?(connected["feishu"], "found_aliases")
  end

  test "honors Team Workspace org policy disabling im_read or routine for feishu and lark", ctx do
    put_conn!(ctx, "feishu", "feishu-member", %{"owner" => ctx.owner_principal})
    put_conn!(ctx, "lark", "lark-member", %{"owner" => ctx.owner_principal})

    SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PolicyStub)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, PolicyStub)

    :persistent_term.put(
      {PolicyStub, :workspace, ctx.group_id},
      %{"kind" => "team", "org_id" => "org_routine_test"}
    )

    :persistent_term.put(
      {PolicyStub, :policy, "org_routine_test"},
      %{
        require_directory_email_match: false,
        personal_im_attribution_suffix: false,
        disabled_personal_im_capabilities: ["im_read"]
      }
    )

    partial = by_provider(ProactiveNotebook.routine_sources(ctx.workspace, ctx.owner, []))
    assert partial["feishu"]["status"] == "connected"
    assert partial["feishu"]["im_read_disabled"] == true
    assert partial["lark"]["status"] == "connected"
    assert partial["lark"]["im_read_disabled"] == true

    :persistent_term.put(
      {PolicyStub, :policy, "org_routine_test"},
      %{
        require_directory_email_match: false,
        personal_im_attribution_suffix: false,
        disabled_personal_im_capabilities: ["im_read", "calendar"]
      }
    )

    blocked = by_provider(ProactiveNotebook.routine_sources(ctx.workspace, ctx.owner, []))
    assert blocked["feishu"]["status"] == "disabled"
    assert blocked["feishu"]["reason"] == "org_policy"
    assert blocked["lark"]["status"] == "disabled"
    assert blocked["lark"]["reason"] == "org_policy"
  end
end
