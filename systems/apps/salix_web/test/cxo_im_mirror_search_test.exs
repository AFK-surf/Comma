defmodule SalixWeb.CxoImMirrorSearchTest do
  @moduledoc """
  CXO global read of the Feishu and Lark group chats through the Agent tools
  (`SalixAgent.Tools.CxoTaskSearch` → `SalixIM.CxoImMirrorSearch`):

    * one Feishu and one Lark mirror query per search, for one target or 80;
    * the flag, a `standard_swarm` target row, the Group and the connect are
      checked on every call, and only a current supervisor may ask;
    * nothing from before a target's own `visible_from` is found or read,
      also in the window around a newer hit;
    * a department bot's private chat is neither found nor read.
  """
  use SystemsClock.Case, async: false

  alias Salix.Control.Groups
  alias SalixAgent.Tools.CxoTaskSearch
  alias SalixIM.{CxoImMirrorSearch, GroupConversationSearch}
  alias SalixStore.{CasRecord, CxoReadTargets, Ids, Keys}

  @supervisor "provider_user|imc_cxo|U_CEO"

  defmodule FakeMirrorNoop do
    @moduledoc false
    def record_batch(_rows), do: :ok
  end

  defmodule FakeMirror do
    @moduledoc """
    The Feishu and Lark mirrors. `search_group_chats/2` answers as the
    ClickHouse query does for the tenant, the apps, the group-chat evidence
    and the filters, but returns rows under an app's floor and rows without a
    creation time: the caller must drop those itself. Each call is counted.
    """
    use Agent

    def start_link(_opts),
      do: Agent.start_link(fn -> %{rows: [], calls: []} end, name: __MODULE__)

    def put_rows(rows), do: Agent.update(__MODULE__, &%{&1 | rows: &1.rows ++ rows})
    def calls, do: Agent.get(__MODULE__, &Enum.frequencies(&1.calls))
    def reset_calls, do: Agent.update(__MODULE__, &%{&1 | calls: []})

    def search_group_chats(%{"tenant_id" => tenant_id, "apps" => apps}, opts) do
      provider =
        if Enum.any?(Map.keys(apps), &String.starts_with?(&1, "cli_lark")),
          do: :lark,
          else: :feishu

      Agent.update(__MODULE__, &%{&1 | calls: [provider | &1.calls]})
      rows = Agent.get(__MODULE__, & &1.rows)

      in_scope =
        Enum.filter(rows, &(&1["tenant_id"] == tenant_id and Map.has_key?(apps, &1["app_id"])))

      group_chats =
        in_scope
        |> Enum.group_by(& &1["chat_id"], & &1["chat_type"])
        |> Enum.filter(fn {_chat, types} ->
          Enum.any?(types, &(&1 in ["group", "topic_group"])) and
            Enum.all?(types, &(&1 in ["", "group", "topic_group"]))
        end)
        |> MapSet.new(&elem(&1, 0))

      terms =
        opts
        |> Keyword.get(:patterns, [])
        |> List.flatten()
        |> Enum.map(&(&1 |> String.trim("%") |> String.downcase()))

      matched =
        in_scope
        |> Enum.filter(&MapSet.member?(group_chats, &1["chat_id"]))
        |> Enum.filter(fn row ->
          Enum.all?(terms, &String.contains?(String.downcase(row["text"]), &1)) and
            (is_nil(opts[:chat_id]) or row["chat_id"] == opts[:chat_id]) and
            (is_nil(opts[:thread_id]) or row["thread_id"] == opts[:thread_id]) and
            (is_nil(opts[:before_us]) or row["create_time_us"] < opts[:before_us])
        end)
        |> Enum.sort_by(&{&1["create_time_us"], &1["message_id"]}, :desc)
        |> Enum.take(opts[:limit])

      {:ok, %{messages: matched, next_cursor: nil, has_more?: false}}
    end
  end

  @env_keys [
    {:salix_store, :s3_backend},
    {:salix_agent, :group_context_mod},
    {:salix_agent, :group_runtime_mod},
    {:salix_agent, :group_conversation_search_mod},
    {:salix_im, :feishu_message_mirror_mod},
    {:salix_im, :feishu_mirror_reader_mod},
    {:salix_im, :lark_message_record_mod},
    {:salix_im, :lark_message_record_reader_mod}
  ]

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev = Map.new(@env_keys, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)
    SystemsRuntime.put_env(:salix_agent, :group_runtime_mod, Salix.Bindings.AgentGroupRuntime)
    SystemsRuntime.put_env(:salix_agent, :group_conversation_search_mod, GroupConversationSearch)
    SystemsRuntime.put_env(:salix_im, :feishu_message_mirror_mod, FakeMirrorNoop)
    SystemsRuntime.put_env(:salix_im, :feishu_mirror_reader_mod, FakeMirror)
    SystemsRuntime.put_env(:salix_im, :lark_message_record_mod, FakeMirrorNoop)
    SystemsRuntime.put_env(:salix_im, :lark_message_record_reader_mod, FakeMirror)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    start_supervised!(FakeMirror)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(prev, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, val} -> SystemsRuntime.put_env(app, key, val)
      end)
    end)

    SalixAgent.TestSupport.configure_platform_models!()

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Acme Org"})
    tenant_id = tenant["tenant_id"]
    on_exit(fn -> CxoReadTargets.clear(tenant_id) end)

    cxo = group!(tenant_id, "CXO", %{"project_kind" => "cxo"})
    {:ok, _} = Groups.update(cxo, %{"ifc" => %{"supervisors" => [@supervisor]}}, tenant_id)
    owners!(cxo, tenant_id, [@supervisor])

    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => cxo, "name" => "CXO Router", "role" => "router"},
        tenant_id
      )

    # 80 Swarms, each with a Feishu and a Lark bot of its own.
    swarms =
      for n <- 1..80 do
        id = group!(tenant_id, "Swarm #{n}", %{"project_kind" => "standard"})
        connect!(tenant_id, id, "imc_feishu_#{n}", "feishu", "cli_feishu_#{n}")
        connect!(tenant_id, id, "imc_lark_#{n}", "lark", "cli_lark_#{n}")
        id
      end

    privacy = group!(tenant_id, "Privacy", %{"project_kind" => "privacy"})
    connect!(tenant_id, privacy, "imc_feishu_privacy", "feishu", "cli_feishu_privacy")
    hidden = group!(tenant_id, "Finance", %{"project_kind" => "standard"})
    connect!(tenant_id, hidden, "imc_feishu_hidden", "feishu", "cli_feishu_hidden")

    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    t0 = SystemsClock.utc_now()
    visible_75 = DateTime.add(t0, 600)
    visible_2 = DateTime.add(t0, 1_200)
    us = &DateTime.to_unix(DateTime.add(t0, &1), :microsecond)

    FakeMirror.put_rows([
      # Swarm 75: a group chat with an old message, a new one, a reply and a
      # row without a creation time; its Lark bot in another group chat.
      row(
        tenant_id,
        "cli_feishu_75",
        "oc_board",
        "om_old",
        us.(300),
        "group",
        "needle board old"
      ),
      row(
        tenant_id,
        "cli_feishu_75",
        "oc_board",
        "om_new",
        us.(900),
        "group",
        "needle board new"
      ),
      row(tenant_id, "cli_feishu_75", "oc_board", "om_reply", us.(910), "", "board follow-up"),
      row(tenant_id, "cli_feishu_75", "oc_board", "om_notime", 0, "group", "needle no time"),
      row(tenant_id, "cli_lark_75", "oc_lark_room", "om_lark", us.(900), "group", "needle lark"),
      # Swarm 76's bot reads the same chat: the message is one hit.
      row(
        tenant_id,
        "cli_feishu_76",
        "oc_board",
        "om_new",
        us.(900),
        "group",
        "needle board new"
      ),
      # Swarm 2: visible from later than Swarm 75.
      row(
        tenant_id,
        "cli_feishu_2",
        "oc_ops",
        "om_ops_old",
        us.(900),
        "group",
        "needle ops early"
      ),
      row(
        tenant_id,
        "cli_feishu_2",
        "oc_ops",
        "om_ops_new",
        us.(1_500),
        "group",
        "needle ops late"
      ),
      # A department bot's private chat: its typed message and its untyped reply.
      row(tenant_id, "cli_feishu_75", "oc_dm", "om_dm", us.(900), "p2p", "needle salary dm"),
      row(tenant_id, "cli_feishu_75", "oc_dm", "om_dm_bot", us.(905), "", "needle salary reply"),
      # The privacy Group's bot and a Group without a target row.
      row(
        tenant_id,
        "cli_feishu_privacy",
        "oc_priv",
        "om_priv",
        us.(900),
        "group",
        "needle privacy"
      ),
      row(tenant_id, "cli_feishu_hidden", "oc_fin", "om_fin", us.(900), "group", "needle budget")
    ])

    targets =
      swarms
      |> Enum.with_index(1)
      |> Enum.map(fn {id, n} ->
        visible_from =
          case n do
            2 -> visible_2
            _ -> visible_75
          end

        %{group_id: id, target_kind: "standard_swarm", visible_from: visible_from}
      end)

    assert :ok = CxoReadTargets.replace(tenant_id, targets)
    assert {:ok, _} = Groups.set_cxo_global_read(cxo, tenant_id, true)
    SystemsClock.advance(3_600_000)

    %{
      tenant_id: tenant_id,
      cxo: cxo,
      router: router,
      swarms: swarms,
      privacy: privacy,
      hidden: hidden,
      targets: targets,
      visible_75: visible_75
    }
  end

  test "one query per provider for one target or 80, past the 64-Group bound",
       %{tenant_id: tenant_id, cxo: cxo, swarms: swarms} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)
    swarm_75 = Enum.at(swarms, 74)

    FakeMirror.reset_calls()
    hits = ctx |> search(%{"query" => "needle"}) |> Map.fetch!("hits")
    assert FakeMirror.calls() == %{feishu: 1, lark: 1}

    by_message = Enum.group_by(hits, &{&1["source"], &1["snippet"]})
    assert [board] = by_message[{"feishu", "needle board new"}]
    assert board["group_id"] in [swarm_75, Enum.at(swarms, 75)]
    assert board["target_kind"] == "standard_swarm"
    assert [%{"group_id" => ^swarm_75}] = by_message[{"lark", "needle lark"}]

    FakeMirror.reset_calls()

    only_75 =
      ctx |> search(%{"query" => "needle", "group_ids" => [swarm_75]}) |> Map.fetch!("hits")

    assert FakeMirror.calls() == %{feishu: 1, lark: 1}
    assert Enum.all?(only_75, &(&1["group_id"] == swarm_75))
    assert Enum.any?(only_75, &(&1["snippet"] == "needle board new"))
  end

  test "nothing before each target's visible_from is found or read",
       %{tenant_id: tenant_id, cxo: cxo, swarms: swarms} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)
    hits = ctx |> search(%{"query" => "needle"}) |> Map.fetch!("hits")
    snippets = Enum.map(hits, & &1["snippet"])

    # Swarm 75 is visible from 600 s, Swarm 2 from 1200 s: each is cut at its own.
    assert "needle board new" in snippets
    assert "needle ops late" in snippets
    refute "needle board old" in snippets
    refute "needle ops early" in snippets
    refute "needle no time" in snippets

    # Reading around the new message never shows the older one, nor a row
    # without a creation time; the reply after it is in the window.
    swarm_75 = Enum.at(swarms, 74)

    hit_id =
      CxoImMirrorSearch.encode_hit_id(%{
        "p" => "feishu",
        "g" => swarm_75,
        "cn" => "imc_feishu_75",
        "ch" => "oc_board",
        "t" => DateTime.to_unix(DateTime.add(c.visible_75, 300), :microsecond)
      })

    read = read(ctx, hit_id)
    texts = Enum.map(read["messages"], & &1["text"])
    assert texts == ["needle board new", "board follow-up"]
    assert read["group_id"] == swarm_75

    # A window that holds only older messages is refused.
    old_hit =
      CxoImMirrorSearch.encode_hit_id(%{
        "p" => "feishu",
        "g" => swarm_75,
        "cn" => "imc_feishu_75",
        "ch" => "oc_board",
        "t" => DateTime.to_unix(DateTime.add(c.visible_75, -300), :microsecond)
      })

    assert_raise RuntimeError, ~r/not accessible/, fn -> read(ctx, old_hit) end
  end

  test "a department bot's private chat is neither found nor read",
       %{tenant_id: tenant_id, cxo: cxo, swarms: swarms} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)
    hits = ctx |> search(%{"query" => "salary"}) |> Map.fetch!("hits")
    assert hits == []

    forged =
      CxoImMirrorSearch.encode_hit_id(%{
        "p" => "feishu",
        "g" => Enum.at(swarms, 74),
        "cn" => "imc_feishu_75",
        "ch" => "oc_dm"
      })

    assert_raise RuntimeError, ~r/not accessible/, fn -> read(ctx, forged) end
  end

  test "the flag, the target row, the Group, the connect and the supervisor are checked on every call",
       %{tenant_id: tenant_id, cxo: cxo, swarms: swarms, privacy: privacy, hidden: hidden} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)
    swarm_75 = Enum.at(swarms, 74)
    [hit] = ctx |> search(%{"query" => "needle lark"}) |> Map.fetch!("hits")
    assert %{"messages" => [_ | _]} = read(ctx, hit["hit_id"])

    # Groups without a usable target row: no hit, and a made-up hit_id is refused.
    refute Enum.any?(search(ctx, %{"query" => "needle"})["hits"], fn hit ->
             hit["group_id"] in [privacy, hidden]
           end)

    hidden_hit = forged(hidden, "imc_feishu_hidden", "oc_fin")
    assert_raise RuntimeError, ~r/not covered/, fn -> read(ctx, hidden_hit) end

    # A privacy Group is refused even with a row written for it.
    assert :ok =
             CxoReadTargets.replace(
               tenant_id,
               c.targets ++
                 [%{group_id: privacy, target_kind: "standard_swarm", visible_from: c.visible_75}]
             )

    assert search(ctx, %{"query" => "needle privacy"})["hits"] == []
    privacy_hit = forged(privacy, "imc_feishu_privacy", "oc_priv")
    assert_raise RuntimeError, ~r/not accessible/, fn -> read(ctx, privacy_hit) end

    # A connect of another Group named in a hit_id is refused.
    other_connect = forged(swarm_75, "imc_feishu_2", "oc_ops")
    assert_raise RuntimeError, ~r/not accessible/, fn -> read(ctx, other_connect) end

    # The target row goes: the old hit_id is refused.
    assert :ok =
             CxoReadTargets.replace(tenant_id, Enum.reject(c.targets, &(&1.group_id == swarm_75)))

    assert_raise RuntimeError, ~r/not covered/, fn -> read(ctx, hit["hit_id"]) end
    assert search(ctx, %{"query" => "needle lark"})["hits"] == []
    assert :ok = CxoReadTargets.replace(tenant_id, c.targets)

    # The flag goes off with the rows kept: no search, no read.
    assert {:ok, _} = Groups.set_cxo_global_read(cxo, tenant_id, false)
    assert_raise RuntimeError, ~r/is off/, fn -> search(ctx, %{"query" => "needle"}) end
    assert_raise RuntimeError, ~r/is off/, fn -> read(ctx, hit["hit_id"]) end
    assert {:ok, _} = Groups.set_cxo_global_read(cxo, tenant_id, true)

    # A member who is no supervisor, and a supervisor removed: refused.
    member = tool_ctx(c.router, tenant_id, cxo, origin("imc_cxo", "U_MEMBER"))

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      search(member, %{"query" => "needle"})
    end

    # A supervisor who is no Organization owner now (the CFT owner sync took
    # them out of `inbound_whitelist.members`), and a schedule they made:
    # refused, though the Supervisors list still names them.
    schedule = schedule_ctx(c.router, tenant_id, cxo, "U_CEO")
    assert %{"messages" => [_ | _]} = read(schedule, hit["hit_id"])
    owners!(cxo, tenant_id, ["provider_user|imc_cxo|U_NEW_CEO"])

    for asker <- [ctx, schedule] do
      assert_raise RuntimeError, ~r/not an Organization owner any more/, fn ->
        search(asker, %{"query" => "needle"})
      end

      assert_raise RuntimeError, ~r/not an Organization owner any more/, fn ->
        read(asker, hit["hit_id"])
      end
    end

    owners!(cxo, tenant_id, [@supervisor])
    {:ok, _} = Groups.update(cxo, %{"ifc" => %{"supervisors" => []}}, tenant_id)

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      read(ctx, hit["hit_id"])
    end
  end

  defp search(ctx, args), do: args |> CxoTaskSearch.search_im_messages(ctx) |> Jason.decode!()

  defp read(ctx, hit_id),
    do: %{"hit_id" => hit_id} |> CxoTaskSearch.read_im_context(ctx) |> Jason.decode!()

  defp forged(group_id, connect_id, chat_id) do
    CxoImMirrorSearch.encode_hit_id(%{
      "p" => "feishu",
      "g" => group_id,
      "cn" => connect_id,
      "ch" => chat_id
    })
  end

  defp group!(tenant_id, name, attrs) do
    {:ok, %{"group_id" => id}} =
      Groups.create_preallocated(
        Map.put(attrs, "name", name),
        tenant_id,
        Ids.new_group_id(tenant_id)
      )

    id
  end

  defp connect!(tenant_id, group_id, connect_id, provider, app_id) do
    assert {:ok, _} =
             CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), %{
               "connect_id" => connect_id,
               "tenant_id" => tenant_id,
               "group_id" => group_id,
               "provider" => provider,
               "app_id" => app_id
             })
  end

  defp row(tenant_id, app_id, chat_id, message_id, create_time_us, chat_type, text) do
    %{
      "tenant_id" => tenant_id,
      "app_id" => app_id,
      "chat_id" => chat_id,
      "message_id" => message_id,
      "create_time_us" => create_time_us,
      "thread_id" => "",
      "chat_type" => chat_type,
      "actor_id" => "ou_sender",
      "actor_label" => "Lin",
      "text" => text
    }
  end

  defp tool_ctx(router, tenant_id, group_id, origin \\ origin("imc_cxo", "U_CEO")) do
    %{
      agent_id: router["agent_id"],
      tenant_id: tenant_id,
      group_id: group_id,
      source_message_ids: ["msg_one"],
      trusted_origin: Map.put(origin, "source_message_id", "msg_one"),
      trusted_origins: [Map.put(origin, "source_message_id", "msg_one")]
    }
  end

  # A schedule fire acting for `user`, the person who made it.
  defp schedule_ctx(router, tenant_id, group_id, user) do
    creator = {:provider_user, "imc_cxo", user}
    fire = "schedule:sch_recap:2026-12-03T09:00:00Z"

    origin = %{
      "provider" => "schedule",
      "schedule_id" => "sch_recap",
      "source_message_id" => fire,
      "authority" => %{
        "integrity" => "data",
        "principal" => SalixAgent.Principal.encode!({:schedule, "sch_recap", creator})
      }
    }

    %{
      agent_id: router["agent_id"],
      tenant_id: tenant_id,
      group_id: group_id,
      source_message_ids: [fire],
      trusted_origin: origin,
      trusted_origins: [origin]
    }
  end

  # The CFT owner sync's projection: the Organization owners now.
  defp owners!(group_id, tenant_id, keys) do
    {:ok, _} =
      Groups.update(
        group_id,
        %{"inbound_whitelist" => %{"restricted" => true, "members" => keys}},
        tenant_id
      )
  end

  defp origin(connect_id, user_id) do
    %{
      "provider" => "slack",
      "principal_ref" => %{"connect_id" => connect_id, "subject_id" => user_id}
    }
  end
end
