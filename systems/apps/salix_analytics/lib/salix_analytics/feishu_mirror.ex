defmodule SalixAnalytics.FeishuMirror do
  @moduledoc """
  Storage adapter for the Feishu message mirror.

  `SalixIM.FeishuMessageMirror` owns the seam and the row shape; this app owns
  the ClickHouse destination, the same split as `SalixAnalytics.SlackMirror`.
  Production wires it in through `:salix_im, :feishu_message_mirror_mod`.

  `record_batch/1` inserts inline and reports whether the insert landed. Both
  callers — the outbox drainer and the history backfill — discard their own
  durable record of the rows on `:ok`, so there is no buffered path here. The
  callback is implemented structurally because this app does not depend on
  `salix_im`.
  """

  alias SalixAnalytics.LarkSuite.Mirror, as: SharedMirror

  @region SalixAnalytics.LarkSuite.Mirror.feishu()

  @doc "Inserts one message batch synchronously and reports whether it landed."
  @spec record_batch([map()]) :: :ok | {:error, term()}
  def record_batch(rows), do: SharedMirror.record_batch(rows, @region)
end
