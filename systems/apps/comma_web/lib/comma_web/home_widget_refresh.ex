defmodule CommaWeb.HomeWidgetRefresh do
  @moduledoc """
  Silent in-place refresh orchestrator for Home Widgets
  (`POST /v1/comma/workspaces/:workspace_id/home/widgets/:widget_id/refresh`).

  Routes each widget by its authoritative server-side metadata without ever
  inserting user or assistant messages into the workspace's main Router Chat:

  1. Bound Loop widget (`loop_id` non-empty after trim) -> zero-LLM immediate
     tick via `SalixAgent.Loops.deliver_external_event/3`.
  2. PR 20 Onboarding live seed widget (`seed_key` in
     `["default:weather", "default:next_holiday"]` and `view_rev == 1`) -> synchronous
     zero-LLM recompute via `Comma.HomeOnboarding.{Weather,Holidays}.build_widget_spec/2`
     + `HomeWidgets.update/4` (`preserve_view_rev?: true` so zero-LLM live projection
     stays active).
  3. Built-in widget (`builtin_type` non-empty after trim) -> synchronous
     in-place state refresh + monotonic revision broadcast.
  4. Custom widget without Loop (including `app:*` starter cards and user-edited
     onboarding cards) -> synchronous staging delivery via `SalixAgent.deliver/3`
     (`session_check: :staging`, `create: false`, `surface: "comma"`,
     `kind: "schedule"`, sealed `trusted_origin`), updating the widget in place via
     `ui.create(..., pin: %{widget_id, base_view_rev})` with zero main chat messages.

  Concurrent refresh requests for the same `{group_id, widget_id}` are
  coalesced via an ETS table owned exclusively by this GenServer (60s TTL,
  atomic `:ets.select_replace/2` expired-lock takeover, 60s periodic
  `:ets.select_delete/2` sweep, and cluster-wide PubSub clearing via
  `SalixStore.HomeEvents.subscribe/1`).
  """

  use GenServer

  alias Comma.HomeOnboarding
  alias SalixAgent.Principal
  alias SalixStore.{HomeEvents, HomeWidgets}

  @table :comma_home_widget_refresh_inflight
  @default_ttl_ms 60_000
  @sweep_interval_ms 60_000
  @onboarding_seed_keys ["default:weather", "default:next_holiday"]
  @clear_event_types [
    "widget.updated",
    "widget.state_updated",
    "widget.ui_refreshed",
    "widget.deleted"
  ]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    if SystemsRuntime.get_env(:comma_web, :home_widget_refresh_sweep, true) do
      schedule_sweep()
    end

    {:ok, %{subscribed_groups: MapSet.new()}}
  end

  @impl true
  def handle_cast({:ensure_subscribed, group_id}, %{subscribed_groups: groups} = state)
      when is_binary(group_id) and group_id != "" do
    if MapSet.member?(groups, group_id) do
      {:noreply, state}
    else
      _ = HomeEvents.subscribe(group_id)
      {:noreply, %{state | subscribed_groups: MapSet.put(groups, group_id)}}
    end
  end

  def handle_cast(_msg, state), do: {:noreply, state}

  @impl true
  def handle_info({:home_layout_changed, %{"type" => event_type} = payload}, state)
      when event_type in @clear_event_types do
    widget_id =
      case payload["widget_id"] do
        id when is_binary(id) and id != "" -> id
        _ -> get_in(payload, ["widget", "id"])
      end

    group_id =
      case payload["workspace_id"] do
        id when is_binary(id) and id != "" -> id
        _ -> get_in(payload, ["widget", "workspace_id"])
      end

    cond do
      is_binary(group_id) and group_id != "" and is_binary(widget_id) and widget_id != "" ->
        clear(group_id, widget_id)

      is_binary(widget_id) and widget_id != "" ->
        clear_by_widget_id(widget_id)

      true ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info(:sweep_expired, state) do
    sweep_expired(SystemsClock.system_time(:millisecond))

    if SystemsRuntime.get_env(:comma_web, :home_widget_refresh_sweep, true) do
      schedule_sweep()
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @doc "Clears in-flight refresh deduplication state for `{group_id, widget_id}`."
  @spec clear(String.t(), String.t()) :: :ok
  def clear(group_id, widget_id) when is_binary(group_id) and is_binary(widget_id) do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _tid -> :ets.delete(@table, {group_id, widget_id})
    end

    :ok
  end

  def clear(_group_id, _widget_id), do: :ok

  @doc "Returns true if `{group_id, widget_id}` currently has an unexpired in-flight refresh."
  @spec inflight?(String.t(), String.t(), integer() | nil) :: boolean()
  def inflight?(group_id, widget_id, now_ms \\ nil)

  def inflight?(group_id, widget_id, now_ms)
      when is_binary(group_id) and is_binary(widget_id) do
    now_ms = now_ms || SystemsClock.system_time(:millisecond)

    case :ets.whereis(@table) do
      :undefined ->
        false

      _tid ->
        case :ets.lookup(@table, {group_id, widget_id}) do
          [{{^group_id, ^widget_id}, expires_at}] when expires_at > now_ms -> true
          _ -> false
        end
    end
  end

  def inflight?(_group_id, _widget_id, _now_ms), do: false

  @doc "Deletes all expired entries from the in-flight ETS table."
  @spec sweep_expired(integer()) :: non_neg_integer()
  def sweep_expired(now_ms) when is_integer(now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        0

      _tid ->
        :ets.select_delete(@table, [{{:_, :"$1"}, [{:"=<", :"$1", now_ms}], [true]}])
    end
  end

  @doc """
  Triggers a silent in-place refresh for `widget_id` in `workspace`.

  Options:
  - `:user` — acting Comma user map (used to seal `trusted_origin`)
  - `:lazy_geo` — 0-arity geo resolver or resolved geo map for PR 20 onboarding cards
  - `:now_ms` — deterministic timestamp override for tests
  - `:ttl_ms` — dedupe TTL override (default 60s)
  - `:loop_trigger` — injectable loop trigger function for tests
  - `:deliver_fn` — injectable deliver function for tests (defaults to `&SalixAgent.deliver/3`)
  - `:no_wake` — passed through to `SalixAgent.deliver/3` (for staging contract tests)
  - `:weather_opts` — optional keyword options forwarded to `Weather.build_widget_spec/2`
  """
  @spec refresh(map(), String.t(), keyword()) ::
          {:ok, :refreshed | :queued | :in_progress, map()} | {:error, term()}
  def refresh(workspace, widget_id, opts \\ [])

  def refresh(%{"default_group_id" => group_id} = workspace, widget_id, opts)
      when is_binary(group_id) and group_id != "" and is_binary(widget_id) and widget_id != "" do
    now_ms = Keyword.get(opts, :now_ms, SystemsClock.system_time(:millisecond))
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)

    with {:ok, widget} <- HomeWidgets.get(group_id, widget_id),
         :ok <- ensure_refreshable(widget) do
      case claim_inflight(group_id, widget_id, now_ms, ttl_ms) do
        :deduped ->
          {:ok, :in_progress,
           %{
             "status" => "in_progress",
             "mode" => mode_name(classify_widget(widget)),
             "deduped" => true,
             "widget_id" => widget_id
           }}

        :claimed ->
          ensure_group_subscribed(group_id)
          dispatch_refresh(workspace, group_id, widget, now_ms, opts)
      end
    end
  end

  def refresh(_workspace, _widget_id, _opts), do: {:error, :not_found}

  @spec classify_widget(map()) ::
          {:loop, String.t()}
          | {:onboarding, String.t()}
          | {:builtin, String.t()}
          | :custom
  def classify_widget(widget) when is_map(widget) do
    loop_id = present_string(widget["loop_id"])
    seed_key = present_string(widget["seed_key"])
    builtin_type = present_string(widget["builtin_type"])

    cond do
      is_binary(loop_id) ->
        {:loop, loop_id}

      seed_key in @onboarding_seed_keys and HomeOnboarding.ephemeral_unmodified?(widget) ->
        {:onboarding, seed_key}

      is_binary(builtin_type) ->
        {:builtin, builtin_type}

      true ->
        :custom
    end
  end

  def classify_widget(_), do: :custom

  defp mode_name({:loop, _}), do: "loop"
  defp mode_name({:onboarding, _}), do: "onboarding"
  defp mode_name({:builtin, _}), do: "builtin"
  defp mode_name(:custom), do: "background"

  defp ensure_refreshable(%{"phase" => "working"}), do: {:error, :widget_still_creating}
  defp ensure_refreshable(%{}), do: :ok

  defp dispatch_refresh(workspace, group_id, widget, now_ms, opts) do
    case classify_widget(widget) do
      {:loop, loop_id} ->
        refresh_loop_widget(workspace, group_id, widget, loop_id, now_ms, opts)

      {:onboarding, seed_key} ->
        refresh_onboarding_widget(group_id, widget, seed_key, now_ms, opts)

      {:builtin, builtin_type} ->
        refresh_builtin_widget(group_id, widget, builtin_type, now_ms)

      :custom ->
        refresh_custom_widget(workspace, group_id, widget, now_ms, opts)
    end
  end

  # 1. Bound Loop widget -> zero-LLM immediate tick via external event
  defp refresh_loop_widget(workspace, group_id, widget, loop_id, now_ms, opts) do
    widget_id = widget["id"]
    trigger_fn = Keyword.get(opts, :loop_trigger, &SalixAgent.Loops.deliver_external_event/3)

    event = %{
      "event_id" => "widget_refresh:#{widget_id}:#{now_ms}",
      "topic" => "home_widget.refresh",
      "payload" => %{
        "source" => "home_widget_refresh",
        "widget_id" => widget_id,
        "requested_at_ms" => now_ms
      }
    }

    case trigger_fn.(group_id, loop_id, event) do
      :ok ->
        {:ok, :queued,
         %{
           "status" => "queued",
           "mode" => "loop",
           "deduped" => false,
           "widget_id" => widget_id,
           "loop_id" => loop_id
         }}

      {:ok, _} ->
        {:ok, :queued,
         %{
           "status" => "queued",
           "mode" => "loop",
           "deduped" => false,
           "widget_id" => widget_id,
           "loop_id" => loop_id
         }}

      # Pending Loop has not been built/activated yet (or initial Worker setup failed):
      # fall back to background custom refresh instead of returning 409 Conflict.
      {:error, {:not_active, "pending"}} ->
        refresh_custom_widget(workspace, group_id, widget, now_ms, opts)

      {:error, {:not_active, _}} ->
        clear(group_id, widget_id)
        {:error, :conflict}

      {:error, :mailbox_full} ->
        clear(group_id, widget_id)
        {:error, :unavailable}

      {:error, reason} ->
        clear(group_id, widget_id)
        {:error, reason}
    end
  end

  # 2. PR 20 Onboarding live widgets (default:weather / default:next_holiday) -> 0-LLM sync update
  defp refresh_onboarding_widget(group_id, widget, _seed_key, now_ms, opts) do
    widget_id = widget["id"]
    # Preserve revision notifications without persisting one viewer's language or
    # changing view_rev. A concurrent edit invalidates this refresh.
    patch = %{
      "expected_revision" => widget["revision"],
      "state_json" => Map.put(widget["state_json"] || %{}, "_refreshed_at", now_ms)
    }

    case HomeWidgets.update(group_id, widget_id, patch) do
      {:ok, updated} ->
        clear(group_id, widget_id)

        {:ok, :refreshed,
         %{
           "status" => "refreshed",
           "mode" => "onboarding",
           "deduped" => false,
           "widget_id" => widget_id,
           "widget" =>
             HomeOnboarding.project_widget(
               updated,
               opts[:lazy_geo],
               (opts[:weather_opts] || [])
               |> Keyword.put(:now, DateTime.from_unix!(now_ms, :millisecond))
               |> maybe_put_opt(:locale, opts[:locale])
               |> maybe_put_opt(:user, opts[:user])
             )
         }}

      {:error, {:conflict, _latest}} ->
        clear(group_id, widget_id)
        {:error, :conflict}

      {:error, reason} ->
        clear(group_id, widget_id)
        {:error, reason}
    end
  end

  # 3. Built-in widget -> synchronous in-place state update + SSE broadcast
  defp refresh_builtin_widget(group_id, widget, builtin_type, now_ms) do
    widget_id = widget["id"]

    next_state =
      case widget["state_json"] do
        %{} = state -> state
        _ -> %{}
      end
      |> Map.put("_refreshed_at", now_ms)
      |> Map.put("_builtin_type", builtin_type)

    case HomeWidgets.update(group_id, widget_id, %{"state_json" => next_state}) do
      {:ok, updated} ->
        clear(group_id, widget_id)

        {:ok, :refreshed,
         %{
           "status" => "refreshed",
           "mode" => "builtin",
           "deduped" => false,
           "widget_id" => widget_id,
           "widget" => updated
         }}

      {:error, reason} ->
        clear(group_id, widget_id)
        {:error, reason}
    end
  end

  # 4. Custom widget without Loop -> synchronous staging delivery via SalixAgent.deliver/3
  #    matching SalixCluster.Schedules.deliver_schedule_payload/2 & Loops.Capabilities.
  #    Never creates or appends a user/assistant message in the main Router Chat.
  defp refresh_custom_widget(workspace, group_id, widget, now_ms, opts) do
    widget_id = widget["id"]
    router_agent_id = workspace["router_agent_id"]

    if not is_binary(router_agent_id) or String.trim(router_agent_id) == "" do
      clear(group_id, widget_id)
      {:error, :router_agent_unavailable}
    else
      deliver_fn = Keyword.get(opts, :deliver_fn, &SalixAgent.deliver/3)
      locale = opts[:locale] || Comma.Locale.resolve(opts[:user], nil)
      intelligent_ui? = SalixStore.IntelligentUI.enabled?(opts)
      prompt = build_silent_refresh_prompt(widget, locale, intelligent_ui?)

      inbox_payload =
        %{
          content: prompt,
          kind: "schedule",
          role: "user",
          source_sent_at_ms: now_ms
        }
        |> maybe_put_trusted_origin(widget_id, opts)

      delivery_opts =
        [
          source_message_id: "widget_refresh:#{widget_id}:#{now_ms}",
          session_check: :staging,
          create: false,
          surface: "comma"
        ]
        |> maybe_put_opt(:no_wake, Keyword.get(opts, :no_wake))

      case deliver_fn.(router_agent_id, inbox_payload, delivery_opts) do
        {:ok, _status} ->
          {:ok, :queued,
           %{
             "status" => "queued",
             "mode" => "background",
             "deduped" => false,
             "widget_id" => widget_id
           }}

        {:error, reason} ->
          clear(group_id, widget_id)
          {:error, normalize_custom_delivery_error(reason)}
      end
    end
  end

  defp normalize_custom_delivery_error(reason) when reason in [:timeout, :not_owner],
    do: :unavailable

  defp normalize_custom_delivery_error({:unavailable, _}), do: :unavailable

  defp normalize_custom_delivery_error(reason) when reason in [:not_found, :agent_archived],
    do: :router_agent_unavailable

  defp normalize_custom_delivery_error(reason), do: reason

  defp build_silent_refresh_prompt(widget, locale, intelligent_ui?) do
    language = if Comma.Locale.zh?(locale), do: "简体中文", else: "English"
    widget_id = widget["id"]
    title = present_string(widget["title"]) || "Widget"
    base_view_rev = widget["view_rev"] || 1

    intent_line =
      case HomeOnboarding.seed_refresh_spec(widget["seed_key"]) do
        {:ok, spec} -> "\nData goal: #{spec.request}"
        :error -> ""
      end

    ui_call =
      if intelligent_ui? do
        "ui.create(code, data?, summary, pin: %{widget_id: \"#{widget_id}\", base_view_rev: #{base_view_rev}})"
      else
        "ui.create(view, state?, summary, pin: %{widget_id: \"#{widget_id}\", base_view_rev: #{base_view_rev}})"
      end

    """
    Attached text from home_widget:
    > target_widget_id: #{widget_id}
    > widget_action: refresh

    [Silent Home Widget Refresh]
    Refresh Home widget "#{title}" (widget_id: #{widget_id}, base_view_rev: #{base_view_rev}) in place with up-to-date live data.#{intent_line}
    Write all user-visible widget text in #{language}.
    Fetch fresh data and atomically replace this widget in place in one call via `#{ui_call}` (or `home.widget.update` with `widget_id: "#{widget_id}"` and `base_view_rev: #{base_view_rev}`).
    If fetching fails or the integration is unavailable/unauthorized, leave the existing widget unchanged.
    Do NOT post any user-facing chat reply or status message to the main conversation.
    """
    |> String.trim()
  end

  defp maybe_put_trusted_origin(payload, widget_id, opts) do
    base_origin =
      case resolve_creator_principal(opts) do
        nil ->
          %{"provider" => "schedule"}

        creator ->
          Principal.schedule_origin("widget_refresh:" <> widget_id, creator) ||
            %{"provider" => "schedule"}
      end

    origin =
      Map.merge(base_origin, %{
        "home_widget_refresh" => true,
        "target_widget_id" => widget_id
      })

    Map.put(payload, :trusted_origin, origin)
  end

  defp resolve_creator_principal(opts) do
    case Keyword.get(opts, :user) do
      %{"id" => user_id} when is_binary(user_id) and user_id != "" ->
        case Principal.encode({:comma_user, user_id}) do
          {:ok, encoded} -> encoded
          _ -> nil
        end

      %{id: user_id} when is_binary(user_id) and user_id != "" ->
        case Principal.encode({:comma_user, user_id}) do
          {:ok, encoded} -> encoded
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, val), do: Keyword.put(opts, key, val)

  # Atomic ETS claim:
  # 1. Fail-open if table is not started (never create ETS from business process).
  # 2. Try insert_new for fast path.
  # 3. If key exists, atomically take over ONLY if existing expires_at <= now_ms
  #    via :ets.select_replace/2 CAS.
  defp claim_inflight(group_id, widget_id, now_ms, ttl_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :claimed

      _tid ->
        key = {group_id, widget_id}
        expires_at = now_ms + ttl_ms

        if :ets.insert_new(@table, {key, expires_at}) do
          :claimed
        else
          replaced =
            :ets.select_replace(@table, [
              {{key, :"$1"}, [{:"=<", :"$1", now_ms}], [{{{:const, key}, expires_at}}]}
            ])

          if replaced > 0, do: :claimed, else: :deduped
        end
    end
  end

  defp ensure_group_subscribed(group_id) do
    if SystemsRuntime.Proc.whereis(__MODULE__) do
      GenServer.cast(__MODULE__, {:ensure_subscribed, group_id})
    end

    :ok
  end

  defp clear_by_widget_id(widget_id) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _tid ->
        :ets.select_delete(@table, [{{{:_, widget_id}, :_}, [], [true]}])
        :ok
    end
  end

  defp schedule_sweep do
    SystemsClock.send_after(SystemsRuntime.Proc.self(), :sweep_expired, @sweep_interval_ms)
  end

  defp present_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_string(_), do: nil
end
