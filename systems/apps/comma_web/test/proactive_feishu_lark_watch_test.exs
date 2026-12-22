defmodule CommaWeb.ProactiveFeishuLarkWatchTest do
  use Comma.DataCase, async: false

  alias CommaWeb.{Proactive, ProactiveCheck, ProactiveWatch}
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

    assert {:ok, tenant} = Tenants.create(%{"name" => "Feishu Lark Watch Test"})

    assert {:ok, group} =
             Groups.create(%{"name" => "Feishu Lark Watch Test"}, tenant["tenant_id"])

    on_exit(fn ->
      :persistent_term.erase({PolicyStub, :workspace, group["group_id"]})
      :persistent_term.erase({PolicyStub, :policy, "org_fl_watch_test"})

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

    owner = "usr_fl_watch_owner"

    %{
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      owner: owner,
      owner_principal: SalixAgent.Principal.encode!({:comma_user, owner}),
      other_principal: SalixAgent.Principal.encode!({:comma_user, "usr_fl_other"}),
      workspace: %{
        "id" => "wsp-fl-watch",
        "owner_user_id" => owner,
        "salix_tenant_id" => tenant["tenant_id"],
        "default_group_id" => group["group_id"],
        "members" => [%{"user_id" => owner}]
      }
    }
  end

  defp put_conn!(ctx, provider, alias_name, owner_principal) do
    conn_id = "#{ctx.group_id}-#{provider}-#{alias_name}"

    :ok =
      SalixStore.OAuth.put(
        conn_id,
        %{
          "connection_id" => conn_id,
          "tenant" => ctx.tenant_id,
          "provider" => provider,
          "owner" => owner_principal,
          "access_token" => "tok",
          "status" => "active",
          "metadata" => %{
            "metadata" => %{"open_id" => "ou_me_123", "tenant_key" => "tk_org_123"}
          }
        }
      )

    {:ok, binding, nil} =
      OAuthBindings.put(ctx.tenant_id, ctx.group_id, provider, alias_name, conn_id)

    binding
  end

  for {provider, label, domain} <- [
        {"feishu", "Feishu", "feishu.cn"},
        {"lark", "Lark", "larksuite.com"}
      ] do
    @provider provider
    @label label
    @domain domain

    test "#{provider}: watch source_binding pins #{provider}-member, enforces bounds and org policy",
         ctx do
      alias_name = "#{@provider}-member"
      history_tool = "im_api.#{@provider}.get_chat_history"
      thread_tool = "im_api.#{@provider}.get_thread_replies"
      message_tool = "im_api.#{@provider}.get_message"

      history_spec = %{
        "tool" => history_tool,
        "arguments" => %{"connect_id" => alias_name, "chat_id" => "oc_group1", "page_size" => 20}
      }

      # Only a canonical <provider>-member binding works (provider-name alias never satisfies).
      put_conn!(ctx, @provider, @provider, ctx.owner_principal)

      assert {:error, :consented_source_required} =
               ProactiveWatch.source_binding(history_spec, ctx.workspace, ctx.owner)

      # Canonical binding owned by another user fails closed.
      other_binding = put_conn!(ctx, @provider, alias_name, ctx.other_principal)

      assert {:error, :consented_source_required} =
               ProactiveWatch.source_binding(history_spec, ctx.workspace, ctx.owner)

      assert :ok = OAuthBindings.delete(ctx.group_id, other_binding["binding_id"])

      # Canonical owner binding succeeds for all 3 bounded read ops.
      canonical = put_conn!(ctx, @provider, alias_name, ctx.owner_principal)

      assert {:ok, watch_binding} =
               ProactiveWatch.source_binding(history_spec, ctx.workspace, ctx.owner)

      assert watch_binding["kind"] == "managed_oauth"
      assert watch_binding["toolkit"] == @provider
      assert watch_binding["binding_id"] == canonical["binding_id"]
      assert watch_binding["connection_id"] == canonical["connection_id"]
      assert :ok = ProactiveWatch.current_consent(watch_binding)

      assert {:ok, _} =
               ProactiveWatch.source_binding(
                 %{
                   "tool" => thread_tool,
                   "arguments" => %{"connect_id" => alias_name, "thread_id" => "omt_123"}
                 },
                 ctx.workspace,
                 ctx.owner
               )

      assert {:ok, _} =
               ProactiveWatch.source_binding(
                 %{
                   "tool" => message_tool,
                   "arguments" => %{"connect_id" => alias_name, "message_id" => "om_123"}
                 },
                 ctx.workspace,
                 ctx.owner
               )

      # Rejects unsupported op, wrong connect_id, non-oc chat_id, and unbounded page_size.
      assert {:error, :proactive_source_required} =
               ProactiveWatch.source_binding(
                 %{
                   "tool" => "im_api.#{@provider}.search_messages",
                   "arguments" => %{"connect_id" => alias_name, "query" => "hi"}
                 },
                 ctx.workspace,
                 ctx.owner
               )

      assert {:error, :proactive_source_required} =
               ProactiveWatch.source_binding(
                 put_in(history_spec, ["arguments", "connect_id"], @provider),
                 ctx.workspace,
                 ctx.owner
               )

      assert {:error, :proactive_source_required} =
               ProactiveWatch.source_binding(
                 put_in(history_spec, ["arguments", "chat_id"], "invalid_chat"),
                 ctx.workspace,
                 ctx.owner
               )

      assert {:error, :proactive_source_required} =
               ProactiveWatch.source_binding(
                 put_in(history_spec, ["arguments", "page_size"], 21),
                 ctx.workspace,
                 ctx.owner
               )

      # Team org policy disabling im_read blocks both source_binding and current_consent.
      SystemsRuntime.put_env(:salix_agent, :workspaces_mod, PolicyStub)
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, PolicyStub)

      :persistent_term.put(
        {PolicyStub, :workspace, ctx.group_id},
        %{"kind" => "team", "org_id" => "org_fl_watch_test"}
      )

      :persistent_term.put(
        {PolicyStub, :policy, "org_fl_watch_test"},
        %{
          require_directory_email_match: false,
          personal_im_attribution_suffix: false,
          disabled_personal_im_capabilities: ["im_read"]
        }
      )

      assert {:error, :consented_source_required} =
               ProactiveWatch.source_binding(history_spec, ctx.workspace, ctx.owner)

      assert {:error, :proactive_source_revoked} =
               ProactiveWatch.current_consent(watch_binding)

      # Metadata helpers: provider label, source_account, tail-preserving projection.
      assert ProactiveWatch.provider(history_spec) == @label
      assert Proactive.source_account(history_spec) == alias_name

      long_tail = String.duplicate("x", 3_500) <> "LATEST_REPLY_MARKER"
      row = %{"config" => %{"comma_proactive" => watch_binding, "source" => history_spec}}

      projected =
        row
        |> ProactiveWatch.project_result(history_tool, long_tail)
        |> Jason.decode!()

      assert projected["text"] =~ "LATEST_REPLY_MARKER"

      # Screening self_induced_oauth_alert? recognizes provider domain.
      now = ~U[2026-12-22 06:00:00Z]

      matter = %{
        "toolkit" => "gmail",
        "title" => "Composio was granted access to your #{@label} account",
        "excerpt" => "owner@example.com connected via Composio",
        "facts" => %{
          "from" => "security@#{@domain}",
          "mailbox" => "owner@example.com",
          "messageTimestamp" => DateTime.to_iso8601(now)
        }
      }

      consents = [
        %{
          "toolkit" => @provider,
          "account" => "owner@example.com",
          "connectedAt" => DateTime.to_iso8601(DateTime.add(now, -60, :second))
        }
      ]

      assert ProactiveCheck.self_induced_oauth_alert?(matter, consents, now)
    end
  end

  test "proactive.watch tool schema allows bounded feishu/lark reads and rejects writes/search" do
    {"proactive.watch", _desc, schema, _fn, _timeout, _opts} =
      Enum.find(SalixAgent.Tools.Proactive.defs(), fn {name, _, _, _, _, _} ->
        name == "proactive.watch"
      end)

    pattern =
      Regex.compile!(get_in(schema, ["properties", "source", "properties", "tool", "pattern"]))

    for allowed <- ~w(
      im_api.feishu.get_chat_history
      im_api.feishu.get_thread_replies
      im_api.feishu.get_message
      im_api.lark.get_chat_history
      im_api.lark.get_thread_replies
      im_api.lark.get_message
    ) do
      assert Regex.match?(pattern, allowed)
    end

    for denied <- ~w(
      im_api.feishu.search_messages
      im_api.feishu.send_message
      im_api.lark.search_messages
      im_api.lark.send_message
    ) do
      refute Regex.match?(pattern, denied)
    end
  end
end
