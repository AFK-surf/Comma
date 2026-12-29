defmodule SalixAgent.PrivacyCftPolicyTest do
  @moduledoc """
  The tool boundary of a `privacy` Group's Agents (`SalixAgent.PrivacyCftPolicy`):
  what each round may see and call, how `SalixAgent.RoundConfig` puts the
  policy on every Agent of the Group, and that refused calls still archive.
  """

  use SystemsClock.Case, async: false

  alias SalixAgent.{PrivacyCftPolicy, RoundConfig, SessionToolDispatch, ToolDisclosure}
  alias SalixStore.{Ids, PrivacyCftBindings}

  @connect "con_privacy_1"
  @chat "oc_privacy_home"

  defmodule Recorder do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def record(fact) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:archived, fact})
      :ok
    end
  end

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

    :ok
  end

  defp privacy_round(policy, provider \\ "lark"),
    do: %{
      privacy_cft_policy: policy,
      privacy_cft_scope: %{"provider" => provider, "connect_id" => @connect, "chat_id" => @chat}
    }

  defp history(chat, connect \\ @connect),
    do: %{"connect_id" => connect, "chat_id" => chat, "page_size" => 20}

  test "an internal chat's Worker reads its own chat, the web and /org, and writes nothing" do
    internal = privacy_round(:internal)

    for {name, args} <- [
          {"web.search", %{"query" => "q"}},
          {"im_api.internal.send_message", %{"content" => [%{"type" => "text", "text" => "a"}]}},
          {"im_api.lark.get_chat_history", history(@chat)},
          {"fs.read_file", %{"path" => "/org/handbook.md"}},
          {"fs.list_files", %{"prefix" => "/org/"}},
          {"fs.stat_file", %{"path" => "/org"}},
          {"fs.read_file", %{"path" => "/.runtime/skills/index.md"}}
        ] do
      assert :ok = PrivacyCftPolicy.authorize_call(internal, name, args), name
    end

    for {name, args} <- [
          # Another chat, another connect, or a connect left to its default.
          {"im_api.lark.get_chat_history", history("oc_other")},
          {"im_api.lark.get_chat_history", history(@chat, "con_other")},
          {"im_api.lark.get_chat_history", Map.delete(history(@chat), "connect_id")},
          # The other provider's tools, and any other chat tool.
          {"im_api.feishu.get_chat_history", history(@chat)},
          {"im_api.lark.send_message", %{"chat_id" => @chat, "text" => "x"}},
          {"im_api.lark.search_messages", %{"query" => "x"}},
          {"im_api.lark.list_chats", %{}},
          # /org stays read-only, and nothing outside it is read.
          {"fs.write_file", %{"path" => "/org/a.md", "content" => "x"}},
          {"fs.edit_file", %{"path" => "/org/a.md"}},
          {"fs.delete_file", %{"path" => "/org/a.md"}},
          {"fs.move_file", %{"from" => "/org/a.md", "to" => "/org/b.md"}},
          {"fs.read_file", %{"path" => "/org/../memory/notes.md"}},
          {"fs.read_file", %{"path" => "/memory/notes.md"}},
          {"fs.read_file", %{"path" => "/drive/x.md"}},
          {"fs.list_files", %{"prefix" => "/"}},
          # No memory, no other conversations, no stations.
          {"memory.write", %{}},
          {"memory.search", %{}},
          {"group.search_conversations", %{"query" => "x"}},
          {"group.read_conversation", %{}},
          {"im_api.internal.read_conversation", %{}},
          {"im_api.internal.task.create", %{}},
          {"env.exec", %{}},
          {"loop.create", %{}}
        ] do
      assert {:error, :blocked} = PrivacyCftPolicy.authorize_call(internal, name, args),
             "#{name} #{inspect(args)}"
    end

    names =
      ToolDisclosure.materialize_static(
        "worker",
        :internal,
        SalixAgent.PolicyDecoder.with_ordinary_defaults(internal)
      )
      |> Map.fetch!("tools")
      |> Enum.map(& &1["name"])

    assert "web.search" in names
    assert Enum.all?(names, &PrivacyCftPolicy.allowed_tool?(internal, &1))
  end

  test "an external chat's Worker and any other privacy Agent get no /org and no shared skills" do
    for policy <- [:external, :unbound] do
      ctx = privacy_round(policy)
      assert :ok = PrivacyCftPolicy.authorize_call(ctx, "web.read_pages", %{"urls" => []})

      for path <- ["/org/handbook.md", "/.runtime/skills/index.md"] do
        assert {:error, :blocked} =
                 PrivacyCftPolicy.authorize_call(ctx, "fs.read_file", %{"path" => path})
      end

      refute PrivacyCftPolicy.organization_context?(ctx)
      refute PrivacyCftPolicy.organization_write?(ctx)

      scopes =
        SalixAgent.SkillStore.projection_scopes(
          Map.merge(ctx, %{tenant_id: "ten_1", group_id: "grp_1", agent_id: "agt_1"})
        )

      refute Enum.any?(scopes, &(&1["layer"] in ["tenant", "group"]))
    end

    # What the organization keeps for outside people is all an external one reads.
    external = privacy_round(:external)

    for {name, key} <- [{"fs.read_file", "path"}, {"fs.list_files", "prefix"}] do
      assert :ok =
               PrivacyCftPolicy.authorize_call(external, name, %{key => "/org/external/faq"})

      for {ctx, path} <- [
            {external, "/org/external/../handbook.md"},
            {external, "/org/external-prices.md"},
            {external, "/org"},
            {privacy_round(:unbound), "/org/external/faq"}
          ] do
        assert {:error, :blocked} = PrivacyCftPolicy.authorize_call(ctx, name, %{key => path})
      end
    end

    # An external Worker still reads and answers its own chat.
    assert :ok =
             PrivacyCftPolicy.authorize_call(
               privacy_round(:external, "feishu"),
               "im_api.feishu.get_chat_history",
               history(@chat)
             )

    # Any other Agent of the Group reaches no chat at all.
    assert {:error, :blocked} =
             PrivacyCftPolicy.authorize_call(
               %{privacy_cft_policy: :unbound, privacy_cft_scope: %{}},
               "im_api.lark.get_chat_history",
               history(@chat)
             )

    # The internal Worker keeps the shared skills; an ordinary round is untouched.
    internal_scopes =
      SalixAgent.SkillStore.projection_scopes(
        Map.merge(privacy_round(:internal), %{
          tenant_id: "ten_1",
          group_id: "grp_1",
          agent_id: "agt_1"
        })
      )

    assert Enum.any?(internal_scopes, &(&1["layer"] == "group"))
    refute PrivacyCftPolicy.organization_write?(%{})
    assert {:error, :blocked} = PrivacyCftPolicy.authorize_call(%{}, "memory.write", %{})
    assert PrivacyCftPolicy.organization_write?(%{privacy_cft_policy: :ordinary})

    assert :ok =
             PrivacyCftPolicy.authorize_call(
               %{privacy_cft_policy: :ordinary},
               "memory.write",
               %{}
             )

    # A policy value that cannot be read allows nothing.
    refute PrivacyCftPolicy.allowed_tool?(%{privacy_cft_policy: "bogus"}, "web.search")
  end

  test "only an internal privacy chat's Worker has the read-only sign-in, and nobody has oauth.*" do
    for policy <- [:internal] do
      ctx = privacy_round(policy)

      assert :ok =
               PrivacyCftPolicy.authorize_call(ctx, "privacy_im.sign_in", %{"action" => "start"})

      names =
        ToolDisclosure.materialize_static(
          "worker",
          :internal,
          SalixAgent.PolicyDecoder.with_ordinary_defaults(ctx)
        )
        |> Map.fetch!("tools")
        |> Enum.map(& &1["name"])

      assert "privacy_im.sign_in" in names
      refute Enum.any?(names, &String.starts_with?(&1, "oauth."))

      assert {:error, :blocked} =
               PrivacyCftPolicy.authorize_call(ctx, "oauth.request_authorization", %{
                 "provider" => "feishu",
                 "shared" => true
               })
    end

    # An external chat's Worker, any other privacy Agent, and every Agent of
    # any other Group lack it.
    for ctx <- [
          privacy_round(:external),
          privacy_round(:unbound),
          %{},
          %{privacy_cft_policy: :ordinary}
        ] do
      assert {:error, :blocked} =
               PrivacyCftPolicy.authorize_call(ctx, "privacy_im.sign_in", %{"action" => "start"})

      names =
        ToolDisclosure.materialize_static(
          "worker",
          :internal,
          SalixAgent.PolicyDecoder.with_ordinary_defaults(ctx)
        )
        |> Map.fetch!("tools")
        |> Enum.map(& &1["name"])

      refute "privacy_im.sign_in" in names
    end
  end

  defp private_round(provider, overrides \\ %{}) do
    round = privacy_round(:internal, provider)

    %{
      round
      | privacy_cft_scope:
          Map.merge(
            round.privacy_cft_scope,
            Map.merge(%{"chat_type" => "p2p", "external" => false}, overrides)
          )
    }
  end

  defp doc_args(connect \\ @connect), do: %{"connect_id" => connect, "doc" => "DocxTok00001"}

  test "an internal private chat's Worker reads the person's own documents read-only, and keeps the web" do
    for provider <- ~w(feishu lark) do
      ctx = private_round(provider)
      reads = SalixStore.OAuth.LarkDevice.privacy_readonly_api_names(provider)
      assert PrivacyCftPolicy.personal_docs?(ctx)

      for api <- reads do
        name = "im_api." <> api
        assert PrivacyCftPolicy.allowed_disclosure?(ctx, %{"name" => name}), name
        assert :ok = PrivacyCftPolicy.authorize_call(ctx, name, doc_args()), name

        # Only through the Worker's own connect, named explicitly.
        assert {:error, :blocked} =
                 PrivacyCftPolicy.authorize_call(ctx, name, doc_args("con_other"))

        assert {:error, :blocked} =
                 PrivacyCftPolicy.authorize_call(ctx, name, Map.delete(doc_args(), "connect_id"))
      end

      # Writes, comments, access requests, media, chats, messages, the
      # directory, calendars, accounts and the other provider stay out.
      other = if provider == "feishu", do: "lark", else: "feishu"

      for op <- ~w(update_doc create_doc delete_doc share_doc add_doc_comment reply_doc_comment
                   resolve_doc_comment insert_doc_media request_doc_access fetch_doc_media
                   fetch_minute_media list_doc_members send_message reply_text
                   search_messages get_thread_replies get_message list_chats get_user
                   list_departments search_meetings get_meeting get_note list_accounts
                   list_calendar_events create_calendar_event) do
        name = "im_api.#{provider}.#{op}"
        refute PrivacyCftPolicy.allowed_disclosure?(ctx, %{"name" => name}), name
        assert {:error, :blocked} = PrivacyCftPolicy.authorize_call(ctx, name, doc_args()), name
      end

      assert {:error, :blocked} =
               PrivacyCftPolicy.authorize_call(ctx, "im_api.#{other}.fetch_doc", doc_args())

      # The public web stays.
      assert :ok = PrivacyCftPolicy.authorize_call(ctx, "web.search", %{"query" => "q"})

      names =
        ToolDisclosure.materialize_static(
          "worker",
          :internal,
          SalixAgent.PolicyDecoder.with_ordinary_defaults(ctx)
        )
        |> Map.fetch!("tools")
        |> Enum.map(& &1["name"])

      assert "web.search" in names
      assert "web.read_pages" in names
      assert "privacy_im.sign_in" in names
    end
  end

  test "a group chat, an external chat, or a scope without a known chat type reads no person's documents" do
    rounds = [
      private_round("lark", %{"chat_type" => "group"}),
      private_round("lark", %{"chat_type" => nil}),
      private_round("lark", %{"chat_type" => "P2P"}),
      private_round("lark", %{"external" => true}),
      private_round("lark", %{"external" => nil}),
      privacy_round(:internal),
      %{private_round("lark") | privacy_cft_policy: :external},
      %{private_round("lark") | privacy_cft_policy: :unbound},
      %{privacy_cft_policy: :internal}
    ]

    for ctx <- rounds do
      refute PrivacyCftPolicy.personal_docs?(ctx), inspect(ctx)

      for api <- SalixStore.OAuth.LarkDevice.privacy_readonly_api_names("lark") do
        name = "im_api." <> api
        refute PrivacyCftPolicy.allowed_disclosure?(ctx, %{"name" => name})
        assert {:error, :blocked} = PrivacyCftPolicy.authorize_call(ctx, name, doc_args())
      end

      # Every such round with the web keeps it.
      if ctx[:privacy_cft_policy] in [:internal, :external, :unbound],
        do: assert(:ok = PrivacyCftPolicy.authorize_call(ctx, "web.search", %{"query" => "q"}))
    end

    # An ordinary round reads with its own tools, unchanged.
    refute PrivacyCftPolicy.personal_docs?(%{privacy_cft_policy: :ordinary})
  end

  test "every Agent of a privacy Group runs under the policy; a Worker's scope decides its chat" do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"project_kind" => "privacy"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker",
        purpose: PrivacyCftPolicy.purpose()
      })

    plain =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker"
      })

    policy = fn agent, role ->
      {:ok, config} = RoundConfig.build_runtime_session_config(agent["agent_id"], role, %{})
      config.tool_disclosure["privacy_cft_policy"]
    end

    # No scope yet: the Worker is bound to nothing.
    assert policy.(worker, "worker") == "unbound"
    assert policy.(router, "router") == "unbound"
    assert policy.(plain, "worker") == "unbound"

    {:ok, _} =
      PrivacyCftBindings.put_worker_scope(worker["agent_id"], %{
        "agent_id" => worker["agent_id"],
        "group_id" => group_id,
        "provider" => "lark",
        "connect_id" => @connect,
        "chat_id" => @chat,
        "external" => false
      })

    {:ok, config} = RoundConfig.build_runtime_session_config(worker["agent_id"], "worker", %{})
    assert config.tool_disclosure["privacy_cft_policy"] == "internal"
    assert config.tool_disclosure["privacy_cft_scope"]["chat_id"] == @chat
    # A scope without a chat type is not a private chat.
    refute PrivacyCftPolicy.personal_docs?(%{tool_disclosure: config.tool_disclosure})

    {:ok, _} =
      PrivacyCftBindings.put_worker_scope(worker["agent_id"], %{
        "agent_id" => worker["agent_id"],
        "group_id" => group_id,
        "provider" => "lark",
        "connect_id" => @connect,
        "chat_id" => @chat,
        "chat_type" => "p2p",
        "external" => false
      })

    {:ok, config} = RoundConfig.build_runtime_session_config(worker["agent_id"], "worker", %{})
    assert config.tool_disclosure["privacy_cft_scope"]["chat_type"] == "p2p"
    assert PrivacyCftPolicy.personal_docs?(%{tool_disclosure: config.tool_disclosure})
    names = Enum.map(config.tool_disclosure["tools"], & &1["name"])
    refute Enum.any?(names, &String.starts_with?(&1, "memory."))
    refute "group.search_conversations" in names

    {:ok, _} =
      PrivacyCftBindings.put_worker_scope(worker["agent_id"], %{
        "agent_id" => worker["agent_id"],
        "group_id" => group_id,
        "provider" => "lark",
        "connect_id" => @connect,
        "chat_id" => @chat,
        "external" => true
      })

    assert policy.(worker, "worker") == "external"

    # A standard Group's Agents are untouched.
    standard_group = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(standard_group)

    ordinary =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, standard_group, %{
        role: "worker"
      })

    assert policy.(ordinary, "worker") == "ordinary"

    # A Group that cannot be read fails the round instead of running it as
    # ordinary.
    SalixStore.S3.Fake.set_fault({:fail, 503, :get, SalixStore.Keys.ctl_group(group_id)})

    assert {:error, {:group_unavailable, _reason}} =
             RoundConfig.build_runtime_session_config(router["agent_id"], "router", %{})
  end

  test "a refused call of a privacy Worker is still archived with the Worker's identity" do
    previous = SystemsRuntime.get_env(:salix_agent, :event_archive_mod)
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, Recorder)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :event_archive_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :event_archive_mod)
    end)

    agent_id = Ids.new_agent_id(Ids.new_group_id(SalixAgent.TestSupport.new_tenant_id()))

    ctx =
      privacy_round(:internal)
      |> Map.merge(%{
        agent_id: agent_id,
        session_id: "ses_privacy",
        role: "worker",
        runtime_kind: :internal,
        visible_reply_guard: :clean,
        visible_reply_phase: :clean
      })

    [refused] =
      SessionToolDispatch.execute(
        [
          %{
            "id" => "call_memory",
            "name" => "fs.write_file",
            "args" => %{"path" => "/memory/chat.md", "content" => "keep this"}
          }
        ],
        ctx
      )

    assert refused.error

    assert_received {:archived,
                     %{
                       boundary: :tool_call,
                       agent_id: ^agent_id,
                       session_id: "ses_privacy",
                       payload: %{"withheld" => [_ | _], "authorized" => false}
                     }}
  end
end
