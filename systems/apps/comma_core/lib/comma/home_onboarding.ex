defmodule Comma.HomeOnboarding do
  @moduledoc """
  Single idempotent Home Widget seeding coordinator for Onboarding × Home.

  Responsibilities:
  1. Trigger A (`seed_for_plugin/4`, post-commit write paths): maps explicitly
     whitelisted content-integration plugins (`google`, `google-workspace`, `github`,
     `slack`, `linear`, `notion`, `feishu`, `lark`, `figma`, `zoom`) to starter Home
     Widgets with honest on-demand refresh actions. Compute/device plugins are ignored.
  2. Trigger B (`reconcile_layout/4`, one-shot on first `GET /home/layout`):
     when a workspace has never completed default seeding (`defaults_seeded_at == nil`)
     and is still in initial onboarding state (no custom/edited/loop-bound widgets and
     no `dismissed_seed_keys`), seeds BOTH `default:weather` + `default:next_holiday`
     (`1×1`) AND starter cards for any installed whitelisted plugins in one atomic pass.
  3. Zero-LLM live read projection (`refresh_ephemeral_layout/3`): projects untouched
     starter cards in the viewer's language in memory (including upgrading legacy
     unedited `app:*` starter buttons to native silent `refresh` actions).
  4. Uninstall cleanup (`cleanup_for_uninstalled_plugin/3`): archives unedited
     (`view_rev == 1`, `loop_id == nil`) `app:<slug>` cards without marking them
     dismissed so re-installing later re-seeds cleanly.
  """

  require Logger

  alias Comma.HomeOnboarding.{Geo, Holidays, Monoid, Weather}
  alias Comma.{MemberSourceItems, PluginInstallations, Recommendations, Workspaces}
  alias SalixStore.{DynamicUIView, HomeWidgets, Ids, StillfailStations}

  @whitelisted_slugs MapSet.new(~w(
    google google-workspace github slack linear notion feishu lark figma zoom
  ))

  @doc "Single source of truth for system-managed live-projected onboarding seed keys."
  @spec ephemeral_seed_keys() :: [String.t()]
  def ephemeral_seed_keys, do: HomeWidgets.ephemeral_seed_keys()

  @doc "Whether `seed_key` is a system-managed live-projected onboarding seed key."
  @spec ephemeral_seed_key?(String.t() | term()) :: boolean()
  def ephemeral_seed_key?(seed_key) when is_binary(seed_key),
    do: seed_key in ephemeral_seed_keys()

  def ephemeral_seed_key?(_), do: false

  @doc "Whether `plugin_slug` is an explicitly whitelisted content integration."
  @spec supported_plugin_slug?(String.t() | term()) :: boolean()
  def supported_plugin_slug?(plugin_slug) when is_binary(plugin_slug) do
    MapSet.member?(@whitelisted_slugs, normalize_slug(plugin_slug))
  end

  def supported_plugin_slug?(_), do: false

  @doc """
  Seeds starter Home Widget(s) for a newly connected whitelisted plugin slug only
  when the workspace is still in a fresh empty Home / initial Onboarding state
  (no user-created, edited, loop/schedule-bound, or historically archived custom
  non-builtin widgets).
  Must be called AFTER any `Comma.Repo` transaction commits.
  No-ops with zero queries when slug is not whitelisted.
  """
  @spec seed_for_plugin(map() | String.t(), String.t(), map() | nil, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def seed_for_plugin(workspace_or_group_id, plugin_slug, plugin_meta \\ nil, opts \\ [])

  def seed_for_plugin(workspace_or_group_id, plugin_slug, plugin_meta, opts)
      when is_binary(plugin_slug) and is_list(opts) do
    group_id = resolve_group_id(workspace_or_group_id)
    slug = normalize_slug(plugin_slug)

    if is_nil(group_id) or not MapSet.member?(@whitelisted_slugs, slug) do
      {:ok, []}
    else
      specs = plugin_specs(slug, plugin_meta, opts)
      HomeWidgets.seed_widgets(group_id, specs, only_if_onboarding_home?: true)
    end
  rescue
    e ->
      Logger.warning("HomeOnboarding.seed_for_plugin failed open: #{inspect(e.__struct__)}")
      {:ok, []}
  end

  def seed_for_plugin(_workspace, _plugin_slug, _plugin_meta, _opts), do: {:ok, []}

  @doc """
  Archives unedited (`view_rev == 1`, `loop_id == nil`) seeded app card(s) when
  a plugin is uninstalled, without writing to `dismissed_seed_keys`.
  """
  @spec cleanup_for_uninstalled_plugin(map() | String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def cleanup_for_uninstalled_plugin(workspace_or_group_id, plugin_slug, opts \\ [])

  def cleanup_for_uninstalled_plugin(workspace_or_group_id, plugin_slug, opts)
      when is_binary(plugin_slug) and is_list(opts) do
    group_id = resolve_group_id(workspace_or_group_id)
    slug = normalize_slug(plugin_slug)

    if is_nil(group_id) or not MapSet.member?(@whitelisted_slugs, slug) do
      {:ok, 0}
    else
      app_seed_keys =
        slug
        |> plugin_specs(nil)
        |> Enum.reject(&(&1["kind"] == "builtin"))
        |> Enum.map(& &1["seed_key"])

      HomeWidgets.archive_unedited_seeded_widgets(group_id, app_seed_keys)
    end
  rescue
    e ->
      Logger.warning(
        "HomeOnboarding.cleanup_for_uninstalled_plugin failed open: #{inspect(e.__struct__)}"
      )

      {:ok, 0}
  end

  def cleanup_for_uninstalled_plugin(_workspace, _plugin_slug, _opts), do: {:ok, 0}

  @doc """
  Idempotently seeds the preset `app:monoid` widget when `workspace_or_group_id`
  has at least one paired Monoid (`still.fail`) workspace. Uses
  `only_if_onboarding_home?: false` so both fresh empty Homes and existing
  workspaces connecting Monoid for the first time receive the card, while still
  respecting `dismissed_seed_keys` and deduplicating active cards.
  """
  @spec seed_monoid_if_connected(map() | String.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def seed_monoid_if_connected(workspace_or_group_id, opts \\ [])

  def seed_monoid_if_connected(workspace_or_group_id, opts) when is_list(opts) do
    group_id = resolve_group_id(workspace_or_group_id)

    if is_nil(group_id) or not monoid_connected?(group_id, opts) do
      {:ok, []}
    else
      # Always persist a viewer-neutral empty template; never write any member's
      # personal sessions into the shared `home_widgets` row.
      spec = Monoid.seed_widget_spec()

      HomeWidgets.seed_widgets(group_id, [spec],
        only_if_onboarding_home?: false,
        mark_defaults_seeded?: false
      )
    end
  rescue
    e ->
      Logger.warning(
        "HomeOnboarding.seed_monoid_if_connected failed open: #{inspect(e.__struct__)}"
      )

      {:ok, []}
  end

  def seed_monoid_if_connected(_workspace, _opts), do: {:ok, []}

  @doc """
  Archives an unedited (`view_rev == 1`, `loop_id == nil`) preset `app:monoid`
  card when the Group no longer has any `still.fail` station, without writing
  to `dismissed_seed_keys` so reconnecting Monoid later re-seeds cleanly.
  """
  @spec cleanup_monoid_if_disconnected(map() | String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def cleanup_monoid_if_disconnected(workspace_or_group_id, opts \\ [])

  def cleanup_monoid_if_disconnected(workspace_or_group_id, opts) when is_list(opts) do
    group_id = resolve_group_id(workspace_or_group_id)

    if is_nil(group_id) do
      {:ok, 0}
    else
      has_claimed? =
        case Keyword.fetch(opts, :has_stillfail_station?) do
          {:ok, bool} when is_boolean(bool) ->
            bool

          _ ->
            case has_claimed_stillfail_workspace?(group_id) do
              {:ok, bool} -> bool
              _ -> true
            end
        end

      if has_claimed? do
        {:ok, 0}
      else
        HomeWidgets.archive_unedited_seeded_widgets(group_id, [Monoid.seed_key()])
      end
    end
  rescue
    e ->
      Logger.warning(
        "HomeOnboarding.cleanup_monoid_if_disconnected failed open: #{inspect(e.__struct__)}"
      )

      {:ok, 0}
  end

  def cleanup_monoid_if_disconnected(_workspace, _opts), do: {:ok, 0}

  @doc """
  Seeds the two zero-auth default `1×1` widgets (`default:weather`, `default:next_holiday`)
  into the default Space when `defaults_seeded_at` is nil and the workspace has no
  non-builtin widget history.
  """
  @spec ensure_default_widgets(map() | String.t(), map() | nil, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def ensure_default_widgets(workspace_or_group_id, geo \\ nil, opts \\ [])

  def ensure_default_widgets(workspace_or_group_id, geo, opts) when is_list(opts) do
    group_id = resolve_group_id(workspace_or_group_id)

    if is_nil(group_id) do
      {:ok, []}
    else
      locale = locale(opts)
      resolved_geo = Map.put(normalize_geo(geo), :locale, locale)
      now = Keyword.get(opts, :now) || SystemsClock.utc_now()

      specs = [
        Weather.build_widget_spec(resolved_geo, Keyword.merge(opts, now: now, locale: locale)),
        Holidays.build_widget_spec(resolved_geo, now)
      ]

      HomeWidgets.seed_widgets(group_id, specs, only_if_empty?: true)
    end
  rescue
    e ->
      Logger.warning(
        "HomeOnboarding.ensure_default_widgets failed open: #{inspect(e.__struct__)}"
      )

      {:ok, []}
  end

  @doc """
  One-shot onboarding check on `GET /home/layout`.
  - When `layout["defaults_seeded_at"]` is already set: O(1) memory short-circuit
    (0 `Comma.Repo` queries, 0 locks, 0 writes, 0 `Geo` parsing).
  - On first-ever check (`defaults_seeded_at == nil`): if the workspace is not a
    fresh empty Home (any non-builtin widget or non-empty `dismissed_seed_keys`,
    enforced transactionally in DB via `only_if_empty?: true`), stamps
    `defaults_seeded_at` and returns `:noop` without backfilling app placeholders.
    Only on a fresh empty Home with zero non-builtin history does it seed either
    installed whitelisted plugin starter cards or `default:weather` +
    `default:next_holiday`, stamping `defaults_seeded_at`.
  """
  @spec reconcile_layout(map(), map(), (-> map()) | map() | nil, keyword()) ::
          {:seeded, [map()]} | :noop
  def reconcile_layout(workspace, layout, geo_or_fun \\ nil, opts \\ [])

  def reconcile_layout(workspace, layout, geo_or_fun, opts)
      when is_map(workspace) and is_map(layout) and is_list(opts) do
    group_id = resolve_group_id(workspace)
    widgets = Map.get(layout, "widgets") || []
    dismissed_seed_keys = MapSet.new(Map.get(layout, "dismissed_seed_keys") || [])

    # Compensate stale untouched `app:monoid` cards even before `defaults_seeded_at`
    # is stamped (e.g., if a cascaded borrowing unlink happened while no observer ran).
    {widgets, archived_stale_monoid?} =
      compensate_disconnected_monoid(group_id, widgets, opts)

    if not is_nil(Map.get(layout, "defaults_seeded_at")) do
      case reconcile_connected_monoid(group_id, widgets, dismissed_seed_keys, opts) do
        :noop when archived_stale_monoid? -> {:seeded, []}
        other -> other
      end
    else
      workspace_id = workspace["id"]
      dismissed_builtins = MapSet.new(Map.get(layout, "dismissed_builtin_types") || [])

      onboarding_home? =
        MapSet.size(dismissed_seed_keys) == 0 and
          not Enum.any?(widgets, fn widget ->
            widget["kind"] != "builtin" and widget["phase"] != "archived" and
              (is_nil(widget["seed_key"]) or
                 not is_nil(widget["loop_id"]) or
                 not is_nil(widget["schedule_id"]) or
                 ((widget["view_rev"] || 1) > 1 and not ephemeral_unmodified?(widget)))
          end)

      if not onboarding_home? do
        _ = HomeWidgets.mark_defaults_seeded(group_id)

        case reconcile_connected_monoid(group_id, widgets, dismissed_seed_keys, opts) do
          :noop when archived_stale_monoid? -> {:seeded, []}
          other -> other
        end
      else
        viewer_locale = locale(opts)
        geo = Map.put(normalize_geo(resolve_lazy_geo(geo_or_fun)), :locale, viewer_locale)
        now = Keyword.get(opts, :now) || SystemsClock.utc_now()

        weather_opts =
          opts
          |> Keyword.merge(now: now, locale: viewer_locale, skip_availability_check: true)

        default_specs = [
          Weather.build_widget_spec(geo, weather_opts),
          Holidays.build_widget_spec(geo, now)
        ]

        installed_slugs =
          workspace_id
          |> fetch_installed_slugs(opts)
          |> Enum.filter(&MapSet.member?(@whitelisted_slugs, &1))

        active_builtins =
          widgets
          |> Enum.filter(&(&1["phase"] != "archived"))
          |> Enum.map(& &1["builtin_type"])
          |> Enum.reject(&is_nil/1)
          |> MapSet.new()

        plugin_specs =
          installed_slugs
          |> Enum.flat_map(&plugin_specs(&1, nil, opts))
          |> Enum.uniq_by(& &1["seed_key"])
          |> Enum.reject(fn spec ->
            bt = spec["builtin_type"]

            spec["kind"] == "builtin" and is_binary(bt) and
              (MapSet.member?(active_builtins, bt) or
                 MapSet.member?(dismissed_builtins, bt))
          end)

        monoid_specs =
          if monoid_connected?(group_id, opts) do
            [Monoid.seed_widget_spec()]
          else
            []
          end

        combined_specs = default_specs ++ plugin_specs ++ monoid_specs

        case HomeWidgets.seed_widgets(group_id, combined_specs,
               only_if_onboarding_home?: true,
               mark_defaults_seeded?: true
             ) do
          {:ok, [_ | _] = inserted} -> {:seeded, inserted}
          _ when archived_stale_monoid? -> {:seeded, []}
          _ -> :noop
        end
      end
    end
  rescue
    e ->
      Logger.warning("HomeOnboarding.reconcile_layout failed open: #{inspect(e.__struct__)}")
      :noop
  end

  def reconcile_layout(_workspace, _layout, _geo_or_fun, _opts), do: :noop

  @doc "Projects untouched starter cards for this viewer without writing to the shared layout."
  def refresh_ephemeral_layout(layout, geo_or_fun, opts \\ [])

  def refresh_ephemeral_layout(%{"widgets" => widgets} = layout, geo_or_fun, opts)
      when is_list(widgets) do
    geo =
      if Enum.any?(
           widgets,
           &(untouched?(&1) and &1["seed_key"] in ["default:weather", "default:next_holiday"])
         ),
         do: resolve_lazy_geo(geo_or_fun)

    Map.put(layout, "widgets", Enum.map(widgets, &project_widget(&1, geo, opts)))
  rescue
    _ -> layout
  end

  def refresh_ephemeral_layout(layout, _, _), do: layout

  @doc """
  Returns true when `widget` is an active, system-managed ephemeral onboarding
  widget (`ephemeral_seed_keys/0`) whose view has not been edited by a user or
  agent.
  """
  @spec ephemeral_unmodified?(map()) :: boolean()
  def ephemeral_unmodified?(%{"seed_key" => sk} = widget) when is_binary(sk) do
    if widget["phase"] == "archived" do
      false
    else
      view_rev = widget["view_rev"] || 1
      ephemeral_rev = get_in(widget, ["state_json", "_ephemeral_view_rev"])

      ephemeral_seed_key?(sk) and
        is_nil(widget["ui_ref"]) and
        (view_rev == 1 or ephemeral_rev == view_rev)
    end
  end

  def ephemeral_unmodified?(_), do: false

  @doc """
  Returns the canonical starter refresh specification (`%{seed_key, size, title, icon, subtitle, body, request}`)
  for an `app:*` onboarding seed key so `HomeWidgetRefresh` and `plugin_specs/3` share one source of truth.
  """
  @spec seed_refresh_spec(String.t() | nil, keyword()) :: {:ok, map()} | :error
  def seed_refresh_spec(seed_key, opts \\ [])

  def seed_refresh_spec(seed_key, opts) when is_binary(seed_key) and is_list(opts) do
    case app_starter_attrs(seed_key, Comma.Locale.zh?(locale(opts))) do
      %{} = attrs -> {:ok, attrs}
      nil -> :error
    end
  end

  def seed_refresh_spec(_seed_key, _opts), do: :error

  defp untouched?(%{"view_rev" => 1} = widget) do
    widget["phase"] != "archived" and is_nil(widget["loop_id"]) and is_nil(widget["schedule_id"])
  end

  defp untouched?(widget) when is_map(widget) do
    is_nil(widget["loop_id"]) and is_nil(widget["schedule_id"]) and ephemeral_unmodified?(widget)
  end

  defp untouched?(_), do: false

  def slack_starter?(w) do
    w["seed_key"] == "app:slack" and is_nil(w["source_conversation_id"]) and
      (untouched?(w) or HomeWidgets.system_refreshed_slack?(w))
  end

  def sole_viewer?(workspace, owner), do: viewer_access(workspace, owner) == true

  defp viewer_access(workspace, owner) do
    group = workspace["default_group_id"]

    with true <- workspace["status"] == "active" and workspace["kind"] in ~w(standard team),
         {:ok, ^owner} <- Workspaces.sole_owner_user_id(group),
         {:ok, record} <- SalixAgent.GroupContext.get(group, workspace["salix_tenant_id"]) do
      record["project_kind"] != "privacy"
    else
      {:error, _} -> :unavailable
      _ -> false
    end
  end

  def slack_source(widget, group, user) do
    owner = user["id"]

    with true <- slack_starter?(widget),
         {:ok, ws} <- Workspaces.get_by_group(group),
         true <- viewer_access(ws, owner) do
      case Recommendations.get_runtime_profile(ws["id"], owner) do
        {:ok, profile} ->
          ids = MemberSourceItems.enabled_source_ids(profile, "slack")
          if ids == [], do: :unbound, else: {:slack, profile, ids}

        {:error, :not_found} ->
          :unbound
      end
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  def redact_slack(widget, opts \\ []) do
    if slack_starter?(widget) do
      guide = project_starter(widget, nil, opts)
      guide = if is_nil(widget["ui_ref"]), do: guide, else: Map.put(guide, "ui_ref", nil)

      guide =
        if HomeWidgets.system_refreshed_slack?(widget),
          do: Map.put(guide, "title", "Slack"),
          else: guide

      if (widget["view_rev"] || 1) > 1,
        do: put_in(guide, ["state_json", "_ephemeral_view_rev"], widget["view_rev"]),
        else: guide
    else
      widget
    end
  end

  defp project_slack(widget, guide, opts) do
    group = opts[:group_id]
    user = opts[:user]

    with {:slack, profile, _} <- slack_source(widget, group, user),
         {:ok, items} <- Comma.Salix.Client.home_slack_items(group, user, profile) do
      zh = Comma.Locale.zh?(locale(opts))
      rows = Enum.map(items, &slack_row/1)
      payload = guide["ui_payload"]
      subtitle = if zh, do: "提及、私信和相关讨论", else: "Mentions, messages and threads"

      button =
        Map.put(
          List.last(payload["view"]["children"]),
          "label",
          if(zh, do: "刷新", else: "Refresh")
        )

      content =
        if rows == [] do
          %{
            "type" => "text",
            "text" => if(zh, do: "已同步，暂无待看的消息", else: "Up to date. No new messages.")
          }
        else
          %{"type" => "list", "items" => rows}
        end

      view = %{
        payload["view"]
        | "density" => "compact",
          "subtitle" => subtitle,
          "children" => [content, button]
      }

      :ok = DynamicUIView.validate(view, payload["state"])
      put_in(guide, ["ui_payload", "view"], view)
    else
      status when status in [:unbound, false] ->
        if HomeWidgets.system_refreshed_slack?(widget), do: widget, else: guide

      _ ->
        guide
    end
  rescue
    _ -> guide
  catch
    :exit, _ -> guide
  end

  defp slack_row(item) do
    label =
      Comma.ProviderDisplay.channel_label("slack", item.facts["channelName"]) ||
        item.quote["author"] || ""

    meta = label |> String.trim() |> String.slice(0, 30)
    row = %{"title" => item.title, "action" => %{"openUrl" => item.url}}
    if meta == "", do: row, else: Map.put(row, "meta", meta)
  end

  @doc "Identify starter cards from server metadata, including meetings created before seed keys."
  def project_widget(widget, geo_or_fun, opts \\ []) do
    cond do
      slack_starter?(widget) -> project_slack(widget, redact_slack(widget, opts), opts)
      untouched?(widget) -> project_starter(widget, geo_or_fun, opts)
      true -> widget
    end
  rescue
    _ ->
      if is_map(widget) and widget["seed_key"] == Monoid.seed_key() and
           ephemeral_unmodified?(widget) do
        fallback = Monoid.seed_widget_spec(opts)

        widget
        |> Map.merge(Map.take(fallback, ~w(ui_payload state_json)))
        |> Map.put("title", projected_title(widget, fallback))
        |> Map.put("icon", projected_icon(widget, fallback))
      else
        widget
      end
  end

  defp project_starter(%{"kind" => "builtin", "builtin_type" => "meetings"} = widget, _, opts) do
    if widget["seed_key"] in [nil, "builtin:meetings"] and widget["title"] in ["Meetings", "会议"] do
      Map.put(widget, "title", meetings_title(Comma.Locale.zh?(locale(opts))))
    else
      widget
    end
  end

  defp project_starter(widget, geo_or_fun, opts) do
    opts =
      if Keyword.has_key?(opts, :group_id) do
        opts
      else
        Keyword.put(opts, :group_id, widget["workspace_id"])
      end

    with %{} = spec <- starter(widget["seed_key"], geo_or_fun, opts) do
      projected =
        widget
        |> Map.merge(Map.take(spec, ~w(ui_payload state_json)))
        |> Map.put("title", projected_title(widget, spec))
        |> Map.put("icon", projected_icon(widget, spec))

      case get_in(widget, ["state_json", "_refreshed_at"]) do
        time when is_integer(time) -> put_in(projected, ["state_json", "_refreshed_at"], time)
        _ -> projected
      end
    else
      _ -> widget
    end
  end

  # Title and icon edits do not change view_rev. Weather icons track live conditions.
  defp projected_icon(widget, spec) do
    if widget["seed_key"] == "default:weather" or widget["icon"] in [nil, "", spec["icon"]],
      do: spec["icon"],
      else: widget["icon"]
  end

  defp projected_title(widget, spec) do
    title = widget["title"]

    if title in [nil, "", spec["title"]] or default_title?(widget, title),
      do: spec["title"],
      else: title
  end

  defp default_title?(%{"seed_key" => "app:feishu"}, title), do: title in ["Feishu", "飞书"]
  defp default_title?(%{"seed_key" => "app:monoid"}, title), do: title == "Monoid"

  defp default_title?(%{"seed_key" => "default:weather"} = widget, title) do
    case get_in(widget, ["state_json", "city"]) do
      city when is_binary(city) and city != "" -> title in ["#{city} Weather", "#{city}天气"]
      _ -> String.ends_with?(title, [" Weather", "天气"])
    end
  end

  defp default_title?(%{"seed_key" => "default:next_holiday"}, title),
    do: Holidays.known_name?(title)

  defp default_title?(_, _), do: false

  defp meetings_title(zh), do: if(zh, do: "会议", else: "Meetings")

  defp starter("default:weather", geo, opts) do
    Weather.build_widget_spec(
      normalize_geo(resolve_lazy_geo(geo)),
      Keyword.put(opts, :locale, locale(opts))
    )
  end

  defp starter("default:next_holiday", geo, opts) do
    location = Map.put(normalize_geo(resolve_lazy_geo(geo)), :locale, locale(opts))
    Holidays.build_widget_spec(location, opts[:now] || SystemsClock.utc_now())
  end

  defp starter("app:monoid", _geo, opts) do
    Monoid.build_widget_spec(Keyword.get(opts, :group_id), opts)
  end

  defp starter("app:gmail" = key, _, opts) do
    Enum.find(plugin_specs("google", nil, opts), &(&1["seed_key"] == key))
  end

  defp starter("app:" <> slug = key, _, opts) do
    Enum.find(plugin_specs(slug, nil, opts), &(&1["seed_key"] == key))
  end

  defp starter(_, _, _), do: nil

  defp locale(opts),
    do: Comma.Locale.normalize(opts[:locale]) || Comma.Locale.resolve(opts[:user], nil)

  @doc "Resolve only app cards for the requested integrations. Meetings stays on Home."
  def create_space(workspace, %{"onboarding" => config} = params, opts) do
    with %{"plugin_slugs" => slugs} when is_list(slugs) <- config,
         true <- Map.keys(config) -- ~w(plugin_slugs only_if_first_custom_space) == [],
         first? when is_boolean(first?) <- Map.get(config, "only_if_first_custom_space", false),
         true <- length(slugs) <= 32,
         slugs = slugs |> Enum.map(&normalize_slug/1) |> Enum.uniq(),
         true <- Enum.all?(slugs, &MapSet.member?(@whitelisted_slugs, &1)),
         true <- Map.keys(params) -- ~w(id name icon theme sort_order onboarding) == [] do
      specs = selected_apps(slugs, opts)

      # Resolve Comma data before Salix locks the workspace. Only a missing seed needs it.
      connected_keys =
        if specs == [] do
          {:ok, MapSet.new()}
        else
          with {:ok, ids} <- PluginInstallations.installed_plugin_ids(workspace["id"]) do
            {:ok, ids |> selected_apps(opts) |> MapSet.new(& &1["seed_key"])}
          end
        end

      HomeWidgets.create_onboarding_space(
        resolve_group_id(workspace),
        params,
        first?,
        specs,
        connected_keys
      )
    else
      _ -> {:error, :invalid_arguments}
    end
  end

  defp selected_apps(slugs, opts) do
    slugs
    |> Enum.flat_map(&plugin_specs(&1, nil, opts))
    |> Enum.filter(&String.starts_with?(&1["seed_key"], "app:"))
    |> Enum.uniq_by(& &1["seed_key"])
  end

  @doc "Starter cards for a supported integration."
  def plugin_specs(plugin_slug, _plugin_meta \\ nil, opts \\ []) when is_binary(plugin_slug) do
    zh = Comma.Locale.zh?(locale(opts))

    case normalize_slug(plugin_slug) do
      s when s in ["google", "google-workspace"] ->
        [
          %{
            "seed_key" => "builtin:meetings",
            "kind" => "builtin",
            "builtin_type" => "meetings",
            "size" => "large",
            "title" => meetings_title(zh),
            "icon" => "calendar"
          },
          app_widget_spec(zh, app_starter_attrs("app:gmail", zh))
        ]

      slug when slug in ~w(github slack linear notion feishu lark figma zoom) ->
        [app_widget_spec(zh, app_starter_attrs("app:" <> slug, zh))]

      _other ->
        []
    end
  end

  defp app_starter_attrs("app:gmail", zh) do
    %{
      seed_key: "app:gmail",
      size: "large",
      title: "Gmail",
      icon: "gmail",
      subtitle: if(zh, do: "重要未读邮件", else: "Important unread & priority emails"),
      body:
        if(zh,
          do: "点击「立即更新」查看 Gmail 中的重要未读邮件。",
          else: "Tap Update now to pull your important unread Gmail threads."
        ),
      request:
        if(zh,
          do: "帮我汇总 Gmail 中的重要未读邮件，并标出紧急事项。",
          else: "Summarize my important unread Gmail messages and highlight anything urgent."
        )
    }
  end

  defp app_starter_attrs("app:github", zh) do
    %{
      seed_key: "app:github",
      size: "large",
      title: "GitHub",
      icon: "github",
      subtitle: if(zh, do: "待评审的拉取请求和分配给我的议题", else: "PRs awaiting review & assigned issues"),
      body:
        if(zh,
          do: "点击「立即更新」查看待评审的拉取请求和分配给你的议题。",
          else: "Tap Update now to pull PRs awaiting your review and assigned issues."
        ),
      request:
        if(zh,
          do: "帮我列出 GitHub 上待我评审的拉取请求和分配给我的议题。",
          else: "Show my GitHub PRs awaiting review and issues assigned to me."
        )
    }
  end

  defp app_starter_attrs("app:slack", zh) do
    %{
      seed_key: "app:slack",
      size: "large",
      title: "Slack",
      icon: "slack",
      subtitle: if(zh, do: "未读的提及和重要讨论", else: "Unread @mentions & key threads"),
      body:
        if(zh,
          do: "点击「立即更新」汇总 Slack 中提到你的未读消息和重要讨论。",
          else: "Tap Update now to summarize your unread Slack @mentions and threads."
        ),
      request:
        if(zh,
          do: "帮我汇总 Slack 中提到我的未读消息和重要讨论。",
          else: "Summarize my unread Slack @mentions and important threads."
        )
    }
  end

  defp app_starter_attrs("app:linear", zh) do
    %{
      seed_key: "app:linear",
      size: "large",
      title: "Linear",
      icon: "linear",
      subtitle: if(zh, do: "本周期分配给我的任务", else: "Current cycle issues assigned to me"),
      body:
        if(zh,
          do: "点击「立即更新」查看本周期的 Linear 任务。",
          else: "Tap Update now to load your current Linear cycle issues."
        ),
      request:
        if(zh,
          do: "列出我在 Linear 本周期的任务，并标出阻塞项。",
          else: "List my Linear issues in the current cycle and highlight blockers."
        )
    }
  end

  defp app_starter_attrs("app:notion", zh) do
    %{
      seed_key: "app:notion",
      size: "large",
      title: "Notion",
      icon: "notion",
      subtitle: if(zh, do: "最近的文档更新和提及", else: "Recent doc updates & @mentions"),
      body:
        if(zh,
          do: "点击「立即更新」查看 Notion 文档更新和提到你的页面。",
          else: "Tap Update now to check recent Notion updates and @mentions."
        ),
      request:
        if(zh,
          do: "帮我查看最近更新的 Notion 文档和提到我的页面。",
          else: "Show recent Notion document updates and pages mentioning me."
        )
    }
  end

  defp app_starter_attrs("app:feishu", zh) do
    %{
      seed_key: "app:feishu",
      size: "large",
      title: if(zh, do: "飞书", else: "Feishu"),
      icon: "feishu",
      subtitle: if(zh, do: "未读消息和待审批事项", else: "Unread messages & pending approvals"),
      body:
        if(zh,
          do: "点击「立即更新」汇总未读的飞书消息和待审批事项。",
          else: "Tap Update now to summarize unread Feishu messages and approvals."
        ),
      request:
        if(zh,
          do: "帮我汇总未读的飞书消息和待审批事项。",
          else: "Summarize my unread Feishu messages and pending approvals."
        )
    }
  end

  defp app_starter_attrs("app:lark", zh) do
    %{
      seed_key: "app:lark",
      size: "large",
      title: "Lark",
      icon: "feishu",
      subtitle: if(zh, do: "未读消息和待审批事项", else: "Unread messages & pending approvals"),
      body:
        if(zh,
          do: "点击「立即更新」汇总未读的 Lark 消息和待审批事项。",
          else: "Tap Update now to summarize unread Lark messages and approvals."
        ),
      request:
        if(zh,
          do: "帮我汇总未读的 Lark 消息和待审批事项。",
          else: "Summarize my unread Lark messages and pending approvals."
        )
    }
  end

  defp app_starter_attrs("app:figma", zh) do
    %{
      seed_key: "app:figma",
      size: "regular",
      title: "Figma",
      icon: "figma",
      subtitle: if(zh, do: "设计评论和提及", else: "Design comments & @mentions"),
      body: if(zh, do: "已就绪，打开 ⋯ 即可刷新。", else: "Ready to sync — open ⋯ to refresh."),
      request:
        if(zh,
          do: "帮我查看最近的 Figma 设计评论和提到我的消息。",
          else: "Check my recent Figma design comments and @mentions."
        )
    }
  end

  defp app_starter_attrs("app:monoid", zh) do
    %{
      seed_key: "app:monoid",
      size: "medium",
      title: "Monoid",
      icon: "monoid",
      subtitle: if(zh, do: "待我处理与运行中会话", else: "Needs you & running sessions"),
      body: if(zh, do: "已连接，随时同步最新会话状态。", else: "Connected — live session status."),
      request:
        if(zh,
          do:
            "调用 internal.station_task.list（source: \"stillfail\"）获取当前 Monoid 工作区中待我处理与进行中的最新会话状态并更新此小组件。",
          else:
            "Call internal.station_task.list (source: \"stillfail\") to fetch the latest Monoid sessions waiting on me or currently running and update this widget."
        )
    }
  end

  defp app_starter_attrs("app:zoom", zh) do
    %{
      seed_key: "app:zoom",
      size: "regular",
      title: "Zoom",
      icon: "zoom",
      subtitle: if(zh, do: "下一场 Zoom 会议", else: "Next Zoom meeting"),
      body: if(zh, do: "已就绪，打开 ⋯ 即可刷新。", else: "Ready to sync — open ⋯ to refresh."),
      request:
        if(zh,
          do: "帮我查看下一场 Zoom 会议和入会链接。",
          else: "Check my next upcoming Zoom meeting and join link."
        )
    }
  end

  defp app_starter_attrs(_, _), do: nil

  defp app_widget_spec(zh, attrs) do
    # Regular (1×1) tiles follow the Home tile budget: no controls (prevents useCut clipping).
    children =
      if attrs.size == "regular" do
        [
          %{
            "type" => "text",
            "role" => "body",
            "text" => attrs.body,
            "muted" => true,
            "lines" => 2
          }
        ]
      else
        [
          %{
            "type" => "text",
            "role" => "body",
            "text" => attrs.body,
            "muted" => true,
            "lines" => 2
          },
          %{
            "type" => "button",
            "label" => if(zh, do: "立即更新", else: "Update now"),
            "variant" => "secondary",
            "action" => %{"refresh" => true}
          }
        ]
      end

    view = %{
      "type" => "surface",
      "title" => attrs.title,
      "icon" => attrs.icon,
      "subtitle" => attrs.subtitle,
      "density" => if(attrs.size == "regular", do: "compact", else: "comfortable"),
      "children" => children
    }

    state = %{
      "seedKey" => attrs.seed_key,
      "status" => "ready"
    }

    :ok = DynamicUIView.validate(view, state)

    %{
      "seed_key" => attrs.seed_key,
      "kind" => "custom_ui",
      "size" => attrs.size,
      "title" => attrs.title,
      "icon" => attrs.icon,
      "ui_payload" => %{
        "version" => 5,
        "summary" => "#{attrs.title} — #{attrs.subtitle}",
        "view" => view,
        "state" => state
      },
      "state_json" => state
    }
  end

  defp compensate_disconnected_monoid(group_id, widgets, opts) do
    monoid_key = Monoid.seed_key()

    active_monoid =
      Enum.find(widgets, fn w ->
        w["phase"] != "archived" and w["seed_key"] == monoid_key
      end)

    if is_binary(group_id) and group_id != "" and is_map(active_monoid) and
         ephemeral_unmodified?(active_monoid) and monoid_definitely_disconnected?(group_id, opts) do
      case HomeWidgets.archive_unedited_seeded_widgets(group_id, [monoid_key]) do
        {:ok, count} when count > 0 ->
          remaining = Enum.reject(widgets, &(&1["id"] == active_monoid["id"]))
          {remaining, true}

        _ ->
          {widgets, false}
      end
    else
      {widgets, false}
    end
  end

  defp reconcile_connected_monoid(group_id, widgets, dismissed_seed_keys, opts) do
    monoid_key = Monoid.seed_key()

    active_monoid =
      Enum.find(widgets, fn w ->
        w["phase"] != "archived" and w["seed_key"] == monoid_key
      end)

    cond do
      is_nil(group_id) ->
        :noop

      is_map(active_monoid) ->
        :noop

      MapSet.member?(dismissed_seed_keys, monoid_key) ->
        :noop

      not monoid_connected?(group_id, opts) ->
        :noop

      true ->
        spec = Monoid.seed_widget_spec()

        case HomeWidgets.seed_widgets(group_id, [spec],
               only_if_onboarding_home?: false,
               mark_defaults_seeded?: false
             ) do
          {:ok, [_ | _] = inserted} -> {:seeded, inserted}
          _ -> :noop
        end
    end
  end

  defp monoid_definitely_disconnected?(group_id, opts) do
    case Keyword.fetch(opts, :monoid_connected?) do
      {:ok, false} ->
        true

      {:ok, true} ->
        false

      _ ->
        case has_claimed_stillfail_workspace?(group_id) do
          {:ok, false} -> true
          _ -> false
        end
    end
  end

  defp monoid_connected?(group_id, opts) do
    case Keyword.fetch(opts, :monoid_connected?) do
      {:ok, bool} when is_boolean(bool) ->
        bool

      _ ->
        case has_claimed_stillfail_workspace?(group_id) do
          {:ok, true} -> true
          _ -> false
        end
    end
  end

  defp has_claimed_stillfail_workspace?(group_id) when is_binary(group_id) and group_id != "" do
    if Ids.valid_group_id?(group_id) do
      StillfailStations.has_claimed_workspace?(Ids.tenant_id_from_group!(group_id), group_id)
    else
      {:ok, false}
    end
  end

  defp has_claimed_stillfail_workspace?(_), do: {:ok, false}

  defp fetch_installed_slugs(workspace_id, opts) do
    case Keyword.get(opts, :installed_plugin_ids) do
      ids when is_list(ids) ->
        ids

      %MapSet{} = set ->
        MapSet.to_list(set)

      nil ->
        case PluginInstallations.installed_plugin_ids(workspace_id) do
          {:ok, ids} -> MapSet.to_list(ids)
          _ -> []
        end
    end
    |> Enum.map(&normalize_slug/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.sort()
  end

  defp resolve_group_id(%{"default_group_id" => gid}) when is_binary(gid) and gid != "", do: gid
  defp resolve_group_id(%{"group_id" => gid}) when is_binary(gid) and gid != "", do: gid
  defp resolve_group_id(%{"id" => id}) when is_binary(id) and id != "", do: id
  defp resolve_group_id(gid) when is_binary(gid) and gid != "", do: gid
  defp resolve_group_id(_), do: nil

  defp normalize_slug(slug) when is_binary(slug) do
    slug
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9._-]+/, "-")
    |> String.trim("-")
  end

  defp normalize_slug(_), do: ""

  defp resolve_lazy_geo(fun) when is_function(fun, 0), do: fun.()
  defp resolve_lazy_geo(geo), do: geo

  defp normalize_geo(%{} = geo) do
    if Map.has_key?(geo, :country) and Map.has_key?(geo, :city) do
      geo
    else
      Geo.from_headers(geo)
    end
  end

  defp normalize_geo(_), do: Geo.default()
end
