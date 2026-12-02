defmodule SalixLlm.AnthropicThinkingReplayTest do
  @moduledoc """
  Extended-thinking round trip: an assistant turn's `thinking` /
  `redacted_thinking` blocks are journaled verbatim on the way in and replayed
  unchanged on the way out.

  The API requires them back unmodified on the turn that made a tool call —
  dropping or editing them breaks the turn, and stripping them can trigger
  ordering/signature 400s — so a signature that survives capture but not replay
  is the same defect as not capturing it.
  """
  use SystemsClock.Case, async: true

  alias SalixLlm.{Convert, Stream}

  @model "claude-opus-4-8"

  defp thinking_block(text \\ "step one", signature \\ "sig-abc") do
    %{"type" => "thinking", "thinking" => text, "signature" => signature}
  end

  describe "capture" do
    test "a blocking tool_use turn journals its thinking blocks verbatim" do
      resp = %{
        "content" => [
          thinking_block(),
          %{"type" => "redacted_thinking", "data" => "encrypted-blob"},
          %{"type" => "text", "text" => "calling echo"},
          %{"type" => "tool_use", "id" => "t1", "name" => "echo", "input" => %{"text" => "hi"}}
        ],
        "stop_reason" => "tool_use"
      }

      assert {:assistant, "calling echo", [%{id: "t1"}], provider_meta} =
               Convert.parse_response(resp)

      assert provider_meta["anthropic_thinking"] == [
               thinking_block(),
               %{"type" => "redacted_thinking", "data" => "encrypted-blob"}
             ]
    end

    test "a final turn journals its thinking too — the round replays it next" do
      resp = %{
        "content" => [thinking_block(), %{"type" => "text", "text" => "done"}],
        "stop_reason" => "end_turn"
      }

      assert {:final, "done", provider_meta, %{}} = Convert.parse_response(resp)
      assert provider_meta["anthropic_thinking"] == [thinking_block()]
    end

    test "a turn without thinking keeps the plain result shapes" do
      assert {:final, "done"} =
               Convert.parse_response(%{
                 "content" => [%{"type" => "text", "text" => "done"}],
                 "stop_reason" => "end_turn"
               })

      assert {:assistant, "", [%{id: "t1"}]} =
               Convert.parse_response(%{
                 "content" => [
                   %{"type" => "tool_use", "id" => "t1", "name" => "e", "input" => %{}}
                 ],
                 "stop_reason" => "tool_use"
               })
    end

    test "a streamed turn accumulates thinking text and its signature" do
      body = """
      data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}

      data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"step "}}

      data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"one"}}

      data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig-abc"}}

      data: {"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"encrypted-blob"}}

      data: {"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}

      data: {"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"done"}}

      data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}
      """

      assert {:final, "done", provider_meta, %{}} = Stream.decode(body)

      assert provider_meta["anthropic_thinking"] == [
               thinking_block(),
               %{"type" => "redacted_thinking", "data" => "encrypted-blob"}
             ]
    end

    test "a delta for a block that never started is dropped, not raised" do
      body =
        ~s(data: {"type":"content_block_delta","index":7,) <>
          ~s("delta":{"type":"signature_delta","signature":"orphan"}}\n)

      assert {:final, ""} = Stream.decode(body)
    end
  end

  describe "replay" do
    defp journaled_turn(extra \\ %{}) do
      {meta, extra} = Map.pop(extra, :provider_meta)

      Map.merge(
        %{
          role: "assistant",
          content: "calling echo",
          model: @model,
          tool_calls: [%{"id" => "t1", "name" => "echo", "args" => %{"text" => "hi"}}],
          provider_meta:
            meta ||
              %{
                "anthropic_thinking" => [thinking_block()],
                "anthropic_thinking_model" => @model
              }
        },
        extra
      )
    end

    test "thinking replays unchanged, ahead of the text and tool_use blocks" do
      {_system, [assistant]} = Convert.to_anthropic([journaled_turn()], @model)

      assert %{"role" => "assistant", "content" => blocks} = assistant

      assert [
               %{"type" => "thinking", "thinking" => "step one", "signature" => "sig-abc"},
               %{"type" => "text", "text" => "calling echo"},
               %{"type" => "tool_use", "id" => "t1", "name" => "echo"}
             ] = blocks
    end

    test "a turn from another model replays without its thinking" do
      {_system, [assistant]} = Convert.to_anthropic([journaled_turn()], "claude-sonnet-5")

      assert %{"content" => blocks} = assistant
      refute Enum.any?(blocks, &(&1["type"] == "thinking"))
      assert [%{"type" => "text"}, %{"type" => "tool_use"}] = blocks
    end

    test "an alias request keeps its thinking even though the response resolved it" do
      # Aliases resolve to a concrete snapshot id server-side, so the response
      # reports a different model string than the request sent. Comparing that
      # against the next request's configured alias would strip the signed
      # blocks on every round — the exact breakage this journaling prevents.
      alias_id = "claude-opus-4-5"
      resolved = "claude-opus-4-5-20251101"

      resp = %{
        "model" => resolved,
        "content" => [
          thinking_block(),
          %{"type" => "tool_use", "id" => "t1", "name" => "echo", "input" => %{"text" => "hi"}}
        ],
        "stop_reason" => "tool_use"
      }

      {:assistant, text, calls, provider_meta} = Convert.parse_response(resp, alias_id)
      assert provider_meta["anthropic_thinking_model"] == alias_id

      # The round persists the provider-reported model on the message; replay
      # must not be decided by it.
      journaled = %{
        role: "assistant",
        content: text,
        model: resolved,
        tool_calls: Enum.map(calls, &%{"id" => &1.id, "name" => &1.name, "args" => &1.args}),
        provider_meta: provider_meta
      }

      {_system, [assistant]} = Convert.to_anthropic([journaled], alias_id)

      assert [
               %{"type" => "thinking", "signature" => "sig-abc"},
               %{"type" => "tool_use", "id" => "t1"}
             ] = assistant["content"]
    end

    test "a journal without a recorded request model replays permissively" do
      # A wrongly withheld block fails the turn; a genuinely foreign one is
      # dropped server-side. With no evidence of a switch, replay.
      turn = journaled_turn(%{provider_meta: %{"anthropic_thinking" => [thinking_block()]}})

      {_system, [assistant]} = Convert.to_anthropic([turn], @model)
      assert [%{"type" => "thinking"} | _] = assistant["content"]
    end

    test "a request with no configured model replays journaled thinking" do
      {_system, [assistant]} = Convert.to_anthropic([journaled_turn()], nil)
      assert [%{"type" => "thinking"} | _] = assistant["content"]
    end

    test "a compaction-pruned tool call takes its tool_use block with it" do
      # Compaction drops tool calls whose results are gone. Because the turn is
      # rebuilt from `tool_calls` rather than replayed whole, the pruning holds
      # and no orphaned tool_use survives to 400 the request.
      turn = journaled_turn(%{tool_calls: []})

      {_system, [assistant]} = Convert.to_anthropic([turn], @model)

      assert [%{"type" => "thinking"}, %{"type" => "text", "text" => "calling echo"}] =
               assistant["content"]
    end

    test "a turn with only thinking and no answer is still dropped" do
      turn = journaled_turn(%{content: "", tool_calls: []})

      assert {_system, []} = Convert.to_anthropic([turn], @model)
    end

    test "non-block junk in the journal never reaches the request" do
      turn =
        journaled_turn(%{provider_meta: %{"anthropic_thinking" => ["nope", %{"type" => "x"}]}})

      {_system, [assistant]} = Convert.to_anthropic([turn], @model)
      assert [%{"type" => "text"}, %{"type" => "tool_use"}] = assistant["content"]
    end

    test "a full round trip survives capture and replay byte-for-byte" do
      resp = %{
        "content" => [
          thinking_block(),
          %{"type" => "text", "text" => "calling echo"},
          %{"type" => "tool_use", "id" => "t1", "name" => "echo", "input" => %{"text" => "hi"}}
        ],
        "stop_reason" => "tool_use"
      }

      {:assistant, text, calls, provider_meta} = Convert.parse_response(resp, @model)

      journaled = %{
        role: "assistant",
        content: text,
        model: @model,
        tool_calls: Enum.map(calls, &%{"id" => &1.id, "name" => &1.name, "args" => &1.args}),
        provider_meta: provider_meta
      }

      {_system, [assistant]} = Convert.to_anthropic([journaled], @model)

      assert assistant["content"] == resp["content"]
    end
  end

  describe "vertex thinking signature 400 recovery" do
    @vertex_base "https://gateway.ai.cloudflare.com/v1/acct/gw/google-vertex-ai/v1/projects/p/locations/global"

    defp sig_400_body do
      JSON.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" =>
            "messages.1.content.0: Invalid `signature` in `thinking` block: Content before this block differs from when it was created."
        }
      })
    end

    defp sse_stream_reply(text, thinking_sig \\ "fresh-sig") do
      [
        ~s(data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n),
        ~s(data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"fresh"}}\n\n),
        ~s(data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"#{thinking_sig}"}}\n\n),
        ~s(data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n),
        ~s(data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"#{text}"}}\n\n),
        ~s(data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}\n\n)
      ]
    end

    defp fake_stream_transport(responses) do
      {:ok, agent} = Agent.start_link(fn -> %{requests: [], responses: responses} end)

      transport = fn url, opts ->
        {status, chunks} =
          Agent.get_and_update(agent, fn state ->
            body = JSON.decode!(opts[:body])
            [next | rest] = state.responses
            {next, %{requests: state.requests ++ [{url, body}], responses: rest}}
          end)

        into = opts[:into]
        resp = %Req.Response{status: status, headers: %{}, body: ""}

        final_resp =
          Enum.reduce(chunks, resp, fn chunk, acc ->
            {:cont, {nil, next_resp}} = into.({:data, chunk}, {nil, acc})
            next_resp
          end)

        {:ok, final_resp}
      end

      {agent, transport}
    end

    defp vertex_history do
      [
        %{id: 1, role: "system", content: "updated system prompt"},
        %{id: 2, role: "user", content: "hello"},
        %{
          id: 3,
          role: "assistant",
          content: "calling tool",
          tool_calls: [%{"id" => "t1", "name" => "echo", "args" => %{"text" => "hi"}}],
          provider_meta: %{
            "anthropic_thinking" => [
              thinking_block("stale", "stale-sig"),
              %{"type" => "redacted_thinking", "data" => "stale-enc"}
            ],
            "anthropic_thinking_model" => "claude-sonnet-5-5"
          }
        },
        %{id: 4, role: "tool", tool_call_id: "t1", content: "ok"},
        %{id: 5, role: "user", content: "continue"}
      ]
    end

    test "Vertex AI streaming recovers once by stripping stale thinking and notifies boundary" do
      {agent, transport} =
        fake_stream_transport([
          {400, [sig_400_body()]},
          {200, sse_stream_reply("recovered answer")}
        ])

      test_pid = self()
      deltas = Agent.start_link(fn -> [] end) |> elem(1)

      opts = %{
        "protocol" => "anthropic",
        "model" => "claude-sonnet-5-5",
        "base_url" => @vertex_base,
        "api_key" => "cf-key",
        "thinking" => %{"type" => "adaptive"},
        "transport" => transport,
        "on_thinking_replay_invalidated" => fn boundary ->
          send(test_pid, {:invalidated, boundary})
        end
      }

      assert {:final, "recovered answer", provider_meta, _trace} =
               SalixLlm.Http.complete_stream(
                 "anthropic",
                 vertex_history(),
                 [
                   %{
                     "name" => "echo",
                     "description" => "echo",
                     "input_schema" => %{"type" => "object"}
                   }
                 ],
                 fn chunk -> Agent.update(deltas, &(&1 ++ [chunk])) end,
                 opts
               )

      assert_received {:invalidated, 3}
      assert Agent.get(deltas, & &1) == ["recovered answer"]

      assert [%{"type" => "thinking", "signature" => "fresh-sig"}] =
               provider_meta["anthropic_thinking"]

      [{url1, body1}, {url2, body2}] = Agent.get(agent, & &1.requests)
      assert url1 == url2
      assert body1["system"] == body2["system"]
      assert body1["tools"] == body2["tools"]

      # First attempt carried replayed thinking + redacted_thinking; retry stripped both while keeping text/tool_use.
      [_, asst1 | _] = body1["messages"]

      assert [
               %{"type" => "thinking"},
               %{"type" => "redacted_thinking"},
               %{"type" => "text"},
               %{"type" => "tool_use"}
             ] = asst1["content"]

      [_, asst2 | _] = body2["messages"]

      assert [
               %{"type" => "text", "text" => "calling tool"},
               %{"type" => "tool_use", "id" => "t1"}
             ] = asst2["content"]
    end

    test "pre-encoded Vertex AI request also strips replayed thinking once and notifies :all" do
      {agent, transport} =
        fake_stream_transport([
          {400, [sig_400_body()]},
          {200, sse_stream_reply("pre-encoded ok")}
        ])

      test_pid = self()

      opts = %{
        "protocol" => "anthropic",
        "model" => "claude-sonnet-5-5",
        "base_url" => @vertex_base,
        "api_key" => "cf-key",
        "transport" => transport,
        "on_thinking_replay_invalidated" => fn boundary ->
          send(test_pid, {:invalidated, boundary})
        end
      }

      cfg = SalixLlm.ProviderConfig.resolve(opts)
      raw = SalixVerifiedKernel.Provider.body("anthropic", cfg, vertex_history(), [], "stream")

      assert {:final, "pre-encoded ok", _pm, _trace} =
               SalixLlm.Http.complete_stream(
                 "anthropic",
                 {:encoded_provider_request, "anthropic", raw},
                 [],
                 fn _ -> :ok end,
                 opts
               )

      assert_received {:invalidated, :all}
      [{_, body1}, {_, body2}] = Agent.get(agent, & &1.requests)
      assert body1["system"] == body2["system"]
      [_, asst2 | _] = body2["messages"]

      assert [
               %{"type" => "text", "text" => "calling tool"},
               %{"type" => "tool_use", "id" => "t1"}
             ] = asst2["content"]
    end

    test "ordinary 400, second 400, non-Vertex, and no-thinking requests do not retry" do
      # 1. Ordinary 400
      ordinary_400 =
        JSON.encode!(%{
          "type" => "error",
          "error" => %{"type" => "invalid_request_error", "message" => "invalid max_tokens"}
        })

      {agent1, t1} = fake_stream_transport([{400, [ordinary_400]}])

      assert {:error, %{"status" => 400, "retryable" => false}} =
               SalixLlm.Http.complete_stream(
                 "anthropic",
                 vertex_history(),
                 [],
                 fn _ -> :ok end,
                 %{
                   "protocol" => "anthropic",
                   "model" => "claude-sonnet-5-5",
                   "base_url" => @vertex_base,
                   "transport" => t1
                 }
               )

      assert length(Agent.get(agent1, & &1.requests)) == 1

      # 2. Second consecutive thinking_signature_invalid 400 stops after 1 retry
      {agent2, t2} = fake_stream_transport([{400, [sig_400_body()]}, {400, [sig_400_body()]}])

      assert {:error, %{"status" => 400, "reason" => "thinking_signature_invalid"}} =
               SalixLlm.Http.complete_stream(
                 "anthropic",
                 vertex_history(),
                 [],
                 fn _ -> :ok end,
                 %{
                   "protocol" => "anthropic",
                   "model" => "claude-sonnet-5-5",
                   "base_url" => @vertex_base,
                   "transport" => t2
                 }
               )

      assert length(Agent.get(agent2, & &1.requests)) == 2

      # 3. Request with no replayed thinking does not retry
      {agent3, t3} = fake_stream_transport([{400, [sig_400_body()]}])

      assert {:error, %{"status" => 400, "reason" => "thinking_signature_invalid"}} =
               SalixLlm.Http.complete_stream(
                 "anthropic",
                 [%{id: 1, role: "user", content: "hi"}],
                 [],
                 fn _ -> :ok end,
                 %{
                   "protocol" => "anthropic",
                   "model" => "claude-sonnet-5-5",
                   "base_url" => @vertex_base,
                   "transport" => t3
                 }
               )

      assert length(Agent.get(agent3, & &1.requests)) == 1

      # 4. Off Vertex AI does not retry
      {agent4, t4} = fake_stream_transport([{400, [sig_400_body()]}])

      assert {:error, %{"status" => 400, "reason" => "thinking_signature_invalid"}} =
               SalixLlm.Http.complete_stream(
                 "anthropic",
                 vertex_history(),
                 [],
                 fn _ -> :ok end,
                 %{
                   "protocol" => "anthropic",
                   "model" => "claude-sonnet-5-5",
                   "base_url" => "https://api.anthropic.com",
                   "transport" => t4
                 }
               )

      assert length(Agent.get(agent4, & &1.requests)) == 1

      # 5. Pre-encoded Vertex AI body with no thinking blocks does not retry on 400
      {agent5, t5} = fake_stream_transport([{400, [sig_400_body()]}])

      opts5 = %{
        "protocol" => "anthropic",
        "model" => "claude-sonnet-5-5",
        "base_url" => @vertex_base,
        "transport" => t5
      }

      plain_raw =
        SalixVerifiedKernel.Provider.body(
          "anthropic",
          SalixLlm.ProviderConfig.resolve(opts5),
          [%{id: 1, role: "user", content: "hi"}],
          [],
          "stream"
        )

      assert {:error, %{"status" => 400, "reason" => "thinking_signature_invalid"}} =
               SalixLlm.Http.complete_stream(
                 "anthropic",
                 {:encoded_provider_request, "anthropic", plain_raw},
                 [],
                 fn _ -> :ok end,
                 opts5
               )

      assert length(Agent.get(agent5, & &1.requests)) == 1
    end

    test "Vertex AI blocking complete also recovers once on thinking signature 400" do
      {:ok, agent} = Agent.start_link(fn -> [] end)

      transport = fn _url, opts ->
        count =
          Agent.get_and_update(agent, fn reqs ->
            {length(reqs), reqs ++ [JSON.decode!(opts[:body])]}
          end)

        if count == 0 do
          {:ok, %Req.Response{status: 400, headers: %{}, body: sig_400_body()}}
        else
          {:ok,
           %Req.Response{
             status: 200,
             headers: %{},
             body:
               JSON.encode!(%{
                 "content" => [%{"type" => "text", "text" => "blocking ok"}],
                 "stop_reason" => "end_turn"
               })
           }}
        end
      end

      assert {:final, "blocking ok"} =
               SalixLlm.Http.complete(
                 "anthropic",
                 vertex_history(),
                 [],
                 %{
                   "protocol" => "anthropic",
                   "model" => "claude-sonnet-5-5",
                   "base_url" => @vertex_base,
                   "transport" => transport
                 }
               )

      [body1, body2] = Agent.get(agent, & &1)
      [_, asst1 | _] = body1["messages"]
      [_, asst2 | _] = body2["messages"]
      assert Enum.any?(asst1["content"], &(&1["type"] == "thinking"))
      refute Enum.any?(asst2["content"], &(&1["type"] in ["thinking", "redacted_thinking"]))
    end
  end
end
