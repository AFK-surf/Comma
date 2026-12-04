defmodule SalixAgent.TelegramInteraction do
  @moduledoc """
  Native Telegram prompts, each bound to one Telegram person of the activation
  (`TerminalReply.authorize/2`). Delivery leaves that person's ledger entry
  awaiting the answer; the answer enters the Router as a new provider input and
  reopens the entry, linked to the prompt. Other people of the activation are
  not held by the prompt.
  """
  @callback request(map(), String.t(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  @callback capabilities(map()) :: map()

  @doc "Whether the call was bound to a Telegram person of the activation."
  def source?(ctx), do: is_map(prompt_scope(ctx))

  # The Telegram person the call was bound to, with the session it runs in.
  defp prompt_scope(ctx) do
    case ctx[:terminal_reply_binding] do
      %{"kind" => "telegram", "telegram" => %{} = entry} ->
        Map.merge(entry, %{"agent_id" => ctx[:agent_id], "session_id" => ctx[:session_id]})

      _ ->
        nil
    end
  end

  def request(type, args, ctx) do
    scope = prompt_scope(ctx)
    mod = SystemsRuntime.get_env(:salix_agent, :telegram_interaction_mod)

    unless is_map(scope) and ctx[:llm_tool_envelope] == true,
      do: raise("Telegram questions must be bound to one Telegram person of this activation.")

    unless is_atom(mod) and not is_nil(mod),
      do: raise("Native Telegram interactions are not configured.")

    reservation = SalixAgent.EventArchive.Emit.reserve_egress(ctx, ctx[:session_id])
    result = mod.request(scope, type, args, to_string(ctx[:tool_call_id] || ""))

    SalixAgent.EventArchive.Emit.egress(
      ctx,
      ctx[:session_id],
      %{
        "method" => "telegram.native_question",
        "kind" => type,
        "params" => args,
        "result" => result
      },
      reservation
    )

    case result do
      {:ok, result} ->
        Jason.encode!(result)

      {:error, reason} ->
        raise("Telegram question was not confirmed delivered: #{inspect(reason)}")
    end
  end
end
