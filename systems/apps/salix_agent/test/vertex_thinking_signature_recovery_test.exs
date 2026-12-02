defmodule SalixAgent.VertexThinkingSignatureRecoveryTest do
  @moduledoc """
  End-to-end Vertex AI Anthropic thinking-signature 400 recovery across rounds
  of one active turn through `InternalSessionActor`, `Round`, `AccountPool`,
  and `SalixLlm.Provider`.

  Simulates a mid-turn system prompt change (e.g., rolling deploy) while an
  unacknowledged assistant message still carries replayed `thinking` and
  `redacted_thinking` blocks:
  - Round 1 gets Vertex HTTP 400 (`Invalid signature in thinking block`),
    rebuilds once on the same account without the stale thinking blocks, and
    succeeds with a tool call plus fresh thinking (no failure reply, no
    duplicate tool execution).
  - Round 2 (tool-result continuation in the same turn) remembers the
    invalidated boundary, omitting the stale thinking while replaying Round 1's
    fresh thinking on its very first attempt without hitting 400 again.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{AccountPool, InternalSession, InternalSessionFleet, InternalSessionStore}

  @session "ses1_0000000000000000977"
  @vertex_endpoint "https://gateway.ai.cloudflare.com/v1/acct/gw/google-vertex-ai/v1/projects/p/locations/global"

  defmodule Metering do
    @moduledoc false
    @behaviour SalixAgent.LLMMetering
    @impl true
    def before_llm_call(_fact), do: :ok
    @impl true
    def after_llm_call(_fact), do: :ok
  end

  defmodule Resolver do
    @moduledoc false
    def resolve(_agent_id), do: {:ok, SystemsRuntime.PersistentTerm.get({__MODULE__, :route})}
  end

  defmodule NoKnowledge do
    @moduledoc false
    def retrieve(_agent_id, _question, _context), do: {:ok, []}
  end

  setup do
    settings = [
      {:salix_store, :s3_backend},
      {:salix_agent, :llm},
      {:salix_agent, :llm_metering_mod},
      {:salix_agent, :llm_resolver},
      {:salix_agent, :project_knowledge_provider_mod},
      {:req, :default_options}
    ]

    previous = for {app, key} <- settings, do: {app, key, SystemsRuntime.fetch_env(app, key)}

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.PersistentTerm.erase({Resolver, :route})

      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> SystemsRuntime.put_env(app, key, value)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixLlm.Provider)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Metering)
    SystemsRuntime.put_env(:salix_agent, :llm_resolver, Resolver)
    SystemsRuntime.put_env(:salix_agent, :project_knowledge_provider_mod, NoKnowledge)

    agent = SalixAgent.TestSupport.new_agent_id()
    group_id = SalixStore.Ids.group_id_from_agent!(agent)
    tenant = SalixStore.Ids.tenant_id_from_group!(group_id)

    SalixAgent.TestSupport.create_control_agent!(agent, %{
      tenant_id: tenant,
      group_id: group_id,
      role: "worker"
    })

    {:ok, profile} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "name" => "Vertex via CF",
        "protocol" => "anthropic",
        "base_url" => @vertex_endpoint,
        "models" => ["claude-sonnet-5-5"],
        "api_key" => "cf-aig-test-token"
      })

    {:ok, route} =
      AccountPool.resolve_config(
        %{
          "catalog_model" => "claude-sonnet-5-5",
          "profile_id" => profile["id"],
          "allow_paid" => true,
          "credential_scope" => "tenant"
        },
        tenant
      )

    SystemsRuntime.PersistentTerm.put({Resolver, :route}, route)

    # Seed an active turn (last_ack_message_id = 1) with an unacknowledged
    # assistant turn (id = 2) carrying replayed thinking + redacted_thinking,
    # its tool result (id = 3), and an updated system prompt snapshot (simulating
    # a rolling deploy mid-turn).
    {:ok, _} =
      SalixAgent.TestSupport.SessionFixture.commit(agent, @session, [
        %{
          "type" => "session_created",
          "session_id" => @session,
          "platform" => "internal",
          "title" => "Vertex recovery"
        },
        %{
          "type" => "system_prompt_snapshot",
          "session_id" => @session,
          "system_prompt" => "deployed prompt v2"
        },
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => @session,
          "message_id" => 1,
          "content" => "initial question"
        },
        %{"type" => "ack", "session_id" => @session, "last_ack_message_id" => 1},
        %{
          "type" => "assistant",
          "session_id" => @session,
          "message_id" => 2,
          "content" => "checking initial state",
          "tool_calls" => [
            %{"id" => "tc-before-deploy", "name" => "probe", "args" => %{"step" => 0}}
          ],
          "provider_meta" => %{
            "anthropic_thinking" => [
              %{
                "type" => "thinking",
                "thinking" => "stale thoughts from previous pod",
                "signature" => "sig-stale-before-deploy"
              },
              %{"type" => "redacted_thinking", "data" => "stale-redacted"}
            ],
            "anthropic_thinking_model" => "claude-sonnet-5-5"
          }
        },
        %{
          "type" => "tool_result",
          "session_id" => @session,
          "message_id" => 3,
          "tool_call_id" => "tc-before-deploy",
          "tool_name" => "probe",
          "content" => "ok"
        }
      ])

    {:ok, agent: agent, tenant: tenant}
  end

  test "recovers from Vertex thinking signature 400 and preserves boundary across tool rounds", %{
    agent: agent
  } do
    test_pid = self()
    {:ok, log} = Agent.start_link(fn -> [] end)

    sig_400 =
      Jason.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" =>
            "messages.1.content.0: Invalid `signature` in `thinking` block: Content before this block differs from when it was created."
        }
      })

    adapter = fn request ->
      body = request.body |> IO.iodata_to_binary() |> Jason.decode!()

      call_idx =
        Agent.get_and_update(log, fn reqs ->
          entry = %{
            url: URI.to_string(request.url),
            headers: request.headers,
            body: body
          }

          {length(reqs), reqs ++ [entry]}
        end)

      case call_idx do
        0 ->
          # Round 1, attempt 1: Vertex rejects the stale replayed thinking signature.
          stream_response(request, 400, [sig_400])

        1 ->
          # Round 1, single recovery retry: succeeds with fresh thinking + a real tool call.
          stream_response(
            request,
            200,
            sse_tool_use(
              "sig-fresh-round-1",
              "tc-after-recovery",
              "call",
              %{"tool" => "help", "params" => %{"tool" => "fs.read_file"}}
            )
          )

        2 ->
          # Round 2 (tool result follow-up): succeeds on the very first attempt with end_turn.
          resp =
            stream_response(
              request,
              200,
              sse_tool_use(
                "sig-fresh-round-2",
                "tc-end-turn",
                "end_turn",
                %{"outcome" => "done"}
              )
            )

          send(test_pid, :round_2_responded)
          resp

        other ->
          flunk(
            "unexpected extra request ##{other}, tail=#{inspect(Enum.take(body["messages"], -3))}"
          )
      end
    end

    Req.default_options(adapter: adapter, retry: false)

    # Wake the real session actor: Round 1 recovers from Vertex 400, runs the
    # tool once, and Round 2 finishes the turn with the remembered boundary.
    assert :ok = InternalSessionFleet.wake(agent, @session)
    settle_receive(:round_2_responded)

    settle_until(fn ->
      case InternalSessionStore.read(agent, @session) do
        {:ok, session} -> InternalSession.get(session, :status) == :idle
        _ -> false
      end
    end)

    requests = Agent.get(log, & &1)
    assert length(requests) == 3

    [req1, req2, req3] = requests
    assert req1.url == req2.url
    assert req2.url == req3.url
    assert req1.url =~ "/publishers/anthropic/models/claude-sonnet-5-5:streamRawPredict"

    # Attempt 1 sent the stale thinking block from message id 2.
    assert has_signature?(req1.body, "sig-stale-before-deploy")

    # Attempt 2 (recovery retry in Round 1) stripped stale thinking and redacted_thinking,
    # keeping system prompt, tools, and assistant text intact.
    refute has_signature?(req2.body, "sig-stale-before-deploy")
    refute has_thinking_type?(req2.body, "redacted_thinking")
    assert req2.body["system"] == req1.body["system"]
    assert req2.body["tools"] == req1.body["tools"]

    # Round 2 (Attempt 3) STILL strips stale thinking from message id 2,
    # while replaying Round 1's newly generated thinking (id > boundary)!
    refute has_signature?(req3.body, "sig-stale-before-deploy")
    refute has_thinking_type?(req3.body, "redacted_thinking")
    assert has_signature?(req3.body, "sig-fresh-round-1")

    # Verify the session transcript contains the tool result exactly once and no failure notice.
    {:ok, session} = InternalSessionStore.read(agent, @session)
    messages = InternalSession.get(session, :messages)

    tool_results =
      Enum.filter(messages, fn msg ->
        msg[:role] == "tool" and msg[:tool_call_id] == "tc-after-recovery"
      end)

    assert length(tool_results) == 1
  end

  test "direct pre-encoded Vertex route recovers once and preserves newly generated thinking on the next round",
       %{
         agent: agent
       } do
    # Switch the route from catalog to a direct Anthropic Vertex provider config
    # so Round.prepare pre-encodes `{:encoded_provider_request, "anthropic", body}`.
    SystemsRuntime.PersistentTerm.put(
      {Resolver, :route},
      %{
        "protocol" => "anthropic",
        "model" => "claude-sonnet-5-5",
        "base_url" => @vertex_endpoint,
        "api_key" => "cf-aig-test-token",
        "thinking" => %{"type" => "adaptive"}
      }
    )

    test_pid = self()
    {:ok, log} = Agent.start_link(fn -> [] end)

    sig_400 =
      Jason.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" =>
            "messages.1.content.0: Invalid `signature` in `thinking` block: Content before this block differs from when it was created."
        }
      })

    adapter = fn request ->
      body = request.body |> IO.iodata_to_binary() |> Jason.decode!()

      call_idx =
        Agent.get_and_update(log, fn reqs ->
          entry = %{
            url: URI.to_string(request.url),
            headers: request.headers,
            body: body
          }

          {length(reqs), reqs ++ [entry]}
        end)

      case call_idx do
        0 ->
          stream_response(request, 400, [sig_400])

        1 ->
          stream_response(
            request,
            200,
            sse_tool_use(
              "sig-fresh-round-1",
              "tc-direct-recovery",
              "call",
              %{"tool" => "help", "params" => %{"tool" => "fs.read_file"}}
            )
          )

        2 ->
          resp =
            stream_response(
              request,
              200,
              sse_tool_use(
                "sig-fresh-round-2",
                "tc-direct-end",
                "end_turn",
                %{"outcome" => "done"}
              )
            )

          send(test_pid, :direct_round_2_responded)
          resp

        other ->
          flunk(
            "unexpected extra direct request ##{other}, tail=#{inspect(Enum.take(body["messages"], -3))}"
          )
      end
    end

    Req.default_options(adapter: adapter, retry: false)

    assert :ok = InternalSessionFleet.wake(agent, @session)
    settle_receive(:direct_round_2_responded)

    settle_until(fn ->
      case InternalSessionStore.read(agent, @session) do
        {:ok, session} -> InternalSession.get(session, :status) == :idle
        _ -> false
      end
    end)

    requests = Agent.get(log, & &1)
    assert length(requests) == 3

    [req1, req2, req3] = requests
    assert req1.url == req2.url
    assert req2.url == req3.url
    assert has_signature?(req1.body, "sig-stale-before-deploy")
    refute has_signature?(req2.body, "sig-stale-before-deploy")
    refute has_thinking_type?(req2.body, "redacted_thinking")

    # Round 2's pre-encoded request must drop the stale signature while keeping Round 1's fresh signature.
    refute has_signature?(req3.body, "sig-stale-before-deploy")
    refute has_thinking_type?(req3.body, "redacted_thinking")
    assert has_signature?(req3.body, "sig-fresh-round-1")
  end

  defp has_signature?(body, sig) do
    body["messages"]
    |> List.wrap()
    |> Enum.any?(fn msg ->
      msg["role"] == "assistant" and
        Enum.any?(List.wrap(msg["content"]), fn blk ->
          is_map(blk) and blk["type"] == "thinking" and blk["signature"] == sig
        end)
    end)
  end

  defp has_thinking_type?(body, type) do
    body["messages"]
    |> List.wrap()
    |> Enum.any?(fn msg ->
      msg["role"] == "assistant" and
        Enum.any?(List.wrap(msg["content"]), fn blk ->
          is_map(blk) and blk["type"] == type
        end)
    end)
  end

  defp sse_tool_use(sig, call_id, name, args, text \\ nil) do
    input_json = Jason.encode!(args)

    text_chunks =
      if is_binary(text) do
        [
          ~s(data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n),
          ~s(data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"#{text}"}}\n\n),
          ~s(data: {"type":"content_block_stop","index":1}\n\n)
        ]
      else
        []
      end

    tool_idx = if is_binary(text), do: 2, else: 1

    [
      ~s(data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n),
      ~s(data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"reasoning"}}\n\n),
      ~s(data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"#{sig}"}}\n\n),
      ~s(data: {"type":"content_block_stop","index":0}\n\n)
    ] ++
      text_chunks ++
      [
        ~s(data: {"type":"content_block_start","index":#{tool_idx},"content_block":{"type":"tool_use","id":"#{call_id}","name":"#{name}","input":{}}}\n\n),
        "data: " <>
          Jason.encode!(%{
            "type" => "content_block_delta",
            "index" => tool_idx,
            "delta" => %{"type" => "input_json_delta", "partial_json" => input_json}
          }) <> "\n\n",
        ~s(data: {"type":"content_block_stop","index":#{tool_idx}}\n\n),
        ~s(data: {"type":"message_delta","delta":{"stop_reason":"tool_use"}}\n\n),
        ~s(data: {"type":"message_stop"}\n\n)
      ]
  end

  defp stream_response(request, status, chunks) do
    content_type = if status == 200, do: "text/event-stream", else: "application/json"

    response =
      Req.Response.new(
        status: status,
        body: "",
        headers: %{"content-type" => [content_type]}
      )

    Enum.reduce(chunks, {request, response}, fn chunk, acc ->
      {_, acc} = request.into.({:data, chunk}, acc)
      acc
    end)
  end
end
