defmodule SalixStore.TriageContextCandidate do
  @moduledoc false

  alias SalixStore.Crypto

  @max_seconds_epoch 10_000_000_000
  @max_millis_epoch 100_000_000_000_000
  @max_micros_epoch 100_000_000_000_000_000

  def prepare_context_candidate(project_id, candidate, idx) do
    kind = candidate["kind"]

    next_check_at =
      if kind == "follow_up", do: elem(parse_next_check_at(candidate["next_check_at"]), 1)

    follow_up_basis =
      if kind == "follow_up", do: candidate["follow_up_basis"] || "agent_owned"

    scope = if candidate["knowledge_scope"] == "unattributed", do: "unattributed", else: "project"

    normalized =
      candidate
      |> Map.take(~w(kind subject value confidence source_refs source_attribution))
      |> then(
        &if(kind == "follow_up",
          do: Map.put(&1, "follow_up_basis", follow_up_basis),
          else: &1
        )
      )
      |> Map.put("knowledge_scope", scope)
      |> Map.put("scope_owner", %{"kind" => scope, "id" => project_id})

    subject = String.trim(normalized["subject"])
    value = String.trim(normalized["value"])
    source_refs = normalized["source_refs"] |> Enum.uniq() |> Enum.sort()

    subject_key =
      hash_parts(["triage-context-subject-v1", kind, scope, project_id, String.downcase(subject)])

    value_key =
      hash_parts(
        ["triage-context-value-v1", value] ++
          if(next_check_at, do: [DateTime.to_iso8601(next_check_at), follow_up_basis], else: [])
      )

    evidence_key = hash_parts(["triage-context-evidence-v1", framed(source_refs)])

    entry_id =
      "triage-context-" <>
        hash_parts([project_id, kind, subject_key, value_key, evidence_key])

    %{
      idx: idx,
      candidate: normalized,
      kind: kind,
      subject_key: subject_key,
      value_key: value_key,
      evidence_key: evidence_key,
      entry_id: entry_id,
      source_refs: source_refs,
      next_check_at: next_check_at,
      evidence_bounds: extract_evidence_timestamp_bounds(normalized),
      supersedes_entry_id: candidate["supersedes_entry_id"],
      merge_entry_ids: candidate["merge_entry_ids"]
    }
  end

  def rebuild_merged_identity(project_id, item, merged_source_refs, merged_attribution)
      when is_binary(project_id) and is_map(item) and is_list(merged_source_refs) do
    sorted_refs = merged_source_refs |> Enum.uniq() |> Enum.sort()
    evidence_key = hash_parts(["triage-context-evidence-v1", framed(sorted_refs)])

    entry_id =
      "triage-context-" <>
        hash_parts([project_id, item.kind, item.subject_key, item.value_key, evidence_key])

    updated_candidate =
      if is_list(merged_attribution) and merged_attribution != [],
        do:
          Map.merge(item.candidate, %{
            "source_refs" => sorted_refs,
            "source_attribution" => merged_attribution
          }),
        else:
          item.candidate
          |> Map.put("source_refs", sorted_refs)
          |> Map.delete("source_attribution")

    %{
      item
      | candidate: updated_candidate,
        source_refs: sorted_refs,
        evidence_key: evidence_key,
        entry_id: entry_id,
        evidence_bounds: extract_evidence_timestamp_bounds(updated_candidate)
    }
  end

  def parse_next_check_at(%DateTime{} = dt) do
    ms = DateTime.to_unix(dt, :millisecond)

    if ms >= 0 and ms < @max_millis_epoch,
      do: DateTime.from_unix(div(ms, 1000), :second),
      else: :error
  end

  def parse_next_check_at(raw) when is_binary(raw) do
    case DateTime.from_iso8601(String.trim(raw)) do
      {:ok, dt, _offset} -> parse_next_check_at(dt)
      _ -> :error
    end
  end

  def parse_next_check_at(ms) when is_integer(ms) and ms >= 0 and ms < @max_millis_epoch,
    do: DateTime.from_unix(div(ms, 1000), :second)

  def parse_next_check_at(_), do: :error

  defp attribution_ts_verified?(%{"sent_at_synthetic" => true}), do: false

  defp attribution_ts_verified?(%{"source_ref" => ref} = attr) when is_binary(ref) do
    attr["ts_verified"] == true or String.starts_with?(ref, "slack://")
  end

  defp attribution_ts_verified?(_attr), do: false

  def extract_evidence_timestamp_bounds(container) when is_map(container) do
    attrs = container["source_attribution"] || []
    unique_refs = container["source_refs"] |> List.wrap() |> Enum.uniq()

    by_ref =
      Enum.reduce(attrs, %{}, fn
        %{"source_ref" => ref} = item, acc when is_binary(ref) ->
          Map.put_new(acc, ref, item)

        _other, acc ->
          acc
      end)

    {timestamps, attrs_complete?} =
      Enum.reduce(attrs, {[], attrs != []}, fn
        %{"message_ts" => raw} = item, {acc, ok?} ->
          if attribution_ts_verified?(item) do
            case parse_message_ts_ms(raw) do
              {:ok, ms} -> {[ms | acc], ok?}
              :error -> {acc, false}
            end
          else
            {acc, false}
          end

        _other, {acc, _ok?} ->
          {acc, false}
      end)

    refs_complete? =
      unique_refs != [] and
        length(attrs) == length(unique_refs) and
        Enum.all?(unique_refs, fn ref ->
          case Map.get(by_ref, ref) do
            %{"message_ts" => raw} = item ->
              attribution_ts_verified?(item) and match?({:ok, _}, parse_message_ts_ms(raw))

            _ ->
              false
          end
        end)

    case timestamps do
      [] ->
        :none

      list ->
        {:ok,
         %{
           max_ms: Enum.max(list),
           complete?: attrs_complete? and refs_complete?
         }}
    end
  end

  def parse_message_ts_ms(n) when is_integer(n) and n >= 0 do
    cond do
      n < @max_seconds_epoch -> {:ok, n * 1000}
      n < @max_millis_epoch -> {:ok, n}
      n < @max_micros_epoch -> {:ok, div(n, 1000)}
      true -> :error
    end
  end

  def parse_message_ts_ms(f) when is_float(f) and f >= 0.0 and f < 10_000_000_000.0 do
    {:ok, trunc(f * 1000)}
  end

  def parse_message_ts_ms(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        :error

      match?({:ok, _, _}, DateTime.from_iso8601(trimmed)) ->
        {:ok, dt, _offset} = DateTime.from_iso8601(trimmed)
        ms = DateTime.to_unix(dt, :millisecond)
        if ms >= 0 and ms < @max_millis_epoch, do: {:ok, ms}, else: :error

      Regex.match?(~r/^\d+$/, trimmed) ->
        trimmed |> String.to_integer() |> parse_message_ts_ms()

      Regex.match?(~r/^\d{1,10}\.\d{1,9}$/, trimmed) ->
        [sec_str, frac_str] = String.split(trimmed, ".", parts: 2)
        sec = String.to_integer(sec_str)
        ms3 = frac_str |> String.pad_trailing(3, "0") |> binary_part(0, 3) |> String.to_integer()
        {:ok, sec * 1000 + ms3}

      true ->
        :error
    end
  end

  def parse_message_ts_ms(_other), do: :error

  defp hash_parts(parts), do: parts |> Enum.intersperse(<<0>>) |> Crypto.hex()

  defp framed(parts),
    do: Enum.map(parts, fn part -> [Integer.to_string(byte_size(part)), ":", part, ";"] end)
end
