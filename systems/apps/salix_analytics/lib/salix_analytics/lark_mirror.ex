defmodule SalixAnalytics.LarkMirror do
  @moduledoc """
  Storage adapter for the Lark message mirror.

  `SalixIM.LarkMessageRecord` owns the seam and the row shape; this app owns
  the ClickHouse destination, the same split as `SalixAnalytics.SlackMirror`.
  Production wires it in through `:salix_im, :lark_message_record_mod`.

  `record_batch/1` inserts inline and reports whether the insert landed. The
  outbox drainer discards its durable copy of the rows on `:ok`, so there is
  no buffered path here. The
  callback is implemented structurally because this app does not depend on
  `salix_im`.
  """

  alias SalixAnalytics.LarkSuite.Mirror, as: SharedMirror

  @region SalixAnalytics.LarkSuite.Mirror.lark()

  @doc "Inserts one message batch synchronously and reports whether it landed."
  @spec record_batch([map()]) :: :ok | {:error, term()}
  def record_batch(rows), do: SharedMirror.record_batch(rows, @region)
end
