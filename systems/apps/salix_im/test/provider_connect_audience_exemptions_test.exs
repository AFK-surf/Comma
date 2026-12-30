defmodule SalixIM.ProviderConnectAudienceExemptionsTest do
  use SystemsClock.Case, async: false

  alias SalixIM.ProviderConnects
  alias SalixStore.{CasRecord, Ids, Keys, S3}

  setup do
    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      if is_nil(previous_s3),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)
    router = Ids.new_agent_id(group)

    agent =
      SalixAgent.TestSupport.create_control_agent!(router, %{
        "tenant_id" => tenant,
        "group_id" => group,
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group), fn rec ->
        Map.put(rec, "router_agent_id", agent["agent_id"])
      end)

    {:ok, tenant: tenant, group: group, router: agent["agent_id"]}
  end

  defp seed_connect(ctx, provider, connect_id, extra) do
    record =
      Map.merge(
        %{
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group,
          "connect_id" => connect_id,
          "provider" => provider,
          "status" => "connected"
        },
        extra
      )

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(ctx.group, connect_id), record)
    connect_id
  end

  for {provider, fun, extra} <- [
        {"slack", :update_slack_im_connect,
         %{"app_id" => "A_EXEMPT", "inbound_agent_id" => :router}},
        {"feishu", :update_feishu_im_connect, %{"app_id" => "cli_feishu_exempt"}},
        {"lark", :update_lark_im_connect, %{"app_id" => "cli_lark_exempt"}}
      ] do
    test "#{provider}: sets, normalizes, clears, and validates audience exemptions", ctx do
      extra =
        if unquote(Macro.escape(extra))["inbound_agent_id"] == :router,
          do: Map.put(unquote(Macro.escape(extra)), "inbound_agent_id", ctx.router),
          else: unquote(Macro.escape(extra))

      connect_id = seed_connect(ctx, unquote(provider), "conn_#{unquote(provider)}_exempt", extra)

      {:ok, [public_initial]} =
        ProviderConnects.list_group_im_connects(ctx.group, unquote(provider))

      assert public_initial["trusted_internal_chat_ids"] == []
      assert public_initial["trusted_external_user_ids"] == []

      assert {:ok, updated} =
               apply(ProviderConnects, unquote(fun), [
                 ctx.tenant,
                 ctx.group,
                 connect_id,
                 %{
                   "trusted_internal_chat_ids" => [" C1 ", "C2", "C1", ""],
                   "trusted_external_user_ids" => [" U1 ", "U1", "  "]
                 }
               ])

      assert updated["trusted_internal_chat_ids"] == ["C1", "C2"]
      assert updated["trusted_external_user_ids"] == ["U1"]

      assert {:ok, cleared} =
               apply(ProviderConnects, unquote(fun), [
                 ctx.tenant,
                 ctx.group,
                 connect_id,
                 %{
                   "trusted_internal_chat_ids" => [],
                   "trusted_external_user_ids" => []
                 }
               ])

      assert cleared["trusted_internal_chat_ids"] == []
      assert cleared["trusted_external_user_ids"] == []

      assert {:error, {:bad_request, _}} =
               apply(ProviderConnects, unquote(fun), [
                 ctx.tenant,
                 ctx.group,
                 connect_id,
                 %{"trusted_internal_chat_ids" => "not_a_list"}
               ])

      assert {:error, {:bad_request, _}} =
               apply(ProviderConnects, unquote(fun), [
                 ctx.tenant,
                 ctx.group,
                 connect_id,
                 %{"trusted_external_user_ids" => [123]}
               ])

      assert {:error, {:bad_request, _}} =
               apply(ProviderConnects, unquote(fun), [
                 ctx.tenant,
                 ctx.group,
                 connect_id,
                 %{"trusted_internal_chat_ids" => Enum.map(1..201, &"C#{&1}")}
               ])
    end
  end

  test "telegram: supports trusted_internal_chat_ids and explicitly rejects trusted_external_user_ids",
       ctx do
    connect_id =
      seed_connect(ctx, "telegram", "conn_telegram_exempt", %{
        "bot_token" => "123:abc",
        "bot_user_id" => "123"
      })

    {:ok, [public_initial]} = ProviderConnects.list_group_im_connects(ctx.group, "telegram")
    assert public_initial["trusted_internal_chat_ids"] == []
    refute Map.has_key?(public_initial, "trusted_external_user_ids")

    assert {:ok, updated} =
             ProviderConnects.update_telegram_im_connect(ctx.tenant, ctx.group, connect_id, %{
               "trusted_internal_chat_ids" => [" -1001 ", "-1002", "-1001", ""]
             })

    assert updated["trusted_internal_chat_ids"] == ["-1001", "-1002"]
    refute Map.has_key?(updated, "trusted_external_user_ids")

    assert {:ok, cleared} =
             ProviderConnects.update_telegram_im_connect(ctx.tenant, ctx.group, connect_id, %{
               "trusted_internal_chat_ids" => []
             })

    assert cleared["trusted_internal_chat_ids"] == []

    assert {:error, {:bad_request, message}} =
             ProviderConnects.update_telegram_im_connect(ctx.tenant, ctx.group, connect_id, %{
               "trusted_external_user_ids" => ["42"]
             })

    assert message =~ "trusted_external_user_ids is not supported for telegram connects"

    assert {:error, {:bad_request, _}} =
             ProviderConnects.update_telegram_im_connect(ctx.tenant, ctx.group, connect_id, %{
               "trusted_internal_chat_ids" => Enum.map(1..201, &"-100#{&1}")
             })
  end
end
