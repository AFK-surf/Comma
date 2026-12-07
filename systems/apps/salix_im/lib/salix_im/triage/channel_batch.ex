defmodule SalixIM.Triage.ChannelBatch do
  @moduledoc """
  Channel-context read scope and legacy channel-wide bucketing compatibility.

  Newly admitted ambient ClickHouse receipts bucket per `(workspace_id,
  channel_id, root_thread_ts)` so unrelated threads in the same channel do not
  coalesce or swallow each other's decision target. Their source read still uses
  `clickhouse.channel_current` with a bounded 2-minute lookback window so
  adjacent top-level channel messages remain visible as `prior_context` /
  `after_target_context` while delegations remain anchored to the target thread.

  Historical `"scope_kind" => "channel"` receipts keep their original `__channel__`
  bucket identity and zero-lookback window during rolling deploys and replay.
  """

  # Matches the default 2m channel batch ceiling so per-thread ambient evaluations
  # keep adjacent top-level prior_context without widening truncation risk.
  @adjacent_context_lookback_us 120_000_000
  @v8_bundle_schema "comma.triage-private-source-bundle.v8"

  def channel?(%{"scope_kind" => "channel"}), do: true
  def channel?(_scope), do: false

  @doc """
  Classifies a frozen private source bundle into its exact read/bucketing mode:
  - `:legacy_channel` — historical `"scope_kind" => "channel"` channel batch
  - `:thread_with_channel_context` — `v8` bundle for a per-thread bucket with adjacent channel context
  - `:thread_only` — `v5`/`v6`/`v7` (or non-channel non-v8) thread-only bundle
  """
  def bundle_mode(%{"source_authority" => authority} = raw_bundle) do
    cond do
      channel?(authority) -> :legacy_channel
      raw_bundle["schema"] == @v8_bundle_schema -> :thread_with_channel_context
      true -> :thread_only
    end
  end

  def bundle_mode(_raw_bundle), do: :thread_only

  def bundle_channel_context?(raw_bundle),
    do: bundle_mode(raw_bundle) in [:legacy_channel, :thread_with_channel_context]

  def channel_context?(authority, events) do
    channel?(authority) or
      (is_list(events) and Enum.any?(events, &ambient_clickhouse_event?/1))
  end

  def operation(authority, events \\ []) do
    if channel_context?(authority, events),
      do: "clickhouse.channel_current",
      else: "clickhouse.thread_current"
  end

  def adjacent_window_oldest_us(min_ts) when is_integer(min_ts) and min_ts >= 0,
    do: max(0, min_ts - @adjacent_context_lookback_us)

  def window(events) when is_list(events), do: window(%{"scope_kind" => "channel"}, events)

  def window(authority, events) when is_list(events) do
    timestamps = Enum.map(events, &micros(&1["message_ts"]))
    min_ts = Enum.min(timestamps)

    oldest_ts_us =
      if channel?(authority),
        do: min_ts,
        else: adjacent_window_oldest_us(min_ts)

    %{
      "oldest_ts_us" => oldest_ts_us,
      "latest_ts_us" => Enum.max(timestamps),
      "thread_roots" =>
        events |> Enum.map(& &1["bucket"]["thread_ts"]) |> Enum.uniq() |> Enum.sort()
    }
  end

  def selector(authority, identity, events) do
    if channel_context?(authority, events),
      do: channel_selector(authority, identity, events),
      else: thread_selector(authority, identity)
  end

  def channel_selector(authority, identity, events) do
    %{
      "operation" => "clickhouse.channel_current",
      "tenant_id" => identity["tenant_id"],
      "workspace_id" => identity["workspace_id"],
      "channel_id" => authority["channel_id"],
      "thread_ts" => authority["thread_ts"],
      "limit" => 200,
      "max_bytes" => 1_048_576,
      "source_window" => window(authority, events)
    }
  end

  def thread_selector(authority, identity) do
    %{
      "operation" => "clickhouse.thread_current",
      "tenant_id" => identity["tenant_id"],
      "workspace_id" => identity["workspace_id"],
      "channel_id" => authority["channel_id"],
      "thread_ts" => authority["thread_ts"],
      "limit" => 200,
      "max_bytes" => 1_048_576
    }
  end

  defp ambient_clickhouse_event?(%{
         "source_mode" => "clickhouse_etl",
         "addressing_kind" => "ambient"
       }),
       do: true

  defp ambient_clickhouse_event?(_event), do: false

  def physical_authority(authority, %{"root_thread_ts" => root}),
    do: authority |> Map.put("thread_ts", root) |> Map.delete("scope_kind")

  def physical_authority(authority, _message), do: authority

  def target(authority, events) do
    if channel?(authority) do
      event = Enum.max_by(events, &micros(&1["message_ts"]))
      authority |> Map.put("thread_ts", event["bucket"]["thread_ts"]) |> Map.delete("scope_kind")
    else
      authority
    end
  end

  @doc """
  Batch events whose message is present in the frozen source messages.

  The newest of these is the decision target. An evaluated run always has one.
  """
  def present_events(events, messages) when is_list(events) and is_list(messages) do
    present = MapSet.new(messages, &micros(&1["message_ts"]))
    Enum.filter(events, &MapSet.member?(present, micros(&1["message_ts"])))
  end

  @doc "The physical target of the newest batch event still present in the source."
  def present_target(authority, events, messages) do
    cond do
      not channel?(authority) -> authority
      (present = present_events(events, messages)) != [] -> target(authority, present)
      true -> nil
    end
  end

  def retain_root(normalized, %{"root_thread_ts" => root}),
    do: Map.put(normalized, "root_thread_ts", root)

  def retain_root(normalized, _message), do: normalized

  def project_thread(projected, %{"root_thread_ts" => root}, messages) do
    roots = messages |> Enum.map(& &1["root_thread_ts"]) |> Enum.uniq() |> Enum.sort()
    ordinal = Enum.find_index(roots, &(&1 == root)) + 1

    Map.put(
      projected,
      "thread_ref",
      "thread://run/t" <> String.pad_leading(to_string(ordinal), 3, "0")
    )
  end

  def project_thread(projected, _message, _messages), do: projected

  def micros(timestamp) do
    [seconds, fraction] = String.split(timestamp, ".", parts: 2)

    String.to_integer(seconds) * 1_000_000 +
      String.to_integer(String.pad_trailing(fraction, 6, "0"))
  end
end
