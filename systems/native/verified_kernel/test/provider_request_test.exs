defmodule SalixVerifiedKernel.ProviderRequestTest do
  use ExUnit.Case, async: true
  alias SalixVerifiedKernel.Session

  test "Responses keeps prior implicit cache boundaries across three rounds" do
    user = %{id: 1, role: "user", content: "question"}
    summary = %{id: 2, role: "summary", content: "Historical quoted context"}

    histories = [
      [user, summary],
      [user, summary] ++ cache_tool_round(3, ["read-a", "read-b"]),
      [user, summary] ++
        cache_tool_round(3, ["read-a", "read-b"]) ++
        cache_tool_round(6, ["read-c"]) ++
        [%{id: 8, role: "assistant", content: "", tool_calls: []}]
    ]

    bodies =
      for history <- histories do
        state = session(%{system_prompt: "Stable instructions", messages: history})
        before = Session.export(state)
        body = request_body(state, "responses")

        assert body["instructions"] == "Stable instructions"
        assert Session.export(state) == before
        body
      end

    for [previous, next] <- Enum.chunk_every(bodies, 2, 1, :discard) do
      assert List.last(cache_prefixes(previous)) in cache_prefixes(next)
    end
  end

  test "with no history, a placeholder turn follows the prompt outside Responses" do
    state = session(%{system_prompt: "Stable instructions"})
    placeholder = "[No new user message.]"

    assert [
             %{"role" => "system", "content" => "Stable instructions"},
             %{"role" => "user", "content" => ^placeholder}
           ] = request_body(state, "chat")["messages"]

    anthropic = request_body(state, "anthropic")
    assert [%{"text" => "Stable instructions"}] = anthropic["system"]
    assert [%{"role" => "user", "content" => [%{"text" => ^placeholder}]}] = anthropic["messages"]
  end

  test "a reply to context alone keeps the placeholder turn in front of it" do
    placeholder = "[No new user message.]"

    context = %{
      id: 1,
      role: "runtime",
      kind: "runtime_message",
      type: "time_context",
      content_kind: "model_context",
      runtime_message_id: "r1",
      content: "time"
    }

    round = [
      %{id: 2, role: "assistant", content: "", tool_calls: [%{id: "a", name: "read", args: %{}}]},
      %{id: 3, role: "tool", tool_call_id: "a", content: "result"}
    ]

    roles = fn messages, protocol ->
      state = session(%{system_prompt: "Stable instructions", messages: messages})
      Enum.map(request_body(state, protocol)["messages"], & &1["role"])
    end

    # The first request sends the placeholder. The next request keeps it, so the
    # provider still receives a user message and the earlier request stays a prefix.
    assert roles.([context], "chat") == ["system", "user"]
    assert roles.([context] ++ round, "chat") == ["system", "user", "assistant", "tool"]

    later = [context] ++ round ++ [%{id: 4, role: "user", content: "question"}]
    assert roles.(later, "chat") == ["system", "user", "assistant", "tool", "user"]

    state = session(%{system_prompt: "Stable instructions", messages: [context] ++ round})

    assert [%{"role" => "user", "content" => ^placeholder} | _] =
             tl(request_body(state, "chat")["messages"])

    assert roles.([context] ++ round, "anthropic") == ["user", "assistant", "user"]

    # Without a prompt or context, no request sent the placeholder, so none is added.
    body = call(:encoded_body, {"chat", %{model: "test"}, round, [], "complete"})
    assert Enum.map(:json.decode(body)["messages"], & &1["role"]) == ["assistant", "tool"]

    # A blank system message is not context either.
    blank = %{role: "system", content: "  "}
    body = call(:encoded_body, {"chat", %{model: "test"}, [blank | round], [], "complete"})
    refute Enum.any?(:json.decode(body)["messages"], &(&1["role"] == "user"))
  end

  test "a reply after a blank turn and a runtime message keeps the placeholder turn" do
    blank = %{id: 1, role: "assistant", content: "", tool_calls: []}

    note = %{
      id: 2,
      role: "runtime",
      kind: "runtime_message",
      type: "reminder",
      runtime_message_id: "r2",
      content: "note"
    }

    reply = %{id: 3, role: "assistant", content: "Done."}

    body = fn messages ->
      state = session(%{system_prompt: "Stable instructions", messages: messages})
      without_cache_markers(request_body(state, "chat"))["messages"]
    end

    # The runtime message becomes a synthetic call, so the first request ends with
    # the placeholder turn. The reply follows it, and the first request stays a prefix.
    first = body.([blank, note])
    next = body.([blank, note, reply])

    assert %{"role" => "user", "content" => "[No new user message.]"} = List.last(first)
    assert List.starts_with?(next, first)
  end

  test "a request marks private diagnostics and shows public summaries" do
    call = %{
      id: 2,
      role: "assistant",
      content: "",
      tool_calls: [%{id: "a", name: "read", args: %{}}, %{id: "b", name: "read", args: %{}}]
    }

    private = %{
      id: 3,
      role: "tool",
      tool_call_id: "a",
      content: "upstream 500 at internal host",
      diagnostic_visibility: "model_only"
    }

    public = %{
      id: 4,
      role: "tool",
      tool_call_id: "b",
      content: "secret detail",
      diagnostic_visibility: "user_reportable",
      public_summary: "Search is unavailable."
    }

    messages = [%{id: 1, role: "user", content: "question"}, call, private, public]
    state = session(%{messages: messages})
    args = {nil, :neutral, nil, [], "stream"}
    request = Session.query(state, :provider_dispatch, args)

    assert Enum.find(request, &(&1[:id] == 3)).content ==
             "[private diagnostic]\nupstream 500 at internal host"

    shown = Enum.find(request, &(&1[:id] == 4))
    refute shown.content =~ "secret detail"
    assert shown.content =~ "Search is unavailable."

    # A later message does not change how these render.
    later = session(%{messages: messages ++ [%{id: 5, role: "user", content: "next"}]})
    assert Enum.take(Session.query(later, :provider_dispatch, args), length(request)) == request
  end

  defp cache_tool_round(id, calls) do
    [
      %{
        id: id,
        role: "assistant",
        content: "",
        tool_calls: Enum.map(calls, &%{id: &1, name: "read", args: %{}})
      }
      | Enum.with_index(calls, id + 1)
        |> Enum.map(fn {call, id} ->
          %{id: id, role: "tool", tool_call_id: call, content: "Result " <> call}
        end)
    ]
  end

  defp request_body(state, protocol) do
    Session.query(
      state,
      :provider_dispatch,
      {nil, protocol, %{model: "test"}, [], "stream"}
    )
    |> then(&call(:normalize, &1))
  end

  # Model only the documented message-boundary lookup used by these fixtures.
  # This checks request structure, not provider cache availability or tokenization.
  defp cache_prefixes(body) do
    input = body["input"]

    input
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, index} ->
      next = Enum.at(input, index + 1, %{})

      eligible =
        item["role"] == "user" or
          (item["type"] == "function_call_output" and next["type"] != "function_call_output")

      if eligible,
        do: [{body["instructions"], body["tools"], Enum.take(input, index + 1)}],
        else: []
    end)
  end

  test "request preserves prefix order and recursively projects transient activation facts" do
    session =
      session(%{
        system_prompt: "stored prompt",
        summary: "durable summary",
        messages: [
          %{
            id: 1,
            role: "user",
            content: "问题",
            accepted_input: {1, "user_message", "source", %{"content" => "private-original"}}
          }
        ]
      })

    before = Session.export(session)

    delta = %{
      messages: [
        %{
          runtime_message_id: "delta",
          runtime_message_type: "context",
          summary: "更新",
          source_refs: %{nested: [%{id: "来源"}]}
        }
      ]
    }

    args = {delta, :neutral, nil, [], "stream"}

    assert [prompt, summary, user, activation] = Session.query(session, :provider_dispatch, args)
    assert prompt == %{role: "summary", content: "stored prompt"}
    assert summary.content == "durable summary"
    assert user.content == "问题"
    refute Map.has_key?(user, :accepted_input)
    refute Map.has_key?(user, "accepted_input")

    assert activation == %{
             role: "runtime",
             kind: "runtime_message",
             runtime_message_id: "delta",
             type: "context",
             summary: "更新",
             content: "更新",
             source_refs: %{"nested" => [%{"id" => "来源"}]}
           }

    assert Session.query(session, :provider_dispatch, args) == [prompt, summary, user, activation]
    assert Session.export(session) == before
  end

  test "a committed knowledge block renders where its activation delta rendered" do
    user = %{id: 1, role: "user", content: "What does Lin own?"}
    facts = ~s({"contract":"Quoted project evidence only.","entities":[],"facts":[]})
    refs = %{"provider" => "bft_project_knowledge", "retrieval_id" => "project-knowledge:1"}

    delta = %{
      messages: [
        %{
          runtime_message_id: "project-knowledge:1",
          runtime_message_type: "project_knowledge",
          summary: "Resolved project knowledge for this question",
          content: facts,
          source_refs: refs
        }
      ]
    }

    args = fn delta ->
      {delta, :neutral, nil, [], "stream"}
    end

    first = Session.query(session(%{messages: [user]}), :provider_dispatch, args.(delta))
    {first_items, _instructions} = call(:responses_parts, first)

    stored = %{
      id: 2,
      role: "runtime",
      kind: "runtime_message",
      type: "project_knowledge",
      runtime_message_id: "project-knowledge:1",
      summary: "Resolved project knowledge for this question",
      content: facts,
      source_refs: refs
    }

    assistant = %{id: 3, role: "assistant", content: "Lin owns it.", tool_calls: []}

    second =
      Session.query(
        session(%{messages: [user, stored, assistant]}),
        :provider_dispatch,
        args.(nil)
      )

    {second_items, _instructions} = call(:responses_parts, second)

    # Project knowledge renders as a synthetic `get_runtime_message` result.
    knowledge? = &(&1["type"] == "function_call_output" and inspect(&1) =~ "project-knowledge:1")
    knowledge_index = Enum.find_index(first_items, knowledge?)
    assert is_integer(knowledge_index)

    assert Enum.take(second_items, knowledge_index + 1) ==
             Enum.take(first_items, knowledge_index + 1)

    assert Enum.count(second_items, knowledge?) == 1
  end

  # An inbound attachment is never model input, whatever type the sender's block
  # declared: the kernel asks the host for it as a workspace file, and the host
  # answers with an announcement. Image bytes reach a request only when a tool
  # read produced them, which `SalixLlm.ConvertImagesTest` encodes per protocol.
  test "resident dispatch announces authorized attachments and reads no other one" do
    block = %{
      "type" => "image",
      "file_ref" => %{"environment_id" => "vfs", "path" => "/current.png"}
    }

    announced = %{block | "type" => "file"}
    note = "[Attached image is available in the agent workspace: /current.png]"

    content = ~s([{"type":"image","file_ref":{"environment_id":"vfs","path":"/current.png"}}])
    old = %{id: 1, role: "user", content: content, trusted_attachment_refs: [block]}
    untrusted = %{id: 2, role: "user", content: content}
    current = %{id: 3, role: "user", content: content, trusted_attachment_refs: [block]}
    state = session(%{last_ack_message_id: 1, messages: [old, untrusted, current]})
    snapshot = Session.export(state)

    read = fn {:request_image, ^announced} ->
      send(self(), :attachment_announced)
      [%{"type" => "text", "text" => note}]
    end

    for protocol <- ["anthropic", "chat", "responses"] do
      cfg = SalixVerifiedKernel.Provider.call(:config, {%{"model" => "test-model"}, "", ""})

      body =
        Session.query(
          state,
          :provider_dispatch,
          {nil, protocol, cfg, [], "stream"},
          read
        )

      assert is_binary(body)
      wire = SalixVerifiedKernel.Provider.call(:normalize, body)
      assert wire["model"] == "test-model"
      message = List.last(wire["messages"] || wire["input"])

      case protocol do
        # Chat carries no image block, so the announcement joins as plain text.
        "chat" ->
          assert message["content"] =~ note

        "anthropic" ->
          assert %{"type" => "text", "text" => ^note} = List.last(message["content"])

        "responses" ->
          assert %{"type" => "input_text", "text" => ^note} = List.last(message["content"])
      end

      # The acked message and the message with no trusted ref are never read.
      assert_receive :attachment_announced
      refute_receive :attachment_announced
      refute body =~ "image_url"
      refute body =~ "input_image"
    end

    assert Session.export(state) == snapshot
  end

  # Vertex AI binds replayed Claude thinking to the conversation prefix and has
  # no `drop_block`. Acknowledging a turn changes how its attachments read, so
  # replaying that turn's thinking failed every later request of the Session.
  test "Vertex AI replays thinking only of the turn whose prefix has not changed" do
    block = %{
      "type" => "image",
      "file_ref" => %{"environment_id" => "vfs", "path" => "/photo.png"}
    }

    note = "[Attached image is available in the agent workspace: /photo.png]"
    read = fn {:request_image, _} -> [%{"type" => "text", "text" => note}] end
    thinking = %{"type" => "thinking", "thinking" => "", "signature" => "bound"}

    turn = [
      %{id: 1, role: "user", content: "hello"},
      %{id: 2, role: "user", content: JSON.encode!([block]), trusted_attachment_refs: [block]},
      %{
        id: 3,
        role: "assistant",
        content: "Seen.",
        provider_meta: %{
          "anthropic_thinking" => [thinking],
          "anthropic_thinking_model" => "claude-sonnet-5-5"
        }
      }
    ]

    open = session(%{last_ack_message_id: 1, messages: turn})

    acked =
      session(%{
        last_ack_message_id: 3,
        messages: turn ++ [%{id: 4, role: "user", content: "next"}]
      })

    vertex = cfg("https://us-east5-aiplatform.googleapis.com/v1/projects/p/locations/us-east5")
    direct = cfg("https://api.anthropic.com")

    body = fn state, cfg ->
      neutral = Session.query(state, :provider_dispatch, {nil, :neutral, nil, [], "stream"}, read)
      catalog = SalixVerifiedKernel.Provider.body("anthropic", cfg, neutral, [], "stream")

      resident =
        Session.query(state, :provider_dispatch, {nil, "anthropic", cfg, [], "stream"}, read)

      assert catalog == resident
      call(:normalize, resident)
    end

    replayed = fn wire ->
      wire["messages"]
      |> Enum.filter(&(&1["role"] == "assistant"))
      |> Enum.flat_map(& &1["content"])
      |> Enum.filter(&(&1["type"] == "thinking"))
    end

    # The open turn reads its attachment inlined and replays its thinking.
    open_wire = body.(open, vertex)
    assert JSON.encode!(open_wire["messages"]) =~ note
    assert [%{"signature" => "bound"}] = replayed.(open_wire)

    # After acknowledgement the attachment reads raw: the thinking's prefix changed.
    acked_wire = body.(acked, vertex)
    refute JSON.encode!(acked_wire["messages"]) =~ note
    assert replayed.(acked_wire) == []

    # Off Vertex AI the API drops a stale block itself (`drop_block`).
    assert [%{"signature" => "bound"}] = replayed.(body.(acked, direct))
  end

  # Vertex AI binds replayed Claude thinking to the messages in front of it. Input
  # that arrived during the model call is stored before the reply. Shown there,
  # it changed that prefix, and Vertex AI rejected the next request.
  test "input that arrived during a model call follows the reply" do
    thinking = %{"type" => "thinking", "thinking" => "", "signature" => "bound"}

    reply = %{
      id: 5,
      role: "assistant",
      content: "Done.",
      request_input_through: 1,
      record_input_through: 3,
      provider_meta: %{
        "anthropic_thinking" => [thinking],
        "anthropic_thinking_model" => "claude-sonnet-5-5"
      }
    }

    read = %{id: 1, role: "runtime", type: "reminder", content: "read before the call"}
    request_input = %{id: 4, role: "runtime", type: "reminder", content: "sent with the call"}

    during = [
      %{id: 2, role: "runtime", type: "tool_call_completed", content: "late result"},
      %{id: 3, role: "user", content: "late question"}
    ]

    seen = session(%{messages: [read, request_input, reply]})
    next = session(%{messages: [read | during] ++ [request_input, reply]})
    vertex = cfg("https://us-east5-aiplatform.googleapis.com/v1/projects/p/locations/us-east5")

    wire = fn state ->
      state
      |> Session.query(:provider_dispatch, {nil, "anthropic", vertex, [], "stream"})
      |> then(&call(:normalize, &1))
      |> without_cache_markers()
    end

    seen_wire = wire.(seen)
    next_wire = wire.(next)

    assert next_wire["system"] == seen_wire["system"]
    assert List.starts_with?(next_wire["messages"], seen_wire["messages"])

    # The reply answered context alone, so its request opened with the placeholder turn.
    assert [
             %{"role" => "user", "content" => "[No new user message.]"},
             %{"role" => "assistant", "content" => [^thinking | _]} | after_reply
           ] = next_wire["messages"]

    assert JSON.encode!(after_reply) =~ "late result"
    assert JSON.encode!(after_reply) =~ "late question"
  end

  defp without_cache_markers(value) when is_map(value),
    do:
      value
      |> Map.delete("cache_control")
      |> Map.new(fn {k, v} -> {k, without_cache_markers(v)} end)

  defp without_cache_markers(value) when is_list(value),
    do: Enum.map(value, &without_cache_markers/1)

  defp without_cache_markers(value), do: value

  defp cfg(base_url) do
    SalixVerifiedKernel.Provider.call(
      :config,
      {%{
         "protocol" => "anthropic",
         "base_url" => base_url,
         "model" => "claude-sonnet-5-5",
         "max_tokens" => 64,
         "thinking" => %{"type" => "adaptive"}
       }, "k", nil}
    )
  end

  test "runtime page sizing preserves complete graphemes and a usable continuation offset" do
    content = String.duplicate("é👩‍💻", 25_000)

    envelope =
      ~s({"tool_name":"tool_call.get_result","result_page":{"result_ref":"ref","offset":0,"total_chars":50000,"content":"#{content}"}})

    state = session(%{messages: [%{id: 1, role: "runtime", content: envelope}]})
    assert [message] = Session.query(state, :provider_context)
    page = SalixVerifiedKernel.Provider.call(:normalize, message.content)["result_page"]
    assert page["content_chars"] == String.length(page["content"])
    assert page["content_chars"] > 0
    assert page["content_chars"] < 50_000
    assert page["next_offset"] == page["content_chars"]
    assert String.slice(content, 0, page["content_chars"]) == page["content"]
    assert page["truncated"]
  end

  # Sixteen large attachment answers in one dispatch. Each is requested as a
  # workspace file, because these are inbound attachments, and the measurement
  # is of the batch transport, not of what the host chooses to answer with.
  test "multi-attachment dispatch keeps transport proportional to the final request" do
    messages =
      for id <- 1..16 do
        block = image_ref(id)
        content = ~s([{"type":"image","file_ref":{"environment_id":"vfs","path":"/#{id}.png"}}])
        %{id: id, role: "user", content: content, trusted_attachment_refs: [block]}
      end

    state = session(%{messages: messages, last_ack_message_id: 0})

    payloads =
      Map.new(1..16, fn id -> {"/#{id}.png", Base.encode64(:binary.copy(<<id>>, 65_536))} end)

    read = fn {:request_image, block} ->
      send(self(), {:read_image, block})
      [%{"type" => "text", "text" => Map.fetch!(payloads, block["file_ref"]["path"])}]
    end

    {body, calls, bytes} = measured_dispatch(state, read)
    wire = SalixVerifiedKernel.Provider.call(:normalize, body)
    assert length(wire["messages"]) == 16

    assert Enum.all?(Enum.with_index(wire["messages"], 1), fn {message, id} ->
             message["content"] == payloads["/#{id}.png"]
           end)

    for message <- messages do
      block = %{hd(message.trusted_attachment_refs) | "type" => "file"}
      assert_receive {:read_image, ^block}
    end

    refute_receive {:read_image, _}
    assert calls <= 3
    assert bytes < 4 * byte_size(body)
    assert Session.get(state, :messages) == messages
  end

  test "runtime attachment batches validate each record before requesting its image" do
    messages =
      for id <- 1..8 do
        %{
          id: id,
          role: "runtime",
          type: "tool_call_completed",
          content: "completed",
          source_tool_call_id: "call-#{id}",
          result_seq: id
        }
      end

    state = session(%{messages: messages, last_ack_message_id: 1})

    read = fn
      {:request_result, id} ->
        send(self(), {:read_result, id})

        {:ok,
         %{
           "seq" => id,
           "tool_call_id" => "call-#{id}",
           "tool_name" => "fs.read_file",
           "status" => "completed",
           "error" => id == 4,
           "result" => %{
             "id" => "call-#{id}",
             "name" => "fs.read_file",
             "status" => "completed",
             "content" =>
               ~s([{"type":"image","file_ref":{"environment_id":"vfs","path":"/#{id}.png"}}])
           }
         }}

      {:request_image, block} ->
        send(self(), {:read_image, block})
        [%{"type" => "text", "text" => block["file_ref"]["path"]}]
    end

    {body, calls, _bytes} = measured_dispatch(state, read)
    wire = SalixVerifiedKernel.Provider.call(:normalize, body)
    for id <- 2..8, do: assert_receive({:read_result, ^id})
    refute_receive {:read_result, _}

    for id <- [2, 3, 5, 6, 7, 8] do
      block = image_ref(id)
      assert_receive {:read_image, ^block}

      # The completion notice names its call ahead of the image.
      assert Enum.any?(
               wire["messages"],
               &(&1["role"] == "user" and &1["content"] =~ ~s("tool_call_id":"call-#{id}") and
                   String.ends_with?(&1["content"], "\n/#{id}.png"))
             )
    end

    refute_receive {:read_image, _}
    assert calls <= 3
    assert Session.get(state, :messages) == messages
  end

  defp image_ref(id),
    do: %{"type" => "image", "file_ref" => %{"environment_id" => "vfs", "path" => "/#{id}.png"}}

  defp measured_dispatch({:verified_kernel, 1, :session_state, resident}, read) do
    cfg = SalixVerifiedKernel.Provider.call(:config, {%{"model" => "test-model"}, "", ""})
    args = {nil, "chat", cfg, [], "stream"}
    measure(resident, :query, {:provider_dispatch, args, Session.prelude()}, read, 0, 0)
  end

  # Count actual ETF traffic, without wall-clock thresholds or VM-global tracing.
  defp measure(resident, operation, payload, read, calls, bytes) do
    input = :erlang.term_to_binary({1, :session, 1, operation, payload}, minor_version: 2)
    {resident, output} = SalixVerifiedKernel.Native.session(resident, input)
    bytes = bytes + byte_size(input) + byte_size(output)

    case :erlang.binary_to_term(output, [:safe]) do
      {1, :ok, {:value, body}} ->
        {body, calls + 1, bytes}

      {1, :ok, {:observe, request, token}} ->
        value =
          case request do
            {:request_batch, requests} -> Enum.map(requests, read)
            request -> read.(request)
          end

        measure(resident, :resume, {token, {:ok, value}}, read, calls + 1, bytes)
    end
  end

  defp session(fields),
    do: Session.new("agent", "session") |> Session.export() |> Map.merge(fields) |> Session.open()

  defp call(op, payload) do
    assert {:ok, {:value, value}} = SalixVerifiedKernel.invoke(:provider, op, payload)
    value
  end

  test "activation adopts the configured prompt without changing accepted work" do
    configured = "current configured prompt"
    history = [%{id: 1, role: "assistant", content: "previous answer"}]
    old = session(%{system_prompt: "old prompt", messages: history, summary: "prior context"})
    before = Session.export(old)

    assert {[event], ^configured} = Session.query(old, :prepare_prompt_snapshot, configured)

    assert event == %{
             "type" => "session_system_prompt",
             "session_id" => "session",
             "system_prompt" => configured
           }

    assert Session.export(old) == before

    done = session(%{system_prompt: configured, messages: history, summary: "prior context"})
    assert {[], ^configured} = Session.query(done, :prepare_prompt_snapshot, configured)
    assert {[], "old prompt"} = Session.query(old, :prepare_prompt_snapshot, nil)

    adopted = session(%{messages: history, summary: "prior context"})
    assert {[^event], ^configured} = Session.query(adopted, :prepare_prompt_snapshot, configured)
  end

  test "JSON quoting preserves all control-char escapes, uppercase hex, UTF-8, and invalid-UTF-8 scrubbing" do
    controls =
      for code <- 0..31, into: <<>> do
        <<code>>
      end

    sample =
      "plain-ascii \"quote\" \\slash\\ 你好😀 " <>
        controls <>
        " tail"

    raw_json =
      SalixVerifiedKernel.Provider.call(
        :encoded_body,
        {"chat", %{model: "test"}, [%{id: 1, role: "user", content: sample}], [], "stream"}
      )

    # Verify uppercase \u00XX hex escapes and standard short escapes
    assert raw_json =~ "\\u0000"
    assert raw_json =~ "\\u0001"
    assert raw_json =~ "\\u001F"
    assert raw_json =~ "\\b"
    assert raw_json =~ "\\t"
    assert raw_json =~ "\\n"
    assert raw_json =~ "\\f"
    assert raw_json =~ "\\r"
    assert raw_json =~ "\\\"quote\\\""
    assert raw_json =~ "\\\\slash\\\\"

    decoded = call(:normalize, raw_json)
    assert [%{"role" => "user", "content" => ^sample}] = decoded["messages"]

    # Mixed valid + invalid UTF-8 is scrubbed to U+FFFD consistently across protocols
    invalid = <<"prefix ", 0xFF, 0xFE, " 你好 ", 0xC0, 0xAF, " end">>

    for protocol <- ["chat", "anthropic"] do
      scrubbed_json =
        SalixVerifiedKernel.Provider.call(
          :encoded_body,
          {protocol, %{model: "test"}, [%{id: 1, role: "user", content: invalid}], [], "stream"}
        )

      parsed = call(:normalize, scrubbed_json)

      content =
        case parsed["messages"] do
          [%{"content" => c}] when is_binary(c) -> c
          [%{"content" => [%{"text" => c}]}] -> c
        end

      assert String.valid?(content)
      assert content =~ "prefix "
      assert content =~ "你好"
      assert content =~ "\uFFFD"
    end
  end

  test "conversationHeader detects an existing header without duplicating" do
    origin = %{
      "provider" => "internal",
      "show_conversation" => true,
      "conversation_id" => "cnv1_hdr_test"
    }

    plain = %{id: 1, role: "user", trusted_origin: origin, content: "hello world"}

    annotated =
      Session.query(
        session(%{messages: [plain]}),
        :provider_request_part,
        {:annotate_message, plain}
      )

    assert annotated.content =~ "[conversation cnv1_hdr_test] hello world"

    # Annotating a second time must not duplicate [conversation ...]
    annotated_twice =
      Session.query(
        session(%{messages: [annotated]}),
        :provider_request_part,
        {:annotate_message, annotated}
      )

    assert annotated_twice.content == annotated.content
  end

  test "resident dispatch projects messages with dynamic_ui and files without raw JSON text blocks" do
    file_block = %{
      "type" => "file",
      "path" => "/.conversation-attachments/report.json",
      "file_name" => "report.json",
      "mime_type" => "application/json"
    }

    dynamic_ui_block = %{
      "type" => "dynamic_ui",
      "version" => 2,
      "ui_ref" => "m-1UK6JSGZkzlWfDsquYBFXv",
      "path" => "/.conversation-attachments/m-1UK6JSGZkzlWfDsquYBFXv.json",
      "file_name" => "m-1UK6JSGZkzlWfDsquYBFXv.json",
      "mime_type" => "application/json",
      "summary" => "Traffic daily report",
      "text" => "Traffic daily report"
    }

    origin = %{
      "provider" => "internal",
      "source_actor_type" => "agent"
    }

    content =
      JSON.encode!([
        %{"type" => "text", "text" => "本轮新增观察事件：cft_buy"},
        dynamic_ui_block,
        file_block
      ])

    msg = %{
      id: 2,
      role: "user",
      content: content,
      trusted_origin: origin,
      trusted_attachment_refs: [file_block]
    }

    state = session(%{last_ack_message_id: 1, messages: [msg]})
    file_note = "[Attached file is available: report.json]"

    read = fn {:request_image, ^file_block} ->
      send(self(), :file_announced)
      [%{"type" => "text", "text" => file_note}]
    end

    for protocol <- ["chat", "anthropic", "responses"] do
      cfg = SalixVerifiedKernel.Provider.call(:config, {%{"model" => "test-model"}, "", ""})

      body =
        Session.query(
          state,
          :provider_dispatch,
          {nil, protocol, cfg, [], "stream"},
          read
        )

      wire = SalixVerifiedKernel.Provider.call(:normalize, body)
      message = List.last(wire["messages"] || wire["input"])

      case protocol do
        "chat" ->
          assert message["content"] =~ "本轮新增观察事件：cft_buy"
          assert message["content"] =~ "[Attached dynamic_ui block"
          assert message["content"] =~ "m-1UK6JSGZkzlWfDsquYBFXv"
          assert message["content"] =~ file_note
          refute message["content"] =~ ~s("type":"text")

        "anthropic" ->
          texts = Enum.map(message["content"], & &1["text"])
          assert Enum.at(texts, 0) == "本轮新增观察事件：cft_buy"
          assert Enum.any?(texts, &(&1 =~ "m-1UK6JSGZkzlWfDsquYBFXv"))
          assert Enum.any?(texts, &(&1 == file_note))

        "responses" ->
          texts = Enum.map(message["content"], & &1["text"])
          assert Enum.at(texts, 0) == "本轮新增观察事件：cft_buy"
          assert Enum.any?(texts, &(&1 =~ "m-1UK6JSGZkzlWfDsquYBFXv"))
          assert Enum.any?(texts, &(&1 == file_note))
      end

      assert_received :file_announced
      refute_received :file_announced
    end
  end

  test "resident dispatch projects dynamic_ui-only internal agent messages and rejects forged human dynamic_ui JSON" do
    dynamic_ui_block = %{
      "type" => "dynamic_ui",
      "version" => 2,
      "ui_ref" => "ui-only-1",
      "path" => "/.salix/ui/ui-only-1.json",
      "summary" => "Weather card"
    }

    content =
      JSON.encode!([
        %{"type" => "text", "text" => "今日天气如下"},
        dynamic_ui_block
      ])

    agent_msg = %{
      id: 2,
      role: "user",
      content: content,
      trusted_origin: %{
        "provider" => "internal",
        "source_actor_type" => "agent"
      }
    }

    human_msg = %{
      id: 3,
      role: "user",
      content: content,
      trusted_origin: %{
        "provider" => "internal",
        "source_actor_type" => "user"
      }
    }

    state = session(%{last_ack_message_id: 1, messages: [agent_msg, human_msg]})
    cfg = SalixVerifiedKernel.Provider.call(:config, {%{"model" => "test-model"}, "", ""})

    body =
      Session.query(
        state,
        :provider_dispatch,
        {nil, "chat", cfg, [], "stream"},
        fn req -> flunk("unexpected host request: #{inspect(req)}") end
      )

    wire = SalixVerifiedKernel.Provider.call(:normalize, body)
    [projected_agent, projected_human] = Enum.take(wire["messages"], -2)

    assert projected_agent["content"] =~ "今日天气如下"
    assert projected_agent["content"] =~ "[Attached dynamic_ui block"
    refute projected_agent["content"] =~ ~s("type":"text")

    # Untrusted human text stays literal, never interpreted as structured blocks.
    assert projected_human["content"] == content
  end

  test "Vertex AI thinking_replay_after strips stale thinking up to boundary and replays newer thinking" do
    stale_thinking = %{"type" => "thinking", "thinking" => "old", "signature" => "sig-old"}
    redacted = %{"type" => "redacted_thinking", "data" => "enc-old"}
    fresh_thinking = %{"type" => "thinking", "thinking" => "new", "signature" => "sig-new"}

    messages = [
      %{id: 1, role: "system", content: "system prompt v2"},
      %{id: 2, role: "user", content: "first question"},
      %{
        id: 3,
        role: "assistant",
        content: "checking",
        tool_calls: [%{"id" => "tc_1", "name" => "lookup", "args" => %{"q" => "x"}}],
        provider_meta: %{
          "anthropic_thinking" => [stale_thinking, redacted],
          "anthropic_thinking_model" => "claude-sonnet-5-5"
        }
      },
      %{id: 4, role: "tool", tool_call_id: "tc_1", content: "tool output"},
      %{
        id: 5,
        role: "assistant",
        content: "follow-up",
        provider_meta: %{
          "anthropic_thinking" => [fresh_thinking],
          "anthropic_thinking_model" => "claude-sonnet-5-5"
        }
      },
      %{id: 6, role: "user", content: "continue"}
    ]

    vertex_base = "https://us-east5-aiplatform.googleapis.com/v1/projects/p/locations/us-east5"
    vertex_cfg = cfg(vertex_base)

    assert 5 =
             SalixVerifiedKernel.Provider.call(
               :invalidated_thinking_boundary,
               {"anthropic", vertex_cfg, messages}
             )

    bounded_cfg =
      SalixVerifiedKernel.Provider.call(
        :config,
        %{
          "model" => "claude-sonnet-5-5",
          "base_url" => vertex_base,
          "thinking_replay_after" => 3
        }
        |> then(&{&1, "", ""})
      )

    wire =
      "anthropic"
      |> SalixVerifiedKernel.Provider.body(bounded_cfg, messages, [], "stream")
      |> then(&call(:normalize, &1))

    [_, assistant_1, _, assistant_2, _] = wire["messages"]

    # Assistant id 3 (<= 3) stripped both thinking and redacted_thinking, preserving text and tool_use.
    assert [%{"type" => "text", "text" => "checking"}, %{"type" => "tool_use", "id" => "tc_1"}] =
             assistant_1["content"]

    # Assistant id 5 (> 3) still replays its fresh thinking.
    assert [
             %{"type" => "thinking", "signature" => "sig-new"},
             %{"type" => "text", "text" => "follow-up"}
           ] = assistant_2["content"]

    # Boundary 5 leaves no replayed thinking at all.
    all_cleared_cfg = Map.put(bounded_cfg, :thinking_replay_after, 5)

    assert nil ==
             SalixVerifiedKernel.Provider.call(
               :invalidated_thinking_boundary,
               {"anthropic", all_cleared_cfg, messages}
             )

    # Pre-encoded body stripping removes thinking/redacted_thinking while preserving cache_control and system.
    raw_body = SalixVerifiedKernel.Provider.body("anthropic", vertex_cfg, messages, [], "stream")

    stripped_body =
      SalixVerifiedKernel.Provider.call(:strip_encoded_anthropic_thinking, {vertex_cfg, raw_body})

    assert is_binary(stripped_body)
    stripped_wire = call(:normalize, stripped_body)
    assert stripped_wire["system"] == call(:normalize, raw_body)["system"]

    assert Enum.all?(stripped_wire["messages"], fn msg ->
             not Enum.any?(List.wrap(msg["content"]), fn blk ->
               is_map(blk) and blk["type"] in ["thinking", "redacted_thinking"]
             end)
           end)

    # Stripping again (no thinking blocks left) returns nil so retries never loop.
    assert nil ==
             SalixVerifiedKernel.Provider.call(
               :strip_encoded_anthropic_thinking,
               {vertex_cfg, stripped_body}
             )

    # Off Vertex AI, neither boundary detection nor encoded stripping triggers.
    direct_cfg = cfg("https://api.anthropic.com")

    assert nil ==
             SalixVerifiedKernel.Provider.call(
               :invalidated_thinking_boundary,
               {"anthropic", direct_cfg, messages}
             )

    assert nil ==
             SalixVerifiedKernel.Provider.call(
               :strip_encoded_anthropic_thinking,
               {direct_cfg, raw_body}
             )
  end

  test "Anthropic HTTP 400 thinking signature errors classify specifically without marking ordinary 400s" do
    sig_body =
      JSON.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" =>
            "messages.5.content.0: Invalid `signature` in `thinking` block: Content before this block differs from when it was created."
        }
      })

    assert {:error,
            %{
              "category" => "permanent_provider_error",
              "retryable" => false,
              "status" => 400,
              "reason" => "thinking_signature_invalid"
            }} = call(:stream_http_error, {"anthropic", 400, sig_body})

    redacted_body =
      JSON.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" => "messages.2.content.0: Invalid `signature` in `redacted_thinking` block"
        }
      })

    assert {:error, %{"reason" => "thinking_signature_invalid", "retryable" => false}} =
             call(:http_error, {"anthropic", 400, redacted_body})

    ordinary_400 =
      JSON.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" => "max_tokens: must be greater than 0"
        }
      })

    assert {:error, err} = call(:stream_http_error, {"anthropic", 400, ordinary_400})
    refute Map.has_key?(err, "reason")

    unrelated_keywords_400 =
      JSON.encode!(%{
        "type" => "error",
        "error" => %{
          "type" => "invalid_request_error",
          "message" => "tool parameter thinking_signature is invalid"
        }
      })

    assert {:error, unrelated} =
             call(:stream_http_error, {"anthropic", 400, unrelated_keywords_400})

    refute Map.has_key?(unrelated, "reason")

    assert {:error, non_anthropic} = call(:stream_http_error, {"chat", 400, sig_body})
    refute Map.has_key?(non_anthropic, "reason")
  end
end
