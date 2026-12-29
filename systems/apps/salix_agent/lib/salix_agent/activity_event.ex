defmodule SalixAgent.ActivityEvent do
  @moduledoc """
  Emits fine-grained agent activity signals (thinking / tool execution /
  messaging / idle) over `SalixAgent.Notifier` as `{:activity, map}` while a
  round runs, so an authorized status surface can show live "thinking" and
  "calling tool X" states between the user's Message and any later explicit
  provider send.

  The map shape mirrors Willow's `StreamActivity` (the commaboard frontend's
  `WebAgentAssistantActivity` contract): `phase` / `status` / `action` /
  `summary` / `summary_class` / `goal`, `tool_name` / `tool_call_id`, `display_strength` /
  `display_priority` / `display_hold_ms`, `producer_epoch`, `sequence`,
  `updated_at`. Aggregate frames emit `agent_id` / `session_id` only. A fully
  authorized source activation additionally emits its exact
  `agent_group_id`, `conversation_id`, `participant_id`, `response_key`,
  and ordered `source_message_ids`; partial owner scopes are never projected.
  An external runtime's activity (`external/3`) adds `runtime_kind:
  "external"`.

  Execution `action` / `summary` text is an English fallback for consumers
  that cannot localize. Comma clients word tool activity in the reader's
  language from `tool_name`, and show `goal` (the model's own label for an
  `env.exec` call) when present. A tool identifier is never user copy.

  Emission is best-effort: `Notifier.notify/2` rescues consumer failures, so a
  bad subscriber never breaks a round.

  The source-bound Activity v2 identity and producer cursor are modeled in
  `tla/salix/ActivityPresentation.tla`. Summary authority, public-history
  admission, and non-public egress sanitization are modeled in
  `tla/salix/ActivitySummaryAuthority.tla`.
  """

  alias SalixAgent.Notifier

  @strength_strong "strong"
  @strength_weak "weak"

  @priority_transition "transition"
  @priority_work "work"
  @priority_high "high"

  @default_work_hold_ms 5_000

  # Conversation replies are posted via this tool, so execution surfaces as a
  # "messaging" activity rather than an opaque tool execution. The IM adapter
  # emits it only after the exact-call permit and target validation. Raw tool
  # JSON is never public; Round may separately project only the decoded plain
  # text of an exact source-bound internal send into Participant draft status.
  @reply_tool "im_api.internal.send_message"

  # A reasoning tail longer than this is cut mid-thought anyway; keep the
  # status line to roughly one sentence.
  @reasoning_summary_max_chars 140
  @public_activity_prose_max_codepoints 512

  @summary_class_none "none"
  @summary_class_generic "generic"
  @summary_class_public "public"

  @doc """
  Agent is reasoning before producing a reply or tool call. `public_summary`
  is optional provider-designated public summary text. Raw provider reasoning
  must never be passed here; without a public summary the event stays generic.
  """
  @spec thinking(String.t(), String.t(), String.t() | nil, map() | nil) :: :ok
  def thinking(agent_id, session_id, public_summary \\ nil, activation_scope \\ nil) do
    emit(
      agent_id,
      session_id,
      thinking_attrs(reasoning_summary(public_summary)),
      activation_scope
    )
  end

  defp thinking_attrs(summary) do
    %{
      phase: "thinking",
      action: "Thinking",
      summary: summary || "Thinking",
      summary_class: if(summary, do: @summary_class_public, else: @summary_class_generic),
      status: "running",
      display_strength: @strength_weak
    }
  end

  # The tail of the reasoning stream, as one displayable line: last non-empty
  # line, markdown-ish heading/bullet markers stripped, capped in length
  # (keeping the END — the freshest thought — when the line runs long).
  defp reasoning_summary(reasoning) when is_binary(reasoning) do
    line =
      reasoning
      |> String.split(~r/\r?\n/)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> List.last()

    case line && String.replace(line, ~r/^[#>*-]+\s*/, "") do
      nil ->
        nil

      trimmed ->
        summary =
          cond do
            trimmed == "" ->
              nil

            String.length(trimmed) <= @reasoning_summary_max_chars ->
              trimmed

            true ->
              "…" <>
                String.slice(trimmed, -@reasoning_summary_max_chars, @reasoning_summary_max_chars)
          end

        bound_public_activity_prose(summary)
    end
  end

  defp reasoning_summary(_reasoning), do: nil

  # Comma and every client enforce the public wire budget in Unicode code
  # points. Preserve the existing human-facing grapheme truncation above, then
  # close the producer boundary for pathological combining-mark clusters too.
  defp bound_public_activity_prose(nil), do: nil

  defp bound_public_activity_prose(value) do
    codepoints = String.codepoints(value)

    if length(codepoints) <= @public_activity_prose_max_codepoints do
      value
    else
      "…" <> grapheme_suffix_within_codepoints(value, @public_activity_prose_max_codepoints - 1)
    end
  end

  defp grapheme_suffix_within_codepoints(value, budget) do
    value
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn grapheme, {suffix, size} ->
      next_size = size + length(String.codepoints(grapheme))

      if next_size <= budget,
        do: {:cont, {[grapheme | suffix], next_size}},
        else: {:halt, {suffix, size}}
    end)
    |> elem(0)
    |> Enum.join()
  end

  @doc "Agent is composing a visible reply."
  @spec typing(String.t(), String.t(), map() | nil) :: :ok
  def typing(agent_id, session_id, activation_scope \\ nil) do
    emit(agent_id, session_id, typing_attrs(), activation_scope)
  end

  defp typing_attrs do
    %{
      phase: "messaging",
      action: "Typing",
      summary: "Typing",
      summary_class: @summary_class_generic,
      status: "running",
      display_strength: @strength_strong
    }
  end

  @doc """
  An external runtime (a CMFT machine) is working on the Session: `:typing`
  while it composes a visible reply, `{:tool, call}` while it runs a tool,
  `:thinking` otherwise. The activity says
  `"runtime_kind" => "external"`: no round of the Session's own owner made
  it, so the owner's state does not describe it
  (`SalixAgent.AgentActor.participant_realtime_snapshot/3`). It carries no
  activation scope. `idle/3` clears it.
  """
  @spec external(String.t(), String.t(), :typing | :thinking | {:tool, map()}) :: :ok
  def external(agent_id, session_id, :typing),
    do: emit(agent_id, session_id, Map.put(typing_attrs(), :runtime_kind, "external"), nil)

  def external(agent_id, session_id, :thinking),
    do: emit(agent_id, session_id, Map.put(thinking_attrs(nil), :runtime_kind, "external"), nil)

  # A step of the external turn: `call` (`name`, `id`, `args`) is the tool it
  # runs now, named as a Comma tool (`external_tool_name/1` names a machine's
  # own tools). A tool that sends a message reads as composing.
  def external(agent_id, session_id, {:tool, call}) when is_map(call) do
    name = activity_tool_name(call)

    cond do
      is_nil(name) ->
        :ok

      send_tool?(name) ->
        external(agent_id, session_id, :typing)

      true ->
        emit(
          agent_id,
          session_id,
          call |> execution_attrs(name) |> Map.put(:runtime_kind, "external"),
          nil
        )
    end
  end

  def external(_agent_id, _session_id, _step), do: :ok

  @doc """
  The Comma tool name for a tool an external runtime runs on its own machine
  (Claude Code's or Codex's, an MCP tool as `mcp__<server>__<tool>`), by the
  kind of work it does: `env.exec`, `fs.read_file`, `fs.list_files`,
  `fs.edit_file`, `fs.write_file`, `web.search`, `web.read_pages`,
  `image.generate`, `video.generate`, `audio.generate`, `runtime.delegate`,
  `runtime.plan`, else `runtime.tool`. Nil for no name.
  """
  @spec external_tool_name(term()) :: String.t() | nil
  def external_tool_name(raw) when is_binary(raw) do
    lower = raw |> String.trim() |> String.downcase()

    name =
      case String.split(lower, "__", parts: 3) do
        ["mcp", _server, tool] when tool != "" -> tool
        _other -> lower
      end

    starts = fn prefixes -> String.starts_with?(name, prefixes) end

    cond do
      name == "" ->
        nil

      # Before the prefixes: a server's own name may begin with one (`runway`).
      media = media_tool_name(lower) ->
        media

      starts.(~w(grep glob ls list search_files)) ->
        "fs.list_files"

      starts.(~w(read view stat)) ->
        "fs.read_file"

      starts.(~w(write)) ->
        "fs.write_file"

      starts.(~w(edit multiedit apply_patch notebookedit delete copy)) ->
        "fs.edit_file"

      starts.(~w(bash shell exec local_shell unified_exec run)) ->
        "env.exec"

      starts.(~w(websearch web_search search_query image_query)) ->
        "web.search"

      starts.(~w(webfetch fetch browse)) ->
        "web.read_pages"

      starts.(~w(task agent spawn)) ->
        "runtime.delegate"

      starts.(~w(todowrite update_plan plan)) ->
        "runtime.plan"

      true ->
        "runtime.tool"
    end
  end

  def external_tool_name(_raw), do: nil

  # What makes an image, a video or a sound, by the last part of its name:
  # a reader waits for the thing made, whichever server or plugin makes it.
  # The whole of that part: what only asks after one (`generate_video_status`)
  # or writes words for one (`generate_image_prompt`) brings none.
  @media_makers [
    {"image.generate",
     ~w(image_generate generate_image create_image image_generation text_to_image
        image_to_image)},
    {"video.generate",
     ~w(video_generate generate_video create_video video_generation text_to_video
        image_to_video)},
    {"audio.generate",
     ~w(audio_generate generate_audio create_audio audio_generation text_to_audio
        text_to_speech speech_to_speech text_to_dialogue generate_speech create_speech
        synthesize_speech text_to_sound text_to_sound_effect generate_sound
        generate_sound_effect create_sound_effect generate_music create_music
        music_generate music_generation text_to_music compose_music)}
  ]

  defp media_tool_name(name) do
    lower = String.downcase(name)
    [leaf | servers] = lower |> String.split([".", "__"]) |> Enum.reverse()
    leaf = String.replace(leaf, "-", "_")

    # Many servers put their own name before each of their tools.
    own =
      with [vendor, rest] <- String.split(leaf, "_", parts: 2),
           true <- Enum.any?(servers, &String.contains?(&1, vendor)) do
        rest
      else
        _other -> leaf
      end

    Enum.find_value(@media_makers, fn {tool, makers} ->
      if lower == tool or
           Enum.any?(makers, &(names_maker?(leaf, &1) or names_maker?(own, &1))),
         do: tool
    end)
  end

  # `maker` itself, of many, from or with something, or of a version.
  defp names_maker?(leaf, maker) do
    case String.replace_prefix(leaf, maker, "") do
      ^leaf -> false
      rest -> rest |> drop_version() |> names_no_other_work?()
    end
  end

  defp drop_version("_v" <> version = rest) do
    case Integer.parse(version) do
      {_number, rest} -> rest
      :error -> rest
    end
  end

  defp drop_version(rest), do: rest

  defp names_no_other_work?(rest),
    do: rest in ["", "s"] or String.starts_with?(rest, ~w(_from_ _with_ _using_))

  @doc """
  Emit an "execution" running activity for each non-reply tool about to run.
  The reply tool is skipped here because the validated IM adapter boundary
  emits its messaging activity; raw tool arguments are never an activity
  payload.
  """
  @spec tool_calls_started(String.t(), String.t(), [map()], map() | nil) :: :ok
  def tool_calls_started(agent_id, session_id, tool_calls, activation_scope \\ nil) do
    for call <- tool_calls, name = activity_tool_name(call), name != nil, not reply_call?(call) do
      emit(agent_id, session_id, execution_attrs(call, name), activation_scope)
    end

    :ok
  end

  defp execution_attrs(call, name) do
    goal = call_goal(name, call)
    action = goal || describe_tool(name)

    %{
      phase: "execution",
      action: action,
      summary: action,
      summary_class: @summary_class_public,
      goal: goal,
      target: call_target(name, call),
      status: "running",
      tool_name: name,
      tool_call_id: call_id(call),
      display_strength: @strength_strong
    }
  end

  # A tool of an IM provider that sends, replies or posts (an external turn
  # answers only through such tools).
  defp send_tool?(name) do
    name == @reply_tool or
      (String.starts_with?(name, "im_api.") and
         name |> String.split(".") |> List.last() |> String.match?(~r/^(send|reply|post)_/))
  end

  @doc "Emit a failed execution activity for each errored non-reply result."
  @spec tool_calls_finished(String.t(), String.t(), [map()], map() | nil) :: :ok
  def tool_calls_finished(agent_id, session_id, results, activation_scope \\ nil) do
    for result <- results,
        errored?(result),
        name = result_name(result),
        name != nil,
        name != @reply_tool do
      emit(
        agent_id,
        session_id,
        %{
          phase: "execution",
          action: "Hit a wall",
          summary: describe_tool(name),
          summary_class: @summary_class_public,
          status: "failed",
          tool_name: name,
          tool_call_id: result_id(result),
          display_strength: @strength_strong
        },
        activation_scope
      )
    end

    :ok
  end

  @doc "The model request failed before the agent could commit a reply."
  @spec llm_failed(String.t(), String.t(), map() | nil) :: :ok
  def llm_failed(agent_id, session_id, activation_scope \\ nil) do
    emit(
      agent_id,
      session_id,
      %{
        phase: "thinking",
        summary_class: @summary_class_generic,
        status: "failed",
        display_strength: @strength_strong
      },
      activation_scope
    )
  end

  @doc "Turn settled — clear the activity surface for this session."
  @spec idle(String.t(), String.t(), map() | nil) :: :ok
  def idle(agent_id, session_id, activation_scope \\ nil) do
    emit(
      agent_id,
      session_id,
      %{
        phase: "idle",
        status: "idle",
        summary_class: @summary_class_none,
        display_strength: @strength_weak
      },
      activation_scope
    )
  end

  defp emit(agent_id, session_id, attrs, activation_scope)
       when is_binary(agent_id) and is_binary(session_id) do
    attrs = bound_public_activity_attrs(attrs)
    phase = attrs[:phase]
    status = attrs[:status]
    tool_name = present(attrs[:tool_name])
    priority = display_priority(phase, status, tool_name)
    producer_epoch = SalixAgent.ActivitySurface.producer_epoch()

    activity =
      %{
        "agent_id" => agent_id,
        "session_id" => session_id,
        "conversation_id" => nil,
        "phase" => phase,
        "status" => status,
        "action" => attrs[:action],
        "summary" => attrs[:summary],
        "summary_class" => normalize_summary_class(attrs[:summary_class]),
        "goal" => attrs[:goal],
        "target" => attrs[:target],
        "tool_name" => tool_name,
        "tool_call_id" => present(attrs[:tool_call_id]),
        "display_strength" => normalize_strength(attrs[:display_strength]),
        "display_priority" => priority,
        "display_hold_ms" => hold_ms(priority),
        "runtime_kind" => attrs[:runtime_kind],
        "producer_epoch" => producer_epoch,
        "sequence" => SystemsRuntime.Proc.unique_integer([:monotonic, :positive]),
        "updated_at" => SystemsClock.system_time(:millisecond) / 1000
      }
      |> Map.merge(activity_v2_scope(activation_scope, producer_epoch))
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()

    # The surface cache lets late subscribers (page refresh, SSE reconnect)
    # seed from the current state instead of waiting for the next signal.
    SalixAgent.ActivitySurface.put(activity)
    SalixAgent.SessionActivity.notify(agent_id, session_id)
    Notifier.notify(agent_id, {:activity, activity})
  end

  defp emit(_agent_id, _session_id, _attrs, _activation_scope), do: :ok

  defp bound_public_activity_attrs(%{summary_class: @summary_class_public} = attrs) do
    Enum.reduce([:action, :summary, :goal, :target, :tool_name], attrs, fn field, bounded ->
      case Map.fetch(bounded, field) do
        {:ok, value} when is_binary(value) ->
          Map.put(bounded, field, bound_public_activity_prose(value))

        _missing_or_nonbinary ->
          bounded
      end
    end)
  end

  defp bound_public_activity_attrs(attrs), do: attrs

  # Activity v2 is an all-or-nothing source-activation projection. Never copy a
  # partial scope: Comma's conversation SSE accepts only this complete composite.
  defp activity_v2_scope(scope, producer_epoch) when is_map(scope) do
    if SalixAgent.VisibleReplyScope.valid_activation_scope?(scope) and
         is_binary(producer_epoch) and producer_epoch != "" and byte_size(producer_epoch) <= 128 do
      %{
        "agent_group_id" => scope["agent_group_id"] || scope[:agent_group_id],
        "conversation_id" => scope["conversation_id"] || scope[:conversation_id],
        "participant_id" => scope["participant_id"] || scope[:participant_id],
        "response_key" => scope["response_identity"] || scope[:response_identity],
        "source_message_ids" => scope["source_message_ids"] || scope[:source_message_ids]
      }
    else
      %{}
    end
  end

  defp activity_v2_scope(_scope, _producer_epoch), do: %{}

  # Display priority drives client ordering/iconography; mirrors Willow's
  # displayPriorityForActivity.
  defp display_priority(phase, status, tool_name) do
    cond do
      normalize(status) in ["failed", "error", "waiting"] -> @priority_high
      normalize(phase) == "messaging" -> @priority_high
      normalize(phase) == "execution" and tool_name != nil -> @priority_work
      true -> @priority_transition
    end
  end

  defp hold_ms(@priority_work), do: @default_work_hold_ms
  defp hold_ms(_priority), do: 0

  defp normalize_strength(value) do
    case normalize(value) do
      @strength_weak -> @strength_weak
      _ -> @strength_strong
    end
  end

  # `private` is intentionally not a wire value. Unknown producer input loses
  # summary authority instead of being inferred from the text payload.
  defp normalize_summary_class(value)
       when value in [@summary_class_generic, @summary_class_public],
       do: value

  defp normalize_summary_class(_value), do: @summary_class_none

  # `env.exec` calls carry a short `description` the model writes for the
  # user, already phrased as an ongoing action ("Checking logs"). It becomes
  # the call's `goal` and English text verbatim. The call is inspected before
  # dispatcher validation, so the label's length is capped here rather than
  # trusted.
  @exec_description_max_chars 40

  defp call_goal("env.exec", call) do
    case present(call_args(call)["description"]) do
      nil -> nil
      description -> String.slice(description, 0, @exec_description_max_chars)
    end
  end

  defp call_goal(_name, _call), do: nil

  # What a call works on, for clients to word: the search query, the site of
  # the first page read, or the name of the file read. Runtime files stay out.
  @target_max_chars 60
  defp call_target("web.search", call), do: bounded_target(call_args(call)["query"])

  defp call_target("web.read_pages", call) do
    args = call_args(call)

    with url when is_binary(url) <- first_read_pages_url(args),
         %URI{host: host} when is_binary(host) and host != "" <- URI.parse(url) do
      host |> String.replace_prefix("www.", "") |> bounded_target()
    else
      _other -> nil
    end
  end

  defp call_target("fs.read_file", call) do
    case present(call_args(call)["path"]) do
      "/.runtime" <> _runtime -> nil
      nil -> nil
      path -> path |> String.trim_trailing("/") |> Path.basename() |> bounded_target()
    end
  end

  defp call_target("im_api.internal.task.create", call),
    do: bounded_target(call_args(call)["title"])

  defp call_target(_name, _call), do: nil

  defp first_read_pages_url(args) do
    from_urls =
      case args["urls"] do
        urls when is_list(urls) ->
          Enum.find_value(urls, fn
            u when is_binary(u) -> present(u)
            _ -> nil
          end)

        urls when is_binary(urls) ->
          urls
          |> String.split(",")
          |> Enum.find_value(&present/1)

        _ ->
          nil
      end

    from_urls || present(args["url"])
  end

  defp bounded_target(value) do
    case present(value) do
      nil -> nil
      text -> text |> String.replace(~r/\s+/u, " ") |> String.slice(0, @target_max_chars)
    end
  end

  # A "call" envelope nests the target tool's arguments under "params".
  defp call_args(call) do
    args = call[:args] || call["args"]
    args = if is_map(args), do: args, else: %{}

    case call_name(call) do
      "call" ->
        case args[:params] || args["params"] do
          params when is_map(params) -> params
          _not_a_map -> %{}
        end

      _direct ->
        args
    end
  end

  # English fallback text for a tool. Kept intentionally small: anything not
  # mapped reads "Working", because a tool identifier means nothing to a user.
  defp describe_tool(name) do
    case name do
      "env.exec" -> "Running a command"
      "env.copy" -> "Copying files"
      "fs.read_file" -> "Reading a file"
      "fs.write_file" -> "Writing a file"
      "fs.edit_file" -> "Editing a file"
      "fs.list_files" -> "Looking through files"
      "web.search" -> "Searching the web"
      "web.read_pages" -> "Reading web pages"
      "oauth.request_authorization" -> "Requesting access"
      "im_api.internal.task.create" -> "Handing off a task"
      "runtime.delegate" -> "Handing off work"
      "runtime.plan" -> "Planning"
      _ -> "Working"
    end
  end

  defp reply_call?(call) when is_map(call) do
    case call_name(call) do
      @reply_tool ->
        true

      "call" ->
        args = call[:args] || call["args"] || %{}
        to_string(args[:tool] || args["tool"] || "") == @reply_tool

      _ ->
        false
    end
  end

  defp reply_call?(_call), do: false

  defp call_name(call) when is_map(call), do: present(call[:name] || call["name"])

  defp activity_tool_name(call) when is_map(call) do
    case call_name(call) do
      "call" ->
        args = call[:args] || call["args"] || %{}
        plugin_media_name(present(args[:tool] || args["tool"])) || "call"

      other ->
        plugin_media_name(other)
    end
  end

  defp activity_tool_name(_), do: nil

  # A plugin's tool that makes media reads as the media it makes.
  defp plugin_media_name("mcp." <> _ = name), do: media_tool_name(name) || name
  defp plugin_media_name(name), do: name

  defp call_id(call) when is_map(call),
    do: present(call[:id] || call["id"] || call[:tool_call_id] || call["tool_call_id"])

  defp call_id(_), do: nil

  defp result_name(result) when is_map(result) do
    plugin_media_name(
      present(result[:name] || result["name"] || result[:tool_name] || result["tool_name"])
    )
  end

  defp result_name(_), do: nil

  defp result_id(result) when is_map(result),
    do: present(result[:id] || result["id"] || result[:tool_call_id] || result["tool_call_id"])

  defp result_id(_), do: nil

  defp errored?(result) when is_map(result) do
    result[:error] == true or result["error"] == true or
      normalize(result[:status] || result["status"]) in ["error", "failed"]
  end

  defp errored?(_), do: false

  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize(_), do: nil

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_), do: nil

  @doc false
  def reply_tool, do: @reply_tool
end
