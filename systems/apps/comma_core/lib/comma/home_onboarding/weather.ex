defmodule Comma.HomeOnboarding.Weather do
  @moduledoc """
  IP-based compact weather widget (`default:weather`, `1×1`) backed by a quantized
  lat/lon + hour ETS cache, singleflight request coalescing, 120s negative caching,
  and <=1.2s total wall-clock timeout against Open-Meteo (zero API key, fail-open).

  Pure meteorological data is cached independently of `city` (eliminating cache
  poisoning across same-named cities or spoofed headers). Zero LLM cost.
  """

  require Logger

  @table :comma_home_weather_cache
  @max_cache_entries 2_000
  @default_timeout_ms 1_200
  @positive_ttl_ms 3_600_000
  @negative_ttl_ms 120_000
  @open_meteo_url "https://api.open-meteo.com/v1/forecast"

  defmodule Cache do
    @moduledoc false
    use GenServer

    def start_link(_opts) do
      GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
    end

    @doc false
    def fetch_singleflight(key, fetch_fun, timeout_ms, now_ms) do
      if Process.whereis(__MODULE__) do
        try do
          GenServer.call(__MODULE__, {:fetch, key, fetch_fun, timeout_ms, now_ms}, :infinity)
        catch
          :exit, _ -> {:error, :timeout}
        end
      else
        fetch_fun.()
      end
    end

    @impl true
    def init(:ok) do
      table =
        case :ets.whereis(:comma_home_weather_cache) do
          :undefined ->
            :ets.new(:comma_home_weather_cache, [
              :named_table,
              :public,
              :set,
              {:read_concurrency, true}
            ])

          existing ->
            existing
        end

      {:ok, %{table: table, in_flight: %{}, refs: %{}}}
    end

    @impl true
    def handle_call({:fetch, key, fetch_fun, timeout_ms, now_ms}, from, state) do
      case Comma.HomeOnboarding.Weather.lookup_ets(key, now_ms) do
        {:ok, data} ->
          {:reply, {:ok, data}, state}

        :negative_hit ->
          {:reply, {:error, :negative_cached}, state}

        :miss ->
          case Map.fetch(state.in_flight, key) do
            {:ok, waiters} ->
              {:noreply, %{state | in_flight: Map.put(state.in_flight, key, [from | waiters])}}

            :error ->
              task =
                Task.Supervisor.async_nolink(Comma.TaskSupervisor, fn ->
                  run_bounded_fetch(fetch_fun, timeout_ms)
                end)

              next_state = %{
                state
                | in_flight: Map.put(state.in_flight, key, [from]),
                  refs: Map.put(state.refs, task.ref, {key, now_ms})
              }

              {:noreply, next_state}
          end
      end
    end

    @impl true
    def handle_info({ref, result}, state) when is_reference(ref) do
      Process.demonitor(ref, [:flush])
      {:noreply, settle_in_flight(state, ref, result)}
    end

    @impl true
    def handle_info({:DOWN, ref, :process, _pid, _reason}, state) when is_reference(ref) do
      {:noreply, settle_in_flight(state, ref, {:error, :crashed})}
    end

    def handle_info(_msg, state), do: {:noreply, state}

    defp settle_in_flight(state, ref, result) do
      case Map.pop(state.refs, ref) do
        {nil, _refs} ->
          state

        {{key, now_ms}, refs} ->
          case result do
            {:ok, data} ->
              Comma.HomeOnboarding.Weather.put_ets(key, {:ok, data}, now_ms)

            {:error, _reason} ->
              Comma.HomeOnboarding.Weather.put_ets(key, :negative, now_ms)
          end

          {waiters, in_flight} = Map.pop(state.in_flight, key, [])
          Enum.each(waiters, &GenServer.reply(&1, result))
          %{state | in_flight: in_flight, refs: refs}
      end
    end

    # Runs inside an ephemeral TaskSupervisor child so the registered `Weather.Cache`
    # application service never arms a timer on `SystemsClock` (respecting
    # `SystemsClock.NodeTimers.check!/0`), while still enforcing the `<= 1.2s` hard
    # timeout deterministically and cancelling its timer in `after`.
    defp run_bounded_fetch(fetch_fun, timeout_ms) do
      parent = SystemsRuntime.Proc.self()
      ref = make_ref()

      {worker_pid, monitor_ref} =
        spawn_monitor(fn ->
          result =
            try do
              fetch_fun.()
            rescue
              _ -> {:error, :exception}
            catch
              :exit, _ -> {:error, :exit}
            end

          send(parent, {ref, result})
        end)

      timer_ref = SystemsClock.send_after(parent, {:fetch_timeout, ref}, timeout_ms)

      try do
        receive do
          {^ref, result} ->
            Process.demonitor(monitor_ref, [:flush])
            result

          {:DOWN, ^monitor_ref, :process, ^worker_pid, _reason} ->
            {:error, :crashed}

          {:fetch_timeout, ^ref} ->
            Process.demonitor(monitor_ref, [:flush])
            Process.exit(worker_pid, :kill)
            {:error, :timeout}
        end
      after
        SystemsClock.cancel_timer(timer_ref)
      end
    end
  end

  @doc "Clears the shared ETS weather cache (for tests)."
  @spec clear_cache() :: :ok
  def clear_cache do
    if :ets.whereis(@table) != :undefined do
      :ets.delete_all_objects(@table)
    end

    :ok
  end

  @doc """
  Fetches pure meteorological data for `geo`, hitting the quantized lat/lon + hour
  ETS cache first, coalescing concurrent misses via singleflight, and caching failures
  negatively for 120s. Always fails open: returns `{:ok, weather}` or `{:fallback, %{city: city}}`.
  """
  @spec fetch(map(), keyword()) :: {:ok, map()} | {:fallback, map()}
  def fetch(geo, opts \\ []) when is_map(geo) and is_list(opts) do
    now = Keyword.get(opts, :now) || SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    city = Map.get(geo, :city) || Map.get(geo, "city") || "San Francisco"
    key = cache_key(geo, now)
    timeout_ms = min(Keyword.get(opts, :timeout_ms, @default_timeout_ms), @default_timeout_ms)

    case lookup_ets(key, now_ms) do
      {:ok, cached} ->
        {:ok, Map.put(cached, :city, city)}

      :negative_hit ->
        {:fallback, %{city: city}}

      :miss ->
        fetcher =
          Keyword.get(opts, :fetcher) ||
            SystemsRuntime.get_env(:comma_core, :home_weather_fetcher)

        network_disabled? =
          SystemsRuntime.get_env(:comma_core, :home_weather_disable_network, false)

        fetch_fun = fn -> fetch_uncached(geo, fetcher, network_disabled?, timeout_ms) end

        case Cache.fetch_singleflight(key, fetch_fun, timeout_ms, now_ms) do
          {:ok, data} -> {:ok, Map.put(data, :city, city)}
          {:error, _reason} -> {:fallback, %{city: city}}
        end
    end
  end

  @doc "Builds a `DynamicUIView`-valid `1×1` compact weather widget spec."
  @spec build_widget_spec(map(), keyword()) :: map()
  def build_widget_spec(geo, opts \\ []) when is_map(geo) and is_list(opts) do
    zh = Comma.Locale.zh?(opts[:locale] || geo[:locale] || geo["locale"])

    case fetch(geo, opts) do
      {:ok, data} -> build_live_spec(data, zh)
      {:fallback, data} -> build_fallback_spec(data, zh)
    end
  end

  @doc false
  def lookup_ets(key, now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :miss

      _ref ->
        case :ets.lookup(@table, key) do
          [{^key, {:ok, data}, expires_at}] when expires_at > now_ms ->
            {:ok, data}

          [{^key, :negative, expires_at}] when expires_at > now_ms ->
            :negative_hit

          [{^key, _, _expired}] ->
            :ets.delete(@table, key)
            :miss

          [] ->
            :miss
        end
    end
  end

  @doc false
  def put_ets(key, value, now_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        evict_if_full(now_ms)

        ttl =
          case value do
            {:ok, _} -> @positive_ttl_ms
            :negative -> @negative_ttl_ms
          end

        :ets.insert(@table, {key, value, now_ms + ttl})
        :ok
    end
  end

  defp evict_if_full(now_ms) do
    size = :ets.info(@table, :size)

    if is_integer(size) and size >= @max_cache_entries do
      # First remove only expired entries so current-hour hot keys are preserved.
      :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now_ms}], [true]}])

      remaining = :ets.info(@table, :size)

      if is_integer(remaining) and remaining >= @max_cache_entries do
        # Partial eviction: drop only the oldest 25% by expiration timestamp.
        drop_count = max(1, div(remaining, 4))

        @table
        |> :ets.tab2list()
        |> Enum.sort_by(&elem(&1, 2))
        |> Enum.take(drop_count)
        |> Enum.each(fn {k, _, _} -> :ets.delete(@table, k) end)
      end
    end
  end

  defp build_live_spec(data, zh) do
    city = data.city
    temp = data.temperature
    high = data.high
    low = data.low
    glyph = data.glyph

    label =
      if zh,
        do:
          %{"sun" => "晴", "partly-cloudy" => "多云", "cloud" => "阴", "rain" => "雨", "snow" => "雪"}[
            glyph
          ] || data.label,
        else: data.label

    tomorrow_high = data.tomorrow_high
    tomorrow_low = data.tomorrow_low

    children =
      [
        %{
          "type" => "metric",
          "value" => "#{temp}°",
          "caption" =>
            if(zh,
              do: "#{label} · 最高 #{high}° 最低 #{low}°",
              else: "#{label} · H #{high}° L #{low}°"
            )
        }
      ] ++
        if is_integer(tomorrow_high) and is_integer(tomorrow_low) do
          [
            %{
              "type" => "row",
              "justify" => "between",
              "children" => [
                %{
                  "type" => "text",
                  "role" => "caption",
                  "text" => if(zh, do: "明天", else: "Tomorrow"),
                  "muted" => true
                },
                %{
                  "type" => "text",
                  "role" => "caption",
                  "text" => "#{tomorrow_high}° / #{tomorrow_low}°"
                }
              ]
            }
          ]
        else
          []
        end

    view = %{
      "type" => "surface",
      "title" => city,
      "icon" => glyph,
      "density" => "compact",
      "source" => "Open-Meteo",
      "children" => children
    }

    state = %{
      "city" => city,
      "temperature" => temp,
      "condition" => glyph,
      "high" => high,
      "low" => low
    }

    %{
      "seed_key" => "default:weather",
      "kind" => "custom_ui",
      "size" => "regular",
      "title" => if(zh, do: "#{city}天气", else: "#{city} Weather"),
      "icon" => glyph,
      "ui_payload" => %{
        "version" => 5,
        "summary" =>
          if(zh,
            do: "#{city} #{temp}° #{label}（最高 #{high}° / 最低 #{low}°）",
            else: "#{city} #{temp}° #{label} (H #{high}° / L #{low}°)"
          ),
        "view" => view,
        "state" => state
      },
      "state_json" => state
    }
  end

  defp build_fallback_spec(data, zh) do
    city = data.city

    view = %{
      "type" => "surface",
      "title" => city,
      "icon" => "partly-cloudy",
      "density" => "compact",
      "children" => [
        %{
          "type" => "metric",
          "value" => "--°",
          "caption" =>
            if(zh, do: "暂无法获取位置 — 打开 ⋯ 刷新", else: "Location unavailable — open ⋯ to refresh")
        }
      ]
    }

    state = %{
      "city" => city,
      "condition" => "partly-cloudy",
      "fallback" => true
    }

    %{
      "seed_key" => "default:weather",
      "kind" => "custom_ui",
      "size" => "regular",
      "title" => if(zh, do: "#{city}天气", else: "#{city} Weather"),
      "icon" => "partly-cloudy",
      "ui_payload" => %{
        "version" => 5,
        "summary" => if(zh, do: "#{city}天气（点击刷新）", else: "#{city} weather (tap to refresh)"),
        "view" => view,
        "state" => state
      },
      "state_json" => state
    }
  end

  defp fetch_uncached(geo, fetcher, network_disabled?, timeout_ms) do
    cond do
      is_function(fetcher, 2) ->
        safe_invoke(fn -> fetcher.(geo, timeout_ms: timeout_ms) end)

      is_function(fetcher, 1) ->
        safe_invoke(fn -> fetcher.(geo) end)

      network_disabled? ->
        {:error, :network_disabled}

      true ->
        safe_invoke(fn -> open_meteo_fetch(geo, timeout_ms) end)
    end
  end

  defp safe_invoke(fun) do
    case fun.() do
      {:ok, %{} = raw} -> normalize_weather(raw)
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_response}
    end
  rescue
    e ->
      Logger.debug("HomeOnboarding.Weather fetch failed open: #{inspect(e.__struct__)}")
      {:error, :exception}
  catch
    :exit, _reason -> {:error, :exit}
  end

  defp open_meteo_fetch(geo, timeout_ms) do
    lat = Map.get(geo, :latitude) || Map.get(geo, "latitude") || 37.7749
    lon = Map.get(geo, :longitude) || Map.get(geo, "longitude") || -122.4194

    params = [
      latitude: lat,
      longitude: lon,
      current: "temperature_2m,weather_code",
      daily: "weather_code,temperature_2m_max,temperature_2m_min",
      forecast_days: 2,
      timezone: "auto"
    ]

    case Req.get(@open_meteo_url,
           params: params,
           receive_timeout: timeout_ms,
           connect_options: [timeout: min(timeout_ms, 800)],
           retry: false
         ) do
      {:ok, %Req.Response{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_weather(%{"current" => %{"temperature_2m" => temp} = current} = body)
       when is_number(temp) do
    code = Map.get(current, "weather_code", 0)
    {glyph, label} = wmo_condition(code)

    daily = Map.get(body, "daily") || %{}
    maxs = List.wrap(daily["temperature_2m_max"])
    mins = List.wrap(daily["temperature_2m_min"])

    high = round_or(Enum.at(maxs, 0), round(temp))
    low = round_or(Enum.at(mins, 0), round(temp))
    tomorrow_high = round_or(Enum.at(maxs, 1), nil)
    tomorrow_low = round_or(Enum.at(mins, 1), nil)

    {:ok,
     %{
       temperature: round(temp),
       high: high,
       low: low,
       glyph: glyph,
       label: label,
       tomorrow_high: tomorrow_high,
       tomorrow_low: tomorrow_low
     }}
  end

  defp normalize_weather(%{temperature: temp} = map) when is_number(temp) do
    {glyph, label} = wmo_condition(map[:weather_code] || 0)

    {:ok,
     %{
       temperature: round(temp),
       high: round_or(map[:high], round(temp)),
       low: round_or(map[:low], round(temp)),
       glyph: map[:glyph] || glyph,
       label: map[:label] || label,
       tomorrow_high: round_or(map[:tomorrow_high], nil),
       tomorrow_low: round_or(map[:tomorrow_low], nil)
     }}
  end

  defp normalize_weather(_), do: {:error, :malformed_payload}

  defp round_or(val, _fallback) when is_number(val), do: round(val)
  defp round_or(_, fallback), do: fallback

  defp wmo_condition(code) when code in [0, 1], do: {"sun", "Clear"}
  defp wmo_condition(2), do: {"partly-cloudy", "Partly cloudy"}
  defp wmo_condition(code) when code in [3, 45, 48], do: {"cloud", "Cloudy"}
  defp wmo_condition(code) when code in [71, 73, 75, 77, 85, 86], do: {"snow", "Snow"}

  defp wmo_condition(code)
       when code in [51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80, 81, 82, 95, 96, 99],
       do: {"rain", "Rain"}

  defp wmo_condition(_), do: {"partly-cloudy", "Partly cloudy"}

  # Quantized lat/lon grid (~11 km) + hour bucket: same-named cities in different
  # regions never share or poison each other's meteorological cache entry.
  defp cache_key(geo, %DateTime{} = now) do
    lat = (Map.get(geo, :latitude) || Map.get(geo, "latitude") || 37.7749) * 1.0
    lon = (Map.get(geo, :longitude) || Map.get(geo, "longitude") || -122.4194) * 1.0
    {Float.round(lat, 1), Float.round(lon, 1), {now.year, now.month, now.day, now.hour}}
  end
end
