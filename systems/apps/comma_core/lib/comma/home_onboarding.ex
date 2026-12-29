defmodule Comma.HomeOnboarding do
  @moduledoc """
  Single idempotent Home Widget seeding coordinator for Onboarding × Home.

  Responsibilities:
  1. Trigger A (`seed_for_plugin/4`, post-commit write paths): maps explicitly
     whitelisted content-integration plugins (`google`, `google-workspace`, `github`,
     `slack`, `linear`, `notion`, `feishu`, `lark`, `figma`, `zoom`) to starter Home
     Widgets with honest on-demand refresh actions. Compute/device plugins are ignored.
  2. Trigger B (`ensure_default_widgets/3`, one-shot on first empty `GET /home/layout`):
     when a workspace has never completed default seeding (`defaults_seeded_at == nil`),
     has no whitelisted content integrations installed, and has zero non-builtin widget
     history, seeds `default:weather` + `default:next_holiday` (`1×1`).
  3. Zero-LLM live read projection (`refresh_ephemeral_widgets/3`): refreshes
     unedited (`view_rev == 1`) `default:weather` and `default:next_holiday` cards in
     memory using the quantized lat/lon ETS cache and local timezone date.
  4. Uninstall cleanup (`cleanup_for_uninstalled_plugin/3`): archives unedited
     (`view_rev == 1`, `loop_id == nil`) `app:<slug>` cards without marking them
     dismissed so re-installing later re-seeds cleanly.
  """

  require Logger

  alias Comma.HomeOnboarding.{Geo, Holidays, Weather}
  alias Comma.PluginInstallations
  alias SalixStore.{DynamicUIView, HomeWidgets}

  @whitelisted_slugs MapSet.new(~w(
    google google-workspace github slack linear notion feishu lark figma zoom
  ))

  @ephemeral_seed_keys MapSet.new(["default:weather", "default:next_holiday"])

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
      specs = plugin_specs(slug, plugin_meta)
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
      resolved_geo = normalize_geo(geo)
      now = Keyword.get(opts, :now) || SystemsClock.utc_now()

      specs = [
        Weather.build_widget_spec(resolved_geo, Keyword.put_new(opts, :now, now)),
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
    if not is_nil(Map.get(layout, "defaults_seeded_at")) do
      :noop
    else
      group_id = resolve_group_id(workspace)
      workspace_id = workspace["id"]
      widgets = Map.get(layout, "widgets") || []
      dismissed_seed_keys = MapSet.new(Map.get(layout, "dismissed_seed_keys") || [])
      dismissed_builtins = MapSet.new(Map.get(layout, "dismissed_builtin_types") || [])

      empty_home? =
        MapSet.size(dismissed_seed_keys) == 0 and
          not Enum.any?(widgets, &(&1["kind"] != "builtin" and &1["phase"] != "archived"))

      if not empty_home? do
        _ = HomeWidgets.mark_defaults_seeded(group_id)
        :noop
      else
        installed_slugs =
          workspace_id
          |> fetch_installed_slugs(opts)
          |> Enum.filter(&MapSet.member?(@whitelisted_slugs, &1))

        case installed_slugs do
          [_ | _] ->
            active_builtins =
              widgets
              |> Enum.filter(&(&1["phase"] != "archived"))
              |> Enum.map(& &1["builtin_type"])
              |> Enum.reject(&is_nil/1)
              |> MapSet.new()

            missing_specs =
              installed_slugs
              |> Enum.flat_map(&plugin_specs(&1, nil))
              |> Enum.uniq_by(& &1["seed_key"])
              |> Enum.reject(fn spec ->
                bt = spec["builtin_type"]

                spec["kind"] == "builtin" and is_binary(bt) and
                  (MapSet.member?(active_builtins, bt) or
                     MapSet.member?(dismissed_builtins, bt))
              end)

            case missing_specs do
              [] ->
                _ = HomeWidgets.mark_defaults_seeded(group_id)
                :noop

              specs ->
                case HomeWidgets.seed_widgets(group_id, specs,
                       only_if_empty?: true,
                       mark_defaults_seeded?: true
                     ) do
                  {:ok, [_ | _] = inserted} -> {:seeded, inserted}
                  _ -> :noop
                end
            end

          [] ->
            geo = resolve_lazy_geo(geo_or_fun)

            case ensure_default_widgets(
                   workspace,
                   geo,
                   Keyword.put(opts, :skip_availability_check, true)
                 ) do
              {:ok, [_ | _] = inserted} -> {:seeded, inserted}
              _ -> :noop
            end
        end
      end
    end
  rescue
    e ->
      Logger.warning("HomeOnboarding.reconcile_layout failed open: #{inspect(e.__struct__)}")
      :noop
  end

  def reconcile_layout(_workspace, _layout, _geo_or_fun, _opts), do: :noop

  @doc """
  Zero-LLM live read projection for unedited (`view_rev == 1`) `default:weather`
  and `default:next_holiday` cards in `layout`. Skips `geo_or_fun` completely when
  the layout contains no eligible ephemeral cards.
  """
  @spec refresh_ephemeral_layout(map(), (-> map()) | map() | nil, keyword()) :: map()
  def refresh_ephemeral_layout(layout, geo_or_fun, opts \\ [])

  def refresh_ephemeral_layout(%{"widgets" => widgets} = layout, geo_or_fun, opts)
      when is_list(widgets) and is_list(opts) do
    has_ephemeral? = Enum.any?(widgets, &ephemeral_refreshable?/1)

    if not has_ephemeral? do
      layout
    else
      geo = normalize_geo(resolve_lazy_geo(geo_or_fun))
      now = Keyword.get(opts, :now) || SystemsClock.utc_now()
      weather_opts = Keyword.put_new(opts, :now, now)

      updated_widgets =
        Enum.map(widgets, fn widget ->
          if ephemeral_refreshable?(widget) do
            refresh_single_ephemeral(widget, geo, now, weather_opts)
          else
            widget
          end
        end)

      Map.put(layout, "widgets", updated_widgets)
    end
  rescue
    _ -> layout
  end

  def refresh_ephemeral_layout(layout, _geo_or_fun, _opts), do: layout

  defp ephemeral_refreshable?(%{
         "seed_key" => sk,
         "view_rev" => 1,
         "phase" => phase
       })
       when phase != "archived",
       do: MapSet.member?(@ephemeral_seed_keys, sk)

  defp ephemeral_refreshable?(_), do: false

  defp refresh_single_ephemeral(%{"seed_key" => "default:weather"} = widget, geo, _now, opts) do
    spec = Weather.build_widget_spec(geo, opts)

    widget
    |> Map.put("title", spec["title"])
    |> Map.put("icon", spec["icon"])
    |> Map.put("ui_payload", spec["ui_payload"])
    |> Map.put("state_json", spec["state_json"])
  end

  defp refresh_single_ephemeral(%{"seed_key" => "default:next_holiday"} = widget, geo, now, _opts) do
    spec = Holidays.build_widget_spec(geo, now)

    widget
    |> Map.put("title", spec["title"])
    |> Map.put("icon", spec["icon"])
    |> Map.put("ui_payload", spec["ui_payload"])
    |> Map.put("state_json", spec["state_json"])
  end

  defp refresh_single_ephemeral(widget, _geo, _now, _opts), do: widget

  @doc "Returns deterministic starter Home Widget spec(s) for a whitelisted plugin slug."
  @spec plugin_specs(String.t(), map() | nil) :: [map()]
  def plugin_specs(plugin_slug, _plugin_meta \\ nil) when is_binary(plugin_slug) do
    case normalize_slug(plugin_slug) do
      s when s in ["google", "google-workspace"] ->
        [
          %{
            "seed_key" => "builtin:meetings",
            "kind" => "builtin",
            "builtin_type" => "meetings",
            "size" => "large",
            "title" => "Meetings",
            "icon" => "calendar"
          },
          app_widget_spec(%{
            seed_key: "app:gmail",
            size: "large",
            title: "Gmail",
            icon: "gmail",
            subtitle: "Important unread & priority emails",
            badge: "Connected",
            body: "Tap Update now to pull your important unread Gmail threads.",
            request: "Summarize my important unread Gmail messages and highlight anything urgent."
          })
        ]

      "github" ->
        [
          app_widget_spec(%{
            seed_key: "app:github",
            size: "large",
            title: "GitHub",
            icon: "github",
            subtitle: "PRs awaiting review & assigned issues",
            badge: "Connected",
            body: "Tap Update now to pull PRs awaiting your review and assigned issues.",
            request: "Show my GitHub PRs awaiting review and issues assigned to me."
          })
        ]

      "slack" ->
        [
          app_widget_spec(%{
            seed_key: "app:slack",
            size: "large",
            title: "Slack",
            icon: "slack",
            subtitle: "Unread @mentions & key threads",
            badge: "Connected",
            body: "Tap Update now to summarize your unread Slack @mentions and threads.",
            request: "Summarize my unread Slack @mentions and important threads."
          })
        ]

      "linear" ->
        [
          app_widget_spec(%{
            seed_key: "app:linear",
            size: "large",
            title: "Linear",
            icon: "linear",
            subtitle: "Current cycle issues assigned to me",
            badge: "Connected",
            body: "Tap Update now to load your current Linear cycle issues.",
            request: "List my Linear issues in the current cycle and highlight blockers."
          })
        ]

      "notion" ->
        [
          app_widget_spec(%{
            seed_key: "app:notion",
            size: "large",
            title: "Notion",
            icon: "notion",
            subtitle: "Recent doc updates & @mentions",
            badge: "Connected",
            body: "Tap Update now to check recent Notion updates and @mentions.",
            request: "Show recent Notion document updates and pages mentioning me."
          })
        ]

      "feishu" ->
        [
          app_widget_spec(%{
            seed_key: "app:feishu",
            size: "large",
            title: "Feishu",
            icon: "feishu",
            subtitle: "Unread messages & pending approvals",
            badge: "Connected",
            body: "Tap Update now to summarize unread Feishu messages and approvals.",
            request: "Summarize my unread Feishu messages and pending approvals."
          })
        ]

      "lark" ->
        [
          app_widget_spec(%{
            seed_key: "app:lark",
            size: "large",
            title: "Lark",
            icon: "feishu",
            subtitle: "Unread messages & pending approvals",
            badge: "Connected",
            body: "Tap Update now to summarize unread Lark messages and approvals.",
            request: "Summarize my unread Lark messages and pending approvals."
          })
        ]

      "figma" ->
        [
          app_widget_spec(%{
            seed_key: "app:figma",
            size: "regular",
            title: "Figma",
            icon: "figma",
            subtitle: "Design comments & @mentions",
            badge: "Connected",
            body: "Ready to sync — open ⋯ to refresh.",
            request: "Check my recent Figma design comments and @mentions."
          })
        ]

      "zoom" ->
        [
          app_widget_spec(%{
            seed_key: "app:zoom",
            size: "regular",
            title: "Zoom",
            icon: "zoom",
            subtitle: "Next Zoom meeting",
            badge: "Connected",
            body: "Ready to sync — open ⋯ to refresh.",
            request: "Check my next upcoming Zoom meeting and join link."
          })
        ]

      _other ->
        []
    end
  end

  defp app_widget_spec(attrs) do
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
            "label" => "Update now",
            "variant" => "secondary",
            "action" => %{"request" => attrs.request}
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
