defmodule SalixMeet.CommaProvider do
  @moduledoc """
  Google Meet meetings for personal Comma workspaces.

  Supports two trusted entry points:
  - `join_from_router/2`: Router's `meeting.join` tool over a human Comma chat message
    (falling back to recent human messages in the same chat).
  - `join_personal/2`: Direct authenticated Comma client join API.

  The bot joins as a guest (with personalized `bot_name`).
  When a personal Meeting Task is provisioned via `SalixMeet.Ports.CommaChat`, notes
  and attachments (`summary.md`, `transcript.txt`, `transcript.json`, optional
  `audio.ogg`) land directly in that Task while live progress is synced to
  `Comma.LiveStatuses`.
  """

  require Logger

  alias SalixMeet.{MeetingState, OwnerAttributionSnapshot, Runtime, RuntimeEvents, Store}
  alias SalixMeet.Ports.CommaChat
  alias SalixStore.{Crypto, S3}

  @meet_url ~r/(?<![A-Za-z0-9.-])(?:https?:\/\/)?meet\.google\.com\/([a-z]{3}-[a-z]{4}-[a-z]{3})(?:\?[^\s<>()\[\]]*)?/iu
  @bare_meet_code ~r/\A([a-z]{3}-[a-z]{4}-[a-z]{3})\z/iu
  @default_bot_name "Cirno"
  @default_max_duration_seconds 10_800
  @mandarin "Chinese, Mandarin (Simplified)"
  @english "English"
  @outcomes ~w(admission_denied meeting_full removed_from_meeting admission_timeout meet-rejected)

  @doc """
  Execute one Router-authorized join of the Google Meet in a person's Comma message
  (or the most recent human message in the same chat carrying a Meet link).
  """
  @spec join_from_router(map(), map()) :: {:ok, map()} | {:error, term()}
  def join_from_router(source, params) when is_map(source) and is_map(params) do
    with true <-
           SalixMeet.RuntimeDriver.configured?() || {:error, :meeting_runtime_not_configured},
         {:ok, settings} <- resolve_router_settings(source),
         {:ok, url} <-
           requested_url(
             source_meet_urls(source),
             trim(params["meet_url"])
           ) do
      case find_active_meeting(source, url) do
        nil ->
          case Store.find_active_google_meet(source["group_id"], url) do
            {:ok, existing_id, %{"runtime_liveness" => "unavailable"} = existing_state} ->
              {:ok, reconciling_result(existing_id, existing_state)}

            {:ok, existing_id, existing_state} ->
              {:ok, already_in_meeting_result(existing_id, existing_state)}

            :not_found ->
              join_new(source, url, settings, origin: router_origin(source))
          end

        {meeting_id, %{"runtime_liveness" => "unavailable"} = existing_state} ->
          {:ok, reconciling_result(meeting_id, existing_state)}

        {meeting_id, existing_state} ->
          if finishing_or_left?(existing_state) do
            {:ok, result(meeting_id, existing_state, false)}
          else
            rejoin(source, url, meeting_id, settings)
          end
      end
    end
  end

  defp router_origin(%{"channel_origin" => %{"provider" => provider}})
       when provider in ["telegram", "signal"],
       do: provider <> "_chat"

  defp router_origin(_source), do: "router_chat"

  @doc """
  Execute a direct personal Comma client join (bypassing the LLM Router).

  `source` carries `tenant_id`, `group_id`, `user_id`, `agent_id` (Router),
  `language`, and optional `conversation_id`. `params` carries `meet_url`,
  optional `title`, `bot_name`, `caption_language`, `retain_audio`,
  `client_request_id`, `max_concurrency`, and `max_duration_seconds`.
  """
  @spec join_personal(map(), map()) :: {:ok, map()} | {:error, term()}
  def join_personal(source, params) when is_map(source) and is_map(params) do
    with true <-
           SalixMeet.RuntimeDriver.configured?() || {:error, :meeting_runtime_not_configured},
         {:ok, url} <- validate_direct_meet_url(params["meet_url"]) do
      case Store.find_active_google_meet(source["group_id"], url) do
        {:ok, existing_id, %{"runtime_liveness" => "unavailable"} = existing_state} ->
          {:ok, reconciling_result(existing_id, existing_state)}

        {:ok, existing_id, existing_state} ->
          {:ok, already_in_meeting_result(existing_id, existing_state)}

        :not_found ->
          settings = %{
            "personal_bot" => true,
            "bot_name" => trim(params["bot_name"]),
            "caption_language" => trim(params["caption_language"]),
            "retain_audio" => Map.get(params, "retain_audio", true),
            "max_concurrency" => params["max_concurrency"],
            "max_duration_seconds" => params["max_duration_seconds"]
          }

          join_new(
            source,
            url,
            settings,
            origin: trim(params["origin"]) |> blank_default("direct_ui"),
            title: trim(params["title"]),
            client_request_id: trim(params["client_request_id"])
          )
      end
    end
  end

  # A running Meeting is reused, and its join is asked again asynchronously:
  # once dispatched that changes nothing, and after a failed dispatch it is the
  # store's gated retry. A Meeting that ended or gave up its join meanwhile
  # gives way to a new one for this message.
  defp rejoin(source, url, meeting_id, settings) do
    case Store.get(meeting_id) do
      {:ok, doc, _etag} ->
        state = stringify(doc["state"] || %{})

        cond do
          state == %{} or state["status"] in RuntimeEvents.terminal_statuses() or
              get_in(state, ["join_dispatch", "status"]) == "abandoned" ->
            join_new(source, url, settings, origin: router_origin(source))

          true ->
            needs_dispatch? =
              Store.join_retry_candidate?(doc) or
                get_in(state, ["join_dispatch", "status"]) != "dispatched" or
                SalixMeet.Meeting.pending_join_work?(doc)

            dispatch_result =
              if needs_dispatch? do
                with {:ok, _updated_doc, _etag} <-
                       Store.update_state_retrying(meeting_id, fn current ->
                         Map.put(current || %{}, "pending_immediate_join", true)
                       end) do
                  request_meeting_join(meeting_id)
                end
              else
                :ok
              end

            case dispatch_result do
              :ok ->
                if personal_bot?(state) and state["status"] in ["provisioning", "joining"] do
                  _ = CommaChat.sync_live_status(trim(state["group_id"]), state, "joining")
                end

                {:ok, result(meeting_id, state, false)}

              {:error, _} = error ->
                if personal_bot?(state) do
                  _ = CommaChat.sync_live_status(trim(state["group_id"]), state, "failed")
                end

                error
            end
        end

      {:error, :not_found} ->
        join_new(source, url, settings, origin: router_origin(source))

      {:error, _} = error ->
        error
    end
  end

  defp join_new(source, url, settings, opts) do
    direct? = Keyword.get(opts, :origin, "router_chat") == "direct_ui"

    with :ok <- check_concurrency_limit(source["group_id"], url, settings),
         {:ok, meeting_agent} <- Runtime.start_for_group(source["tenant_id"], source["group_id"]),
         {:ok, meeting_id, state, created?} <-
           create_meeting(source, url, meeting_agent, settings, opts),
         :ok <- maybe_put_source_index(source, url, meeting_id) do
      case start(meeting_id, state, created?) do
        :ok ->
          {:ok, result(meeting_id, state, created?)}

        {:error, reason} = error ->
          if created? do
            if direct? do
              mark_join_failed(meeting_id, state, inspect(reason))
            else
              if personal_bot?(state) do
                _ = CommaChat.sync_live_status(trim(state["group_id"]), state, "failed")
              end
            end
          end

          error
      end
    end
  end

  defp mark_join_failed(meeting_id, state, error_message) do
    now = SystemsClock.system_time(:second)

    _ =
      Store.update_state_retrying(meeting_id, fn current ->
        current = stringify(current || %{})

        if current["status"] in RuntimeEvents.terminal_statuses() do
          current
        else
          current
          |> Map.put("status", "failed")
          |> Map.put("error", error_message)
          |> Map.put("left_at", current["left_at"] || now)
          |> Map.put("updated_at", now)
        end
      end)

    if personal_bot?(state) do
      _ = CommaChat.sync_live_status(trim(state["group_id"]), state, "failed")
    end

    :ok
  rescue
    _ -> :ok
  end

  defp check_concurrency_limit(group_id, url, settings) do
    limit = settings["max_concurrency"]

    if is_integer(limit) and limit > 0 do
      code = meeting_code(url)

      case SalixMeet.list_recent_group_meetings(group_id, limit: 20, deadline_ms: 1_000) do
        {:ok, %{"meetings" => meetings}} ->
          active_other =
            Enum.count(meetings, fn m ->
              m["provider"] == "comma" and RuntimeEvents.in_call?(m) and
                meeting_code(m["meet_url"]) != code
            end)

          if active_other >= limit,
            do: {:error, :personal_meeting_concurrency_limit},
            else: :ok

        # Unsealed projection in isolated unit tests does not block joins.
        _ ->
          :ok
      end
    else
      :ok
    end
  end

  defp already_in_meeting_result(existing_id, existing_state) do
    state = stringify(existing_state || %{})
    task_id = get_in(state, ["comma_ref", "task_conversation_id"])
    existing_status = trim(state["status"])

    base =
      cond do
        state["runtime_liveness"] == "unavailable" ->
          %{
            "status" => "reconciling",
            "runtime_liveness" => "unavailable",
            "provider" => "comma"
          }

        finishing_or_left?(state) ->
          %{
            "status" => "processing",
            "existing_status" => "processing",
            "provider" => "comma"
          }

        pending_dispatch?(state) ->
          %{
            "status" => "already_joining",
            "existing_status" => "provisioning",
            "provider" => "comma"
          }

        true ->
          %{"status" => "already_in_meeting", "provider" => "comma"}
          |> then(fn map ->
            if existing_status != "",
              do: Map.put(map, "existing_status", existing_status),
              else: map
          end)
      end

    base
    |> then(fn map ->
      if is_binary(existing_id) and trim(existing_id) != "",
        do: Map.put(map, "meeting_id", trim(existing_id)),
        else: map
    end)
    |> then(fn map ->
      if is_binary(task_id) and trim(task_id) != "",
        do: Map.put(map, "task_id", trim(task_id)),
        else: map
    end)
  end

  defp finishing_or_left?(state) do
    state = stringify(state || %{})
    trim(state["status"]) == "processing" or not is_nil(state["left_at"])
  end

  defp pending_dispatch?(state) do
    state["status"] == "provisioning" and
      get_in(state, ["join_dispatch", "status"]) != "dispatched"
  end

  defp reconciling_result(existing_id, existing_state) do
    already_in_meeting_result(
      existing_id,
      Map.put(stringify(existing_state || %{}), "runtime_liveness", "unavailable")
    )
  end

  defp result(meeting_id, state, created?) do
    state = stringify(state || %{})
    task_id = get_in(state, ["comma_ref", "task_conversation_id"])
    reconciling? = not created? and state["runtime_liveness"] == "unavailable"

    status =
      cond do
        created? -> "joining"
        state["status"] in RuntimeEvents.terminal_statuses() -> state["status"]
        reconciling? -> "reconciling"
        finishing_or_left?(state) -> "processing"
        true -> "already_active"
      end

    %{
      "meeting_id" => meeting_id,
      "status" => status,
      "provider" => "comma",
      "bot_name" => state["bot_name"],
      "meet_url" => state["meet_url"]
    }
    |> then(fn map ->
      if reconciling?, do: Map.put(map, "runtime_liveness", "unavailable"), else: map
    end)
    |> then(fn map ->
      if is_binary(task_id) and trim(task_id) != "",
        do: Map.put(map, "task_id", trim(task_id)),
        else: map
    end)
  end

  defp validate_direct_meet_url(raw) do
    url = trim(raw)

    cond do
      Regex.match?(@bare_meet_code, url) ->
        {:ok, "https://meet.google.com/" <> String.downcase(url)}

      true ->
        case Regex.run(@meet_url, url) do
          [^url, code] -> {:ok, normalize_meet_url(url, code)}
          _ -> {:error, :invalid_meet_url}
        end
    end
  end

  defp source_meet_urls(source) do
    case meet_urls(source["text"]) do
      [_ | _] = urls ->
        urls

      [] ->
        source
        |> Map.get("recent_user_texts", [])
        |> List.wrap()
        |> Enum.find_value([], fn text ->
          case meet_urls(text) do
            [_ | _] = urls -> urls
            [] -> nil
          end
        end)
    end
  end

  defp requested_url([], ""), do: {:error, :missing_meet_url}
  defp requested_url([url], ""), do: {:ok, url}
  defp requested_url(_urls, ""), do: {:error, :ambiguous_meet_urls}

  defp requested_url(urls, requested) do
    code = meeting_code(requested)

    case Enum.find(urls, fn url ->
           url == requested or (code != "" and meeting_code(url) == code)
         end) do
      nil -> validate_direct_meet_url(requested)
      matched -> {:ok, matched}
    end
  end

  defp meet_urls(text) when is_binary(text) do
    Regex.scan(@meet_url, text)
    |> Enum.map(fn [match, code] -> normalize_meet_url(match, code) end)
    |> Enum.uniq_by(&meeting_code/1)
  end

  defp meet_urls(_text), do: []

  defp normalize_meet_url(url, code) do
    cond do
      String.starts_with?(String.downcase(url), "https://") ->
        url

      String.starts_with?(String.downcase(url), "http://") ->
        "https://" <> binary_part(url, 7, byte_size(url) - 7)

      String.starts_with?(String.downcase(url), "meet.google.com/") ->
        "https://" <> url

      true ->
        "https://meet.google.com/" <> String.downcase(code)
    end
  end

  defp create_meeting(source, url, meeting_agent, settings, opts) do
    origin = Keyword.get(opts, :origin, "router_chat")
    title = Keyword.get(opts, :title, "") |> blank_default("Google Meet")
    client_request_id = Keyword.get(opts, :client_request_id, "")
    meeting_id = meeting_id(source, url, client_request_id)
    now = SystemsClock.system_time(:second)
    bot_name = resolve_bot_name(settings)
    lang = if(source["language"] == "zh-CN", do: "zh-CN", else: "en")
    caption_lang = resolve_caption_language(settings, source["text"], lang)
    retain_audio = Map.get(settings, "retain_audio", true) != false
    max_duration = resolve_max_duration(settings)

    personal_bot? = settings["personal_bot"] == true

    task_id =
      if personal_bot? do
        case CommaChat.ensure_meeting_task(source["group_id"], %{
               "meeting_id" => meeting_id,
               "meet_url" => url,
               "title" => title,
               "bot_name" => bot_name,
               "origin" => origin,
               "origin_conversation_id" => trim(source["conversation_id"]),
               "user_id" => trim(source["user_id"]),
               "agent_id" => trim(source["agent_id"]),
               "language" => lang,
               "started_at" => now
             }) do
          {:ok, id} when is_binary(id) and id != "" -> id
          _ -> nil
        end
      else
        nil
      end

    ref = comma_ref(source, origin, task_id, personal_bot?)

    with {:ok, state} <-
           MeetingState.new_comma(meeting_id, meeting_agent, %{
             "tenant_id" => source["tenant_id"],
             "group_id" => source["group_id"],
             "connect_id" => "",
             "comma_ref" => ref,
             "meet_url" => url,
             "title" => title,
             "bot_name" => bot_name,
             "caption_language" => caption_lang,
             "start_at" => now,
             "end_at" => now + 3600,
             "runtime_source" =>
               if(personal_bot?,
                 do: "native_runtime",
                 else: SalixMeet.MeetingRuntimePolicy.default_source()
               ),
             "join_as" => "guest",
             "max_duration_seconds" => max_duration,
             "retain_audio" => retain_audio,
             "source" => %{
               "message_id" => ref["message_id"],
               "user_id" => ref["user_id"],
               "origin" => origin
             }
           }) do
      state =
        state
        |> Map.put("pending_immediate_join", true)
        |> Map.put("pending_start_notice", true)

      case Store.create_once(meeting_id, state: state) do
        {:ok, _doc, _etag} ->
          {:ok, meeting_id, state, true}

        {:error, :exists} ->
          with {:ok, %{"state" => existing}, _etag} <- Store.get(meeting_id),
               do: {:ok, meeting_id, stringify(existing), false}

        {:error, _} = error ->
          error
      end
    end
  end

  defp resolve_router_settings(source) do
    channel_origin? = router_origin(source) in ["telegram_chat", "signal_chat"]

    case CommaChat.personal_settings(source["group_id"], source["user_id"]) do
      {:ok, map} when is_map(map) ->
        settings = stringify(map)

        cond do
          settings["enabled"] == true ->
            {:ok, Map.put(settings, "personal_bot", true)}

          channel_origin? ->
            {:error, :personal_meeting_bot_disabled}

          true ->
            # Preserve pre-existing Comma chat join behavior while personal bot features are opted out.
            {:ok, %{"personal_bot" => false}}
        end

      :none ->
        if channel_origin? do
          {:error, :personal_meeting_not_supported}
        else
          {:ok, %{"personal_bot" => false}}
        end

      {:error, _reason} ->
        {:error, :personal_meeting_settings_unavailable}
    end
  end

  defp personal_bot?(state) when is_map(state) do
    ref = stringify(state["comma_ref"] || %{})
    ref["personal_bot"] == true or trim(ref["task_conversation_id"]) != ""
  end

  defp personal_bot?(_state), do: false

  defp resolve_bot_name(settings) do
    case trim(settings["bot_name"]) do
      "" -> SystemsRuntime.get_env(:salix_meet, :default_bot_name, @default_bot_name)
      name -> name
    end
  end

  defp resolve_caption_language(settings, text, language) do
    case trim(settings["caption_language"]) do
      "" -> caption_language(text, language)
      "auto" -> caption_language(text, language)
      explicit -> explicit
    end
  end

  defp resolve_max_duration(settings) do
    case settings["max_duration_seconds"] do
      seconds when is_integer(seconds) and seconds > 0 ->
        seconds

      _ ->
        SystemsRuntime.get_env(
          :salix_meet,
          :personal_max_duration_seconds,
          @default_max_duration_seconds
        )
    end
  end

  # The join is asked for an existing non-terminal Meeting of this message too,
  # so a retry after a failed request reaches the runtime instead of stopping at
  # the stored Meeting.
  defp start(meeting_id, state, created?) do
    cond do
      created? ->
        if personal_bot?(state) do
          _ = CommaChat.sync_live_status(trim(state["group_id"]), state, "joining")
        end

        request_meeting_join(meeting_id)

      state["status"] in RuntimeEvents.terminal_statuses() ->
        :ok

      true ->
        request_meeting_join(meeting_id)
    end
  end

  @doc false
  def deliver_start_notice(meeting_id, state)
      when is_binary(meeting_id) and is_map(state) do
    post_joining_status(stringify(state), meeting_id)
  end

  @doc false
  def sync_failed_live_status(state) when is_map(state) do
    state = stringify(state)

    if personal_bot?(state) do
      _ = CommaChat.sync_live_status(trim(state["group_id"]), state, "failed")
    end

    :ok
  end

  defp request_meeting_join(meeting_id) do
    SalixMeet.Meeting.request_join_async(meeting_id)
  end

  defp find_active_meeting(source, url) do
    if source_scope_key(source) == "" do
      nil
    else
      with {:ok, %{body: body}} <- S3.get(source_index_key(source, url)),
           {:ok, %{"meeting_id" => meeting_id}} <- Jason.decode(body),
           {:ok, %{"state" => state} = doc, _etag} <- Store.get(meeting_id),
           true <- active_same_chat?(stringify(state), source, url),
           {:active, live_state} <- Store.reconcile_active_meeting_liveness(meeting_id, doc) do
        {meeting_id, live_state}
      else
        _ -> nil
      end
    end
  end

  defp active_same_chat?(state, source, url) do
    state["provider"] == "comma" and state["tenant_id"] == source["tenant_id"] and
      state["group_id"] == source["group_id"] and
      state_scope_key(state) == source_scope_key(source) and
      meeting_code(state["meet_url"]) == meeting_code(url) and
      state["status"] not in RuntimeEvents.terminal_statuses()
  end

  defp maybe_put_source_index(source, url, meeting_id) do
    if source_scope_key(source) == "",
      do: :ok,
      else: put_source_index(source, url, meeting_id)
  end

  defp put_source_index(source, url, meeting_id) do
    record = %{
      "group_id" => source["group_id"],
      "conversation_id" => source_scope_key(source),
      "meeting_code" => meeting_code(url),
      "meeting_id" => meeting_id,
      "updated_at" => SystemsClock.system_time(:second)
    }

    case S3.put(source_index_key(source, url), Jason.encode!(record)) do
      {:ok, _result} -> :ok
      {:error, _} = error -> error
    end
  end

  defp source_index_key(source, url) do
    digest =
      Crypto.hex([
        trim(source["tenant_id"]),
        <<0>>,
        trim(source["group_id"]),
        <<0>>,
        source_scope_key(source),
        <<0>>,
        meeting_code(url)
      ])

    "meet/sources/comma/#{trim(source["group_id"])}/#{digest}.json"
  end

  defp source_scope_key(source) do
    case trim(source["conversation_id"]) do
      "" -> channel_scope_key(source["channel_origin"])
      conversation_id -> conversation_id
    end
  end

  defp state_scope_key(state) do
    ref = stringify(state["comma_ref"] || %{})

    case trim(ref["conversation_id"]) do
      "" -> channel_scope_key(ref["channel_origin"])
      conversation_id -> conversation_id
    end
  end

  defp channel_scope_key(%{} = origin) do
    origin = stringify(origin)
    provider = trim(origin["provider"])
    connect_id = trim(origin["connect_id"])
    chat_id = trim(origin["chat_id"])

    if provider != "" and connect_id != "" and chat_id != "",
      do: "#{provider}:#{connect_id}:#{chat_id}",
      else: ""
  end

  defp channel_scope_key(_origin), do: ""

  defp meeting_code(url) do
    case Regex.run(~r|meet\.google\.com/([a-z]{3}-[a-z]{4}-[a-z]{3})|iu, trim(url)) do
      [_, code] -> String.downcase(code)
      _ -> ""
    end
  end

  defp meeting_id(source, url, client_request_id) do
    discriminator =
      cond do
        client_request_id != "" ->
          "req:" <> client_request_id

        trim(source["message_id"]) != "" ->
          trim(source["message_id"])

        true ->
          "direct:" <>
            Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)
      end

    digest =
      Crypto.hex([
        "comma30-comma-meeting-v1",
        <<0>>,
        trim(source["tenant_id"]),
        <<0>>,
        trim(source["group_id"]),
        <<0>>,
        trim(source["conversation_id"]),
        <<0>>,
        discriminator,
        <<0>>,
        url
      ])
      |> binary_part(0, 24)

    "mtg-" <> digest
  end

  defp comma_ref(source, origin, task_id, personal_bot?) do
    %{
      "conversation_id" => trim(source["conversation_id"]),
      "message_id" => trim(source["message_id"]),
      "user_id" => trim(source["user_id"]),
      "agent_id" => trim(source["agent_id"]),
      "language" => if(source["language"] == "zh-CN", do: "zh-CN", else: "en"),
      "origin" => origin,
      "personal_bot" => personal_bot?
    }
    |> then(fn ref ->
      if is_binary(task_id) and task_id != "",
        do: Map.put(ref, "task_conversation_id", task_id),
        else: ref
    end)
    |> then(fn ref ->
      case source["channel_origin"] do
        %{} = channel when map_size(channel) > 0 ->
          Map.put(ref, "channel_origin", stringify(channel))

        _ ->
          ref
      end
    end)
  end

  defp read_state(meeting_id) when is_binary(meeting_id) and meeting_id != "" do
    case Store.get(meeting_id) do
      {:ok, %{"state" => state}, _etag} -> stringify(state)
      _ -> %{}
    end
  end

  defp read_state(_), do: %{}

  @doc false
  def notify_status(meeting_id, state, event)
      when is_binary(meeting_id) and is_map(state) and is_map(event) do
    event = stringify(event)
    state = stringify(state)

    case status_text(event, language(state)) do
      nil ->
        :ok

      {status, text} ->
        if personal_bot?(state) do
          _ = CommaChat.sync_live_status(trim(state["group_id"]), state, live_phase(status))
        end

        key = "meeting:#{meeting_id}:status:#{status}"

        with :ok <- post_status(state, key, text, task_status_text(event, language(state), text)),
             do: :ok
    end
  end

  defp live_phase("waiting_room"), do: "waiting_room"
  defp live_phase("in_meeting"), do: "in_meeting"
  defp live_phase("left"), do: "processing"
  defp live_phase("error"), do: "failed"
  defp live_phase("already_in_meeting"), do: "failed"
  defp live_phase(other), do: other

  @doc "Terminal meeting publication used by `SalixMeet.ProviderDispatcher`."
  @spec publish(map(), map()) :: {:ok, map()} | {:error, term()}
  def publish(_meeting_agent, payload) when is_map(payload) do
    payload = stringify(payload)
    meeting_id = trim(payload["meeting_id"])
    claim = stringify(payload["delivery_claim"] || %{})

    with {:ok, %{"state" => state}, _etag} <- Store.get(meeting_id),
         state = stringify(state),
         true <- state["provider"] == "comma" || {:error, :not_comma_meeting},
         :ok <- check_claim(meeting_id, claim) do
      if payload["kind"] == "summary_generating",
        do: {:ok, %{"status_set" => false}},
        else: publish_terminal(meeting_id, state, claim)
    else
      {:error, :not_found} -> {:error, "meeting not found"}
      {:error, _} = error -> error
    end
  end

  defp publish_terminal(meeting_id, state, claim) do
    delivery = stringify(state["delivery"] || %{})
    terminal_phase = state["status"] || "done"

    with :ok <- post_notes(meeting_id, state, claim, delivery),
         {:ok, _doc, _etag} <-
           Store.checkpoint_delivery(meeting_id, claim, %{
             "provider" => "comma",
             "status" => "published",
             "published_at" => SystemsClock.system_time(:second)
           }) do
      if personal_bot?(state) do
        _ = CommaChat.sync_live_status(trim(state["group_id"]), state, terminal_phase)
      end

      {:ok, %{"published" => true}}
    end
  end

  defp post_notes(_meeting_id, _state, _claim, %{"comma_notes" => _}), do: :ok

  defp post_notes(meeting_id, state, claim, _delivery) do
    notes_text = terminal_text(state, language(state))
    ref = stringify(state["comma_ref"] || %{})
    task_id = trim(ref["task_conversation_id"])
    origin_id = trim(ref["conversation_id"])

    with {:ok, file_blocks} <- maybe_publish_artifacts(meeting_id, state, task_id, notes_text),
         :ok <-
           deliver_notes(
             state,
             meeting_id,
             task_id,
             origin_id,
             notes_text,
             file_blocks
           ),
         {:ok, _doc, _etag} <-
           Store.checkpoint_delivery(meeting_id, claim, %{"comma_notes" => "sent"}),
         do: :ok
  end

  defp maybe_publish_artifacts(meeting_id, %{"status" => "done"} = state, task_id, notes_text)
       when is_binary(task_id) and task_id != "" do
    case CommaChat.publish_artifacts(
           meeting_id,
           state,
           build_artifacts_payload(state, notes_text)
         ) do
      {:ok, blocks} when is_list(blocks) -> {:ok, blocks}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_publish_artifacts_result, other}}
    end
  end

  defp maybe_publish_artifacts(_meeting_id, _state, _task_id, _notes_text), do: {:ok, []}

  defp deliver_notes(state, meeting_id, task_id, origin_id, notes_text, file_blocks) do
    result =
      cond do
        task_id != "" ->
          task_content =
            if file_blocks == [],
              do: notes_text,
              else: [%{"type" => "text", "text" => notes_text} | file_blocks]

          with {:ok, _msg} <-
                 post_to(state, task_id, "meeting:#{meeting_id}:task_notes", task_content),
               :ok <-
                 maybe_post_origin_notes(state, meeting_id, origin_id, task_id, notes_text) do
            :ok
          end

        origin_id != "" ->
          with {:ok, _msg} <-
                 post_to(state, origin_id, "meeting:#{meeting_id}:notes", notes_text),
               do: :ok

        true ->
          :ok
      end

    if result == :ok do
      _ = maybe_post_channel_reply(state, meeting_id, "notes", :notes, notes_text)
    end

    result
  end

  defp maybe_post_origin_notes(_state, _meeting_id, "", _task_id, _notes_text), do: :ok
  defp maybe_post_origin_notes(_state, _meeting_id, same, same, _notes_text), do: :ok

  defp maybe_post_origin_notes(state, meeting_id, origin_id, _task_id, notes_text) do
    with {:ok, _msg} <- post_to(state, origin_id, "meeting:#{meeting_id}:notes", notes_text),
         do: :ok
  end

  defp build_artifacts_payload(state, notes_text) do
    context = get_in(state, ["delivery", "router_summary", "context"]) || %{}
    transcript_txt = build_transcript_text(state, context)

    transcript_json =
      Jason.encode!(%{
        "meeting_id" => state["meeting_id"],
        "title" =>
          first_nonblank([get_in(state, ["summary", "title"]), state["title"], "Meeting"]),
        "meet_url" => state["meet_url"],
        "bot_name" => state["bot_name"],
        "joined_at" => state["joined_at"],
        "left_at" => state["left_at"],
        "participants" => List.wrap(state["participants"]),
        "captions" => List.wrap(state["captions"]),
        "chats" => List.wrap(state["chats"]),
        "transcript" => transcript_txt
      })

    %{
      "summary_md" => notes_text,
      "transcript_txt" => transcript_txt,
      "transcript_json" => transcript_json,
      "retain_audio" => state["retain_audio"] != false
    }
  end

  defp build_transcript_text(state, context) do
    cond do
      is_binary(context["transcript"]) and String.trim(context["transcript"]) != "" ->
        context["transcript"]

      is_binary(context["captions_transcript"]) and
          String.trim(context["captions_transcript"]) != "" ->
        context["captions_transcript"]

      is_binary(context["asr_transcript"]) and String.trim(context["asr_transcript"]) != "" ->
        context["asr_transcript"]

      true ->
        state["captions"]
        |> List.wrap()
        |> Enum.map(fn cap ->
          speaker = first_nonblank([cap["speaker"], "Unknown"])
          text = trim(cap["text"])
          if text != "", do: "#{speaker}: #{text}", else: nil
        end)
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n")
    end
  end

  defp check_claim(_meeting_id, claim) when claim == %{}, do: :ok
  defp check_claim(meeting_id, claim), do: Store.check_delivery_claim(meeting_id, claim)

  defp post_joining_status(state, meeting_id) do
    ref = stringify(state["comma_ref"] || %{})
    origin_id = trim(ref["conversation_id"])
    task_id = trim(ref["task_conversation_id"])
    joining_text = text(:joining, language(state))
    key = "meeting:#{meeting_id}:joining"

    targets =
      [origin_id, task_id]
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    result =
      Enum.reduce_while(targets, :ok, fn conv_id, :ok ->
        msg_key = if conv_id == origin_id, do: key, else: key <> ":task"

        content =
          if conv_id == origin_id and task_id != "" and origin_id != task_id do
            [
              %{"type" => "text", "text" => joining_text},
              %{
                "type" => "conversation_ref",
                "conversation_id" => task_id,
                "kind" => "agent_task",
                "presentation" => "inline"
              }
            ]
          else
            joining_text
          end

        case post_to(state, conv_id, msg_key, content) do
          {:ok, _message} -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)

    if result == :ok do
      _ = maybe_post_channel_reply(state, meeting_id, "joining", :joining, joining_text)
    end

    result
  end

  defp post_status(state, key, text, task_text) do
    ref = stringify(state["comma_ref"] || %{})
    origin_id = trim(ref["conversation_id"])
    task_id = trim(ref["task_conversation_id"])

    targets =
      [origin_id, task_id]
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    result =
      Enum.reduce_while(targets, :ok, fn conv_id, :ok ->
        msg_key = if conv_id == origin_id, do: key, else: key <> ":task"

        conv_text = if conv_id == origin_id, do: text, else: task_text

        case post_to(state, conv_id, msg_key, conv_text) do
          {:ok, _message} -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)

    if result == :ok do
      _ = maybe_post_channel_reply(state, trim(state["meeting_id"]), key, :status, text)
    end

    result
  end

  @telegram_max_chars 4_000

  defp maybe_post_channel_reply(state, meeting_id, mirror_key, kind, text)
       when is_binary(text) and text != "" do
    ref = stringify(state["comma_ref"] || %{})

    case stringify(ref["channel_origin"] || %{}) do
      %{"provider" => provider, "connect_id" => connect_id, "chat_id" => chat_id} = channel
      when provider in ["telegram", "signal"] and connect_id != "" and chat_id != "" ->
        if channel_mirror_already_sent?(state, meeting_id, mirror_key) do
          :ok
        else
          chunks = channel_reply_chunks(provider, text)

          case send_channel_chunks(
                 trim(state["group_id"]),
                 channel,
                 trim(ref["agent_id"]),
                 kind,
                 chunks
               ) do
            :ok ->
              mark_channel_mirror_sent(meeting_id, mirror_key)
              :ok

            {:error, reason} ->
              Logger.warning(
                "comma_meeting_channel_reply_failed provider=#{provider} group=#{trim(state["group_id"])} reason=#{inspect(reason)}"
              )

              :ok
          end
        end

      _ ->
        :ok
    end
  end

  defp maybe_post_channel_reply(_state, _meeting_id, _mirror_key, _kind, _text), do: :ok

  defp channel_reply_chunks("signal", text), do: [plain_text_for_signal(text)]

  defp channel_reply_chunks("telegram", text),
    do: split_telegram_chunks(text, @telegram_max_chars)

  defp channel_reply_chunks(_provider, text), do: [text]

  defp split_telegram_chunks(text, max_chars) do
    if String.length(text) <= max_chars do
      [text]
    else
      text
      |> String.split("\n")
      |> Enum.reduce([], fn line, acc ->
        append_telegram_line(acc, line, max_chars)
      end)
      |> Enum.reverse()
      |> Enum.reject(&(&1 == ""))
    end
  end

  defp append_telegram_line(acc, line, max_chars) do
    if String.length(line) > max_chars do
      line
      |> String.graphemes()
      |> Enum.chunk_every(max_chars)
      |> Enum.map(&Enum.join/1)
      |> Enum.reduce(acc, fn part, parts -> [part | parts] end)
    else
      case acc do
        [] ->
          [line]

        [current | rest] ->
          candidate = if current == "", do: line, else: current <> "\n" <> line

          if String.length(candidate) <= max_chars do
            [candidate | rest]
          else
            [line, current | rest]
          end
      end
    end
  end

  defp send_channel_chunks(group_id, channel, agent_id, kind, chunks) do
    chunks
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {chunk, idx}, :ok ->
      chunk_kind = if idx == 0, do: kind, else: :status

      case CommaChat.post_channel_reply(group_id, channel, agent_id, chunk_kind, chunk) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp channel_mirror_already_sent?(state, meeting_id, mirror_key) do
    cond do
      get_in(state, ["delivery", "channel_mirrors", mirror_key]) == "sent" ->
        true

      is_binary(meeting_id) and meeting_id != "" ->
        get_in(read_state(meeting_id), ["delivery", "channel_mirrors", mirror_key]) == "sent"

      true ->
        false
    end
  end

  defp mark_channel_mirror_sent(meeting_id, mirror_key)
       when is_binary(meeting_id) and meeting_id != "" and is_binary(mirror_key) and
              mirror_key != "" do
    _ =
      Store.update_state_retrying(meeting_id, fn current ->
        current = stringify(current || %{})
        delivery = stringify(current["delivery"] || %{})
        mirrors = stringify(delivery["channel_mirrors"] || %{})

        Map.put(
          current,
          "delivery",
          Map.put(delivery, "channel_mirrors", Map.put(mirrors, mirror_key, "sent"))
        )
      end)

    :ok
  rescue
    _ -> :ok
  end

  defp mark_channel_mirror_sent(_meeting_id, _mirror_key), do: :ok

  # Signal renders plain text without Markdown formatting.
  defp plain_text_for_signal(text) when is_binary(text) do
    text
    |> String.replace(~r/^\#{1,6}\s+/m, "")
    |> String.replace(~r/\*\*([^*\n]+)\*\*/, "\\1")
    |> String.replace(~r/`([^`\n]+)`/, "\\1")
    |> String.trim()
  end

  defp post_to(state, conversation_id, key, content) do
    ref = stringify(state["comma_ref"] || %{})

    CommaChat.post(
      trim(state["group_id"]),
      conversation_id,
      ref["agent_id"],
      key,
      content
    )
  end

  defp status_text(%{"type" => "status", "status" => "error", "reason_code" => code}, lang)
       when code in @outcomes,
       do: {"error", outcome_text(code, lang)}

  defp status_text(%{"type" => "status", "status" => "waiting_room"}, lang),
    do: {"waiting_room", text(:waiting_room, lang)}

  defp status_text(%{"type" => "status", "status" => "in_meeting"}, lang),
    do: {"in_meeting", text(:in_meeting, lang)}

  defp status_text(%{"type" => "status", "status" => "left"}, lang),
    do: {"left", text(:left, lang)}

  defp status_text(%{"type" => "status", "status" => "already_in_meeting"}, lang),
    do: {"already_in_meeting", text(:already_in_meeting, lang)}

  defp status_text(%{"type" => "status", "status" => "error"} = event, lang),
    do: {"error", text({:join_error, first_nonblank([event["message"], event["error"]])}, lang)}

  defp status_text(_event, _lang), do: nil

  # The meeting's own Task cannot join a meeting: only Home chat takes the link.
  defp task_status_text(%{"status" => "error", "reason_code" => code}, _lang, text)
       when code in @outcomes,
       do: text

  defp task_status_text(%{"status" => "error"}, "zh-CN", _text),
    do: "无法加入会议。请在主页聊天重新发送会议链接再试。"

  defp task_status_text(%{"status" => "error"} = event, _lang, _text) do
    case first_nonblank([event["message"], event["error"]]) do
      "" ->
        "Could not join the meeting. Send the link again in Home chat to retry."

      reason ->
        reason = String.trim_trailing(reason, ".")
        "Could not join the meeting: #{reason}. Send the link again in Home chat to retry."
    end
  end

  defp task_status_text(_event, _lang, text), do: text

  defp text(:joining, "zh-CN"), do: "正在以访客身份加入 Google Meet…"
  defp text(:joining, _), do: "Joining the Google Meet as a guest…"
  defp text(:waiting_room, "zh-CN"), do: "等待主持人批准入会。"
  defp text(:waiting_room, _), do: "Waiting for a host to admit me."
  defp text(:in_meeting, "zh-CN"), do: "已加入会议。"
  defp text(:in_meeting, _), do: "Joined the meeting."
  defp text(:left, "zh-CN"), do: "已离开会议，正在生成纪要…"
  defp text(:left, _), do: "Left the meeting. Preparing the notes…"

  defp text(:already_in_meeting, "zh-CN"), do: "机器人已在这场会议中。"
  defp text(:already_in_meeting, _), do: "Already in this meeting."

  # The runtime's reason is English, so the Chinese text leaves it out.
  defp text({:join_error, _reason}, "zh-CN"), do: "无法加入会议。请重新发送会议链接再试。"
  defp text({:join_error, ""}, _), do: "Could not join the meeting. Send the link again to retry."

  defp text({:join_error, reason}, _),
    do: "Could not join the meeting: #{reason}. Send the link again to retry."

  defp outcome_text("admission_denied", "zh-CN"), do: "入会请求被拒绝。"
  defp outcome_text("admission_denied", _), do: "The request to join was denied."
  defp outcome_text("meeting_full", "zh-CN"), do: "会议人数已满，无法加入。"
  defp outcome_text("meeting_full", _), do: "The meeting is full, so I could not join."
  defp outcome_text("removed_from_meeting", "zh-CN"), do: "已被移出会议。"
  defp outcome_text("removed_from_meeting", _), do: "I was removed from the meeting."
  defp outcome_text("admission_timeout", "zh-CN"), do: "等待超时，没有人批准入会。"
  defp outcome_text("admission_timeout", _), do: "Nobody admitted me before the wait ended."
  defp outcome_text("meet-rejected", "zh-CN"), do: "Google Meet 拒绝访客加入。"
  defp outcome_text("meet-rejected", _), do: "Google Meet refused the guest join."
  defp outcome_text(_code, _lang), do: nil

  defp terminal_text(%{"status" => "failed", "watchdog" => %{"reason" => "runtime_lost"}}, lang),
    do:
      if(lang == "zh-CN",
        do: "会议记录不完整：会议进程在结束前丢失，所以没有纪要。",
        else:
          "The meeting record is incomplete: the meeting runtime was lost, so there are no notes."
      )

  defp terminal_text(%{"status" => "failed", "reason_code" => code} = state, lang)
       when code in @outcomes do
    if SalixMeet.Outcome.partial_recording?(state),
      do:
        if(lang == "zh-CN",
          do: "已被移出会议，会议记录不完整，所以没有纪要。",
          else: "I was removed from the meeting. The record is incomplete, so there are no notes."
        ),
      else: outcome_text(code, lang)
  end

  defp terminal_text(%{"status" => "failed"} = state, lang),
    do:
      if(lang == "zh-CN",
        do: "会议处理失败：" <> first_nonblank([state["error"], "未知错误"]),
        else:
          "The meeting could not be processed: " <>
            first_nonblank([state["error"], "unknown error"])
      )

  defp terminal_text(%{"status" => "cancelled"}, "zh-CN"), do: "会议已取消。"
  defp terminal_text(%{"status" => "cancelled"}, _), do: "The meeting was cancelled."

  defp terminal_text(state, lang) do
    summary =
      state
      |> OwnerAttributionSnapshot.current()
      |> OwnerAttributionSnapshot.bound_summary(stringify(state["summary"] || %{}))
      |> stringify()

    title = first_nonblank([summary["title"], state["title"], "Meeting"])
    labels = labels(lang)

    ["### #{labels.notes}#{title}"]
    |> maybe_line(outcome_text(state["reason_code"], lang))
    |> section(labels.key_points, summary["key_points"], &bullet/1)
    |> section(labels.action_items, summary["action_items"], &action_item(&1, labels))
    |> section(labels.decisions, summary["decisions"], &bullet/1)
    |> section(labels.open_questions, summary["open_questions"], &bullet/1)
    |> section(labels.blockers, summary["blockers"], &bullet/1)
    |> Enum.join("\n")
  end

  defp labels("zh-CN"),
    do: %{
      notes: "会议纪要：",
      key_points: "要点",
      action_items: "待办",
      decisions: "决定",
      open_questions: "待解决问题",
      blockers: "阻碍",
      owner: "负责人",
      due: "截止"
    }

  defp labels(_),
    do: %{
      notes: "Meeting notes: ",
      key_points: "Key points",
      action_items: "Action items",
      decisions: "Decisions",
      open_questions: "Open questions",
      blockers: "Blockers",
      owner: "Owner",
      due: "Due"
    }

  defp maybe_line(lines, nil), do: lines
  defp maybe_line(lines, line), do: lines ++ ["", line]

  defp section(lines, label, [_ | _] = values, formatter),
    do: lines ++ ["", "**#{label}**"] ++ Enum.map(values, formatter)

  defp section(lines, _label, _values, _formatter), do: lines

  defp bullet(value) when is_map(value),
    do: "- " <> first_nonblank([value["text"], value["title"], value["description"]])

  defp bullet(value), do: "- " <> trim(value)

  defp action_item(item, labels) when is_map(item) do
    owner = first_nonblank([item["owner"], item["assignee"]])
    due = first_nonblank([item["deadline"], item["due_date"], item["due"]])

    [
      first_nonblank([item["description"], item["text"], item["task"]]),
      if(owner != "", do: "#{labels.owner}: #{owner}"),
      if(due != "", do: "#{labels.due}: #{due}")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
    |> then(&("- " <> &1))
  end

  defp action_item(value, _labels), do: bullet(value)

  defp language(state), do: get_in(stringify(state), ["comma_ref", "language"]) || "en"

  defp caption_language(text, language) do
    han = Regex.scan(~r/\p{Han}/u, trim(text)) |> length()
    latin = Regex.scan(~r/[A-Za-z]/u, @meet_url |> Regex.replace(trim(text), "")) |> length()

    cond do
      han >= 4 and han > latin -> @mandarin
      latin >= 8 -> @english
      language == "zh-CN" -> @mandarin
      true -> @english
    end
  end

  defp first_nonblank(values),
    do:
      Enum.find_value(values, "", fn value ->
        if(trim(value) == "", do: nil, else: trim(value))
      end)

  defp blank_default("", fallback), do: fallback
  defp blank_default(value, _fallback), do: value

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
