defmodule SalixIM.LarkTaskCard do
  @moduledoc """
  The Task card of a Lark chat: one provider Participant of a Task
  Conversation.

  `SalixIM.TaskCardProjection` owns what the card shows. This module owns the
  Lark address, the card layout and the write evidence.

  The card is one interactive message that answers the source message. The
  first delivery posts it. Later deliveries update the same message with
  `PATCH /im/v1/messages/:message_id`. Lark sends the bot no event for its
  own message, so the write evidence is the API response only:

    * A post carries a `uuid` made from the card identity and the message it
      replaces. Lark sends at most one message per `uuid` in one hour. After
      a post with an unknown outcome, the runtime sends the same request with
      the same `uuid` again and takes the message address it returns.
    * When that cannot prove the address inside the hour, the card is
      quarantined. It never posts a second card for the same address.
    * An update is idempotent and is sent again unchanged. A card that was
      recalled, deleted or is too old to edit is replaced by one new post.
  """

  alias SalixIM.Provider.LarkSuite.TaskCard

  @region SalixIM.Provider.LarkSuite.Region.lark()

  def kind(), do: TaskCard.kind(@region)

  def post(scope, connect, params), do: TaskCard.post(scope, connect, params, @region)

  def delivery?(rec), do: TaskCard.delivery?(rec, @region)

  @doc """
  Performs one claimed Task-card delivery. A result with
  `participant_receipt` updates the Participant payload.
  """
  def deliver(connect, rec), do: TaskCard.deliver(connect, rec, @region)

  @doc """
  Every ambiguous Task-card write is settled by replaying the same delivery.
  The post replay reuses its `uuid`; an update is idempotent.
  """
  def verify(rec), do: TaskCard.verify(rec, @region)

  def project(record), do: TaskCard.project(record, @region)
end
