defmodule SalixIM.LarkMessageRecord.Row do
  @moduledoc """
  Pure Lark-event to record-row normalization.

  Everything here is a total function of the event and the connect identity.
  The one clock input is the backfill observation cut supplied by the caller.

  ## Version

      version = observed_state_ts_micros * 2 + (deleted ? 1 : 0)

  `observed_state_ts` is the message's `create_time`, its `update_time` once
  Lark marks it updated, or the recall event's `recall_time`. It is never the
  ingest wall clock, so a replayed callback writes the same row and a history
  page that observed an older state loses to the live tail. The deletion bit
  keeps a recall above every edit sharing its microsecond.

  ## Live and history share one path

  `from_history/3` wraps an `/im/v1/messages` item and runs the same builder
  as a `im.message.receive_v1` callback, so both sources converge on one row.
  `ingest_source` and `actor_label` differ: only history pages carry the
  sender's display name. Neither decides a merge.

  A recall (`im.message.recalled_v1`) carries no create time or content. Its
  row is a tombstone with `create_time_us = 0`; the table is partitioned by
  tenant rather than by month so the tombstone always meets the message it
  replaces.
  """

  alias SalixIM.Provider.LarkSuite.Row

  @doc "Builds the row for one Lark callback, or `:ignore`."
  @spec from_event(map(), map()) :: {:ok, map()} | :ignore
  defdelegate from_event(connect, event), to: Row

  @doc """
  Builds the row for one message the bot sent, from Lark's answer to the
  send, or `:ignore`. `text` is what the bot wrote; the answer holds the
  rendered form.
  """
  @spec from_sent(map(), map(), String.t()) :: {:ok, map()} | :ignore
  defdelegate from_sent(connect, message, text), to: Row

  @doc "Builds the row for one `/im/v1/messages` item, or `:ignore`."
  @spec from_history(map(), map(), non_neg_integer()) :: {:ok, map()} | :ignore
  defdelegate from_history(connect, message, observed_ts_us), to: Row

  @doc "Microseconds from a Lark millisecond timestamp string."
  @spec ms_to_us(term()) :: {:ok, pos_integer()} | :error
  defdelegate ms_to_us(value), to: Row
end
