defmodule SalixLlm.OpenAIResponsesStreamToolTest do
  @moduledoc """
  Responses streaming surfaces `response.function_call_arguments.delta` fragments
  through `on_tool_delta` (name recorded from `response.output_item.added`). The
  callback carries decoded argument fragments, including safe prefixes decoded
  from a still-open SSE data line.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixLlm", "Elixir.SalixLLM"]
  alias SalixAgent.LLM.ReasoningDelta
  alias SalixLlm.{MockSSEServer, OpenAIResponses}

  setup do
    start_supervised!(MockSSEServer)

    port =
      start_bandit_retry!(fn p ->
        {Bandit, plug: MockSSEServer, port: p, thousand_island_options: [num_acceptors: 2]}
      end)

    llm_opts = %{
      "protocol" => "responses",
      "model" => "gpt-test",
      "base_url" => "http://127.0.0.1:#{port}",
      "api_key" => "test-key"
    }

    {:ok, llm_opts: llm_opts}
  end

  test "function-call argument deltas reach on_tool and reconstruct the complete call",
       %{llm_opts: llm_opts} do
    args =
      Jason.encode!(%{
        "tool" => "im_api.internal.send_message",
        "params" => %{"conversation_id" => "c1", "content" => "Hello world"}
      })

    n7 = div(byte_size(args), 7)

    fragments =
      for(<<piece::binary-size(7) <- args>>, do: piece) ++
        [binary_part(args, n7 * 7, byte_size(args) - n7 * 7)]

    added =
      "data: " <>
        Jason.encode!(%{
          "type" => "response.output_item.added",
          "output_index" => 0,
          "item" => %{
            "type" => "function_call",
            "id" => "fc_1",
            "call_id" => "call_1",
            "name" => "call",
            "arguments" => ""
          }
        }) <> "\n\n"

    deltas =
      Enum.map(fragments, fn f ->
        "data: " <>
          Jason.encode!(%{
            "type" => "response.function_call_arguments.delta",
            "item_id" => "fc_1",
            "output_index" => 0,
            "delta" => f
          }) <> "\n\n"
      end)

    completed =
      "data: " <>
        Jason.encode!(%{"type" => "response.completed", "response" => %{"output" => []}}) <>
        "\n\n"

    MockSSEServer.set_chunks([added | deltas] ++ [completed])

    {:ok, rec} = Agent.start_link(fn -> {nil, ""} end)

    on_tool = fn frag ->
      Agent.update(rec, fn {name, fragments} ->
        {name || frag.name, fragments <> (frag.fragment || "")}
      end)
    end

    opts = Map.put(llm_opts, :on_tool_delta, on_tool)

    OpenAIResponses.complete_stream([%{role: "user", content: "hi"}], [], fn _ -> :ok end, opts)

    {name, reconstructed} = Agent.get(rec, & &1)
    assert name == "call"
    assert get_in(Jason.decode!(reconstructed), ["params", "content"]) == "Hello world"
  end

  test "the canonical IM call streams text before the HTTP response finishes",
       %{llm_opts: llm_opts} do
    alias SalixAgent.SendMessageDraftStream

    {:ok, scope} =
      SalixAgent.TestSupport.PresentationScope.with_identity(%{
        "provider" => "internal",
        "conversation_kind" => "user_chat",
        "source_actor_type" => "user",
        "agent_group_id" => "group",
        "conversation_id" => "source-conversation",
        "participant_id" => "participant",
        "source_message_ids" => ["source"],
        "source_messages" => [%{"source_message_id" => "source", "message_id" => "message"}]
      })

    args =
      ~s({"tool":"im_api.internal.send_message","params":{"connect_id":"internal","conversation_id":"source-conversation","content":[{"type":"text","text":"第一句，第二句。"}]}})

    item = Map.put(function_call_item(args), "name", "call")
    encode = fn event -> "data: " <> Jason.encode!(event) <> "\n\n" end

    {prefix, suffix} =
      :erlang.split_binary(args, elem(:binary.match(args, "第一句"), 0) + byte_size("第一句"))

    added =
      encode.(%{
        "type" => "response.output_item.added",
        "output_index" => 0,
        "item" => %{item | "arguments" => ""}
      })

    delta = fn text ->
      encode.(%{
        "type" => "response.function_call_arguments.delta",
        "item_id" => "fc_1",
        "output_index" => 0,
        "delta" => text
      })
    end

    completed =
      encode.(%{"type" => "response.completed", "response" => %{"output" => [item]}})

    parent = SystemsRuntime.Proc.self()

    MockSSEServer.set_chunks([
      added,
      {:barrier, delta.(prefix), parent, :reply_prefix},
      delta.(suffix),
      completed
    ])

    {:ok, recorder} = Agent.start_link(fn -> SendMessageDraftStream.new() end)

    on_tool = fn fragment ->
      action =
        Agent.get_and_update(recorder, fn state ->
          {next, action} = SendMessageDraftStream.consume(state, fragment, scope)
          {action, next}
        end)

      if match?({:publish, _}, action), do: SystemsRuntime.Proc.send(parent, action)
    end

    request =
      SystemsRuntime.Task.async(fn ->
        OpenAIResponses.complete_stream(
          [%{role: "user", content: "hi"}],
          [],
          fn _ -> :ok end,
          Map.put(llm_opts, :on_tool_delta, on_tool)
        )
      end)

    settle_receive({:mock_sse_barrier, :reply_prefix, server})
    settle_receive({:publish, "第一句"})
    assert SystemsRuntime.Task.yield(request, 0) == nil
    SystemsRuntime.Proc.send(server, {:release_mock_sse_barrier, :reply_prefix})
    _response = settled_await(request)
    settle_receive({:publish, "第一句，第二句。"})
  end

  # Reasoning summaries stream as `response.reasoning_summary_text.delta`
  # events; they fire `on_reasoning_delta` in order, separate from the visible
  # output-text deltas.
  test "reasoning summary deltas reach on_reasoning_delta", %{llm_opts: llm_opts} do
    events = [
      %{"type" => "response.reasoning_summary_text.delta", "delta" => "Let me "},
      %{"type" => "response.reasoning_summary_text.delta", "delta" => "think about this."},
      %{"type" => "response.output_text.delta", "delta" => "Hello"},
      %{"type" => "response.completed", "response" => %{"output" => []}}
    ]

    MockSSEServer.set_chunks(Enum.map(events, &("data: " <> Jason.encode!(&1) <> "\n\n")))

    {:ok, content_rec} = Agent.start_link(fn -> [] end)
    {:ok, reasoning_rec} = Agent.start_link(fn -> [] end)

    on_delta = fn text -> Agent.update(content_rec, &(&1 ++ [text])) end
    on_reasoning = fn text -> Agent.update(reasoning_rec, &(&1 ++ [text])) end

    opts = Map.put(llm_opts, :on_reasoning_delta, on_reasoning)

    OpenAIResponses.complete_stream([%{role: "user", content: "hi"}], [], on_delta, opts)

    assert Agent.get(reasoning_rec, & &1) == [
             ReasoningDelta.public_summary("Let me "),
             ReasoningDelta.public_summary("think about this.")
           ]

    assert Agent.get(content_rec, & &1) == ["Hello"]
  end

  defp function_call_item(arguments) do
    %{
      "type" => "function_call",
      "id" => "fc_1",
      "call_id" => "call_1",
      "name" => "call",
      "arguments" => arguments
    }
  end

  defp start_bandit_retry!(spec_fun) do
    Enum.find_value(1..10, fn _ ->
      p = 40000 + :erlang.phash2(SystemsRuntime.Proc.make_ref(), 20000)

      case ExUnit.Callbacks.start_supervised(spec_fun.(p), id: {:bandit_retry, p}) do
        {:ok, _pid} -> p
        {:error, _} -> nil
      end
    end) || raise "could not bind a test port after 10 attempts"
  end
end
