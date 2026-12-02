defmodule SalixIM.FeishuTaskCard do
  @moduledoc """
  Feishu native Task-surface projection over a provider Participant.

  `SalixIM.TaskCardProjection` owns the provider-neutral projection. This
  module owns the Feishu address, the interactive-card layout and the write
  evidence.

  The card is one interactive message that replies to the source message.
  The first delivery posts it. Later deliveries update the same message with
  `PATCH /im/v1/messages/:message_id`. Feishu sends no message-metadata event,
  so write evidence comes from the API response only:

    * A post carries a `uuid` derived from the card identity and the message
      it replaces. Feishu sends at most one message per `uuid` in one hour.
      After an ambiguous post, the runtime replays the same request with the
      same `uuid` and adopts the returned message address.
    * When the post replay cannot prove the address inside that window, the
      card is quarantined. It never posts a second card for the same address.
    * An update is idempotent and is replayed unchanged. A recalled, deleted
      or expired card is replaced by one new post.
  """

  alias SalixIM.Provider.LarkSuite.TaskCard

  @region SalixIM.Provider.LarkSuite.Region.feishu()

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
