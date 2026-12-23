defmodule SalixVerifiedKernel.ProviderTransportTest do
  use ExUnit.Case, async: true

  defp call(op, payload), do: SalixVerifiedKernel.Provider.call(op, payload)

  defp stream(resident, op, payload),
    do: SalixVerifiedKernel.Provider.stream(resident, op, payload)

  test "HTTP-200 error bodies and SSE error events are not successful empty responses" do
    error = %{"error" => %{"code" => "context_length_exceeded", "message" => "input too large"}}

    for protocol <- ["chat", "responses", "anthropic"] do
      assert {:error, %{"category" => "context_overflow"}} =
               call(:complete, {protocol, error, "test", false})

      event = Map.put(error, "type", "error")
      raw = "data: " <> IO.iodata_to_binary(:json.encode(event)) <> "\n\n"

      assert {:error, %{"category" => "context_overflow"}} =
               call(:decode_stream, {protocol, raw, "test"})
    end

    for type <- ["response.failed", "response.incomplete"] do
      status = String.replace_prefix(type, "response.", "")
      event = %{"type" => type, "response" => Map.put(error, "status", status)}
      raw = "data: " <> IO.iodata_to_binary(:json.encode(event)) <> "\n\n"

      assert {:error, %{"category" => "context_overflow"}} =
               call(:decode_stream, {"responses", raw, "test"})
    end
  end

  test "overload, a rate limit and a server fault inside an HTTP-200 answer can be retried" do
    sse = fn event -> "data: " <> IO.iodata_to_binary(:json.encode(event)) <> "\n\n" end

    overloaded = %{
      "type" => "error",
      "code" => "server_is_overloaded",
      "message" => "Our servers are currently overloaded. Please try again later."
    }

    # 529 takes the slow retry schedule of load shedding, as an HTTP 529 does.
    for protocol <- ["chat", "responses"] do
      assert {:error,
              %{
                "category" => "retryable_provider_error",
                "retryable" => true,
                "status" => 529,
                "provider_status" => "failed"
              }} = call(:decode_stream, {protocol, sse.(overloaded), "test"})
    end

    failed = fn code ->
      response = %{"status" => "failed", "error" => %{"code" => code, "message" => "no"}}
      sse.(%{"type" => "response.failed", "response" => response})
    end

    assert {:error, %{"retryable" => true, "status" => 429}} =
             call(:decode_stream, {"responses", failed.("rate_limit_exceeded"), "test"})

    assert {:error, %{"retryable" => true, "status" => 500}} =
             call(:decode_stream, {"responses", failed.("server_error"), "test"})

    # A failure that the same request meets again stays permanent.
    assert {:error, %{"category" => "permanent_provider_error", "retryable" => false} = permanent} =
             call(:decode_stream, {"responses", failed.("invalid_prompt"), "test"})

    refute Map.has_key?(permanent, "status")
  end

  test "an unavailable service inside an HTTP-200 answer can be retried as a 503" do
    sse = fn event -> "data: " <> IO.iodata_to_binary(:json.encode(event)) <> "\n\n" end

    # The shape OpenAI sent on 2026-12-07: no code, only the type.
    unavailable = %{
      "type" => "error",
      "sequence_number" => 2,
      "error" => %{
        "type" => "service_unavailable_error",
        "code" => nil,
        "param" => nil,
        "message" => "Unable to verify model access right now. Please retry."
      }
    }

    for protocol <- ["chat", "responses"] do
      assert {:error,
              %{
                "category" => "retryable_provider_error",
                "retryable" => true,
                "status" => 503,
                "provider_status" => "failed"
              }} = call(:decode_stream, {protocol, sse.(unavailable), "test"})
    end

    # An overload has the same type and its own code: it keeps the 529 of load shedding.
    overloaded =
      put_in(unavailable, ["error", "code"], "server_is_overloaded")

    assert {:error, %{"retryable" => true, "status" => 529}} =
             call(:decode_stream, {"responses", sse.(overloaded), "test"})
  end

  test "wide JSON arrays and objects decode without native stack growth" do
    # The decoder runs on a BEAM dirty scheduler with a stack of a few hundred
    # kilobytes. One native frame per item overflowed it at a few thousand
    # items; tool results and provider bodies routinely carry far more.
    width = 60_000
    array = "[" <> Enum.map_join(1..width, ",", &Integer.to_string/1) <> "]"
    assert call(:normalize, array) == Enum.to_list(1..width)

    # Object normalization dedupes keys with linear scans, so it is quadratic
    # in key count; 8,000 keys stays well inside the CI timeout while the
    # per-item recursion it guards against overflowed at 4,000 keys.
    keys = 8_000
    object = "{" <> Enum.map_join(1..keys, ",", &"\"k#{&1}\":{\"v\":\"\\u4e2d\"}") <> "}"
    decoded = call(:normalize, object)
    assert map_size(decoded) == keys
    assert decoded["k#{keys}"] == %{"v" => "中"}

    nested =
      "{\"items\":[" <> Enum.map_join(1..width, ",", &"{\"i\":#{&1},\"t\":[#{&1}]}") <> "]}"

    assert %{"items" => items} = call(:normalize, nested)
    assert length(items) == width
    assert List.last(items) == %{"i" => width, "t" => [width]}
  end

  test "wire requests preserve explicit false values and scrub invalid transcript bytes" do
    cfg =
      call(:config, {%{"model" => "test", "store" => false, "prompt_caching" => false}, "", ""})

    messages = [%{role: "user", content: <<"snow-", 0xFF>>}]

    encoded = call(:encoded_body, {"anthropic", cfg, messages, [], "complete"})
    assert encoded =~ "snow-�"
    refute encoded =~ "cache_control"
    encoded = call(:encoded_body, {"responses", cfg, messages, [], "complete"})
    assert encoded =~ "\"store\":false"
  end

  test "wide JSON objects and empty nested containers retain valid separators" do
    args = Map.new(1..8_000, &{"key_#{&1}", [&1, [], %{}, "quote\" slash\\ snow雪"]})

    history = [
      %{role: "assistant", content: "", tool_calls: [%{id: "wide", name: "call", args: args}]}
    ]

    encoded = call(:encoded_body, {"chat", %{model: "test"}, history, [], "complete"})
    [assistant, _result] = :json.decode(encoded)["messages"]
    [tool] = assistant["tool_calls"]
    assert :json.decode(tool["function"]["arguments"]) == args
  end

  test "partial Responses arguments survive UTF-8 and surrogate splits without duplicate delivery" do
    added =
      ~s(data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","call_id":"call","name":"reply","arguments":""}}\n)

    argument =
      ~S(data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":"{\"text\":\"\u96EA\uD83D\uDE00\"}"}) <>
        "\n"

    completed = ~s(data: {"type":"response.completed","response":{"output":[]}}\n)

    for width <- [1, 7, byte_size(argument)] do
      {resident, :opened} = stream(nil, :new, {"responses", "test", true})
      {resident, []} = stream(resident, :feed, {added, true})

      {resident, actions} =
        argument
        |> :binary.bin_to_list()
        |> Enum.chunk_every(width)
        |> Enum.map(&:erlang.list_to_binary/1)
        |> Enum.reduce({resident, []}, fn chunk, {state, actions} ->
          {state, next} = stream(state, :feed, {chunk, true})
          {state, actions ++ next}
        end)

      assert Enum.map_join(actions, fn {:tool, fragment} -> fragment.fragment end) ==
               ~s({"text":"雪😀"})

      assert Enum.all?(actions, fn {:tool, fragment} -> fragment.name == "reply" end)
      {resident, []} = stream(resident, :feed, {completed, true})
      {_, {[], {:assistant, "", [tool], _metadata}}} = stream(resident, :finish, nil)
      assert tool.args == %{"text" => "雪😀"}
    end
  end

  test "atom role values retain the leading system position on OpenAI protocols" do
    messages = [%{role: :system, content: "rules"}, %{role: :user, content: "hi"}]

    assert [%{"role" => "system", "content" => "rules"}, %{"role" => "user", "content" => "hi"}] =
             call(:chat_messages, {messages, nil})

    assert {[%{"role" => "user", "content" => "hi"}], "rules"} =
             call(:responses_parts, messages)
  end

  test "an invalid open argument event suppresses later fragments for that tool" do
    added =
      ~s(data: {"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc","name":"reply"}}\n)

    partial =
      ~S(data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":"hello)

    {resident, :opened} = stream(nil, :new, {"responses", "test", true})
    {resident, []} = stream(resident, :feed, {added, true})
    {resident, [{:tool, %{fragment: "hello"}}]} = stream(resident, :feed, {partial, true})
    {resident, []} = stream(resident, :feed, {"\\q\n", true})

    later =
      ~s(data: {"type":"response.function_call_arguments.delta","output_index":0,"item_id":"fc","delta":"must not be sent"}\n)

    {_, []} = stream(resident, :feed, {later, true})
  end

  test "non-success HTTP bodies cannot produce stream callbacks" do
    body =
      ~s(data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"not an answer"}}\n)

    {resident, :opened} = stream(nil, :new, {"anthropic", "test", true})
    {resident, []} = stream(resident, :feed, {body, false})
    {_, ^body} = stream(resident, :raw, nil)
  end

  test "malformed Responses arguments reject the whole sibling call batch" do
    response = %{
      "output" => [
        %{"type" => "function_call", "call_id" => "one", "name" => "call", "arguments" => "{}"},
        %{"type" => "function_call", "call_id" => "two", "name" => "call", "arguments" => "{"}
      ]
    }

    assert {:error, %{"reason" => "invalid_tool_arguments", "retryable" => false}} =
             call(:complete, {"responses", response, "test", false})
  end

  test "JSON decode rejects trailing data and invalid UTF-8 and watchdog_phase requires integer status" do
    assert call(:normalize, ~s({"a":1}{"b":2})) == ~s({"a":1}{"b":2})
    assert call(:normalize, ~s({"a":1} x)) == ~s({"a":1} x)

    invalid_utf8 = <<"{\"a\":\"ok\"}", 0xFF>>
    assert call(:normalize, invalid_utf8) == invalid_utf8

    assert call(:normalize, ~s({"a":1}\n\t )) == %{"a" => 1}

    concat_args = ~s({"path":"a"}{"path":"b"})

    responses_payload = %{
      "output" => [
        %{
          "type" => "function_call",
          "call_id" => "one",
          "name" => "call",
          "arguments" => concat_args
        }
      ]
    }

    assert {:error, %{"reason" => "invalid_tool_arguments", "retryable" => false}} =
             call(:complete, {"responses", responses_payload, "test", false})

    chat_payload = %{
      "choices" => [
        %{
          "finish_reason" => "tool_calls",
          "message" => %{
            "tool_calls" => [
              %{"id" => "call-0", "function" => %{"name" => "call", "arguments" => concat_args}}
            ]
          }
        }
      ]
    }

    assert {:error, %{"reason" => "invalid_tool_arguments", "retryable" => false}} =
             call(:complete, {"chat", chat_payload, "test", false})

    assert_raise ArgumentError, fn -> call(:watchdog_phase, {"200", false, false}) end
  end

  test "Chat completion rejects malformed argument batches but preserves valid empty objects" do
    response = fn arguments ->
      %{
        "choices" => [
          %{
            "finish_reason" => "tool_calls",
            "message" => %{
              "tool_calls" =>
                Enum.with_index(arguments, fn args, i ->
                  %{"id" => "call-#{i}", "function" => %{"name" => "call", "arguments" => args}}
                end)
            }
          }
        ]
      }
    end

    for invalid <- ["{", "[]", "null"] do
      assert {:error, %{"reason" => "invalid_tool_arguments", "retryable" => false}} =
               call(:complete, {"chat", response.(["{}", invalid]), "test", false})
    end

    assert {:assistant, "", [first, second]} =
             call(:complete, {"chat", response.(["{}", ~s({"tool":"help"})]), "test", false})

    assert first.id == "call-0"
    assert first.args == %{}
    assert second.id == "call-1"
    assert second.args == %{"tool" => "help"}
  end

  describe "Claude prompt caching and Vertex AI" do
    @tools [%{"name" => "t", "description" => "d", "input_schema" => %{"type" => "object"}}]
    @messages [%{role: "system", content: "rules"}, %{role: "user", content: "hi"}]

    defp anthropic(overrides),
      do:
        SalixVerifiedKernel.Provider.call(
          :config,
          {Map.merge(%{"protocol" => "anthropic", "max_tokens" => 64}, overrides), "k", nil}
        )

    defp markers(body) do
      body = JSON.decode!(body)

      for block <- body["system"] ++ Enum.flat_map(body["messages"], &List.wrap(&1["content"])),
          is_map(block),
          marker = block["cache_control"],
          do: marker
    end

    test "a Claude prompt is cached for an hour, another model's for the default five minutes" do
      for {model, marker} <- [
            {"claude-sonnet-5-5", %{"type" => "ephemeral", "ttl" => "1h"}},
            {"anthropic/claude-opus-5-5", %{"type" => "ephemeral", "ttl" => "1h"}},
            {"MiniMax-M3", %{"type" => "ephemeral"}}
          ] do
        cfg = anthropic(%{"base_url" => "https://api.anthropic.com", "model" => model})
        body = SalixVerifiedKernel.Provider.body("anthropic", cfg, @messages, @tools, "stream")
        assert [_ | _] = found = markers(body)
        assert Enum.all?(found, &(&1 == marker)), "#{model}: #{inspect(found)}"
      end
    end

    test "prompt_cache_ttl 5m switches Claude markers to default 5m; 1h and invalid keep 1h" do
      for {ttl, expected} <- [
            {"5m", %{"type" => "ephemeral"}},
            {"1h", %{"type" => "ephemeral", "ttl" => "1h"}},
            {"10m", %{"type" => "ephemeral", "ttl" => "1h"}},
            {nil, %{"type" => "ephemeral", "ttl" => "1h"}}
          ] do
        cfg =
          anthropic(%{
            "base_url" => "https://api.anthropic.com",
            "model" => "claude-sonnet-5-5",
            "prompt_cache_ttl" => ttl
          })

        body = SalixVerifiedKernel.Provider.body("anthropic", cfg, @messages, @tools, "stream")
        assert [_ | _] = found = markers(body)
        assert Enum.all?(found, &(&1 == expected)), "#{inspect(ttl)}: #{inspect(found)}"
      end

      non_claude =
        anthropic(%{
          "base_url" => "https://api.anthropic.com",
          "model" => "MiniMax-M3",
          "prompt_cache_ttl" => "1h"
        })

      body =
        SalixVerifiedKernel.Provider.body("anthropic", non_claude, @messages, @tools, "stream")

      assert [_ | _] = found = markers(body)
      assert Enum.all?(found, &(&1 == %{"type" => "ephemeral"}))
    end

    test "Claude on Vertex AI through Cloudflare AI Gateway names the model in the path" do
      base =
        "https://gateway.ai.cloudflare.com/v1/acct/gw/google-vertex-ai/v1/projects/p/locations/us-east5"

      cfg = anthropic(%{"base_url" => base, "model" => "claude-sonnet-5-5"})

      body =
        JSON.decode!(
          SalixVerifiedKernel.Provider.body("anthropic", cfg, @messages, @tools, "stream")
        )

      assert body["anthropic_version"] == "vertex-2023-10-16"
      refute Map.has_key?(body, "model")
      assert body["stream"] == true

      {url, headers} = SalixVerifiedKernel.Provider.endpoint("anthropic", cfg, "stream")
      assert url == base <> "/publishers/anthropic/models/claude-sonnet-5-5:streamRawPredict"
      assert {"cf-aig-authorization", "Bearer k"} in headers

      refute Enum.any?(headers, fn {name, _} ->
               name in ["x-api-key", "authorization", "anthropic-version"]
             end)

      {url, _headers} = SalixVerifiedKernel.Provider.endpoint("anthropic", cfg, "complete")
      assert url == base <> "/publishers/anthropic/models/claude-sonnet-5-5:rawPredict"
    end

    test "Claude thinking asks for block binding, except on Vertex AI" do
      vertex =
        "https://gateway.ai.cloudflare.com/v1/acct/gw/google-vertex-ai/v1/projects/p/locations/us-east5"

      for {base, binding?} <- [{"https://api.anthropic.com", true}, {vertex, false}],
          mode <- ["stream", "complete"] do
        cfg =
          anthropic(%{
            "base_url" => base,
            "model" => "claude-sonnet-5-5",
            "thinking" => %{"type" => "adaptive"}
          })

        thinking =
          JSON.decode!(SalixVerifiedKernel.Provider.body("anthropic", cfg, @messages, [], mode))[
            "thinking"
          ]

        assert thinking["type"] == "adaptive"
        assert Map.has_key?(thinking, "block_binding") == binding?, "#{base} #{mode}"

        {_url, headers} = SalixVerifiedKernel.Provider.endpoint("anthropic", cfg, mode)

        assert {"anthropic-beta", "thinking-binding-controls-2026-08-01"} in headers == binding?,
               "#{base} #{mode}: #{inspect(headers)}"
      end
    end

    test "Vertex AI itself takes the key as a bearer token" do
      base = "https://us-east5-aiplatform.googleapis.com/v1/projects/p/locations/us-east5"
      cfg = anthropic(%{"base_url" => base, "model" => "claude-sonnet-5-5"})
      {_url, headers} = SalixVerifiedKernel.Provider.endpoint("anthropic", cfg, "stream")
      assert {"authorization", "Bearer k"} in headers
    end

    test "a streamed answer keeps the one-hour split its first event reports" do
      # The usage of each event, as Claude on Vertex AI streamed it.
      events = [
        %{
          "type" => "message_start",
          "message" => %{
            "model" => "claude-sonnet-5-5",
            "content" => [],
            "usage" => %{
              "input_tokens" => 11,
              "output_tokens" => 1,
              "cache_read_input_tokens" => 0,
              "cache_creation_input_tokens" => 7212,
              "cache_creation" => %{
                "ephemeral_1h_input_tokens" => 7212,
                "ephemeral_5m_input_tokens" => 0
              }
            }
          }
        },
        %{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{"type" => "text", "text" => ""}
        },
        %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => "ok."}
        },
        %{"type" => "content_block_stop", "index" => 0},
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "end_turn"},
          "usage" => %{
            "input_tokens" => 11,
            "output_tokens" => 4,
            "cache_read_input_tokens" => 0,
            "cache_creation_input_tokens" => 7212
          }
        },
        %{"type" => "message_stop"}
      ]

      raw = Enum.map_join(events, &("data: " <> IO.iodata_to_binary(:json.encode(&1)) <> "\n\n"))

      assert {:final, "ok.", %{"usage" => usage}} =
               call(:decode_stream, {"anthropic", raw, "claude-sonnet-5-5"})

      assert %{"cache_write_input_tokens" => 7212, "cache_write_1h_input_tokens" => 7212} = usage
    end

    test "one-hour cache writes are reported apart, within all cache writes" do
      usage = %{
        "input_tokens" => 10,
        "output_tokens" => 2,
        "cache_read_input_tokens" => 100,
        "cache_creation" => %{
          "ephemeral_5m_input_tokens" => 20,
          "ephemeral_1h_input_tokens" => 30
        }
      }

      assert %{
               "prompt_tokens" => 160,
               "cache_write_input_tokens" => 50,
               "cache_write_1h_input_tokens" => 30
             } = call(:usage, {:anthropic, usage})

      refute Map.has_key?(
               call(:usage, {:anthropic, Map.delete(usage, "cache_creation")}),
               "cache_write_1h_input_tokens"
             )
    end
  end

  describe "truncation trace metadata" do
    test "anthropic max_tokens attaches stop_reason in trace metadata across parse, complete, and stream" do
      usage = %{"input_tokens" => 5, "output_tokens" => 10}

      base = %{
        "content" => [%{"type" => "text", "text" => "cut"}],
        "stop_reason" => "max_tokens"
      }

      assert {:final, "cut", %{"stop_reason" => "max_tokens"} = parsed_meta} =
               call(:parse_anthropic, {base, "claude-sonnet-5-5"})

      assert map_size(parsed_meta) == 1

      assert {:final, "cut",
              %{"stop_reason" => "max_tokens", "model" => "claude-sonnet-5-5", "usage" => _}} =
               call(
                 :complete,
                 {"anthropic", Map.put(base, "usage", usage), "claude-sonnet-5-5", false}
               )

      thinking = %{
        "content" => [
          %{"type" => "thinking", "thinking" => "plan", "signature" => "sig"},
          %{"type" => "text", "text" => "cut"}
        ],
        "stop_reason" => "max_tokens",
        "usage" => usage
      }

      assert {:final, "cut", %{"anthropic_thinking" => [_]} = provider_meta,
              %{"stop_reason" => "max_tokens", "usage" => _}} =
               call(:complete, {"anthropic", thinking, "claude-sonnet-5-5", false})

      refute Map.has_key?(provider_meta, "stop_reason")

      with_tool = %{
        "content" => [
          %{"type" => "tool_use", "id" => "t1", "name" => "echo", "input" => %{"a" => 1}}
        ],
        "stop_reason" => "max_tokens",
        "usage" => usage
      }

      assert {:assistant, "", [%{id: "t1", name: "echo", args: %{"a" => 1}}], nil,
              %{"stop_reason" => "max_tokens", "usage" => _}} =
               call(:complete, {"anthropic", with_tool, "claude-sonnet-5-5", false})

      events = [
        %{
          "type" => "message_start",
          "message" => %{"model" => "claude-sonnet-5-5", "content" => [], "usage" => usage}
        },
        %{
          "type" => "content_block_start",
          "index" => 0,
          "content_block" => %{"type" => "text", "text" => ""}
        },
        %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => "cut"}
        },
        %{"type" => "content_block_stop", "index" => 0},
        %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => "max_tokens"},
          "usage" => usage
        },
        %{"type" => "message_stop"}
      ]

      raw = Enum.map_join(events, &("data: " <> IO.iodata_to_binary(:json.encode(&1)) <> "\n\n"))

      assert {:final, "cut", %{"stop_reason" => "max_tokens", "usage" => _}} =
               call(:decode_stream, {"anthropic", raw, "claude-sonnet-5-5"})

      assert {:final, "ok"} =
               call(:parse_anthropic, {
                 %{
                   "content" => [%{"type" => "text", "text" => "ok"}],
                   "stop_reason" => "end_turn"
                 },
                 "claude-sonnet-5-5"
               })
    end

    test "openai chat non-streaming finish_reason length attaches finish_reason in trace metadata" do
      usage = %{"prompt_tokens" => 3, "completion_tokens" => 7, "total_tokens" => 10}

      base = %{
        "choices" => [
          %{
            "message" => %{"role" => "assistant", "content" => "cut"},
            "finish_reason" => "length"
          }
        ]
      }

      assert {:final, "cut", %{"finish_reason" => "length"} = parsed_meta} =
               call(:parse_chat, base)

      assert map_size(parsed_meta) == 1

      assert {:final, "cut", %{"finish_reason" => "length", "model" => "gpt-5", "usage" => _}} =
               call(:complete, {"chat", Map.put(base, "usage", usage), "gpt-5", false})

      reasoning = %{
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "content" => "cut",
              "reasoning_content" => "think"
            },
            "finish_reason" => "length"
          }
        ],
        "usage" => usage
      }

      assert {:final, "cut",
              %{"chat_message_extra" => %{"reasoning_content" => "think"}} = provider_meta,
              %{"finish_reason" => "length", "usage" => _}} =
               call(:complete, {"chat", reasoning, "gpt-5", false})

      refute Map.has_key?(provider_meta, "finish_reason")

      assert {:final, "ok"} =
               call(:parse_chat, %{
                 "choices" => [
                   %{
                     "message" => %{"role" => "assistant", "content" => "ok"},
                     "finish_reason" => "stop"
                   }
                 ]
               })
    end

    test "openai responses text-only incomplete attaches status in trace metadata" do
      msg = %{
        "type" => "message",
        "content" => [%{"type" => "output_text", "text" => "cut"}]
      }

      base = %{
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "max_output_tokens"},
        "output" => [msg]
      }

      assert {:final, "cut", %{"status" => "incomplete"} = parsed_meta} =
               call(:parse_responses, base)

      assert map_size(parsed_meta) == 1

      assert {:final, "cut", %{"status" => "incomplete"} = no_usage_meta} =
               call(:complete, {"responses", base, "resp-model", false})

      assert map_size(no_usage_meta) == 1

      with_reasoning = %{
        "status" => "incomplete",
        "incomplete_details" => %{"reason" => "max_output_tokens"},
        "output" => [%{"type" => "reasoning", "id" => "r1", "summary" => []}, msg],
        "usage" => %{"input_tokens" => 2, "output_tokens" => 4}
      }

      assert {:final, "cut", %{"responses_items" => [_, _]} = provider_meta,
              %{"status" => "incomplete", "usage" => _}} =
               call(:complete, {"responses", with_reasoning, "resp-model", false})

      refute Map.has_key?(provider_meta, "status")

      assert {:ok, [^msg],
              %{
                "status" => "incomplete",
                "model" => "resp-model",
                "usage" => %{"usage_reported" => false}
              }} = call(:complete, {"responses", base, "resp-model", true})

      assert {:ok, [^msg], %{"model" => "resp-model", "usage" => _} = completed_compact_meta} =
               call(
                 :complete,
                 {"responses", %{"status" => "completed", "output" => [msg]}, "resp-model", true}
               )

      refute Map.has_key?(completed_compact_meta, "status")

      assert {:final, "ok"} =
               call(
                 :complete,
                 {"responses",
                  %{
                    "status" => "completed",
                    "output" => [
                      %{
                        "type" => "message",
                        "content" => [%{"type" => "output_text", "text" => "ok"}]
                      }
                    ]
                  }, "resp-model", false}
               )
    end

    test "anthropic streamed tool_use classifies dropped stream, max_tokens, and invalid JSON" do
      sse = fn events ->
        Enum.map_join(events, &("data: " <> IO.iodata_to_binary(:json.encode(&1)) <> "\n\n"))
      end

      start = %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => %{"type" => "tool_use", "id" => "t1", "name" => "call"}
      }

      partial = %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "input_json_delta", "partial_json" => "{\"tool\":\"send"}
      }

      complete = %{
        "type" => "content_block_delta",
        "index" => 0,
        "delta" => %{"type" => "input_json_delta", "partial_json" => "{\"tool\":\"send\"}"}
      }

      second_start = %{
        "type" => "content_block_start",
        "index" => 1,
        "content_block" => %{"type" => "tool_use", "id" => "t2", "name" => "call"}
      }

      # Stream ended without message_delta (even with valid/complete JSON) -> retryable transport_error.
      for body <- [[start, partial], [start], [start, complete], [start, complete, second_start]] do
        assert {:error,
                %{
                  "category" => "transport_error",
                  "provider" => "anthropic",
                  "reason" => "incomplete_stream",
                  "retryable" => true
                }} = call(:decode_stream, {"anthropic", sse.(body), "claude-opus-5-5"})
      end

      # Empty or non-SSE Anthropic body -> retryable incomplete_stream; JSON error body still classifies.
      for raw <- ["", "<html>bad gateway</html>"] do
        assert {:error,
                %{
                  "category" => "transport_error",
                  "provider" => "anthropic",
                  "reason" => "incomplete_stream",
                  "retryable" => true
                }} = call(:decode_stream, {"anthropic", raw, "claude-opus-5-5"})
      end

      err_json =
        IO.iodata_to_binary(
          :json.encode(%{"error" => %{"type" => "overloaded_error", "message" => "busy"}})
        )

      assert {:error,
              %{
                "category" => "retryable_provider_error",
                "provider" => "anthropic",
                "retryable" => true,
                "status" => 529
              }} = call(:decode_stream, {"anthropic", err_json, "claude-opus-5-5"})

      # Stopped at max_tokens with truncated, missing, or valid first tool_use -> non-retryable output_token_limit.
      max_stop = %{"type" => "message_delta", "delta" => %{"stop_reason" => "max_tokens"}}

      for body <- [[start, partial, max_stop], [start, max_stop], [start, complete, max_stop]] do
        assert {:error,
                %{
                  "category" => "permanent_provider_error",
                  "provider" => "anthropic",
                  "reason" => "output_token_limit",
                  "retryable" => false
                }} = call(:decode_stream, {"anthropic", sse.(body), "claude-opus-5-5"})
      end

      # Completed tool_use stop_reason with malformed JSON -> invalid_tool_arguments.
      tool_stop = %{"type" => "message_delta", "delta" => %{"stop_reason" => "tool_use"}}

      assert {:error,
              %{
                "category" => "permanent_provider_error",
                "provider" => "anthropic",
                "reason" => "invalid_tool_arguments",
                "retryable" => false
              }} =
               call(
                 :decode_stream,
                 {"anthropic", sse.([start, partial, tool_stop]), "claude-opus-5-5"}
               )

      # Zero-argument tool_use with stop_reason=tool_use still decodes as empty args.
      assert {:assistant, "", [%{id: "t1", name: "call", args: %{}}]} =
               call(:decode_stream, {"anthropic", sse.([start, tool_stop]), "claude-opus-5-5"})
    end
  end
end
