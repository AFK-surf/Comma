defmodule SalixIM.GroupTriage.MentionKnowledgeTest do
  @moduledoc """
  `Knowledge.mention_pre_delivery/5`: one chat's own knowledge for a person's
  direct mention of the Router, against PostgreSQL and the S3 connect record.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.GroupTriage.Knowledge
  alias SalixStore.{CasRecord, Ids, Keys, Repo, TriageProductRuntime}
  alias SalixStore.GroupTriage, as: Store

  @connect "con_fs_mention"
  @t0 ~U[2026-02-02 00:00:00.000000Z]

  defmodule Scope do
    def resolve_scope(_tenant_id, _group_id, _router_agent_id),
      do:
        {:ok,
         %{
           project_id: SystemsRuntime.fetch_env!(:salix_im, :mention_test_project),
           agent_id: "agent-1"
         }}
  end

  setup do
    prev_s3 = SystemsRuntime.fetch_env(:salix_store, :s3_backend)
    prev_scope = SystemsRuntime.fetch_env(:salix_im, :group_triage_scope)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_im, :group_triage_scope, Scope)
    :ok = SalixStore.S3.Fake.reset()

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    router_id = Ids.new_agent_id(group_id)
    project_id = "mention-proj-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    SystemsRuntime.put_env(:salix_im, :mention_test_project, project_id)

    on_exit(fn ->
      for {app, key, previous} <- [
            {:salix_store, :s3_backend, prev_s3},
            {:salix_im, :group_triage_scope, prev_scope}
          ] do
        case previous do
          {:ok, v} -> SystemsRuntime.put_env(app, key, v)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end

      SystemsRuntime.delete_env(:salix_im, :mention_test_project)

      Repo.query!("DELETE FROM triage_channel_context_entries WHERE project_id = $1", [project_id])

      Repo.query!("DELETE FROM triage_context_entries WHERE project_id = $1", [project_id])
      Repo.query!("DELETE FROM lark_suite_triage_chats WHERE tenant_id = $1", [tenant_id])
      Repo.query!("DELETE FROM lark_suite_triage_sources WHERE tenant_id = $1", [tenant_id])
    end)

    # A connect never disabled has no `knowledge_resync_epoch`.
    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(group_id, @connect), %{
        "provider" => "feishu",
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "connect_id" => @connect,
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    {:ok, _} =
      Store.upsert_source(
        %{
          tenant_id: tenant_id,
          provider: "feishu",
          connect_id: @connect,
          group_id: group_id,
          router_agent_id: router_id,
          enabled: true,
          knowledge_project_id: project_id
        },
        now: @t0
      )

    ctx = %{
      tenant_id: tenant_id,
      group_id: group_id,
      router_id: router_id,
      project_id: project_id
    }

    grant_a = add_chat(ctx, "oc_a")
    grant_b = add_chat(ctx, "oc_b")

    {:ok, _} = record(ctx, grant_a, "rollout", "Ship to 10% on Friday")
    {:ok, _} = record(ctx, grant_b, "rollout", "Ship to staff on Monday")

    {:ok, Map.put(ctx, :key, Keys.ctl_im_connect(group_id, @connect))}
  end

  test "a mention carries unified workspace knowledge across channels, DMs, external chats, unwatched chats, and other IMs without calling external_chat?",
       ctx do
    {provider_call, calls} = audience(%{"external" => false})

    assert %{source_message_id: "src-a:channel-knowledge", role: "user", content: content} =
             mention(ctx, "oc_a", provider_call: provider_call)

    assert [_frame, json] = String.split(content, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")
    assert byte_size(content) <= 13_984
    refute content =~ "actor_id"

    assert %{
             "chat" => "feishu:oc_a",
             "entries" => [
               %{
                 "kind" => "decision",
                 "subject" => "rollout",
                 "value" => "Ship to 10% on Friday",
                 "scope" => "channel",
                 "updated_at" => updated_at
               } = entry_a
             ]
           } = Jason.decode!(json)

    assert Map.keys(entry_a) |> Enum.sort() == ~w(kind scope subject updated_at value)
    assert {:ok, %DateTime{}, 0} = DateTime.from_iso8601(updated_at)

    assert calls.() == []

    # Legacy channel B entry still appears in chat B without chat A's legacy channel entry.
    assert %{content: b} = mention(ctx, "oc_b", provider_call: provider_call)
    assert b =~ "Ship to staff on Monday"
    refute b =~ "Ship to 10% on Friday"

    # A unified workspace (project) fact is readable from every chat surface:
    # another channel, Feishu p2p DM, unwatched group, external chat, Slack DM, and WeCom.
    project_entry =
      decision("deploy window", "Tuesday 10:00", "feishu://#{@connect}/oc_a/om_proj")
      |> Map.put("knowledge_scope", "project")

    {:ok, %{"active_count" => 1}} =
      TriageProductRuntime.record_group_triage_context(
        ctx.project_id,
        "agent-1",
        "batch-unified",
        [project_entry]
      )

    # Another channel (oc_b)
    assert %{content: c_b} =
             mention(ctx, "oc_b",
               provider_call: provider_call,
               command_text: "@Comma deploy window",
               channel_mention_query: "deploy window"
             )

    assert c_b =~ "Tuesday 10:00"

    # Feishu p2p DM (no channel_mention_query, falls back to command_text)
    assert %{content: c_dm} =
             mention(
               ctx,
               "oc_p2p",
               [
                 provider_call: provider_call,
                 command_text: "deploy window",
                 channel_mention_query: nil
               ],
               %{"chat_type" => "p2p"}
             )

    assert c_dm =~ "Tuesday 10:00"

    # Unwatched group (oc_none, no channel grant)
    assert %{content: c_unwatched} =
             mention(ctx, "oc_none",
               provider_call: provider_call,
               command_text: "@Comma deploy window",
               channel_mention_query: "deploy window"
             )

    assert c_unwatched =~ "Tuesday 10:00"

    # A project-scoped follow_up is also surfaced in mention_pre_delivery with next_check_at.
    follow_up_entry = %{
      "kind" => "follow_up",
      "subject" => "canary check",
      "value" => "Verify error rate after rollout",
      "confidence" => "explicit",
      "next_check_at" => "2026-02-05T12:00:00Z",
      "source_refs" => ["feishu://#{@connect}/oc_a/om_fu"],
      "source_attribution" => [
        %{
          "source_ref" => "feishu://#{@connect}/oc_a/om_fu",
          "actor_id" => "feishu:ou_1",
          "message_ts" => "2026-02-02T00:00:20.000Z",
          "ts_verified" => true
        }
      ]
    }

    {:ok, %{"active_count" => 1}} =
      TriageProductRuntime.record_group_triage_context(
        ctx.project_id,
        "agent-1",
        "batch-follow-up",
        [follow_up_entry]
      )

    assert %{content: c_fu} =
             mention(ctx, "oc_b",
               provider_call: provider_call,
               command_text: "@Comma canary check",
               channel_mention_query: "canary check"
             )

    assert [_frame, fu_json] = String.split(c_fu, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")

    assert %{
             "entries" => [
               %{
                 "kind" => "follow_up",
                 "subject" => "canary check",
                 "value" => "Verify error rate after rollout",
                 "scope" => "project",
                 "next_check_at" => "2026-02-05T12:00:00Z"
               }
             ]
           } = Jason.decode!(fu_json)

    # External chat (external: true) still reads workspace knowledge and never calls get_chat
    {ext_call, ext_calls} = audience(%{"external" => true})

    assert %{content: c_ext} =
             mention(ctx, "oc_a",
               provider_call: ext_call,
               command_text: "@Comma deploy window",
               channel_mention_query: "deploy window"
             )

    assert c_ext =~ "Tuesday 10:00"
    assert ext_calls.() == []

    # Slack DM (D... / channel_type: "im") using real ingress shape: trusted_source_text, command_text: nil
    slack_connect = "con_sl_mention"

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(ctx.group_id, slack_connect), %{
        "provider" => "slack",
        "tenant_id" => ctx.tenant_id,
        "group_id" => ctx.group_id,
        "connect_id" => slack_connect,
        "bot_user_id" => "U_BOT",
        "status" => "connected"
      })

    assert %{content: c_slack_dm} =
             Knowledge.mention_pre_delivery(
               %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
               %{"agent_id" => ctx.router_id},
               %{
                 "provider" => "slack",
                 "connect_id" => slack_connect,
                 "channel_id" => "D_DM_1",
                 "channel_type" => "im",
                 "user_id" => "U_1"
               },
               "src-slack-dm",
               command_text: nil,
               trusted_source_text: "deploy window"
             )

    assert c_slack_dm =~ "Tuesday 10:00"

    # Slack thread follow-up using real ingress shape: trusted_source_text, no command_text
    assert %{content: c_slack_thread} =
             Knowledge.mention_pre_delivery(
               %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
               %{"agent_id" => ctx.router_id},
               %{
                 "provider" => "slack",
                 "connect_id" => slack_connect,
                 "channel_id" => "C_THREAD_1",
                 "channel_type" => "channel",
                 "user_id" => "U_1"
               },
               "src-slack-thread",
               trusted_source_text: "deploy window"
             )

    assert c_slack_thread =~ "Tuesday 10:00"

    # WeCom (provider without a triage store) using real ingress shape: trusted_source_text, no command_text
    wecom_connect = "con_wc_mention"

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(ctx.group_id, wecom_connect), %{
        "provider" => "wecom",
        "tenant_id" => ctx.tenant_id,
        "group_id" => ctx.group_id,
        "connect_id" => wecom_connect,
        "status" => "connected"
      })

    assert %{content: c_wecom} =
             Knowledge.mention_pre_delivery(
               %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
               %{"agent_id" => ctx.router_id},
               %{
                 "provider" => "wecom",
                 "connect_id" => wecom_connect,
                 "chat_id" => "wc_chat_1",
                 "user_id" => "wc_user_1"
               },
               "src-wecom",
               trusted_source_text: "deploy window"
             )

    assert c_wecom =~ "Tuesday 10:00"

    # WeChat (only wechat_id, no chat_id/channel_id, trusted_source_text, no command_text)
    wechat_connect = "con_wx_mention"

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_connect(ctx.group_id, wechat_connect), %{
        "provider" => "wechat",
        "tenant_id" => ctx.tenant_id,
        "group_id" => ctx.group_id,
        "connect_id" => wechat_connect,
        "status" => "connected"
      })

    assert %{content: c_wechat} =
             Knowledge.mention_pre_delivery(
               %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
               %{"agent_id" => ctx.router_id},
               %{
                 "provider" => "wechat",
                 "connect_id" => wechat_connect,
                 "wechat_id" => "wxid_1",
                 "user_id" => "wx_user_1"
               },
               "src-wechat",
               trusted_source_text: "deploy window"
             )

    assert c_wechat =~ "Tuesday 10:00"
    assert c_wechat =~ "\"chat\":\"wechat:wxid_1\""

    # Synthetic / non-chat events (voice, Slack slash_command, Telegram interaction, QQ button)
    # must short-circuit with nil and 0 store reads.
    skip_reads = :atomics.new(1, [])

    skip_reader = fn _project_id, _opts ->
      :atomics.add(skip_reads, 1, 1)
      {:ok, []}
    end

    for {meta, src, extra_opts} <- [
          {%{
             "provider" => "qq",
             "connect_id" => wechat_connect,
             "chat_id" => "qq_chat_1",
             "event_type" => "qq.button",
             "user_id" => "qq_user_1"
           }, "src-qq-btn", [command_text: nil, trusted_source_text: "deploy window"]},
          {%{
             "provider" => "voice",
             "connect_id" => wechat_connect,
             "chat_id" => "call_1",
             "user_id" => "v_user_1"
           }, "src-voice", [trusted_source_text: "deploy window"]},
          {%{
             "provider" => "slack",
             "connect_id" => slack_connect,
             "channel_id" => "C_SLASH_1",
             "event_type" => "slash_command",
             "user_id" => "U_1"
           }, "src-slash", [trusted_source_text: "/comma deploy window"]},
          {%{
             "provider" => "telegram",
             "connect_id" => wechat_connect,
             "chat_id" => "-1001",
             "event_id" => "interaction:req_1",
             "user_id" => "tg_1"
           }, "src-tg-int", [trusted_source_text: "{\"action\":\"approve\"}"]},
          {%{
             "provider" => "slack",
             "connect_id" => slack_connect,
             "channel_id" => "C_MEETING_1",
             "user_id" => "U_1"
           }, "meeting-activation:mtg_1", [trusted_source_text: "deploy window"]},
          {%{
             "provider" => "slack",
             "connect_id" => slack_connect,
             "channel_id" => "C_SYS_1"
           }, "src-sys-no-sender", [trusted_source_text: "deploy window"]},
          {%{
             "provider" => "slack",
             "connect_id" => slack_connect,
             "channel_id" => "C_EMPTY_1",
             "source_bot_id" => "B_ALERT"
           }, "src-empty-query", [knowledge_query: ""]}
        ] do
      assert nil ==
               Knowledge.mention_pre_delivery(
                 %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
                 %{"agent_id" => ctx.router_id},
                 meta,
                 src,
                 Keyword.put(extra_opts, :context_reader, skip_reader)
               )
    end

    assert :atomics.get(skip_reads, 1) == 0

    # End-to-end hand_to_router metadata -> mention_pre_delivery chain (no command_text):
    # both human and bot/app batches return unified workspace knowledge.
    slack_rec = %{
      "provider" => "slack",
      "tenant_id" => ctx.tenant_id,
      "group_id" => ctx.group_id,
      "connect_id" => slack_connect,
      "bot_user_id" => "U_BOT",
      "team_id" => "T_SLACK"
    }

    human_batch = %{
      id: "sgb_router_h1",
      provider: "slack",
      connect_id: slack_connect,
      chat_id: "C_ROUTER_1",
      chat_name: "eng",
      thread_key: "1700000000.000100",
      thread_root_id: "1700000000.000100",
      target_message_id: "1700000000.000100",
      messages_json: [
        %{
          "message_id" => "1700000000.000100",
          "sender_id" => "U01HUMAN01",
          "text" => "deploy window"
        }
      ]
    }

    human_meta = SalixIM.GroupTriage.Slack.router_metadata(human_batch, slack_rec)

    assert %{content: c_router_human} =
             Knowledge.mention_pre_delivery(
               %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
               %{"agent_id" => ctx.router_id},
               human_meta,
               "im_provider:slack:#{slack_connect}:triage:#{human_batch.id}",
               knowledge_query: Knowledge.batch_query(human_batch)
             )

    assert c_router_human =~ "Tuesday 10:00"

    bot_batch = %{
      human_batch
      | id: "sgb_router_b1",
        messages_json: [
          %{
            "message_id" => "1700000000.000200",
            "sender_id" => "B_ALERT",
            "sender_type" => "bot",
            "text" => "deploy window"
          }
        ]
    }

    bot_meta = SalixIM.GroupTriage.Slack.router_metadata(bot_batch, slack_rec)
    assert Knowledge.batch_query(bot_batch) == "deploy window"

    assert %{content: c_router_bot} =
             Knowledge.mention_pre_delivery(
               %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
               %{"agent_id" => ctx.router_id},
               bot_meta,
               "im_provider:slack:#{slack_connect}:triage:#{bot_batch.id}",
               knowledge_query: Knowledge.batch_query(bot_batch)
             )

    assert c_router_bot =~ "Tuesday 10:00"

    # Bot/app batch with no query source still returns nil.
    assert nil ==
             Knowledge.mention_pre_delivery(
               %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
               %{"agent_id" => ctx.router_id},
               bot_meta,
               "im_provider:slack:#{slack_connect}:triage:#{bot_batch.id}",
               []
             )

    assert calls.() == []
  end

  test "active project knowledge takes precedence over legacy channel rows across A, B, and DM",
       ctx do
    project_fact = fn subject, value ->
      ref = "feishu://#{@connect}/oc_p/#{subject}"
      Map.put(decision(subject, value, ref), "knowledge_scope", "project")
    end

    {:ok, %{"active_count" => 2, "entries" => [%{"entry_id" => rollout_proj_id} | _]}} =
      TriageProductRuntime.record_group_triage_context(ctx.project_id, "agent-1", "batch-p", [
        project_fact.("rollout", "Ship on Monday"),
        project_fact.("rollout owner", "Lin")
      ])

    {provider_call, _calls} = audience(%{"external" => false})

    expected = [
      {"rollout", "Ship on Monday", "project"},
      {"rollout owner", "Lin", "project"}
    ]

    for {chat, extra_opts, extra_meta} <- [
          {"oc_a", [provider_call: provider_call], %{}},
          {"oc_b", [provider_call: provider_call], %{}},
          {"oc_p2p",
           [
             provider_call: provider_call,
             command_text: nil,
             channel_mention_query: nil,
             trusted_source_text: "rollout"
           ], %{"chat_type" => "p2p"}}
        ] do
      %{content: content} = mention(ctx, chat, extra_opts, extra_meta)
      [_frame, json] = String.split(content, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")

      assert json
             |> Jason.decode!()
             |> Map.fetch!("entries")
             |> Enum.map(&{&1["subject"], &1["value"], &1["scope"]})
             |> Enum.sort() == expected
    end

    # Resolving the active project row follows the existing fallback contract:
    # chat A sees its own active legacy channel row again, while DM and unbound project reads do not.
    assert {:ok, %{"disposition" => "resolved"}} =
             TriageProductRuntime.resolve_project_context(
               ctx.project_id,
               "agent-1",
               rollout_proj_id
             )

    %{content: c_a_after} = mention(ctx, "oc_a", [provider_call: provider_call], %{})
    assert c_a_after =~ "Ship to 10% on Friday"
    refute c_a_after =~ "Ship on Monday"

    %{content: c_dm_after} =
      mention(
        ctx,
        "oc_p2p",
        [
          provider_call: provider_call,
          command_text: nil,
          channel_mention_query: nil,
          trusted_source_text: "rollout"
        ],
        %{"chat_type" => "p2p"}
      )

    refute c_dm_after =~ "Ship to 10% on Friday"
    refute c_dm_after =~ "Ship on Monday"

    assert {:ok, project_only} =
             TriageProductRuntime.list_active_context(ctx.project_id,
               query: "rollout",
               knowledge_scopes: ["project"]
             )

    refute Enum.any?(project_only, &(&1.payload["subject"] == "rollout"))
  end

  test "missing sender, missing query source, or bare mention inputs read nothing and never call the provider; app senders retrieve knowledge",
       ctx do
    {provider_call, calls} = audience(%{"external" => false})
    reads = :atomics.new(1, [])

    reader = fn _project_id, _opts ->
      :atomics.add(reads, 1, 1)
      {:ok, []}
    end

    opts = [provider_call: provider_call, context_reader: reader]

    for {chat, metadata, mention_opts} <- [
          {"oc_a", %{}, [command_text: nil, channel_mention_query: nil]},
          {"oc_a", %{"sender_open_id" => ""}, []},
          {"oc_a", %{},
           [
             command_text: "@Comma",
             trusted_source_text: "@Comma",
             channel_mention_query: ""
           ]}
        ] do
      assert nil == mention(ctx, chat, opts ++ mention_opts, metadata)
    end

    assert :atomics.get(reads, 1) == 0

    assert %{content: app_content} =
             mention(ctx, "oc_a", [provider_call: provider_call], %{"sender_type" => "app"})

    assert app_content =~ "Ship to 10% on Friday"

    assert nil ==
             mention(ctx, "oc_a", provider_call: provider_call, channel_mention_query: "lunch")

    assert calls.() == []
  end

  test "pending connect, disabled connect, and mid-read TOCTOU changes fail closed without re-querying",
       ctx do
    # Chat grant paused mid-read returns nil directly without a second store query.
    pause_reads = :atomics.new(1, [])

    pause_reader = fn project_id, opts ->
      :atomics.add(pause_reads, 1, 1)
      res = TriageProductRuntime.list_active_context(project_id, opts)
      {:ok, _} = Store.set_chat_enabled(ctx.tenant_id, "feishu", @connect, "oc_b", false)
      res
    end

    assert nil == mention(ctx, "oc_b", context_reader: pause_reader)
    assert :atomics.get(pause_reads, 1) == 1

    # Connect epoch bump mid-read returns nil.
    bump_reader = fn project_id, opts ->
      res = TriageProductRuntime.list_active_context(project_id, opts)
      {:ok, _} = CasRecord.update(ctx.key, &Map.put(&1, "knowledge_resync_epoch", 1))
      res
    end

    assert nil == mention(ctx, "oc_a", context_reader: bump_reader)

    # Pending connect returns nil and stays pending.
    {:ok, _} = CasRecord.update(ctx.key, &Map.put(&1, "knowledge_resync_pending", true))
    assert nil == mention(ctx, "oc_a", [])
    assert {:ok, %{"knowledge_resync_pending" => true}} = CasRecord.get(ctx.key)

    # Disabled connect returns nil.
    {:ok, _} =
      CasRecord.update(ctx.key, fn rec ->
        rec
        |> Map.put("knowledge_resync_pending", false)
        |> Map.put("disabled_at", "2026-02-02T00:01:00Z")
      end)

    assert nil == mention(ctx, "oc_a", [])
  end

  test "a credential in a subject, a value or their join is never carried, nor its attribution",
       ctx do
    {provider_call, _calls} = audience(%{"external" => false})

    rows = fn _project_id, _opts ->
      {:ok,
       [
         entry("e1", "Authorization", "需要管理员审批"),
         entry("e2", "db", "https://admin:hunter2@db.example.com/prod"),
         entry("e3", "rollout", "Friday")
       ]}
    end

    %{content: content} = mention(ctx, "oc_a", provider_call: provider_call, context_reader: rows)
    [_frame, json] = String.split(content, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")

    assert Jason.decode!(json)["entries"] == [
             %{
               "kind" => "project_fact",
               "subject" => "rollout",
               "value" => "Friday",
               "scope" => "channel"
             }
           ]

    refute content =~ "actor_id"
  end

  test "long multibyte entries are carried whole, cut by count to the delivery budget", ctx do
    {provider_call, _calls} = audience(%{"external" => false})
    # 2,000 characters, 6,000 bytes: the longest value the write side accepts.
    long = String.duplicate("回", 2_000)
    one = fn _project_id, _opts -> {:ok, [entry("e1", "rollout", long)]} end

    %{content: content} = mention(ctx, "oc_a", provider_call: provider_call, context_reader: one)
    [_frame, json] = String.split(content, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")
    assert [%{"subject" => "rollout", "value" => ^long}] = Jason.decode!(json)["entries"]

    many = fn _project_id, _opts ->
      {:ok, Enum.map(1..8, &entry("e#{&1}", "rollout #{&1}", long))}
    end

    %{content: content} = mention(ctx, "oc_a", provider_call: provider_call, context_reader: many)
    assert byte_size(content) <= 13_984
    [_frame, json] = String.split(content, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")

    assert [{"rollout 1", ^long}, {"rollout 2", ^long}] =
             Enum.map(Jason.decode!(json)["entries"], &{&1["subject"], &1["value"]})

    # 728 characters of 4 code points each: 8,008 bytes.
    emoji = String.duplicate("👩‍💻", 728)
    one = fn _project_id, _opts -> {:ok, [entry("e1", "rollout", emoji)]} end

    %{content: content} = mention(ctx, "oc_a", provider_call: provider_call, context_reader: one)
    [_frame, json] = String.split(content, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")
    assert [%{"value" => ^emoji}] = Jason.decode!(json)["entries"]
  end

  test "a slow or failing read gives nothing and leaves the caller running", ctx do
    slow = fn _project_id, _opts ->
      SystemsClock.sleep(5_000)
      {:ok, []}
    end

    failing = fn _project_id, _opts -> raise "store down" end

    assert nil == mention(ctx, "oc_a", context_reader: slow, channel_knowledge_timeout_ms: 50)
    assert nil == mention(ctx, "oc_a", context_reader: failing)
    assert Process.alive?(self())
  end

  defp mention(ctx, chat_id, opts, metadata \\ %{}) do
    Knowledge.mention_pre_delivery(
      %{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id},
      %{"agent_id" => ctx.router_id},
      Map.merge(
        %{
          "provider" => "feishu",
          "connect_id" => @connect,
          "chat_id" => chat_id,
          "chat_type" => "group",
          "sender_open_id" => "ou_1"
        },
        metadata
      ),
      if(chat_id == "oc_a", do: "src-a", else: "src-" <> chat_id),
      Keyword.merge([command_text: "@Comma rollout", channel_mention_query: "rollout"], opts)
    )
  end

  defp record(ctx, grant, subject, value) do
    entry_id = "legacy-mention-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    ref = "feishu://#{@connect}/#{grant.chat_id}/om_1"
    {lp, sp} = if grant.provider == "slack", do: {nil, "slack"}, else: {grant.provider, nil}

    payload = %{
      "knowledge_scope" => "channel",
      "channel_key" => grant.channel_key,
      "connect_id" => grant.connect_id,
      "authority_generation" => grant.authority_generation,
      "subject" => subject,
      "value" => value,
      "source_refs" => [ref],
      "source_attribution" => [
        %{
          "source_ref" => ref,
          "actor_id" => "#{grant.provider}:ou_1",
          "message_ts" => "2026-02-01T00:01:00.000Z",
          "ts_verified" => true
        }
      ]
    }

    Repo.query!(
      """
      INSERT INTO triage_channel_context_entries
        (entry_id, tenant_id, project_id, agent_id, provider, lark_provider, slack_provider,
         connect_id, chat_id, authority_generation, kind, subject_key, value_key, evidence_key, state, payload)
      VALUES ($1,$2,$3,'agent-1',$4,$5,$6,$7,$8,$9,'decision',$10,$11,$12,'active',$13)
      """,
      [
        entry_id,
        grant.tenant_id,
        ctx.project_id,
        grant.provider,
        lp,
        sp,
        grant.connect_id,
        grant.chat_id,
        grant.authority_generation,
        SalixStore.Crypto.hex(["mention-subj", entry_id, subject]),
        SalixStore.Crypto.hex(["mention-val", entry_id, value]),
        SalixStore.Crypto.hex(["mention-ev", entry_id, ref]),
        payload
      ]
    )

    {:ok, entry_id}
  end

  defp add_chat(ctx, chat_id) do
    {:ok, chat} =
      Store.add_or_enable_chat(
        %{
          tenant_id: ctx.tenant_id,
          provider: "feishu",
          connect_id: @connect,
          group_id: ctx.group_id,
          chat_id: chat_id,
          chat_name: chat_id,
          knowledge_project_id: ctx.project_id
        },
        now: @t0
      )

    %{
      tenant_id: ctx.tenant_id,
      provider: "feishu",
      connect_id: @connect,
      chat_id: chat_id,
      channel_key: "feishu:#{chat_id}",
      authority_generation: chat.authority_generation
    }
  end

  # The live audience as Feishu reads it, and the chats it was asked about.
  defp audience(chat) do
    {:ok, calls} = Agent.start_link(fn -> [] end)

    {fn "feishu", _agent, _connect, "get_chat", %{"chat_id" => chat_id} ->
       Agent.update(calls, &(&1 ++ [chat_id]))
       {:ok, chat}
     end, fn -> Agent.get(calls, & &1) end}
  end

  defp decision(subject, value, ref) do
    %{
      "kind" => "decision",
      "subject" => subject,
      "value" => value,
      "confidence" => "explicit",
      "source_refs" => [ref],
      "source_attribution" => [
        %{
          "source_ref" => ref,
          "actor_id" => "feishu:ou_1",
          "message_ts" => "2026-02-02T00:00:10.000Z",
          "ts_verified" => true
        }
      ]
    }
  end

  defp entry(id, subject, value) do
    %{
      entry_id: id,
      kind: "project_fact",
      payload: %{
        "subject" => subject,
        "value" => value,
        "knowledge_scope" => "channel",
        "source_attribution" => [%{"actor_id" => "feishu:ou_1"}]
      }
    }
  end
end
