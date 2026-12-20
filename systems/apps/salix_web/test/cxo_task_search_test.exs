defmodule SalixWeb.CxoTaskSearchTest do
  @moduledoc """
  CXO global read of Task conversations through the Agent tools
  (`SalixAgent.Tools.CxoTaskSearch` → `SalixIM.CxoTaskSearch`):

    * only a `"cxo"` Group with `cxo_global_read: true` carries and runs
      `cxo.*`, and only for Groups with a target row; a row left while the
      flag is off, or a flag on without the row, gives nothing;
    * nothing from before a target's `visible_from` is found, read (also in
      the window around a newer hit) or listed;
    * a Task made from a private chat is found and read on this path, while
      `group.search_conversations` still leaves it out;
    * only a current supervisor of the `"cxo"` Group who is an Organization
      owner now (its `inbound_whitelist.members`) may ask, also through a
      schedule they made;
    * a cross-Swarm ask's Task (another Swarm's question and drafts no lead
      approved) keeps no search projection and is never found, read or
      listed, here, by `group.*` or by its own Group's search;
    * the time-window listing is bounded and paged.
  """
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_search_jobs]

  alias Salix.Control.Groups
  alias SalixAgent.ToolDisclosure
  alias SalixAgent.Tools.{CxoTaskSearch, GroupSearch}
  alias SalixIM.{ConversationSearchProjection, ConversationServer, GroupConversationSearch}
  alias SalixStore.{ConversationSearch, CxoReadTargets, Ids}

  @supervisor "provider_user|imc_cxo|U_CEO"

  @env_keys [
    {:salix_store, :s3_backend},
    {:salix_agent, :group_context_mod},
    {:salix_agent, :group_runtime_mod},
    {:salix_agent, :group_conversation_search_mod}
  ]

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev = Map.new(@env_keys, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)
    SystemsRuntime.put_env(:salix_agent, :group_runtime_mod, Salix.Bindings.AgentGroupRuntime)
    SystemsRuntime.put_env(:salix_agent, :group_conversation_search_mod, GroupConversationSearch)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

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
    eng = group!(tenant_id, "Engineering", %{"project_kind" => "standard"})
    team = group!(tenant_id, "Lin's Team Workspace", %{})
    hidden = group!(tenant_id, "Finance", %{"project_kind" => "standard"})

    {:ok, _} = Groups.update(cxo, %{"ifc" => %{"supervisors" => [@supervisor]}}, tenant_id)
    owners!(cxo, tenant_id, [@supervisor])

    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => cxo, "name" => "CXO Router", "role" => "router"},
        tenant_id
      )

    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    # Before the switch: an Engineering Task and its first Message.
    old_task = task!(eng, "Acquisition secret plan", %{})
    message!(eng, old_task, "needle acquisition price before the switch", "old-1")

    SystemsClock.advance(60_000)
    visible_from = SystemsClock.utc_now()
    SystemsClock.advance(1_000)

    # After the switch: a follow-up in the old Task, a Team Workspace Task made
    # from a Router private chat, and a Task of a Group without a target row.
    message!(eng, old_task, "needle acquisition follow-up after the switch", "new-1")

    team_task =
      task!(team, "Needle roadmap", %{
        "source_refs" => %{"conversation_kind" => "user_chat", "provider" => "comma"}
      })

    message!(team, team_task, "needle roadmap draft from the private chat", "tw-1")
    hidden_task = task!(hidden, "Needle budget", %{})

    # A Swarm Task made from a Feishu private chat: a standard Swarm target
    # keeps the cross-Group origin rules.
    swarm_dm_task =
      task!(eng, "Needle salary talk", %{
        "source_refs" => %{"chat_type" => "p2p", "chat_id" => "oc_dm_room"}
      })

    message!(eng, swarm_dm_task, "needle salary from a private chat", "dm-1")

    # Indexed Tasks of a target that become a privacy chat's Task and a
    # Collaborative Task afterwards.
    privacy_task = task!(eng, "Needle privacy chat", %{})
    message!(eng, privacy_task, "needle privacy chat words", "p-1")
    collab_task = task!(eng, "Needle together", %{})
    message!(eng, collab_task, "needle together words", "co-1")
    message!(hidden, hidden_task, "needle budget hidden", "h-1")

    # Cross-Swarm asks Engineering answers: one marked before its first
    # Message, one already indexed before it is marked.
    ask_task = task!(eng, "Needle department ask", %{})
    ask!(eng, ask_task, "ask_new")
    message!(eng, ask_task, "needle draft the lead never approved", "ask-1")
    indexed_ask_task = task!(eng, "Needle older ask", %{})
    message!(eng, indexed_ask_task, "needle older draft the lead never approved", "ask-2")

    # A group triage investigation's draft, which no check let reach the chat.
    triage_task = task!(eng, "Needle triage check", %{})

    {:ok, _} =
      ConversationServer.update_group_conversation_metadata_key(
        eng,
        triage_task,
        "group_triage",
        %{
          "provider" => "feishu",
          "batch_id" => "ltb_needle"
        }
      )

    message!(eng, triage_task, "needle draft the chat never approved", "triage-1")

    drain_search_projection!()

    ask!(eng, indexed_ask_task, "ask_old")

    {:ok, _} =
      ConversationServer.update_group_conversation_metadata_key(
        eng,
        privacy_task,
        "privacy_cft",
        %{"provider" => "feishu", "chat_id" => "oc_privacy"}
      )

    {:ok, _} =
      ConversationServer.update_group_conversation_metadata_key(
        eng,
        collab_task,
        "collaboration",
        %{"host_group_id" => eng}
      )

    targets = [
      %{group_id: eng, target_kind: "standard_swarm", visible_from: visible_from},
      %{group_id: team, target_kind: "team_workspace", visible_from: visible_from}
    ]

    assert :ok = CxoReadTargets.replace(tenant_id, targets)
    assert {:ok, _} = Groups.set_cxo_global_read(cxo, tenant_id, true)

    %{
      tenant_id: tenant_id,
      cxo: cxo,
      eng: eng,
      team: team,
      hidden: hidden,
      router: router,
      old_task: old_task,
      team_task: team_task,
      hidden_task: hidden_task,
      excluded: [
        hidden_task,
        swarm_dm_task,
        privacy_task,
        collab_task,
        ask_task,
        indexed_ask_task,
        triage_task
      ],
      ask_tasks: [ask_task, indexed_ask_task, triage_task],
      swarm_dm_task: swarm_dm_task,
      targets: targets,
      visible_from: visible_from
    }
  end

  test "search and read cover every target from visible_from on, private-chat Tasks included",
       %{tenant_id: tenant_id, cxo: cxo, eng: eng, team: team, hidden: hidden} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)

    hits = ctx |> search("needle") |> Map.fetch!("hits")
    by_task = Map.new(hits, &{&1["conversation_id"], &1})

    # Not found: a Group without a target row, a standard Swarm's Task from
    # a private chat, a privacy chat's Task, a Collaborative Task and a
    # cross-Swarm ask's Task.
    assert by_task |> Map.keys() |> Enum.sort() == Enum.sort([c.old_task, c.team_task])
    refute Jason.encode!(hits) =~ "salary"

    # The old Task is found by its new Message only, without its old title.
    old_hit = by_task[c.old_task]
    assert old_hit["group_id"] == eng
    assert old_hit["matched_field"] == "content"
    assert old_hit["snippet"] =~ "after the switch"
    assert old_hit["title"] == nil
    refute Jason.encode!(hits) =~ "before the switch"
    refute Jason.encode!(hits) =~ "secret plan"

    # The Team Workspace Task made from a private chat is found.
    team_hit = by_task[c.team_task]
    assert team_hit["group_id"] == team
    assert team_hit["target_kind"] == "team_workspace"
    assert team_hit["title"] == "Needle roadmap"

    # Nothing from before the switch is found by its own words.
    assert ctx |> search("price before") |> Map.fetch!("hits") == []

    # Reading around the new Message never shows the older one.
    old_read = read(ctx, old_hit["hit_id"])
    texts = Enum.map(old_read["messages"], & &1["text"])
    assert Enum.any?(texts, &(&1 =~ "after the switch"))
    refute Enum.any?(texts, &(&1 =~ "before the switch"))
    assert old_read["title"] == nil

    team_read = read(ctx, team_hit["hit_id"])
    assert Enum.any?(team_read["messages"], &(&1["text"] =~ "private chat"))

    # A hit_id made up for a Group without a target row is refused.
    forged =
      SalixIM.CxoTaskSearch.encode_hit_id(%{
        "k" => "cxo_task",
        "g" => hidden,
        "c" => c.hidden_task
      })

    assert_raise RuntimeError, ~r/not covered/, fn -> read(ctx, forged) end

    # The standard Swarm's private-chat Task cannot be read either.
    dm_hit_id =
      SalixIM.CxoTaskSearch.encode_hit_id(%{
        "k" => "cxo_task",
        "g" => eng,
        "c" => c.swarm_dm_task
      })

    assert_raise RuntimeError, ~r/not accessible/, fn -> read(ctx, dm_hit_id) end

    # The ordinary cross-Group search still leaves the private-chat Task out.
    {:ok, _} = Groups.update(cxo, %{"search_group_ids" => [team]}, tenant_id)

    ordinary =
      %{"query" => "needle"}
      |> GroupSearch.search_conversations(ctx)
      |> Jason.decode!()

    refute Enum.any?(ordinary["hits"], &(&1["source"] == "task_conversation"))
  end

  test "a cross-Swarm ask's or group triage investigation's Task is neither indexed nor found by any search",
       %{
         tenant_id: tenant_id,
         cxo: cxo,
         eng: eng,
         ask_tasks: [ask_task, _, triage_task] = ask_tasks
       } =
         c do
    ctx = tool_ctx(c.router, tenant_id, cxo)

    # The projection keeps nothing of the Task marked before its Message.
    assert {:ok, rows} = ConversationSearch.search_groups([eng], "approved", limit: 20)
    refute Enum.any?(rows, &(&1["conversation_id"] in [ask_task, triage_task]))

    # The CXO global read neither finds nor reads either Task.
    refute ctx |> search("approved") |> Map.fetch!("hits") |> Enum.any?()

    for task <- ask_tasks do
      hit_id = SalixIM.CxoTaskSearch.encode_hit_id(%{"k" => "cxo_task", "g" => eng, "c" => task})
      assert_raise RuntimeError, ~r/not accessible/, fn -> read(ctx, hit_id) end
    end

    # Nor does another Group's search authorized on Engineering.
    {:ok, _} = Groups.update(cxo, %{"search_group_ids" => [eng]}, tenant_id)

    ordinary =
      %{"query" => "needle"}
      |> GroupSearch.search_conversations(ctx)
      |> Jason.decode!()

    assert Enum.any?(ordinary["hits"], &(&1["conversation_id"] == c.old_task))
    refute Enum.any?(ordinary["hits"], &(&1["conversation_id"] in ask_tasks))

    # Nor Engineering's own search.
    assert {:ok, own} =
             SalixIM.Conversations.search_group_conversations_by_keywords(eng, "approved",
               limit: 20
             )

    refute Enum.any?(own, &(&1["conversation_id"] in ask_tasks))
  end

  test "the flag and the target row are both required, on every call",
       %{tenant_id: tenant_id, cxo: cxo, eng: eng} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)
    disclosure_ctx = %{tenant_id: tenant_id, group_id: cxo, agent_id: c.router["agent_id"]}

    assert "cxo.search_tasks" in disclosed(disclosure_ctx)
    [old_hit] = ctx |> search("follow-up") |> Map.fetch!("hits")

    # The rows stay, the flag goes off: no disclosure, no search, no read.
    assert {:ok, _} = Groups.set_cxo_global_read(cxo, tenant_id, false)
    refute Enum.any?(disclosed(disclosure_ctx), &String.starts_with?(&1, "cxo."))

    assert_raise RuntimeError, ~r/CXO global read of this group is off/, fn ->
      search(ctx, "needle")
    end

    assert_raise RuntimeError, ~r/is off/, fn -> read(ctx, old_hit["hit_id"]) end

    assert_raise RuntimeError, ~r/is off/, fn ->
      list(ctx, %{"since" => iso(c.visible_from), "until" => iso_in(c.visible_from, 3_600)})
    end

    # The flag is on, Engineering's row is gone: Engineering gives nothing.
    assert {:ok, _} = Groups.set_cxo_global_read(cxo, tenant_id, true)
    assert :ok = CxoReadTargets.replace(tenant_id, Enum.reject(c.targets, &(&1.group_id == eng)))

    hits = ctx |> search("needle") |> Map.fetch!("hits")
    assert Enum.map(hits, & &1["conversation_id"]) == [c.team_task]
    assert_raise RuntimeError, ~r/not covered/, fn -> read(ctx, old_hit["hit_id"]) end

    # Another Group's flag does not open this path: a standard Group refuses it.
    assert {:error, :cxo_global_read_off} =
             GroupConversationSearch.cxo_search(eng, %{"query" => "needle"})
  end

  test "only a current supervisor may ask", %{tenant_id: tenant_id, cxo: cxo} = c do
    member = tool_ctx(c.router, tenant_id, cxo, origin("imc_cxo", "U_MEMBER"))

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      search(member, "needle")
    end

    ctx = tool_ctx(c.router, tenant_id, cxo)
    assert [_ | _] = ctx |> search("needle") |> Map.fetch!("hits")

    # Removed from the supervisors: the next call is refused.
    {:ok, _} = Groups.update(cxo, %{"ifc" => %{"supervisors" => []}}, tenant_id)

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      search(ctx, "needle")
    end

    assert_raise RuntimeError, ~r/only for this group's supervisors/, fn ->
      list(ctx, %{"since" => iso(c.visible_from), "until" => iso_in(c.visible_from, 3_600)})
    end
  end

  # The CFT owner sync takes a demoted owner out of the `"cxo"` Group's
  # `inbound_whitelist.members`; the Supervisors list is set by hand and still
  # names them.
  test "a supervisor who is no owner now is refused, also through their schedule",
       %{tenant_id: tenant_id, cxo: cxo} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)
    schedule = schedule_ctx(c.router, tenant_id, cxo, "U_CEO")
    window = %{"since" => iso(c.visible_from), "until" => iso_in(c.visible_from, 3_600)}

    [hit | _] = ctx |> search("needle") |> Map.fetch!("hits")
    assert %{"messages" => [_ | _]} = read(ctx, hit["hit_id"])
    assert [_ | _] = schedule |> search("needle") |> Map.fetch!("hits")
    assert %{"messages" => [_ | _]} = read(schedule, hit["hit_id"])

    # The cxo Group may also hold a plain search grant: `group.*` follows the
    # same owner rule there.
    {:ok, _} = Groups.update(cxo, %{"search_group_ids" => [c.eng]}, tenant_id)
    [group_hit | _] = ctx |> group_search("needle") |> Map.fetch!("hits")
    assert %{"messages" => [_ | _]} = group_read(schedule, group_hit["hit_id"])

    owners!(cxo, tenant_id, ["provider_user|imc_cxo|U_NEW_CEO"])

    for asker <- [ctx, schedule] do
      assert_raise RuntimeError, ~r/not an Organization owner any more/, fn ->
        search(asker, "needle")
      end

      assert_raise RuntimeError, ~r/not an Organization owner any more/, fn ->
        read(asker, hit["hit_id"])
      end

      assert_raise RuntimeError, ~r/not an Organization owner any more/, fn ->
        list(asker, window)
      end

      assert_raise RuntimeError, ~r/not an Organization owner any more/, fn ->
        group_search(asker, "needle")
      end

      assert_raise RuntimeError, ~r/not an Organization owner any more/, fn ->
        group_read(asker, group_hit["hit_id"])
      end
    end

    # Owner again: admitted on the next call.
    owners!(cxo, tenant_id, [@supervisor])
    assert %{"messages" => [_ | _]} = read(schedule, hit["hit_id"])
  end

  test "the window lists visible Tasks one bounded page at a time",
       %{tenant_id: tenant_id, cxo: cxo} = c do
    ctx = tool_ctx(c.router, tenant_id, cxo)

    # From long before the switch: only what is visible is listed.
    window = %{
      "since" => iso_in(c.visible_from, -3_600),
      "until" => iso_in(c.visible_from, 3_600)
    }

    # One Task per page at most; Tasks the origin rules drop leave a page
    # short, never the cursor.
    pages = list_pages(ctx, Map.put(window, "limit", 1), nil, [])
    assert Enum.all?(pages, &(length(&1["tasks"]) <= 1))
    tasks = Enum.flat_map(pages, & &1["tasks"])
    assert length(pages) > length(tasks)
    first_cursor = hd(pages)["next_cursor"]
    listed = Map.new(tasks, &{&1["conversation_id"], &1})
    assert listed |> Map.keys() |> Enum.sort() == Enum.sort([c.old_task, c.team_task])
    assert Enum.all?(c.excluded, &(not Map.has_key?(listed, &1)))
    # The old Task counts only its Message after the switch, without its title.
    assert listed[c.old_task]["message_count"] == 1
    assert listed[c.old_task]["title"] == ""
    assert listed[c.team_task]["title"] == "Needle roadmap"

    read = read(ctx, listed[c.old_task]["hit_id"])
    refute Enum.any?(read["messages"], &(&1["text"] =~ "before the switch"))

    # A window that ends before the switch lists nothing; a cursor serves only
    # its own window; a window is at most 31 days.
    before = %{"since" => iso_in(c.visible_from, -3_600), "until" => iso(c.visible_from)}
    assert list(ctx, before)["tasks"] == []

    assert_raise RuntimeError, ~r/invalid cursor/, fn ->
      list(ctx, Map.put(before, "cursor", first_cursor))
    end

    assert_raise RuntimeError, ~r/at most 31 days/, fn ->
      list(ctx, %{"since" => iso_in(c.visible_from, -40 * 86_400), "until" => iso(c.visible_from)})
    end
  end

  defp search(ctx, query),
    do: %{"query" => query} |> CxoTaskSearch.search_tasks(ctx) |> Jason.decode!()

  defp read(ctx, hit_id),
    do: %{"hit_id" => hit_id} |> CxoTaskSearch.read_task(ctx) |> Jason.decode!()

  defp list(ctx, args), do: args |> CxoTaskSearch.list_tasks(ctx) |> Jason.decode!()

  defp group_search(ctx, query),
    do: %{"query" => query} |> GroupSearch.search_conversations(ctx) |> Jason.decode!()

  defp group_read(ctx, hit_id),
    do: %{"hit_id" => hit_id} |> GroupSearch.read_conversation(ctx) |> Jason.decode!()

  defp list_pages(ctx, args, cursor, pages) do
    page = list(ctx, if(cursor, do: Map.put(args, "cursor", cursor), else: args))
    pages = [page | pages]

    case page["next_cursor"] do
      nil -> Enum.reverse(pages)
      next -> list_pages(ctx, args, next, pages)
    end
  end

  defp disclosed(ctx) do
    "router"
    |> ToolDisclosure.materialize_static(
      :internal,
      SalixAgent.PolicyDecoder.with_ordinary_defaults(ctx)
    )
    |> Map.fetch!("tools")
    |> Enum.map(& &1["name"])
  end

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso_in(%DateTime{} = at, seconds), do: at |> DateTime.add(seconds) |> iso()

  defp group!(tenant_id, name, attrs) do
    {:ok, %{"group_id" => id}} =
      Groups.create_preallocated(
        Map.put(attrs, "name", name),
        tenant_id,
        Ids.new_group_id(tenant_id)
      )

    id
  end

  defp task!(group_id, title, attrs) do
    {:ok, task} =
      ConversationServer.create_group_conversation(
        group_id,
        Map.merge(
          %{"title" => title, "kind" => "agent_task", "participants" => [user_participant()]},
          attrs
        )
      )

    task["conversation_id"]
  end

  defp ask!(group_id, conversation_id, ask_id) do
    {:ok, _} =
      ConversationServer.update_group_conversation_metadata_key(
        group_id,
        conversation_id,
        "cross_swarm_ask",
        %{"ask_id" => ask_id, "source_group_id" => "grp_asking"}
      )
  end

  defp message!(group_id, conversation_id, content, request_id) do
    {:ok, _} =
      ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
        "content" => content,
        "client_request_id" => request_id
      })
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

  defp drain_search_projection! do
    case ConversationSearch.claim_one("cxo-search-test-projector", 30_000) do
      {:ok, nil} ->
        :ok

      {:ok, claim} ->
        assert :ok = ConversationSearchProjection.process_claim(claim)
        assert :ok = ConversationSearch.complete(claim)
        drain_search_projection!()

      {:error, reason} ->
        flunk("Task-search projection claim failed: #{inspect(reason)}")
    end
  end

  defp user_participant do
    %{
      "actor_type" => "user",
      "user_id" => "u_test",
      "state" => "active",
      "notification_filter" => %{"messages" => "all", "statuses" => "none"}
    }
  end
end
