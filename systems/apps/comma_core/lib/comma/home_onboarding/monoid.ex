defmodule Comma.HomeOnboarding.Monoid do
  @moduledoc """
  Zero-LLM live-projected preset Home Widget (`app:monoid`) for workspaces
  connected to Monoid (`still.fail`).

  - `seed_widget_spec/0` produces a viewer-neutral empty template persisted to
    `home_widgets` so shared DB rows never contain any member's personal session
    titles, summaries, URLs, or counts.
  - `build_widget_spec/2` projects the viewer's own actionable and running
    Monoid sessions ("Needs you + Running") in memory, strictly scoped to
    `viewer_email` (plus bound per-device `owner_email` aliases ONLY when the
    viewer is proven to be the sole owner and member of a personal standard
    workspace via `Comma.Workspaces.personal_owner?/2`).
  """

  alias SalixStore.{DynamicUIView, StationTaskIndex}

  @seed_key "app:monoid"
  @max_display_items 8
  @max_title_chars 120
  @max_subtitle_chars 80
  @max_url_chars 500

  @doc "Canonical seed key for the preset Monoid widget."
  @spec seed_key() :: String.t()
  def seed_key, do: @seed_key

  @doc """
  Viewer-neutral empty preset widget spec persisted to `home_widgets` on seed
  and used as a fail-closed fallback if live projection raises. Contains zero
  personal session titles, summaries, URLs, or counts.
  """
  @spec seed_widget_spec(keyword()) :: map()
  def seed_widget_spec(opts \\ []) when is_list(opts) do
    build_widget_spec_from_data([], [], Keyword.take(opts, [:locale, :user]))
  end

  @doc """
  True only when `viewer_user_id` is the sole owner and member of a personal
  `standard` workspace (delegates to single source `Comma.Workspaces.personal_owner?/2`).
  """
  @spec personal_workspace_owner?(map() | nil, String.t() | nil) :: boolean()
  def personal_workspace_owner?(workspace, viewer_user_id),
    do: Comma.Workspaces.personal_owner?(workspace, viewer_user_id)

  @doc """
  Builds a `DynamicUIView`-valid live widget spec for `group_id` scoped to the
  current viewer (`opts[:user]`). Supports `:stations`, `:stations_fetcher`,
  `:tasks`, `:counts`, `:workspace`, `:device_owner_emails`, and
  `:device_owner_emails_fetcher` overrides for deterministic tests and clean
  application boundaries.
  """
  @spec build_widget_spec(String.t() | nil, keyword()) :: map()
  def build_widget_spec(group_id, opts \\ []) when is_list(opts) do
    {stations, device_owner_emails} = resolve_stations_and_owners(group_id, opts)

    {tasks, counts} =
      case Keyword.fetch(opts, :tasks) do
        {:ok, list} when is_list(list) ->
          {list, Keyword.get(opts, :counts)}

        _ ->
          fetch_summary_and_tasks(group_id, device_owner_emails, opts)
      end

    build_widget_spec_from_data(
      stations,
      tasks,
      opts
      |> Keyword.put(:device_owner_emails, device_owner_emails)
      |> then(fn o -> if is_map(counts), do: Keyword.put(o, :counts, counts), else: o end)
    )
  end

  defp resolve_stations_and_owners(group_id, opts) do
    has_explicit_stations? = Keyword.has_key?(opts, :stations)
    has_explicit_owners? = Keyword.has_key?(opts, :device_owner_emails)

    cond do
      has_explicit_stations? ->
        stations = Keyword.get(opts, :stations) || []

        owners =
          if has_explicit_owners?,
            do: Keyword.get(opts, :device_owner_emails) || %{},
            else: extract_device_owner_emails(group_id, stations, opts)

        {stations, owners}

      not has_explicit_owners? and personal_viewer?(group_id, opts) ->
        # Personal single-owner workspace: fetch stations + owner_emails in ONE
        # read so we never double-read S3. If that read fails, degrade safely
        # without issuing a second S3 scan.
        case fetch_personal_stations_and_owners(group_id, opts) do
          {:ok, stations, owners} ->
            {stations, owners}

          :error ->
            {[], %{}}

          :unconfigured ->
            stations = fetch_stations(group_id, opts)
            {stations, extract_device_owner_emails(group_id, stations, opts)}
        end

      true ->
        stations = fetch_stations(group_id, opts)

        owners =
          if has_explicit_owners?,
            do: Keyword.get(opts, :device_owner_emails) || %{},
            else: %{}

        {stations, owners}
    end
  end

  defp personal_viewer?(group_id, opts) when is_binary(group_id) and group_id != "" do
    viewer_user_id = extract_viewer_user_id(opts)

    if is_binary(viewer_user_id) and viewer_user_id != "" do
      personal_workspace_owner?(resolve_workspace(group_id, opts), viewer_user_id)
    else
      false
    end
  end

  defp personal_viewer?(_, _), do: false

  defp fetch_personal_stations_and_owners(group_id, opts) do
    fetcher =
      Keyword.get(opts, :personal_stations_fetcher) ||
        SystemsRuntime.get_env(:comma_core, :home_monoid_personal_stations_fetcher)

    if is_function(fetcher, 1) do
      case fetcher.(group_id) do
        {:ok, stations, owners} when is_list(stations) and is_map(owners) ->
          {:ok, stations, normalize_device_owner_emails(owners)}

        _ ->
          :error
      end
    else
      :unconfigured
    end
  end

  @doc """
  Pure projection builder from `stations` (`StillfailDevices.list/1` shape) and
  `tasks` (`StationTaskIndex.summary_and_recent_stillfail_for_viewer/4` shape).
  """
  @spec build_widget_spec_from_data([map()], [map()], keyword()) :: map()
  def build_widget_spec_from_data(stations, tasks, opts \\ [])
      when is_list(stations) and is_list(tasks) and is_list(opts) do
    zh = Comma.Locale.zh?(opts[:locale] || Comma.Locale.resolve(opts[:user], nil))
    viewer_email = extract_viewer_email(opts)

    device_owner_emails =
      normalize_device_owner_emails(Keyword.get(opts, :device_owner_emails, %{}))

    paired_stations = filter_paired_stations(stations)
    online? = Enum.any?(paired_stations, &(&1["connected"] == true))

    sorted_tasks = sort_tasks_for_viewer(tasks, viewer_email, device_owner_emails)

    {needs_you, failed, running, total} =
      case Keyword.get(opts, :counts) do
        %{needs_you: n, failed: f, running: r, total: t}
        when is_integer(n) and is_integer(f) and is_integer(r) and is_integer(t) ->
          {n, f, r, t}

        _ ->
          {
            Enum.count(sorted_tasks, &waiting_on_viewer?(&1, viewer_email, device_owner_emails)),
            Enum.count(sorted_tasks, &(field(&1, :attention) == "failed")),
            Enum.count(sorted_tasks, &(field(&1, :status) == "in_progress")),
            length(sorted_tasks)
          }
      end

    meta = build_meta(paired_stations, online?, zh)

    small_node = build_small_metric(needs_you, running, meta, zh)
    body_node = build_body_node(sorted_tasks, viewer_email, device_owner_emails, online?, zh)

    view =
      %{
        "type" => "surface",
        "title" => "Monoid",
        "icon" => "monoid",
        "children" => [small_node, body_node]
      }
      |> then(fn v -> if is_binary(meta) and meta != "", do: Map.put(v, "meta", meta), else: v end)

    state = %{
      "seedKey" => @seed_key,
      "online" => online?,
      "needsYou" => needs_you,
      "running" => running,
      "failed" => failed,
      "sessionCount" => total
    }

    :ok = DynamicUIView.validate(view, state)

    %{
      "seed_key" => @seed_key,
      "kind" => "custom_ui",
      "size" => "medium",
      "title" => "Monoid",
      "icon" => "monoid",
      "ui_payload" => %{
        "version" => 5,
        "summary" => build_summary(needs_you, running, failed, meta, zh),
        "view" => view,
        "state" => state
      },
      "state_json" => state
    }
  end

  defp fetch_stations(group_id, opts) when is_binary(group_id) and group_id != "" do
    fetcher =
      Keyword.get(opts, :stations_fetcher) ||
        SystemsRuntime.get_env(:comma_core, :home_monoid_stations_fetcher)

    if is_function(fetcher, 1) do
      case fetcher.(group_id) do
        {:ok, list} when is_list(list) -> list
        list when is_list(list) -> list
        _ -> []
      end
    else
      []
    end
  end

  defp fetch_stations(_, _), do: []

  defp fetch_summary_and_tasks(group_id, device_owner_emails, opts)
       when is_binary(group_id) and group_id != "" do
    case extract_viewer_email(opts) do
      nil ->
        {[], %{needs_you: 0, failed: 0, running: 0, total: 0}}

      viewer_email ->
        summary =
          StationTaskIndex.summary_and_recent_stillfail_for_viewer(
            group_id,
            viewer_email,
            device_owner_emails,
            @max_display_items
          )

        {summary.items, Map.take(summary, [:needs_you, :failed, :running, :total])}
    end
  rescue
    _ -> {[], %{needs_you: 0, failed: 0, running: 0, total: 0}}
  catch
    :exit, _ -> {[], %{needs_you: 0, failed: 0, running: 0, total: 0}}
  end

  defp fetch_summary_and_tasks(_, _, _),
    do: {[], %{needs_you: 0, failed: 0, running: 0, total: 0}}

  defp extract_viewer_email(opts) do
    case Keyword.get(opts, :user) do
      %{"email" => email} when is_binary(email) -> normalize_email(email)
      %{email: email} when is_binary(email) -> normalize_email(email)
      _ -> normalize_email(Keyword.get(opts, :viewer_email))
    end
  end

  defp extract_viewer_user_id(opts) do
    case Keyword.get(opts, :user) do
      %{"id" => id} when is_binary(id) and id != "" -> id
      %{id: id} when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp extract_device_owner_emails(group_id, stations, opts)
       when is_binary(group_id) and group_id != "" and is_list(stations) do
    viewer_user_id = extract_viewer_user_id(opts)

    if is_binary(viewer_user_id) and viewer_user_id != "" do
      workspace = resolve_workspace(group_id, opts)

      if personal_workspace_owner?(workspace, viewer_user_id) do
        from_stations =
          Enum.reduce(stations, %{}, fn station, acc ->
            dev_id = station["id"] || station["device_id"]
            owner = normalize_email(station["owner_email"])

            if is_binary(dev_id) and dev_id != "" and is_binary(owner) do
              Map.put(acc, dev_id, owner)
            else
              acc
            end
          end)

        if map_size(from_stations) > 0 do
          from_stations
        else
          fetch_owner_emails_by_device(group_id, opts)
        end
      else
        %{}
      end
    else
      %{}
    end
  end

  defp extract_device_owner_emails(_group_id, _stations, _opts), do: %{}

  defp fetch_owner_emails_by_device(group_id, opts) do
    fetcher =
      Keyword.get(opts, :device_owner_emails_fetcher) ||
        SystemsRuntime.get_env(:comma_core, :home_monoid_owner_emails_fetcher)

    if is_function(fetcher, 1) do
      case fetcher.(group_id) do
        %{} = map -> normalize_device_owner_emails(map)
        _ -> %{}
      end
    else
      %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  defp resolve_workspace(group_id, opts) do
    case Keyword.get(opts, :workspace) do
      %{} = ws ->
        ws

      _ ->
        try do
          case Comma.Workspaces.get_by_group(group_id) do
            {:ok, ws} -> ws
            _ -> nil
          end
        rescue
          _ -> nil
        catch
          :exit, _ -> nil
        end
    end
  end

  defp normalize_device_owner_emails(map) when is_map(map) do
    Enum.reduce(map, %{}, fn
      {dev_id, email}, acc when is_binary(dev_id) and dev_id != "" ->
        case normalize_email(email) do
          nil -> acc
          norm -> Map.put(acc, dev_id, norm)
        end

      _, acc ->
        acc
    end)
  end

  defp normalize_device_owner_emails(_), do: %{}

  @doc false
  def waiting_on_viewer?(task, viewer_email, device_owner_emails) do
    if field(task, :attention) == "need" do
      dev_id = field(task, :device_id)

      matching_emails =
        []
        |> then(fn acc -> if is_binary(viewer_email), do: [viewer_email | acc], else: acc end)
        |> then(fn acc ->
          case is_binary(dev_id) && Map.get(device_owner_emails, dev_id) do
            alias_email when is_binary(alias_email) -> [alias_email | acc]
            _ -> acc
          end
        end)

      if matching_emails == [] do
        false
      else
        waits_for =
          (field(task, :waits_for) || [])
          |> Enum.map(&normalize_email/1)
          |> Enum.reject(&is_nil/1)

        Enum.any?(waits_for, &(&1 in matching_emails))
      end
    else
      false
    end
  end

  defp sort_tasks_for_viewer(tasks, viewer_email, device_owner_emails) do
    Enum.sort_by(tasks, fn task ->
      priority =
        cond do
          waiting_on_viewer?(task, viewer_email, device_owner_emails) -> 0
          field(task, :status) == "in_progress" -> 1
          field(task, :attention) == "failed" -> 2
          true -> 3
        end

      activity =
        case field(task, :last_activity_at) do
          ts when is_integer(ts) -> ts
          _ -> 0
        end

      {priority, -activity}
    end)
  end

  defp filter_paired_stations(stations) do
    paired =
      Enum.filter(stations, fn s ->
        s["connected"] == true or
          present_string(s["workspace_id"]) != nil or
          is_map(s["workspace"])
      end)

    if paired == [], do: stations, else: paired
  end

  defp build_meta(stations, online?, zh) do
    names =
      stations
      |> Enum.map(fn s ->
        present_string(get_in(s, ["workspace", "name"])) || present_string(s["name"])
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    ws_count =
      stations
      |> Enum.map(
        &(present_string(&1["workspace_id"]) || present_string(get_in(&1, ["workspace", "name"])) ||
            &1["id"])
      )
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> length()

    offline_label = if zh, do: "离线", else: "Offline"

    cond do
      ws_count > 1 and online? ->
        if zh, do: "#{ws_count} 个工作区", else: "#{ws_count} workspaces"

      ws_count > 1 ->
        if zh,
          do: "#{ws_count} 个工作区 · #{offline_label}",
          else: "#{ws_count} workspaces · #{offline_label}"

      match?([single] when is_binary(single), names) ->
        [single] = names
        clipped = String.slice(single, 0, 40)

        cond do
          String.downcase(single) == "monoid" and online? -> nil
          String.downcase(single) == "monoid" -> offline_label
          online? -> clipped
          true -> "#{clipped} · #{offline_label}"
        end

      online? ->
        nil

      true ->
        offline_label
    end
  end

  defp build_small_metric(needs_you, running, meta, zh) when needs_you > 0 do
    caption =
      cond do
        running > 0 and zh -> "#{running} 运行中"
        running > 0 -> "#{running} running"
        is_binary(meta) and meta != "" -> meta
        true -> nil
      end

    %{
      "type" => "metric",
      "when" => "$size=small",
      "value" => Integer.to_string(needs_you),
      "label" => if(zh, do: "待我处理", else: "Needs you")
    }
    |> then(fn m -> if is_binary(caption), do: Map.put(m, "caption", caption), else: m end)
  end

  defp build_small_metric(_needs_you, running, meta, zh) do
    %{
      "type" => "metric",
      "when" => "$size=small",
      "value" => Integer.to_string(running),
      "label" => if(zh, do: "运行中", else: "Running")
    }
    |> then(fn m ->
      if is_binary(meta) and meta != "", do: Map.put(m, "caption", meta), else: m
    end)
  end

  defp build_body_node([], _viewer_email, _device_owner_emails, online?, zh) do
    text =
      cond do
        online? and zh -> "暂无待处理或进行中的会话"
        online? -> "No active sessions or items waiting on you"
        zh -> "Monoid 工作区当前离线"
        true -> "Monoid workspace is offline"
      end

    %{
      "type" => "text",
      "when" => "$size=medium|large|expanded|chat",
      "role" => "body",
      "text" => text,
      "muted" => true
    }
  end

  defp build_body_node(tasks, viewer_email, device_owner_emails, _online?, zh) do
    items =
      tasks
      |> Enum.take(@max_display_items)
      |> Enum.with_index()
      |> Enum.map(fn {task, idx} ->
        build_list_item(task, idx, waiting_on_viewer?(task, viewer_email, device_owner_emails), zh)
      end)

    %{
      "type" => "list",
      "when" => "$size=medium|large|expanded|chat",
      "items" => items
    }
  end

  defp build_list_item(task, idx, waiting_on_me?, zh) do
    title =
      case present_string(field(task, :title)) do
        nil -> if(zh, do: "未命名会话", else: "Untitled session")
        text -> String.slice(text, 0, @max_title_chars)
      end

    status = item_status(field(task, :attention), field(task, :status), waiting_on_me?)
    tone = item_tone(status)
    at = format_iso_ms(field(task, :last_activity_at))
    subtitle = format_subtitle(field(task, :note))
    url = valid_https_url(field(task, :url))

    %{
      "when" => item_size_when(idx),
      "title" => title,
      "status" => status
    }
    |> maybe_put("tone", tone)
    |> maybe_put("at", at)
    |> maybe_put("subtitle", subtitle)
    |> maybe_put("action", if(url, do: %{"openUrl" => url}))
  end

  defp item_size_when(idx) when idx < 3, do: "$size=medium|large|expanded|chat"
  defp item_size_when(3), do: "$size=large|expanded|chat"
  defp item_size_when(_idx), do: "$size=expanded|chat"

  defp item_status(_attention, _status, true), do: "waiting"
  defp item_status("failed", _status, false), do: "failed"
  defp item_status(_attention, "in_progress", false), do: "active"
  defp item_status(_attention, "needs_review", false), do: "todo"
  defp item_status("need", _status, false), do: "todo"
  defp item_status(_attention, _status, false), do: "done"

  defp item_tone("waiting"), do: "warning"
  defp item_tone("failed"), do: "error"
  defp item_tone("active"), do: "info"
  defp item_tone(_), do: nil

  defp format_iso_ms(ts) when is_integer(ts) and ts > 0 do
    case DateTime.from_unix(ts, :millisecond) do
      {:ok, dt} -> DateTime.to_iso8601(dt)
      _ -> nil
    end
  end

  defp format_iso_ms(_), do: nil

  defp format_subtitle(note) when is_binary(note) do
    compact =
      note
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if compact == "" do
      nil
    else
      if String.length(compact) > @max_subtitle_chars do
        String.slice(compact, 0, @max_subtitle_chars - 1) <> "…"
      else
        compact
      end
    end
  end

  defp format_subtitle(_), do: nil

  # Matches DynamicUIView.https_resource?/1 strictly (URI.new + userinfo == nil)
  # so invalid URLs drop only that row's openUrl action without failing validation.
  defp valid_https_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    with true <- byte_size(trimmed) <= @max_url_chars,
         false <- String.match?(trimmed, ~r/[\s\x00-\x1f\x7f]/),
         {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
         when is_binary(host) and host != "" <- URI.new(trimmed) do
      trimmed
    else
      _ -> nil
    end
  end

  defp valid_https_url(_), do: nil

  defp build_summary(needs_you, running, failed, meta, zh) do
    parts =
      []
      |> then(fn acc ->
        if needs_you > 0,
          do: acc ++ [if(zh, do: "#{needs_you} 待处理", else: "#{needs_you} waiting")],
          else: acc
      end)
      |> then(fn acc ->
        if failed > 0,
          do: acc ++ [if(zh, do: "#{failed} 失败", else: "#{failed} failed")],
          else: acc
      end)
      |> then(fn acc ->
        if running > 0,
          do: acc ++ [if(zh, do: "#{running} 运行中", else: "#{running} running")],
          else: acc
      end)

    has_meta? = is_binary(meta) and meta != ""

    case parts do
      [] when has_meta? ->
        "Monoid — #{meta}"

      [] ->
        if zh, do: "Monoid — 暂无待处理会话", else: "Monoid — No active sessions"

      list when has_meta? ->
        "Monoid — #{Enum.join(list, " · ")} (#{meta})"

      list ->
        "Monoid — #{Enum.join(list, " · ")}"
    end
  end

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp normalize_email(value) when is_binary(value) do
    trimmed = value |> String.trim() |> String.downcase()
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_email(_), do: nil

  defp present_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_string(_), do: nil
end
