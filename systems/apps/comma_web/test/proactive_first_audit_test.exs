defmodule CommaWeb.ProactiveFirstAuditTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query

  alias Comma.{Accounts, Recommendations, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState}
  alias CommaWeb.{HomeMail, HomeWidgetRefresh, MemberSourceIngest, ProactiveFirstAudit}
  alias SalixIM.{Conversations, MailInteraction}

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  alias Comma.{HomeOnboarding, MemberSourceItems}
  alias SalixStore.HomeWidgets

  defp slack_collection do
    lanes =
      ~w(mentioned_you direct_message_to_you replied_in_your_thread posted_where_your_work_is)

    items =
      for {relation, n} <- Enum.with_index(lanes ++ [hd(lanes)], 1) do
        %{
          "item_key" => "thread#{n}",
          "toolkit" => "slack",
          "title" => "Post #{n}",
          "relationship" => relation,
          "url" => "https://acme.slack.com/archives/C1000000#{n}/p179500000#{n}000001",
          "excerpt" =>
            if(n == 1,
              do:
                String.duplicate("x", 100) <>
                  "  \n <@U12345678> 72% " <> String.duplicate("z", 200)
            ),
          "facts" => %{
            "channelName" => "eng-general",
            "sender" => "U12345678",
            "userNames" => %{"U12345678" => "Mira"}
          }
        }
      end

    %{
      collected: %{"work" => %{"toolkit" => "slack", "items" => items, "subject" => %{}}},
      failed: %{}
    }
  end

  test "manual Slack baseline queues the first audit only with automatic messages enabled" do
    for enabled <- [true, false] do
      {_, _, p, _, _} = setup_owner_with_source("slack", "work")

      opts = [first_audit_proactive: enabled, subject_valid_fn: fn _, _ -> true end]
      generation = p.proactive_reset_generation
      batch = slack_collection()
      assert {:ok, _} = MemberSourceIngest.record_in_tx(p.id, batch, ["work"], generation, opts)

      jobs =
        from(j in Oban.Job,
          where: j.worker == "CommaWeb.ProactiveFirstAudit",
          where: fragment("?->>'profile_id' = ?", j.args, ^p.id)
        )

      assert Repo.aggregate(jobs, :count) == if(enabled, do: 1, else: 0)
    end
  end

  test "Slack and direct Home share ordered current items and respect muted channels" do
    [spec] = HomeOnboarding.plugin_specs("slack", nil, user: %{"locale" => "en"})
    untouched_card = Map.merge(spec, %{"view_rev" => 1, "phase" => "hidden", "id" => "app:slack"})
    assert HomeOnboarding.project_widget(untouched_card, nil, locale: "en") == untouched_card

    {owner, ws, p, ctx, home} = setup_owner_with_source("slack", "work")
    group = ctx.group_id
    {:ok, [widget]} = HomeOnboarding.seed_for_plugin(ws, "slack", nil, locale: "en")

    assert {:ok, :refreshed, %{"mode" => "onboarding", "widget" => updated}} =
             HomeWidgetRefresh.refresh(ws, widget["id"], user: owner)

    assert updated["ui_ref"] == nil
    assert HomeOnboarding.ephemeral_unmodified?(updated)
    now = SystemsClock.utc_now()
    {:ok, _} = MemberSourceItems.record(p.id, slack_collection(), ["work"], now)

    project = fn ->
      HomeOnboarding.project_widget(widget, nil, user: owner, group_id: group, locale: "en")
    end

    titles = fn ->
      [list | _] = project.()["ui_payload"]["view"]["children"]
      Enum.map(list["items"], & &1["title"])
    end

    assert titles.() == ["Post 1", "Post 2", "Post 3", "Post 4"]
    view = project.()["ui_payload"]["view"]
    assert view["subtitle"] == "Mentions, messages and threads"

    assert [
             %{"items" => [%{"meta" => "#eng-general"} | _]},
             %{"label" => "Refresh", "action" => %{"refresh" => true}}
           ] = view["children"]

    alias SalixIM.ConversationServer
    key = "slack_channel:C10000002"
    id = SalixStore.Ids.new_message_id()
    uid = owner["id"]

    {:ok, _} =
      ConversationServer.configure_proactive_scope_rule(group, home, uid, key, "muted", nil, id,
        ack: false
      )

    assert titles.() == ["Post 1", "Post 3", "Post 4", "Post 5"]

    origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "conversation_kind" => "user_chat",
      "owner_comma_interaction_v1" => true,
      "conversation_id" => home,
      "principal_ref" => %{"kind" => "comma_user", "subject_id" => owner["id"]}
    }

    direct = Map.merge(ctx, %{trusted_origins: [origin], acting: {:person, origin, nil}})
    refute Map.has_key?(direct, :conversation_id)
    read = fn context -> Jason.decode!(SalixAgent.Tools.Proactive.state(%{}, context)) end

    assert %{"focus" => focus, "recent_pool" => pool} = read.(direct)

    assert is_list(focus)
    assert [%{"title" => body, "author" => "Mira", "channel" => "#eng-general"} | rest] = pool
    assert String.length(body) == 240
    assert body =~ "x @Mira 72%"
    assert Enum.map(rest, & &1["title"]) == tl(titles.())

    task = Map.put(direct, :conversation_id, SalixStore.Ids.new_conversation_id())
    other = %{origin | "conversation_id" => task.conversation_id}

    for denied <- [
          task,
          %{direct | acting: {:person, other, nil}},
          %{direct | trusted_origins: [origin, %{}]}
        ] do
      state = read.(denied)
      refute state["recent_pool"] || state["focus"]
    end

    failure = %{failed: %{"work" => %{"class" => "timeout", "appId" => "slack"}}}
    {:ok, _} = MemberSourceItems.record(p.id, failure, ["work"], DateTime.add(now, 61))
    assert %{stale?: true, items: [_ | _]} = MemberSourceItems.current_for_toolkit(p.id, "slack")
    assert titles.() == ["Post 1", "Post 3", "Post 4", "Post 5"]

    {:ok, _} =
      MemberSourceItems.record(
        p.id,
        put_in(slack_collection(), [:collected, "work", "items"], []),
        ["work"],
        DateTime.add(now, 122)
      )

    assert [%{"text" => "Up to date. No new messages."}, _] =
             project.()["ui_payload"]["view"]["children"]

    enabled_sources = p.sources
    p = Repo.update!(Ecto.Changeset.change(p, sources: []))
    assert %{items: []} = MemberSourceItems.current_for_toolkit(p.id, "slack")
    assert project.()["ui_payload"] == widget["ui_payload"]

    # When unmanaged or shared across multiple members, an MCP-refreshed card keeps its
    # stored ui_ref and background Router refresh while untouched cards stay on the guide.
    id = widget["id"]
    payload = put_in(widget["ui_payload"], ["view", "subtitle"], "Old snapshot")

    pin = %{
      "widget_id" => id,
      "title" => "Shared team Slack",
      "source_message_id" => "widget_refresh:#{id}:rev3:100"
    }

    ref = "88888888-8888-4888-8888-888888888882"
    {:ok, old, nil} = HomeWidgets.register_and_pin_view(group, ref, payload, pin)
    project = fn -> HomeOnboarding.project_widget(old, nil, user: owner, group_id: group) end
    assert project.()["ui_ref"] == old["ui_ref"]

    opts = [user: owner, locale: "en", deliver_fn: fn _, _, _ -> {:ok, :created} end]
    assert {:ok, :queued, %{"mode" => "background"}} = HomeWidgetRefresh.refresh(ws, id, opts)
    HomeWidgetRefresh.clear(group, id)

    p = Repo.update!(Ecto.Changeset.change(p, sources: enabled_sources))

    {:ok, _} =
      MemberSourceItems.record(p.id, slack_collection(), ["work"], DateTime.add(now, 183))

    {:ok, other} = Accounts.create_user(%{"email" => "ada@example.com"})

    Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: ws["id"],
      user_id: other["id"],
      role: "member",
      status: "active"
    })

    {:ok, latest} = HomeWidgets.get(group, id)
    assert latest["ui_ref"] == ref

    for viewer <- [owner, other] do
      projected =
        HomeOnboarding.project_widget(latest, nil, user: viewer, group_id: group, locale: "en")

      assert projected["ui_ref"] == ref

      untouched =
        HomeOnboarding.project_widget(widget, nil, user: viewer, group_id: group, locale: "en")

      refute untouched["ui_ref"]
      assert untouched["ui_payload"] == widget["ui_payload"]
    end

    assert {:ok, :queued, %{"mode" => "background"}} = HomeWidgetRefresh.refresh(ws, id, opts)
    HomeWidgetRefresh.clear(group, id)

    assert {:ok, :queued, %{"mode" => "background"}} =
             HomeWidgetRefresh.refresh(ws, id, Keyword.put(opts, :user, other))

    HomeWidgetRefresh.clear(group, id)

    state = read.(direct)
    refute state["recent_pool"] || state["focus"]
  end

  test "batched home_widget_refresh via DynamicUI :content_only and :full preserves widget_refresh provenance for Slack pool takeover" do
    {owner, ws, p, ctx, _home} = setup_owner_with_source("slack", "work")
    group = ctx.group_id
    {:ok, [widget]} = HomeOnboarding.seed_for_plugin(ws, "slack", nil, locale: "en")
    id = widget["id"]

    now = SystemsClock.utc_now()
    {:ok, _} = MemberSourceItems.record(p.id, slack_collection(), ["work"], now)

    # Temporarily unbind Slack so HomeWidgetRefresh issues its real sealed background payload.
    enabled_sources = p.sources
    p = Repo.update!(Ecto.Changeset.change(p, sources: []))
    parent = SystemsRuntime.Proc.self()

    assert {:ok, :queued, %{"mode" => "background"}} =
             HomeWidgetRefresh.refresh(ws, id,
               user: owner,
               locale: "en",
               now_ms: 1_700_005_000_000,
               deliver_fn: fn _agent_id, payload, opts ->
                 SystemsRuntime.Proc.send(parent, {:captured_refresh, payload, opts})
                 {:ok, :queued}
               end
             )

    HomeWidgetRefresh.clear(group, id)
    assert_received {:captured_refresh, refresh_payload, refresh_opts}
    refresh_origin = refresh_payload[:trusted_origin]
    refresh_msg_id = Keyword.fetch!(refresh_opts, :source_message_id)
    assert String.starts_with?(refresh_msg_id, "widget_refresh:#{id}:")
    assert refresh_origin["source_message_id"] == refresh_msg_id

    morning_brief_id = "proactive-morning-brief-ctx:2027-01-01"

    morning_brief_origin = %{
      "provider" => "schedule",
      "proactive_handoff" => true,
      "source_actor_type" => "system",
      "source_message_id" => morning_brief_id
    }

    worker_origin = Map.put(refresh_origin, "home_widget_write_mode", "content_only")

    worker_ctx = %{
      agent_id: ws["router_agent_id"],
      session_id: SalixStore.Ids.new_session_id(),
      group_id: group,
      tenant_id: ws["salix_tenant_id"],
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:source, morning_brief_origin, morning_brief_id},
      trusted_origins: [morning_brief_origin, worker_origin],
      trusted_origin_source_message_ids: [morning_brief_id, refresh_msg_id]
    }

    view_v2 = %{
      "type" => "surface",
      "title" => "Slack Snapshot v2",
      "children" => [%{"type" => "text", "text" => "Worker refreshed"}]
    }

    {res_v2, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view_v2,
          "summary" => "Worker refreshed",
          "pin" => %{"widget_id" => id, "base_view_rev" => 1}
        },
        worker_ctx
      )

    decoded_v2 = Jason.decode!(res_v2)
    assert decoded_v2["pinned"] == true
    {:ok, after_content_only} = HomeWidgets.get(group, id)
    assert after_content_only["view_rev"] == 2
    assert after_content_only["source_conversation_id"] == nil
    assert after_content_only["source_message_id"] == nil
    assert after_content_only["state_json"]["_content_origin"] == "widget_refresh"
    assert HomeWidgets.system_refreshed_slack?(after_content_only)

    # Re-enable Routine Slack source -> live pool immediately takes over and refresh routes synchronously.
    _p = Repo.update!(Ecto.Changeset.change(p, sources: enabled_sources))

    projected_v2 =
      HomeOnboarding.project_widget(after_content_only, nil,
        user: owner,
        group_id: group,
        locale: "en"
      )

    [list_v2 | _] = projected_v2["ui_payload"]["view"]["children"]
    assert Enum.map(list_v2["items"], & &1["title"]) == ["Post 1", "Post 2", "Post 3", "Post 4"]

    assert {:ok, :refreshed, %{"mode" => "onboarding"}} =
             HomeWidgetRefresh.refresh(ws, id, user: owner, locale: "en")

    HomeWidgetRefresh.clear(group, id)

    # Router :full path batched with proactive-morning-brief-ctx also preserves widget_refresh provenance.
    router_ctx = %{
      agent_id: ws["router_agent_id"],
      session_id: SalixStore.Ids.new_session_id(),
      group_id: group,
      tenant_id: ws["salix_tenant_id"],
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:source, morning_brief_origin, morning_brief_id},
      trusted_origins: [morning_brief_origin, refresh_origin],
      trusted_origin_source_message_ids: [morning_brief_id, refresh_msg_id]
    }

    view_v3 = %{
      "type" => "surface",
      "title" => "Slack Snapshot v3",
      "children" => [%{"type" => "text", "text" => "Router refreshed"}]
    }

    {res_v3, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => view_v3,
          "summary" => "Router refreshed",
          "pin" => %{"widget_id" => id, "base_view_rev" => 2}
        },
        router_ctx
      )

    decoded_v3 = Jason.decode!(res_v3)
    assert decoded_v3["pinned"] == true
    {:ok, after_full} = HomeWidgets.get(group, id)
    assert after_full["view_rev"] == 3
    assert after_full["source_conversation_id"] == nil
    assert after_full["source_message_id"] == nil
    assert after_full["state_json"]["_content_origin"] == "widget_refresh"
    assert HomeWidgets.system_refreshed_slack?(after_full)
  end

  test "legacy customized app:slack row with nil provenance is never hijacked until an explicit sealed refresh stamps _content_origin" do
    {owner, ws, p, ctx, _home} = setup_owner_with_source("slack", "work")
    group = ctx.group_id
    {:ok, [widget]} = HomeOnboarding.seed_for_plugin(ws, "slack", nil, locale: "en")
    id = widget["id"]

    # Untouched starter card stays false for system_refreshed_slack?
    refute HomeWidgets.system_refreshed_slack?(widget)

    now = SystemsClock.utc_now()
    {:ok, _} = MemberSourceItems.record(p.id, slack_collection(), ["work"], now)

    custom_ref = "88888888-8888-4888-8888-888888888889"

    custom_payload = %{
      "version" => 5,
      "summary" => "Legacy customized Slack view",
      "view" => %{
        "type" => "surface",
        "title" => "Legacy Custom #ops Slack",
        "subtitle" => "Legacy custom snapshot",
        "children" => [%{"type" => "text", "text" => "Pinned legacy custom view"}]
      },
      "state" => %{}
    }

    # Simulate pre-upgrade row edited via legacy HTTP PATCH or :content_only with nil provenance.
    {1, _} =
      SalixStore.Repo.update_all(
        from(w in SalixStore.HomeWidgets.Row,
          where: w.workspace_id == ^group and w.id == ^id
        ),
        set: [
          view_rev: 2,
          ui_ref: custom_ref,
          ui_payload: custom_payload,
          source_message_id: nil,
          source_conversation_id: nil,
          placement_owner: "agent",
          state_json: %{"seedKey" => "app:slack", "status" => "ready"}
        ]
      )

    {:ok, legacy} = HomeWidgets.get(group, id)
    refute HomeWidgets.system_refreshed_slack?(legacy)
    refute HomeOnboarding.slack_starter?(legacy)

    # Sole-owner space with Routine Slack enabled MUST preserve custom_payload.
    sole_before =
      HomeOnboarding.project_widget(legacy, nil, user: owner, group_id: group, locale: "en")

    assert sole_before["ui_ref"] == custom_ref
    assert sole_before["ui_payload"]["view"]["title"] == "Legacy Custom #ops Slack"
    assert sole_before["ui_payload"]["view"]["subtitle"] == "Legacy custom snapshot"

    # Once the card runs through HomeWidgetRefresh + DynamicUI.create (stamping _content_origin: "widget_refresh"),
    # Routine Slack immediately takes over projection in sole-owner space.
    parent = SystemsRuntime.Proc.self()

    assert {:ok, :queued, %{"mode" => "background"}} =
             HomeWidgetRefresh.refresh(ws, id,
               user: owner,
               locale: "en",
               now_ms: 1_700_005_100_000,
               deliver_fn: fn _agent_id, payload, opts ->
                 SystemsRuntime.Proc.send(parent, {:legacy_refresh, payload, opts})
                 {:ok, :queued}
               end
             )

    HomeWidgetRefresh.clear(group, id)
    assert_received {:legacy_refresh, refresh_payload, refresh_opts}
    refresh_origin = refresh_payload[:trusted_origin]
    refresh_msg_id = Keyword.fetch!(refresh_opts, :source_message_id)
    assert refresh_origin["source_message_id"] == refresh_msg_id

    router_ctx = %{
      agent_id: ws["router_agent_id"],
      session_id: SalixStore.Ids.new_session_id(),
      group_id: group,
      tenant_id: ws["salix_tenant_id"],
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:person, refresh_origin, refresh_msg_id},
      trusted_origins: [refresh_origin]
    }

    {res_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => %{
            "type" => "surface",
            "title" => "Refreshed Slack",
            "children" => [%{"type" => "text", "text" => "Fresh snapshot"}]
          },
          "summary" => "Fresh snapshot",
          "pin" => %{"widget_id" => id, "base_view_rev" => 2}
        },
        router_ctx
      )

    assert Jason.decode!(res_json)["pinned"] == true
    {:ok, refreshed} = HomeWidgets.get(group, id)
    assert refreshed["state_json"]["_content_origin"] == "widget_refresh"
    assert HomeWidgets.system_refreshed_slack?(refreshed)
    assert HomeOnboarding.slack_starter?(refreshed)

    sole_after =
      HomeOnboarding.project_widget(refreshed, nil, user: owner, group_id: group, locale: "en")

    [list | _] = sole_after["ui_payload"]["view"]["children"]
    assert Enum.map(list["items"], & &1["title"]) == ["Post 1", "Post 2", "Post 3", "Post 4"]

    assert {:ok, :refreshed, %{"mode" => "onboarding"}} =
             HomeWidgetRefresh.refresh(ws, id, user: owner, locale: "en")

    HomeWidgetRefresh.clear(group, id)

    # Adding a second member turns the workspace shared -> keep stored ui_ref, never leak owner pool.
    {:ok, other} = Accounts.create_user(%{"email" => "lin@example.com"})

    Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: ws["id"],
      user_id: other["id"],
      role: "member",
      status: "active"
    })

    for viewer <- [owner, other] do
      shared_projected =
        HomeOnboarding.project_widget(refreshed, nil, user: viewer, group_id: group, locale: "en")

      assert shared_projected["ui_ref"] == refreshed["ui_ref"]
      assert shared_projected["ui_payload"]["view"]["title"] == "Refreshed Slack"
    end
  end

  test "user_chat DynamicUI edit and HTTP PATCH content edit opt app:slack out of starter takeover" do
    {owner, ws, p, ctx, home} = setup_owner_with_source("slack", "work")
    group = ctx.group_id
    now = SystemsClock.utc_now()
    {:ok, _} = MemberSourceItems.record(p.id, slack_collection(), ["work"], now)

    # 1. User customizes app:slack from user_chat (via :content_only worker path) -> _content_origin="user_edit" + source_conversation_id saved.
    {:ok, [chat_widget]} = HomeOnboarding.seed_for_plugin(ws, "slack", nil, locale: "en")
    chat_wid = chat_widget["id"]

    user_origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "conversation_kind" => "user_chat",
      "conversation_id" => home,
      "principal_ref" => %{"kind" => "comma_user", "subject_id" => owner["id"]}
    }

    worker_task_origin = %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => home,
      "target_widget_id" => chat_wid,
      "home_widget_write_mode" => "content_only"
    }

    user_worker_ctx = %{
      agent_id: ws["router_agent_id"],
      session_id: SalixStore.Ids.new_session_id(),
      group_id: group,
      tenant_id: ws["salix_tenant_id"],
      role: "worker",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:person, user_origin, "msg_user_edit_1"},
      trusted_origins: [user_origin, worker_task_origin]
    }

    custom_view = %{
      "type" => "surface",
      "title" => "Only #infra Slack",
      "children" => [%{"type" => "text", "text" => "Pinned custom Slack view"}]
    }

    {res_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => custom_view,
          "summary" => "Pinned custom Slack view",
          "pin" => %{"widget_id" => chat_wid, "base_view_rev" => 1}
        },
        user_worker_ctx
      )

    decoded = Jason.decode!(res_json)
    assert decoded["pinned"] == true
    {:ok, customized} = HomeWidgets.get(group, chat_wid)
    assert customized["source_conversation_id"] == home
    assert customized["state_json"]["_content_origin"] == "user_edit"
    refute HomeWidgets.system_refreshed_slack?(customized)
    refute HomeOnboarding.slack_starter?(customized)

    projected_custom =
      HomeOnboarding.project_widget(customized, nil, user: owner, group_id: group, locale: "en")

    assert projected_custom["ui_ref"] == customized["ui_ref"]
    assert projected_custom["ui_payload"]["view"]["title"] == "Only #infra Slack"

    # Subsequent silent refresh on a user-customized card must NOT downgrade _content_origin or wipe source_conversation_id.
    refresh_origin = %{
      "provider" => "schedule",
      "home_widget_refresh" => true,
      "target_widget_id" => chat_wid
    }

    refresh_ctx = %{
      agent_id: ws["router_agent_id"],
      session_id: SalixStore.Ids.new_session_id(),
      group_id: group,
      tenant_id: ws["salix_tenant_id"],
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:source, refresh_origin, "widget_refresh:#{chat_wid}:rev2:1"},
      trusted_origins: [refresh_origin]
    }

    {res_after_refresh, _} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => put_in(custom_view, ["title"], "Only #infra Slack (Refreshed)"),
          "summary" => "Refreshed custom Slack view",
          "pin" => %{"widget_id" => chat_wid, "base_view_rev" => customized["view_rev"]}
        },
        refresh_ctx
      )

    assert Jason.decode!(res_after_refresh)["pinned"] == true
    {:ok, still_custom} = HomeWidgets.get(group, chat_wid)
    assert still_custom["source_conversation_id"] == home
    assert still_custom["state_json"]["_content_origin"] == "user_edit"
    refute HomeOnboarding.slack_starter?(still_custom)

    # 2. HTTP PATCH modifying ui_payload marks _content_origin="user_edit", preserves seedKey, and rejects client spoofing.
    {owner2, ws2, p2, ctx2, _home2} = setup_owner_with_source("slack", "work")
    group2 = ctx2.group_id
    {:ok, _} = MemberSourceItems.record(p2.id, slack_collection(), ["work"], now)
    {:ok, [http_widget]} = HomeOnboarding.seed_for_plugin(ws2, "slack", nil, locale: "en")
    http_wid = http_widget["id"]

    patched_payload = %{
      "version" => 5,
      "summary" => "HTTP edited Slack card",
      "view" => %{
        "type" => "surface",
        "title" => "Manual HTTP Slack",
        "children" => [%{"type" => "text", "text" => "Edited via HTTP PATCH"}]
      },
      "state" => %{}
    }

    conn =
      Plug.Test.conn(:patch, "/v1/comma/workspaces/#{ws2["id"]}/home/widgets/#{http_wid}")
      |> CommaWeb.HomeLayoutEndpoints.update_widget(
        ws2,
        http_wid,
        %{
          "ui_payload" => patched_payload,
          "state_json" => %{"seedKey" => "app:slack", "_content_origin" => "widget_refresh"},
          "source_message_id" => "widget_refresh:#{http_wid}:spoofed"
        },
        owner2
      )

    assert conn.status == 200
    {:ok, http_patched} = HomeWidgets.get(group2, http_wid)
    assert http_patched["source_message_id"] == nil
    assert http_patched["state_json"]["seedKey"] == "app:slack"
    assert http_patched["state_json"]["_content_origin"] == "user_edit"
    refute HomeWidgets.system_refreshed_slack?(http_patched)
    refute HomeOnboarding.slack_starter?(http_patched)

    # Subsequent client state_json echo without _content_origin preserves "_content_origin" => "user_edit".
    conn_echo =
      Plug.Test.conn(:patch, "/v1/comma/workspaces/#{ws2["id"]}/home/widgets/#{http_wid}")
      |> CommaWeb.HomeLayoutEndpoints.update_widget(
        ws2,
        http_wid,
        %{"state_json" => %{"seedKey" => "app:slack", "collapsed" => true}},
        owner2
      )

    assert conn_echo.status == 200
    {:ok, after_echo} = HomeWidgets.get(group2, http_wid)
    assert after_echo["state_json"]["collapsed"] == true
    assert after_echo["state_json"]["_content_origin"] == "user_edit"
    refute HomeOnboarding.slack_starter?(after_echo)

    projected_http =
      HomeOnboarding.project_widget(after_echo, nil,
        user: owner2,
        group_id: group2,
        locale: "en"
      )

    assert projected_http["ui_payload"]["view"]["title"] == "Manual HTTP Slack"
  end

  test "unbound app:slack stays manual on sealed refresh and stamps _content_origin without creating a schedule" do
    {owner, ws, p, ctx, _home} = setup_owner_with_source("slack", "work")
    group = ctx.group_id
    router_agent_id = ws["router_agent_id"]

    # Disable Routine Slack source (:unbound).
    _p = Repo.update!(Ecto.Changeset.change(p, sources: []))
    {:ok, [slack_widget]} = HomeOnboarding.seed_for_plugin(ws, "slack", nil, locale: "en")
    wid = slack_widget["id"]

    parent = SystemsRuntime.Proc.self()

    assert {:ok, :queued, %{"mode" => "background"}} =
             HomeWidgetRefresh.refresh(ws, wid,
               user: owner,
               locale: "en",
               now_ms: 1_700_005_200_000,
               deliver_fn: fn _agent_id, payload, opts ->
                 SystemsRuntime.Proc.send(parent, {:unbound_slack_refresh, payload, opts})
                 {:ok, :queued}
               end
             )

    HomeWidgetRefresh.clear(group, wid)
    assert_received {:unbound_slack_refresh, refresh_payload, refresh_opts}
    refresh_origin = refresh_payload[:trusted_origin]
    refresh_msg_id = Keyword.fetch!(refresh_opts, :source_message_id)
    assert refresh_origin["source_message_id"] == refresh_msg_id

    router_ctx = %{
      agent_id: router_agent_id,
      session_id: SalixStore.Ids.new_session_id(),
      group_id: group,
      tenant_id: ws["salix_tenant_id"],
      role: "router",
      guest_policy: :ordinary,
      collaboration_policy: :ordinary,
      home_spaces_enabled: true,
      acting: {:person, refresh_origin, refresh_msg_id},
      trusted_origins: [refresh_origin]
    }

    list_view = %{
      "type" => "surface",
      "title" => "Slack",
      "children" => [
        %{
          "type" => "list",
          "items" => [%{"title" => "Manual Slack message", "subtitle" => "#general"}]
        }
      ]
    }

    {ui_json, _events} =
      SalixAgent.Tools.DynamicUI.create(
        %{
          "view" => list_view,
          "summary" => "Manual Slack snapshot",
          "pin" => %{"widget_id" => wid, "base_view_rev" => slack_widget["view_rev"]}
        },
        router_ctx
      )

    res = Jason.decode!(ui_json)
    assert res["pinned"] == true
    assert res["widget"]["schedule_id"] == nil

    {:ok, updated} = HomeWidgets.get(group, wid)
    assert updated["schedule_id"] == nil
    assert updated["source_message_id"] == nil
    assert updated["state_json"]["_content_origin"] == "widget_refresh"
  end

  describe "ProactiveFirstAudit" do
    test "delivers one concise Home-only Day-1 audit (max 3 verified items, no junk/OTP, idempotent once per source)" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_with_source("gmail", "src_gmail_1")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      parent = SystemsRuntime.Proc.self()

      good_1 =
        insert_item!(profile.id, "src_gmail_1", "gmail", "Gmail", "k1", %{
          url: "https://mail.google.com/mail/u/0/#inbox/msg_1",
          title: "Sign Q4 vendor contract before Friday",
          excerpt: "Can you approve and sign the final PDF by EOD?",
          relationship: "awaiting_your_reply",
          facts: %{"from" => "Alice <alice@acme.com>"},
          changed_at: DateTime.add(now, -3_600, :second)
        })

      good_2 =
        insert_item!(profile.id, "src_gmail_1", "gmail", "Gmail", "k2", %{
          url: "https://mail.google.com/mail/u/0/#inbox/msg_2",
          title: "Re: Staging deploy blocker https://evil.invalid/in-title",
          excerpt: "Need your sign-off on the DB index rollback.",
          relationship: "awaiting_your_reply",
          facts: %{"from" => "Bob <bob@acme.com>"},
          changed_at: DateTime.add(now, -7_200, :second)
        })

      junk =
        insert_item!(profile.id, "src_gmail_1", "gmail", "Gmail", "k_junk", %{
          url: "https://mail.google.com/mail/u/0/#spam/msg_junk",
          title: "Claim your prize now",
          excerpt: "Urgent reply needed",
          relationship: "in_your_junk_folder",
          facts: %{"from" => "spam@bad.example"},
          changed_at: DateTime.add(now, -1_800, :second)
        })

      otp =
        insert_item!(profile.id, "src_gmail_1", "gmail", "Gmail", "k_otp", %{
          url: "https://mail.google.com/mail/u/0/#inbox/msg_otp",
          title: "Your verification code is 123-456",
          excerpt: "Enter 123-456 to sign in",
          relationship: "awaiting_your_reply",
          facts: %{
            "from" => "security@service.com",
            "messageTimestamp" => DateTime.to_iso8601(DateTime.add(now, -660, :second))
          },
          changed_at: DateTime.add(now, -660, :second)
        })

      assessment_junk =
        insert_item!(profile.id, "src_gmail_1", "gmail", "Gmail", "k_ajunk", %{
          url: "https://mail.google.com/mail/u/0/#inbox/msg_ajunk",
          title: "Promotional offer requiring action",
          excerpt: "Reply now to claim",
          relationship: "awaiting_your_reply",
          facts: %{"from" => "promo@example.com"},
          attention: %{"outcome" => "quiet", "assessment" => %{"junk" => true}},
          changed_at: DateTime.add(now, -900, :second)
        })

      insert_state!(
        profile.id,
        "src_gmail_1",
        "gmail",
        "Gmail",
        ~w(k1 k2 k_junk k_otp k_ajunk),
        now
      )

      llm_fn = fn messages, _opts ->
        SystemsRuntime.Proc.send(parent, {:audit_llm, messages})

        # Model attempts to pick 2 valid items + 1 invented ID + injects an unverified URL into summary
        {:ok,
         %{
           "items" => [
             %{
               "id" => good_1.id,
               "summary" => "Alice 需要你在周五前审批并签署 Q4 合同 https://unverified.invalid/x",
               "nextStep" => "回复确认是否直接盖章"
             },
             %{
               "id" => good_2.id,
               "summary" => "Bob 等你拍板 Staging 索引回滚",
               "nextStep" => "确认回滚窗口"
             },
             %{
               "id" => "nonexistent-id",
               "summary" => "Invented item"
             }
           ]
         }}
      end

      assert {:ok, {:delivered, 2}} =
               ProactiveFirstAudit.run(profile.id, "src_gmail_1", now: now, llm_fn: llm_fn)

      assert_received {:audit_llm, [_sys, %{content: payload_json}]}
      payload = Jason.decode!(payload_json)
      cand_ids = Enum.map(payload["candidates"], & &1["id"])
      assert good_1.id in cand_ids
      assert good_2.id in cand_ids
      refute junk.id in cand_ids
      refute otp.id in cand_ids
      refute assessment_junk.id in cand_ids

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      audit_msgs =
        Enum.filter(msgs, &(get_in(&1, ["metadata", "proactive_first_audit"]) == true))

      assert length(audit_msgs) == 1
      [audit_msg] = audit_msgs
      assert audit_msg["delivery_filter"] == %{"participant_ids" => []}
      text = Enum.find(audit_msg["content"], &(&1["type"] == "text"))["text"]
      assert text =~ "https://mail.google.com/mail/u/0/#inbox/msg_1"
      assert text =~ "https://mail.google.com/mail/u/0/#inbox/msg_2"
      refute text =~ "unverified.invalid"
      refute text =~ "evil.invalid"
      assert String.length(text) <= 900

      # Structured no_wake router context app_event was persisted for follow-up continuity.
      ctx_event =
        Enum.find(
          msgs,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_first_audit_posted")
        )

      assert is_map(ctx_event)
      assert get_in(ctx_event, ["metadata", "context_only"]) == true

      # Router context payload must carry populated items and rendered text even though
      # ConversationServer.append_group_conversation_agent_message returns a receipt only.
      ctx_json = Enum.find(ctx_event["content"], &(&1["type"] == "text"))["text"]
      router_ctx = Jason.decode!(ctx_json)
      assert router_ctx["event"] == "proactive_first_audit_posted"
      assert router_ctx["text"] == text
      assert length(router_ctx["items"]) == 2
      item_urls = Enum.map(router_ctx["items"], & &1["url"])
      assert "https://mail.google.com/mail/u/0/#inbox/msg_1" in item_urls
      assert "https://mail.google.com/mail/u/0/#inbox/msg_2" in item_urls

      # Zero MailInteraction.entries pollution: audit uses dedicated client_request_id idempotency.
      {:ok, home_conv} = Conversations.get_group_conversation_record(group_id, home)
      assert %{} == MailInteraction.entries(home_conv)

      # Idempotency: a second run for the same source stays silent with ZERO LLM calls.
      assert {:ok, :already_delivered} =
               ProactiveFirstAudit.run(profile.id, "src_gmail_1", now: now, llm_fn: llm_fn)

      refute_received {:audit_llm, _}
    end

    test "MemberSourceIngest atomically rolls back first baseline if Oban enqueue fails, then commits both on retry" do
      {_owner, _workspace, profile, _ctx, _home} =
        setup_owner_with_source("gmail", "src_ingest_1")

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      collection = %{
        collected: %{
          "src_ingest_1" => %{
            "toolkit" => "gmail",
            "app" => "Gmail",
            "subject" => %{},
            "bound" => %{},
            "items" => [
              %{
                "item_key" => "k_tx_1",
                "toolkit" => "gmail",
                "app" => "Gmail",
                "url" => "https://mail.google.com/mail/u/0/#inbox/tx_1",
                "title" => "Approve Q4 budget",
                "excerpt" => "Need your go-ahead",
                "relationship" => "awaiting_your_reply",
                "facts" => %{"messageTimestamp" => DateTime.to_iso8601(now)},
                "provider_ids" => %{}
              }
            ]
          }
        },
        failed: %{},
        collected_at_ms: now_ms
      }

      # Simulated Oban insert failure rolls back the baseline state atomically.
      assert {:error, {:first_audit_enqueue_failed, :oban_down}} =
               CommaWeb.MemberSourceIngest.record_in_tx(
                 profile.id,
                 collection,
                 ["src_ingest_1"],
                 profile.proactive_reset_generation,
                 proactive: true,
                 subject_valid_fn: fn _, _ -> true end,
                 first_audit_enqueue_fn: fn _, _, _ -> {:error, :oban_down} end
               )

      assert [] == Comma.MemberSourceItems.states(profile.id)

      # Retry succeeds: both baseline state and exactly 1 Oban job commit atomically.
      assert {:ok, %{new: 0, changed: 0}} =
               CommaWeb.MemberSourceIngest.record_in_tx(
                 profile.id,
                 collection,
                 ["src_ingest_1"],
                 profile.proactive_reset_generation,
                 proactive: true,
                 subject_valid_fn: fn _, _ -> true end
               )

      assert [%{baseline_at: %DateTime{}}] = Comma.MemberSourceItems.states(profile.id)

      assert 1 ==
               Repo.aggregate(
                 from(j in Oban.Job,
                   where:
                     j.worker == "CommaWeb.ProactiveFirstAudit" and
                       fragment("?->>'profile_id' = ?", j.args, ^profile.id)
                 ),
                 :count
               )

      # Subsequent poll sees baseline_at already set -> zero additional jobs.
      assert {:ok, _} =
               CommaWeb.MemberSourceIngest.record_in_tx(
                 profile.id,
                 collection,
                 ["src_ingest_1"],
                 profile.proactive_reset_generation,
                 proactive: true,
                 subject_valid_fn: fn _, _ -> true end
               )

      assert 1 ==
               Repo.aggregate(
                 from(j in Oban.Job,
                   where:
                     j.worker == "CommaWeb.ProactiveFirstAudit" and
                       fragment("?->>'profile_id' = ?", j.args, ^profile.id)
                 ),
                 :count
               )
    end

    test "repairs missing router_context on retry after Home commit without re-calling LLM or duplicating Home message, and cancels on BYOK provider quota exhaustion" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_with_source("gmail", "src_repair_1")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      parent = SystemsRuntime.Proc.self()

      good =
        insert_item!(profile.id, "src_repair_1", "gmail", "Gmail", "kr1", %{
          url: "https://mail.google.com/mail/u/0/#inbox/msg_repair",
          title: "Approve launch notes",
          excerpt: "Ready for your sign-off",
          relationship: "awaiting_your_reply",
          facts: %{"from" => "Dana <dana@acme.com>"},
          changed_at: now
        })

      insert_state!(profile.id, "src_repair_1", "gmail", "Gmail", ["kr1"], now)

      # Permanent BYOK provider quota error cancels cleanly without retry.
      assert {:cancel, {:provider_unavailable, "provider_quota_exhausted", nil}} =
               ProactiveFirstAudit.run(profile.id, "src_repair_1",
                 now: now,
                 llm_fn: fn _, _ ->
                   {:error, {:provider_unavailable, "provider_quota_exhausted", nil}}
                 end
               )

      llm_fn = fn _, _ ->
        SystemsRuntime.Proc.send(parent, :repair_llm_called)

        {:ok,
         %{
           "items" => [
             %{"id" => good.id, "summary" => "Dana 等你确认发布说明", "nextStep" => "回复确认"}
           ]
         }}
      end

      # Attempt 1: Home commits, router_context fails -> returns retryable error.
      assert {:error, {:router_context_failed, :unavailable}} =
               ProactiveFirstAudit.run(profile.id, "src_repair_1",
                 now: now,
                 llm_fn: llm_fn,
                 ctx_fn: fn _, _, _, _ -> {:error, :unavailable} end
               )

      assert_received :repair_llm_called

      # Attempt 2: heals missing router_context from committed Home message with ZERO LLM calls.
      assert {:ok, :already_delivered} =
               ProactiveFirstAudit.run(profile.id, "src_repair_1",
                 now: now,
                 llm_fn: llm_fn
               )

      refute_received :repair_llm_called

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      assert 1 ==
               Enum.count(msgs, &(get_in(&1, ["metadata", "proactive_first_audit"]) == true))

      assert 1 ==
               Enum.count(
                 msgs,
                 &(get_in(&1, ["metadata", "event_type"]) == "proactive_first_audit_posted")
               )
    end

    test "stays completely silent when model selects zero actionable items, skips non-core sources, skips when automatic is off, and cancels on billing denial" do
      {owner, workspace, profile, _ctx, home} = setup_owner_with_source("slack", "src_slack_1")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()

      insert_item!(profile.id, "src_slack_1", "slack", "Slack", "s1", %{
        url: "https://acme.slack.com/archives/C01234567/p1795000001000100",
        title: "Automated weekly newsletter",
        excerpt: "FYI recap",
        relationship: "in_watched_channel",
        facts: %{"channelName" => "general"},
        changed_at: DateTime.add(now, -1_000, :second)
      })

      insert_state!(profile.id, "src_slack_1", "slack", "Slack", ["s1"], now)

      # Empty model selection -> silent, zero Home messages posted.
      assert {:ok, :empty} =
               ProactiveFirstAudit.run(profile.id, "src_slack_1",
                 now: now,
                 llm_fn: fn _, _ -> {:ok, %{"items" => []}} end
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)
      refute Enum.any?(msgs, &(get_in(&1, ["metadata", "proactive_first_audit"]) == true))

      # Billing refusal cancels cleanly without retry.
      assert {:cancel, :insufficient_credits} =
               ProactiveFirstAudit.run(profile.id, "src_slack_1",
                 now: now,
                 llm_fn: fn _, _ -> {:error, :insufficient_credits} end
               )

      # Automatic messages OFF -> skipped with zero LLM calls.
      {:ok, _} =
        SalixIM.ConversationServer.configure_proactive(
          group_id,
          home,
          owner["id"],
          false,
          "req-off-audit"
        )

      parent = SystemsRuntime.Proc.self()

      assert {:ok, :skipped} =
               ProactiveFirstAudit.run(profile.id, "src_slack_1",
                 now: now,
                 llm_fn: fn _, _ ->
                   SystemsRuntime.Proc.send(parent, :unexpected_llm)
                   {:ok, %{"items" => []}}
                 end
               )

      refute_received :unexpected_llm

      # Non-core toolkit (github) is never audited.
      {_owner2, _ws2, profile2, _ctx2, _home2} = setup_owner_with_source("github", "src_gh_1")

      insert_item!(profile2.id, "src_gh_1", "github", "GitHub", "g1", %{
        url: "https://github.com/AFK-surf/Cue/pull/1",
        title: "Open PR",
        excerpt: "Please review",
        relationship: "review_requested_from_you",
        facts: %{},
        changed_at: now
      })

      insert_state!(profile2.id, "src_gh_1", "github", "GitHub", ["g1"], now)

      assert {:ok, :skipped} =
               ProactiveFirstAudit.run(profile2.id, "src_gh_1",
                 now: now,
                 llm_fn: fn _, _ ->
                   SystemsRuntime.Proc.send(parent, :unexpected_gh_llm)
                   {:ok, %{"items" => []}}
                 end
               )

      refute_received :unexpected_gh_llm
    end

    test "verify_rendered_text accepts verified Slack permalinks while rejecting markdown-label URL smuggling and raw Slack IDs" do
      allowed =
        MapSet.new([
          "https://mail.google.com/mail/u/0/#inbox/msg_1",
          "https://acme.slack.com/archives/C01234567/p1795000001000100"
        ])

      assert :ok ==
               ProactiveFirstAudit.verify_rendered_text(
                 "1. [Release check](https://acme.slack.com/archives/C01234567/p1795000001000100) — Approve deploy",
                 allowed
               )

      assert :ok ==
               ProactiveFirstAudit.verify_rendered_text(
                 "1. [Contract](https://mail.google.com/mail/u/0/#inbox/msg_1) — Sign today",
                 allowed
               )

      assert {:error, :unverified_audit_url} ==
               ProactiveFirstAudit.verify_rendered_text(
                 "1. [https://evil.invalid/phish](https://mail.google.com/mail/u/0/#inbox/msg_1)",
                 allowed
               )

      assert {:error, :unverified_audit_url} ==
               ProactiveFirstAudit.verify_rendered_text(
                 "1. [详情](/other \"详情\")",
                 allowed
               )

      assert {:error, :invalid_audit_message} ==
               ProactiveFirstAudit.verify_rendered_text(
                 "Check U01234567 in [Contract](https://mail.google.com/mail/u/0/#inbox/msg_1)",
                 allowed
               )

      assert {:error, :invalid_audit_message} ==
               ProactiveFirstAudit.verify_rendered_text(
                 "Check #CABCDEFGH in [Contract](https://mail.google.com/mail/u/0/#inbox/msg_1)",
                 allowed
               )
    end

    test "build_candidates excludes digitless mail OTP subjects while keeping non-mail items and stripping Slack angle-bracket links" do
      now = ~U[2026-12-18 01:00:00Z]

      rows = [
        %MemberSourceItem{
          id: "00000000-0000-0000-0000-000000000001",
          source_id: "src_gmail",
          toolkit: "gmail",
          item_key: "otp_html_only",
          url: "https://mail.google.com/mail/u/0/#inbox/popvpn1",
          app: "Gmail",
          title: "Your PopVPN Verification Code",
          excerpt: "This message requires an HTML-capable email client.",
          relationship: "awaiting_your_reply",
          facts: %{},
          context: %{"text" => "This message requires an HTML-capable email client."},
          changed_at: now
        },
        %MemberSourceItem{
          id: "00000000-0000-0000-0000-000000000002",
          source_id: "src_slack",
          toolkit: "slack",
          item_key: "sl_pr",
          url: "https://afk-ai.slack.com/archives/C01234567/p1797500001000100",
          app: "Slack",
          title: "已合入：<https://github.com/AFK-surf/Cue/pull/8094> \uE005",
          excerpt: "Ready to test",
          relationship: "posted_where_your_work_is",
          facts: %{},
          context: %{},
          changed_at: now
        }
      ]

      cands = ProactiveFirstAudit.build_candidates(rows)
      assert length(cands) == 1
      [kept] = cands
      assert kept["toolkit"] == "slack"
      refute kept["title"] =~ "<>"
      refute kept["title"] =~ "\uE005"
    end
  end

  defp setup_owner_with_source(toolkit, source_id) do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "first-audit-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "First Audit Test"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(%{
        sources: [
          %{
            "connectionId" => source_id,
            "toolkit" => toolkit,
            "appId" => toolkit,
            "enabled" => true
          }
        ]
      })
      |> Repo.update()

    {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
    {owner, workspace, profile, ctx, home}
  end

  defp insert_item!(profile_id, source_id, toolkit, app, key, attrs) do
    Repo.insert!(%MemberSourceItem{
      profile_id: profile_id,
      source_id: source_id,
      toolkit: toolkit,
      item_key: key,
      url: attrs.url,
      app: app,
      title: attrs.title,
      excerpt: attrs.excerpt,
      relationship: attrs.relationship,
      facts: attrs.facts,
      attention: Map.get(attrs, :attention),
      fingerprint: "v3:" <> key,
      baseline: true,
      first_seen_at: attrs.changed_at,
      last_seen_at: attrs.changed_at,
      changed_at: attrs.changed_at
    })
  end

  defp insert_state!(profile_id, source_id, toolkit, app, keys, now) do
    Repo.insert!(%MemberSourceState{
      profile_id: profile_id,
      source_id: source_id,
      toolkit: toolkit,
      app: app,
      current_keys: keys,
      collected_at: now,
      baseline_at: now,
      attempted_at: now
    })
  end
end
