defmodule SalixIM.TaskRequestContextTest do
  use SystemsClock.Case, async: true

  alias SalixIM.{ConversationDelivery, ConversationMessage, TaskRequestContext}

  defp base_conversation(metadata, source_refs \\ %{}) do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)

    %{
      "agent_group_id" => group_id,
      "conversation_id" => SalixStore.Ids.new_conversation_id(),
      "kind" => "agent_task",
      "title" => "Check recent tasks",
      "status" => "active",
      "owner_user_id" => "usr_sam",
      "source_refs" => source_refs,
      "metadata" => metadata
    }
  end

  defp initial_message(user_id, opts \\ []) do
    %{
      "message_id" => SalixStore.Ids.new_message_id(),
      "seq" => Keyword.get(opts, :seq, 1),
      "actor_type" => "user",
      "user_id" => user_id,
      "user_name" => Keyword.get(opts, :user_name),
      "participant_id" => SalixStore.Ids.new_participant_id(),
      "content" => "Check his tasks from the last 3 days",
      "metadata" => %{},
      "created_at" => 1_700_000_000_000
    }
  end

  defp agent_participant(group_id, role_label) do
    %{
      "participant_id" => SalixStore.Ids.new_participant_id(),
      "actor_type" => "agent",
      "agent_id" => SalixStore.Ids.new_agent_id(group_id),
      "role_label" => role_label,
      "payload" => %{"session_id" => SalixStore.Ids.new_session_id()}
    }
  end

  defp delivery_for(conversation, message, role_label) do
    participant = agent_participant(conversation["agent_group_id"], role_label)

    ConversationMessage.delivery_record(conversation, message, participant, 1_700_000_000_001)
    |> Map.merge(%{
      "participant_actor_type" => "agent",
      "participant_agent_id" => participant["agent_id"]
    })
  end

  test "requester-authored seq 1 keeps real speaker in context while sealing command principal to owner" do
    conversation =
      base_conversation(
        %{
          "origin" => %{"provider" => "task_request"},
          "task_request" => %{
            "id" => "trq_1",
            "sender_user_id" => "usr_lin",
            "sender_name" => "Lin\nChen",
            "sender_avatar_id" => "avt_1"
          }
        },
        %{"task_request" => %{"id" => "trq_1", "sender_user_id" => "usr_lin"}}
      )

    message = initial_message("usr_lin", user_name: "Lin\nChen")

    for role <- ["worker", "delegator"] do
      rec = delivery_for(conversation, message, role)

      assert rec["conversation_owner_user_id"] == "usr_sam"
      assert rec["conversation_task_request"]["own_request"] == false
      refute Map.has_key?(rec["conversation_task_request"], "sender_avatar_id")
      assert {:ok, _agent_id, payload, _opts} = ConversationDelivery.materialize_agent(rec)

      assert SalixAgent.Principal.from_origin(payload.trusted_origin) == {:comma_user, "usr_sam"}

      assert payload.trusted_origin["authority"] == %{
               "integrity" => "command",
               "principal" => "comma_user|usr_sam"
             }

      [source_context | _] = payload.pre_deliveries
      assert source_context.content =~ "- from_user_id: usr_lin"
      assert source_context.content =~ "- from_user_name: \"Lin Chen\""
      refute source_context.content =~ "Lin\nChen"
    end
  end

  test "requester-authored seq 1 fails closed to data integrity when owner_user_id is absent" do
    conversation =
      base_conversation(
        %{
          "origin" => %{"provider" => "task_request"},
          "task_request" => %{"id" => "trq_1", "sender_name" => "Lin Chen"}
        },
        %{"task_request" => %{"id" => "trq_1", "sender_user_id" => "usr_lin"}}
      )
      |> Map.delete("owner_user_id")

    rec = delivery_for(conversation, initial_message("usr_lin", user_name: "Lin Chen"), "worker")

    assert {:ok, _agent_id, payload, _opts} = ConversationDelivery.materialize_agent(rec)
    assert SalixAgent.Principal.from_origin(payload.trusted_origin) == nil
    assert payload.trusted_origin["authority"] == %{"integrity" => "data"}
  end

  test "non-initial message from requester does not inherit owner command principal" do
    conversation =
      base_conversation(
        %{
          "origin" => %{"provider" => "task_request"},
          "task_request" => %{
            "id" => "trq_1",
            "sender_user_id" => "usr_lin",
            "sender_name" => "Lin Chen"
          }
        },
        %{"task_request" => %{"id" => "trq_1", "sender_user_id" => "usr_lin"}}
      )

    message = initial_message("usr_lin", seq: 2, user_name: "Lin Chen")
    rec = delivery_for(conversation, message, "worker")

    assert {:ok, _agent_id, payload, _opts} = ConversationDelivery.materialize_agent(rec)
    assert SalixAgent.Principal.from_origin(payload.trusted_origin) == {:comma_user, "usr_lin"}
  end

  test "own task request derives own_request true and keeps owner principal" do
    conversation =
      base_conversation(
        %{
          "origin" => %{"provider" => "task_request"},
          "task_request" => %{
            "id" => "trq_own",
            "sender_user_id" => "usr_sam",
            "sender_name" => "Sam"
          }
        },
        %{"task_request" => %{"id" => "trq_own", "sender_user_id" => "usr_sam"}}
      )

    rec = delivery_for(conversation, initial_message("usr_sam"), "worker")

    assert rec["conversation_task_request"]["own_request"] == true
    assert {:ok, _agent_id, payload, _opts} = ConversationDelivery.materialize_agent(rec)
    assert SalixAgent.Principal.from_origin(payload.trusted_origin) == {:comma_user, "usr_sam"}
  end

  test "ordinary task without task_request metadata adds no task request context" do
    conversation = base_conversation(%{})
    rec = delivery_for(conversation, initial_message("usr_sam"), "worker")

    refute Map.has_key?(rec, "conversation_task_request")
    assert {:ok, _agent_id, payload, _opts} = ConversationDelivery.materialize_agent(rec)
    assert SalixAgent.Principal.from_origin(payload.trusted_origin) == {:comma_user, "usr_sam"}
  end

  test "station_message_guidance attaches only on seq 1" do
    conversation =
      base_conversation(
        %{
          "origin" => %{"provider" => "task_request"},
          "task_request" => %{
            "id" => "trq_station",
            "sender_user_id" => "usr_lin",
            "sender_name" => "Lin Chen"
          }
        },
        %{"task_request" => %{"id" => "trq_station", "sender_user_id" => "usr_lin"}}
      )

    first = TaskRequestContext.station_message_guidance(%{"seq" => 1}, conversation)
    follow_up = TaskRequestContext.station_message_guidance(%{"seq" => 2}, conversation)

    assert first =~ "\"Lin Chen\""
    assert follow_up == ""
  end
end
