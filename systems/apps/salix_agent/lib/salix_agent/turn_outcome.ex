defmodule SalixAgent.TurnOutcome do
  @moduledoc false
  require SalixAgent.InternalSession

  alias SalixAgent.InternalSession

  @input_schema %{
    "type" => "object",
    "properties" => %{
      "outcome" => %{"type" => "string", "enum" => ["done", "blocked"]},
      "reason" => %{"type" => "string", "maxLength" => 2_000},
      "no_reply" => %{
        "type" => "boolean",
        "description" =>
          "True when you deliberately send no reply: they asked for silence, or nothing they said needs an answer. With one person waiting it declines that person; with several, name each declined person in declined_source_message_ids. Leave it out when work continues in a Task or a wait and a reply will still come. Ending the turn continues nothing by itself."
      },
      "declined_source_message_ids" => %{
        "type" => "array",
        "items" => %{"type" => "string"},
        "description" =>
          "With no_reply=true: the source_message_id of each person you deliberately leave without a reply. Required when several people wait in this activation; the others still need a reply, a Task, or a blocked notice."
      },
      "reply" => %{
        "type" => "object",
        "description" =>
          "Optional current-source reply to send before settlement. Use the same disclosed IM or Comma operation and its provider params. A failed or refused send leaves the turn open.",
        "properties" => %{
          "tool" => %{"type" => "string"},
          "params" => %{"type" => "object"}
        },
        "required" => ["tool", "params"]
      }
    },
    "required" => ["outcome"]
  }

  def spec,
    do: %{
      "name" => "end_turn",
      "description" =>
        "Settle with done when requested work is complete, optionally carrying the final current-source reply in reply matching its disclosed schema. The reply is sent before settlement; do not send it again. Ending the turn does not continue its work later: nothing wakes you for this request again unless the person writes. An activation can hold several people, and it ends only when each of them has an outcome. A done is refused while a person in this activation has had no reply and no Task carries their request: send each of them the answer or a short status note, create a Task for the remaining work, or set no_reply=true and name in declined_source_message_ids each person you deliberately leave silent (with one person waiting, a bare no_reply names that person). A reply answers only its own person. Use blocked plus a reason only when no authorized action can progress. The blocked reason is private. Optional clues are not blockers: continue available searches or independent work after asking. Use wait_for for a running tool or Task. This must be the only tool call in the response.",
      "input_schema" => @input_schema
    }

  @doc "`InternalSession.decision_required?/1`: an unacked settled assistant tail."
  def decision_required?(session), do: is_integer(pending_assistant_id(session))

  @doc "`InternalSession.pending_assistant_id/1`."
  def pending_assistant_id(session) when InternalSession.is_session(session),
    do: InternalSession.pending_assistant_id(session)
end
