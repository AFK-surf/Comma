defmodule SalixAgent.GroupTriagePolicyTest do
  @moduledoc """
  The tool boundary of the Worker that investigates group triage batches in
  private (`SalixAgent.GroupTriagePolicy`): each round is bound to its Task by
  the turn's trusted origin, reads only that Task's chat (and `/org` in a chat
  with no outside members), answers only into that Task, and is refused every
  other read or write at dispatch.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.{GroupTriagePolicy, RoundConfig, SessionToolDispatch}
  alias SalixStore.Ids

  setup do
    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if previous_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker",
        purpose: GroupTriagePolicy.purpose()
      })

    %{worker: worker}
  end

  # The trusted origin of a turn in investigation Task `conversation_id`.
  defp origin(conversation_id, external) do
    %{
      "provider" => "internal",
      "conversation_kind" => "agent_task",
      "conversation_id" => conversation_id,
      "group_triage" => %{
        "provider" => "feishu",
        "batch_id" => "ltb_1",
        "connect_id" => "con_rd",
        "chat_id" => "oc_rd",
        "thread_key" => "omt_1",
        "external" => external
      }
    }
  end

  defp round(worker, origins) do
    {:ok, config} =
      RoundConfig.build_runtime_session_config(worker["agent_id"], "worker", %{
        session_context: %{trusted_origins: origins}
      })

    ctx = %{
      agent_id: worker["agent_id"],
      session_id: "ses_group_triage",
      role: "worker",
      runtime_kind: :internal,
      trusted_origins: origins,
      tool_disclosure: config.tool_disclosure,
      group_triage_policy: config.tool_disclosure["group_triage_policy"],
      visible_reply_guard: :clean,
      visible_reply_phase: :clean
    }

    {Enum.map(config.tool_disclosure["tools"], & &1["name"]), ctx}
  end

  defp allowed?(ctx, name, args), do: GroupTriagePolicy.authorize_call(ctx, name, args) == :ok

  test "an internal chat's round reads that chat and /org, and answers only into its own Task",
       ctx do
    {names, call_ctx} = round(ctx.worker, [origin("cnv1_own", false)])

    assert GroupTriagePolicy.level(call_ctx) == :internal
    assert "fs.read_file" in names

    assert names --
             ~w(help tool_call.get_result tool_call.get_status tool_call.cancel
                fs.read_file fs.list_files fs.stat_file im_api.internal.send_message
                im_api.feishu.get_chat_history im_api.feishu.get_thread_replies) == []

    answer = "im_api.internal.send_message"
    assert allowed?(call_ctx, answer, %{"conversation_id" => "cnv1_own", "content" => "x"})
    refute allowed?(call_ctx, answer, %{"conversation_id" => "cnv1_other", "content" => "x"})
    refute allowed?(call_ctx, answer, %{"content" => "x"})

    history = "im_api.feishu.get_chat_history"
    assert allowed?(call_ctx, history, %{"chat_id" => "oc_rd", "connect_id" => "con_rd"})
    assert allowed?(call_ctx, history, %{"chat_id" => "oc_rd"})
    refute allowed?(call_ctx, history, %{"chat_id" => "oc_other"})
    refute allowed?(call_ctx, history, %{"chat_id" => "oc_rd", "connect_id" => "con_other"})
    refute allowed?(call_ctx, history, %{"chat_id" => "oc_rd", "account" => "feishu-alice"})
    refute allowed?(call_ctx, "im_api.lark.get_chat_history", %{"chat_id" => "oc_rd"})

    thread = "im_api.feishu.get_thread_replies"
    assert allowed?(call_ctx, thread, %{"thread_id" => "omt_1"})
    refute allowed?(call_ctx, thread, %{"thread_id" => "omt_other"})

    assert allowed?(call_ctx, "fs.read_file", %{"path" => "/org/runbook.md"})
    assert allowed?(call_ctx, "fs.list_files", %{"prefix" => "/org"})
    refute allowed?(call_ctx, "fs.read_file", %{"path" => "/memory/MEMORY.md"})
    refute allowed?(call_ctx, "fs.read_file", %{"path" => "/org/../memory/MEMORY.md"})

    for name <-
          ~w(im_api.feishu.search_docs im_api.feishu.fetch_doc im_api.feishu.list_drive_files
             im_api.feishu.search_messages im_api.feishu.get_message im_api.feishu.get_user
             im_api.feishu.send_message im_api.feishu.add_reaction im_api.feishu.bind_thread_to_task
             im_api.internal.task.create fs.write_file memory.write web.search cloud_vm.start
             oauth.request_authorization) do
      refute allowed?(call_ctx, name, %{"chat_id" => "oc_rd"}), name
    end

    # Each refused call is stopped at dispatch, whatever the model sends.
    for {name, args} <- [
          {answer, %{"conversation_id" => "cnv1_other", "content" => "收到，我来跟进"}},
          {"im_api.feishu.send_message", %{"chat_id" => "oc_rd", "text" => "收到，我来跟进"}},
          {"im_api.feishu.fetch_doc", %{"doc" => "doccnSecret"}}
        ] do
      [result] =
        SessionToolDispatch.execute(
          [%{"id" => "call_1", "name" => name, "args" => args}],
          call_ctx
        )

      assert result.error, name
    end
  end

  test "a Slack channel's round reads that channel and the thread in it, nothing else", ctx do
    slack =
      put_in(origin("cnv1_own", false), ["group_triage"], %{
        "provider" => "slack",
        "batch_id" => "sgb_1",
        "connect_id" => "con_slack",
        "chat_id" => "C0RD",
        "thread_key" => "1795080000.000100",
        "external" => false
      })

    {names, call_ctx} = round(ctx.worker, [slack])
    assert GroupTriagePolicy.level(call_ctx) == :internal

    assert names --
             ~w(help tool_call.get_result tool_call.get_status tool_call.cancel
                fs.read_file fs.list_files fs.stat_file im_api.internal.send_message
                im_api.slack.get_channel_history im_api.slack.get_thread_replies) == []

    history = "im_api.slack.get_channel_history"
    assert allowed?(call_ctx, history, %{"channel" => "C0RD", "connect_id" => "con_slack"})
    refute allowed?(call_ctx, history, %{"channel" => "C0OTHER"})
    refute allowed?(call_ctx, history, %{"channel" => "C0RD", "account" => "slack-alice"})

    thread = "im_api.slack.get_thread_replies"
    assert allowed?(call_ctx, thread, %{"channel" => "C0RD", "ts" => "1795080000.000100"})
    # The same thread ts in another channel is another thread.
    refute allowed?(call_ctx, thread, %{"channel" => "C0OTHER", "ts" => "1795080000.000100"})
    refute allowed?(call_ctx, thread, %{"channel" => "C0RD", "ts" => "1795080000.000999"})

    for name <-
          ~w(im_api.slack.search im_api.slack.get_user_info im_api.slack.reply_message
             im_api.slack.add_reaction im_api.feishu.get_chat_history) do
      refute allowed?(call_ctx, name, %{"channel" => "C0RD"}), name
    end
  end

  test "a chat with outside members reads only /org/external, and an unbound round gets nothing",
       ctx do
    {names, external} = round(ctx.worker, [origin("cnv1_own", true)])
    assert GroupTriagePolicy.level(external) == :external

    assert Enum.sort(Enum.filter(names, &String.starts_with?(&1, "fs."))) ==
             ~w(fs.list_files fs.read_file fs.stat_file)

    assert allowed?(external, "fs.read_file", %{"path" => "/org/external/faq.md"})
    assert allowed?(external, "fs.list_files", %{"prefix" => "/org/external"})

    for path <- ~w(/org /org/runbook.md /org/external/../runbook.md /org/external-prices.md
                   /org/externals/a.md /.runtime/skills/a.md /memory/MEMORY.md org/external/a.md) do
      refute allowed?(external, "fs.read_file", %{"path" => path}), path
      refute allowed?(external, "fs.list_files", %{"prefix" => path}), path
    end

    refute allowed?(external, "fs.write_file", %{"path" => "/org/external/faq.md"})
    refute allowed?(external, "fs.list_files", %{})
    assert allowed?(external, "im_api.feishu.get_chat_history", %{"chat_id" => "oc_rd"})

    # Two Tasks in one turn, or none, bind nothing.
    for origins <- [[origin("cnv1_a", false), origin("cnv1_b", false)], []] do
      {names, unbound} = round(ctx.worker, origins)
      assert GroupTriagePolicy.level(unbound) == :unbound
      assert names -- ~w(help tool_call.get_result tool_call.get_status tool_call.cancel) == []

      refute allowed?(unbound, "im_api.internal.send_message", %{"conversation_id" => "cnv1_a"})
      refute allowed?(unbound, "im_api.feishu.get_chat_history", %{"chat_id" => "oc_rd"})
    end

    # The purpose and the settings that widen tools stay fixed.
    for attrs <- [%{"purpose" => "general"}, %{"disabled_tools" => []}] do
      assert {:error, {:bad_request, _}} =
               SalixAgent.AgentControl.configure(ctx.worker["agent_id"], attrs)
    end
  end

  test "external and unbound rounds hide internal workspace skills from system_prompt and miniskill_projection",
       ctx do
    skill_id = "internal-runbook-check"
    skill_desc = "Internal runbook escalation checklist for on-call triage"

    content = """
    ---
    name: #{skill_id}
    description: #{skill_desc}
    ---
    Private escalation steps.
    """

    skill_ctx = %{
      tenant_id: ctx.worker["tenant_id"],
      group_id: ctx.worker["group_id"],
      agent_id: ctx.worker["agent_id"]
    }

    assert {:ok, event} =
             SalixAgent.SkillStore.prepare_group_create(skill_ctx, %{
               "skill_id" => skill_id,
               "name" => skill_id,
               "description" => skill_desc,
               "content" => content
             })

    assert {:ok, :created} =
             SalixAgent.SkillStore.commit_operation("group-triage-skill-test", :created, [event])

    :ok = SalixAgent.SkillProjection.invalidate_cache()

    refute GroupTriagePolicy.skills_visible?(%{})
    assert GroupTriagePolicy.skills_visible?(%{group_triage_policy: :ordinary})

    {:ok, internal_config} =
      RoundConfig.build_runtime_session_config(ctx.worker["agent_id"], "worker", %{
        session_context: %{trusted_origins: [origin("cnv1_own", false)]}
      })

    assert internal_config.system_prompt =~ skill_id
    assert internal_config.system_prompt =~ skill_desc
    assert Enum.any?(internal_config.miniskill_projection.skills, &(&1["skill_id"] == skill_id))

    for origins <- [[origin("cnv1_own", true)], []] do
      {:ok, hidden_config} =
        RoundConfig.build_runtime_session_config(ctx.worker["agent_id"], "worker", %{
          session_context: %{trusted_origins: origins}
        })

      call_ctx = %{
        trusted_origins: origins,
        tool_disclosure: hidden_config.tool_disclosure,
        group_triage_policy: hidden_config.tool_disclosure["group_triage_policy"]
      }

      refute GroupTriagePolicy.skills_visible?(call_ctx)
      refute hidden_config.system_prompt =~ skill_id
      refute hidden_config.system_prompt =~ skill_desc
      assert hidden_config.miniskill_projection.skills == []
      assert is_binary(hidden_config.skill_projection_revision)
    end
  end
end
