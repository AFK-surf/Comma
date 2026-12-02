defmodule SalixAnalytics.LarkSuite.Mirror do
  @moduledoc """
  Storage adapter for the Feishu and Lark message mirror.

  `SalixIM.FeishuMessageMirror` owns the seam and the row shape; this app owns
  the ClickHouse destination, the same split as `SalixAnalytics.SlackMirror`.
  Production wires it in through `:salix_im, :feishu_message_mirror_mod`.

  `record_batch/1` inserts inline and reports whether the insert landed. Both
  callers — the outbox drainer and the history backfill — discard their own
  durable record of the rows on `:ok`, so there is no buffered path here. The
  callback is implemented structurally because this app does not depend on
  `salix_im`.
  """

  def feishu do
    %{
      table: "feishu_messages",
      mirror_event: :feishu_mirror,
      provider: "feishu",
      sink: SalixAnalytics.FeishuMirror.Sink,
      invalid_read: :invalid_feishu_mirror_read,
      invalid_scope: :invalid_feishu_mirror_scope,
      invalid_row: :invalid_feishu_mirror_row,
      layout_mismatch: :feishu_mirror_table_layout_mismatch,
      table_unavailable: :feishu_mirror_table_unavailable
    }
  end

  def lark do
    %{
      table: "lark_messages",
      mirror_event: :lark_mirror,
      provider: "lark",
      sink: SalixAnalytics.LarkMirror.Sink,
      invalid_read: :invalid_lark_mirror_read,
      invalid_scope: :invalid_lark_mirror_scope,
      invalid_row: :invalid_lark_mirror_row,
      layout_mismatch: :lark_mirror_table_layout_mismatch,
      table_unavailable: :lark_mirror_table_unavailable
    }
  end

  def record_batch([], _region), do: :ok

  def record_batch(rows, region) when is_list(rows) do
    # The layout probe runs first: an insert that "succeeded" into a table on
    # the wrong key would let the caller discard rows the engine will destroy.
    with :ok <- region.sink.readiness() do
      rows
      |> Enum.chunk_every(batch_rows(region))
      |> Enum.reduce_while(:ok, fn chunk, :ok ->
        case region.sink.write(chunk) do
          :ok -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  end

  defp batch_rows(region) do
    :salix_analytics
    |> SystemsRuntime.get_env(region.mirror_event, [])
    |> Keyword.get(:batch_size, 200)
  end
end
