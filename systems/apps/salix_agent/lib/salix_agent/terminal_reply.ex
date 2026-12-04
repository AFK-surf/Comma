defmodule SalixAgent.TerminalReply do
  @moduledoc """
  Replies bound to the activation's source ledger, plus optional channel
  welcomes (Slack, Feishu, Lark). A reply goes to one person of the activation
  and answers that person's entry; it ends the activation only when every person
  of it has an outcome. An interactive Telegram prompt binds to its person's
  entry. A welcome attempt settles on success or refusal without acknowledging
  later input. The session owner commits its result, source ACK, and idle status
  together.
  """

  alias SalixAgent.InternalSession

  def request_authority?(session, role),
    do:
      role == "router" and
        canonical_router?(InternalSession.agent_id(session), InternalSession.session_id(session))

  # The kernel builds the scope; the host supplies only the canonical-Router fact.
  def context(session, ctx, assistant_id, call_count) do
    InternalSession.query(session, :terminal_reply_context, %{
      "role" => ctx[:role],
      "router_authority" => request_authority?(session, ctx[:role]),
      "agent_id" => ctx[:agent_id],
      "trusted_origin" => SalixStore.ActingPerson.origin(ctx),
      "source_message_id" => SalixStore.ActingPerson.source_message_id(ctx),
      "source_message_ids" => ctx[:source_message_ids],
      "assistant_id" => assistant_id,
      "call_count" => call_count
    })
  end

  # The kernel admits the call against the scope and returns its arguments with
  # any source-reply default, plus the terminal binding when the call settles.
  def authorize(call, ctx) do
    admitted =
      SalixVerifiedKernel.AgentLoop.terminal_reply_admission(
        %{
          "name" => value(call, :name),
          "args" => value(call, :args),
          "id" => value(call, :id),
          "reply_intent" => call[:reply_intent]
        },
        ctx[:terminal_reply_context],
        %{
          "llm_tool_envelope" => ctx[:llm_tool_envelope] == true,
          "runtime_failure_delivery" => ctx[:runtime_failure_delivery] == true,
          "terminal_decision_outcome" => ctx[:terminal_decision_outcome]
        }
      )

    case admitted do
      {:ok, args, nil} -> {:ok, put_args(call, args)}
      {:ok, args, binding} -> {:ok, call |> put_args(args) |> Map.put(:terminal_reply, binding)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp put_args(%{args: current} = call, args) when current != nil, do: %{call | args: args}
  defp put_args(call, _args), do: call

  def stamp_results(results, calls) do
    bindings = Map.new(calls, &{value(&1, :id), &1[:terminal_reply]})

    Enum.map(results, fn result ->
      case bindings[value(result, :id)] do
        nil -> result
        binding -> Map.put(result, :terminal_reply, binding)
      end
    end)
  end

  # The kernel owns settlement events and the exact source ACK.
  def settle(session, record, result, events),
    do: InternalSession.query(session, :terminal_settlement, {record, result, events})

  def settle_onboarding(session, results, events),
    do:
      InternalSession.query(session, :onboarding_settlement, {
        results,
        events,
        onboarding_authority?(session)
      })

  def settle_onboarding_async(session, pending, result, events),
    do:
      InternalSession.query(session, :onboarding_async_settlement, {
        pending,
        result,
        events,
        onboarding_authority?(session)
      })

  def settled?(events), do: InternalSession.settlement_completed?(events)

  def onboarding_authority?(session),
    do:
      InternalSession.query(session, :onboarding_authority_required?) and
        canonical_router?(InternalSession.agent_id(session), InternalSession.session_id(session))

  defp value(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  @doc "Whether this session is its agent's canonical Router session."
  def canonical_router?(session),
    do: canonical_router?(InternalSession.agent_id(session), InternalSession.session_id(session))

  defp canonical_router?(agent_id, session_id) do
    with {:ok, agent} <- SalixAgent.Control.get(agent_id),
         {:ok, ^session_id} <- SalixStore.RuntimeIds.persisted_router_session_id(agent) do
      true
    else
      _ -> false
    end
  end
end
