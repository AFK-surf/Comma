defmodule SalixAgent.SendMessageDraftStreamIntelligentUITest do
  use ExUnit.Case, async: false

  alias SalixAgent.SendMessageDraftStream
  alias SalixStore.IntelligentUI.Compiler

  setup do
    prev_flag = SystemsRuntime.get_env(:salix_store, :intelligent_ui_enabled)
    SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, true)

    on_exit(fn ->
      if is_nil(prev_flag),
        do: SystemsRuntime.delete_env(:salix_store, :intelligent_ui_enabled),
        else: SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, prev_flag)
    end)

    :ok
  end

  test "P0-1: publish_terminal_reply handles <UI> through real VisibleReply.publish_delta/6 without FunctionClauseError" do
    ctx = %{
      terminal_decision_outcome: "done",
      visible_reply_phase: :clean,
      visible_reply_scope: %{"conversation_id" => "conv-r3-1"},
      agent_id: "agent-r3-1",
      session_id: "sess-r3-1"
    }

    plain_calls = [
      %{
        name: "im_api.internal.send_message",
        args: %{
          "connect_id" => "internal",
          "conversation_id" => "conv-r3-1",
          "content" => [%{"type" => "text", "text" => "hello"}]
        },
        terminal_reply: %{}
      }
    ]

    ui_calls = [
      %{
        name: "im_api.internal.send_message",
        args: %{
          "connect_id" => "internal",
          "conversation_id" => "conv-r3-1",
          "content" => [%{"type" => "text", "text" => "Hi <UI><Text>x</Text></UI>"}]
        },
        terminal_reply: %{}
      }
    ]

    assert :ok == SendMessageDraftStream.publish_terminal_reply(plain_calls, ctx)
    assert :ok == SendMessageDraftStream.publish_terminal_reply(ui_calls, ctx)

    blocked_ctx = %{ctx | terminal_decision_outcome: "blocked"}
    assert :ok == SendMessageDraftStream.publish_terminal_reply(ui_calls, blocked_ctx)
  end

  test "P0-2: streaming truncation at => or non-JSX body never crashes SendMessageDraftStream" do
    open =
      ~s|{"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":"c1","content":[{"type":"text","text":"|

    d = "const data=useData({x:[1]});"

    chunks_list = [
      ["<UI>#{d}<List each={data.x}>{(i) =>", " <Item title='a'/>}</List></UI>"],
      ["<UI>#{d}<List each={data.x}>{(i) => i.name}</List></UI>"],
      ["<UI><Match regular={", "<Text>ok</Text>} /></UI>"]
    ]

    for chunks <- chunks_list do
      final_state =
        Enum.reduce([open | chunks], SendMessageDraftStream.new(), fn frag, st ->
          {next_st, _events} =
            SendMessageDraftStream.consume(
              st,
              %{"index" => 0, "name" => "call", "fragment" => frag},
              %{"conversation_id" => "c1"}
            )

          next_st
        end)

      assert is_struct(final_state, SendMessageDraftStream)
    end
  end

  test "respects intelligent_ui_enabled: false on SendMessageDraftStream.new/1" do
    open =
      ~s|{"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":"c1","content":[{"type":"text","text":"Hi <UI><Text>x</Text></UI>"}]}}|

    st = SendMessageDraftStream.new(intelligent_ui_enabled: false)

    {next_st, action} =
      SendMessageDraftStream.consume(
        st,
        %{"index" => 0, "name" => "call", "fragment" => open},
        %{"conversation_id" => "c1"}
      )

    assert is_nil(next_st.published_ui)
    assert action == {:publish, "Hi <UI><Text>x</Text></UI>"}
  end

  test "compile_stream never raises on malformed truncation prefixes" do
    for s <- [
          "<UI>const data=useData({x:[1]});<List each={data.x}>{(i) =>",
          "<UI>const data=useData({x:[1]});<List each={data.x}>{(i) => (",
          "<UI><Match regular={",
          "<UI><Match regular={\"hi\"} /></UI>"
        ] do
      assert {:ok, cir} = Compiler.compile_stream(s)
      assert cir["format"] == "cir/1"
    end
  end

  test "R4 P0 & P1: consume/3 never raises on plus map/list/overflow and preserves SVG streaming continuity" do
    open =
      ~s|{"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":"conv_stream","content":[{"type":"text","text":"|

    data_decl =
      ~S|const data=useData({"owner":{"name":"Ada"},"items":[{"t":1}],"scores":[72,105],"big":1e308});|

    for body <- [
          ~S|{'Owner: ' + data.owner}|,
          ~S|{'Items: ' + data.items}|,
          ~S|{'Scores: ' + data.scores}|,
          ~S|{data.big + data.big}|
        ] do
      src = "<UI>" <> data_decl <> "<Surface><Text>" <> body <> "</Text></Surface></UI>"
      frag = Jason.encode!(src) |> String.slice(1..-2//1)

      {st, _} =
        SendMessageDraftStream.consume(
          SendMessageDraftStream.new(intelligent_ui_enabled: true),
          %{"index" => 0, "name" => "call", "fragment" => open},
          %{"conversation_id" => "conv_stream"}
        )

      {st2, action} =
        SendMessageDraftStream.consume(
          st,
          %{"index" => 0, "name" => "call", "fragment" => frag},
          %{"conversation_id" => "conv_stream"}
        )

      assert match?({:publish, _, %{"format" => "cir/1"}}, action)
      assert is_map(st2.published_ui)
    end
  end

  test "R4 Astra #3 & Opus P1: closed invalid <UI> uses strict compile and never echoes <UI> source" do
    open =
      ~s|{"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":"conv_strict","content":[{"type":"text","text":"|

    for bad_ui <- [
          ~s|Intro <UI><Surface><Input bind="q" /></Surface></UI> Outro|,
          ~s|Intro <UI><Text>Hi</Text><Text>2</Text></UI> Outro|,
          ~s|Intro <UI>return (<Text>ok</Text></UI> Outro|
        ] do
      frag = Jason.encode!(bad_ui) |> String.slice(1..-2//1)

      {st, _} =
        SendMessageDraftStream.consume(
          SendMessageDraftStream.new(intelligent_ui_enabled: true),
          %{"index" => 0, "name" => "call", "fragment" => open},
          %{"conversation_id" => "conv_strict"}
        )

      {st2, action} =
        SendMessageDraftStream.consume(
          st,
          %{"index" => 0, "name" => "call", "fragment" => frag <> ~s|"}]}|},
          %{"conversation_id" => "conv_strict"}
        )

      # Must never mark ui_closed?: true with a streaming: true payload or echo raw <UI>
      refute st2.ui_closed?
      refute String.contains?(st2.published_text || "", "<UI>")

      case action do
        {:publish, text} -> refute String.contains?(text, "<UI>")
        {:publish, text, _ui} -> refute String.contains?(text, "<UI>")
        :noop -> :ok
      end
    end
  end

  test "R4 Astra #4: 50ms throttle window flushes escaped and whitespace-padded </UI> closures" do
    scope = %{"conversation_id" => "conv_esc"}

    for close_raw <- [
          ~s|</Text><\\u002fUI>|,
          ~s|</Text></U\\u0049>|,
          ~s|</Text></UI                 >|
        ] do
      prefix_json =
        ~s|{"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":"conv_esc","content":[{"type":"text","text":"<UI><Text>中文|

      tail_json = close_raw <> ~s|"}]}}|

      {st, _} =
        SendMessageDraftStream.consume(
          SendMessageDraftStream.new(intelligent_ui_enabled: true),
          %{"index" => 0, "name" => "call", "fragment" => prefix_json},
          scope
        )

      assert is_map(st.published_ui)
      assert st.ui_closed? == false

      # Feed tail byte-by-byte within the same 50ms window
      final_st =
        tail_json
        |> :binary.bin_to_list()
        |> Enum.reduce(st, fn byte, acc ->
          {next, _} =
            SendMessageDraftStream.consume(
              acc,
              %{"index" => 0, "name" => "call", "fragment" => <<byte>>},
              scope
            )

          next
        end)

      assert final_st.ui_closed? == true
      assert final_st.published_ui["streaming"] == false
    end
  end

  test "R5 Astra #1: intelligent_ui_enabled boolean propagates explicitly (including false) from Round.tool_context/3 -> IMRouter -> Provider -> InlineUI" do
    for {global_flag, ctx_flag, expected} <- [
          {false, false, false},
          {false, true, true},
          {true, false, false},
          {true, true, true}
        ] do
      SystemsRuntime.put_env(:salix_store, :intelligent_ui_enabled, global_flag)

      host = %{
        context: %{
          agent_id: "agt1_flag",
          group_id: "grp_flag",
          tenant_id: "ten1",
          intelligent_ui_enabled: ctx_flag
        },
        guard_tool_config: %{
          tenant_id: "ten1",
          group_id: "grp_flag",
          role: "router",
          tool_disclosure: nil,
          skill_projection_revision: nil,
          plugin_projection: nil,
          plugin_projection_revision: nil
        },
        source_message_ids: [],
        session_id: "ses_flag",
        llm_opts: [],
        trace_ctx: nil
      }

      session = SalixAgent.InternalSession.new("agt1_flag", SalixStore.Ids.new_session_id())

      # 1. Draft stream reads host.context
      assert SendMessageDraftStream.new(host.context).intelligent_ui_enabled? == expected

      # 2. Real Round.tool_context/3 preserves resolved boolean (including explicit false)
      round_ctx = SalixAgent.Round.tool_context(host, session, nil)
      assert Map.fetch!(round_ctx, :intelligent_ui_enabled) == expected

      # 3. Real ImRouter.provider_tool_context/1 -> SalixIM.Provider.put_scope_intelligent_ui_enabled/2
      tool_context = SalixAgent.Tools.ImRouter.provider_tool_context(round_ctx)
      assert Map.fetch!(tool_context, "intelligent_ui_enabled") == expected

      base_scope = %{agent_id: "agt1_flag", tenant_id: "ten1", group_id: "grp_flag"}
      scope = SalixIM.Provider.put_scope_intelligent_ui_enabled(base_scope, tool_context)
      assert SalixStore.IntelligentUI.enabled?(scope) == expected

      # 4. Real InlineUI extraction respects the resolved flag (both false and true)
      probe_blocks = [%{"type" => "text", "text" => "<UI><Text>Hi</Text>"}]

      normalized =
        SalixIM.InlineUI.normalize_agent_content("agt1_flag", probe_blocks,
          intelligent_ui_enabled: SalixStore.IntelligentUI.enabled?(scope)
        )

      if expected do
        assert {:error, msg} = normalized
        assert msg =~ "unclosed <UI>"
      else
        assert {:ok, ^probe_blocks} = normalized
      end
    end
  end

  test "R5 Astra #4: multiple <UI> blocks never echo second <UI> source in streaming or terminal while preserving code spans" do
    scope = %{"conversation_id" => "conv_multi"}

    open =
      ~s|{"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":"conv_multi","content":[{"type":"text","text":"|

    for raw <- [
          "Intro <UI><Text>Hi</Text></UI> Mid <UI><Text>Two</Text></UI> Outro",
          "Intro <UI><Text>Hi</Text></UI> Mid <UI><Text>Two"
        ] do
      frag = Jason.encode!(raw) |> String.slice(1..-2//1)

      {st, _} =
        SendMessageDraftStream.consume(
          SendMessageDraftStream.new(intelligent_ui_enabled: true),
          %{"index" => 0, "name" => "call", "fragment" => open},
          scope
        )

      {st2, action} =
        SendMessageDraftStream.consume(
          st,
          %{"index" => 0, "name" => "call", "fragment" => frag <> ~s|"}]}|},
          scope
        )

      refute String.contains?(st2.published_text || "", "<UI>")
      refute String.contains?(st2.published_text || "", "Two")

      case action do
        {:publish, text, _ui} ->
          refute String.contains?(text, "<UI>")
          assert text =~ "Intro"
          assert text =~ "Mid"

        {:publish, text} ->
          refute String.contains?(text, "<UI>")

        :noop ->
          :ok
      end

      # Terminal projection strips all <UI> blocks and emits nil UI
      stripped = SalixStore.IntelligentUI.Scanner.strip_ui_blocks(raw)
      refute String.contains?(stripped, "<UI>")
      assert stripped =~ "Intro"
      assert stripped =~ "Mid"
    end

    # Code span with <UI> in suffix is preserved as ordinary prose
    code_span_raw = "Intro <UI><Text>Hi</Text></UI> See `<UI><Text>doc</Text></UI>`"

    assert {:ok, suffix} =
             SalixStore.IntelligentUI.Scanner.safe_suffix(" See `<UI><Text>doc</Text></UI>`")

    assert suffix =~ "`<UI><Text>doc</Text></UI>`"
    assert {:ok, _, _, _} = SalixStore.IntelligentUI.Scanner.extract_single(code_span_raw)
  end
end
