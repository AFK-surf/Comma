defmodule SalixIM.ProviderRuntime do
  @moduledoc """
  Polling runtime for provider-connect IM sources that do not deliver webhooks.

  Slack and Feishu enter through global webhooks. Telegram and WeChat are
  group-owned provider connects and are polled here, then normalized through
  `SalixIM.ProviderHTTP` into the group router session.

  ## A failed pass never stops the poller

  Connect enumeration is deliberately fail-closed and bounded: a corrupt or
  unreadable record, a transient store fault, or a corpus past the scan cap
  all surface as `{:error, reason}` from `poll_once/1`. The timer callback
  therefore treats a failed pass as an *observable outcome*, never a crash —
  a raising callback would take the process down, and since the pass repeats
  on a fixed interval the supervisor restart would immediately re-raise,
  ending in a restart-intensity shutdown that stops Telegram/WeChat polling
  for the whole node. Every pass emits `[:salix, :operation, :stop]` with
  `operation: "provider_poll"` so a persistently failing pass is visible
  (`outcome: "scan_error"` for the bounded-scan cap, `"unavailable"` for a
  store fault) instead of silent, and each failed connect is logged with its
  provider, connect ID and reason rather than discarded.
  """

  use SystemsRuntime.Server
  require Logger

  alias SalixIM.{ProviderConnects, ProviderHTTP}

  @default_interval_ms 5_000
  @default_telegram_timeout_s 0
  @telegram_updates ~w(message edited_message channel_post edited_channel_post callback_query my_chat_member message_reaction)
  @default_receive_timeout_ms 15_000
  @default_task_timeout_ms 25_000
  @default_max_concurrency 32

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def poll_once(providers \\ ["telegram", "wechat"]) do
    with {:ok, connects} <- ProviderConnects.list_runtime_provider_connects(providers) do
      {:ok, Enum.zip(connects, poll_connects(connects))}
    end
  end

  # Every Pod runs this poller over the same connects. Telegram answers 409
  # Conflict to a getUpdates call that overlaps another one for the same bot,
  # so one Pod at a time polls a bot. Correctness still comes from the
  # durable offset and the event receipt, not lease timing.
  def poll_connect(%{"provider" => "telegram"} = connect) do
    with_poll_lease(
      SalixStore.Keys.ctl_im_telegram_poll_lease(connect["connect_id"]),
      connect,
      &poll_telegram/1
    )
  end

  # Suppress redundant requests in the normal case. Correctness comes from
  # the connect's pending-head CAS and Router source-ID deduplication, not
  # lease timing: a stalled holder can overlap its successor.
  def poll_connect(%{"provider" => "wechat"} = connect) do
    with_poll_lease(
      SalixStore.Keys.ctl_im_wechat_poll_lease(connect["connect_id"]),
      connect,
      fn current ->
        if is_map(current["pending_wechat_poll"]),
          do: drain_wechat_poll(current),
          else: poll_wechat(current)
      end
    )
  end

  def poll_connect(_connect), do: {:ok, :ignored}

  # The scanned record can be a pass old: another Pod may have advanced the
  # cursor since. Poll from the record read under the lease.
  defp with_poll_lease(key, connect, poll) do
    case SalixStore.Lease.acquire(key, SalixStore.ULID.generate()) do
      {:ok, lease} ->
        try do
          with {:ok, current} <-
                 ProviderConnects.get_active_connect_by_id(
                   connect["group_id"],
                   connect["connect_id"],
                   connect["provider"]
                 ) do
            poll.(current)
          end
        after
          SalixStore.Lease.release(lease)
        end

      {:error, {:held_by, _, _}} ->
        {:ok, :busy}

      error ->
        error
    end
  end

  defp poll_connects([]), do: []

  defp poll_connects(connects) do
    max_concurrency =
      :salix_im
      |> SystemsRuntime.get_env(:provider_runtime_max_concurrency, @default_max_concurrency)
      |> num()
      |> max(1)

    timeout_ms =
      :salix_im
      |> SystemsRuntime.get_env(:provider_runtime_task_timeout_ms, @default_task_timeout_ms)
      |> num()
      |> max(1)

    SystemsClock.async_stream_nolink(
      connects,
      &poll_connect/1,
      ordered: true,
      max_concurrency: max_concurrency,
      timeout: timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, :timeout} -> {:error, :timeout}
      {:exit, reason} -> {:error, reason}
    end)
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)
    providers = Keyword.get(opts, :providers, ["telegram", "wechat"])
    indexed? = Keyword.get(opts, :indexed?, false)
    schedule_poll(interval_ms)

    {:ok,
     %{
       interval_ms: interval_ms,
       providers: providers,
       indexed?: indexed?,
       failed_index_keys: nil
     }}
  end

  @impl true
  def handle_info(:poll, state) do
    {state, index_error} = index(state)
    poll_pass(state.providers, index_error)
    schedule_poll(state.interval_ms)
    {:noreply, state}
  end

  defp index(%{indexed?: true} = state), do: {state, nil}

  defp index(%{failed_index_keys: [_ | _] = failed_keys} = state) do
    case ProviderConnects.retry_index_polled_connects(failed_keys) do
      :ok ->
        {state |> Map.put(:indexed?, true) |> Map.put(:failed_index_keys, nil), nil}

      {:partial, remaining_keys, {:error, reason}} ->
        Logger.warning("polled connects retry incomplete: #{inspect(reason)}")

        {state |> Map.put(:indexed?, false) |> Map.put(:failed_index_keys, remaining_keys),
         reason}
    end
  catch
    kind, reason ->
      Logger.warning(
        "polled connects retry crashed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      {Map.put(state, :indexed?, false), {:index_crashed, kind, reason}}
  end

  defp index(state) do
    case ProviderConnects.index_polled_connects_pass() do
      :ok ->
        {state |> Map.put(:indexed?, true) |> Map.put(:failed_index_keys, nil), nil}

      {:partial, failed_keys, {:error, reason}} ->
        Logger.warning("polled connects partially indexed: #{inspect(reason)}")
        {state |> Map.put(:indexed?, false) |> Map.put(:failed_index_keys, failed_keys), reason}

      {:error, reason} ->
        Logger.warning("polled connects not indexed: #{inspect(reason)}")
        {state |> Map.put(:indexed?, false) |> Map.put(:failed_index_keys, nil), reason}
    end
  catch
    kind, reason ->
      Logger.warning(
        "polled connects indexing crashed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      {state |> Map.put_new(:indexed?, false) |> Map.put_new(:failed_index_keys, nil),
       {:index_crashed, kind, reason}}
  end

  # One observable pass. Returns :ok for every outcome — the caller must
  # always reschedule (see the moduledoc: a raising pass becomes a restart
  # loop that stops polling entirely).
  defp poll_pass(providers, index_error) do
    # `started` must be a parameter of the function that owns the catch —
    # an implicit-try body's bindings are not visible inside its own catch.
    do_poll_pass(providers, index_error, SystemsClock.monotonic_time())
  end

  defp do_poll_pass(providers, index_error, started) do
    case poll_once(providers) do
      {:ok, results} ->
        log_connect_failures(results)
        outcome = if is_nil(index_error), do: "ok", else: poll_outcome(index_error)
        emit_poll(started, outcome)

      {:error, reason} ->
        Logger.warning("provider poll pass failed: #{inspect(reason)}")
        emit_poll(started, poll_outcome(reason))
    end

    :ok
  catch
    # An unanticipated crash inside the pass (e.g. a store backend exception
    # re-raised by S3.observe) is still a pass outcome: the every-pass-emits
    # contract is exactly what makes a recurring unanticipated failure
    # visible, so this branch must not be the one silent path.
    kind, reason ->
      Logger.warning(
        "provider poll pass crashed: " <> Exception.format(kind, reason, __STACKTRACE__)
      )

      emit_poll(started, "error")
      :ok
  end

  # Only the bounded scan refusing an oversized corpus is the
  # operator-actionable scan_error (it needs an index or a smaller corpus,
  # not a retry). An unexpected scan contract ({:connect_scan_failed, _} —
  # the store returned a shape the scan does not recognize) is a generic
  # error, and plain store faults are unavailable: both retryable-ish, and
  # neither should tell an operator to shrink the corpus.
  defp poll_outcome(:connect_scan_limit_exceeded), do: "scan_error"
  defp poll_outcome({:connect_scan_failed, _}), do: "error"
  defp poll_outcome({:index_crashed, _, _}), do: "error"
  defp poll_outcome(_reason), do: "unavailable"

  # One line per failed connect, naming it and the reason: a count alone
  # cannot tell an operator which bot to fix or why.
  defp log_connect_failures(results) do
    Enum.each(results, fn
      {connect, {:error, reason}} ->
        Logger.warning(
          "provider poll: #{connect["provider"]} connect #{connect["connect_id"]} failed: " <>
            inspect(reason, limit: 20, printable_limit: 500),
          provider: connect["provider"],
          connect_id: connect["connect_id"],
          group_id: connect["group_id"]
        )

      _ ->
        :ok
    end)
  end

  defp emit_poll(started, outcome) do
    SystemsRuntime.Telemetry.execute(
      [:salix, :operation, :stop],
      %{duration: SystemsClock.monotonic_time() - started},
      %{
        component: "salix_im",
        operation: "provider_poll",
        surface: "system",
        outcome: outcome
      }
    )
  end

  defp schedule_poll(interval_ms),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :poll, interval_ms)

  defp poll_telegram(connect) do
    base = telegram_api_base()
    token = trim(connect["bot_token"])
    offset = num(connect["updates_offset"])

    params =
      %{
        "timeout" => @default_telegram_timeout_s,
        "allowed_updates" => Jason.encode!(@telegram_updates)
      }
      |> maybe_put("offset", if(offset > 0, do: offset, else: nil))

    case req_get("#{base}/bot#{token}/getUpdates",
           params: params,
           retry: false,
           connect_options: [protocols: [:http1], timeout: 5_000],
           receive_timeout: @default_receive_timeout_ms
         ) do
      {:ok, %{status: status, body: %{"ok" => true, "result" => updates}}}
      when status in 200..299 and is_list(updates) ->
        process_telegram_updates(connect, updates)

      {:ok, %{body: %{"ok" => false, "description" => desc}}} ->
        {:error, "Telegram getUpdates failed: #{desc}"}

      {:ok, %{status: status, body: body}} ->
        {:error, "Telegram getUpdates HTTP #{status}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp process_telegram_updates(_connect, []), do: {:ok, :idle}

  defp process_telegram_updates(connect, updates) do
    last_processed =
      Enum.reduce_while(updates, nil, fn update, acc ->
        case ProviderHTTP.handle_telegram_update(connect, update) do
          {:ok, _status} -> {:cont, update["update_id"]}
          {:error, :ignored} -> {:cont, update["update_id"]}
          {:error, {:ignored, _reason}} -> {:cont, update["update_id"]}
          {:error, reason} -> {:halt, {:error, reason, acc}}
        end
      end)

    case last_processed do
      {:error, reason, nil} ->
        {:error, reason}

      {:error, reason, update_id} ->
        _ =
          ProviderConnects.update_telegram_im_offset(
            connect["group_id"],
            connect["connect_id"],
            num(update_id) + 1
          )

        {:error, reason}

      nil ->
        {:ok, :idle}

      update_id ->
        with :ok <-
               ProviderConnects.update_telegram_im_offset(
                 connect["group_id"],
                 connect["connect_id"],
                 num(update_id) + 1
               ) do
          {:ok, :polled}
        end
    end
  end

  defp poll_wechat(connect) do
    base = trim(connect["base_url"]) |> String.trim_trailing("/")
    token = trim(connect["token"])

    body =
      %{"base_info" => SalixIM.WeChatAPI.base_info()}
      |> maybe_put("get_updates_buf", presence(trim(connect["updates_buf"])))

    case req_post("#{base}/ilink/bot/getupdates",
           json: body,
           headers: SalixIM.WeChatAPI.headers(token),
           retry: false,
           redirect: false,
           connect_options: [protocols: [:http1], timeout: 5_000],
           receive_timeout: @default_receive_timeout_ms
         ) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        with {:ok, body} <- SalixIM.WeChatAPI.decode_body(body) do
          if body["ret"] in [nil, 0] and body["errcode"] in [nil, 0] do
            process_wechat_updates(connect, body)
          else
            code = if body["errcode"] in [nil, 0], do: body["ret"], else: body["errcode"]
            maybe_mark_wechat_error(connect, code, body["errmsg"])
            {:error, :wechat_poll_failed}
          end
        end

      {:ok, %{body: %{"ret" => ret, "errmsg" => msg}}} ->
        maybe_mark_wechat_error(connect, ret, msg)
        {:error, "WeChat getupdates failed: ret=#{ret} errmsg=#{inspect(msg)}"}

      {:ok, %{body: %{"errcode" => code, "errmsg" => msg}}} ->
        maybe_mark_wechat_error(connect, code, msg)
        {:error, "WeChat getupdates failed: errcode=#{code} errmsg=#{inspect(msg)}"}

      {:ok, %{status: status, body: body}} ->
        {:error, "WeChat getupdates HTTP #{status}: #{inspect(body)}"}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:ok, :idle}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp process_wechat_updates(connect, body) do
    messages = List.wrap(body["msgs"] || body["messages"] || body["item_list"])
    next_buf = trim(body["get_updates_buf"] || body["updates_buf"] || connect["updates_buf"])

    with {:ok, current} <- ProviderConnects.admit_wechat_poll(connect, messages, next_buf) do
      drain_wechat_poll(current)
    end
  end

  defp drain_wechat_poll(%{"pending_wechat_poll" => %{"messages" => [message | _]}} = connect) do
    case ProviderHTTP.handle_wechat_update(connect, message,
           poll_revision: connect["wechat_poll_revision"]
         ) do
      {:ok, _status} ->
        advance_wechat_poll(connect, message["context_token"], wechat_event_id(message))

      {:error, :ignored} ->
        advance_wechat_poll(connect, "", "")

      {:error, {:ignored, _reason}} ->
        advance_wechat_poll(connect, "", "")

      error ->
        error
    end
  end

  defp drain_wechat_poll(%{"pending_wechat_poll" => %{"messages" => []}} = connect),
    do: advance_wechat_poll(connect, "", "")

  defp drain_wechat_poll(_connect), do: {:ok, :polled}

  defp advance_wechat_poll(connect, context, event_id) do
    case ProviderConnects.advance_wechat_poll(connect, context, event_id) do
      {:ok, current} -> drain_wechat_poll(current)
      # Another worker completed this head. Do not continue the stale batch.
      {:error, :stale_wechat_poll} -> {:ok, :superseded}
      error -> error
    end
  end

  defp maybe_mark_wechat_error(connect, code, msg) do
    if to_string(code) in ["-14", "401", "403"] do
      ProviderConnects.mark_im_connect_error(
        connect["group_id"],
        connect["connect_id"],
        trim(msg)
      )
    else
      :ok
    end
  end

  defp telegram_api_base do
    :salix_im
    |> SystemsRuntime.get_env(:telegram_api_base_url, "https://api.telegram.org")
    |> trim()
    |> case do
      "" -> "https://api.telegram.org"
      base -> String.trim_trailing(base, "/")
    end
  end

  defp wechat_event_id(message) do
    [message["client_id"], message["message_id"], message["id"], message["context_token"]]
    |> Enum.map(&trim/1)
    |> Enum.find(&(&1 != "")) || :erlang.phash2(message) |> Integer.to_string()
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp presence(""), do: nil
  defp presence(value), do: value

  defp req_get(url, opts), do: req_get(url, opts, 2)

  defp req_get(url, opts, pool_retries_left) do
    case Req.get(url, opts) do
      # A concurrent request is still starting the host's pool. Waiting for
      # that is runtime work, not product time, so it stays on the real clock.
      {:error, %Req.HTTPError{reason: :pool_not_available}} when pool_retries_left > 0 ->
        SystemsClock.sleep(25)
        req_get(url, opts, pool_retries_left - 1)

      other ->
        other
    end
  end

  defp req_post(url, opts), do: req_post(url, opts, 2)

  defp req_post(url, opts, pool_retries_left) do
    case Req.post(url, opts) do
      # A concurrent request is still starting the host's pool. Waiting for
      # that is runtime work, not product time, so it stays on the real clock.
      {:error, %Req.HTTPError{reason: :pool_not_available}} when pool_retries_left > 0 ->
        SystemsClock.sleep(25)
        req_post(url, opts, pool_retries_left - 1)

      other ->
        other
    end
  end

  defp trim(value), do: value |> to_string() |> String.trim()

  defp num(value) when is_integer(value), do: value
  defp num(value) when is_float(value), do: trunc(value)

  defp num(value) do
    case Integer.parse(trim(value)) do
      {n, _} -> n
      :error -> 0
    end
  end
end
