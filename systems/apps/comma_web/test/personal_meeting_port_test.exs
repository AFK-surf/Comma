defmodule CommaWeb.PersonalMeetingPortTest do
  @moduledoc """
  Integration coverage for `CommaWeb.PersonalMeetingPort`:
  - `ensure_meeting_task/2` creates a personal Meeting Task with `cloud_meeting` metadata
  - `post/5` attaches an empty `delivery_filter` so status and notes never wake the Task Worker
  - `sync_live_status/3` updates both `Comma.LiveStatuses` and the Task's `cloud_meeting.phase`
    and closes the Task on terminal phases (`done` -> `completed`, `failed`, `cancelled`)
  """
  use Comma.DataCase, async: false

  alias Comma.{Accounts, LiveStatuses, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias CommaWeb.PersonalMeetingPort
  alias SalixIM.Conversations
  alias SalixStore.Ids

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    case SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      nil -> start_supervised!(SalixStore.S3.Fake)
      _pid -> SalixStore.S3.Fake.reset()
    end

    SalixAgent.TestSupport.configure_control_fixtures!()
    SalixAgent.TestSupport.stop_all_agents()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "pm-port-#{suffix}@example.test",
        "name" => "Lin",
        "locale" => "en"
      })

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    router_id = Ids.new_agent_id(group)
    worker_id = Ids.new_agent_id(group)

    SalixAgent.TestSupport.create_control_agent!(router_id, %{
      "tenant_id" => tenant,
      "group_id" => group,
      "name" => "Router",
      "role" => "router"
    })

    SalixAgent.TestSupport.create_control_agent!(worker_id, %{
      "tenant_id" => tenant,
      "group_id" => group,
      "name" => "Worker",
      "role" => "worker"
    })

    SalixAgent.TestSupport.create_control_group!(group, %{
      "tenant_id" => tenant,
      "router_agent_id" => router_id,
      "name" => "Personal Port Test"
    })

    ws =
      Repo.insert!(%Workspace{
        id: "wsp_pmp_#{suffix}",
        owner_user_id: user["id"],
        kind: "standard",
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "pmp-test",
        salix_router_agent_id: router_id,
        salix_worker_agent_id: worker_id,
        billing_owner_id: "pmp-test",
        name: "PM Port Workspace",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: ws.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    %{
      user: user,
      workspace: ws,
      group_id: group,
      router_id: router_id,
      worker_id: worker_id
    }
  end

  test "creates Meeting Task, posts with empty delivery_filter, updates phase, and closes Task on done",
       %{user: user, group_id: group_id, router_id: router_id} do
    meeting_id = "mtg-port-1"

    assert {:ok, task_id} =
             PersonalMeetingPort.ensure_meeting_task(group_id, %{
               "meeting_id" => meeting_id,
               "meet_url" => "https://meet.google.com/abc-defg-hij",
               "title" => "Architecture Review",
               "bot_name" => "Lin's Comma",
               "origin" => "direct_ui",
               "user_id" => user["id"],
               "agent_id" => router_id,
               "language" => "en"
             })

    assert is_binary(task_id) and task_id != ""

    assert {:ok, %{"status" => "active", "metadata" => %{"cloud_meeting" => cloud}}} =
             Conversations.get_group_conversation(group_id, task_id)

    assert cloud["meeting_id"] == meeting_id
    assert cloud["phase"] == "joining"

    # Posting a status update sets delivery_filter to empty participant_ids so Worker is never woken.
    assert {:ok, _posted} =
             PersonalMeetingPort.post(
               group_id,
               task_id,
               router_id,
               "meeting:#{meeting_id}:status:in_meeting:task",
               "Joined the meeting."
             )

    assert {:ok, messages} = Conversations.list_group_conversation_messages(group_id, task_id)

    status_msg =
      Enum.find(messages, fn msg ->
        msg["client_request_id"] == "meeting:#{meeting_id}:status:in_meeting:task"
      end)

    assert status_msg != nil
    assert status_msg["delivery_filter"] == %{"participant_ids" => []}

    state = %{
      "meeting_id" => meeting_id,
      "title" => "Architecture Review",
      "bot_name" => "Lin's Comma",
      "comma_ref" => %{
        "task_conversation_id" => task_id,
        "language" => "en"
      }
    }

    assert :ok = PersonalMeetingPort.sync_live_status(group_id, state, "in_meeting")

    assert {:ok,
            %{
              "status" => "active",
              "metadata" => %{"cloud_meeting" => %{"phase" => "in_meeting"}}
            }} =
             Conversations.get_group_conversation(group_id, task_id)

    assert Enum.any?(
             LiveStatuses.list_active(group_id),
             &(&1["key"] == "meeting:#{meeting_id}" and &1["conversation_id"] == task_id)
           )

    assert :ok = PersonalMeetingPort.sync_live_status(group_id, state, "done")

    assert {:ok,
            %{
              "status" => "completed",
              "metadata" => %{"cloud_meeting" => %{"phase" => "done"}}
            }} =
             Conversations.get_group_conversation(group_id, task_id)

    refute Enum.any?(LiveStatuses.list_active(group_id), &(&1["key"] == "meeting:#{meeting_id}"))
  end
end
