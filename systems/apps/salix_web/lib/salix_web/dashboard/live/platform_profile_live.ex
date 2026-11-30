defmodule SalixWeb.Dashboard.PlatformProfileLive do
  @moduledoc """
  The operator page for platform Profiles: API-key Profiles under the reserved
  platform Tenant (`SalixAgent.AccountPool.platform_tenant/0`), which the
  platform pays for. They serve three things:

    * the Platform model tiers (`SalixAgent.PlatformModels`) that pin one of
      them by id;
    * the platform route table's models, each on the first enabled Profile
      that serves it (`SalixAgent.AccountPool.platform_key/1`);
    * each Tenant's platform Router (`SalixAgent.PlatformRouter`), which tries
      every enabled Profile that serves its model in turn, failing over to
      the next before any output.

  Enabled Profiles serve in priority order, higher first, and by id at equal
  priority. The page shows that order per Profile and per model, from one
  bounded read (`SalixAgent.AccountPool.platform_snapshot/1`), and lets an
  operator add, rename, reprioritize, rekey, enable, disable and delete a
  Profile and turn its models on and off. A model a member chose runs on the
  member's own Profiles, never here.
  """
  use SalixWeb.Dashboard, :live_view

  alias SalixAgent.{AccountPool, PlatformModels}

  @protocols [
    {"OpenAI Responses", "responses"},
    {"OpenAI Chat Completions", "chat_completions"},
    {"Anthropic Messages", "anthropic"}
  ]

  @protocol_names %{
    "responses" => "Responses",
    "chat_completions" => "Chat Completions",
    "anthropic" => "Anthropic Messages"
  }

  @tier_names %{
    "router" => "Router tier",
    "worker" => "Worker tier",
    "summary" => "Summary tier",
    "transcription" => "Transcription tier"
  }

  # Rows of the serving order shown before "Show all".
  @order_rows 50
  # The most models one Profile may turn off (`AccountPool` refuses more).
  @disabled_limit 500
  @priority_range -1000..1000
  @preview 3

  @impl true
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        active_nav: :platform_profiles,
        page_title: "Platform Profiles",
        breadcrumbs: [{"Platform Profiles", nil}],
        profiles: [],
        models: [],
        rows_by_id: %{},
        route_table: %{"configured" => false, "enabled" => false, "models" => []},
        truncated: false,
        settings_error: false,
        page_error: nil,
        form: blank_form(),
        form_error: nil,
        order_query: "",
        order_filter: nil,
        order_all: false,
        dialog: nil,
        models_query: "",
        models_filter: "all",
        edit_error: nil
      )

    {:ok, if(connected?(socket), do: load(socket), else: socket)}
  end

  defp blank_form, do: %{"source" => "openrouter", "priority" => "0"}

  defp load(socket) do
    {settings, settings_error} =
      case PlatformModels.get() do
        {:ok, settings} -> {settings, false}
        {:error, _} -> {%{}, true}
      end

    case AccountPool.platform_snapshot(settings) do
      {:ok, snapshot} ->
        assign(socket,
          profiles: snapshot["profiles"],
          models: snapshot["models"],
          rows_by_id: Map.new(snapshot["models"], &{&1["id"], &1}),
          route_table: snapshot["route_table"],
          truncated: snapshot["truncated"],
          settings_error: settings_error,
          page_error: nil
        )
        |> close_missing_dialog()

      {:error, :not_configured} ->
        assign(socket,
          profiles: [],
          models: [],
          rows_by_id: %{},
          dialog: nil,
          page_error: "Profile storage is not configured on this node."
        )

      {:error, _} ->
        assign(socket,
          profiles: [],
          models: [],
          rows_by_id: %{},
          dialog: nil,
          page_error: "Platform Profiles are unavailable. Check database access, then retry."
        )
    end
  end

  # A dialog of a Profile someone else deleted closes.
  defp close_missing_dialog(%{assigns: %{dialog: {_kind, id}}} = socket) do
    if find(socket, id), do: socket, else: assign(socket, dialog: nil)
  end

  defp close_missing_dialog(socket), do: socket

  defp find(socket, id), do: Enum.find(socket.assigns.profiles, &(&1["id"] == id))

  # ── Events ────────────────────────────────────────────────────────────

  @impl true
  def handle_event("change", %{"profile" => form}, socket),
    do: {:noreply, assign(socket, form: form, form_error: nil)}

  def handle_event("create", %{"profile" => form}, socket) do
    with {:ok, attrs} <- create_attrs(form),
         {:ok, _profile} <- AccountPool.create(AccountPool.platform_tenant(), attrs) do
      {:noreply,
       socket
       |> put_flash(:info, "Platform Profile added.")
       |> assign(form: blank_form(), form_error: nil)
       |> load()}
    else
      {:error, :invalid_priority} ->
        {:noreply, assign(socket, form: form, form_error: priority_error())}

      {:error, _} ->
        {:noreply,
         assign(socket,
           form: form,
           form_error:
             "Could not add this Profile. Check the key, and for a source without its own endpoint, the endpoint URL and protocol."
         )}
    end
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    with_profile(socket, id, fn profile ->
      disabling? = not profile["disabled"]
      write(socket, profile, %{"disabled" => disabling?}, disabled_notice(profile, disabling?))
    end)
  end

  def handle_event("bump", %{"id" => id, "by" => by}, socket) do
    with_profile(socket, id, fn profile ->
      step = if by == "-1", do: -1, else: 1
      priority = clamp(profile["priority"] + step)

      if priority == profile["priority"],
        do: {:noreply, put_flash(socket, :error, priority_error())},
        else: write(socket, profile, %{"priority" => priority}, nil)
    end)
  end

  def handle_event("delete", %{"id" => id}, socket) do
    with %{} = profile <- find(socket, id),
         :ok <- delete(id, profile["version"]) do
      {:noreply,
       socket |> put_flash(:info, "Platform Profile deleted.") |> assign(dialog: nil) |> load()}
    else
      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not delete this Profile. Reload and retry.")
         |> load()}
    end
  end

  def handle_event("open-edit", %{"id" => id}, socket),
    do: {:noreply, assign(socket, dialog: {:edit, id}, edit_error: nil)}

  def handle_event("open-models", %{"id" => id}, socket),
    do: {:noreply, assign(socket, dialog: {:models, id}, models_query: "", models_filter: "all")}

  def handle_event("close", _, socket), do: {:noreply, assign(socket, dialog: nil)}

  def handle_event("save-edit", %{"edit" => form}, %{assigns: %{dialog: {:edit, id}}} = socket) do
    with_profile(socket, id, fn profile ->
      case edit_attrs(profile, form) do
        {:ok, attrs} when attrs == %{} ->
          {:noreply, assign(socket, dialog: nil)}

        {:ok, attrs} ->
          save_edit(socket, profile, attrs)

        {:error, message} ->
          {:noreply, assign(socket, edit_error: message)}
      end
    end)
  end

  def handle_event("models-filter", params, socket) do
    filter = params["filter"]
    filter = if filter in ~w(all enabled disabled shared), do: filter, else: "all"

    {:noreply,
     assign(socket, models_query: String.trim(params["q"] || ""), models_filter: filter)}
  end

  def handle_event("set-model", %{"id" => id, "model" => model, "on" => on}, socket) do
    with_profile(socket, id, fn profile ->
      set_models(socket, profile, [model], on == "true")
    end)
  end

  def handle_event("set-models", %{"id" => id, "on" => on} = params, socket) do
    with_profile(socket, id, fn profile ->
      # What the dialog shows: a family's All on / All off changes only its
      # shown models, as Enable shown / Disable shown do.
      shown =
        shown_models(
          profile,
          socket.assigns.models_query,
          socket.assigns.models_filter,
          socket.assigns.rows_by_id
        )

      ids =
        case params do
          %{"family" => family} -> for m <- shown, family_name(m) == family, do: m["id"]
          _shown -> Enum.map(shown, & &1["id"])
        end

      set_models(socket, profile, ids, on == "true")
    end)
  end

  def handle_event("clear-stale", %{"id" => id}, socket) do
    with_profile(socket, id, fn profile ->
      offered = MapSet.new(profile["offered_models"], & &1["id"])
      kept = Enum.filter(profile["disabled_models"], &MapSet.member?(offered, &1))

      write(
        socket,
        profile,
        %{"disabled_models" => kept},
        "Removed models the source no longer offers."
      )
    end)
  end

  def handle_event("order-query", %{"q" => query}, socket),
    do: {:noreply, assign(socket, order_query: String.trim(query))}

  def handle_event("order-filter", %{"filter" => filter}, socket)
      when filter in ~w(all multiple route disabled),
      do: {:noreply, assign(socket, order_filter: filter, order_all: false)}

  def handle_event("order-all", _, socket), do: {:noreply, assign(socket, order_all: true)}

  def handle_event("retry", _, socket), do: {:noreply, load(socket)}

  defp with_profile(socket, id, fun) do
    case find(socket, id) do
      %{} = profile ->
        fun.(profile)

      nil ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "This Profile no longer exists. The page shows the latest Profiles."
         )
         |> load()}
    end
  end

  # Turns `ids` on or off for a Profile, keeping its other turned-off models
  # (also those its source no longer offers).
  defp set_models(socket, profile, ids, on?) do
    current = profile["disabled_models"]
    next = if on?, do: current -- ids, else: Enum.uniq(current ++ ids)

    cond do
      next == current ->
        {:noreply, socket}

      length(next) > @disabled_limit ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "A Profile can turn off at most #{@disabled_limit} models. Turn off fewer, or disable the whole Profile."
         )}

      true ->
        write(socket, profile, %{"disabled_models" => next}, nil)
    end
  end

  # One write at the version the page shows; a write someone made meanwhile
  # is a conflict, and the page then shows the latest state.
  defp write(socket, profile, attrs, done) do
    case AccountPool.update(
           AccountPool.platform_tenant(),
           profile["id"],
           Map.put(attrs, "version", profile["version"])
         ) do
      {:ok, _} ->
        socket = load(socket)

        socket =
          case done do
            nil -> socket
            {kind, message} -> put_flash(socket, kind, message)
            message -> put_flash(socket, :info, message)
          end

        {:noreply, socket}

      {:error, :conflict} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "This Profile changed after the page loaded. The page now shows its latest state: check it and retry."
         )
         |> load()}

      {:error, :account_in_use} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           "A runtime uses this Profile now, so its key cannot change. Retry later."
         )
         |> load()}

      {:error, _} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not change this Profile. Reload and retry.")
         |> load()}
    end
  end

  # An edit's errors stay in its dialog; a conflict reloads the Profile there.
  defp save_edit(socket, profile, attrs) do
    case AccountPool.update(
           AccountPool.platform_tenant(),
           profile["id"],
           Map.put(attrs, "version", profile["version"])
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load()
         |> assign(dialog: nil, edit_error: nil)
         |> put_flash(:info, "Platform Profile saved.")}

      {:error, :conflict} ->
        {:noreply,
         socket
         |> load()
         |> assign(
           edit_error:
             "This Profile changed after you opened it. The form now shows its latest state: check it and save again."
         )}

      {:error, :account_in_use} ->
        {:noreply,
         assign(socket,
           edit_error:
             "A runtime uses this Profile now, so its key cannot change. Save without a new key, or retry later."
         )}

      {:error, :invalid_input} ->
        {:noreply,
         assign(socket,
           edit_error:
             "Not saved. The name must be at most 80 characters without control characters, and the key must be a valid key for this source."
         )}

      {:error, _} ->
        {:noreply,
         assign(socket, edit_error: "Not saved: Profile storage is unavailable. Retry.")}
    end
  end

  # Disabling a Profile a Platform model tier pins stops that tier.
  defp disabled_notice(%{"tier_pins" => [_ | _]} = profile, true),
    do:
      {:error,
       "#{profile["name"]} is disabled, so the #{pinned_tiers(profile)} has no model until you enable it or pin another Profile on the Platform model page."}

  defp disabled_notice(_profile, _disabling?), do: nil

  defp pinned_tiers(profile),
    do: Enum.map_join(profile["tier_pins"], " and the ", &tier_name(&1["tier"]))

  defp delete(id, version) do
    case AccountPool.delete(AccountPool.platform_tenant(), id, version) do
      {:ok, _} -> :ok
      :ok -> :ok
      error -> error
    end
  end

  # ── Forms ─────────────────────────────────────────────────────────────

  # Only the fields the chosen source takes: an endpoint and protocol where the
  # source has none, and a model list for a Custom endpoint.
  defp create_attrs(form) do
    source = form["source"]
    needs_endpoint = endpoint_required?(source)

    with {:ok, priority} <- parse_priority(form["priority"]) do
      {:ok,
       %{"credential_kind" => "provider_api_key", "source" => source}
       |> put_text("name", form["name"])
       |> put_text("api_key", form["api_key"])
       |> then(&if(needs_endpoint, do: put_text(&1, "base_url", form["base_url"]), else: &1))
       |> then(&if(needs_endpoint, do: put_text(&1, "protocol", form["protocol"]), else: &1))
       |> then(&if(priority in [nil, 0], do: &1, else: Map.put(&1, "priority", priority)))
       |> then(fn attrs ->
         if source == "custom",
           do: Map.put(attrs, "models", model_ids(form["models"])),
           else: attrs
       end)}
    end
  end

  # The fields an edit changed: a new name, a new priority, a new key (blank
  # keeps the key; the old one is never shown).
  defp edit_attrs(profile, form) do
    name = String.trim(form["name"] || "")
    key = String.trim(form["api_key"] || "")

    case parse_priority(form["priority"]) do
      _ when name == "" ->
        {:error, "Name cannot be blank."}

      {:ok, nil} ->
        {:error, priority_error()}

      {:ok, priority} ->
        {:ok,
         %{}
         |> then(&if(name != profile["name"], do: Map.put(&1, "name", name), else: &1))
         |> then(fn attrs ->
           if priority != profile["priority"],
             do: Map.put(attrs, "priority", priority),
             else: attrs
         end)
         |> then(&if(key != "", do: Map.put(&1, "api_key", key), else: &1))}

      {:error, :invalid_priority} ->
        {:error, priority_error()}
    end
  end

  defp parse_priority(value) do
    case String.trim(to_string(value || "")) do
      "" ->
        {:ok, nil}

      text ->
        case Integer.parse(text) do
          {priority, ""} when priority in @priority_range -> {:ok, priority}
          _ -> {:error, :invalid_priority}
        end
    end
  end

  defp priority_error,
    do:
      "Priority is a whole number from #{@priority_range.first} to #{@priority_range.last}; higher serves first."

  defp clamp(priority), do: priority |> max(@priority_range.first) |> min(@priority_range.last)

  defp put_text(attrs, key, value) do
    case String.trim(value || "") do
      "" -> attrs
      text -> Map.put(attrs, key, text)
    end
  end

  defp model_ids(text),
    do: (text || "") |> String.split(~r/[\s,]+/, trim: true) |> Enum.uniq()

  defp sources do
    SalixAgent.Models.sources()
    |> Enum.filter(fn {_id, source} -> source["kind"] == "api_key" end)
    |> Enum.map(fn {id, source} -> {source["name"], id} end)
    |> Enum.sort()
  end

  defp endpoint_required?(source) do
    case SalixAgent.Models.source(source) do
      {:ok, %{"endpoint_required" => true}} -> true
      _ -> false
    end
  end

  # ── Views of the snapshot ─────────────────────────────────────────────

  defp tier_name(tier), do: Map.get(@tier_names, tier, tier)
  defp protocol_name(protocol), do: Map.get(@protocol_names, protocol, protocol)

  defp family_name(model), do: model["family"] || "Other"

  defp served(profile), do: length(profile["served_models"])
  defp offered(profile), do: length(profile["offered_models"])
  defp off_count(profile), do: Enum.count(profile["offered_models"], & &1["disabled"])

  defp preview(profile) do
    profile["offered_models"]
    |> Enum.reject(& &1["disabled"])
    |> Enum.take(@preview)
    |> Enum.map(& &1["name"])
  end

  defp stale(profile) do
    offered = MapSet.new(profile["offered_models"], & &1["id"])
    Enum.reject(profile["disabled_models"], &MapSet.member?(offered, &1))
  end

  defp delete_confirm(%{"tier_pins" => []} = profile),
    do: "Delete platform Profile “#{profile["name"]}”?"

  defp delete_confirm(profile) do
    tiers =
      Enum.map_join(profile["tier_pins"], ", ", &"#{tier_name(&1["tier"])} (#{&1["model"]})")

    "Delete platform Profile “#{profile["name"]}”? It serves the #{tiers}. That tier stops working until it names another Profile on the Platform model page."
  end

  # Where a Profile stands for one model: first, a fallback, or off.
  defp standing(rows_by_id, profile, model) do
    row =
      Map.get(rows_by_id, model["id"], %{
        "serving" => [],
        "primary" => nil,
        "in_route_table" => false
      })

    index = Enum.find_index(row["serving"], &(&1["profile_id"] == profile["id"]))
    primary = row["primary"]

    # An unserved model is an alarm only where the route table sends Tasks.
    unserved = if row["in_route_table"], do: "red", else: "neutral"

    cond do
      profile["disabled"] and primary ->
        {"neutral", "Profile disabled · served by #{primary["profile_name"]}"}

      profile["disabled"] ->
        {unserved, "Profile disabled · unserved"}

      index == 0 ->
        {"green", "Primary #1"}

      is_integer(index) ->
        {"neutral", "Fallback ##{index + 1} (after #{primary["profile_name"]})"}

      primary ->
        {"amber", "Off · served by #{primary["profile_name"]}"}

      true ->
        {unserved, "Off · unserved"}
    end
  end

  defp shared?(rows_by_id, model) do
    case rows_by_id[model["id"]] do
      %{"serving" => serving, "off" => off} -> length(serving) + length(off) > 1
      _ -> false
    end
  end

  defp shown_models(profile, query, filter, rows_by_id) do
    query = String.downcase(query)

    Enum.filter(profile["offered_models"], fn model ->
      matches?(query, [
        model["id"],
        model["name"],
        model["request_model"],
        model["family"],
        model["vendor"]
      ]) and
        case filter do
          "enabled" -> not model["disabled"]
          "disabled" -> model["disabled"]
          "shared" -> shared?(rows_by_id, model)
          _ -> true
        end
    end)
  end

  defp matches?("", _values), do: true

  defp matches?(query, values),
    do: Enum.any?(values, &String.contains?(String.downcase(to_string(&1)), query))

  defp order_counts(models) do
    %{
      "all" => length(models),
      "multiple" => Enum.count(models, &multiple?/1),
      "route" => Enum.count(models, & &1["in_route_table"]),
      "disabled" => Enum.count(models, &(&1["off"] != []))
    }
  end

  defp multiple?(row), do: length(row["serving"]) + length(row["off"]) > 1

  # With overlapping Profiles, the page opens on them: that is where the
  # order decides something.
  # A search before any filter was chosen searches every model.
  defp order_filter(nil, query, _counts) when query != "", do: "all"

  defp order_filter(nil, _query, counts),
    do: if(counts["multiple"] > 0, do: "multiple", else: "all")

  defp order_filter(filter, _query, _counts), do: filter

  defp order_rows(models, filter, query) do
    query = String.downcase(query)

    Enum.filter(models, fn row ->
      case filter do
        "multiple" -> multiple?(row)
        "route" -> row["in_route_table"]
        "disabled" -> row["off"] != []
        _ -> true
      end and
        matches?(
          query,
          [row["id"], row["name"], row["vendor"]] ++
            Enum.map(row["serving"] ++ row["off"], & &1["profile_name"])
        )
    end)
  end

  # Models by family, the families in the order their first model comes.
  defp grouped(models) do
    groups = Enum.group_by(models, &family_name/1)

    models
    |> Enum.map(&family_name/1)
    |> Enum.uniq()
    |> Enum.map(&Map.fetch!(groups, &1))
  end

  # ── Render ────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    counts = order_counts(assigns.models)
    filter = order_filter(assigns.order_filter, assigns.order_query, counts)
    rows = order_rows(assigns.models, filter, assigns.order_query)

    assigns =
      assign(assigns,
        sources: sources(),
        protocols: @protocols,
        counts: counts,
        filter: filter,
        rows: rows,
        shown_rows: if(assigns.order_all, do: rows, else: Enum.take(rows, @order_rows)),
        all_matches:
          if(filter == "all",
            do: length(rows),
            else: length(order_rows(assigns.models, "all", assigns.order_query))
          ),
        unserved_routes: Enum.filter(assigns.models, &(&1["in_route_table"] and &1["unserved"])),
        dialog_profile:
          case assigns.dialog do
            {_kind, id} -> Enum.find(assigns.profiles, &(&1["id"] == id))
            nil -> nil
          end
      )

    ~H"""
    <div class="mx-auto max-w-6xl space-y-8">
      <div>
        <h1 class="text-2xl font-semibold tracking-tight">Platform Profiles</h1>
        <p class="mt-2 text-sm text-neutral-500">API keys the platform pays for. They serve three things: the <.link navigate="/dash/platform-model" class="text-brand-600 hover:underline">Platform model</.link> tiers that pin a Profile; the platform route table, whose models each run on the first enabled Profile that serves them; and each Workspace's platform Router, which tries every enabled Profile that serves its model in turn and fails over to the next. Members never see these Profiles; a model a member chose runs on the Workspace's own Profiles.</p>
        <p class="mt-1 text-sm text-neutral-500">Enabled Profiles serve in priority order: higher first, and by id at equal priority. Turn a model off on one Profile to hand it to the next.</p>
      </div>
      <div :if={@page_error} role="alert" class="rounded-lg border border-amber-200 bg-amber-50 p-4 text-sm"><p>{@page_error}</p><.button type="button" phx-click="retry">Retry</.button></div>
      <p :if={@truncated} role="alert" class="rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800">More than 50 platform API-key Profiles exist. This page shows the first 50 in serving order, and the platform serves from at most the first 50 enabled ones.</p>
      <p :if={@settings_error} role="alert" class="rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800">The Platform model settings are unavailable, so tier pins and the route table do not show. Retry later.</p>

      <.table id="platform-profiles" rows={@profiles} row_id={&("platform-profile-row-" <> &1["id"])}>
        <:col :let={p} label="Priority">
          <div class="flex items-center gap-1">
            <button type="button" phx-click="bump" phx-value-id={p["id"]} phx-value-by="-1" disabled={p["priority"] <= -1000} aria-label={"Lower priority of " <> p["name"]} title="Lower priority" class="rounded px-1 text-neutral-500 hover:bg-neutral-100 disabled:opacity-30 disabled:pointer-events-none">−</button>
            <span class="w-10 text-center font-mono tabular-nums" data-priority={p["id"]}>{p["priority"]}</span>
            <button type="button" phx-click="bump" phx-value-id={p["id"]} phx-value-by="1" disabled={p["priority"] >= 1000} aria-label={"Raise priority of " <> p["name"]} title="Raise priority" class="rounded px-1 text-neutral-500 hover:bg-neutral-100 disabled:opacity-30 disabled:pointer-events-none">+</button>
          </div>
        </:col>
        <:col :let={p} label="Profile">
          <p class={["font-medium", p["disabled"] && "text-neutral-400"]}>{p["name"]}</p>
          <p class="mt-1 text-xs text-neutral-500">{p["source_name"]} · <span class="whitespace-nowrap">key {p["key_hint"] || "none"}</span></p>
          <div :if={p["tier_pins"] != []} class="mt-1 flex flex-wrap gap-1">
            <.badge :for={pin <- p["tier_pins"]} color={if p["disabled"], do: "red", else: "brand"}>{tier_name(pin["tier"])}{if p["disabled"], do: " · unavailable"}</.badge>
          </div>
        </:col>
        <:col :let={p} label="Endpoint">
          <span class="block max-w-xs truncate text-xs" title={get_in(p, ["connection", "endpoint"])}>{get_in(p, ["connection", "endpoint"])}</span>
          <p class="mt-1 text-xs text-neutral-500">{Enum.map_join(p["protocols"], " · ", &protocol_name/1)}</p>
        </:col>
        <:col :let={p} label="Serves">
          <div id={"platform-profile-serves-" <> p["id"]}>
            <%= if offered(p) == 0 do %>
              <p class="text-sm">Tier pins only</p>
              <p class="mt-1 text-xs text-neutral-500">Its source serves no catalog model; only a tier that pins it uses it.</p>
            <% else %>
              <p class="text-sm"><span class="font-medium tabular-nums">{served(p)} / {offered(p)}</span> models <.badge :if={off_count(p) > 0} color="amber">{off_count(p)} off</.badge></p>
              <p class="mt-1 truncate text-xs text-neutral-500 max-w-[16rem]">{Enum.join(preview(p), ", ")}<span :if={served(p) > length(preview(p))}>, …</span></p>
            <% end %>
            <.button :if={offered(p) > 0 || p["disabled_models"] != []} size="sm" class="mt-1" phx-click="open-models" phx-value-id={p["id"]}>Models</.button>
          </div>
        </:col>
        <:col :let={p} label="Enabled"><.toggle id={"platform-profile-" <> p["id"]} name="enabled" checked={!p["disabled"]} phx-click="toggle" phx-value-id={p["id"]} /></:col>
        <:action :let={p}>
          <button type="button" phx-click="open-edit" phx-value-id={p["id"]} class="text-sm text-neutral-700">Edit</button>
          <button type="button" phx-click="delete" phx-value-id={p["id"]} data-confirm={delete_confirm(p)} class="text-sm text-red-700">Delete</button>
        </:action>
      </.table>
      <p :if={!@page_error && @profiles == []} class="rounded-lg border border-dashed border-neutral-200 p-6 text-sm text-neutral-500">No platform Profiles.</p>

      <section :if={@models != []} id="model-serving-order" class="space-y-3">
        <div>
          <h2 class="text-lg font-semibold">Model serving order</h2>
          <p class="mt-1 text-sm text-neutral-500">Per model, the Profile that serves it first and the ones a platform Router fails over to, in order. The route table runs a model on its first Profile only.</p>
        </div>
        <div :if={@unserved_routes != [] && @route_table["enabled"]} id="unserved-routes" role="alert" class="rounded-lg border border-red-200 bg-red-50 p-3 text-sm text-red-800">
          {length(@unserved_routes)} route table {if length(@unserved_routes) == 1, do: "model has", else: "models have"} no enabled Profile: {Enum.map_join(@unserved_routes, ", ", & &1["name"])}. Tasks routed to {if length(@unserved_routes) == 1, do: "it", else: "them"} fail.
        </div>
        <div :if={@unserved_routes != [] && !@route_table["enabled"]} id="unserved-routes" class="rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800">
          The platform route table is off. It names {length(@unserved_routes)} {if length(@unserved_routes) == 1, do: "model", else: "models"} no enabled Profile serves: {Enum.map_join(@unserved_routes, ", ", & &1["name"])}. Serve {if length(@unserved_routes) == 1, do: "it", else: "them"} before you turn the table on.
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <form id="model-order-search" phx-change="order-query" phx-submit="order-query" class="w-64">
            <.input id="model-order-q" name="q" value={@order_query} placeholder="Search models or Profiles" phx-debounce="200" autocomplete="off" />
          </form>
          <.button :for={{key, label} <- [{"all", "All"}, {"multiple", "Multiple profiles"}, {"route", "Route table"}, {"disabled", "Has disabled"}]} size="sm" variant={if @filter == key, do: "primary", else: "secondary"} phx-click="order-filter" phx-value-filter={key} id={"model-order-filter-" <> key}>{label} <span class="tabular-nums opacity-70">{@counts[key]}</span></.button>
        </div>
        <.table id="model-serving-order-rows" rows={@shown_rows} row_id={&("model-order-" <> &1["id"])}>
          <:col :let={m} label="Model">
            <p class="font-medium">{m["name"]}</p>
            <p class="mt-0.5 font-mono text-xs text-neutral-500">{m["id"]}</p>
            <.badge :if={m["in_route_table"]} color="brand" class="mt-1">Route table</.badge>
          </:col>
          <:col :let={m} label="Primary (1st)">
            <%= if m["primary"] do %>
              <.serving_entry entry={m["primary"]} model={m} />
            <% else %>
              <.badge color="red">Unserved</.badge>
            <% end %>
          </:col>
          <:col :let={m} label="Fallbacks">
            <ol class="space-y-1">
              <li :for={{entry, i} <- Enum.with_index(m["fallbacks"], 2)} class="flex items-start gap-1"><span class="text-xs text-neutral-400 tabular-nums">#{i}</span><.serving_entry entry={entry} model={m} /></li>
            </ol>
            <span :if={m["fallbacks"] == []} class="text-xs text-neutral-400">None</span>
          </:col>
          <:col :let={m} label="Off on">
            <ul class="space-y-1">
              <li :for={entry <- m["off"]} class="flex items-center gap-1 whitespace-nowrap text-xs">
                <%= if entry["state"] == "model_disabled" do %>
                  <.toggle id={"order-#{entry["profile_id"]}-#{m["id"]}"} name="on" checked={false} phx-click="set-model" phx-value-id={entry["profile_id"]} phx-value-model={m["id"]} phx-value-on="true" title={"Turn #{m["name"]} on for #{entry["profile_name"]}"} aria-label={"Turn #{m["name"]} on for #{entry["profile_name"]}"} />
                  <span>{entry["profile_name"]}</span><.badge color="amber">model off</.badge>
                <% else %>
                  <span>{entry["profile_name"]}</span><.badge>profile off</.badge>
                <% end %>
              </li>
            </ul>
          </:col>
        </.table>
        <p :if={@rows == []} id="model-order-empty" class="flex items-center gap-2 text-sm text-neutral-500">
          No model matches.
          <.button :if={@filter != "all" && @all_matches > 0} size="sm" phx-click="order-filter" phx-value-filter="all" id="model-order-show-all-matches">Show matches in all {@all_matches} models</.button>
        </p>
        <.button :if={!@order_all && length(@rows) > length(@shown_rows)} size="sm" phx-click="order-all">Show all {length(@rows)}</.button>
      </section>

      <section class="space-y-4 rounded-lg border border-neutral-200 p-4">
        <h2 class="text-lg font-semibold">Add a platform Profile</h2>
        <form id="platform-profile-form" phx-change="change" phx-submit="create" class="grid gap-4 sm:grid-cols-2">
          <.select id="platform-profile-source" name="profile[source]" label="Source" options={@sources} value={@form["source"]} />
          <.input id="platform-profile-name" name="profile[name]" label="Name" value={@form["name"]} placeholder="Defaults to the source's name" />
          <.input id="platform-profile-key" name="profile[api_key]" type="password" label="API key" value="" autocomplete="off" />
          <.input id="platform-profile-priority" name="profile[priority]" type="number" label="Priority" value={@form["priority"]} min="-1000" max="1000" step="1" hint="Higher serves first; equal priorities go by id." />
          <.input :if={endpoint_required?(@form["source"])} id="platform-profile-endpoint" name="profile[base_url]" label="Endpoint URL" value={@form["base_url"]} placeholder="https://" />
          <.select :if={endpoint_required?(@form["source"])} id="platform-profile-protocol" name="profile[protocol]" label="Protocol" options={@protocols} value={@form["protocol"]} />
          <.textarea :if={@form["source"] == "custom"} id="platform-profile-models" name="profile[models]" label="Model ids" value={@form["models"]} rows="4" hint="One per line. Members cannot choose these models: they serve the Platform model tiers, the platform route table and platform Routers." />
          <p :if={@form_error} role="alert" class="text-sm text-red-700 sm:col-span-2">{@form_error}</p>
          <div class="sm:col-span-2"><.button type="submit" variant="primary">Add Profile</.button></div>
        </form>
      </section>

      <.edit_dialog :if={@dialog_profile && match?({:edit, _}, @dialog)} profile={@dialog_profile} error={@edit_error} />
      <.models_dialog
        :if={@dialog_profile && match?({:models, _}, @dialog)}
        profile={@dialog_profile}
        query={@models_query}
        filter={@models_filter}
        rows_by_id={@rows_by_id}
      />
    </div>
    """
  end

  attr(:entry, :map, required: true)
  attr(:model, :map, required: true)

  defp serving_entry(assigns) do
    ~H"""
    <div class="flex items-start gap-1.5">
      <.toggle id={"order-#{@entry["profile_id"]}-#{@model["id"]}"} name="on" checked={true} phx-click="set-model" phx-value-id={@entry["profile_id"]} phx-value-model={@model["id"]} phx-value-on="false" title={"Turn #{@model["name"]} off on #{@entry["profile_name"]}"} aria-label={"Turn #{@model["name"]} off on #{@entry["profile_name"]}"} />
      <div class="min-w-0">
        <p class="text-sm">{@entry["profile_name"]}</p>
        <p class="text-xs text-neutral-500">{@entry["source_name"]} · <span class="font-mono">{@entry["request_model"]}</span><span :if={@entry["protocol"]}> · {protocol_name(@entry["protocol"])}</span></p>
      </div>
    </div>
    """
  end

  attr(:profile, :map, required: true)
  attr(:error, :string, default: nil)

  defp edit_dialog(assigns) do
    ~H"""
    <.modal id="platform-profile-edit" show on_cancel={JS.push("close")}>
      <:title>Edit {@profile["name"]}</:title>
      <form id="platform-profile-edit-form" phx-submit="save-edit" class="space-y-4">
        <.input id="platform-profile-edit-name" name="edit[name]" label="Name" value={@profile["name"]} />
        <.input id="platform-profile-edit-priority" name="edit[priority]" type="number" label="Priority" value={@profile["priority"]} min="-1000" max="1000" step="1" hint="Higher serves first; equal priorities go by id." />
        <.input id="platform-profile-edit-key" name="edit[api_key]" type="password" label="New API key" value="" autocomplete="off" hint={"Leave blank to keep the current key (" <> (@profile["key_hint"] || "none") <> ")."} />
        <p :if={@error} role="alert" class="text-sm text-red-700">{@error}</p>
        <div class="flex justify-end gap-2">
          <.button type="button" phx-click="close">Cancel</.button>
          <.button type="submit" variant="primary">Save</.button>
        </div>
      </form>
    </.modal>
    """
  end

  attr(:rows_by_id, :map, required: true)
  attr(:profile, :map, required: true)
  attr(:model, :map, required: true)

  defp standing(assigns) do
    {color, label} = standing(assigns.rows_by_id, assigns.profile, assigns.model)
    assigns = assign(assigns, color: color, label: label)

    ~H"""
    <.badge color={@color}>{@label}</.badge>
    """
  end

  attr(:profile, :map, required: true)
  attr(:query, :string, required: true)
  attr(:filter, :string, required: true)
  attr(:rows_by_id, :map, required: true)

  defp models_dialog(assigns) do
    shown = shown_models(assigns.profile, assigns.query, assigns.filter, assigns.rows_by_id)

    assigns =
      assign(assigns,
        shown: shown,
        groups: grouped(shown),
        stale: stale(assigns.profile),
        counts: %{
          "all" => offered(assigns.profile),
          "enabled" => offered(assigns.profile) - off_count(assigns.profile),
          "disabled" => off_count(assigns.profile),
          "shared" =>
            Enum.count(assigns.profile["offered_models"], &shared?(assigns.rows_by_id, &1))
        }
      )

    ~H"""
    <.modal id="platform-profile-models" show scrollable size="wide" on_cancel={JS.push("close")}>
      <:title>Models of {@profile["name"]}</:title>
      <div class="space-y-3">
        <p id="platform-profile-models-count" class="text-sm"><span class="font-medium tabular-nums">{@counts["enabled"]} / {@counts["all"]}</span> enabled · {@counts["disabled"]} off</p>
        <p :if={@profile["disabled"]} role="alert" class="rounded-md border border-amber-200 bg-amber-50 p-2 text-sm text-amber-800">This whole Profile is disabled: it serves none of these models until you enable it.</p>
        <div :if={@stale != []} role="alert" class="flex items-center justify-between gap-2 rounded-md border border-neutral-200 bg-neutral-50 p-2 text-sm">
          <span>{length(@stale)} turned-off {if length(@stale) == 1, do: "model is", else: "models are"} no longer offered by this source: <span class="font-mono text-xs">{Enum.join(@stale, ", ")}</span></span>
          <.button size="sm" phx-click="clear-stale" phx-value-id={@profile["id"]}>Remove</.button>
        </div>
        <form id="platform-profile-models-filter" phx-change="models-filter" phx-submit="models-filter" class="sticky top-0 z-10 flex flex-wrap items-end gap-2 bg-white pb-2">
          <.input id="platform-profile-models-q" name="q" value={@query} placeholder="Search name, id, family or vendor" phx-debounce="200" autocomplete="off" class="w-64" />
          <.select id="platform-profile-models-filter-select" name="filter" value={@filter} options={[{"All (#{@counts["all"]})", "all"}, {"Enabled (#{@counts["enabled"]})", "enabled"}, {"Disabled (#{@counts["disabled"]})", "disabled"}, {"Shared (#{@counts["shared"]})", "shared"}]} class="w-44" />
          <.button size="sm" phx-click="set-models" phx-value-id={@profile["id"]} phx-value-on="true" id="platform-profile-models-enable-shown" disabled={@shown == []}>Enable shown</.button>
          <.button size="sm" phx-click="set-models" phx-value-id={@profile["id"]} phx-value-on="false" id="platform-profile-models-disable-shown" disabled={@shown == []}>Disable shown</.button>
        </form>
        <p :if={@shown == []} class="text-sm text-neutral-500">No model matches.</p>
        <div :for={group <- @groups} class="rounded-md border border-neutral-200">
          <div class="flex items-center justify-between border-b border-neutral-100 bg-neutral-50 px-3 py-1.5">
            <span class="text-xs font-medium text-neutral-600">{family_name(hd(group))} <span class="tabular-nums text-neutral-400">{length(group)}</span></span>
            <span class="flex gap-2 text-xs">
              <button type="button" phx-click="set-models" phx-value-id={@profile["id"]} phx-value-family={family_name(hd(group))} phx-value-on="true" class="text-brand-600">All on</button>
              <button type="button" phx-click="set-models" phx-value-id={@profile["id"]} phx-value-family={family_name(hd(group))} phx-value-on="false" class="text-neutral-600">All off</button>
            </span>
          </div>
          <ul class="divide-y divide-neutral-100">
            <li :for={model <- group} id={"profile-model-" <> model["id"]} class="flex items-center gap-3 px-3 py-1.5">
              <.toggle id={"profile-model-toggle-" <> model["id"]} name="on" checked={!model["disabled"]} phx-click="set-model" phx-value-id={@profile["id"]} phx-value-model={model["id"]} phx-value-on={to_string(model["disabled"])} title={"Turn #{model["name"]} #{if model["disabled"], do: "on", else: "off"} for #{@profile["name"]}"} aria-label={"Turn #{model["name"]} #{if model["disabled"], do: "on", else: "off"} for #{@profile["name"]}"} />
              <div class="min-w-0 flex-1">
                <p class="text-sm">{model["name"]}</p>
                <p class="truncate font-mono text-xs text-neutral-500">{model["id"]}<span :if={model["request_model"] != model["id"]}> → {model["request_model"]}</span><span :if={model["protocol"]}> · {protocol_name(model["protocol"])}</span></p>
              </div>
              <.standing rows_by_id={@rows_by_id} profile={@profile} model={model} />
            </li>
          </ul>
        </div>
      </div>
    </.modal>
    """
  end
end
