defmodule SalixVerifiedKernel.ProviderCallExtraTest do
  use ExUnit.Case, async: true

  # Gemini's Chat Completions API returns each tool call's thought signature in
  # `tool_calls[i].extra_content` and refuses a later request whose history
  # omits it ("Function call is missing a thought_signature").
  @model "google-ai-studio/gemini-4-hydrogen"
  @extra %{"google" => %{"thought_signature" => "sig-lookup"}}

  defp complete(resp) do
    {:ok, {:value, result}} =
      SalixVerifiedKernel.invoke(:provider, :complete, {"chat", resp, @model, false})

    result
  end

  defp decode_stream(raw) do
    {:ok, {:value, result}} =
      SalixVerifiedKernel.invoke(:provider, :decode_stream, {"chat", raw, @model})

    result
  end

  defp wire(messages, model \\ @model) do
    {:ok, {:value, wire}} =
      SalixVerifiedKernel.invoke(:provider, :chat_messages, {messages, model})

    wire
  end

  # The assistant message the runtime stores from a provider result.
  defp stored({:assistant, text, calls, meta}),
    do: %{role: "assistant", content: text, tool_calls: calls, provider_meta: meta, model: @model}

  defp wire_calls(wire),
    do: for(%{"role" => "assistant", "tool_calls" => cs} <- wire, c <- cs, do: c)

  defp history(assistant),
    do: [
      %{role: "user", content: "look it up"},
      assistant,
      %{role: "tool", tool_call_id: "c1", content: "found"}
    ]

  test "a tool call's extra_content from a response returns with that call on the next request" do
    resp = %{
      "choices" => [
        %{
          "finish_reason" => "tool_calls",
          "message" => %{
            "role" => "assistant",
            "content" => "",
            "tool_calls" => [
              %{
                "id" => "c1",
                "type" => "function",
                "function" => %{"name" => "lookup", "arguments" => "{}"},
                "extra_content" => @extra
              }
            ]
          }
        }
      ]
    }

    assert [%{"id" => "c1", "extra_content" => @extra}] =
             resp |> complete() |> stored() |> history() |> wire() |> wire_calls()
  end

  test "a streamed tool call keeps its extra_content" do
    chunks = [
      %{
        "choices" => [
          %{
            "delta" => %{
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => "c1",
                  "type" => "function",
                  "function" => %{"name" => "lookup", "arguments" => ""},
                  "extra_content" => @extra
                }
              ]
            }
          }
        ]
      },
      %{
        "choices" => [
          %{"delta" => %{"tool_calls" => [%{"index" => 0, "function" => %{"arguments" => "{}"}}]}}
        ]
      },
      %{"choices" => [%{"delta" => %{}, "finish_reason" => "tool_calls"}]}
    ]

    raw = Enum.map_join(chunks, &"data: #{JSON.encode!(&1)}\n\n") <> "data: [DONE]\n\n"

    assert [%{"id" => "c1", "extra_content" => @extra}] =
             raw |> decode_stream() |> stored() |> history() |> wire() |> wire_calls()
  end

  test "another model does not receive a call's extra_content" do
    message = %{
      role: "assistant",
      content: "",
      model: @model,
      tool_calls: [%{id: "c1", name: "lookup", args: %{}}],
      provider_meta: %{"chat_tool_call_extra" => %{"c1" => @extra}}
    }

    assert [call] = message |> history() |> wire("gpt-6.1-sol") |> wire_calls()
    refute Map.has_key?(call, "extra_content")
  end

  test "a reused call id keeps each invocation's own extra_content after renaming" do
    first = %{"google" => %{"thought_signature" => "first"}}
    next = %{"google" => %{"thought_signature" => "next"}}

    assistant = fn extra ->
      %{
        role: "assistant",
        content: "",
        model: @model,
        tool_calls: [%{id: "c1", name: "lookup", args: %{}}],
        provider_meta: %{"chat_tool_call_extra" => %{"c1" => extra}}
      }
    end

    messages = [
      %{role: "user", content: "first"},
      assistant.(first),
      %{role: "tool", tool_call_id: "c1", content: "one"},
      %{role: "user", content: "again"},
      assistant.(next),
      %{role: "tool", tool_call_id: "c1", content: "two"}
    ]

    assert [
             %{"id" => "c1", "extra_content" => ^first},
             %{"id" => renamed, "extra_content" => ^next}
           ] =
             messages |> wire() |> wire_calls()

    assert renamed != "c1"
  end
end
