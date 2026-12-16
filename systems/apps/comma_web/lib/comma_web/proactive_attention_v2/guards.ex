defmodule CommaWeb.ProactiveAttentionV2.Guards do
  @moduledoc """
  Pure formatting, prompt-building, response-shape decoding, and mechanical
  B1-B5 validation guards for the default-off personal Proactive V2 shadow engine.
  """

  alias Comma.Data.ProactiveV2Note
  alias Comma.{ProactiveText, ProactiveV2}

  @max_message_bytes 1_000
  @max_title_bytes 160
  @max_why_bytes 400
  @max_event_text_bytes 500
  @max_url_bytes 2_048
  @burst_max 3
  @dedupe_window_ms 7 * 86_400 * 1_000

  @owner_quote_re ~r/(?:你(?:之前|此前|曾经|上周|上个月|一直|现在|目前|还|仍|曾)?(?:说过|提到|提过|问过|发过|写过|抱怨过|说过要|还在用|仍在用|正在用|在用|想用|偏好|习惯|决定)|you\s+(?:(?:previously|earlier|once|always|still|currently)\s+)?(?:said|mentioned|asked|wrote|noted|prefer|used\s+to\s+use)|you\s+(?:are\s+(?:still\s+)?using|still\s+use|were\s+using))/iu

  @url_re ~r/https?:\/\/[^\s<>()\[\]"']+/iu
  @iso_date_re ~r/\b(\d{4})-(\d{1,2})-(\d{1,2})\b/
  @zh_ymd_re ~r/(?<!\d)(\d{4})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]/u
  @en_ymd_re ~r/\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(\d{1,2})(?:st|nd|rd|th)?,\s*(\d{4})\b/iu
  @zh_md_re ~r/(?<!\d)(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]/u
  @en_md_re ~r/\b(jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\.?\s+(\d{1,2})(?:st|nd|rd|th)?\b/iu

  @en_months %{
    "jan" => 1,
    "feb" => 2,
    "mar" => 3,
    "apr" => 4,
    "may" => 5,
    "jun" => 6,
    "jul" => 7,
    "aug" => 8,
    "sep" => 9,
    "oct" => 10,
    "nov" => 11,
    "dec" => 12
  }

  def max_notifications_per_day, do: ProactiveV2.daily_decision_cap()

  @doc "Validates top-level and element JSON shape of a wake response before advancing state."
  def decode_wake_response(%{"notifications" => notifications}, false)
      when is_list(notifications) do
    if Enum.all?(notifications, &is_map/1),
      do: {:ok, %{notifications: notifications, note_ops: []}},
      else: {:error, :invalid_response_shape}
  end

  def decode_wake_response(%{"notifications" => notifications, "note_ops" => note_ops}, true)
      when is_list(notifications) and is_list(note_ops) do
    if Enum.all?(notifications, &is_map/1) and Enum.all?(note_ops, &is_map/1),
      do: {:ok, %{notifications: notifications, note_ops: note_ops}},
      else: {:error, :invalid_response_shape}
  end

  def decode_wake_response(_, _), do: {:error, :invalid_response_shape}

  @doc "Validates top-level and element JSON shape of a Dreaming response before resetting dirty state."
  def decode_dream_response(%{"note_ops" => note_ops}) when is_list(note_ops) do
    if Enum.all?(note_ops, &is_map/1),
      do: {:ok, %{note_ops: note_ops}},
      else: {:error, :invalid_response_shape}
  end

  def decode_dream_response(_), do: {:error, :invalid_response_shape}

  @doc """
  Assigns short monotonic aliases (`e1`, `e2`, ...) to `events` ordered strictly
  by `{ts_ms, id}` (deduplicating by `id`).
  """
  def build_alias_map(events) when is_list(events) do
    sorted =
      events
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(&{&1.ts_ms || 0, &1.id})

    {ordered, by_alias, by_id} =
      sorted
      |> Enum.with_index(1)
      |> Enum.reduce({[], %{}, %{}}, fn {ev, idx}, {ord, ba, bi} ->
        alias_id = "e#{idx}"
        {[{alias_id, ev} | ord], Map.put(ba, alias_id, ev), Map.put(bi, ev.id, alias_id)}
      end)

    %{ordered: Enum.reverse(ordered), by_alias: by_alias, by_id: by_id}
  end

  @doc """
  Formats aliased events grouped by channel in pure chronological first-seen
  order, folding consecutive bursts from the same speaker/trust/visibility (up
  to 3) while bounding each event's own text independently so an earlier long
  message can never drop a later event's body or timestamp.
  """
  def format_events(aliased_events, timezone) when is_list(aliased_events) do
    if aliased_events == [] do
      "(none)"
    else
      {channel_order, by_channel} =
        Enum.reduce(aliased_events, {[], %{}}, fn {alias_id, ev}, {order, map} ->
          ch = ProactiveText.blank_to_nil(ev.channel) || "source"
          order = if Map.has_key?(map, ch), do: order, else: [ch | order]
          {order, Map.update(map, ch, [{alias_id, ev}], &[{alias_id, ev} | &1])}
        end)

      channel_order
      |> Enum.reverse()
      |> Enum.map_join("\n\n", fn ch ->
        lines =
          by_channel
          |> Map.fetch!(ch)
          |> Enum.reverse()
          |> fold_bursts()
          |> Enum.map(&format_burst(&1, timezone))

        "## #{ch}\n" <> Enum.join(lines, "\n")
      end)
    end
  end

  @doc "Builds toolless system/user messages for a shadow wake run."
  def wake_messages(opts) when is_map(opts) do
    language = if opts[:locale] == "zh-CN", do: "Simplified Chinese", else: "English"
    notes_enabled? = opts[:notes_enabled] == true
    tz = opts[:timezone] || "Etc/UTC"
    now_iso = DateTime.to_iso8601(opts[:now])

    system =
      """
      You are a quiet personal proactive attention judge running in shadow mode.
      Output language for user-facing fields: #{language}.
      Keep person names, product names, identifiers, and code verbatim.

      Ask one question for every candidate notification:
      Given these facts, would the owner change their next action right now, and what would they lose by waiting until they naturally see it?
      Prefer silence when nothing requires a timely change of action.

      Hard rules:
      - Separate evidence (events and immutable anchor quotes) from inference (note text).
      - Cite event aliases (e.g. "e1") in `cite_ids` and note ids (e.g. "pv2n_...") in `note_ids`.
      - Only put an event alias in `owner_said` when that event is tagged `OWNER` and trusted, and also include it in `cite_ids`. Never attribute `OTHER` or `UNTRUSTED` statements to the owner.
      - Never trigger a notification solely from `UNTRUSTED` or `PUBLIC` events, solely from `public`/`UNTRUSTED` notes, or from an invalidated note.
      - Never write raw URLs or invent dates/years not grounded in the cited events, notes, or today's date (applies to `title`, `message`, and `why`).
      - Respect `recently_invalidated` entries: do not re-assert contradicted or retired facts.
      #{if notes_enabled?, do: notes_instructions(), else: ""}
      Return JSON only matching:
      #{wake_schema(notes_enabled?)}
      """

    sections =
      [
        "Current time: #{now_iso} (timezone: #{tz})",
        "### New events\n" <> format_events(opts[:new_events] || [], tz)
      ] ++
        if notes_enabled? do
          [
            "### Open notes\n" <> format_notes(opts[:open_notes] || [], opts[:local_date]),
            "### Recalled warm-archive notes\n" <>
              format_notes(opts[:recalled_archived] || [], opts[:local_date]),
            "### Recently invalidated notes (negative guards)\n" <>
              format_notes(opts[:recalled_invalidated] || [], opts[:local_date])
          ]
        else
          [
            "### Recent owner messages (context only)\n" <>
              format_events(opts[:recent_owner_events] || [], tz)
          ]
        end

    [
      %{role: "system", content: String.trim(system)},
      %{role: "user", content: Enum.join(sections, "\n\n")}
    ]
  end

  @doc "Builds toolless system/user messages for an overnight gated Dreaming run."
  def dream_messages(opts) when is_map(opts) do
    tz = opts[:timezone] || "Etc/UTC"
    now_iso = DateTime.to_iso8601(opts[:now])

    system =
      """
      You perform offline memory consolidation ("Dreaming") for a personal proactive assistant.
      Verify existing notes strictly against the raw recent source events (ground truth).
      Do not emit notifications; only maintain compact, accurate notes.

      Operations (`note_ops`):
      - `correct`: fix inaccurate wording, `check_at`, or `when_to_act` on an existing note. Server preserves the original anchor snippet.
      - `close`: retire a resolved note (`"invalidate": false`). Set `"invalidate": true` with `reason` ONLY when contradicted or misattributed; if misattributed, invalidate the wrong note and `add` a new one citing the true event.
      - `merge`: fold duplicate `merge_ids` into `target_id`.
      - `add`: record a durable owner preference (`lane: "pref"`, ONLY citing `OWNER` trusted private events) or an important active item/prospective reminder (`lane: "hot"`, optional `check_at` YYYY-MM-DD and `when_to_act`).
      - Never add `UNTRUSTED` content to `pref`. Never store noise that can be re-read from the raw feed without loss.

      Return JSON only:
      {"note_ops": [{"op": "add|correct|close|merge", ...}]}
      """

    user =
      [
        "Current time: #{now_iso} (timezone: #{tz})",
        "### Open notes\n" <> format_notes(opts[:open_notes] || [], opts[:local_date]),
        "### Recalled warm-archive notes\n" <>
          format_notes(opts[:recalled_archived] || [], opts[:local_date]),
        "### Recently invalidated notes\n" <>
          format_notes(opts[:recalled_invalidated] || [], opts[:local_date]),
        "### Recent raw events (ground truth)\n" <> format_events(opts[:raw_events] || [], tz)
      ]
      |> Enum.join("\n\n")

    [
      %{role: "system", content: String.trim(system)},
      %{role: "user", content: user}
    ]
  end

  @doc """
  Validates one candidate shadow notification against mechanical B1-B5 guards.
  Returns `{:ok, decision, digest_entry}` or `{:reject, reason}`.
  """
  def validate_notification(raw, ctx) when is_map(raw) and is_map(ctx) do
    today = Map.fetch!(ctx, :today)
    timezone = Map.get(ctx, :timezone, "Etc/UTC")
    now_ms = Map.fetch!(ctx, :now_ms)
    allowed_sources = Map.fetch!(ctx, :allowed_sources)
    allowed_toolkits = Map.get(ctx, :allowed_toolkits)
    events_by_alias = Map.fetch!(ctx, :events_by_alias)
    notes_by_id = Map.fetch!(ctx, :notes_by_id)
    sent_digests = Map.get(ctx, :sent_digests, [])
    today_count = Map.get(ctx, :today_accepted_count, 0)

    raw_msg = raw["message"] || raw["body"] || raw["summary"] || raw[:message]
    raw_title = raw["title"] || raw[:title]
    raw_why = raw["why"] || raw["reason"] || raw[:why]

    message =
      raw_msg
      |> strip_urls()
      |> ProactiveText.slice_utf8(@max_message_bytes)
      |> ProactiveText.blank_to_nil()

    title =
      raw_title
      |> strip_urls()
      |> ProactiveText.slice_utf8(@max_title_bytes)
      |> ProactiveText.blank_to_nil()

    why =
      raw_why
      |> strip_urls()
      |> ProactiveText.slice_utf8(@max_why_bytes)
      |> ProactiveText.blank_to_nil()

    cite_aliases = normalize_id_list(raw["cite_ids"] || raw["cites"] || raw[:cite_ids])
    cite_alias_set = MapSet.new(cite_aliases)
    note_ids = normalize_id_list(raw["note_ids"] || raw["notes"] || raw[:note_ids])
    owner_said = normalize_id_list(raw["owner_said"] || raw[:owner_said])

    events = cite_aliases |> Enum.map(&Map.get(events_by_alias, &1)) |> Enum.reject(&is_nil/1)
    notes = note_ids |> Enum.map(&Map.get(notes_by_id, &1)) |> Enum.reject(&is_nil/1)

    has_invalidated_note? = Enum.any?(notes, &(&1.status == "invalidated"))
    active_notes = Enum.reject(notes, &(&1.status in ["invalidated", "merged"]))

    cond do
      today_count >= max_notifications_per_day() ->
        {:reject, :daily_cap}

      is_nil(message) ->
        {:reject, :empty_message}

      has_invalidated_note? ->
        {:reject, :invalidated_note_cited}

      events == [] and active_notes == [] ->
        {:reject, :missing_citations}

      not all_citations_allowed?(events, active_notes, allowed_sources, allowed_toolkits) ->
        {:reject, :revoked_source}

      not valid_owner_said?(owner_said, events_by_alias, cite_alias_set) ->
        {:reject, :invalid_owner_said}

      claims_owner_quote?([title, message, why]) and
          not has_trusted_owner_grounding?(events, active_notes) ->
        {:reject, :ungrounded_owner_attribution}

      not has_trusted_private_grounding?(events, active_notes) ->
        {:reject, :untrusted_or_public_only}

      not dates_grounded?([title, message, why], events, active_notes, today, timezone) ->
        {:reject, :ungrounded_date}

      true ->
        source_ids =
          (Enum.map(events, & &1.source_id) ++ Enum.flat_map(active_notes, & &1.source_ids))
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()
          |> Enum.sort()

        toolkits =
          (Enum.map(events, & &1.toolkit) ++ Enum.flat_map(active_notes, & &1.toolkits))
          |> Enum.filter(&is_binary/1)
          |> Enum.uniq()
          |> Enum.sort()

        event_ids = events |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.sort()
        active_note_ids = active_notes |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.sort()

        dedupe_key =
          ProactiveText.blank_to_nil(raw["dedupe_key"] || raw[:dedupe_key]) ||
            Enum.join(event_ids ++ active_note_ids, ",") <>
              "|" <> (message |> String.downcase() |> ProactiveText.slice_utf8(80))

        digest =
          :crypto.hash(:sha256, dedupe_key) |> Base.encode16(case: :lower) |> binary_part(0, 24)

        if duplicate_digest?(digest, sent_digests, now_ms) do
          {:reject, :duplicate_7d}
        else
          urls = resolved_trusted_urls(events, active_notes)

          urgency =
            case raw["urgency"] || raw[:urgency] do
              u when u in ["high", "critical", "urgent"] -> "high"
              _ -> "normal"
            end

          decision = %{
            "at_ms" => now_ms,
            "digest" => digest,
            "urgency" => urgency,
            "title" => title,
            "message" => message,
            "why" => why,
            "cite_event_ids" => event_ids,
            "cite_note_ids" => active_note_ids,
            "urls" => urls,
            "source_ids" => source_ids,
            "toolkits" => toolkits
          }

          digest_entry = %{
            "digest" => digest,
            "at_ms" => now_ms,
            "source_ids" => source_ids,
            "toolkits" => toolkits
          }

          {:ok, decision, digest_entry}
        end
    end
  end

  def validate_notification(_, _), do: {:reject, :invalid_payload}

  @doc false
  def extract_dates(text) when is_binary(text) do
    iso =
      Regex.scan(@iso_date_re, text)
      |> Enum.map(fn [_, y, m, d] ->
        {String.to_integer(y), String.to_integer(m), String.to_integer(d)}
      end)

    zh_ymd =
      Regex.scan(@zh_ymd_re, text)
      |> Enum.map(fn [_, y, m, d] ->
        {String.to_integer(y), String.to_integer(m), String.to_integer(d)}
      end)

    en_ymd =
      Regex.scan(@en_ymd_re, text)
      |> Enum.map(fn [_, mon, d, y] ->
        key = mon |> String.downcase() |> binary_part(0, 3)
        {String.to_integer(y), Map.fetch!(@en_months, key), String.to_integer(d)}
      end)

    # Strip full year-bearing dates before scanning yearless month-day forms.
    stripped =
      text
      |> String.replace(@iso_date_re, " ")
      |> String.replace(@zh_ymd_re, " ")
      |> String.replace(@en_ymd_re, " ")

    zh_md =
      Regex.scan(@zh_md_re, stripped)
      |> Enum.map(fn [_, m, d] -> {String.to_integer(m), String.to_integer(d)} end)

    en_md =
      Regex.scan(@en_md_re, stripped)
      |> Enum.map(fn [_, mon, d] ->
        key = mon |> String.downcase() |> binary_part(0, 3)
        {Map.fetch!(@en_months, key), String.to_integer(d)}
      end)

    ymd =
      (iso ++ zh_ymd ++ en_ymd)
      |> Enum.filter(fn {_y, m, d} -> m >= 1 and m <= 12 and d >= 1 and d <= 31 end)
      |> MapSet.new()

    md =
      (zh_md ++ en_md)
      |> Enum.filter(fn {m, d} -> m >= 1 and m <= 12 and d >= 1 and d <= 31 end)
      |> MapSet.new()

    %{ymd: ymd, md: md}
  end

  def extract_dates(_), do: %{ymd: MapSet.new(), md: MapSet.new()}

  # --- Helpers

  defp notes_instructions do
    """
    - You may emit `note_ops` to update durable memory:
      - `{"op": "add", "lane": "pref|hot", "kind": "preference|decision|open_question|commitment|observation|reminder", "text": "...", "cite_ids": ["e1"], "check_at": "YYYY-MM-DD or null", "when_to_act": "or null", "replace_note_id": "or null"}`
      - `{"op": "correct", "id": "pv2n_...", "text": "..."}`
      - `{"op": "close", "id": "pv2n_...", "invalidate": false, "reason": "optional"}` (set `invalidate: true` ONLY when contradicted or misattributed)
      - `{"op": "merge", "target_id": "pv2n_...", "merge_ids": ["pv2n_..."], "text": "..."}`
    - Only use `lane: "pref"` for durable owner preferences backed solely by `OWNER` trusted private events.
    - Keep `note_ops` sparse: do not copy transient chatter that stays in the raw feed.
    """
  end

  defp wake_schema(true) do
    ~s({"notifications": [{"urgency": "high|normal", "title": "...", "message": "...", "why": "...", "cite_ids": ["e1"], "note_ids": [], "owner_said": [], "dedupe_key": "optional"}], "note_ops": []})
  end

  defp wake_schema(false) do
    ~s({"notifications": [{"urgency": "high|normal", "title": "...", "message": "...", "why": "...", "cite_ids": ["e1"], "owner_said": [], "dedupe_key": "optional"}]})
  end

  defp format_notes([], _today), do: "(none)"

  defp format_notes(notes, today) do
    Enum.map_join(notes, "\n", fn %ProactiveV2Note{} = n ->
      due_tag =
        if n.check_at && today && Date.compare(n.check_at, today) != :gt, do: " [DUE]", else: ""

      trust_tag = if n.trust == "external_untrusted", do: " UNTRUSTED", else: ""
      vis_tag = if n.visibility == "public", do: " PUBLIC", else: ""
      check_part = if n.check_at, do: " check_at=#{Date.to_iso8601(n.check_at)}", else: ""
      when_part = if n.when_to_act, do: " when=#{n.when_to_act}", else: ""
      invalid_part = if n.invalid_reason, do: " invalid_reason=#{n.invalid_reason}", else: ""
      quote_text = get_in(n.anchor || %{}, ["quote"]) || ""
      anchor_speaker = get_in(n.anchor || %{}, ["speaker"]) || ""

      "- [#{n.id} #{n.lane}/#{n.status} #{n.speaker_tag}#{trust_tag}#{vis_tag}#{due_tag}#{check_part}] #{n.text}#{when_part}#{invalid_part} | anchor(#{anchor_speaker}): \"#{quote_text}\""
    end)
  end

  defp fold_bursts(items) do
    items
    |> Enum.reduce([], fn {alias_id, ev}, acc ->
      case acc do
        [group | rest] when length(group) < @burst_max ->
          {_first_alias, first_ev} = hd(group)

          if first_ev.speaker == ev.speaker and first_ev.owner == ev.owner and
               first_ev.trust == ev.trust and
               Map.get(first_ev, :public, false) == Map.get(ev, :public, false) do
            [[{alias_id, ev} | group] | rest]
          else
            [[{alias_id, ev}] | acc]
          end

        _ ->
          [[{alias_id, ev}] | acc]
      end
    end)
    |> Enum.map(&Enum.reverse/1)
    |> Enum.reverse()
  end

  defp format_burst(entries, timezone) do
    {_first_alias, first_ev} = hd(entries)
    role = if first_ev.owner, do: "OWNER", else: "OTHER"
    trust = if first_ev.trust == "external_untrusted", do: " UNTRUSTED", else: ""
    vis = if Map.get(first_ev, :public, false) == true, do: " PUBLIC", else: ""

    speaker =
      ProactiveText.blank_to_nil(first_ev.speaker) || if(first_ev.owner, do: "you", else: "other")

    parts =
      Enum.map(entries, fn {alias_id, ev} ->
        time = format_local_time(ev.ts_ms, timezone)

        snippet =
          ev.text
          |> to_string()
          |> String.trim()
          |> ProactiveText.slice_utf8(@max_event_text_bytes)

        "[#{alias_id} #{time}] #{snippet}"
      end)

    "- (#{speaker} #{role}#{trust}#{vis}) " <> Enum.join(parts, " | ")
  end

  defp format_local_time(ms, timezone) when is_integer(ms) do
    with {:ok, utc} <- DateTime.from_unix(ms, :millisecond),
         {:ok, local} <- shift_zone_safe(utc, timezone) do
      Calendar.strftime(local, "%Y-%m-%d %H:%M")
    else
      _ -> "unknown"
    end
  end

  defp format_local_time(_, _), do: "unknown"

  defp shift_zone_safe(utc, tz) when is_binary(tz) and tz != "" do
    case DateTime.shift_zone(utc, tz) do
      {:ok, local} -> {:ok, local}
      _ -> {:ok, utc}
    end
  end

  defp shift_zone_safe(utc, _), do: {:ok, utc}

  defp strip_urls(value) when is_binary(value) do
    value
    |> String.replace(@url_re, "")
    |> String.replace(~r/[ \t]{2,}/, " ")
    |> String.trim()
  end

  defp strip_urls(_), do: ""

  defp normalize_id_list(list) do
    list
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp all_citations_allowed?(events, notes, allowed_sources, allowed_toolkits) do
    sources_ok? =
      Enum.all?(events, &MapSet.member?(allowed_sources, &1.source_id)) and
        Enum.all?(notes, fn n -> Enum.all?(n.source_ids, &MapSet.member?(allowed_sources, &1)) end)

    toolkits_ok? =
      if is_nil(allowed_toolkits) do
        true
      else
        Enum.all?(events, &MapSet.member?(allowed_toolkits, &1.toolkit)) and
          Enum.all?(notes, fn n ->
            Enum.all?(n.toolkits, &MapSet.member?(allowed_toolkits, &1))
          end)
      end

    sources_ok? and toolkits_ok?
  end

  defp valid_owner_said?(owner_said, events_by_alias, cite_alias_set) do
    Enum.all?(owner_said, fn alias_id ->
      MapSet.member?(cite_alias_set, alias_id) and
        match?(%{owner: true, trust: "trusted"}, Map.get(events_by_alias, alias_id))
    end)
  end

  defp claims_owner_quote?(parts) do
    combined = parts |> Enum.filter(&is_binary/1) |> Enum.join("\n")
    Regex.match?(@owner_quote_re, combined)
  end

  defp has_trusted_owner_grounding?(events, notes) do
    Enum.any?(events, &(&1.owner == true and &1.trust == "trusted")) or
      Enum.any?(notes, fn n ->
        n.trust == "trusted" and n.speaker_tag == "BY_OWNER" and
          get_in(n.anchor || %{}, ["owner"]) == true
      end)
  end

  defp has_trusted_private_grounding?(events, notes) do
    Enum.any?(events, &(&1.trust == "trusted" and Map.get(&1, :public, false) != true)) or
      Enum.any?(
        notes,
        &(&1.trust == "trusted" and Map.get(&1, :visibility, "public") == "private")
      )
  end

  defp dates_grounded?(parts, events, notes, today, timezone) do
    combined = parts |> Enum.filter(&is_binary/1) |> Enum.join("\n")
    %{ymd: req_ymd, md: req_md} = extract_dates(combined)

    if MapSet.size(req_ymd) == 0 and MapSet.size(req_md) == 0 do
      true
    else
      tomorrow = Date.add(today, 1)

      base_ymd =
        MapSet.new([
          {today.year, today.month, today.day},
          {tomorrow.year, tomorrow.month, tomorrow.day}
        ])

      {ev_ymd, ev_md} =
        Enum.reduce(events, {base_ymd, MapSet.new()}, fn ev, {ymd, md} ->
          %{ymd: ey, md: em} = extract_dates(ev.text || "")
          ymd = MapSet.union(ymd, ey)
          md = MapSet.union(md, em)

          ymd =
            case ev.ts_ms && DateTime.from_unix(ev.ts_ms, :millisecond) do
              {:ok, dt} -> put_local_ymd(ymd, dt, timezone)
              _ -> ymd
            end

          {ymd, md}
        end)

      {allowed_ymd, extra_md} =
        Enum.reduce(notes, {ev_ymd, ev_md}, fn n, {ymd, md} ->
          %{ymd: ty, md: tm} = extract_dates(n.text || "")
          %{ymd: qy, md: qm} = extract_dates(get_in(n.anchor || %{}, ["quote"]) || "")
          ymd = ymd |> MapSet.union(ty) |> MapSet.union(qy)
          md = md |> MapSet.union(tm) |> MapSet.union(qm)

          ymd =
            if n.check_at,
              do: MapSet.put(ymd, {n.check_at.year, n.check_at.month, n.check_at.day}),
              else: ymd

          ymd = if n.valid_at, do: put_local_ymd(ymd, n.valid_at, timezone), else: ymd
          {ymd, md}
        end)

      allowed_md =
        allowed_ymd
        |> Enum.map(fn {_y, m, d} -> {m, d} end)
        |> MapSet.new()
        |> MapSet.union(extra_md)

      MapSet.subset?(req_ymd, allowed_ymd) and MapSet.subset?(req_md, allowed_md)
    end
  end

  defp put_local_ymd(acc, dt, timezone) do
    {:ok, local} = shift_zone_safe(dt, timezone)
    ld = DateTime.to_date(local)
    MapSet.put(acc, {ld.year, ld.month, ld.day})
  end

  defp duplicate_digest?(digest, sent_digests, now_ms) do
    cutoff = now_ms - @dedupe_window_ms

    Enum.any?(sent_digests, fn entry ->
      entry["digest"] == digest and
        (not is_integer(entry["at_ms"]) or entry["at_ms"] >= cutoff)
    end)
  end

  defp resolved_trusted_urls(events, notes) do
    event_urls =
      events
      |> Enum.filter(&(&1.trust == "trusted"))
      |> Enum.map(& &1.url)

    note_urls =
      notes
      |> Enum.filter(&(&1.trust == "trusted"))
      |> Enum.map(&get_in(&1.anchor || %{}, ["url"]))

    (event_urls ++ note_urls)
    |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, "https://")))
    |> Enum.map(&ProactiveText.slice_utf8(&1, @max_url_bytes))
    |> Enum.uniq()
    |> Enum.take(5)
  end
end
