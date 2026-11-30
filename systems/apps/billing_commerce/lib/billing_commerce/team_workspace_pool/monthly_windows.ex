defmodule BillingCommerce.TeamWorkspacePool.MonthlyWindows do
  @moduledoc """
  Pure UTC calendar-anchor monthly window slicing for Team Workspace credit pools.

  Slices a half-open `[period_start, period_end)` interval into contiguous monthly
  windows anchored at `period_start` using `DateTime.shift(anchor, month: k)`
  (end-of-month clamping on shorter months, e.g. Jan 31 -> Feb 28/29 -> Mar 31),
  merging short <= 5-day end-of-period tails (e.g. `[Apr 30, Jul 31)`) into the
  final monthly window so a quarterly cycle always produces 3 windows.
  """

  @tail_merge_threshold_seconds 5 * 86_400

  @type window :: %{
          window_index: non_neg_integer(),
          period_start: DateTime.t(),
          period_end: DateTime.t()
        }

  @spec slice(DateTime.t(), DateTime.t()) :: [window()]
  def slice(%DateTime{} = period_start, %DateTime{} = period_end) do
    anchor = to_utc(period_start)
    final_end = to_utc(period_end)

    if DateTime.compare(anchor, final_end) == :lt do
      do_slice(anchor, anchor, final_end, 0, [])
    else
      []
    end
  end

  defp do_slice(anchor, current_start, final_end, index, acc) do
    if DateTime.compare(current_start, final_end) != :lt do
      Enum.reverse(acc)
    else
      next_boundary = DateTime.shift(anchor, month: index + 1)

      window_end =
        if DateTime.compare(next_boundary, final_end) != :lt or
             DateTime.diff(final_end, next_boundary, :second) <= @tail_merge_threshold_seconds do
          final_end
        else
          next_boundary
        end

      window = %{
        window_index: index,
        period_start: current_start,
        period_end: window_end
      }

      do_slice(anchor, window_end, final_end, index + 1, [window | acc])
    end
  end

  defp to_utc(%DateTime{time_zone: "Etc/UTC"} = dt), do: dt
  defp to_utc(%DateTime{} = dt), do: DateTime.shift_zone!(dt, "Etc/UTC")
end
