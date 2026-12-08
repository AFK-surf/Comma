defmodule SalixVerifiedKernel.SessionOpenScalingTest do
  use ExUnit.Case, async: false
  alias SalixVerifiedKernel.Session

  defp base_exported do
    seed = Session.new("agent", "ses1_0000000000000000001", %{created_at: 1})

    try do
      Session.export(seed)
    after
      :ok = Session.release(seed)
    end
  end

  defp exported_with_segments(count) do
    catalog = for i <- 1..count, do: [i, i, 1, 128]
    chunks = for i <- 1..count, do: [i, i, 1, (i - 1) * 128, 128]

    base_exported()
    |> Map.merge(%{
      last_seq: count,
      archived_through: count,
      segment_catalog: catalog,
      archive_chunks: chunks
    })
  end

  defp time_normalize_batch(handle, iterations) do
    started = System.monotonic_time()

    Enum.each(1..iterations, fn _ ->
      {:ok, normalized} = Session.lifecycle(handle, :normalize)
      :ok = Session.release(normalized)
    end)

    System.monotonic_time() - started
  end

  defp median(values) do
    sorted = Enum.sort(values)
    Enum.at(sorted, div(length(sorted), 2))
  end

  test "normalize keeps segment_catalog and archive_chunks order and filters bad entries" do
    raw_catalog = [
      [1, 2, 1, 100],
      [3, 2, 1, 100],
      [3, 4, 2, 200],
      "invalid",
      [5, 5, 0, 50]
    ]

    raw_chunks = [
      [1, 2, 1, 0, 100],
      [1, 2, 1, 0],
      [3, 4, 2, 100, 200],
      [5, 5, "bad", 300, 50]
    ]

    handle =
      base_exported()
      |> Map.merge(%{
        last_seq: 5,
        archived_through: 5,
        segment_catalog: raw_catalog,
        archive_chunks: raw_chunks
      })
      |> Session.open()

    try do
      assert {:ok, normalized} = Session.lifecycle(handle, :normalize)

      try do
        assert Session.get(normalized, :segment_catalog) == [
                 [1, 2, 1, 100],
                 [3, 4, 2, 200],
                 [5, 5, 0, 50]
               ]

        assert Session.get(normalized, :archive_chunks) == [
                 [1, 2, 1, 0, 100],
                 [3, 4, 2, 100, 200]
               ]
      after
        :ok = Session.release(normalized)
      end
    after
      :ok = Session.release(handle)
    end
  end

  test "normalize scales linearly with segment_catalog and archive_chunks size" do
    small = Session.open(exported_with_segments(1_000))
    large = Session.open(exported_with_segments(4_000))

    try do
      # Warm both fixture sizes before interleaved sampling.
      _ = time_normalize_batch(small, 2)
      _ = time_normalize_batch(large, 2)

      batches =
        for batch <- 1..9 do
          if rem(batch, 2) == 0 do
            t_small = time_normalize_batch(small, 10)
            t_large = time_normalize_batch(large, 10)
            {t_small, t_large}
          else
            t_large = time_normalize_batch(large, 10)
            t_small = time_normalize_batch(small, 10)
            {t_small, t_large}
          end
        end

      small_median = median(Enum.map(batches, &elem(&1, 0)))
      large_median = median(Enum.map(batches, &elem(&1, 1)))
      ratio = large_median / max(small_median, 1)

      # A 4x larger catalog scales ~4x when O(n) vs ~16x when O(n^2).
      assert ratio < 7.0,
             "expected O(n) normalize scaling for 4x catalog (ratio < 7.0), got " <>
               "#{Float.round(ratio, 2)}x (small=#{small_median}, large=#{large_median})"
    after
      :ok = Session.release(small)
      :ok = Session.release(large)
    end
  end
end
