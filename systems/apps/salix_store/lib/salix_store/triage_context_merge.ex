defmodule SalixStore.TriageContextMerge do
  @moduledoc false

  alias SalixStore.{CredentialRedaction, Repo, TriageContextCandidate}

  @external_chat_prefixes Enum.map(~w(slack feishu lark telegram qq weixin), &(&1 <> "://"))

  def valid_merge_entry_ids?(nil, _sup), do: true

  def valid_merge_entry_ids?(ids, nil) when is_list(ids) do
    len = length(ids)

    len >= 2 and len <= 10 and
      length(Enum.uniq(ids)) == len and
      Enum.all?(ids, &(is_binary(&1) and String.trim(&1) != "" and byte_size(&1) <= 256))
  end

  def valid_merge_entry_ids?(_ids, _sup), do: false

  def apply_merge(project_id, agent_id, obligation_id, item, locked_subjects, ops) do
    merge_ids = item.merge_entry_ids
    locked_rows = lock_merge_targets_for_update!(project_id, merge_ids, locked_subjects)

    if length(locked_rows) < length(merge_ids) do
      stale_ignored(hd(merge_ids))
    else
      by_id = Map.new(locked_rows, &{&1.entry_id, &1})
      ordered_targets = Enum.map(merge_ids, &Map.fetch!(by_id, &1))

      unless Enum.all?(ordered_targets, &(&1.kind == item.kind)) do
        Repo.rollback(:kind_mismatch)
      end

      active = ops.lock_active.(project_id, item.kind, item.subject_key)

      cond do
        active != nil and active.entry_id not in merge_ids ->
          stale_ignored(active.entry_id)

        item.source_refs != [] and not match?({:ok, %{complete?: true}}, item.evidence_bounds) ->
          stale_ignored(hd(merge_ids))

        true ->
          finalize_merge_entries(
            project_id,
            agent_id,
            obligation_id,
            item,
            ordered_targets,
            active,
            ops
          )
      end
    end
  end

  def prepare_merged_refs!(item, ordered_targets)
      when is_map(item) and is_list(ordered_targets) do
    old_refs = Enum.flat_map(ordered_targets, &List.wrap(&1.payload["source_refs"]))
    merged_refs = (item.source_refs ++ old_refs) |> Enum.uniq() |> Enum.sort()

    if length(merged_refs) > 20 do
      Repo.rollback(:too_many_sources)
    end

    check_source_timestamp_conflicts!(item, ordered_targets)
    merged_refs
  end

  def merge_attribution!(item, ordered_targets, merged_refs, sanitize_attr)
      when is_map(item) and is_list(ordered_targets) and is_list(merged_refs) and
             is_function(sanitize_attr, 1) do
    merge_targets_attribution(item, ordered_targets, merged_refs, sanitize_attr)
  end

  def check_overlapping_provenance_conflicts!(item, ordered_targets, sanitize_attr)
      when is_map(item) and is_list(ordered_targets) and is_function(sanitize_attr, 1) do
    ref_set = MapSet.new(item.source_refs)

    filtered_targets =
      Enum.map(ordered_targets, fn target ->
        attrs =
          target.payload["source_attribution"]
          |> List.wrap()
          |> Enum.filter(&(is_map(&1) and MapSet.member?(ref_set, &1["source_ref"])))

        %{payload: %{"source_attribution" => attrs}}
      end)

    check_source_timestamp_conflicts!(item, filtered_targets)
    merge_targets_attribution(item, filtered_targets, item.source_refs, sanitize_attr)
  end

  def carry_follow_up_provenance!(project_id, item, targets_to_carry, sanitize_attr)
      when is_binary(project_id) and is_map(item) and is_list(targets_to_carry) and
             is_function(sanitize_attr, 1) do
    {merged_refs, merged_attribution} =
      merge_follow_up_provenance!(item, targets_to_carry, sanitize_attr)

    TriageContextCandidate.rebuild_merged_identity(
      project_id,
      item,
      merged_refs,
      merged_attribution
    )
  end

  def merge_follow_up_provenance!(item, targets_to_carry, sanitize_attr)
      when is_map(item) and is_list(targets_to_carry) and is_function(sanitize_attr, 1) do
    incoming_refs = item.source_refs |> Enum.uniq()
    incoming_set = MapSet.new(incoming_refs)

    incoming_attribution =
      check_overlapping_provenance_conflicts!(item, targets_to_carry, sanitize_attr)

    carried_candidates =
      extract_verified_carried_candidates!(targets_to_carry, incoming_set, sanitize_attr)

    budget = max(20 - length(incoming_refs), 0)

    selected_carried =
      carried_candidates
      |> Enum.sort_by(fn {ref, _attr, ts_ms} -> follow_up_source_priority(ref, ts_ms) end)
      |> Enum.take(budget)

    carried_refs = Enum.map(selected_carried, &elem(&1, 0))
    merged_refs = (incoming_refs ++ carried_refs) |> Enum.uniq() |> Enum.sort()

    attr_by_ref =
      Map.merge(
        Map.new(selected_carried, fn {ref, attr, _ts} -> {ref, attr} end),
        Map.new(incoming_attribution, &{&1["source_ref"], &1})
      )

    merged_attribution =
      Enum.flat_map(merged_refs, fn ref ->
        case Map.fetch(attr_by_ref, ref) do
          {:ok, attr} -> [attr]
          :error -> []
        end
      end)

    {merged_refs, merged_attribution}
  end

  defp extract_verified_carried_candidates!(targets, excluded_ref_set, sanitize_attr) do
    targets
    |> Enum.flat_map(fn target ->
      eligible_refs =
        target.payload["source_refs"]
        |> List.wrap()
        |> Enum.filter(
          &(is_binary(&1) and String.trim(&1) != "" and
              not MapSet.member?(excluded_ref_set, &1) and
              not CredentialRedaction.contains_credential?(&1))
        )
        |> MapSet.new()

      target.payload["source_attribution"]
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and MapSet.member?(eligible_refs, &1["source_ref"])))
      |> Enum.map(sanitize_attr)
      |> Enum.filter(&verified_attr_item?/1)
    end)
    |> Enum.group_by(& &1["source_ref"])
    |> Enum.map(fn {ref, attrs} ->
      ms_list =
        Enum.map(attrs, fn attr ->
          {:ok, ^ref, ms} = verified_attr_ts_ms(attr)
          ms
        end)

      if length(Enum.uniq(ms_list)) > 1 do
        Repo.rollback(:source_timestamp_conflict)
      end

      {ref, pick_canonical_attribution!(attrs), hd(ms_list)}
    end)
  end

  defp follow_up_source_priority(ref, ts_ms) do
    cond do
      external_chat_anchor_ref?(ref) -> {0, ts_ms, ref}
      String.starts_with?(ref, "internal:") -> {1, ts_ms, ref}
      true -> {2, -ts_ms, ref}
    end
  end

  defp external_chat_anchor_ref?(ref) when is_binary(ref) do
    lower = String.downcase(ref)

    if String.starts_with?(lower, @external_chat_prefixes) do
      true
    else
      case URI.parse(ref) do
        %{scheme: scheme, path: path} when is_binary(scheme) and is_binary(path) ->
          String.downcase(scheme) in ["http", "https"] and String.contains?(path, "/archives/")

        _ ->
          false
      end
    end
  rescue
    ArgumentError -> false
  end

  defp finalize_merge_entries(
         project_id,
         agent_id,
         obligation_id,
         item,
         ordered_targets,
         active,
         ops
       ) do
    merge_ids = item.merge_entry_ids

    incoming_ms =
      with {:ok, %{max_ms: m, complete?: true}} <- item.evidence_bounds, do: [m], else: (_ -> [])

    target_ms =
      Enum.flat_map(ordered_targets, fn t ->
        case ops.retired_watermark.(t.payload) do
          {:ok, m} -> [m]
          :unknown -> []
        end
      end)

    all_verified_ms = incoming_ms ++ target_ms
    old_refs = Enum.flat_map(ordered_targets, &List.wrap(&1.payload["source_refs"]))
    old_ref_set = MapSet.new(old_refs)

    merged_refs = prepare_merged_refs!(item, ordered_targets)

    if item.kind == "follow_up" and follow_up_postponed?(item.next_check_at, ordered_targets) do
      target_max_ms = if target_ms == [], do: nil, else: Enum.max(target_ms)
      fresh_incoming_ms = fresh_incoming_verified_ms(item, old_ref_set)

      unless fresh_incoming_ms != [] and is_integer(target_max_ms) and
               Enum.max(fresh_incoming_ms) > target_max_ms do
        Repo.rollback(:follow_up_reschedule_requires_newer_source)
      end
    end

    cond do
      all_verified_ms == [] ->
        stale_ignored(hd(merge_ids))

      merged_refs == [] or Enum.any?(merged_refs, &CredentialRedaction.contains_credential?/1) ->
        stale_ignored(hd(merge_ids))

      true ->
        max_ms = Enum.max(all_verified_ms)

        watermark_check =
          if active == nil do
            ops.retired_slot_conflict.(project_id, item.kind, item.subject_key, {:ok, max_ms})
          else
            if Enum.all?(ordered_targets, fn t ->
                 case ops.active_watermark.(t) do
                   {:ok, wm} -> max_ms >= wm
                   :unknown -> true
                 end
               end),
               do: :ok,
               else: {:stale, active.entry_id}
          end

        case watermark_check do
          {:stale, ref_id} ->
            stale_ignored(ref_id)

          :ok ->
            merged_attribution =
              merge_attribution!(item, ordered_targets, merged_refs, ops.sanitize_attr)

            merged_item =
              TriageContextCandidate.rebuild_merged_identity(
                project_id,
                item,
                merged_refs,
                merged_attribution
              )

            persist_merged_entry(
              project_id,
              agent_id,
              obligation_id,
              merged_item,
              ordered_targets,
              max_ms,
              ops
            )
        end
    end
  end

  defp merge_targets_attribution(item, ordered_targets, merged_refs, sanitize_attr) do
    ref_set = MapSet.new(merged_refs)

    by_ref =
      (Enum.flat_map(ordered_targets, &List.wrap(&1.payload["source_attribution"])) ++
         List.wrap(item.candidate["source_attribution"]))
      |> Enum.filter(
        &(is_map(&1) and is_binary(&1["source_ref"]) and MapSet.member?(ref_set, &1["source_ref"]))
      )
      |> Enum.map(sanitize_attr)
      |> Enum.group_by(& &1["source_ref"])

    Enum.flat_map(merged_refs, fn ref ->
      case Map.fetch(by_ref, ref) do
        {:ok, attrs} -> [pick_canonical_attribution!(attrs)]
        :error -> []
      end
    end)
  end

  defp pick_canonical_attribution!(attrs) do
    case Enum.filter(attrs, &verified_attr_item?/1) do
      [] ->
        Enum.min_by(attrs, &attr_tiebreak_key/1)

      verified ->
        case Enum.filter(verified, &direct_speaker_attr?/1) do
          [] ->
            Enum.min_by(verified, &attr_tiebreak_key/1)

          direct ->
            if direct |> Enum.map(& &1["actor_id"]) |> Enum.uniq() |> length() > 1 do
              Repo.rollback(:source_attribution_conflict)
            end

            Enum.min_by(direct, &attr_tiebreak_key/1)
        end
    end
  end

  defp direct_speaker_attr?(%{"actor_id" => actor})
       when is_binary(actor) and actor != "" do
    not (String.starts_with?(actor, "router:") or String.starts_with?(actor, "reflection:"))
  end

  defp direct_speaker_attr?(_), do: false

  defp attr_tiebreak_key(attr) do
    {attr["actor_id"] || "", attr["channel_id"] || "", to_string(attr["message_ts"] || "")}
  end

  defp verified_attr_item?(%{"sent_at_synthetic" => true}), do: false

  defp verified_attr_item?(%{"source_ref" => ref, "message_ts" => raw} = attr)
       when is_binary(ref) do
    (attr["ts_verified"] == true or String.starts_with?(ref, "slack://")) and
      match?({:ok, _}, TriageContextCandidate.parse_message_ts_ms(raw))
  end

  defp verified_attr_item?(_), do: false

  defp persist_merged_entry(
         project_id,
         agent_id,
         obligation_id,
         merged_item,
         ordered_targets,
         max_ms,
         ops
       ) do
    merge_ids = merged_item.merge_entry_ids

    exact =
      ops.lock_exact.(
        project_id,
        merged_item.kind,
        merged_item.subject_key,
        merged_item.value_key,
        merged_item.evidence_key
      )

    cond do
      exact != nil and exact.state == "active" and exact.entry_id in merge_ids ->
        others = Enum.reject(merge_ids, &(&1 == exact.entry_id))
        kept = Enum.find(ordered_targets, &(&1.entry_id == exact.entry_id))

        next_payload =
          kept.payload
          |> Map.put("source_refs", merged_item.source_refs)
          |> then(fn p ->
            case merged_item.candidate["source_attribution"] do
              attrs when is_list(attrs) and attrs != [] -> Map.put(p, "source_attribution", attrs)
              _ -> p
            end
          end)
          |> Map.put("evidence_at_ms", max_ms)
          |> Map.put("evidence_ts_explicit", true)
          |> Map.put("last_obligation_id", obligation_id)

        if next_payload != kept.payload do
          Repo.query!(
            "UPDATE triage_context_entries SET payload = $2 WHERE entry_id = $1 AND state = 'active'",
            [exact.entry_id, next_payload]
          )
        end

        Repo.query!(
          "UPDATE triage_context_entries SET state = 'superseded', superseded_by = $2, updated_at = statement_timestamp() WHERE entry_id = ANY($1::text[]) AND state = 'active'",
          [Enum.sort(others), exact.entry_id]
        )

        %{
          "entry_id" => exact.entry_id,
          "subject" => kept.payload["subject"],
          "state" => "active",
          "disposition" => "superseded",
          "superseded_entry_id" => hd(others),
          "superseded_entry_ids" => others
        }

      exact != nil ->
        stale_ignored(exact.entry_id)

      true ->
        payload =
          ops.build_payload.(
            merged_item.entry_id,
            obligation_id,
            merged_item.kind,
            merged_item.candidate,
            merged_item.source_refs,
            {:ok, max_ms}
          )

        ops.replace_entries.(ordered_targets, project_id, agent_id, merged_item, payload)
    end
  end

  defp check_source_timestamp_conflicts!(item, ordered_targets) do
    all_attrs =
      Enum.flat_map(ordered_targets, &List.wrap(&1.payload["source_attribution"])) ++
        List.wrap(item.candidate["source_attribution"])

    Enum.reduce(all_attrs, %{}, fn attr, acc ->
      case verified_attr_ts_ms(attr) do
        {:ok, ref, ms} ->
          case Map.fetch(acc, ref) do
            {:ok, prev_ms} when prev_ms != ms -> Repo.rollback(:source_timestamp_conflict)
            {:ok, _same} -> acc
            :error -> Map.put(acc, ref, ms)
          end

        :error ->
          acc
      end
    end)

    :ok
  end

  defp fresh_incoming_verified_ms(item, old_ref_set) do
    item.candidate["source_attribution"]
    |> List.wrap()
    |> Enum.flat_map(fn attr ->
      case verified_attr_ts_ms(attr) do
        {:ok, ref, ms} -> if MapSet.member?(old_ref_set, ref), do: [], else: [ms]
        :error -> []
      end
    end)
  end

  defp verified_attr_ts_ms(%{"sent_at_synthetic" => true}), do: :error

  defp verified_attr_ts_ms(%{"source_ref" => ref, "message_ts" => raw} = attr)
       when is_binary(ref) do
    if attr["ts_verified"] == true or String.starts_with?(ref, "slack://") do
      case TriageContextCandidate.parse_message_ts_ms(raw) do
        {:ok, ms} -> {:ok, ref, ms}
        :error -> :error
      end
    else
      :error
    end
  end

  defp verified_attr_ts_ms(_), do: :error

  defp follow_up_postponed?(%DateTime{} = next_at, targets) do
    Enum.any?(targets, fn t ->
      is_struct(t.next_check_at, DateTime) and DateTime.compare(next_at, t.next_check_at) == :gt
    end)
  end

  defp follow_up_postponed?(_, _), do: false

  defp lock_merge_targets_for_update!(project_id, merge_ids, locked_subjects) do
    if MapSet.size(locked_subjects) == 0 do
      []
    else
      {locked_kinds, locked_subject_keys} =
        locked_subjects |> MapSet.to_list() |> Enum.sort() |> Enum.unzip()

      sql =
        "SELECT entry_id, kind, subject_key, value_key, payload, next_check_at FROM triage_context_entries WHERE project_id = $1 AND entry_id = ANY($2::text[]) AND state = 'active' AND kind IN ('project_fact', 'decision', 'follow_up') AND payload->>'knowledge_scope' = 'project' AND (kind, subject_key) IN (SELECT * FROM unnest($3::text[], $4::text[])) ORDER BY entry_id ASC FOR UPDATE"

      case Repo.query(sql, [project_id, Enum.sort(merge_ids), locked_kinds, locked_subject_keys]) do
        {:ok, %{rows: rows}} ->
          Enum.map(rows, fn [id, kind, sk, vk, p, nca] ->
            %{
              entry_id: id,
              kind: kind,
              subject_key: sk,
              value_key: vk,
              payload: p,
              next_check_at: nca
            }
          end)

        {:error, _} ->
          Repo.rollback(:unavailable)
      end
    end
  end

  defp stale_ignored(id),
    do: %{"entry_id" => id, "state" => "ignored", "disposition" => "stale_ignored"}
end
