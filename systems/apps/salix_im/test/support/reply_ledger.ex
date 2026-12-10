defmodule SalixIM.TestSupport.ReplyLedger do
  @moduledoc """
  The people an Agent still owes a reply after it sent one into a Comma
  conversation: the kernel ledger of a session whose one input is `payload`,
  after the egress fact of a real `internal.send_message`.
  """

  alias SalixAgent.{InternalSession, ProviderReplyObligation}

  @doc "The session of `agent` with the delivered input of one person."
  def waiting_session(agent, payload, opts) do
    InternalSession.open(%InternalSession.State{
      agent_id: agent["agent_id"],
      session_id: "session",
      next_message_id: 2
    })
    |> InternalSession.apply_events([
      %{
        "type" => "delivery",
        "from_queue" => true,
        "message_id" => 2,
        "role" => "user",
        "source_message_id" => opts[:source_message_id],
        "content" => "request",
        "trusted_origin" => payload.trusted_origin
      }
    ])
  end

  @doc "The ledger entries still open after `agent` sends a reply into `conversation`."
  def waiting_after_reply(agent, scope, conversation, payload, opts, request_id) do
    session = waiting_session(agent, payload, opts)
    [_person] = ProviderReplyObligation.pending(session)

    params = %{
      "conversation_id" => conversation,
      "content" => [%{"type" => "text", "text" => "The answer"}],
      "request_id" => request_id
    }

    {:ok, result} =
      SalixIM.Provider.Internal.call(
        Map.merge(scope, %{agent: %{"role" => agent["role"]}, agent_id: agent["agent_id"]}),
        "internal.send_message",
        params
      )

    egress =
      InternalSession.provider_egress_event(
        "session",
        "im_api.internal.send_message",
        Map.put(params, "connect_id", "internal"),
        result,
        "reply",
        3
      )

    session |> InternalSession.apply_events([egress]) |> ProviderReplyObligation.pending()
  end
end
