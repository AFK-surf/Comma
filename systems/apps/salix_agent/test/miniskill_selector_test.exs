defmodule SalixAgent.MiniskillSelectorTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{
    Decide,
    DecideFixture,
    InternalSession,
    MiniskillSelector,
    SkillProjection,
    SkillStore
  }

  alias SalixStore.S3

  setup do
    DecideFixture.start_provider()
    DecideFixture.put_env(:llm_metering_mod, DecideFixture.Meter)
    DecideFixture.put_env(:event_archive_mod, DecideFixture.Archive)
    DecideFixture.put_env(:decide_test_pid, SystemsRuntime.Proc.self())
    DecideFixture.put_env(:decide_test_deny, false)
    old = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)
    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, old) end)
    agent = SalixAgent.TestSupport.new_agent_id()
    group = SalixStore.Ids.group_id_from_agent!(agent)

    ctx = %{
      agent_id: agent,
      group_id: group,
      tenant_id: SalixStore.Ids.tenant_id_from_group!(group),
      session_id: SalixStore.Ids.new_session_id(),
      billing_context: %{}
    }

    %{ctx: ctx}
  end

  defp skill(ctx, id, body \\ "Inspect the failing build.") do
    content =
      "---\nname: #{id}\ndescription: Diagnose a failing build\nactivation: per-message\n---\n#{body}"

    {:ok, event} =
      SkillStore.prepare_group_create(ctx, %{"skill_id" => id, "name" => id, "content" => content})

    event["skill"]
  end

  defp input(id \\ 1, text \\ "Fix the build") do
    %{
      "id" => id,
      "content" => text,
      "source_message_id" => "source-#{id}",
      "trusted_origin" => %{
        "provider" => "internal",
        "source_actor_type" => "user",
        "conversation_id" => "cnv1_miniskill_test"
      }
    }
  end

  defp deliver(session, input) do
    event =
      input
      |> Map.delete("id")
      |> Map.merge(%{
        "type" => "delivery",
        "message_id" => input["id"],
        "from_queue" => true,
        "role" => "user",
        "created_at" => 1
      })

    InternalSession.apply_events(session, [event])
  end

  defp request(session),
    do:
      InternalSession.query(
        session,
        :provider_dispatch,
        {nil, :neutral, nil, [], "stream"}
      )

  test "ranks the full catalog, suggests five skills, and stores the selection in history",
       %{ctx: ctx} do
    skills =
      for n <- 1..9 do
        ctx
        |> skill("build-#{n}", "Instruction #{n}")
        |> Map.put("description", "Build diagnostic #{n}")
        |> Map.put("files", %{})
      end

    projection = %{skills: Enum.reverse(skills), revision: "1"}
    assert SkillProjection.render_prompt_section(skills) == ""

    selection =
      MiniskillSelector.select(
        [input()],
        projection,
        ctx,
        SystemsClock.monotonic_time(:millisecond) + 1000
      )

    assert Enum.map(hd(selection["inputs"])["skills"], & &1["skill_id"]) ==
             Enum.map(1..5, &"build-#{&1}")

    assert_received {:decision_request, _, _, sent}
    assert length(sent["state"]["miniskills"]) == 9
    assert map_size(sent["questions"]) == 9
    assert {:error, :invalid_request} == Decide.validate(Map.delete(sent, "model"))
    assert_received {:decision_meter_before, meter}
    assert meter.entrypoint == "miniskill"
    assert meter.session_id == ctx.session_id
    assert_received {:decision_archive, _}

    session = InternalSession.new(ctx.agent_id, ctx.session_id) |> deliver(input())
    assert [_] = InternalSession.query(session, :miniskill_inputs)
    event = %{"type" => "miniskills_selected", "selection" => selection}

    session =
      InternalSession.apply_events(
        session,
        [event | MiniskillSelector.runtime_messages(event, ctx.session_id, 2)]
      )

    assert [] = InternalSession.query(session, :miniskill_inputs)

    # The selection is one stored, private, no-wake runtime message after the
    # input it serves, and the request reads it from the transcript.
    assert [_input, stored] = InternalSession.get(session, :messages)
    assert stored[:id] == 2 and stored[:role] == "runtime" and stored[:no_wake] == true
    assert stored[:type] == "miniskill_selection"
    for n <- 1..5, do: assert(stored[:content] =~ "Build diagnostic #{n}")
    assert stored[:content] =~ "/.runtime/skills/build-1/SKILL.md"
    refute stored[:content] =~ "Instruction "

    assert Enum.count(request(session), &mentions?(&1, "Build diagnostic 1")) == 1

    assert {:ok, restored} = session |> InternalSession.persist() |> InternalSession.load()
    assert [] = InternalSession.query(restored, :miniskill_inputs)
    assert request(restored) == request(session)

    # A later input without a match adds nothing, and the earlier request is
    # an unchanged prefix of the next one.
    before = request(restored)
    session = deliver(restored, input(3, "Tell me a joke"))
    assert [%{"id" => 3}] = InternalSession.query(session, :miniskill_inputs)

    next =
      MiniskillSelector.select(
        [input(3)],
        %{projection | skills: []},
        ctx,
        SystemsClock.monotonic_time(:millisecond) + 1000
      )

    next_event = %{"type" => "miniskills_selected", "selection" => next}
    assert MiniskillSelector.runtime_messages(next_event, ctx.session_id, 4) == []
    session = InternalSession.apply_events(session, [next_event])
    after_next = request(session)

    assert Enum.take(after_next, length(before)) == before
    assert Enum.any?(after_next, &(&1[:content] == "Tell me a joke"))
  end

  defp mentions?(message, text),
    do: message |> Jason.encode!() |> String.contains?(text)

  test "shipped miniskills keep multibyte descriptions intact and fit one worst-case request" do
    root = Path.expand("../../../../resources/salix-system-files/skills", __DIR__)
    previous = SystemsRuntime.get_env(:salix_agent, :builtin_skills_path)
    SystemsRuntime.put_env(:salix_agent, :builtin_skills_path, root)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :builtin_skills_path, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :builtin_skills_path)
    end)

    assert {:ok, snapshot} = SalixAgent.BuiltinSkills.snapshot()

    skills =
      for {id, skill} <- snapshot.skills, skill["activation"] == "per-message" do
        content = File.read!(Path.join([root, id, "SKILL.md"]))
        [_, description] = Regex.run(~r/^description: "(.*)"$/mu, content)
        assert skill["description"] == description
        skill
      end

    assert skills != []

    recent =
      List.duplicate(
        %{
          "role" => "user",
          "content" => String.duplicate("y", 8192),
          "trusted_origin" => %{
            "provider" => "internal",
            "source_actor_type" => "user",
            "conversation_id" => "cnv1_miniskill_test"
          }
        },
        6
      )

    worst_case =
      input(1, String.duplicate("x", 8192)) |> Map.put("recent_messages", recent)

    assert {:ok, _args, indexed} = MiniskillSelector.request(worst_case, skills)
    assert map_size(indexed) == length(skills)
    assert SalixAgent.SkillCatalog.miniskill_status(skills) == "ready"

    # A catalog that fits a single message alone can still exceed the 64 KiB
    # budget once 6 x 2 KiB recent_messages are included.
    bloated =
      for n <- 1..95 do
        %{
          "skill_id" => "bloated-#{n}",
          "name" => "bloated-#{n}",
          "description" => String.duplicate("a", 240),
          "activation" => "per-message"
        }
      end

    assert {:ok, _, _} =
             MiniskillSelector.request(%{"content" => String.duplicate("x", 8192)}, bloated)

    assert {:error, :catalog_over_budget} = MiniskillSelector.request(worst_case, bloated)
    assert SalixAgent.SkillCatalog.miniskill_status(bloated) == "catalog_over_budget"
  end

  test "untrusted runtime and assistant inputs do not trigger selection", %{ctx: ctx} do
    session =
      InternalSession.new(ctx.agent_id, ctx.session_id)
      |> deliver(%{
        input()
        | "trusted_origin" => %{"provider" => "internal", "source_actor_type" => "agent"}
      })

    assert [] = InternalSession.query(session, :miniskill_inputs)
  end

  test "PR7 Pillar 4: audience-scoped recent_messages isolates multi-channel conversations and strips trusted_origin",
       %{ctx: ctx} do
    owner_origin = %{
      "provider" => "comma",
      "connect_id" => nil,
      "conversation_id" => "conv_owner",
      "source_actor_type" => "user"
    }

    slack_origin = %{
      "provider" => "slack",
      "connect_id" => "conn_1",
      "conversation_id" => "C_eng",
      "source_actor_type" => "user"
    }

    session =
      InternalSession.new(ctx.agent_id, ctx.session_id)
      |> deliver(%{
        "id" => 1,
        "content" => "OWNER_PRIVATE_DM_SECRET",
        "source_message_id" => "src-owner-1",
        "trusted_origin" => owner_origin
      })
      |> InternalSession.apply_events([
        %{
          "type" => "assistant",
          "message_id" => 2,
          "role" => "assistant",
          "content" => "OWNER_PRIVATE_ASSISTANT_REPLY",
          "created_at" => 2
        },
        %{"type" => "miniskills_selected", "selection" => %{"through" => 2, "inputs" => []}}
      ])
      |> deliver(%{
        "id" => 3,
        "content" => "External Slack question",
        "source_message_id" => "src-slack-1",
        "trusted_origin" => slack_origin
      })

    assert [%{"id" => 3, "recent_messages" => []}] =
             InternalSession.query(session, :miniskill_inputs)

    # Subsequent Owner Comma DM receives prior Owner Comma DM + its assistant reply,
    # and does NOT see the external Slack message.
    session2 =
      session
      |> InternalSession.apply_events([
        %{"type" => "miniskills_selected", "selection" => %{"through" => 3, "inputs" => []}}
      ])
      |> deliver(%{
        "id" => 4,
        "content" => "Owner follow-up",
        "source_message_id" => "src-owner-2",
        "trusted_origin" => owner_origin
      })

    assert [%{"id" => 4, "recent_messages" => owner_recent}] =
             InternalSession.query(session2, :miniskill_inputs)

    assert Enum.map(owner_recent, & &1["content"]) == [
             "OWNER_PRIVATE_DM_SECRET",
             "OWNER_PRIVATE_ASSISTANT_REPLY"
           ]

    # Defense-in-depth secondary filter in MiniskillSelector.request/2 strips cross-audience
    # entries and strips trusted_origin so Decide.validate stays green.
    skills = [ctx |> skill("build-guard", "Guard") |> Map.put("files", %{})]

    crafted_input = %{
      "id" => 10,
      "content" => "Slack follow-up",
      "source_message_id" => "src-slack-2",
      "trusted_origin" => slack_origin,
      "recent_messages" => [
        %{
          "role" => "user",
          "content" => "OWNER_PRIVATE_DM_SECRET",
          "trusted_origin" => owner_origin
        },
        %{
          "role" => "user",
          "content" => "Prior Slack message",
          "trusted_origin" => slack_origin
        }
      ]
    }

    assert {:ok, args, _indexed} = MiniskillSelector.request(crafted_input, skills)

    assert args["state"]["recent_messages"] == [
             %{"role" => "user", "text" => "Prior Slack message", "text_omitted" => false}
           ]

    # Empty-string connect_id/conversation_id normalize to nil so "" and missing key match.
    comma_empty_origin = %{
      "provider" => "comma",
      "connect_id" => "",
      "conversation_id" => "conv_owner",
      "source_actor_type" => "user"
    }

    norm_input = %{
      "id" => 11,
      "content" => "Owner follow-up",
      "source_message_id" => "src-owner-norm",
      "trusted_origin" => comma_empty_origin,
      "recent_messages" => [
        %{
          "role" => "user",
          "content" => "Prior Owner DM",
          "trusted_origin" => Map.delete(owner_origin, "connect_id")
        },
        %{
          "role" => "user",
          "content" => "External Slack noise",
          "trusted_origin" => slack_origin
        }
      ]
    }

    assert {:ok, norm_args, _} = MiniskillSelector.request(norm_input, skills)

    assert norm_args["state"]["recent_messages"] == [
             %{"role" => "user", "text" => "Prior Owner DM", "text_omitted" => false}
           ]

    # Real provider_context shape: Slack C1 vs C2, conn1 vs conn2, missing place_scope fails closed,
    # and unattributed recent entries (missing trusted_origin) are dropped when input has a map origin.
    slack_c1_conn1 = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_1", "channel_id" => "C1"}
    }

    slack_c2_conn1 = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_1", "channel_id" => "C2"}
    }

    slack_c1_conn2 = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_2", "channel_id" => "C1"}
    }

    slack_no_place = %{
      "provider" => "slack",
      "source_actor_type" => "user",
      "provider_context" => %{"connect_id" => "conn_1"}
    }

    pc_input = %{
      "id" => 12,
      "content" => "C1 conn1 followup",
      "source_message_id" => "src-pc-1",
      "trusted_origin" => slack_c1_conn1,
      "recent_messages" => [
        %{"role" => "user", "content" => "C2 leak", "trusted_origin" => slack_c2_conn1},
        %{"role" => "user", "content" => "conn2 leak", "trusted_origin" => slack_c1_conn2},
        %{"role" => "assistant", "content" => "unattributed assistant leak"},
        %{"role" => "user", "content" => "C1 conn1 ok", "trusted_origin" => slack_c1_conn1}
      ]
    }

    assert {:ok, pc_args, _} = MiniskillSelector.request(pc_input, skills)

    assert pc_args["state"]["recent_messages"] == [
             %{"role" => "user", "text" => "C1 conn1 ok", "text_omitted" => false}
           ]

    no_place_input = %{pc_input | "trusted_origin" => slack_no_place}
    assert {:ok, np_args, _} = MiniskillSelector.request(no_place_input, skills)
    assert np_args["state"]["recent_messages"] == []
  end
end
