defmodule SalixIM.ChatPresenceTest do
  use SystemsClock.Case, async: false

  require SystemsRuntime.Proc

  alias SalixIM.{ChatPresence, LarkInbound, ProviderConnects, ProviderHTTP, SignalConnects}
  alias SalixIM.ChatPresence.{Dashboard, Observed, Slack, Worker}
  alias SalixIM.Provider.Slack.AudiencePlacement
  alias SalixIM.ProviderObservations
  alias SalixStore.{CasRecord, IMChatPresence, Ids, Keys, Repo, S3}

  @join "im.chat.member.bot.added_v1"
  @leave "im.chat.member.bot.deleted_v1"
  @disband "im.chat.disbanded_v1"
  @day_ms 86_400_000

  defmodule SignalGroups do
    def group_memberships(account, peers) do
      case SystemsRuntime.get_env(:salix_im, :chat_presence_group_lists)[account] do
        {:ok, groups} -> {:ok, Enum.filter(groups, &(&1["peer"] in peers))}
        {:error, _} = error -> error
      end
    end
  end

  setup do
    SystemsClock.manual()
    original = Req.default_options()
    Req.default_options(Keyword.put(original, :plug, {Req.Test, __MODULE__}))

    prior_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    on_exit(fn ->
      Repo.query!("DELETE FROM im_chat_presence WHERE tenant_id = $1", [tenant])
      Repo.query!("DELETE FROM im_chat_presence_connects WHERE tenant_id = $1", [tenant])
      Req.default_options(original)
      SystemsRuntime.put_env(:salix_store, :s3_backend, prior_s3)
      SystemsClock.reset()
    end)

    assert {:ok, _} = CasRecord.create(Keys.ctl_tenant(tenant), %{"product" => "cft"})

    assert {:ok, _} =
             CasRecord.create(Keys.ctl_group(group), %{
               "tenant_id" => tenant,
               "group_id" => group,
               "router_conversation_id" => "fixture"
             })

    %{tenant: tenant, group: group}
  end

  for provider <- ["feishu", "lark"] do
    test "#{provider} publishes all pages, preserves the snapshot on failures, and converges after retry",
         ctx do
      provider = unquote(provider)
      connect = connect(ctx, provider, %{"member_scope" => "external"})
      assert :ok = ChatPresence.register_connect(connect)
      assert {:ok, lease} = ChatPresence.claim_due()

      stub_pages(%{
        nil =>
          page(
            [
              chat("oc_stale", false),
              chat("oc_external", true),
              chat("oc_dm", false, "p2p"),
              Map.put(chat("oc_disbanded", false), "chat_status", "dissolved")
            ],
            "page-2"
          ),
        "page-2" => page([chat("oc_unknown", nil)])
      })

      assert :ok = ChatPresence.reconcile(lease)

      assert %{
               exact_total: 3,
               actual_total_upper_bound: 3,
               buckets: %{external: 1, internal: 0, unknown_observed: %{min: 2, max: 2}}
             } = coverage(ctx, [connect])

      assert [
               ["#{provider}:tenant:oc_external", "platform_flag_external"],
               ["#{provider}:tenant:oc_stale", "connect_policy_unverified"],
               ["#{provider}:tenant:oc_unknown", "platform_flag_missing"]
             ] ==
               Repo.query!(
                 "SELECT dedupe_key, boundary_basis FROM im_chat_presence WHERE tenant_id = $1 ORDER BY chat_id",
                 [ctx.tenant]
               ).rows

      SystemsClock.advance(@day_ms + 1)
      assert {:ok, lease} = ChatPresence.claim_due()
      stub_pages(%{nil => page([chat("oc_partial", true)], "page-2"), "page-2" => 403})
      assert {:error, :forbidden} = ChatPresence.reconcile(lease)

      assert [["forbidden"]] =
               Repo.query!(
                 "SELECT last_error FROM im_chat_presence_connects WHERE connect_id = $1",
                 [
                   connect["connect_id"]
                 ]
               ).rows

      assert %{exact_total: nil, actual_total_upper_bound: nil, observed_range: %{min: 3, max: 3}} =
               coverage(ctx, [connect])

      SystemsClock.advance(900_001)
      assert {:ok, lease} = ChatPresence.claim_due()
      stub_pages(%{nil => page([chat("oc_partial", true)], "page-2"), "page-2" => :rate_limited})
      assert {:error, :rate_limited} = ChatPresence.reconcile(lease)
      assert %{observed_range: %{min: 3, max: 3}, exact_total: nil} = coverage(ctx, [connect])

      SystemsClock.advance(900_001)
      assert {:ok, lease} = ChatPresence.claim_due()

      stub_pages(%{
        nil => page([chat("oc_partial", true)], "repeated"),
        "repeated" => page([], "repeated")
      })

      assert {:error, :invalid_pagination} = ChatPresence.reconcile(lease)
      assert %{observed_range: %{min: 3, max: 3}} = coverage(ctx, [connect])

      SystemsClock.advance(900_001)
      assert {:ok, lease} = ChatPresence.claim_due()
      stub_pages(%{nil => page([chat("oc_external", true)])})
      assert :ok = ChatPresence.reconcile(lease)
      assert %{exact_total: 1, observed_range: %{min: 1, max: 1}} = coverage(ctx, [connect])

      SystemsClock.advance(2 * @day_ms + 1)
      assert %{exact_total: nil, freshness: %{stale_connects: 1}} = coverage(ctx, [connect])
    end

    test "#{provider} records the bot added by a person outside the Group's inbound whitelist",
         ctx do
      provider = unquote(provider)
      connect = connect(ctx, provider, %{"events" => "socket"})

      assert {:ok, _} =
               CasRecord.update(Keys.ctl_group(ctx.group), fn group ->
                 Map.put(group, "inbound_whitelist", %{"restricted" => true, "members" => []})
               end)

      # The operator is on no list: no welcome, nothing for the Router, but
      # the bot's presence in the chat is real.
      dispatch(connect, @join, "oc_outsider", now_ms())

      assert [[true]] =
               Repo.query!(
                 "SELECT present FROM im_chat_presence WHERE tenant_id = $1 AND chat_id = $2",
                 [ctx.tenant, "oc_outsider"]
               ).rows
    end

    test "#{provider} join, removal and disband use the verified socket ingress", ctx do
      provider = unquote(provider)
      connect = connect(ctx, provider, %{"events" => "socket"})
      initial = now_ms()

      dispatch(connect, @join, "oc_one", initial)
      dispatch(connect, @join, "oc_two", initial)

      assert %{exact_total: nil, buckets: %{internal: 2}} = coverage(ctx, [connect])

      SystemsClock.advance(1)
      dispatch(connect, @leave, "oc_one", now_ms())
      dispatch(connect, @disband, "oc_two", now_ms())
      dispatch(connect, @join, "oc_one", initial)
      dispatch(connect, @join, "oc_two", now_ms())

      assert %{observed_range: %{min: 0, max: 0}} = coverage(ctx, [connect])

      assert [[false, 2], [false, 2]] =
               Repo.query!(
                 "SELECT present, revision FROM im_chat_presence WHERE tenant_id = $1 ORDER BY chat_id",
                 [ctx.tenant]
               ).rows

      assert {:ok, lease} = ChatPresence.claim_due()

      stub_pages(%{
        nil =>
          page(
            [
              Map.put(chat("oc_one", false), "chat_status", "dissolved"),
              Map.put(chat("oc_two", false), "chat_status", "dissolved_save")
            ],
            "page-2"
          ),
        "page-2" => %{"has_more" => true, "page_token" => "page-3", "items" => nil},
        "page-3" => %{"has_more" => false}
      })

      assert :ok = ChatPresence.reconcile(lease)
      assert %{exact_total: 0, observed_range: %{min: 0, max: 0}} = coverage(ctx, [connect])
    end

    test "#{provider} member scope change immediately withdraws the previous boundary and exactness",
         ctx do
      provider = unquote(provider)
      connect = connect(ctx, provider, %{"member_scope" => "organization"})
      assert :ok = ChatPresence.register_connect(connect)
      assert {:ok, lease} = ChatPresence.claim_due()
      stub_pages(%{nil => page([chat("oc_org", false), chat("oc_external", true)])})
      assert :ok = ChatPresence.reconcile(lease)
      assert %{exact_total: 2, buckets: %{internal: 1, external: 1}} = coverage(ctx, [connect])

      assert {:ok, %{"coverage_config_version" => 1} = updated} =
               set_member_scope(connect, "external")

      assert %{
               exact_total: nil,
               buckets: %{internal: 0, external: 1, unknown_observed: %{min: 1, max: 1}}
             } = coverage(ctx, [updated])

      assert {:ok, _new_lease} = ChatPresence.claim_due()
    end
  end

  test "a concurrent scope write uses the value inside CAS", ctx do
    connect = connect(ctx, "lark", %{"member_scope" => "external"})

    request =
      SystemsRuntime.Task.async(fn ->
        SystemsRuntime.Proc.receive do
          :start -> set_member_scope(connect, "external")
        end
      end)

    key = Keys.ctl_im_connect(ctx.group, connect["connect_id"])
    assert :ok = S3.Fake.set_fault_for(request.pid, {:pause, :get, key})
    SystemsRuntime.Proc.send(request.pid, :start)
    assert :ok = S3.Fake.await_pause()

    try do
      assert {:ok, %{"coverage_config_version" => 1} = organization} =
               set_member_scope(connect, "organization")

      assert {:ok, lease} = ChatPresence.claim_due()
      stub_pages(%{nil => page([chat("oc_one", false)])})
      assert :ok = ChatPresence.reconcile(lease)
      assert %{exact_total: 1, buckets: %{internal: 1}} = coverage(ctx, [organization])
    after
      S3.Fake.release_pause()
    end

    assert {:ok, %{"coverage_config_version" => 2} = external} =
             SystemsRuntime.Task.await(request, :infinity)

    assert_unknown_without_exactness(ctx, external)
  end

  test "the current scope suppresses an old snapshot after the post-commit callback fails", ctx do
    connect = connect(ctx, "feishu")
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()
    stub_pages(%{nil => page([chat("oc_one", false)])})
    assert :ok = ChatPresence.reconcile(lease)
    assert %{exact_total: 1, buckets: %{internal: 1}} = coverage(ctx, [connect])

    # The canonical scope write needs the Group and Connect. Only the
    # projection callback then reads the tenant's CFT product marker.
    assert :ok = S3.Fake.set_fault({:fail, 503, :get, Keys.ctl_tenant(ctx.tenant)})

    assert {:ok, %{"coverage_config_version" => 1} = external} =
             set_member_scope(connect, "external")

    assert :empty = ChatPresence.claim_due()

    assert [[0, true]] =
             Repo.query!(
               "SELECT config_version, org_boundary_trusted FROM im_chat_presence_connects WHERE connect_id = $1",
               [connect["connect_id"]]
             ).rows

    assert_unknown_without_exactness(ctx, external)
  end

  test "a complete pass replaces an earlier departure delivered during provider enumeration",
       ctx do
    connect = connect(ctx, "lark", %{"events" => "socket"})
    old_time = now_ms()
    dispatch(connect, @join, "oc_rejoined", old_time)
    SystemsClock.advance(2)
    assert {:ok, lease} = ChatPresence.claim_due()

    Req.Test.stub(__MODULE__, fn conn ->
      SystemsClock.advance(1)
      dispatch(connect, @leave, "oc_rejoined", old_time)
      assert %{observed_range: %{min: 0, max: 0}} = coverage(ctx, [connect])
      reply(conn, page([chat("oc_rejoined", false)]))
    end)

    assert :ok = ChatPresence.reconcile(lease)
    assert %{exact_total: 1} = coverage(ctx, [connect])
    dispatch(connect, @leave, "oc_rejoined", old_time)
    assert %{exact_total: 1} = coverage(ctx, [connect])
  end

  test "a complete pass preserves newer departures and joins while its snapshot is in flight",
       ctx do
    connect = connect(ctx, "lark", %{"events" => "socket"})
    dispatch(connect, @join, "oc_left", now_ms())
    SystemsClock.advance(2)
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()

    Req.Test.stub(__MODULE__, fn conn ->
      SystemsClock.advance(1)
      dispatch(connect, @leave, "oc_left", now_ms())
      dispatch(connect, @join, "oc_late", now_ms())
      reply(conn, page([chat("oc_left", false)]))
    end)

    assert :ok = ChatPresence.reconcile(lease)
    assert %{exact_total: nil, observed_range: %{min: 1, max: 1}} = coverage(ctx, [connect])

    assert [[false], [true]] =
             Repo.query!(
               "SELECT present FROM im_chat_presence WHERE tenant_id = $1 ORDER BY chat_id DESC",
               [ctx.tenant]
             ).rows
  end

  test "stale leases cannot publish across lease expiry or generation replacement", ctx do
    connect = connect(ctx, "feishu")
    scope = scope(connect)

    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, old_lease} = ChatPresence.claim_due(10)
    assert :empty = ChatPresence.claim_due(10)

    SystemsClock.advance(11)
    assert {:ok, lease} = ChatPresence.claim_due()
    assert {:error, :stale_lease} = IMChatPresence.checkpoint(old_lease, "stale", now())
    assert {:error, :stale_lease} = IMChatPresence.complete(old_lease, [], now(), now())

    replacement = %{scope | "installation_generation" => "new-generation"}
    assert :ok = ChatPresence.register(replacement, "complete")
    assert :ok = ChatPresence.register(scope, "complete")
    assert {:error, :stale_lease} = IMChatPresence.complete(lease, [], now(), now())

    assert {:ok, %{"installation_generation" => "new-generation"}} = ChatPresence.claim_due()
  end

  test "checkpoint extends a lease and an expired holder can fail until a new worker takes it",
       ctx do
    connect = connect(ctx, "feishu")
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due(100)

    SystemsClock.advance(80)
    assert {:ok, renewed} = IMChatPresence.checkpoint(lease, "next-page", now())
    SystemsClock.advance(30)
    assert :empty = ChatPresence.claim_due(100)
    assert {:error, :stale_lease} = IMChatPresence.fail(lease, "old", now(), now())

    SystemsClock.advance(100)
    assert :ok = IMChatPresence.fail(renewed, "expired", now(), now())

    assert [["expired"]] =
             Repo.query!(
               "SELECT last_error FROM im_chat_presence_connects WHERE connect_id = $1",
               [connect["connect_id"]]
             ).rows

    assert {:ok, expired} = ChatPresence.claim_due(10)
    SystemsClock.advance(11)
    assert {:ok, current} = ChatPresence.claim_due()
    assert {:error, :stale_lease} = IMChatPresence.fail(expired, "replaced", now(), now())
    assert :ok = IMChatPresence.fail(current, "current", now(), now())
  end

  for takeover? <- [false, true] do
    test "reconcile records expiration only for the current lease (takeover=#{takeover?})", ctx do
      takeover? = unquote(takeover?)
      connect = connect(ctx, "feishu")
      assert :ok = ChatPresence.register_connect(connect)
      assert {:ok, first} = ChatPresence.claim_due()
      stub_pages(%{nil => page([chat("oc_one", false)])})
      assert :ok = ChatPresence.reconcile(first)

      SystemsClock.advance(@day_ms + 1)
      assert {:ok, expired} = ChatPresence.claim_due(10)

      Req.Test.stub(__MODULE__, fn conn ->
        SystemsClock.advance(11)

        if takeover? do
          assert {:ok, _replacement} = ChatPresence.claim_due()
          reply(conn, page([chat("oc_other", false)]))
        else
          reply(conn, page([chat("oc_other", false)], "next"))
        end
      end)

      assert {:error, :stale_lease} = ChatPresence.reconcile(expired)

      assert [[error, held?]] =
               Repo.query!(
                 "SELECT last_error, leased_until IS NOT NULL FROM im_chat_presence_connects WHERE connect_id = $1",
                 [connect["connect_id"]]
               ).rows

      assert %{observed_range: %{min: 1, max: 1}, exact_total: exact} = coverage(ctx, [connect])

      if takeover? do
        assert {nil, true, 1} = {error, held?, exact}
      else
        assert {"lease_expired", false, nil} = {error, held?, exact}
      end
    end
  end

  test "an unregistered provider affects its own precision and the organization total", ctx do
    feishu = connect(ctx, "feishu")
    slack = connect(ctx, "slack")
    assert :ok = ChatPresence.register_connect(feishu)
    assert {:ok, lease} = ChatPresence.claim_due()
    stub_pages(%{nil => page([chat("oc_one", false)])})
    assert :ok = ChatPresence.reconcile(lease)

    assert %{
             exact_total: nil,
             per_provider: [
               %{provider: "feishu", exact_total: 1},
               %{provider: "slack", exact_total: nil, completeness: nil}
             ]
           } = coverage(ctx, [feishu, slack])
  end

  test "aggregates only active visible rows in one budget and bounds each bot provider independently",
       ctx do
    lark_a = connect(ctx, "lark")
    lark_b = connect(ctx, "lark")
    qq_a = connect(ctx, "qq")
    qq_b = connect(ctx, "qq")
    wecom = connect(ctx, "wecom")
    hidden = connect(%{ctx | group: Ids.new_group_id(ctx.tenant)}, "lark")

    for c <- [lark_a, lark_b, qq_a, qq_b, wecom, hidden] do
      assert :ok = ChatPresence.register(scope(c), "observed_only")
    end

    observe(lark_a, "oc_shared", "lark:tenant:oc_shared", "provider_tenant", "internal")
    observe(lark_a, "oc_org", "lark:tenant:oc_org", "provider_tenant", "unknown")
    observe(lark_b, "oc_shared", "lark:tenant:oc_shared", "provider_tenant", "external")
    observe(lark_b, "oc_org", "lark:tenant:oc_org", "provider_tenant", "internal")
    observe(hidden, "oc_org", "lark:tenant:oc_org", "provider_tenant", "external")
    observe(qq_a, "a", "qq:one:a", "bot", "unknown")
    observe(qq_a, "b", "qq:one:b", "bot", "unknown")
    observe(qq_b, "a", "qq:two:a", "bot", "unknown")
    observe(wecom, "a", "wecom:one:a", "bot", "unknown")

    old = Map.put(lark_a, "connect_generation", "before-current")
    observe(old, "oc_old", "lark:tenant:oc_old", "provider_tenant", "external")

    active = [lark_a, lark_b, qq_a, qq_b, wecom, hidden]

    assert %{
             observed_range: %{min: 5, max: 6},
             exact_total: nil,
             actual_total_upper_bound: nil,
             buckets: %{external: 1, internal: 1, unknown_observed: %{min: 3, max: 4}}
           } = coverage(ctx, active)

    assert {:error, :budget_exceeded} =
             ChatPresence.aggregate(ctx.tenant, [ctx.group], installations(active), row_budget: 7)

    assert %{observed_range: %{min: 3, max: 3}, exact_total: nil} =
             coverage(ctx, [qq_a, wecom])
  end

  test "Signal reads the binding intersection and drops an unbound or departed group", ctx do
    SystemsClock.reset()
    SystemsClock.manual(epoch: ~U[2026-12-02 11:00:00.000500Z])

    prior_port = SystemsRuntime.get_env(:salix_im, :signal_account_mod)
    SystemsRuntime.put_env(:salix_im, :signal_account_mod, SignalGroups)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_im, :signal_account_mod, prior_port)
      SystemsRuntime.delete_env(:salix_im, :chat_presence_group_lists)
    end)

    # Use the owner to write these bindings, including the Signal group election.
    assert {:ok, _} = SignalConnects.ensure_signal_im_connect(ctx.tenant, ctx.group)
    assert {:ok, active} = bind(ctx, "group:active", "group")
    assert {:ok, departed} = bind(ctx, "group:departed", "group")
    assert {:ok, _} = bind(ctx, "group:never-joined", "group")
    assert {:ok, _} = bind(ctx, "person", "user")

    id = active["connect_id"]

    assert {:ok, %{"coverage_config_version" => 3} = current} =
             CasRecord.get(Keys.ctl_im_connect(ctx.group, id))

    assert :ok = ChatPresence.register_connect(current)
    assert {:ok, lease} = ChatPresence.claim_due()
    signal_groups(["group:active", "group:departed", "group:unbound"])
    assert :ok = ChatPresence.reconcile(lease)

    assert %{exact_total: 2, buckets: %{unknown_observed: %{min: 2, max: 2}}} =
             coverage(ctx, [current])

    # The binding timestamp has millisecond precision.
    assert {:ok, %{"coverage_config_version" => 4} = current, _} =
             SignalConnects.remove_binding(ctx.tenant, ctx.group, active["binding"]["binding_id"])

    assert %{exact_total: nil, observed_range: %{min: 1, max: 1}} = coverage(ctx, [current])

    SystemsClock.advance(@day_ms + 1)
    assert {:ok, lease} = ChatPresence.claim_due()
    signal_groups(["group:active", "group:unbound"])
    assert :ok = ChatPresence.reconcile(lease)
    assert %{exact_total: 0} = coverage(ctx, [current])

    assert [[false], [false]] =
             Repo.query!("SELECT present FROM im_chat_presence WHERE connect_id = $1", [
               departed["connect_id"]
             ]).rows

    # This binding changes the set of candidates while the current snapshot is fresh.
    assert {:ok, %{"connect" => %{"coverage_config_version" => 5} = current}} =
             bind(ctx, "group:new", "group")

    assert {:ok, %{"connect" => %{"coverage_config_version" => 5}}} =
             bind(ctx, "group:new", "group")

    assert %{exact_total: nil, observed_range: %{min: 0, max: 0}} = coverage(ctx, [current])
    assert {:ok, lease} = ChatPresence.claim_due()
    signal_groups(["group:new"])
    assert :ok = ChatPresence.reconcile(lease)
    assert %{exact_total: 1} = coverage(ctx, [current])

    SystemsClock.advance(@day_ms + 1)
    assert {:ok, lease} = ChatPresence.claim_due()

    SystemsRuntime.put_env(:salix_im, :chat_presence_group_lists, %{
      "account" => {:error, :connection}
    })

    assert {:error, :read_failed} = ChatPresence.reconcile(lease)
    assert %{exact_total: nil, observed_range: %{min: 1, max: 1}} = coverage(ctx, [current])
  end

  test "Slack audience places a user only with comparable IDs or explicit external flags" do
    connect = %{"workspace_id" => "T1", "enterprise_id" => "E1"}

    assert :unknown = AudiencePlacement.classify_user(%{}, %{"team_id" => ""})

    assert :unknown =
             AudiencePlacement.classify_user(connect, %{"team_id" => "", "enterprise_user" => %{}})

    assert :unknown = AudiencePlacement.classify_user(connect, %{"team_id" => "T2"})

    assert :external =
             AudiencePlacement.classify_user(connect, %{
               "team_id" => "T2",
               "enterprise_user" => %{"enterprise_id" => "E2"}
             })

    assert :external =
             AudiencePlacement.classify_user(%{"workspace_id" => "T1"}, %{"team_id" => "T2"})

    assert :external = AudiencePlacement.classify_user(connect, %{"is_stranger" => true})

    assert :unknown =
             AudiencePlacement.classify_user(connect, %{"team_id" => "T1", "deleted" => true})

    assert :unknown =
             AudiencePlacement.classify_user(connect, %{
               "team_id" => "T2",
               "is_invited_user" => true
             })

    assert :internal =
             AudiencePlacement.classify_user(connect, %{
               "team_id" => "T2",
               "enterprise_user" => %{"enterprise_id" => "E1"},
               "is_bot" => true
             })
  end

  test "Slack audits every eligible roster and falls back only on directory misses", ctx do
    connect = slack_connect(ctx)
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()

    stub_slack(fn
      "users.list", %{"team_id" => "T1", "cursor" => "users-2"} ->
        slack_data("members", [%{"id" => "U2", "team_id" => "T1"}])

      "users.list", %{"team_id" => "T1"} ->
        assert {:ok, _} =
                 CasRecord.update(
                   Keys.ctl_im_connect(ctx.group, connect["connect_id"]),
                   &Map.put(&1, "bot_username", "renamed")
                 )

        slack_data("members", [%{"id" => "U1", "team_id" => "T1"}], "users-2")

      "users.conversations", %{"cursor" => "channels-2"} ->
        slack_data("channels", [
          slack_channel("C_absent"),
          slack_channel("C_shared", %{"is_ext_shared" => true}),
          slack_channel("C_ambiguous", %{"is_shared" => true, "is_ext_shared" => nil}),
          slack_channel("C_trimmed")
        ])

      "users.conversations",
      %{"types" => "public_channel,private_channel", "exclude_archived" => "true"} = params ->
        refute Map.has_key?(params, "user")

        slack_data(
          "channels",
          [
            slack_channel("C_company"),
            slack_channel("C_guest"),
            slack_channel("C_not_member", %{"is_member" => false}),
            slack_channel("C_mpim", %{"is_mpim" => true}),
            slack_channel("C_archived", %{"is_archived" => true}),
            slack_channel("C_im", %{"is_im" => true})
          ],
          "channels-2"
        )

      "conversations.members", %{"channel" => "C_company"} ->
        slack_data("members", ["U1", "U2"])

      "conversations.members", %{"channel" => "C_guest", "cursor" => "members-2"} ->
        slack_data("members", ["UX"])

      "conversations.members", %{"channel" => "C_guest"} ->
        slack_data("members", ["U2"], "members-2")

      "conversations.members", %{"channel" => "C_ambiguous"} ->
        slack_data("members", ["U1"])

      "conversations.members", %{"channel" => "C_absent"} ->
        %{"ok" => false, "error" => "not_in_channel"}

      "conversations.members", %{"channel" => "C_trimmed"} ->
        slack_data("members", Enum.map(1..1_000, &"U#{&1}"), "more")

      "users.info", %{"user" => "UX"} ->
        %{"ok" => true, "user" => %{"id" => "UX", "team_id" => "T1", "is_restricted" => true}}
    end)

    assert :ok = ChatPresence.reconcile(lease)

    assert [
             ["C_ambiguous", "slack:E1:C_ambiguous", "shared_flag_ambiguous"],
             ["C_company", "slack:E1:C_company", "member_audit_org_connect"],
             ["C_guest", "slack:E1:C_guest", "member_audit_external"],
             ["C_shared", "slack:shared:C_shared", "platform_flag_external"],
             ["C_trimmed", "slack:E1:C_trimmed", "member_list_truncated"]
           ] ==
             Repo.query!(
               "SELECT chat_id, dedupe_key, boundary_basis FROM im_chat_presence WHERE tenant_id = $1 ORDER BY chat_id",
               [ctx.tenant]
             ).rows

    assert %{exact_total: 5, buckets: %{external: 2, internal: 1}} = coverage(ctx, [connect])
  end

  test "dashboard shows only verified public names and paginates without provider IDs", ctx do
    connect = slack_connect(ctx)
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()

    channels =
      for i <- 1..51 do
        slack_channel("C_fixture_#{i}", %{
          "name" => if(i == 1, do: "restricted-name", else: "engineering-#{i}"),
          "is_channel" => true,
          "is_private" => i == 1,
          "is_ext_shared" => true
        })
      end

    stub_slack(fn
      "users.list", _ ->
        slack_data("members", [])

      "users.conversations", %{"cursor" => "40"} ->
        slack_data("channels", Enum.drop(channels, 40))

      "users.conversations", %{"cursor" => "20"} ->
        slack_data("channels", Enum.slice(channels, 20, 20), "40")

      "users.conversations", _ ->
        slack_data("channels", Enum.take(channels, 20), "20")
    end)

    assert :ok = ChatPresence.reconcile(lease)
    dashboard = ChatPresence.Dashboard
    filters = %{group_id: nil, provider: "slack", boundary: "external", offset: 0}
    assert {:ok, first} = dashboard.chats(ctx.tenant, [ctx.group], filters)
    assert first.summary.exact_total == 51
    assert length(first.items) == 50
    assert first.next_cursor == "50"
    assert first.previous_cursor == nil
    assert Enum.count(first.items, &is_nil(&1.name)) == 1
    assert Enum.any?(first.items, &(&1.name == "engineering-2"))

    key = :group_coverage_dashboard_names_since
    since = SystemsRuntime.get_env(:salix_im, key)
    SystemsRuntime.put_env(:salix_im, key, nil)

    try do
      assert {:ok, %{items: masked}} = dashboard.chats(ctx.tenant, [ctx.group], filters)
      assert length(masked) == 50
      assert Enum.all?(masked, &is_nil(&1.name))
    after
      SystemsRuntime.put_env(:salix_im, key, since)
    end

    refute inspect(first.items) =~ "C_fixture_"
    refute inspect(first.items) =~ "restricted-name"

    assert {:ok, second} = dashboard.chats(ctx.tenant, [ctx.group], %{filters | offset: 50})
    assert length(second.items) == 1
    assert second.next_cursor == nil
    assert second.previous_cursor == "0"

    # A newer partial observation withdraws the presentation name until another full pass.
    SystemsClock.advance(1)
    observe(connect, "C_fixture_2", "slack:shared:C_fixture_2", "global", "external")
    assert {:ok, next} = dashboard.chats(ctx.tenant, [ctx.group], filters)
    refute Enum.any?(next.items, &(&1.name == "engineering-2"))
  end

  for provider <- ["feishu", "lark"] do
    test "#{provider} dashboard chat list shows group names without Slack env gate and across overlapping swarms",
         ctx do
      provider = unquote(provider)
      key = :group_coverage_dashboard_names_since
      since = SystemsRuntime.get_env(:salix_im, key)
      SystemsRuntime.put_env(:salix_im, key, nil)
      on_exit(fn -> SystemsRuntime.put_env(:salix_im, key, since) end)

      second_group = Ids.new_group_id(ctx.tenant)

      assert {:ok, _} =
               CasRecord.create(Keys.ctl_group(second_group), %{
                 "tenant_id" => ctx.tenant,
                 "group_id" => second_group,
                 "router_conversation_id" => "router-2"
               })

      first = connect(ctx, provider, %{"events" => "socket"})
      second = connect(%{ctx | group: second_group}, provider, %{"events" => "socket"})

      assert :ok = ChatPresence.register_connect(first)
      assert {:ok, lease_a} = ChatPresence.claim_due()

      stub_pages(%{
        nil =>
          page([
            Map.put(chat("oc_named", false), "name", "  Product Ops  "),
            Map.put(chat("oc_blank", false), "name", "   "),
            Map.put(chat("oc_shared", false), "name", "Old Room Name")
          ])
      })

      assert :ok = ChatPresence.reconcile(lease_a)

      SystemsClock.advance(1_000)
      dispatch(first, @join, "oc_joined", now_ms(), %{"name" => "Launch Room"})

      SystemsClock.advance(1_000)
      assert :ok = ChatPresence.register_connect(second)
      assert {:ok, lease_b} = ChatPresence.claim_due()

      stub_pages(%{
        nil =>
          page([
            Map.put(chat("oc_shared", false), "name", "Renamed Room"),
            Map.put(chat("oc_named", false), "name", "")
          ])
      })

      assert :ok = ChatPresence.reconcile(lease_b)

      filters = %{group_id: nil, provider: provider, boundary: nil, offset: 0}

      assert {:ok, %{items: items}} =
               Dashboard.chats(ctx.tenant, [ctx.group, second_group], filters)

      names = Enum.map(items, & &1.name)
      assert "Product Ops" in names
      assert "Renamed Room" in names
      assert "Launch Room" in names
      assert Enum.count(names, &is_nil/1) == 1
      refute "Old Room Name" in names
      refute inspect(items) =~ "oc_"
    end
  end

  test "a warm coverage summary avoids S3 and tracks connect lifecycle changes", ctx do
    connect = slack_connect(ctx)
    groups = [ctx.group]

    S3.Fake.reset_read_log()
    assert {:ok, %{per_provider: [%{provider: "slack"}]}} = Dashboard.summary(ctx.tenant, groups)
    assert Enum.any?(S3.Fake.read_log(), &match?({:list, _, _}, &1))

    S3.Fake.reset_read_log()
    assert {:ok, %{per_provider: [%{provider: "slack"}]}} = Dashboard.summary(ctx.tenant, groups)
    assert S3.Fake.read_log() == []

    assert :ok = ProviderConnects.disable_im_connect(ctx.tenant, ctx.group, connect["connect_id"])
    assert {:ok, %{per_provider: [], exact_total: 0}} = Dashboard.summary(ctx.tenant, groups)

    assert :ok = ProviderConnects.enable_im_connect(ctx.tenant, ctx.group, connect["connect_id"])

    assert {:ok, %{per_provider: [%{provider: "slack"}]}} = Dashboard.summary(ctx.tenant, groups)
  end

  test "Slack names from before a rollback stay hidden when publication restarts", ctx do
    key = :group_coverage_dashboard_names_since
    since = SystemsRuntime.get_env(:salix_im, key)
    on_exit(fn -> SystemsRuntime.put_env(:salix_im, key, since) end)

    connect = slack_connect(ctx)
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()

    channel =
      slack_channel("C_converted", %{
        "name" => "formerly-public",
        "is_channel" => true,
        "is_private" => false,
        "is_ext_shared" => true
      })

    stub_slack(fn
      "users.list", _ -> slack_data("members", [])
      "users.conversations", _ -> slack_data("channels", [channel])
    end)

    SystemsClock.advance(1_000)
    assert :ok = ChatPresence.reconcile(lease)

    groups = [ctx.group]
    filters = %{group_id: nil, provider: "slack", boundary: nil, offset: 0}

    assert {:ok, %{items: [%{name: "formerly-public"}]}} =
             Dashboard.chats(ctx.tenant, groups, filters)

    SystemsRuntime.put_env(:salix_im, key, nil)
    assert {:ok, %{items: [%{name: nil}]}} = Dashboard.chats(ctx.tenant, groups, filters)

    # The old ingress consumes the conversion without updating the coverage projection.
    still_public = %{channel | "id" => "C_public", "name" => "engineering"}
    converted = %{channel | "is_private" => true}

    stub_slack(fn
      "users.list", _ -> slack_data("members", [])
      "users.conversations", _ -> slack_data("channels", [converted, still_public])
    end)

    SystemsClock.advance(1_000)
    SystemsRuntime.put_env(:salix_im, key, SystemsClock.utc_now())
    assert {:ok, %{items: [%{name: nil}]}} = Dashboard.chats(ctx.tenant, groups, filters)

    assert :ok = ChatPresence.request_refresh(connect)
    SystemsClock.advance(6_000)
    assert {:ok, lease} = ChatPresence.claim_due()
    SystemsClock.advance(1_000)
    assert :ok = ChatPresence.reconcile(lease)

    assert {:ok, %{items: [%{name: nil}, %{name: "engineering"}]}} =
             Dashboard.chats(ctx.tenant, groups, filters)
  end

  test "a signed Slack private conversion withdraws the public name and fences an in-flight snapshot",
       ctx do
    connect = slack_connect(ctx)
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()

    channel =
      slack_channel("C_public", %{
        "name" => "engineering",
        "is_channel" => true,
        "is_private" => false,
        "is_ext_shared" => true
      })

    stub_slack(fn
      "users.list", _ -> slack_data("members", [])
      "users.conversations", _ -> slack_data("channels", [channel])
    end)

    assert :ok = ChatPresence.reconcile(lease)
    filters = %{group_id: nil, provider: "slack", boundary: nil, offset: 0}
    groups = [ctx.group]

    assert {:ok, %{items: [%{name: "engineering"}]}} =
             Dashboard.chats(ctx.tenant, groups, filters)

    assert :ok = ChatPresence.request_refresh(connect)
    SystemsClock.advance(6_000)
    assert {:ok, old_lease} = ChatPresence.claim_due()
    SystemsClock.advance(1_000)

    slack_private_conversion(connect, "C_public")

    assert {:ok, %{items: [%{name: nil}]}} = Dashboard.chats(ctx.tenant, groups, filters)

    assert {:error, :stale_lease} = ChatPresence.reconcile(old_lease)
    assert {:ok, %{items: [%{name: nil}]}} = Dashboard.chats(ctx.tenant, groups, filters)
  end

  test "a private conversion during first enumeration cannot certify an empty install", ctx do
    connect = slack_connect(ctx)
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()
    SystemsClock.advance(1_000)

    channel =
      slack_channel("C_first", %{
        "name" => "formerly-public",
        "is_channel" => true,
        "is_private" => false,
        "is_ext_shared" => true
      })

    stub_slack(fn
      "users.list", _ ->
        slack_data("members", [])

      "users.conversations", _ ->
        fetched = slack_data("channels", [channel])
        slack_private_conversion(connect, "C_first")
        fetched
    end)

    assert {:error, :stale_lease} = ChatPresence.reconcile(lease)
    filters = %{group_id: nil, provider: "slack", boundary: nil, offset: 0}

    assert {:ok, %{items: [], summary: %{exact_total: nil}}} =
             Dashboard.chats(ctx.tenant, [ctx.group], filters)

    assert [[nil, nil]] =
             Repo.query!(
               "SELECT dashboard_name, dashboard_name_verified_at FROM im_chat_presence WHERE tenant_id = $1 AND chat_id = 'C_first'",
               [ctx.tenant]
             ).rows
  end

  test "coverage detail uses the current allowlist when the overview version is stale", ctx do
    groups = [ctx.group]
    filters = %{group_id: nil, provider: nil, boundary: nil, offset: 0}
    assert {:ok, %{exact_total: 0}} = Dashboard.summary(ctx.tenant, groups)

    Req.Test.stub(__MODULE__, fn conn ->
      payload =
        case conn.path_info do
          ["botfixture", "getMe"] ->
            %{"ok" => true, "result" => %{"id" => 42, "username" => "fixture_bot"}}

          ["botfixture", _command] ->
            %{"ok" => true, "result" => true}
        end

      Req.Test.json(conn, payload)
    end)

    assert {:ok, telegram} =
             ProviderConnects.create_telegram_im_connect(ctx.tenant, ctx.group, %{
               "bot_token" => "fixture",
               "allowed_chat_ids" => ["-1001", "-1002"]
             })

    assert {:ok, %{exact_total: nil, per_provider: [%{provider: "telegram"}]}} =
             Dashboard.summary(ctx.tenant, groups)

    id = telegram["connect_id"]
    assert {:ok, record} = CasRecord.get(Keys.ctl_im_connect(ctx.group, id))

    observe(record, "-1001", "telegram:-1001", "global", "external")
    observe(record, "-1002", "telegram:-1002", "global", "internal")

    assert {:ok, %{observed_range: %{min: 2, max: 2}}} = Dashboard.summary(ctx.tenant, groups)
    assert {:ok, versions} = IMChatPresence.installation_versions(ctx.tenant, groups)

    assert :ok = ProviderConnects.update_telegram_im_offset(ctx.group, id, 43)
    S3.Fake.reset_read_log()
    assert {:ok, %{observed_range: %{min: 2, max: 2}}} = Dashboard.summary(ctx.tenant, groups)
    assert S3.Fake.read_log() == []
    assert {:ok, ^versions} = IMChatPresence.installation_versions(ctx.tenant, groups)

    # Commit S3 without advancing PostgreSQL, as when the version write fails.
    assert {:ok, _} =
             CasRecord.update(
               Keys.ctl_im_connect(ctx.group, id),
               &Map.put(&1, "allowed_chat_ids", ["-1002"])
             )

    assert {:ok, ^versions} = IMChatPresence.installation_versions(ctx.tenant, groups)
    assert {:ok, %{observed_range: %{min: 2, max: 2}}} = Dashboard.summary(ctx.tenant, groups)

    assert {:ok,
            %{items: [%{boundary: "internal"}], summary: %{observed_range: %{min: 1, max: 1}}}} =
             Dashboard.chats(ctx.tenant, groups, filters)

    assert {:ok, %{^id => %{count: 1, state: "observed_only"}}} =
             Dashboard.connections(ctx.tenant, ctx.group)

    assert {:ok, _} =
             ProviderConnects.update_telegram_im_connect(ctx.tenant, ctx.group, id, %{
               "allowed_chat_ids" => ["-1001"]
             })

    assert {:ok, %{observed_range: %{min: 1, max: 1}}} = Dashboard.summary(ctx.tenant, groups)
  end

  test "a Slack bot-join event verifies the channel type before adding a group", ctx do
    connect = slack_connect(ctx)

    stub_slack(fn
      "conversations.info", %{"channel" => "G_mpim"} ->
        %{"ok" => true, "channel" => slack_channel("G_mpim", %{"is_mpim" => true})}

      "conversations.info", %{"channel" => "G_private"} ->
        %{"ok" => true, "channel" => slack_channel("G_private")}
    end)

    slack_event(connect, "member_joined_channel", %{
      "channel" => "G_mpim",
      "channel_type" => "G",
      "user" => "U_bot"
    })

    slack_event(connect, "member_joined_channel", %{
      "channel" => "G_private",
      "channel_type" => "G",
      "user" => "U_bot"
    })

    assert [["G_private", "slack:E1:G_private"]] =
             Repo.query!(
               "SELECT chat_id, dedupe_key FROM im_chat_presence WHERE tenant_id = $1 AND present",
               [ctx.tenant]
             ).rows
  end

  test "Slack discards an incomplete directory and handles member re-audit, ID changes and scope changes",
       ctx do
    connect = slack_connect(ctx)
    parent = self()
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()

    stub_slack(fn
      "users.list", _ ->
        slack_data("members", [%{"id" => "U1", "team_id" => "T1"}], "repeat")

      "users.conversations", _ ->
        slack_data("channels", [slack_channel("C_old"), slack_channel("C_other")])

      "conversations.members", %{"channel" => "C_old"} ->
        SystemsRuntime.Proc.send(parent, {:roster, "C_old"})
        slack_data("members", ["U1"])

      "conversations.members", %{"channel" => "C_other"} ->
        SystemsRuntime.Proc.send(parent, {:roster, "C_other"})
        slack_data("members", [])

      "conversations.info", %{"channel" => "C_old"} ->
        %{"ok" => true, "channel" => slack_channel("C_old")}

      "conversations.info", %{"channel" => "C_new"} ->
        %{"ok" => true, "channel" => slack_channel("C_new", %{"is_ext_shared" => true})}

      "users.info", %{"user" => "U_new"} ->
        %{"ok" => false, "error" => "user_not_found"}

      "users.info", %{"user" => "U_guest"} ->
        %{"ok" => true, "user" => %{"id" => "U_guest", "is_stranger" => true}}

      "users.info", %{"user" => "U1"} ->
        %{"ok" => true, "user" => %{"id" => "U1", "team_id" => "T1"}}
    end)

    assert :ok = ChatPresence.reconcile(lease)
    assert_received {:roster, "C_old"}
    assert_received {:roster, "C_other"}
    assert %{exact_total: 2, buckets: %{internal: 1}} = coverage(ctx, [connect])

    SystemsClock.advance(1)
    slack_event(connect, "member_joined_channel", %{"channel" => "C_old", "user" => "U_new"})
    assert %{exact_total: 2, buckets: %{internal: 0}} = coverage(ctx, [connect])

    slack_event(connect, "member_joined_channel", %{"channel" => "C_other", "user" => "U_guest"})
    assert %{buckets: %{external: 1}} = coverage(ctx, [connect])
    refute_received {:roster, _}

    SystemsClock.advance(5_001)
    assert :empty = ChatPresence.claim_due()

    slack_event(connect, "channel_id_changed", %{
      "old_channel_id" => "C_old",
      "new_channel_id" => "C_new"
    })

    slack_event(connect, "member_joined_channel", %{"channel" => "C_old", "user" => "U_bot"})

    assert [
             ["C_new", "slack:shared:C_new", "external"],
             ["C_other", "slack:E1:C_other", "external"]
           ] =
             Repo.query!(
               "SELECT chat_id, dedupe_key, observed_boundary FROM im_chat_presence WHERE tenant_id = $1 AND present ORDER BY chat_id",
               [ctx.tenant]
             ).rows

    assert {:ok, %{"member_scope" => "external"}} = set_member_scope(connect, "external")

    assert {:ok, %{"coverage_config_version" => 1} = updated} =
             ProviderConnects.fetch_im_connect(ctx.group, connect["connect_id"])

    assert %{exact_total: nil, buckets: %{external: 2}} = coverage(ctx, [updated])

    SystemsClock.advance(1)
    slack_event(connect, "member_left_channel", %{"channel" => "C_new", "user" => "U_bot"})
    assert %{observed_range: %{min: 1, max: 1}} = coverage(ctx, [updated])
  end

  for scenario <- [:new_guest, :existing_external_guest, :existing_external_unknown, :archived] do
    test "a Slack member event fences a collected internal roster (#{scenario})", ctx do
      scenario = unquote(scenario)
      connect = slack_connect(ctx)
      parent = self()
      assert :ok = ChatPresence.register_connect(connect)

      if scenario in [:existing_external_guest, :existing_external_unknown] do
        observe(connect, "C_first", "slack:E1:C_first", "provider_tenant", "external")
        SystemsClock.advance(10)
      end

      assert {:ok, lease} = ChatPresence.claim_due()

      stub_slack(fn
        "users.list", _ ->
          slack_data("members", [%{"id" => "U1", "team_id" => "T1"}])

        "users.conversations", %{"cursor" => "after_members"} ->
          SystemsClock.advance(10)

          slack_event(connect, "member_joined_channel", %{
            "channel" => "C_first",
            "user" => "U_guest"
          })

          slack_data("channels", [])

        "users.conversations", _ ->
          slack_data(
            "channels",
            [slack_channel("C_first"), slack_channel("C_other")],
            "after_members"
          )

        "conversations.members", %{"channel" => channel} ->
          SystemsRuntime.Proc.send(parent, {:roster, channel})
          slack_data("members", ["U1"])

        "users.info", %{"user" => "U_guest"} when scenario == :existing_external_unknown ->
          %{"ok" => false, "error" => "user_not_found"}

        "users.info", %{"user" => "U_guest"} ->
          %{"ok" => true, "user" => %{"id" => "U_guest", "is_stranger" => true}}

        "conversations.info", %{"channel" => "C_first"} when scenario == :archived ->
          %{"ok" => true, "channel" => slack_channel("C_first", %{"is_archived" => true})}

        "conversations.info", %{"channel" => "C_first"} ->
          %{"ok" => true, "channel" => slack_channel("C_first")}
      end)

      assert :ok = ChatPresence.reconcile(lease)

      if scenario == :archived do
        assert %{exact_total: 1, observed_range: %{min: 1, max: 1}} = coverage(ctx, [connect])

        assert [[false, nil]] =
                 Repo.query!(
                   "SELECT present, verified_at FROM im_chat_presence WHERE tenant_id = $1 AND chat_id = 'C_first'",
                   [ctx.tenant]
                 ).rows
      else
        assert %{buckets: %{external: 1, internal: 1}} = coverage(ctx, [connect])
      end

      assert_received {:roster, "C_first"}
      assert_received {:roster, "C_other"}
      refute_received {:roster, _}

      SystemsClock.advance(5_001)
      assert :empty = ChatPresence.claim_due()
    end
  end

  for resolve_new_id? <- [true, false] do
    test "Slack ID change during the first pass withdraws stale exactness (resolved=#{resolve_new_id?})",
         ctx do
      resolve_new_id? = unquote(resolve_new_id?)
      connect = slack_connect(ctx)
      assert :ok = ChatPresence.register_connect(connect)
      assert {:ok, lease} = ChatPresence.claim_due()

      stub_slack(fn
        "users.list", _ ->
          slack_data("members", [%{"id" => "U1", "team_id" => "T1"}])

        "users.conversations", %{"cursor" => "after_members"} ->
          SystemsClock.advance(10)

          slack_event(connect, "channel_id_changed", %{
            "old_channel_id" => "C_old",
            "new_channel_id" => "C_new"
          })

          slack_data("channels", [])

        "users.conversations", _ ->
          slack_data("channels", [slack_channel("C_old")], "after_members")

        "conversations.members", %{"channel" => "C_old"} ->
          slack_data("members", ["U1"])

        "conversations.info", %{"channel" => "C_new"} when resolve_new_id? ->
          %{
            "ok" => true,
            "channel" => slack_channel("C_new", %{"is_member" => true, "is_ext_shared" => true})
          }

        "conversations.info", %{"channel" => "C_new"} ->
          %{"ok" => false, "error" => "internal_error"}
      end)

      result = ChatPresence.reconcile(lease)
      assert %{exact_total: nil} = coverage(ctx, [connect])

      if resolve_new_id? do
        assert :ok = result

        assert [["C_new", "slack:shared:C_new", "external"]] =
                 Repo.query!(
                   "SELECT chat_id, dedupe_key, observed_boundary FROM im_chat_presence WHERE tenant_id = $1 AND present",
                   [ctx.tenant]
                 ).rows
      else
        assert {:error, :stale_lease} = result
        assert %{observed_range: %{min: 0, max: 0}} = coverage(ctx, [connect])
      end

      SystemsClock.advance(5_001)
      assert {:ok, _} = ChatPresence.claim_due()
    end
  end

  test "a join advances a complete installation and a skewed event survives an absence pass",
       ctx do
    connect = connect(ctx, "lark", %{"events" => "socket"})
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()
    stub_pages(%{nil => page([])})
    assert :ok = ChatPresence.reconcile(lease)

    SystemsClock.advance(10_000)
    dispatch(connect, @join, "oc_join", now_ms())
    assert :empty = ChatPresence.claim_due()
    SystemsClock.advance(5_001)
    assert {:ok, lease} = ChatPresence.claim_due()

    Req.Test.stub(__MODULE__, fn conn ->
      # The provider's timestamp trails the worker even though it just landed.
      dispatch(connect, @join, "oc_skew", now_ms() - 1_000)
      reply(conn, page([chat("oc_join", false)]))
    end)

    assert :ok = ChatPresence.reconcile(lease)
    assert %{exact_total: nil, observed_range: %{min: 2, max: 2}} = coverage(ctx, [connect])
    SystemsClock.advance(5_001)
    assert {:ok, _lease} = ChatPresence.claim_due()
  end

  test "catalog discovery registers active connects and removes obsolete and archived projections",
       ctx do
    lark = connect(ctx, "lark")
    qq = connect(ctx, "qq")
    slack = slack_connect(ctx)
    for provider <- ["feishu", "signal", "telegram", "wecom"], do: connect(ctx, provider)

    assert {:ok, installations} =
             ProviderConnects.list_group_coverage_installations(ctx.tenant, ctx.group)

    assert Enum.find(installations, &(&1["provider"] == "slack")) ==
             ChatPresence.active_installation(slack)

    assert is_nil(Worker.discover(nil))

    assert [
             ["feishu", "complete"],
             ["lark", "complete"],
             ["qq", "observed_only"],
             ["signal", "complete"],
             ["slack", "complete"],
             ["telegram", "observed_only"],
             ["wecom", "observed_only"]
           ] ==
             Repo.query!(
               "SELECT provider, completeness FROM im_chat_presence_connects WHERE tenant_id = $1 ORDER BY provider",
               [ctx.tenant]
             ).rows

    observe(lark, "oc_obsolete", "lark:tenant:oc_obsolete", "provider_tenant", "internal")

    for {record, attrs} <- [
          {lark, %{"connect_generation" => "successor"}},
          {qq, %{"disabled_at" => now_ms()}},
          {slack, %{"deleted_at" => now_ms()}}
        ] do
      assert {:ok, _} =
               CasRecord.update(
                 Keys.ctl_im_connect(ctx.group, record["connect_id"]),
                 &Map.merge(&1, attrs)
               )
    end

    assert is_nil(Worker.discover(nil))
    assert is_nil(Worker.cleanup(nil))

    assert [] ==
             Repo.query!("SELECT chat_id FROM im_chat_presence WHERE tenant_id = $1", [ctx.tenant]).rows

    assert [["successor"]] ==
             Repo.query!(
               "SELECT installation_generation FROM im_chat_presence_connects WHERE tenant_id = $1 AND provider = 'lark'",
               [ctx.tenant]
             ).rows

    assert {:ok, _} =
             CasRecord.update(Keys.ctl_group(ctx.group), &Map.put(&1, "archived_at", now_ms()))

    assert is_nil(Worker.cleanup(nil))

    assert [] ==
             Repo.query!(
               "SELECT connect_id FROM im_chat_presence_connects WHERE tenant_id = $1",
               [ctx.tenant]
             ).rows
  end

  test "the supervised worker discovers and reconciles on its clock timers", ctx do
    connect = connect(ctx, "lark")
    stub_pages(%{nil => page([chat("oc_worker", false)])})

    start_supervised!(
      {SystemsRuntime.TaskSupervisor, name: SalixIM.ChatPresence.Tasks, max_children: 2}
    )

    worker = start_supervised!({Worker, catalog_interval_ms: 10, poll_interval_ms: 20})
    Req.Test.allow(__MODULE__, self(), worker)

    assert :ok = SystemsClock.run_for(21, scope: ["Elixir.SalixIM.ChatPresence"])
    assert %{exact_total: 1, buckets: %{internal: 1}} = coverage(ctx, [connect])
  end

  test "an adapter exception releases the current lease and leaves the previous snapshot intact",
       ctx do
    connect = connect(ctx, "lark")
    assert :ok = ChatPresence.register_connect(connect)
    assert {:ok, lease} = ChatPresence.claim_due()
    stub_pages(%{nil => page([chat("oc_kept", false)])})
    assert :ok = ChatPresence.reconcile(lease)

    SystemsClock.advance(@day_ms + 1)
    assert {:ok, lease} = ChatPresence.claim_due()
    Req.Test.stub(__MODULE__, fn _conn -> raise "fixture provider raised" end)
    assert {:error, :adapter_exception} = ChatPresence.reconcile(lease)
    assert %{exact_total: nil, observed_range: %{min: 1, max: 1}} = coverage(ctx, [connect])

    assert [[nil, "adapter_exception"]] ==
             Repo.query!(
               "SELECT leased_until, last_error FROM im_chat_presence_connects WHERE connect_id = $1",
               [connect["connect_id"]]
             ).rows
  end

  test "Telegram migrates the group identity, retains observations for Triage and filters lifecycle by current allowlist",
       ctx do
    connect =
      connect(ctx, "telegram", %{
        "bot_user_id" => "42",
        "bot_token" => "42:fixture",
        "allowed_chat_ids" => ["-1001", "-1002"]
      })

    assert {:error, :ignored} = telegram_member(connect, -1003, "member")
    assert {:error, :ignored} = telegram_member(connect, -1001, "member", "private")
    assert {:ok, :observed} = telegram_member(connect, -1001, "member")
    assert %{observed_range: %{min: 1, max: 1}, exact_total: nil} = coverage(ctx, [connect])

    SystemsClock.advance(1_000)

    update = %{
      "update_id" => 17,
      "message" => %{
        "chat" => %{"id" => -1001, "type" => "group", "title" => "Workspace"},
        "migrate_to_chat_id" => -1002,
        "date" => div(now_ms(), 1_000)
      }
    }

    assert {:error, :ignored} = ProviderHTTP.handle_telegram_update(connect, update)

    assert {:ok, %{"title" => "Workspace"}} =
             ProviderObservations.get_telegram_chat(connect["connect_id"], "-1001")

    assert {:ok, %{chats: [%{chat_id: "-1001", chat_name: "Workspace"}]}} =
             SalixIM.GroupTriage.Telegram.list_chats(connect)

    SystemsClock.advance(1_000)
    assert {:ok, :observed} = telegram_member(connect, -1001, "member")

    assert [["-1002", "telegram:-1002"]] =
             Repo.query!(
               "SELECT chat_id, dedupe_key FROM im_chat_presence WHERE tenant_id = $1 AND present",
               [ctx.tenant]
             ).rows

    assert {:ok, :observed} = telegram_member(connect, -1002, "kicked")
    SystemsClock.advance(1_000)
    assert %{observed_range: %{min: 0, max: 0}} = coverage(ctx, [connect])

    assert {:ok, _} =
             CasRecord.update(
               Keys.ctl_im_connect(ctx.group, connect["connect_id"]),
               &Map.put(&1, "allowed_chat_ids", [])
             )

    assert {:error, :ignored} = telegram_member(connect, -1002, "member")
  end

  test "Telegram observes departures outside the allowlist and orders membership events within a second",
       ctx do
    connect = connect(ctx, "telegram", %{"bot_user_id" => "42", "allowed_chat_ids" => ["-1001"]})
    key = Keys.ctl_im_connect(ctx.group, connect["connect_id"])

    assert {:ok, :observed} = telegram_member(connect, -1001, "member", "supergroup", 90)
    assert {:ok, _} = CasRecord.update(key, &Map.put(&1, "allowed_chat_ids", []))
    assert {:ok, :observed} = telegram_member(connect, -1001, "left", "supergroup", 91)

    assert {:ok, current} = CasRecord.update(key, &Map.put(&1, "allowed_chat_ids", ["-1001"]))
    assert %{observed_range: %{min: 0, max: 0}} = coverage(ctx, [current])

    assert {:ok, :observed} = telegram_member(current, -1001, "member", "supergroup", 92)
    assert {:ok, :observed} = telegram_member(current, -1001, "left", "supergroup", 91)
    assert %{observed_range: %{min: 1, max: 1}} = coverage(ctx, [current])

    assert {:ok, :observed} = telegram_member(current, -1001, "kicked", "supergroup", 93)
    assert {:ok, :observed} = telegram_member(current, -1001, "member", "supergroup", 92)
    assert %{observed_range: %{min: 0, max: 0}} = coverage(ctx, [current])

    assert {:ok, current} = CasRecord.update(key, &Map.put(&1, "allowed_chat_ids", nil))
    assert {:ok, :observed} = telegram_member(current, -1002, "member", "supergroup", 94)
    assert %{observed_range: %{min: 1, max: 1}} = coverage(ctx, [current])
  end

  test "QQ and Telegram import S3 history idempotently and keep later events", ctx do
    qq = connect(ctx, "qq", %{"app_id" => "qq-bot"})
    telegram = connect(ctx, "telegram", %{"allowed_chat_ids" => ["-1001"]})

    assert :ok =
             ProviderObservations.note_qq_chat(qq, "group:a", "group", %{
               "name" => "A",
               "present" => true
             })

    assert :ok =
             ProviderObservations.note_qq_chat(qq, "group:b", "group", %{
               "name" => "B",
               "present" => true
             })

    assert :ok =
             ProviderObservations.note_qq_chat(qq, "c2c:private", "private", %{"present" => true})

    for id <- ["-1001", "-1002"] do
      assert :ok =
               ProviderObservations.upsert_telegram_chat(telegram, %{
                 "chat_id" => id,
                 "chat_type" => "group",
                 "title" => "Group",
                 "last_message_at" => div(now_ms(), 1_000)
               })
    end

    SystemsClock.advance(1_000)
    qq_event(qq, "GROUP_DEL_ROBOT", "a")
    qq_event(qq, "GROUP_ADD_ROBOT", "c")
    assert {:ok, 1, nil} = Observed.seed_page(qq)
    assert {:ok, 0, nil} = Observed.seed_page(qq)
    assert {:ok, 1, nil} = Observed.seed_page(telegram)
    assert {:ok, 0, nil} = Observed.seed_page(telegram)

    assert [["qq:qq-bot:b"], ["qq:qq-bot:c"], ["telegram:-1001"]] =
             Repo.query!(
               "SELECT dedupe_key FROM im_chat_presence WHERE tenant_id = $1 AND present ORDER BY dedupe_key",
               [ctx.tenant]
             ).rows

    assert {:ok, observations} =
             ProviderObservations.list_telegram_chats(telegram["connect_id"], nil, 100)

    assert Enum.sort(Enum.map(observations, & &1["chat_id"])) == ["-1001", "-1002"]
  end

  test "WeCom only counts actual group callbacks within the most recent 30 days", ctx do
    connect = connect(ctx, "wecom", %{"app_id" => "wecom-bot"})
    timestamp = SystemsClock.system_time(:second)
    wecom_message(connect, "single", timestamp)
    wecom_message(connect, "group", timestamp)

    assert %{exact_total: nil, observed_range: %{min: 1, max: 1}} = coverage(ctx, [connect])
    SystemsClock.advance(30 * @day_ms + 1_000)
    wecom_message(connect, "group", timestamp)
    assert %{exact_total: nil, observed_range: %{min: 0, max: 0}} = coverage(ctx, [connect])

    assert [["wecom:wecom-bot:room", true, nil]] =
             Repo.query!(
               "SELECT dedupe_key, present, verified_at FROM im_chat_presence WHERE tenant_id = $1",
               [ctx.tenant]
             ).rows
  end

  defp slack_connect(ctx) do
    connect(ctx, "slack", %{
      "workspace_id" => "T1",
      "enterprise_id" => "E1",
      "bot_token" => "fixture",
      "bot_user_id" => "U_bot",
      "oauth_completed_at" => now_ms(),
      "signing_secret" => "fixture"
    })
  end

  defp slack_channel(id, attrs \\ %{}),
    do: Map.merge(%{"id" => id, "is_ext_shared" => false}, attrs)

  defp slack_data(key, entries, cursor \\ ""),
    do: %{"ok" => true, key => entries, "response_metadata" => %{"next_cursor" => cursor}}

  defp stub_slack(handler) do
    Req.Test.stub(__MODULE__, fn conn ->
      assert ["api", method] = conn.path_info
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      Req.Test.json(conn, handler.(method, URI.decode_query(body)))
    end)
  end

  defp slack_private_conversion(connect, channel_id) do
    event = %{
      "type" => "event_callback",
      "team_id" => connect["workspace_id"],
      "api_app_id" => connect["app_id"],
      "event_id" => "Ev_private_conversion",
      "event" => %{
        "type" => "message",
        "subtype" => "channel_convert_to_private",
        "channel" => channel_id,
        "event_ts" => Integer.to_string(SystemsClock.system_time(:second))
      }
    }

    raw = Jason.encode!(event)
    timestamp = SystemsClock.system_time(:second)

    signature =
      :crypto.mac(:hmac, :sha256, connect["signing_secret"], "v0:#{timestamp}:#{raw}")
      |> Base.encode16(case: :lower)

    headers = [
      {"x-slack-request-timestamp", Integer.to_string(timestamp)},
      {"x-slack-signature", "v0=" <> signature}
    ]

    assert ProviderHTTP.handle_slack_event(connect, event, headers, raw) in [
             {:error, :ignored},
             {:ok, :accepted}
           ]
  end

  defp slack_event(connect, type, attrs) do
    timestamp = now_ms() * 1_000
    envelope = %{"event" => Map.merge(%{"type" => type}, attrs)}
    assert :ok = Slack.observe_event(connect, envelope, timestamp)
  end

  defp telegram_member(connect, id, status, type \\ "supergroup", update_id \\ nil) do
    ProviderHTTP.handle_telegram_update(connect, %{
      "update_id" => update_id,
      "my_chat_member" => %{
        "chat" => %{"id" => id, "type" => type, "title" => "Workspace"},
        "new_chat_member" => %{"status" => status, "user" => %{"id" => 42}},
        "date" => div(now_ms(), 1_000)
      }
    })
  end

  defp qq_event(connect, type, id) do
    event = %{"op" => 0, "t" => type, "d" => %{"group_openid" => id}}
    raw = Jason.encode!(event)
    timestamp = Integer.to_string(SystemsClock.system_time(:second))
    secret = "fixture"
    seed = secret |> String.duplicate(5) |> binary_part(0, 32)
    {_public, private} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519, seed)

    signature =
      :eddsa
      |> SystemsRuntime.Proc.sign(:none, timestamp <> raw, [private, :ed25519])
      |> Base.encode16(case: :lower)

    headers = [{"x-signature-ed25519", signature}, {"x-signature-timestamp", timestamp}]

    assert {:ok, _} =
             SalixIM.QQInbound.handle_event(
               Map.put(connect, "app_secret", secret),
               event,
               headers,
               raw
             )
  end

  defp wecom_message(connect, type, timestamp) do
    body = %{
      "msgid" => type,
      "chattype" => type,
      "chatid" => "room",
      "msgtype" => "text",
      "text" => %{"content" => "hello"},
      "from" => %{"userid" => "sender"},
      "create_time" => timestamp
    }

    _ =
      SalixIM.WeComInbound.handle_frame(connect, %{"cmd" => "aibot_msg_callback", "body" => body})
  end

  defp connect(ctx, provider, attrs \\ %{}) do
    record =
      %{
        "connect_id" => Ids.new_connect_id(),
        "group_id" => ctx.group,
        "tenant_id" => ctx.tenant,
        "provider" => provider,
        "status" => "connected",
        "app_id" => "cli_presence_fixture",
        "tenant_access_token" => "offline-token",
        "connect_generation" => "current"
      }
      |> Map.merge(attrs)

    assert {:ok, _} =
             CasRecord.create(Keys.ctl_im_connect(ctx.group, record["connect_id"]), record)

    record
  end

  defp scope(connect) do
    connect
    |> Map.take(~w(connect_id group_id tenant_id provider))
    |> Map.put("installation_generation", ChatPresence.installation_generation(connect))
  end

  defp installations(connects), do: Enum.map(connects, &ChatPresence.active_installation/1)

  defp coverage(ctx, connects) do
    assert {:ok, coverage} =
             ChatPresence.aggregate(ctx.tenant, [ctx.group], installations(connects))

    coverage
  end

  defp set_member_scope(connect, scope) do
    ProviderConnects.set_member_scope(
      connect["tenant_id"],
      connect["group_id"],
      connect["connect_id"],
      scope
    )
  end

  defp assert_unknown_without_exactness(ctx, connect) do
    assert %{
             exact_total: nil,
             actual_total_upper_bound: nil,
             observed_range: %{min: 1, max: 1},
             buckets: %{internal: 0, unknown_observed: %{min: 1, max: 1}}
           } = coverage(ctx, [connect])
  end

  defp chat(chat_id, external, mode \\ "group"),
    do: %{
      "chat_id" => chat_id,
      "tenant_key" => "tenant",
      "external" => external,
      "chat_mode" => mode
    }

  defp page(items, token \\ nil),
    do: %{"items" => items, "has_more" => not is_nil(token), "page_token" => token}

  defp stub_pages(pages) do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.method == "GET"
      assert conn.request_path == "/open-apis/im/v1/chats"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer offline-token"]
      cursor = URI.decode_query(conn.query_string)["page_token"]
      reply(conn, Map.fetch!(pages, cursor))
    end)
  end

  defp reply(conn, 403), do: Plug.Conn.send_resp(conn, 403, "Forbidden")

  defp reply(conn, :rate_limited),
    do: Req.Test.json(conn, %{"code" => 99_991_400, "msg" => "Rate limit reached"})

  defp reply(conn, data), do: Req.Test.json(conn, %{"code" => 0, "data" => data})

  defp dispatch(connect, type, chat, time, extra \\ %{}) do
    envelope = %{
      "schema" => "2.0",
      "header" => %{
        "app_id" => connect["app_id"],
        "tenant_key" => "tenant",
        "event_id" => "#{type}-#{chat}-#{time}",
        "event_type" => type,
        "create_time" => Integer.to_string(time)
      },
      "event" => Map.merge(%{"chat_id" => chat, "external" => false}, extra)
    }

    case connect["provider"] do
      "feishu" -> assert {:ok, _} = ProviderHTTP.handle_feishu_socket_event(connect, envelope)
      "lark" -> assert {:ok, _} = LarkInbound.handle_socket_event(connect, envelope)
    end
  end

  defp observe(connect, id, key, scope_name, boundary) do
    assert :ok =
             ChatPresence.observe(
               scope(connect),
               %{
                 "chat_id" => id,
                 "dedupe_key" => key,
                 "dedupe_scope" => scope_name,
                 "observed_boundary" => boundary,
                 "boundary_basis" => "platform_no_boundary"
               },
               now_ms() * 1_000
             )
  end

  defp bind(ctx, peer, kind) do
    SignalConnects.bind_peer(
      ctx.tenant,
      ctx.group,
      "account",
      %{"peer" => peer, "kind" => kind},
      "fixture"
    )
  end

  defp signal_groups(peers) do
    groups = Enum.map(peers, &%{"peer" => &1, "title" => &1})
    SystemsRuntime.put_env(:salix_im, :chat_presence_group_lists, %{"account" => {:ok, groups}})
  end

  defp now_ms, do: SystemsClock.system_time(:millisecond)
  defp now, do: DateTime.to_naive(SystemsClock.utc_now())
end
