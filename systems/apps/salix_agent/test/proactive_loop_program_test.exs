defmodule SalixAgent.ProactiveLoopProgramTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  alias SalixAgent.{Loops.Host, SpinfoamFixture}

  @source Path.expand(
            "../../../../resources/salix-system-files/skills/proactive/scripts/watch.c",
            __DIR__
          )
  @moduletag :spinfoam
  @moduletag skip:
               if(SpinfoamFixture.available?(), do: false, else: "spinfoam binary unavailable")

  setup_all do
    case Host.start_link(reconciler: nil) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    %{elf: SpinfoamFixture.compile!(File.read!(@source))}
  end

  test "one compiled program reads exact mail, PR and internal Task without provider-specific tools",
       %{elf: elf} do
    for {tool, arguments, value} <- [
          {"composio.execute", %{"tool_slug" => "mail-read", "arguments" => %{}},
           %{"successful" => true, "data" => %{"body" => "deadline"}}},
          {"composio.execute", %{"tool_slug" => "pr-read", "arguments" => %{}},
           %{"successful" => true, "data" => %{"merged" => true}}},
          {"im_api.internal.read_conversation", %{}, %{"status" => "ready_for_review"}}
        ] do
      calls = run(elf, tool, arguments, value, "notify")
      {_name, read} = hd(calls)
      assert get_in(read, ["arguments", "id"]) == "exact-source" or read["id"] == "exact-source"
      assert {"decide", decision} = Enum.find(calls, &(elem(&1, 0) == "decide"))
      assert decision["state"]["source"] == value
      assert decision["state"]["context"] == %{"messages" => ["Owner wants an update"]}
      assert {"agent.notify", notification} = Enum.find(calls, &(elem(&1, 0) == "agent.notify"))
      assert notification["dedup_key"] == "event-1"
      evidence = Jason.decode!(notification["content"])
      assert evidence["source_ref"] == "source://exact"
      assert evidence["event_id"] == "event-1"
      refute Map.has_key?(evidence, "request_id")

      assert List.last(calls) ==
               {"loop.ack",
                %{
                  "event_id" => "event-1",
                  "topic" => "source",
                  "payload" => %{"id" => "exact-source"}
                }}
    end
  end

  test "complete confident quiet checkpoints and acknowledges without notification", %{elf: elf} do
    calls = run(elf, "composio.execute", %{}, %{"successful" => true, "data" => %{}}, "quiet")
    refute Enum.any?(calls, &(elem(&1, 0) == "agent.notify"))
    assert Enum.any?(calls, &(elem(&1, 0) == "loop.ack"))
  end

  test "decision failure wakes Router and an unsuccessful wake never ACKs", %{elf: elf} do
    calls = run(elf, "composio.execute", %{}, %{"successful" => true}, "error", "failed")
    assert Enum.count(calls, &(elem(&1, 0) == "agent.notify")) == 2
    refute Enum.any?(calls, &(elem(&1, 0) == "loop.ack"))
  end

  test "failed checkpoint cannot discard an accepted event", %{elf: elf} do
    calls =
      run(elf, "composio.execute", %{}, %{"successful" => true}, "notify", "queued",
        save: "failed"
      )

    assert Enum.any?(calls, &(elem(&1, 0) == "agent.notify"))
    refute Enum.any?(calls, &(elem(&1, 0) == "loop.ack"))
  end

  test "poll resumes its saved identity and observation across guest replacement", %{elf: elf} do
    staged_calls =
      run(elf, "composio.execute", %{}, %{"new" => true}, "notify", "queued",
        poll: %{"poll_sequence" => 6, "observation" => %{"old" => true}},
        notify_sequence: [{:error, "capability deadline exceeded"}],
        stop_on: fn calls, _name, _args, _reply ->
          Enum.count(calls, &(elem(&1, 0) == "agent.notify")) == 1
        end
      )

    {"loop.state.put", %{"state" => checkpoint}} =
      Enum.find(staged_calls, &(elem(&1, 0) == "loop.state.put"))

    assert checkpoint["pending_poll"]["event_id"] == "poll:7"
    assert is_binary(checkpoint["pending_poll"]["obs_hash"])

    calls =
      run(elf, "composio.execute", %{}, %{"new" => true}, "notify", "duplicate", poll: checkpoint)

    {"agent.notify", notification} = Enum.find(calls, &(elem(&1, 0) == "agent.notify"))
    assert notification["dedup_key"] == "poll:7"
    {"decide", decision} = Enum.find(calls, &(elem(&1, 0) == "decide"))
    assert decision["state"]["previous"] == %{"old" => true}

    assert List.last(calls) ==
             {"loop.state.put",
              %{
                "state" => %{
                  "poll_sequence" => 7,
                  "pending_poll" => nil,
                  "observation" => %{"new" => true}
                }
              }}

    refute Enum.any?(calls, &(elem(&1, 0) == "loop.ack"))
  end

  test "upgraded watch with legacy hashless pending_poll allocates a fresh poll id instead of colliding on duplicate",
       %{elf: elf} do
    legacy_checkpoint = %{
      "poll_sequence" => 7,
      "pending_poll" => %{"event_id" => "poll:7", "topic" => "poll", "payload" => %{}},
      "observation" => %{"v" => "old"}
    }

    calls =
      run(elf, "composio.execute", %{}, %{"v" => "B"}, "notify", "queued",
        poll: legacy_checkpoint,
        notify_fn: fn args ->
          if args["dedup_key"] == "poll:7",
            do: {:ok, %{"status" => "duplicate"}},
            else: {:ok, %{"status" => "queued"}}
        end
      )

    [{"agent.notify", notification}] = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))
    assert notification["dedup_key"] == "poll:8"
    assert Jason.decode!(notification["content"])["source"] == %{"v" => "B"}

    {"loop.state.put", %{"state" => final_state}} = List.last(calls)
    assert final_state["poll_sequence"] == 8
    assert is_nil(final_state["pending_poll"])
    assert final_state["observation"] == %{"v" => "B"}
  end

  test "polls that keep failing to read the source share one handoff key", %{elf: elf} do
    pending = %{"event_id" => "poll:7", "topic" => "poll", "payload" => %{}}
    failed = %{"error" => "unavailable"}

    first =
      run(elf, "composio.execute", %{}, failed, "notify", "queued", poll: %{"poll_sequence" => 6})

    {"agent.notify", notification} = Enum.find(first, &(elem(&1, 0) == "agent.notify"))
    assert notification["dedup_key"] == "poll:7"
    refute Enum.any?(first, &(elem(&1, 0) == "decide"))
    {"loop.state.put", %{"state" => state}} = List.last(first)
    assert state["source_error_since"] == "poll:7"

    later =
      run(elf, "composio.execute", %{}, failed, "notify", "duplicate",
        poll: %{
          "poll_sequence" => 8,
          "source_error_since" => "poll:7"
        }
      )

    {"agent.notify", notification} = Enum.find(later, &(elem(&1, 0) == "agent.notify"))
    assert notification["dedup_key"] == "poll:7"

    recovered =
      run(elf, "composio.execute", %{}, %{"new" => true}, "quiet", "queued",
        poll: %{
          "poll_sequence" => 10,
          "pending_poll" => %{pending | "event_id" => "poll:10"},
          "source_error_since" => "poll:7"
        }
      )

    {"loop.state.put", %{"state" => state}} = List.last(recovered)
    assert is_nil(state["source_error_since"])
    assert state["observation"] == %{"new" => true}
  end

  test "a poll that reads the settled observation again settles without Decide", %{elf: elf} do
    pending = %{"event_id" => "poll:7", "topic" => "poll", "payload" => %{}}

    calls =
      run(elf, "composio.execute", %{}, %{"state" => "open"}, "notify", "queued",
        poll: %{
          "poll_sequence" => 7,
          "pending_poll" => pending,
          "observation" => %{"state" => "open"}
        }
      )

    refute Enum.any?(calls, &(elem(&1, 0) in ["decide", "agent.notify"]))
    {"loop.state.put", %{"state" => state}} = List.last(calls)
    assert is_nil(state["pending_poll"])
  end

  test "quiet and unchanged polls advance poll_sequence without pending_poll pre-existing", %{
    elf: elf
  } do
    first = run(elf, "composio.execute", %{}, %{"state" => "open"}, "quiet", "queued", poll: %{})
    assert Enum.any?(first, &(elem(&1, 0) == "decide"))
    refute Enum.any?(first, &(elem(&1, 0) == "agent.notify"))
    {"loop.state.put", %{"state" => settled_1}} = List.last(first)
    assert settled_1["poll_sequence"] == 1
    assert is_nil(settled_1["pending_poll"])
    assert settled_1["observation"] == %{"state" => "open"}

    second =
      run(elf, "composio.execute", %{}, %{"state" => "open"}, "quiet", "queued", poll: settled_1)

    refute Enum.any?(second, &(elem(&1, 0) in ["decide", "agent.notify"]))
    {"loop.state.put", %{"state" => settled_2}} = List.last(second)
    assert settled_2["poll_sequence"] == 2
    assert is_nil(settled_2["pending_poll"])
    assert settled_2["observation"] == %{"state" => "open"}
  end

  test "polling watch recovers from transient notify failure and preserves exact dedup_key", %{
    elf: elf
  } do
    checkpoint = %{
      "poll_sequence" => 6,
      "observation" => %{"old" => true}
    }

    calls =
      run(elf, "composio.execute", %{}, %{"new" => true}, "notify", "queued",
        poll: checkpoint,
        notify_sequence: [{:error, "rate_limited"}, {:ok, %{"status" => "queued"}}]
      )

    notifies = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))
    assert length(notifies) == 2
    assert Enum.all?(notifies, fn {_, args} -> args["dedup_key"] == "poll:7" end)

    assert List.last(calls) ==
             {"loop.state.put",
              %{
                "state" => %{
                  "poll_sequence" => 7,
                  "pending_poll" => nil,
                  "observation" => %{"new" => true}
                }
              }}
  end

  test "polling watch replays failed checkpoint commit without re-reading or re-notifying new source under old dedup_key",
       %{elf: elf} do
    checkpoint = %{
      "poll_sequence" => 6,
      "observation" => %{"v" => "old"}
    }

    calls =
      run(elf, "composio.execute", %{}, %{"v" => "A"}, "notify", "queued",
        poll: checkpoint,
        source_sequence: [%{"v" => "A"}, %{"v" => "B"}],
        save_sequence: [
          {:ok, %{"status" => "stored"}},
          {:error, "checkpoint unavailable: :unavailable"},
          {:ok, %{"status" => "stored"}}
        ]
      )

    # Source was read once (A) and notified once under poll:7; retry only replayed save(A).
    source_reads = Enum.filter(calls, &(elem(&1, 0) == "composio.execute"))
    assert length(source_reads) == 1

    notifies = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))
    assert length(notifies) == 1
    [{"agent.notify", notification}] = notifies
    assert notification["dedup_key"] == "poll:7"
    assert Jason.decode!(notification["content"])["source"] == %{"v" => "A"}

    saves = Enum.filter(calls, &(elem(&1, 0) == "loop.state.put"))
    assert length(saves) == 3
    {"loop.state.put", %{"state" => final_state}} = List.last(saves)
    assert is_nil(final_state["pending_poll"])
    assert final_state["observation"] == %{"v" => "A"}
  end

  test "poll recovery across timeout or restart binds dedup_key to observation hash and gives newer content a fresh poll id",
       %{elf: elf} do
    initial = %{
      "poll_sequence" => 6,
      "observation" => %{"v" => "old"}
    }

    # First run stages obs_hash(A) on poll:7 and fails notify (timeout/crash before commit).
    staged_calls =
      run(elf, "composio.execute", %{}, %{"v" => "A"}, "notify", "queued",
        poll: initial,
        notify_sequence: [
          {:error, "capability deadline exceeded"},
          {:error, "capability deadline exceeded"}
        ],
        stop_on: fn calls, _name, _args, _reply ->
          Enum.count(calls, &(elem(&1, 0) == "agent.notify")) == 2
        end
      )

    {"loop.state.put", %{"state" => staged_checkpoint}} =
      Enum.find(staged_calls, &(elem(&1, 0) == "loop.state.put"))

    assert staged_checkpoint["pending_poll"]["event_id"] == "poll:7"
    assert is_binary(staged_checkpoint["pending_poll"]["obs_hash"])

    # Restart with unchanged source A: reuses poll:7 with no extra staging write, settles duplicate as A.
    same_calls =
      run(elf, "composio.execute", %{}, %{"v" => "A"}, "notify", "duplicate",
        poll: staged_checkpoint
      )

    [{"agent.notify", same_notify}] = Enum.filter(same_calls, &(elem(&1, 0) == "agent.notify"))
    assert same_notify["dedup_key"] == "poll:7"
    assert Enum.count(same_calls, &(elem(&1, 0) == "loop.state.put")) == 1
    {"loop.state.put", %{"state" => same_final}} = List.last(same_calls)
    assert is_nil(same_final["pending_poll"])
    assert same_final["observation"] == %{"v" => "A"}

    # Restart with newer source B: hash mismatch allocates fresh poll:8 instead of colliding with poll:7.
    newer_calls =
      run(elf, "composio.execute", %{}, %{"v" => "B"}, "notify", "queued",
        poll: staged_checkpoint,
        notify_fn: fn args ->
          if args["dedup_key"] == "poll:7",
            do: {:ok, %{"status" => "duplicate"}},
            else: {:ok, %{"status" => "queued"}}
        end
      )

    [{"agent.notify", newer_notify}] = Enum.filter(newer_calls, &(elem(&1, 0) == "agent.notify"))
    assert newer_notify["dedup_key"] == "poll:8"
    assert Jason.decode!(newer_notify["content"])["source"] == %{"v" => "B"}

    {"loop.state.put", %{"state" => newer_final}} = List.last(newer_calls)
    assert newer_final["poll_sequence"] == 8
    assert is_nil(newer_final["pending_poll"])
    assert newer_final["observation"] == %{"v" => "B"}
  end

  test "oversized primary plus related source (>16 KiB combined) skips Decide, notifies with locators, saves compact digest, and stays quiet when unchanged",
       %{elf: elf} do
    primary_9k = %{"thread_id" => "thr-1", "body" => String.duplicate("a", 9_200)}
    related_9k = %{"item_id" => "rec-1", "summary" => String.duplicate("b", 9_200)}
    related_9k_changed = %{"item_id" => "rec-1", "summary" => String.duplicate("b", 9_199) <> "c"}

    related_spec = %{
      "tool" => "recommendation.read",
      "arguments" => %{"id" => "rec-1"}
    }

    # 1. First poll with 9 KiB primary + 9 KiB related (>16 KiB combined): even if Decide would say quiet/9500,
    # omitted evidence skips Decide and hands off once to Router with locators & omission marker.
    first_calls =
      run(elf, "composio.execute", %{"tool_slug" => "gmail-read"}, primary_9k, "quiet", "queued",
        poll: %{"poll_sequence" => 0},
        related: related_spec,
        related_result: related_9k
      )

    refute Enum.any?(first_calls, &(elem(&1, 0) == "decide"))
    [{"agent.notify", first_notify}] = Enum.filter(first_calls, &(elem(&1, 0) == "agent.notify"))
    assert first_notify["dedup_key"] == "poll:1"
    evidence = Jason.decode!(first_notify["content"])
    assert evidence["source_read"]["tool"] == "composio.execute"
    assert evidence["related_read"]["tool"] == "recommendation.read"
    assert evidence["source"] =~ "Evidence omitted for size"

    {"loop.state.put", %{"state" => settled}} = List.last(first_calls)
    assert is_nil(settled["pending_poll"])
    assert settled["observation"]["omitted"] == true
    assert is_binary(settled["observation"]["hash"])
    assert settled["observation"]["primary_bytes"] > 9_000
    assert settled["observation"]["related_bytes"] > 9_000
    assert byte_size(Jason.encode!(settled)) < 1_024

    # 2. Second poll with the exact same 9 KiB + 9 KiB settles quietly without Decide or agent.notify.
    same_calls =
      run(elf, "composio.execute", %{"tool_slug" => "gmail-read"}, primary_9k, "quiet", "queued",
        poll:
          Map.put(settled, "pending_poll", %{
            "event_id" => "poll:2",
            "topic" => "poll",
            "payload" => %{}
          }),
        related: related_spec,
        related_result: related_9k
      )

    refute Enum.any?(same_calls, &(elem(&1, 0) in ["decide", "agent.notify"]))
    {"loop.state.put", %{"state" => quiet_settled}} = List.last(same_calls)
    assert is_nil(quiet_settled["pending_poll"])
    assert quiet_settled["observation"] == settled["observation"]

    # 3. Third poll with 1 byte changed in related still skips Decide (never lets quiet/9500 swallow unread change)
    # and notifies once under poll:2.
    changed_calls =
      run(elf, "composio.execute", %{"tool_slug" => "gmail-read"}, primary_9k, "quiet", "queued",
        poll: settled,
        related: related_spec,
        related_result: related_9k_changed
      )

    refute Enum.any?(changed_calls, &(elem(&1, 0) == "decide"))

    [{"agent.notify", changed_notify}] =
      Enum.filter(changed_calls, &(elem(&1, 0) == "agent.notify"))

    assert changed_notify["dedup_key"] == "poll:2"
    {"loop.state.put", %{"state" => changed_settled}} = List.last(changed_calls)
    assert changed_settled["observation"]["hash"] != settled["observation"]["hash"]
  end

  test "upgraded watch with oversized legacy observation compacts it before staging pending_poll so checkpoint stays bounded",
       %{elf: elf} do
    legacy_checkpoint = %{
      "poll_sequence" => 7,
      "pending_poll" => nil,
      "observation" => %{"body" => String.duplicate("x", 15_500)}
    }

    assert byte_size(Jason.encode!(legacy_checkpoint)) > 15_000
    assert byte_size(Jason.encode!(legacy_checkpoint)) < 16_384

    calls =
      run(elf, "composio.execute", %{}, %{"v" => "fresh"}, "notify", "queued",
        poll: legacy_checkpoint
      )

    saves = Enum.filter(calls, &(elem(&1, 0) == "loop.state.put"))
    assert length(saves) == 2

    [{"loop.state.put", %{"state" => staged}}, {"loop.state.put", %{"state" => final_state}}] =
      saves

    assert staged["observation"]["omitted"] == true
    assert staged["observation"]["bytes"] > 15_500
    assert byte_size(Jason.encode!(staged)) < 1_024
    assert byte_size(Jason.encode!(final_state)) <= 16_384

    [{"agent.notify", notification}] = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))
    assert notification["dedup_key"] == "poll:8"
    assert final_state["poll_sequence"] == 8
    assert is_nil(final_state["pending_poll"])
    assert final_state["observation"] == %{"v" => "fresh"}
  end

  test "event-driven ack first failure retries only loop.ack without re-notifying or re-saving",
       %{elf: elf} do
    calls =
      run(elf, "composio.execute", %{}, %{"successful" => true}, "notify", "queued",
        ack_sequence: [
          {:error, "ack unavailable: :unavailable"},
          {:ok, %{"status" => "acked"}}
        ]
      )

    assert Enum.count(calls, &(elem(&1, 0) == "agent.notify")) == 1
    assert Enum.count(calls, &(elem(&1, 0) == "loop.state.put")) == 1
    assert Enum.count(calls, &(elem(&1, 0) == "loop.ack")) == 2
  end

  test "intervening event during save backoff flushes settled poll commit before processing event without re-notifying poll",
       %{elf: elf} do
    checkpoint = %{
      "poll_sequence" => 6,
      "observation" => %{"v" => "old"}
    }

    calls =
      run(elf, "composio.execute", %{}, %{"v" => "A"}, "notify", "queued",
        poll: checkpoint,
        source_sequence: [%{"v" => "A"}, %{"v" => "E"}],
        save_sequence: [
          {:ok, %{"status" => "stored"}},
          {:error, "checkpoint unavailable: :unavailable"},
          {:error, "checkpoint unavailable: :unavailable"},
          {:ok, %{"status" => "stored"}},
          {:ok, %{"status" => "stored"}}
        ],
        on_call: fn id, calls, name, _args ->
          if name == "loop.state.put" and
               Enum.count(calls, &(elem(&1, 0) == "loop.state.put")) == 3 do
            assert {:ok, _} =
                     Host.event_deliver(id, "event-during-save-backoff", "source", %{
                       "id" => "exact"
                     })
          end
        end,
        stop_on: fn _calls, name, _args, _reply -> name == "loop.ack" end
      )

    notifies = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))

    assert Enum.map(notifies, fn {_, args} -> args["dedup_key"] end) == [
             "poll:7",
             "event-during-save-backoff"
           ]

    saves = Enum.filter(calls, &(elem(&1, 0) == "loop.state.put"))
    {"loop.state.put", %{"state" => flushed_poll}} = Enum.at(saves, 3)
    assert is_nil(flushed_poll["pending_poll"])
    assert flushed_poll["observation"] == %{"v" => "A"}

    assert List.last(calls) ==
             {"loop.ack",
              %{
                "event_id" => "event-during-save-backoff",
                "topic" => "source",
                "payload" => %{"id" => "exact"}
              }}
  end

  test "initial pending_poll staging save failure never notifies and backs off instead of exiting",
       %{elf: elf} do
    calls =
      run(elf, "composio.execute", %{}, %{"v" => "A"}, "notify", "queued",
        poll: %{"poll_sequence" => 0},
        save_sequence: [
          {:error, "checkpoint unavailable: :unavailable"},
          {:error, "checkpoint unavailable: :unavailable"},
          {:ok, %{"status" => "stored"}}
        ],
        on_call: fn id, calls, name, _args ->
          if name == "loop.state.put" and
               Enum.count(calls, &(elem(&1, 0) == "loop.state.put")) == 2 do
            assert {:ok, _} =
                     Host.event_deliver(id, "event-after-stage-fail", "source", %{"id" => "exact"})
          end
        end,
        stop_on: fn _calls, name, _args, _reply -> name == "loop.ack" end
      )

    notifies = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))
    assert Enum.map(notifies, fn {_, args} -> args["dedup_key"] end) == ["event-after-stage-fail"]

    assert List.last(calls) ==
             {"loop.ack",
              %{
                "event_id" => "event-after-stage-fail",
                "topic" => "source",
                "payload" => %{"id" => "exact"}
              }}
  end

  test "polling watch backs off instead of exiting when both fast notify attempts fail", %{
    elf: elf
  } do
    checkpoint = %{
      "poll_sequence" => 6,
      "observation" => %{"old" => true}
    }

    calls =
      run(elf, "composio.execute", %{}, %{"new" => true}, "notify", "queued",
        poll: checkpoint,
        notify_sequence: [
          {:error, "rate_limited"},
          {:error, "rate_limited"},
          {:ok, %{"status" => "queued"}}
        ],
        after_second_notify: fn id ->
          assert {:ok, _} =
                   Host.event_deliver(id, "event-after-backoff", "source", %{"id" => "exact"})
        end
      )

    notifies = Enum.filter(calls, &(elem(&1, 0) == "agent.notify"))

    assert Enum.map(notifies, fn {_, args} -> args["dedup_key"] end) == [
             "poll:7",
             "poll:7",
             "event-after-backoff"
           ]

    # Guest stayed alive in backoff (did not exit code 2), handled the event, and kept pending_poll intact.
    saves = Enum.filter(calls, &(elem(&1, 0) == "loop.state.put"))
    {"loop.state.put", %{"state" => saved}} = List.last(saves)
    assert saved["pending_poll"]["event_id"] == "poll:7"
    assert is_binary(saved["pending_poll"]["obs_hash"])

    assert List.last(calls) ==
             {"loop.ack",
              %{
                "event_id" => "event-after-backoff",
                "topic" => "source",
                "payload" => %{"id" => "exact"}
              }}
  end

  test "stopping a polling watch while backed off exits cleanly with code 0", %{elf: elf} do
    pending = %{"event_id" => "poll:7", "topic" => "poll", "payload" => %{}}

    config = %{
      "source" => %{"tool" => "composio.execute", "arguments" => %{}},
      "context" => %{
        "tool" => "im_api.internal.read_conversation",
        "arguments" => %{"limit" => 12}
      },
      "intent" => "Tell me when action is needed",
      "source_ref" => "source://exact",
      "state" => %{
        "poll_sequence" => 7,
        "pending_poll" => pending,
        "observation" => %{"old" => true}
      },
      "poll_interval_ms" => 300_000
    }

    capabilities =
      Enum.map(
        ~w(composio.execute im_api.internal.read_conversation decide agent.notify loop.state.put loop.ack),
        &%{"name" => &1, "arguments" => %{}}
      )

    {:ok, id} =
      Host.object_load(
        %{kind: :script, owner: SystemsRuntime.Proc.self(), agent_id: "test"},
        elf,
        config,
        capabilities
      )

    try do
      :ok = Host.object_start(id)

      terminal =
        collect_until_stop(id, 0, [
          {:error, "rate_limited"},
          {:error, "rate_limited"}
        ])

      assert terminal["state"] in ["stopped", "exited"]
      assert is_nil(get_in(terminal, ["outcome", "error"]))

      if terminal["state"] == "exited" do
        assert get_in(terminal, ["outcome", "exit_code"]) == 0
      end
    after
      Host.object_unload(id)
    end
  end

  defp collect_until_stop(id, notify_count, notify_replies) do
    SystemsRuntime.Proc.receive do
      {:script_host_call, ^id, rpc, "agent.notify", _args} ->
        [reply | rest] = notify_replies
        Host.host_reply(rpc, reply)
        next_count = notify_count + 1

        if next_count == 2 do
          assert {:ok, status} = Host.object_stop(id)
          status
        else
          collect_until_stop(id, next_count, rest)
        end

      {:script_host_call, ^id, rpc, name, args} ->
        {reply, _} =
          next_reply(name, args, "composio.execute", %{"new" => true}, "notify", "queued", [])

        Host.host_reply(rpc, reply)
        collect_until_stop(id, notify_count, notify_replies)

      {:script_terminal, ^id, status} ->
        status
    end
  end

  defp run(elf, tool, arguments, source, choice, wake \\ "queued", options \\ []) do
    config = %{
      "source" => %{
        "tool" => tool,
        "arguments" => arguments,
        "event_argument" => "id",
        "event_field" => "id"
      },
      "context" => %{
        "tool" => "im_api.internal.read_conversation",
        "arguments" => %{"limit" => 12}
      },
      "intent" => "Tell me when action is needed",
      "source_ref" => "source://exact"
    }

    config = if options[:related], do: Map.put(config, "related", options[:related]), else: config

    config =
      if checkpoint = options[:poll] do
        config
        |> Map.put("state", checkpoint)
        |> Map.put("poll_interval_ms", 300_000)
        |> Map.put("source", %{"tool" => tool, "arguments" => arguments})
      else
        config
      end

    capabilities =
      Enum.map(
        Enum.uniq([
          tool,
          "im_api.internal.read_conversation",
          "decide",
          "agent.notify",
          "loop.state.put",
          "loop.ack",
          get_in(options[:related] || %{}, ["tool"])
        ])
        |> Enum.reject(&is_nil/1),
        &%{"name" => &1, "arguments" => %{}}
      )

    {:ok, id} =
      Host.object_load(
        %{kind: :script, owner: SystemsRuntime.Proc.self(), agent_id: "test"},
        elf,
        config,
        capabilities
      )

    try do
      :ok = Host.object_start(id)

      unless options[:poll],
        do: Host.event_deliver(id, "event-1", "source", %{"id" => "exact-source"})

      collect(id, tool, source, choice, wake, options, [])
    after
      Host.object_unload(id)
    end
  end

  defp collect(id, tool, source, choice, wake, options, calls) do
    SystemsRuntime.Proc.receive do
      {:script_host_call, ^id, rpc, name, args} ->
        {reply, options} = next_reply(name, args, tool, source, choice, wake, options)
        Host.host_reply(rpc, reply)
        calls = calls ++ [{name, args}]

        if is_function(options[:on_call], 4) do
          options[:on_call].(id, calls, name, args)
        end

        if name == "agent.notify" and
             Enum.count(calls, &(elem(&1, 0) == "agent.notify")) == 2 and
             is_function(options[:after_second_notify], 1) do
          options[:after_second_notify].(id)
        end

        stop? =
          case options[:stop_on] do
            fun when is_function(fun, 4) ->
              fun.(calls, name, args, reply)

            _ ->
              settled_poll? =
                name == "loop.state.put" and options[:poll] != nil and
                  match?({:ok, %{"status" => "stored"}}, reply) and
                  is_nil(args["state"]["pending_poll"])

              settled_ack? =
                name == "loop.ack" and match?({:ok, %{"status" => "acked"}}, reply)

              settled_ack? or settled_poll?
          end

        if stop?,
          do: calls,
          else: collect(id, tool, source, choice, wake, options, calls)

      {:script_terminal, ^id, _status} ->
        calls
    end
  end

  defp next_reply("loop.ack", _args, _tool, _source, _choice, _wake, options) do
    case Keyword.get(options, :ack_sequence) do
      [reply | rest] -> {reply, Keyword.put(options, :ack_sequence, rest)}
      _ -> {{:ok, %{"status" => "acked"}}, options}
    end
  end

  defp next_reply("agent.notify", args, _tool, _source, _choice, wake, options) do
    cond do
      is_function(options[:notify_fn], 1) ->
        {options[:notify_fn].(args), options}

      match?([_ | _], Keyword.get(options, :notify_sequence)) ->
        [reply | rest] = Keyword.get(options, :notify_sequence)
        {reply, Keyword.put(options, :notify_sequence, rest)}

      true ->
        {{:ok, %{"status" => wake}}, options}
    end
  end

  defp next_reply("loop.state.put", args, _tool, _source, _choice, _wake, options) do
    case Keyword.get(options, :save_sequence) do
      [reply | rest] ->
        {reply, Keyword.put(options, :save_sequence, rest)}

      _ ->
        if byte_size(Jason.encode!(args["state"])) > 16_384 do
          {{:error, "checkpoint exceeds 16384 bytes"}, options}
        else
          {{:ok, %{"status" => Keyword.get(options, :save, "stored")}}, options}
        end
    end
  end

  defp next_reply(name, args, tool, source, choice, _wake, options) do
    {result, options} =
      case {name, args} do
        {"im_api.internal.read_conversation", %{"limit" => 12}} ->
          {envelope(Keyword.get(options, :context, %{"messages" => ["Owner wants an update"]})),
           options}

        {"composio.execute", %{"tool_slug" => "thread-read"}} ->
          {envelope(%{"messages" => ["Fresh reply"]}), options}

        {"recommendation.read", _} ->
          {envelope(Keyword.fetch!(options, :related_result)), options}

        {^tool, _} ->
          case Keyword.get(options, :source_sequence) do
            [next_source | rest] ->
              {envelope(next_source), Keyword.put(options, :source_sequence, rest)}

            _ ->
              {envelope(source), options}
          end

        {"decide", _} ->
          {envelope(
             if(choice == "error",
               do: %{"error" => "unavailable"},
               else: %{
                 "answers" => %{
                   "attention" => %{
                     "choice" => choice,
                     "confidence_bp" => Keyword.get(options, :confidence, 9500)
                   }
                 }
               }
             )
           ), options}
      end

    {{:ok, result}, options}
  end

  defp envelope(value), do: %{"error" => false, "content" => Jason.encode!(value)}
end
