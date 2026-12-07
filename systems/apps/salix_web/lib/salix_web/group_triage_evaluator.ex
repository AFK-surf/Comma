defmodule SalixWeb.GroupTriageEvaluator do
  @moduledoc """
  The release's `SalixIM.Ports.GroupTriageEvaluator`: one call to the
  Router's analyze model (`SalixAgent.AnalyzeLLM`, the main model when none is
  set) through `SalixAgent.LLM.complete/4`, with the batch's archive identity,
  billed as system work of the Router.

  Shares the platform-neutral unaddressed-message restraint and public voice
  rules from `SalixAgent.SlackParticipationPrompt` and adapts action semantics
  to the requesting adapter's declared `capabilities`.
  """

  @behaviour SalixIM.Ports.GroupTriageEvaluator

  alias SalixAgent.{LLM, SlackParticipationPrompt}

  @max_tokens 1_600

  @impl true
  def evaluate(request, identity, opts \\ []) when is_map(request) and is_map(identity) do
    identity = Map.take(identity, [:tenant_id, :agent_id, :session_id, :round_id])
    resolver = Keyword.get(opts, :analyze_llm, SalixAgent.AnalyzeLLM)

    with {:ok, llm_opts} <- resolver.resolve(identity.agent_id) do
      messages = [
        %{role: "system", content: system_prompt(request)},
        %{role: "user", content: Jason.encode!(request)}
      ]

      case LLM.complete(messages, [], opts(llm_opts, identity), identity) do
        {:final, text} -> decision(text)
        {:final, text, _trace} -> decision(text)
        {:final, text, _provider, _trace} -> decision(text)
        {:assistant, text, _calls} -> decision(text)
        {:assistant, text, _calls, _meta} -> decision(text)
        {:assistant, text, _calls, _meta, _trace} -> decision(text)
        {:error, _meta} -> {:error, :model_failed}
        _other -> {:error, :unexpected_model_result}
      end
    else
      _error -> {:error, :model_unavailable}
    end
  end

  @doc false
  def system_prompt(request) when is_map(request) do
    {reply_guidance, delegate_guidance} = escalation_guidance(request)

    """
    You watch a group chat for your team. People there did not address you.
    Read the newest messages in "messages" and choose exactly one action:

    - "silence": add nothing. This is the default unless you are sure you help.
      Give "reason_code": one of the silence reasons in the input.
    - "reaction": acknowledge the newest message with one emoji. Give
      "emoji_type": one exact value from "expression_context.allowed_emojis"
      (or "allowed_emoji"). When "expression_context" is present, follow its
      "guidance": prefer a fitting team or group custom emoji when its name or
      observed use makes the meaning clear, and never invent or guess emoji
      names or custom emoji IDs that are not listed.
    - "reply": #{reply_guidance} Give "text". Reply only with a useful, correct
      addition grounded in the conversation or "team_knowledge" that nobody has
      already given.
    - "delegate": #{delegate_guidance} Give "task_title" (short) and
      "task_prompt" (what to find out and for whom).

    ## Restraint on unaddressed messages

    #{String.trim(SlackParticipationPrompt.unaddressed_restraint_rules())}

    ## Voice for replies

    #{String.trim(SlackParticipationPrompt.group_triage_voice_rules())}

    ## Context and shared team knowledge

    - If "recent_context" is present, it contains earlier messages from the same
      chat or thread for background reference only: do not respond to messages in
      "recent_context" directly, and decide strictly for the newest messages in
      "messages".
    - A message with "reply_to_message_id" quotes that earlier message, which is
      in "recent_context" or "messages": read the two together ("same here",
      "how do I fix this" refers to the quoted message).
    - If "team_context" is present, use it to judge whether the topic fits your
      team's responsibilities.
    - If "team_knowledge" is present, it contains active project-scoped facts
      and decisions for your Swarm. Use it to answer directly when it cleanly
      settles a question without needing tools.
    - Optionally include "context_candidates" (array of at most 2 concise items)
      ONLY when "messages" explicitly states a durable team fact or decision
      worth recording into shared Swarm knowledge. Each item must have:
      {"kind":"project_fact"|"decision","subject":"...","value":"<= 200 chars concise summary","confidence":"explicit"|"inferred","source_message_ids":["<id from messages>"]}.
      Discussion or transient chatter alone is not durable knowledge; omit
      "context_candidates" when nothing durable was stated.

    Never repeat what someone already answered. Answer with one JSON object and
    nothing else, for example {"kind":"silence","reason_code":"ambient_chatter"}.
    """
  end

  defp escalation_guidance(%{"capabilities" => %{"thread_escalation" => "router_reply"}}) do
    {
      "reply directly to the newest message, briefly, in the language of the chat.",
      "the request fits your team and needs your team's tools, APIs, or data; handing off passes it to your team's Router to look up and answer."
    }
  end

  defp escalation_guidance(_request) do
    {
      "answer in the newest message's thread, briefly, in the language of the chat.",
      "the request needs your team's tools or data, or an investigation that takes more than one message; delegating opens a Task bound to this thread."
    }
  end

  # System work of the Router, metered under its own entrypoint.
  defp opts(llm_opts, identity) when is_map(llm_opts) do
    llm_opts
    |> Map.put_new("max_tokens", @max_tokens)
    |> Map.put("billing_context", billing(identity))
    # The metering entrypoint keeps its first name so usage stays one series.
    |> Map.put("entrypoint", "lark_suite_triage")
    |> Map.put("actor_type", "system")
  end

  defp opts(llm_opts, identity) when is_list(llm_opts) do
    llm_opts
    |> Keyword.put_new(:max_tokens, @max_tokens)
    |> Keyword.put(:billing_context, billing(identity))
    |> Keyword.put(:entrypoint, "lark_suite_triage")
    |> Keyword.put(:actor_type, "system")
  end

  defp billing(identity),
    do: %{"salix_tenant_id" => identity.tenant_id, "salix_agent_id" => identity.agent_id}

  @doc false
  # The first JSON object of the model's text.
  def decision(text) when is_binary(text) do
    with [json] <- Regex.run(~r/\{.*\}/s, text),
         {:ok, %{} = decision} <- Jason.decode(json) do
      {:ok, decision}
    else
      _invalid -> {:error, :invalid_model_answer}
    end
  end

  def decision(_text), do: {:error, :invalid_model_answer}
end
