defmodule SalixAgent.Loops.LoopTasksReferenceTest do
  use SystemsClock.Case, async: false

  require SystemsRuntime.Proc

  alias SalixAgent.{AgentWorkspace, Decide, Loops, Spinfoam.Build}
  alias SalixAgent.Tools.Loops, as: LoopTools
  alias SalixIM.{ConversationInput, ConversationServer, Provider}
  alias SalixIM.TestSupport.ProviderFixture
  alias SalixStore.{CasRecord, Ids, Keys}
  alias SalixAgent.Loops.{Capabilities, Host, Sdk}
  alias SalixStore.Loops, as: Store

  @moduletag :spinfoam
  @interval :timer.minutes(15)
  @http "web.http_request"
  @conversation "im_api.internal.read_conversation"
  @lark "im_api.lark.get_thread_replies"
  @feishu "im_api.feishu.get_thread_replies"
  @command "env.exec"
  @history "im_api.slack.get_channel_history"
  @replies "im_api.slack.get_thread_replies"
  @scripts Path.expand(
             "../../../../../../resources/salix-system-files/skills/loop-tasks/scripts",
             __DIR__
           )
  @capabilities Enum.map(
                  [
                    @http,
                    @conversation,
                    @lark,
                    @feishu,
                    @history,
                    @replies,
                    @command,
                    "loop.next_run",
                    "loop.state.put",
                    "agent.notify",
                    "decide"
                  ],
                  &%{"name" => &1, "arguments" => %{}}
                )

  defmodule SourceAPI do
    import Plug.Conn

    def init(options), do: options

    def call(%{path_info: ["release"]} = conn, _options) do
      revision = revision()
      head = "<html><head><title>Release</title></head>Version: #{revision}\n"

      conn
      |> put_resp_content_type("text/html")
      |> send_resp(200, String.pad_trailing(head, 71_695, "x"))
    end

    def call(
          %{path_info: ["open-apis", "auth", "v3", "tenant_access_token", "internal"]} = conn,
          _options
        ) do
      json(conn, %{"code" => 0, "tenant_access_token" => "fixture-token", "expire" => 7200})
    end

    def call(%{path_info: ["open-apis", "bot", "v3", "info"]} = conn, _options) do
      json(conn, %{"code" => 0, "bot" => %{"open_id" => "ou_bot", "app_name" => "Demo"}})
    end

    def call(%{path_info: ["open-apis", "im", "v1", "messages"]} = conn, _options) do
      conn = fetch_query_params(conn)
      thread = conn.query_params["container_id"]

      item = %{
        "message_id" => "om_" <> thread,
        "thread_id" => thread,
        "chat_id" => "oc_demo",
        "create_time" => "1700000000000",
        "update_time" => revision(),
        "updated" => true,
        "deleted" => false,
        "msg_type" => "text",
        "sender" => %{"id" => "ou_demo", "id_type" => "open_id", "sender_type" => "user"},
        "body" => %{"content" => Jason.encode!(%{"text" => String.duplicate("x", 25_000)})}
      }

      json(conn, %{"code" => 0, "data" => %{"items" => [item], "has_more" => false}})
    end

    def call(conn, _options), do: send_resp(conn, 404, "fixture route not found")

    defp revision, do: SystemsRuntime.PersistentTerm.get({__MODULE__, :revision})

    defp json(conn, value) do
      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(value))
    end
  end

  setup_all do
    if not Host.status().available do
      SystemsClock.manual()

      try do
        SystemsClock.settle(
          until: fn -> Host.status().available end,
          io: SalixAgent.TestSupport.Settle.io()
        )
      after
        SystemsClock.reset()
      end
    end

    sources =
      @scripts
      |> Path.join("*.{c,h}")
      |> Path.wildcard()
      |> Map.new(&{Path.basename(&1), File.read!(&1)})

    poll = compile!(sources, "poll.c")
    slack = compile!(sources, "poll_slack.c")
    assert byte_size(poll) < 64_000
    assert byte_size(slack) < 64_000
    compile!(%{"main.c" => Sdk.example_program()}, "main.c")
    compile!(%{"main.c" => Decide.example_program(:loop)}, "main.c")

    %{elf: poll, slack: slack}
  end

  setup do
    # The native guest uses its own wall clock. Release each overdue window
    # from the host only when the test clock reaches its scheduled time.
    SystemsClock.manual(epoch: ~U[2024-01-01 09:35:00Z])
    on_exit(&SystemsClock.reset/0)
    :ok
  end

  test "eight quiet 15-minute windows probe once and keep the same schedule after replacement",
       %{elf: elf} do
    source = http_source()
    state = %{"watermarks" => %{"release-feed" => %{"cursor" => "r1"}}, "pending" => nil}
    guest = start_guest(elf, [source], %{state: state})

    guest =
      Enum.reduce(1..8, guest, fn window, guest ->
        guest =
          if window == 5 do
            :ok = Host.object_unload(guest.id)
            replacement = start_guest(elf, [source], guest)
            assert replacement.due == guest.due
            replacement
          else
            guest
          end

        {next, calls} = window(guest, [http("r1", String.duplicate("x", window))])
        assert [{@http, %{"max_response_bytes" => 4096}}] = calls
        assert next.state == state
        assert next.wakes == %{}
        next
      end)

    stop_guest(guest)
  end

  test "bounded HTTP prefixes find a version after HTML and ignore changing page tails", %{
    elf: elf
  } do
    guest = start_guest(elf, [http_source()])
    {guest, [{@http, _}, {"loop.state.put", _}]} = window(guest, [http_prefix("r1", "a")])

    guest =
      Enum.reduce(["b", "c", "d"], guest, fn tail, guest ->
        {guest, [{@http, %{"max_response_bytes" => 4096}}]} =
          window(guest, [http_prefix("r1", tail)])

        assert guest.wakes == %{}
        guest
      end)

    {guest, calls} = window(guest, [http_prefix("r2", "e")])

    assert [%{"source_ref" => "https://releases.example.com/status", "version" => "r2"}] =
             wake_changes(calls)

    assert map_size(guest.wakes) == 1
    stop_guest(guest)
  end

  test "a conversation starts at its tail and continues past a detail handoff", %{elf: elf} do
    source =
      source("watch-log", "conversation", "conversation-demo",
        arguments: %{"conversation_id" => "conversation-demo"}
      )

    guest = start_guest(elf, [source])
    {guest, calls} = window(guest, [page(70_000)])

    assert [
             {@conversation, %{"compact" => true, "tail" => 1, "query" => "poll changes"}},
             {"loop.state.put", _}
           ] = calls

    assert guest.wakes == %{}

    reply =
      {@conversation,
       envelope(%{
         "messages" => [
           %{"seq" => 70_002},
           %{"seq" => 70_003, "message_id" => "msg-large", "detail_required" => true}
         ],
         "bounds" => %{"head_seq" => 1, "tail_seq" => 70_004},
         "covered" => %{"first_seq" => 70_002, "last_seq" => 70_002},
         "has_newer" => true
       })}

    {guest, calls} = window(guest, [page(70_001, true), reply])

    assert [
             %{
               "first_seq" => 70_001,
               "last_seq" => 70_003,
               "details" => [
                 %{"seq" => 70_003, "message_id" => "msg-large"}
               ]
             }
           ] = wake_changes(calls)

    assert guest.state["watermarks"]["watch-log"]["cursor"] == 70_003

    {guest, calls} = window(guest, [page(70_004)])
    assert [%{"first_seq" => 70_004, "last_seq" => 70_004}] = wake_changes(calls)
    assert map_size(guest.wakes) == 2
    stop_guest(guest)
  end

  test "16 long Feishu threads reload in steady and pending states and share one wake", %{
    elf: elf
  } do
    names =
      for n <- 1..16,
          do: "omt_dc13264520392913993dd051dba21d" <> String.pad_leading("#{n}", 2, "0")

    sources =
      names
      |> Enum.with_index(1)
      |> Enum.map(fn {name, n} ->
        source("watch-#{n}", "thread", name,
          provider: "feishu",
          action: "Check the thread.",
          next_action: "Post its changes.",
          arguments: %{
            "connect_id" => "cli_a7d608e235f6101c",
            "thread_id" => name
          }
        )
      end)

    old =
      for "omt_" <> id <- names,
          do: messages(@feishu, [row("om_" <> id, "1700000000000")])

    new =
      for "omt_" <> id <- names,
          do: messages(@feishu, [row("om_" <> id, "1700000060000")])

    guest = start_guest(elf, sources)
    {guest, _calls} = window(guest, old)
    stable = guest.state
    assert guest.wakes == %{}
    assert byte_size(Jason.encode!(stable)) <= 2200

    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, sources, guest)
    {guest, calls} = window(guest, old)
    assert Enum.map(calls, &elem(&1, 0)) == List.duplicate(@feishu, 16)

    {guest, calls} = window(guest, new, cut_at_wake: true)
    changes = wake_changes(calls)
    assert Enum.map(changes, & &1["source_ref"]) == names

    assert Enum.all?(changes, fn change ->
             change["provider"] == "feishu" and change["mode"] == "thread" and
               match?(
                 [
                   %{
                     "message_id" => "om_" <> _,
                     "update_time" => "1700000060000",
                     "deleted" => false
                   }
                 ],
                 change["messages"]
               )
           end)

    assert guest.state["watermarks"] == stable["watermarks"]
    assert is_map(guest.state["pending"])
    assert map_size(guest.wakes) == 1

    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, sources, guest)
    {guest, calls} = window(guest, new)
    assert [_pending_retry] = for({"agent.notify", wake} <- calls, do: wake)
    assert map_size(guest.wakes) == 1
    assert guest.state["pending"] == nil
    assert byte_size(Jason.encode!(guest.state)) <= 2200
    assert {:ok, %{"run_count" => 1}} = Store.get(guest.loop_id)
    stop_guest(guest)
  end

  test "an oversized batch wakes with a summary and commits every proposed watermark", %{elf: elf} do
    sources =
      for n <- 1..16 do
        source("command-#{n}", "command", String.duplicate("device-", 18) <> "#{n}",
          action: "Check the file.",
          next_action: "Report anomalies.",
          arguments: %{"command" => "check"}
        )
      end

    guest = start_guest(elf, sources)
    failure = command(1, String.duplicate("\"", 128))
    {guest, calls} = window(guest, List.duplicate(failure, 16))

    assert %{"gap" => true, "instructions" => [_], "window" => due} = body = only_wake(calls)
    refute Map.has_key?(body, "changes")
    assert byte_size(Jason.encode!(body)) < 3000
    assert guest.state["pending"] == nil
    assert map_size(guest.state["watermarks"]) == 16
    assert Enum.all?(guest.state["watermarks"], fn {_id, mark} -> mark["cursor"] == due end)

    {guest, _calls} = window(guest, List.duplicate(command(0, "ok"), 16))
    assert map_size(guest.wakes) == 1
    stop_guest(guest)
  end

  test "a committed version wake replays the same self-contained body after a lost acknowledgment",
       %{elf: elf} do
    source = http_source()
    guest = start_guest(elf, [source])
    {guest, [{@http, _}, {"loop.state.put", _}]} = window(guest, [http("r1")])

    {guest, [{@http, _}, {"loop.state.put", _}, {"agent.notify", wake}]} =
      window(guest, [http("r2")], cut_at_wake: true)

    key = wake["dedup_key"]
    assert guest.state["pending"]["dedup_key"] == key
    assert key =~ ~r/^poll:\d+:\d+$/
    assert guest.state["watermarks"]["release-feed"]["cursor"] == "r1"
    assert {:ok, %{"checkpoint" => checkpoint, "run_count" => 1}} = Store.get(guest.loop_id)
    assert checkpoint == guest.state

    assert %{
             "instructions" => [instructions],
             "changes" => [%{"instruction" => 0, "source_ref" => ref, "version" => "r2"}],
             "window" => due
           } = Jason.decode!(wake["content"])

    assert ref == source["source_ref"]
    assert due == now()
    assert instructions == Map.take(source, ~w(action target next_action))

    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, [source], guest)

    {guest, [{"agent.notify", ^wake}, {"loop.state.put", _}, {@http, _}]} =
      window(guest, [http("r2")])

    assert guest.state == %{
             "watermarks" => %{"release-feed" => %{"cursor" => "r2"}},
             "pending" => nil
           }

    assert guest.wakes == %{key => wake}
    assert {:ok, %{"run_count" => 1}} = Store.get(guest.loop_id)

    {guest, calls} = window(guest, [http("r1")])
    assert [%{"version" => "r1"}] = wake_changes(calls)
    {guest, calls} = window(guest, [http("r2")])
    assert [%{"version" => "r2"}] = wake_changes(calls)
    assert map_size(guest.wakes) == 3
    stop_guest(guest)
  end

  test "failure thresholds retain the old cursor and recovery reads from it", %{elf: elf} do
    source =
      source("watch-log", "conversation", "conversation-demo",
        arguments: %{"conversation_id" => "conversation-demo", "after_seq" => 10}
      )

    guest = start_guest(elf, [source])
    {guest, _calls} = window(guest, [page(11)])
    first_failed = now() + @interval

    failed_reads = [
      {@conversation, {:error, "timeout"}},
      {@conversation, envelope(%{"truncated" => true, "messages" => [%{"seq" => 12}]})},
      {@conversation, envelope(%{"error" => %{"code" => "range_gap"}})},
      {@conversation, envelope(%{"range_gap" => true})},
      {@conversation, envelope(%{"error" => "unavailable"})},
      {@conversation, {:ok, %{"error" => true, "content" => "{}"}}}
    ]

    guest =
      failed_reads
      |> Enum.with_index(1)
      |> Enum.reduce(guest, fn {reply, attempt}, guest ->
        {next, calls} = window(guest, [reply])
        assert [{@conversation, %{"after_seq" => 11, "compact" => true}} | _] = calls
        assert next.state["watermarks"]["watch-log"]["cursor"] == 11

        assert Enum.count(calls, &match?({"agent.notify", _}, &1)) ==
                 if(attempt == 3, do: 1, else: 0)

        next
      end)

    assert [alert] =
             for(
               {_key, %{"content" => content}} <- guest.wakes,
               change <- Jason.decode!(content)["changes"],
               change["status"] == "unverified",
               do: change
             )

    assert %{"first_failed_window" => ^first_failed, "source_ref" => "conversation-demo"} = alert

    {guest, calls} = window(guest, [page(12, true), page(13)])

    assert [{@conversation, %{"after_seq" => 11}}, {@conversation, %{"after_seq" => 12}} | _] =
             calls

    assert [%{"source_ref" => "conversation-demo", "first_seq" => 12, "last_seq" => 13}] =
             wake_changes(calls)

    assert guest.state["watermarks"]["watch-log"] == %{"cursor" => 13}
    assert map_size(guest.wakes) == 3
    stop_guest(guest)
  end

  test "an archived conversation cursor reanchors and wakes with its previous sequence", %{
    elf: elf
  } do
    source =
      source("watch-log", "conversation", "conversation-demo",
        arguments: %{"conversation_id" => "conversation-demo", "after_seq" => 10}
      )

    guest = start_guest(elf, [source])
    range_gap = %{"error" => %{"code" => "range_gap", "bounds" => %{"tail_seq" => 20}}}
    {guest, calls} = window(guest, [{@conversation, envelope(range_gap)}])
    assert [%{"gap" => true, "previous_seq" => 10, "last_seq" => 20}] = wake_changes(calls)
    assert guest.state["watermarks"]["watch-log"] == %{"cursor" => 20}

    {guest, calls} = window(guest, [page(21)])
    assert [{@conversation, %{"after_seq" => 20}} | _] = calls
    assert [%{"first_seq" => 21, "last_seq" => 21}] = wake_changes(calls)
    stop_guest(guest)
  end

  test "two sources track their own edit tuples and backfill to the saved descending anchor",
       %{elf: elf} do
    left = thread("feishu", "thread-left")
    right = thread("lark", "thread-right")
    guest = start_guest(elf, [left, right])
    a = row("msg-old", "100")
    b = row("msg-right", "200")

    {guest, _calls} = window(guest, [messages(@feishu, [a]), messages(@lark, [b])])

    newest = row("msg-new", "300")
    deleted = Map.put(b, "deleted", true)

    {guest, calls} =
      window(guest, [
        messages(@feishu, [newest], "backfill"),
        messages(@feishu, [a]),
        messages(@lark, [deleted])
      ])

    assert Enum.filter(calls, fn {name, _} -> name in [@feishu, @lark] end) == [
             {@feishu, thread_args("thread-left")},
             {@feishu, Map.put(thread_args("thread-left"), "page_token", "backfill")},
             {@lark, thread_args("thread-right")}
           ]

    assert [left_body, right_body] = wake_changes(calls)

    assert %{"source_ref" => "thread-left", "messages" => [%{"message_id" => "msg-new"}]} =
             left_body

    assert %{
             "source_ref" => "thread-right",
             "messages" => [
               %{"message_id" => "msg-right", "update_time" => "200", "deleted" => true}
             ]
           } = right_body

    {guest, calls} = window(guest, [messages(@feishu, [newest]), messages(@lark, [deleted])])
    assert Enum.map(calls, &elem(&1, 0)) == [@feishu, @lark]
    assert map_size(guest.wakes) == 1
    stop_guest(guest)
  end

  test "a missing anchor or local index gap wakes and saves the new anchor", %{elf: elf} do
    guest = start_guest(elf, [thread("lark", "thread-gap")])
    {guest, _calls} = window(guest, [messages(@lark, [row("msg-old", "100")])])

    {guest, calls} =
      window(guest, [
        messages(@lark, [row("msg-new", "200")], "more-1"),
        messages(@lark, [row("msg-next", "199")], "more-2"),
        messages(@lark, [row("msg-next-2", "198")], "more-3")
      ])

    assert [%{"gap" => true, "previous_anchor" => "msg-old", "anchor" => "msg-new"}] =
             wake_changes(calls)

    assert %{"anchor" => "msg-new"} = guest.state["watermarks"]["thread-gap"]["cursor"]

    indexed =
      {@lark,
       envelope(%{
         "messages" => [%{"message_id" => "msg-index"}],
         "has_more" => false,
         "source" => "local_index",
         "incomplete" => %{"reason" => "not_synced"}
       })}

    {guest, calls} = window(guest, [indexed])
    assert [%{"gap" => true, "anchor" => "msg-index"}] = wake_changes(calls)
    {guest, [{@lark, _}]} = window(guest, [indexed])
    assert map_size(guest.wakes) == 2
    stop_guest(guest)
  end

  test "fixed commands stay quiet on success and wake for exit or output anomalies", %{elf: elf} do
    source =
      source("snapshot", "command", "device-demo/environment-demo",
        arguments: %{
          "device_id" => "device-demo",
          "environment" => "environment-demo",
          "command" => "snapshot --verify",
          "description" => "Verify snapshot",
          "timeout" => 5
        },
        expected_stdout: "verified"
      )

    guest = start_guest(elf, [source])

    guest =
      Enum.reduce(1..3, guest, fn _, guest ->
        {next, [{@command, _}]} = window(guest, [command(0, "verified\r\n")])
        assert next.wakes == %{}
        next
      end)

    {guest, calls} = window(guest, [command(3, "failed")])
    assert [%{"exit_code" => 3, "stdout" => "failed"}] = wake_changes(calls)
    assert map_size(guest.wakes) == 1

    {guest, calls} = window(guest, [command(0, "unexpected")])
    assert [%{"exit_code" => 0, "stdout" => "unexpected"}] = wake_changes(calls)
    assert map_size(guest.wakes) == 2
    stop_guest(guest)
  end

  test "a report wakes once at its due time even without change results", %{elf: elf} do
    source = source("daily", "report", "watch-task-demo")
    trigger = %{"cron" => "0 10 * * *", "timezone" => "Etc/UTC"}
    guest = start_guest(elf, [source], %{trigger: trigger})
    guest = Map.put(guest, :notify_failures, 1)
    {guest, calls} = window(guest, [])
    assert [wake, retried] = for({"agent.notify", args} <- calls, do: args)
    assert retried == wake

    assert %{"window" => due, "changes" => [%{"source_ref" => "watch-task-demo"}]} =
             Jason.decode!(wake["content"])

    assert DateTime.from_unix!(due, :millisecond) == ~U[2024-01-01 10:00:00.000Z]
    assert map_size(guest.wakes) == 1
    stop_guest(guest)
  end

  test "source_path builds the reference and the guest reads live compact and HTTP capabilities" do
    {context, sources, chat} = capability_fixture()
    path = "/loops/periodic-reference.elf"

    args = %{"source_path" => "/.runtime/skills/loop-tasks/scripts/poll.c", "path" => path}

    assert_raise RuntimeError, ~r/no file at source_path/, fn ->
      LoopTools.build(args, context)
    end

    context =
      SalixAgent.TestSupport.with_plugin_projection(context,
        skills: ["loop-tasks"],
        skill_prefixes: []
      )

    {report, [event]} =
      LoopTools.build(args, context)

    assert %{"state" => "succeeded", "path" => ^path, "elf_bytes" => size} = Jason.decode!(report)
    assert size <= Build.max_elf_bytes()

    assert {:ok, _} =
             AgentWorkspace.seed_operation(context.agent_id, "reference-build", %{}, [event])

    assert {:ok, <<127, "ELF", _::binary>> = elf} = AgentWorkspace.read(context.agent_id, path)

    slack_args = %{
      "source_path" => "/.runtime/skills/loop-tasks/scripts/poll_slack.c",
      "path" => "/loops/slack.elf"
    }

    assert {report, [_event]} = LoopTools.build(slack_args, context)
    assert %{"state" => "succeeded", "elf_bytes" => slack_size} = Jason.decode!(report)
    assert slack_size < 64_000

    caller = Map.put(slack_args, "files", %{"poll_core.h" => "#error caller header"})
    assert %{"state" => "failed"} = failed = Jason.decode!(LoopTools.build(caller, context))
    assert inspect(failed) =~ "caller header"

    assert_raise RuntimeError, ~r/spinfoam.h/, fn ->
      LoopTools.build(Map.put(slack_args, "files", %{"spinfoam.h" => "int x;"}), context)
    end

    guest = start_guest(elf, sources, %{context: context})
    reads = Enum.map([@conversation, @feishu, @lark, @http], &{&1, :capability})
    {guest, calls} = window(guest, reads)

    assert {@conversation,
            %{
              "connect_id" => "internal",
              "query" => "poll changes",
              "compact" => true,
              "tail" => 1
            }} =
             hd(calls)

    assert guest.wakes == %{}
    assert guest.state["watermarks"]["audit-log"]["cursor"] == 0
    assert guest.state["watermarks"]["release-feed"]["cursor"] == "1700000060000"

    append!(context, chat, "small new item")
    large = append!(context, chat, String.duplicate("a", 40 * 1024))
    append!(context, chat, "next ordinary item")
    SystemsRuntime.PersistentTerm.put({SourceAPI, :revision}, "1700000120000")

    {guest, calls} = window(guest, reads)
    large_id = large["message_id"]

    assert [
             %{"first_seq" => 1, "last_seq" => 2, "details" => [%{"message_id" => ^large_id}]},
             %{"provider" => "feishu", "messages" => [%{"update_time" => "1700000120000"}]},
             %{"provider" => "lark", "messages" => [%{"update_time" => "1700000120000"}]},
             %{"version" => "1700000120000"}
           ] = wake_changes(calls)

    assert guest.state["watermarks"]["audit-log"]["cursor"] == 2
    assert map_size(guest.wakes) == 1

    {guest, calls} = window(guest, reads)
    assert [%{"source_ref" => ^chat, "first_seq" => 3, "last_seq" => 3}] = wake_changes(calls)
    assert map_size(guest.wakes) == 2
    stop_guest(guest)
  end

  test "Slack channel history sets a quiet baseline and wakes for a new message, edit or reply count",
       %{slack: elf} do
    busy = slack_chat("busy", "C1")
    empty = slack_chat("empty", "C2")
    guest = start_guest(elf, [busy, empty])
    rows = [srow(3, %{"user" => "U1"}), srow(2), srow(1)]

    {guest, calls} = window(guest, [history(rows), history([])])

    assert [
             {@history,
              %{"connect_id" => "slack-demo", "channel" => "C1", "compact" => true, "limit" => 30}},
             {@history,
              %{"connect_id" => "slack-demo", "channel" => "C2", "compact" => true, "limit" => 30}},
             {"loop.state.put", _}
           ] = calls

    assert Map.keys(elem(hd(calls), 1)) |> Enum.sort() == ~w(channel compact connect_id limit)
    assert guest.wakes == %{}
    assert %{"anchor" => anchor} = guest.state["watermarks"]["busy"]["cursor"]
    assert anchor == ts(3)

    {guest, [{@history, _}, {@history, _}]} = window(guest, [history(rows), history([])])
    assert guest.wakes == %{}

    edited = [srow(3, %{"user" => "U1"}), srow(2, %{"edited_ts" => ts(9)}), srow(1)]
    {guest, calls} = window(guest, [history(edited), history([])])

    assert [%{"provider" => "slack", "mode" => "chat", "anchor" => ^anchor, "messages" => facts}] =
             wake_changes(calls)

    assert facts == Enum.map(edited, &facts/1)
    assert %{"ts" => _, "reply_count" => 0, "stale" => false, "has_files" => false} = hd(facts)
    refute Map.has_key?(hd(facts), "user")

    replied = [srow(3, %{"reply_count" => 2}), srow(2, %{"edited_ts" => ts(9)}), srow(1)]
    {guest, calls} = window(guest, [history(replied), history([])])
    assert [%{"messages" => [%{"reply_count" => 2} | _]}] = wake_changes(calls)

    broadcast =
      srow(4, %{"thread_ts" => ts(3), "subtype" => "thread_broadcast", "has_files" => true})

    {guest, calls} = window(guest, [history([broadcast | replied]), history([srow(1)])])

    assert [
             %{"source_ref" => "C1", "anchor" => anchor_4, "messages" => [new | _]},
             %{"source_ref" => "C2", "messages" => [%{"ts" => ts_1}]}
           ] = wake_changes(calls)

    assert anchor_4 == ts(4) and ts_1 == ts(1)
    assert new == facts(broadcast)
    assert map_size(guest.wakes) == 3
    stop_guest(guest)
  end

  test "Slack channel history follows cursors to its anchor, caps evidence and gaps after three pages",
       %{slack: elf} do
    guest = start_guest(elf, [slack_chat("busy", "C1")])
    {guest, _calls} = window(guest, [history([srow(1)])])

    {guest, calls} =
      window(guest, [
        history([srow(5)], "c1"),
        history([srow(4)], "c2"),
        history([srow(3), srow(1)])
      ])

    assert [{@history, first}, {@history, second}, {@history, third} | _] = calls
    refute Map.has_key?(first, "cursor")
    assert second == Map.put(first, "cursor", "c1")
    assert third == Map.put(first, "cursor", "c2")
    assert [%{"anchor" => anchor, "messages" => facts} = change] = wake_changes(calls)
    refute Map.has_key?(change, "gap")
    assert {anchor, Enum.map(facts, & &1["ts"])} == {ts(5), [ts(5), ts(4), ts(3)]}

    newer = Enum.map(75..46//-1, &srow/1)
    middle = Enum.map(45..16//-1, &srow/1)
    {guest, calls} = window(guest, [history(newer, "e1"), history(middle, "e2")])

    assert [%{"gap" => true, "previous_anchor" => old, "anchor" => anchor, "messages" => facts}] =
             wake_changes(calls)

    assert {old, anchor, length(facts)} == {ts(5), ts(75), 40}
    assert guest.state["watermarks"]["busy"]["cursor"]["anchor"] == ts(75)

    {guest, calls} =
      window(guest, [
        history([srow(80)], "d1"),
        history([srow(79)], "d2"),
        history([srow(78)], "d3")
      ])

    assert [%{"gap" => true, "previous_anchor" => ^anchor, "messages" => [_, _, _]}] =
             wake_changes(calls)

    assert Enum.count(calls, &match?({@history, _}, &1)) == 3
    assert guest.state["watermarks"]["busy"]["cursor"]["anchor"] == ts(80)
    stop_guest(guest)
  end

  test "a Slack thread reads replies oldest first and keeps its tail across edits, roots and empty pages",
       %{slack: elf} do
    guest = start_guest(elf, [slack_thread("thread", "C1", ts(1))])

    base = %{
      "connect_id" => "slack-demo",
      "channel" => "C1",
      "ts" => ts(1),
      "compact" => true,
      "limit" => 30
    }

    root = srow(1, %{"thread_ts" => ts(1), "reply_count" => 0})

    {guest, [{@replies, args}, {"loop.state.put", _}]} = window(guest, [replies([root])])
    assert args == base
    assert guest.state["watermarks"]["thread"]["cursor"]["anchor"] == ts(1)

    from_root = Map.merge(base, %{"oldest" => ts(1), "inclusive" => true})
    edited_root = Map.put(root, "edited_ts", ts(500))
    {guest, calls} = window(guest, [replies([edited_root])])
    assert [{@replies, ^from_root} | _] = calls
    assert [%{"anchor" => anchor, "messages" => [facts]}] = wake_changes(calls)
    assert {anchor, facts} == {ts(1), facts(edited_root)}

    {guest, [{@replies, _}]} = window(guest, [replies([edited_root])])

    {guest, calls} = window(guest, [replies([edited_root, srow(2)])])
    assert [%{"anchor" => anchor, "messages" => [%{"ts" => reply}]}] = wake_changes(calls)
    assert {anchor, reply} == {ts(2), ts(2)}

    from_reply =
      Map.merge(base, %{"oldest" => ts(2), "inclusive" => true, "root_already_preloaded" => true})

    {guest, [{@replies, ^from_reply}]} = window(guest, [replies([edited_root, srow(2)])])
    assert guest.state["watermarks"]["thread"]["cursor"]["anchor"] == ts(2)

    {guest, calls} = window(guest, [replies([srow(2, %{"edited_ts" => ts(600)})])])
    assert [%{"messages" => [%{"ts" => reply, "edited_ts" => edit}]}] = wake_changes(calls)
    assert {reply, edit} == {ts(2), ts(600)}

    {guest, calls} = window(guest, [replies([])])
    assert [%{"gap" => true, "previous_anchor" => anchor, "messages" => []}] = wake_changes(calls)
    assert anchor == ts(2)
    {guest, [{@replies, ^from_reply}]} = window(guest, [replies([])])
    assert guest.state["watermarks"]["thread"]["cursor"]["anchor"] == ts(2)
    assert map_size(guest.wakes) == 4

    tail = srow(2, %{"edited_ts" => ts(600)})

    {guest, calls} =
      window(guest, [
        replies([tail | Enum.map(3..31, &srow/1)], "n1"),
        replies(Enum.map(32..61, &srow/1), "n2"),
        replies(Enum.map(62..91, &srow/1), "n3")
      ])

    assert [{@replies, ^from_reply}, {@replies, second}, {@replies, third} | _] = calls
    assert second == Map.put(from_reply, "cursor", "n1")
    assert third == Map.put(from_reply, "cursor", "n2")
    assert [%{"gap" => true, "anchor" => tail_ts, "messages" => facts}] = wake_changes(calls)
    assert {tail_ts, length(facts), hd(facts)["ts"]} == {ts(91), 40, ts(3)}

    {guest, calls} = window(guest, [replies(Enum.map(91..95, &srow/1))])
    assert [{@replies, %{"oldest" => from}} | _] = calls
    assert from == ts(91)
    assert [change] = wake_changes(calls)
    refute Map.has_key?(change, "gap")
    assert Enum.map(change["messages"], & &1["ts"]) == Enum.map(92..95, &ts/1)

    guest =
      Enum.reduce(1..2, guest, fn _, guest ->
        {guest, [{@replies, _}]} = window(guest, [replies([srow(95)])])
        guest
      end)

    assert map_size(guest.wakes) == 6
    stop_guest(guest)
  end

  test "a Slack incomplete range wakes once and the same range stays quiet", %{slack: elf} do
    sources = [
      slack_chat("chat", "C1"),
      slack_thread("thread", "C2", ts(1)),
      slack_thread("later", "C3", ts(1))
    ]

    guest = start_guest(elf, sources)
    unsynced = %{"incomplete" => %{"reason" => "not_synced", "older_than" => ts(1)}}

    {guest, calls} =
      window(guest, [
        history([srow(5)], nil, unsynced),
        replies([srow(1)], nil, unsynced),
        replies([srow(1)], "p2"),
        replies([srow(2)], nil, unsynced)
      ])

    assert [
             %{"source_ref" => "C1", "gap" => true, "anchor" => a},
             %{"source_ref" => "C2", "gap" => true},
             %{"source_ref" => "C3", "gap" => true, "anchor" => later}
           ] = wake_changes(calls)

    assert {a, later} == {ts(5), ts(2)}

    quiet = [
      history([srow(5)], nil, unsynced),
      replies([srow(1)], nil, unsynced),
      replies([srow(2)], nil, unsynced)
    ]

    {guest, [{@history, _}, {@replies, _}, {@replies, _}]} = window(guest, quiet)
    {guest, [{@history, _}, {@replies, _}, {@replies, _}]} = window(guest, quiet)
    assert map_size(guest.wakes) == 1

    {guest, calls} =
      window(guest, [
        history([srow(6), srow(5)], nil, unsynced),
        replies([srow(1), srow(3)], nil, unsynced),
        replies([srow(2)])
      ])

    assert [%{"source_ref" => "C1"} = chat, %{"source_ref" => "C2"} = thread] =
             wake_changes(calls)

    refute Map.has_key?(chat, "gap") or Map.has_key?(thread, "gap")
    refute Map.has_key?(guest.state["watermarks"]["later"]["cursor"], "incomplete")

    {guest, _calls} =
      window(guest, [history([srow(6), srow(5)]), replies([srow(3)]), replies([srow(2)])])

    assert map_size(guest.wakes) == 2

    {guest, calls} =
      window(guest, [
        history([srow(6), srow(5)], nil, unsynced),
        replies([srow(3)]),
        replies([srow(2)])
      ])

    assert [%{"source_ref" => "C1", "gap" => true}] = wake_changes(calls)
    stop_guest(guest)
  end

  test "Slack sources reject a bad shape, keep their place on failures and replay a lost acknowledgment",
       %{slack: elf} do
    for arguments <- [
          %{"channel" => "C1"},
          %{"connect_id" => "slack-demo"},
          %{"connect_id" => "slack-demo", "channel" => "C1", "cursor" => "c1"},
          %{"connect_id" => "slack-demo", "channel" => "C1", "limit" => 5},
          %{"connect_id" => "slack-demo", "channel" => "C1", "compact" => false}
        ] do
      assert_rejected(elf, [Map.put(slack_chat("chat", "C1"), "arguments", arguments)])
    end

    thread = slack_thread("thread", "C1", ts(1))
    assert_rejected(elf, [update_in(thread, ["arguments"], &Map.delete(&1, "ts"))])

    for key <- ~w(oldest before_ts root_already_preloaded inclusive latest) do
      assert_rejected(elf, [put_in(thread, ["arguments", key], ts(1))])
    end

    state = %{
      "watermarks" => %{
        "chat" => %{"cursor" => "bad"},
        "thread" => %{"cursor" => %{"anchor" => 7}}
      },
      "pending" => nil
    }

    guest = start_guest(elf, [slack_chat("chat", "C1"), thread], %{state: state})
    {guest, calls} = window(guest, [history([srow(2)]), replies([srow(1), srow(2)])])
    assert [{@history, _}, {@replies, args} | _] = calls
    refute Map.has_key?(args, "oldest")

    assert [
             %{"mode" => "chat", "gap" => true, "previous_anchor" => ""},
             %{"mode" => "thread", "gap" => true, "previous_anchor" => ""}
           ] = wake_changes(calls)

    {guest, [{@history, _}, {@replies, _}]} =
      window(guest, [history([srow(2)]), replies([srow(2)])])

    marks = guest.state["watermarks"]

    assert %{
             "chat" => %{"cursor" => %{"anchor" => a}},
             "thread" => %{"cursor" => %{"anchor" => b}}
           } = marks

    assert {a, b} == {ts(2), ts(2)}

    failed = [
      [history([srow(4)], "c1"), {@history, {:error, "timeout"}}, replies([srow(2)])],
      [
        history([srow(4)], "c1"),
        {@history, envelope(%{"truncated" => true})},
        replies([srow(2)])
      ],
      [history([srow(2)]), replies([srow(2)], "c1"), {@replies, {:error, "timeout"}}],
      [history([srow(2)]), replies([srow(2)], nil, %{"incomplete" => %{"reason" => "other"}})],
      [history([srow(2)]), replies([srow(2)], nil, %{"incomplete" => true})]
    ]

    guest =
      Enum.reduce(failed, guest, fn reads, guest ->
        {guest, _calls} = window(guest, reads)

        for {id, mark} <- marks,
            do: assert(guest.state["watermarks"][id]["cursor"] == mark["cursor"])

        guest
      end)

    assert [%{"status" => "unverified", "mode" => "thread"}] =
             for(
               {_key, %{"content" => content}} <- guest.wakes,
               change <- Jason.decode!(content)["changes"],
               change["status"] == "unverified",
               do: change
             )

    {guest, calls} =
      window(guest, [history([srow(9), srow(4)]), replies([srow(2)])], cut_at_wake: true)

    assert [{"agent.notify", wake}] = for({"agent.notify", _} = call <- calls, do: call)
    assert guest.state["pending"]["dedup_key"] == wake["dedup_key"]

    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, [slack_chat("chat", "C1"), thread], guest)

    {guest, [{"agent.notify", ^wake}, {"loop.state.put", _}, {@history, _}, {@replies, _}]} =
      window(guest, [history([srow(9), srow(4)]), replies([srow(2)])])

    assert guest.state["watermarks"]["chat"]["cursor"]["anchor"] == ts(9)
    assert guest.state["pending"] == nil
    stop_guest(guest)
  end

  test "a Slack incomplete range wakes again only when its older_than bound changes",
       %{slack: elf} do
    guest = start_guest(elf, [slack_chat("chat", "C1")])
    x = %{"incomplete" => %{"reason" => "not_synced", "older_than" => ts(100)}}
    y = %{"incomplete" => %{"reason" => "not_synced", "older_than" => ts(50)}}
    open = %{"incomplete" => %{"reason" => "not_synced"}}
    rows = [srow(2), srow(1)]

    {guest, calls} = window(guest, [history(rows, nil, x)])
    assert [%{"gap" => true}] = wake_changes(calls)
    {guest, [{@history, _}]} = window(guest, [history(rows, nil, x)])

    {guest, calls} = window(guest, [history(rows, nil, y)], cut_at_wake: true)
    assert [{"agent.notify", wake}] = for({"agent.notify", _} = call <- calls, do: call)
    assert %{"changes" => [%{"gap" => true}]} = Jason.decode!(wake["content"])
    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, [slack_chat("chat", "C1")], guest)

    {guest, [{"agent.notify", ^wake}, {"loop.state.put", _}, {@history, _}]} =
      window(guest, [history(rows, nil, y)])

    assert guest.state["watermarks"]["chat"]["cursor"]["incomplete"] == "not_synced:" <> ts(50)
    {guest, [{@history, _}]} = window(guest, [history(rows, nil, y)])
    {guest, calls} = window(guest, [history(rows, nil, open)])
    assert [%{"gap" => true}] = wake_changes(calls)

    {guest, calls} = window(guest, [history([srow(3)], "c1"), history(rows, nil, x)])
    assert [%{"gap" => true, "messages" => [%{"ts" => new}]}] = wake_changes(calls)
    assert new == ts(3)
    assert guest.state["watermarks"]["chat"]["cursor"]["incomplete"] == "not_synced:" <> ts(100)
    {guest, [{@history, _}]} = window(guest, [history([srow(3)], "c1")])

    {guest, calls} = window(guest, [history([srow(4)], "c1"), history([srow(3) | rows], nil, x)])
    assert [change] = wake_changes(calls)
    refute Map.has_key?(change, "gap")
    assert map_size(guest.wakes) == 5
    stop_guest(guest)
  end

  test "Slack gaps of different kinds never silence each other", %{slack: elf} do
    sources = [slack_thread("empty", "C1", ts(1)), slack_thread("lost", "C2", ts(1))]
    guest = start_guest(elf, sources)
    x = %{"incomplete" => %{"reason" => "not_synced", "older_than" => ts(100)}}
    {guest, calls} = window(guest, [replies([]), replies([srow(1)], nil, x)])
    assert [%{"source_ref" => "C2", "gap" => true}] = wake_changes(calls)

    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, sources, guest)
    {guest, calls} = window(guest, [replies([]), replies([])])
    assert [{@replies, empty_args}, {@replies, _} | _] = calls
    refute Map.has_key?(empty_args, "oldest")
    assert [%{"source_ref" => "C2", "gap" => true, "messages" => []}] = wake_changes(calls)

    {guest, [{@replies, _}, {@replies, _}]} = window(guest, [replies([]), replies([])])
    {guest, calls} = window(guest, [replies([srow(1)]), replies([], nil, x)])

    assert [%{"source_ref" => "C1"} = first, %{"source_ref" => "C2", "gap" => true}] =
             wake_changes(calls)

    refute Map.has_key?(first, "gap")

    {guest, calls} =
      window(guest, [replies([srow(1)]), replies([srow(1)], nil, %{"has_more" => true})])

    assert [%{"source_ref" => "C2", "gap" => true}] = wake_changes(calls)
    stop_guest(guest)

    chat = start_guest(elf, [slack_chat("chat", "C1")])
    {chat, calls} = window(chat, [history([], nil, %{"has_more" => true})])
    assert [%{"gap" => true, "messages" => []}] = wake_changes(calls)
    {chat, _calls} = window(chat, [history([])])
    {chat, calls} = window(chat, [history([srow(5)], nil, %{"has_more" => true})])
    assert [%{"gap" => true, "messages" => [%{"ts" => new}]}] = wake_changes(calls)
    assert new == ts(5)
    stop_guest(chat)
  end

  test "a Slack cursor with a bad ts or hash rereads from the start as one gap", %{slack: elf} do
    cursors = [
      %{"anchor" => "bad", "hash" => "123"},
      %{"anchor" => ts(1)},
      %{"anchor" => ts(1), "hash" => String.duplicate("1", 21)},
      %{"anchor" => "", "hash" => 123}
    ]

    threads =
      for n <- 1..length(cursors), do: slack_thread("t#{n}", "C#{n}", ts(1))

    sources = threads ++ [slack_chat("chat", "C0")]

    marks =
      cursors
      |> Enum.with_index(1)
      |> Map.new(fn {cursor, n} -> {"t#{n}", %{"cursor" => cursor}} end)
      |> Map.put("chat", %{"cursor" => %{"anchor" => "bad", "hash" => "123"}})

    guest = start_guest(elf, sources, %{state: %{"watermarks" => marks, "pending" => nil}})
    thread = [srow(1), srow(2)]
    reads = List.duplicate(replies(thread), length(threads)) ++ [history([srow(2)])]
    {guest, calls} = window(guest, reads)
    requests = for {name, args} <- calls, name in [@replies, @history], do: args
    assert length(requests) == length(sources)
    refute Enum.any?(requests, &Map.has_key?(&1, "oldest"))
    changes = wake_changes(calls)
    assert length(changes) == length(sources)
    assert Enum.all?(changes, &match?(%{"gap" => true, "previous_anchor" => ""}, &1))

    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, sources, guest)
    reads = List.duplicate(replies([srow(2)]), length(threads)) ++ [history([srow(2)])]
    {guest, calls} = window(guest, reads)
    assert length(calls) == length(sources)

    assert Enum.all?(Enum.take(calls, length(threads)), fn {@replies, args} ->
             args["oldest"] == ts(2)
           end)

    assert map_size(guest.wakes) == 1
    stop_guest(guest)
  end

  test "16 Slack threads over the wake budget send one summary and reload at the new tails",
       %{slack: elf} do
    sources =
      for n <- 1..16,
          do:
            slack_thread("t#{n}", "C#{n}", ts(1),
              action: "Check.",
              next_action: "Post changes.",
              target: "demo"
            )

    guest = start_guest(elf, sources)
    {guest, _calls} = window(guest, List.duplicate(replies([srow(1)]), 16))
    burst = replies(Enum.map(1..30, &srow(&1, %{"edited_ts" => ts(900)})))
    {guest, calls} = window(guest, List.duplicate(burst, 16))

    assert %{"gap" => true, "instructions" => [_], "window" => _} = body = only_wake(calls)
    refute Map.has_key?(body, "changes")

    assert Enum.all?(guest.state["watermarks"], fn {_id, mark} ->
             mark["cursor"]["anchor"] == ts(30)
           end)

    :ok = Host.object_unload(guest.id)
    guest = start_guest(elf, sources, guest)

    {guest, calls} =
      window(guest, List.duplicate(replies([srow(30, %{"edited_ts" => ts(900)})]), 16))

    assert Enum.all?(
             calls,
             &match?({@replies, %{"oldest" => _, "root_already_preloaded" => true}}, &1)
           )

    assert map_size(guest.wakes) == 1
    stop_guest(guest)
  end

  defp capability_fixture do
    fake = SalixStore.S3.Fake
    if SystemsRuntime.Proc.whereis(fake), do: fake.reset(), else: start_supervised!(fake)
    SalixAgent.TestSupport.configure_control_fixtures!()
    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, fake)

    on_exit(fn ->
      if is_nil(previous_store),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_store)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{"role" => "router"})

    agent_id = agent["agent_id"]

    assert {:ok, _} =
             CasRecord.update(Keys.ctl_group(group), &Map.put(&1, "router_agent_id", agent_id))

    context = %{
      agent_id: agent_id,
      session_id: agent["router_session_id"] || Ids.new_session_id(),
      tenant_id: tenant,
      group_id: group,
      role: "router"
    }

    server =
      start_supervised!(
        {Bandit,
         plug: SourceAPI, port: 0, startup_log: false, thousand_island_options: [num_acceptors: 2]}
      )

    assert {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    base = "http://127.0.0.1:#{port}"

    for {app, key, value} <- [
          {:salix_agent, :im_provider_mod, Provider},
          {:salix_agent, :http_request_allow_private_hosts, true},
          {:salix_im, :feishu_api_base_url, base <> "/open-apis"},
          {:salix_im, :lark_api_base_url, base <> "/open-apis"}
        ] do
      previous = SystemsRuntime.get_env(app, key)
      SystemsRuntime.put_env(app, key, value)

      on_exit(fn ->
        if is_nil(previous),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, previous)
      end)
    end

    SystemsRuntime.PersistentTerm.put({SourceAPI, :revision}, "1700000060000")
    on_exit(fn -> SystemsRuntime.PersistentTerm.erase({SourceAPI, :revision}) end)

    [feishu, lark] =
      for provider <- ["feishu", "lark"] do
        ProviderFixture.seed_connect(group, "demo-#{provider}", provider, %{
          "tenant_id" => tenant,
          "status" => "connected",
          "app_id" => "cli_#{provider}_#{tenant}",
          "app_name" => "Demo",
          "app_secret" => "demo-secret",
          "verification_token" => "demo-verification",
          "bot_open_id" => "ou_bot"
        })
      end

    assert {:ok, %{"conversation_id" => chat}} =
             ConversationInput.create_group_conversation(group, %{
               "kind" => "user_chat",
               "title" => "Periodic fixture",
               "participants" => [
                 %{"actor_type" => "agent", "agent_id" => agent_id, "role_label" => "router"}
               ]
             })

    sources = [
      source("audit-log", "conversation", chat, arguments: %{"conversation_id" => chat}),
      source("feishu-thread", "thread", "omt_feishu",
        provider: "feishu",
        arguments: %{"connect_id" => feishu["connect_id"], "thread_id" => "omt_feishu"}
      ),
      source("lark-thread", "thread", "omt_lark",
        provider: "lark",
        arguments: %{"connect_id" => lark["connect_id"], "thread_id" => "omt_lark"}
      ),
      source("release-feed", "http", base <> "/release",
        version_prefix: "Version:",
        arguments: %{"url" => base <> "/release"}
      )
    ]

    {context, sources, chat}
  end

  defp append!(context, chat, text) do
    assert {:ok, message} =
             ConversationServer.append_group_conversation_message(context.group_id, chat, %{
               "actor_type" => "agent",
               "agent_id" => context.agent_id,
               "content" => text
             })

    message
  end

  defp compile!(files, entry) do
    assert {:ok, %{elf: <<127, "ELF", _::binary>> = elf}} = Build.compile(files, entry)
    elf
  end

  defp start_guest(elf, sources, guest \\ %{}) do
    guest = if Map.has_key?(guest, :loop_id), do: guest, else: create_loop(guest)

    assert {:ok, %{"incarnation" => incarnation}} =
             Loops.begin_incarnation(guest.loop_id, "test-node", "reference-host")

    assert {:ok, state} = Loops.get_checkpoint(guest.loop_id)

    config = %{
      "sources" => sources,
      "state" => state,
      "loop_id" => guest.loop_id,
      "incarnation" => incarnation
    }

    assert byte_size(Jason.encode!(config)) <= 16_384
    owner = %{kind: :script, owner: self(), agent_id: "reference-test"}
    assert {:ok, id} = Host.object_load(owner, elf, config, @capabilities)
    assert :ok = Host.object_start(id)
    assert {rpc, "loop.next_run", args} = call(id)
    assert args == %{}

    ref = Map.merge(guest[:context] || %{}, %{loop_id: guest.loop_id, incarnation: incarnation})
    Map.merge(guest, %{id: id, rpc: rpc, ref: ref, due: next_due(ref, args), state: state})
  end

  defp create_loop(guest) do
    loop_id = "reference-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    context = guest[:context] || %{}
    agent_id = context[:agent_id] || "reference-test"

    assert {:ok, _record} =
             Store.create(%{
               "id" => loop_id,
               "tenant_id" => context[:tenant_id] || "reference-tenant",
               "group_id" => context[:group_id] || "reference-group",
               "agent_id" => agent_id,
               "session_id" => context[:session_id] || "reference-session",
               "elf_sha256" => "reference",
               "elf_path" => "/loops/reference.elf",
               "created_at" => now(),
               "started_at" => now(),
               "trigger" => Map.get(guest, :trigger, %{"every_minutes" => 15}),
               "checkpoint" => guest[:state]
             })

    on_exit(fn -> Store.delete_agent_owned(loop_id, agent_id) end)
    Map.merge(guest, %{loop_id: loop_id, wakes: %{}})
  end

  defp window(guest, reads, options \\ []) do
    SystemsClock.advance(guest.due - now())
    reply(guest.rpc, %{"next_run_at" => guest.due})
    cycle(guest, reads, guest.due, Keyword.get(options, :cut_at_wake, false), [])
  end

  defp next_due(ref, args) do
    assert {:ok, %{"next_run_at" => due}} = Capabilities.call(ref, "loop.next_run", args)
    due
  end

  defp cycle(guest, reads, due, cut_at_wake, calls) do
    {rpc, name, args} = call(guest.id)

    case {name, reads} do
      {"loop.next_run", []} ->
        assert args == %{"after_ms" => due}
        {%{guest | rpc: rpc, due: next_due(guest.ref, args)}, Enum.reverse(calls)}

      {"loop.state.put", _} ->
        state = Map.fetch!(args, "state")
        assert Enum.sort(Map.keys(state)) == ["pending", "watermarks"]
        assert byte_size(Jason.encode!(state)) <= 16_384

        assert {:ok, %{"status" => "stored"} = stored} =
                 Capabilities.call(guest.ref, name, args)

        reply(rpc, stored)
        cycle(%{guest | state: state}, reads, due, cut_at_wake, [{name, args} | calls])

      {"agent.notify", _}
      when is_map_key(guest, :notify_failures) and guest.notify_failures > 0 ->
        :ok = Host.host_reply(rpc, {:error, "temporary delivery error"})

        cycle(%{guest | notify_failures: guest.notify_failures - 1}, reads, due, cut_at_wake, [
          {name, args} | calls
        ])

      {"agent.notify", _} ->
        key = Map.fetch!(args, "dedup_key")
        assert guest.state["pending"]["dedup_key"] == key
        wakes = Map.put_new(guest.wakes, key, args)
        assert :ok = Loops.record_run(guest.loop_id, guest.ref.incarnation, key)
        calls = [{name, args} | calls]

        if cut_at_wake do
          {%{guest | wakes: wakes}, Enum.reverse(calls)}
        else
          reply(rpc, %{"status" => if(wakes == guest.wakes, do: "duplicate", else: "queued")})
          cycle(%{guest | wakes: wakes}, reads, due, cut_at_wake, calls)
        end

      {name, [{name, result} | rest]} ->
        result =
          if result == :capability do
            assert {:ok, _} = result = Capabilities.call(guest.ref, name, args)
            result
          else
            result
          end

        :ok = Host.host_reply(rpc, result)
        cycle(guest, rest, due, cut_at_wake, [{name, args} | calls])

      _ ->
        flunk("unexpected host call: #{inspect({name, args})}, remaining: #{inspect(reads)}")
    end
  end

  defp stop_guest(guest) do
    reply(guest.rpc, %{"ended" => true})

    SystemsRuntime.Proc.receive do
      {:script_terminal, id, status} when id == guest.id ->
        assert status["outcome"]["exit_code"] == 0
    end

    :ok = Host.object_unload(guest.id)
  end

  defp call(id) do
    SystemsRuntime.Proc.receive do
      {:script_host_call, ^id, rpc, name, args} -> {rpc, name, args}
      {:script_terminal, ^id, status} -> flunk("guest exited: #{inspect(status)}")
    end
  end

  defp reply(rpc, value), do: Host.host_reply(rpc, {:ok, value})
  defp now, do: SystemsClock.system_time(:millisecond)
  defp envelope(value), do: {:ok, %{"error" => false, "content" => Jason.encode!(value)}}

  defp source(id, mode, ref, extra \\ []) do
    Map.merge(
      %{
        "id" => id,
        "mode" => mode,
        "action" => "Check the source for changes.",
        "source_ref" => ref,
        "target" => "conversation-demo",
        "next_action" => "Read the located result and summarize it in conversation-demo."
      },
      Map.new(extra, fn {key, value} -> {Atom.to_string(key), value} end)
    )
  end

  defp http_source do
    source("release-feed", "http", "https://releases.example.com/status",
      version_prefix: "Version: ",
      arguments: %{"url" => "https://releases.example.com/status"}
    )
  end

  defp http(version, tail \\ "notes") do
    {@http, envelope(%{"ok" => true, "body_text" => "Version: #{version}\n#{tail}"})}
  end

  defp http_prefix(version, tail) do
    html = "<html><head><title>Release</title></head>Version:  #{version}\n"
    body = String.pad_trailing(html <> tail, 71_695, "x")

    {@http,
     envelope(%{
       "status" => 200,
       "ok" => true,
       "truncated" => true,
       "body_text" => binary_part(body, 0, 4096)
     })}
  end

  defp page(seq, has_newer \\ false) do
    {@conversation,
     envelope(%{
       "messages" => [%{"seq" => seq}],
       "bounds" => %{"head_seq" => 1, "tail_seq" => seq},
       "covered" => %{"first_seq" => seq, "last_seq" => seq},
       "has_newer" => has_newer
     })}
  end

  defp command(code, output), do: {@command, envelope(%{"exit_code" => code, "stdout" => output})}

  defp thread(provider, id),
    do: source(id, "thread", id, provider: provider, arguments: %{"thread_id" => id})

  defp thread_args(id),
    do: %{
      "thread_id" => id,
      "compact" => true,
      "page_size" => 30,
      "sort_type" => "ByCreateTimeDesc"
    }

  defp row(id, version), do: %{"message_id" => id, "update_time" => version, "deleted" => false}

  defp messages(tool, rows, token \\ nil) do
    {tool,
     envelope(%{"messages" => rows, "has_more" => is_binary(token), "next_page_token" => token})}
  end

  defp slack_chat(id, channel),
    do:
      source(id, "chat", channel,
        provider: "slack",
        arguments: %{"connect_id" => "slack-demo", "channel" => channel}
      )

  defp slack_thread(id, channel, root, extra \\ []),
    do:
      source(
        id,
        "thread",
        channel,
        [
          provider: "slack",
          arguments: %{"connect_id" => "slack-demo", "channel" => channel, "ts" => root}
        ] ++ extra
      )

  defp ts(n), do: "1700000000." <> String.pad_leading("#{n}", 6, "0")
  defp srow(n, extra \\ %{}), do: Map.merge(%{"ts" => ts(n), "has_files" => false}, extra)

  defp facts(row),
    do:
      row
      |> Map.take(~w(ts edited_ts thread_ts subtype has_files reply_count))
      |> Map.merge(%{"reply_count" => row["reply_count"] || 0, "stale" => row["stale"] == true})

  defp history(rows, cursor \\ nil, extra \\ %{}), do: slack_page(@history, rows, cursor, extra)
  defp replies(rows, cursor \\ nil, extra \\ %{}), do: slack_page(@replies, rows, cursor, extra)

  defp slack_page(tool, rows, cursor, extra) do
    page = %{"messages" => rows, "has_more" => is_binary(cursor)}
    page = if cursor, do: Map.put(page, "next_cursor", cursor), else: page
    {tool, envelope(Map.merge(page, extra))}
  end

  defp assert_rejected(elf, sources) do
    config = %{"sources" => sources, "state" => %{}, "loop_id" => "rejected", "incarnation" => 1}
    owner = %{kind: :script, owner: self(), agent_id: "reference-test"}
    assert {:ok, id} = Host.object_load(owner, elf, config, @capabilities)
    assert :ok = Host.object_start(id)

    SystemsRuntime.Proc.receive do
      {:script_terminal, ^id, status} -> assert status["outcome"]["exit_code"] == 1
      {:script_host_call, ^id, _rpc, name, _args} -> flunk("accepted: #{name}")
    end

    :ok = Host.object_unload(id)
  end

  defp wake_changes(calls), do: only_wake(calls)["changes"]

  defp only_wake(calls) do
    assert [wake] = for({"agent.notify", wake} <- calls, do: wake)
    Jason.decode!(wake["content"])
  end
end
