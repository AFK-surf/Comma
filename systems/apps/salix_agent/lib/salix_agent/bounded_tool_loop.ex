defmodule SalixAgent.BoundedToolLoop do
  @moduledoc """
  Stateless, in-memory bounded tool-calling loop over `SalixAgent.LLM.complete/4`.

  Executes at most `max_steps` model turns and at most `max_tool_calls_per_step`
  dispatched tool calls per step without creating or mutating any persisted
  Session or Conversation. Every tool call intent, withheld refusal, and tool
  result is archived through `SalixAgent.EventArchive.Emit`.
  """

  alias SalixAgent.EventArchive.Emit
  alias SalixAgent.LLM

  @default_max_steps 5
  @default_max_tool_calls_per_step 8

  @type dispatch_fun :: (String.t(), map() -> map())
  @type parse_fun :: (String.t() -> term())

  @doc """
  Runs a bounded LLM tool loop.

  Options:
    * `:dispatch_tool` — `(name, args -> map())` callback for allowed tools (required).
    * `:archive_ctx` — map passed to `SalixAgent.EventArchive.Emit` (defaults to `identity`).
    * `:max_steps` — maximum LLM steps (default `#{@default_max_steps}`).
    * `:max_tool_calls_per_step` — max tool calls dispatched per step (default `#{@default_max_tool_calls_per_step}`).
    * `:parse_final` — optional `(text -> term())` parser; defaults to `fn text -> {:ok, text} end`.
    * `:max_steps_error` — error returned when tool calls continue at `step >= max_steps` (default `{:error, :max_steps_exceeded}`).
    * `:llm_complete` — optional 4-arity override for `SalixAgent.LLM.complete/4` (tests).
  """
  @spec run([map()], [map()], term(), map(), keyword()) :: term()
  def run(messages, tools, llm_opts, identity, opts \\ [])
      when is_list(messages) and is_list(tools) and is_map(identity) and is_list(opts) do
    ctx = %{
      dispatch_tool: Keyword.fetch!(opts, :dispatch_tool),
      archive_ctx: Keyword.get(opts, :archive_ctx, identity),
      max_steps: Keyword.get(opts, :max_steps, @default_max_steps),
      max_tool_calls_per_step:
        Keyword.get(opts, :max_tool_calls_per_step, @default_max_tool_calls_per_step),
      parse_final: Keyword.get(opts, :parse_final),
      max_steps_error: Keyword.get(opts, :max_steps_error, {:error, :max_steps_exceeded}),
      llm_complete: Keyword.get(opts, :llm_complete, &LLM.complete/4)
    }

    run_loop(messages, tools, llm_opts, identity, ctx, 1)
  end

  defp run_loop(messages, tools, llm_opts, identity, ctx, step) do
    case ctx.llm_complete.(messages, tools, llm_opts, identity) do
      {:final, text} ->
        finish(text, ctx.parse_final)

      {:final, text, _trace} ->
        finish(text, ctx.parse_final)

      {:final, text, _provider, _trace} ->
        finish(text, ctx.parse_final)

      {:assistant, text, []} ->
        finish(text, ctx.parse_final)

      {:assistant, text, [], _provider_meta} ->
        finish(text, ctx.parse_final)

      {:assistant, text, [], _provider_meta, _trace} ->
        finish(text, ctx.parse_final)

      {:assistant, text, calls} when is_list(calls) ->
        continue_with_tools(messages, tools, llm_opts, identity, ctx, step, text, calls, nil)

      {:assistant, text, calls, provider_meta} when is_list(calls) ->
        continue_with_tools(
          messages,
          tools,
          llm_opts,
          identity,
          ctx,
          step,
          text,
          calls,
          provider_meta
        )

      {:assistant, text, calls, provider_meta, _trace} when is_list(calls) ->
        continue_with_tools(
          messages,
          tools,
          llm_opts,
          identity,
          ctx,
          step,
          text,
          calls,
          provider_meta
        )

      {:error, {:billing_unavailable, _decision} = billing_error} ->
        {:error, billing_error}

      {:error, _meta} ->
        {:error, :model_failed}

      _other ->
        {:error, :unexpected_model_result}
    end
  end

  defp finish(text, nil), do: {:ok, if(is_binary(text), do: text, else: "")}
  defp finish(text, parse_fun) when is_function(parse_fun, 1), do: parse_fun.(text)

  defp continue_with_tools(
         _messages,
         _tools,
         _llm_opts,
         _identity,
         %{max_steps: max_steps, max_steps_error: max_steps_error},
         step,
         _text,
         _calls,
         _provider_meta
       )
       when step >= max_steps do
    max_steps_error
  end

  defp continue_with_tools(
         messages,
         tools,
         llm_opts,
         identity,
         ctx,
         step,
         text,
         calls,
         provider_meta
       ) do
    normalized_calls = Enum.map(calls, &normalize_tool_call/1)
    allowed_names = MapSet.new(tools, & &1["name"])

    assistant_msg =
      %{
        role: "assistant",
        content: if(is_binary(text), do: text, else: ""),
        tool_calls: normalized_calls
      }
      |> then(fn msg ->
        if is_map(provider_meta), do: Map.put(msg, :provider_meta, provider_meta), else: msg
      end)

    classified =
      normalized_calls
      |> Enum.with_index()
      |> Enum.map(fn {call, idx} ->
        cond do
          idx >= ctx.max_tool_calls_per_step ->
            {:withheld, call, %{"error" => "too_many_tool_calls"}}

          not MapSet.member?(allowed_names, call["name"]) ->
            {:withheld, call, %{"error" => "tool_not_allowed"}}

          true ->
            {:dispatch, call}
        end
      end)

    dispatched_calls =
      for {:dispatch, call} <- classified, do: call

    withheld_entries =
      for {:withheld, call, result} <- classified,
          do: %{"call" => call, "result" => result}

    # Archive tool call intent before executing any tool (matches SalixAgent.Tools.execute/2).
    _ = Emit.tool_calls(ctx.archive_ctx, dispatched_calls)
    _ = Emit.withheld_tool_calls(ctx.archive_ctx, withheld_entries)

    {tool_msgs, archived_results} =
      Enum.reduce(classified, {[], []}, fn entry, {msgs, res} ->
        {call, result} =
          case entry do
            {:dispatch, call} -> {call, ctx.dispatch_tool.(call["name"], call["args"])}
            {:withheld, call, refusal} -> {call, refusal}
          end

        tool_msg = %{
          role: "tool",
          tool_call_id: call["id"],
          content: Jason.encode!(result)
        }

        archived_result = %{
          "tool_call_id" => call["id"],
          "name" => call["name"],
          "result" => result
        }

        {[tool_msg | msgs], [archived_result | res]}
      end)

    _ = Emit.tool_results(ctx.archive_ctx, Enum.reverse(archived_results))

    run_loop(
      messages ++ [assistant_msg | Enum.reverse(tool_msgs)],
      tools,
      llm_opts,
      identity,
      ctx,
      step + 1
    )
  end

  defp normalize_tool_call(call) when is_map(call) do
    id = call[:id] || call["id"] || "call"
    name = call[:name] || call["name"] || ""
    args = call[:args] || call["args"] || call[:arguments] || call["arguments"] || %{}

    %{
      "id" => to_string(id),
      "name" => to_string(name),
      "args" => if(is_map(args), do: args, else: %{})
    }
  end
end
