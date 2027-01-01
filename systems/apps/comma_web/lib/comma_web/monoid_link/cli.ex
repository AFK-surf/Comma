defmodule CommaWeb.MonoidLink.CLI do
  @moduledoc """
  Wrapper around the pinned `monoid-link-cli-v0.1.40` binary.

  Enforces strict input validation aligned 1-to-1 with `monoid-link-cli-v0.1.40`
  (`room.pion` / `computer.pion` at `db48fb93`). Keeps secrets (`invite`) and
  user/computer payloads (`text`, `content`, `input`) out of process `argv` and
  logs by passing them via an unlinked `0600` stdin fd (`exec 3<"$f"; rm -f "$f";
  exec "$b" "$@" <&3 3<&-`) so the target binary immediately owns the Port's
  exact `:os_pid`.
  """

  require Logger
  require SystemsClock

  @default_allowed_servers ["https://link.monoid.build", "https://monoid.link"]
  @default_server_url "https://link.monoid.build"
  @default_bot_name "Comma"
  @default_wait_timeout_sec 3_600
  @default_wait_admit_sec 10
  @default_command_timeout_ms 30_000
  @default_leave_timeout_ms 12_000
  @default_history_limit 20
  @max_invite_bytes 4_096
  @max_terminal_input_bytes 4_096
  @max_text_bytes 16_384
  @max_message_bytes 32_768
  @max_output_bytes 262_144
  @max_bot_name_graphemes 32
  @max_purpose_graphemes 80
  @max_suggested_name_bytes 128
  @max_desktop_name_bytes 255
  @max_int64 9_223_372_036_854_775_807

  # Exact v0.1.41 rules: room numbers exclude i/l/o/u, length 6..16; anchored with \A...\z.
  @room_number_re ~r/\A[0-9a-hj-kmnp-tv-z]{6,16}\z/
  @computer_ref_re ~r/\A([1-9][0-9]{0,18})\.([A-Za-z0-9_-]{43})\z/
  @suggested_name_re ~r/\A[A-Za-z0-9][A-Za-z0-9_-]*\.txt\z/
  @windows_reserved_names ~w(con prn aux nul conin$ conout$ clock$)
  @windows_numbered_device_re ~r/\A(?:com|lpt)(?:[0-9]|¹|²|³)\z/u
  @forbidden_stem_chars ".<>:\"/\\|?*．。｡․﹒／＼⁄∕∖⧵﹨"
  @hidden_format_char_re ~r/[\x{00AD}\x{034F}\x{061C}\x{180E}\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2060}-\x{206F}\x{FEFF}]/u
  @control_char_re ~r/[\x00-\x1F\x7F-\x9F]/u
  @whitespace_or_control_re ~r/[\s\x00-\x1F\x7F]/u

  # Computer actions supported by monoid-link-cli-v0.1.41 (desktop + legacy terminal/text).
  @supported_computer_actions ~w(
    list read read_text create append replace program
    screen terminal_screen interrupt terminal_interrupt
    terminal enter save save_text copy copy_text
  )

  @desktop_actions ~w(list read create append replace program screen terminal_screen interrupt terminal_interrupt)
  @terminal_actions ~w(terminal enter screen terminal_screen interrupt terminal_interrupt)
  @text_actions ~w(read read_text save save_text copy copy_text)
  @open_terminal_only_actions ~w(screen terminal_screen interrupt terminal_interrupt)
  @meeting_kinds ~w(transcript started ended minutes_request)

  @callback join(String.t(), String.t(), String.t(), String.t(), keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback open_wait(String.t(), String.t(), String.t(), keyword()) ::
              {:ok, term()} | {:error, term()}
  @callback close_wait(term()) :: :ok
  @callback send_message(String.t(), String.t(), String.t(), String.t(), keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback history(String.t(), String.t(), String.t(), pos_integer(), keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback status(String.t(), String.t(), String.t(), keyword()) ::
              {:ok, map()} | {:error, term()}
  @callback meeting_ticket(String.t(), String.t(), String.t(), keyword()) ::
              {:ok, map()} | {:error, :no_active_meeting | term()}
  @callback leave(String.t(), String.t(), String.t(), keyword()) ::
              :ok | {:error, term()}
  @callback computer(String.t(), String.t(), String.t(), String.t(), map(), keyword()) ::
              {:ok, map()} | {:error, term()}

  @spec default_server_url() :: String.t()
  def default_server_url, do: @default_server_url

  @spec default_bot_name() :: String.t()
  def default_bot_name, do: @default_bot_name

  @spec default_leave_timeout_ms() :: pos_integer()
  def default_leave_timeout_ms, do: @default_leave_timeout_ms

  @spec supported_computer_actions() :: [String.t()]
  def supported_computer_actions, do: @supported_computer_actions

  @spec executable() :: {:ok, String.t()} | {:error, :missing_binary}
  def executable do
    path =
      case SystemsRuntime.get_env(:comma_web, :monoid_link_bin) do
        override when is_binary(override) and override != "" ->
          override

        _ ->
          case :code.priv_dir(:comma_web) do
            {:error, _} -> ""
            dir -> Path.join(to_string(dir), "monoid-link")
          end
      end

    if path != "" and File.regular?(path) do
      {:ok, path}
    else
      {:error, :missing_binary}
    end
  end

  # ---- validators ----

  @spec validate_server_url(term()) :: {:ok, String.t()} | {:error, :invalid_server_url}
  def validate_server_url(nil), do: {:ok, @default_server_url}
  def validate_server_url(""), do: {:ok, @default_server_url}

  def validate_server_url(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    with {:ok, origin} <- normalize_origin(trimmed),
         true <- origin in allowed_servers() do
      {:ok, origin}
    else
      _ -> {:error, :invalid_server_url}
    end
  end

  def validate_server_url(_), do: {:error, :invalid_server_url}

  @spec allowed_servers() :: [String.t()]
  def allowed_servers do
    extra =
      :comma_web
      |> SystemsRuntime.get_env(:monoid_link_allowed_servers, [])
      |> List.wrap()
      |> Enum.flat_map(fn entry ->
        case normalize_origin(to_string(entry)) do
          {:ok, origin} -> [origin]
          :error -> []
        end
      end)

    Enum.uniq(@default_allowed_servers ++ extra)
  end

  defp normalize_origin(url) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme not in ["https", "http"] -> :error
      not is_binary(uri.host) or uri.host == "" -> :error
      not is_nil(uri.userinfo) -> :error
      not is_nil(uri.query) -> :error
      not is_nil(uri.fragment) -> :error
      uri.path not in [nil, "", "/"] -> :error
      true -> format_origin(uri.scheme, String.downcase(uri.host), uri.port)
    end
  end

  defp format_origin("https", host, port) when port in [nil, 443],
    do: {:ok, "https://#{host}"}

  defp format_origin("http", host, port) when port in [nil, 80],
    do: {:ok, "http://#{host}"}

  defp format_origin(scheme, host, port) when is_integer(port) and port > 0 and port <= 65_535,
    do: {:ok, "#{scheme}://#{host}:#{port}"}

  defp format_origin(_scheme, _host, _port), do: :error

  @spec validate_invite(term()) :: {:ok, String.t()} | {:error, :invalid_invite}
  def validate_invite(raw) when is_binary(raw) do
    cond do
      byte_size(raw) == 0 or byte_size(raw) > @max_invite_bytes ->
        {:error, :invalid_invite}

      not String.starts_with?(raw, ["mlk1_", "mlk2_", "mlk3_"]) ->
        {:error, :invalid_invite}

      Regex.match?(@whitespace_or_control_re, raw) ->
        {:error, :invalid_invite}

      byte_size(raw) <= 5 ->
        {:error, :invalid_invite}

      true ->
        {:ok, raw}
    end
  end

  def validate_invite(_), do: {:error, :invalid_invite}

  @spec validate_room_number(term()) :: {:ok, String.t()} | {:error, :invalid_room_number}
  def validate_room_number(raw) when is_binary(raw) do
    if Regex.match?(@room_number_re, raw),
      do: {:ok, raw},
      else: {:error, :invalid_room_number}
  end

  def validate_room_number(_), do: {:error, :invalid_room_number}

  @spec validate_ref(term()) :: {:ok, String.t()} | {:error, :invalid_ref}
  def validate_ref(raw) when is_binary(raw) do
    stripped =
      case raw do
        "u" <> rest -> rest
        other -> other
      end

    with [_, seq_str, hash_b64] <- Regex.run(@computer_ref_re, stripped),
         {seq, ""} <- Integer.parse(seq_str),
         true <- seq >= 1 and seq <= @max_int64,
         {:ok, hash_bytes} <- Base.url_decode64(hash_b64, padding: false),
         true <-
           byte_size(hash_bytes) == 32 and hash_bytes != <<0::256>> and
             Base.url_encode64(hash_bytes, padding: false) == hash_b64 do
      {:ok, stripped}
    else
      _ -> {:error, :invalid_ref}
    end
  end

  def validate_ref(_), do: {:error, :invalid_ref}

  @spec validate_bot_name(term()) :: {:ok, String.t()} | {:error, :invalid_bot_name}
  def validate_bot_name(nil), do: {:ok, @default_bot_name}

  def validate_bot_name(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        {:ok, @default_bot_name}

      String.length(trimmed) > @max_bot_name_graphemes ->
        {:error, :invalid_bot_name}

      Regex.match?(@control_char_re, trimmed) ->
        {:error, :invalid_bot_name}

      String.starts_with?(trimmed, ["-", "mlk1_", "mlk2_", "mlk3_"]) ->
        {:error, :invalid_bot_name}

      true ->
        {:ok, trimmed}
    end
  end

  def validate_bot_name(_), do: {:error, :invalid_bot_name}

  @spec validate_suggested_name(term()) :: {:ok, String.t()} | {:error, :invalid_suggested_name}
  def validate_suggested_name(raw) when is_binary(raw) do
    cond do
      raw == "" or byte_size(raw) > @max_suggested_name_bytes ->
        {:error, :invalid_suggested_name}

      Regex.match?(@control_char_re, raw) ->
        {:error, :invalid_suggested_name}

      String.contains?(raw, ["/", "\\", ".."]) ->
        {:error, :invalid_suggested_name}

      not Regex.match?(@suggested_name_re, raw) ->
        {:error, :invalid_suggested_name}

      true ->
        {:ok, raw}
    end
  end

  def validate_suggested_name(_), do: {:error, :invalid_suggested_name}

  @spec validate_desktop_name(term()) :: {:ok, String.t()} | {:error, :invalid_name}
  def validate_desktop_name(raw) when is_binary(raw) do
    cond do
      not String.valid?(raw) ->
        {:error, :invalid_name}

      byte_size(raw) == 0 or byte_size(raw) > @max_desktop_name_bytes ->
        {:error, :invalid_name}

      not String.ends_with?(raw, ".txt") ->
        {:error, :invalid_name}

      Regex.match?(@control_char_re, raw) or Regex.match?(@hidden_format_char_re, raw) ->
        {:error, :invalid_name}

      true ->
        stem = binary_part(raw, 0, byte_size(raw) - 4)

        cond do
          stem == "" ->
            {:error, :invalid_name}

          String.trim(stem) != stem ->
            {:error, :invalid_name}

          String.starts_with?(stem, "-") ->
            {:error, :invalid_name}

          contains_forbidden_stem_char?(stem) ->
            {:error, :invalid_name}

          windows_reserved_name?(stem) ->
            {:error, :invalid_name}

          true ->
            {:ok, raw}
        end
    end
  end

  def validate_desktop_name(_), do: {:error, :invalid_name}

  defp contains_forbidden_stem_char?(stem) do
    @forbidden_stem_chars
    |> String.codepoints()
    |> Enum.any?(&String.contains?(stem, &1))
  end

  defp windows_reserved_name?(stem) do
    lower = ascii_downcase(stem)
    lower in @windows_reserved_names or Regex.match?(@windows_numbered_device_re, lower)
  end

  defp ascii_downcase(str) do
    for <<c <- str>>, into: <<>> do
      if c >= ?A and c <= ?Z, do: <<c + 32>>, else: <<c>>
    end
  end

  @spec validate_purpose(term()) :: {:ok, String.t()} | {:error, :invalid_purpose}
  def validate_purpose(raw) when is_binary(raw) do
    cond do
      not String.valid?(raw) ->
        {:error, :invalid_purpose}

      Regex.match?(@control_char_re, raw) ->
        {:error, :invalid_purpose}

      String.contains?(raw, ["\"", "'"]) ->
        {:error, :invalid_purpose}

      true ->
        trimmed = String.trim(raw)

        cond do
          trimmed == "" ->
            {:error, :invalid_purpose}

          String.length(trimmed) > @max_purpose_graphemes ->
            {:error, :invalid_purpose}

          String.starts_with?(trimmed, "-") ->
            {:error, :invalid_purpose}

          true ->
            {:ok, trimmed}
        end
    end
  end

  def validate_purpose(_), do: {:error, :invalid_purpose}

  @doc """
  Normalizes an offer's `kind` into `"desktop"`, `"terminal"`, or `"text"`.

  * Explicit `"desktop"`, `"terminal"`, or `"text"` is preserved.
  * Legacy offer with `shell` and no `kind` (or legacy `mode: "shell"`) -> `"terminal"`.
  * Legacy offer without `kind` or `shell` -> `"text"`.
  """
  @spec normalize_offer_kind(map()) :: String.t()
  def normalize_offer_kind(entry) when is_map(entry) do
    kind = entry["kind"] || entry[:kind]
    shell = entry["shell"] || entry[:shell]
    mode = entry["mode"] || entry[:mode]

    cond do
      is_binary(kind) and kind in ["desktop", "terminal", "text"] ->
        kind

      is_binary(shell) and String.trim(shell) != "" ->
        "terminal"

      mode == "shell" ->
        "terminal"

      is_binary(mode) and mode in ["desktop", "terminal", "text"] ->
        mode

      true ->
        "text"
    end
  end

  def normalize_offer_kind(_), do: "text"

  @doc """
  Normalizes a computer offer entry from `status --computer`, `join`, or `wait`,
  preserving `kind`, `shell`, `open`, and `yours`.
  """
  @spec normalize_offer(map(), keyword()) :: {:ok, map()} | {:error, :invalid_ref}
  def normalize_offer(entry, opts \\ [])

  def normalize_offer(entry, opts) when is_map(entry) do
    raw_ref = entry["ref"] || entry[:ref]

    with {:ok, ref} <- validate_ref(raw_ref) do
      fallback_sender = Keyword.get(opts, :sender)
      fallback_yours = Keyword.get(opts, :yours)

      active =
        case entry do
          %{"active" => false} -> false
          %{active: false} -> false
          _ -> true
        end

      open =
        case entry do
          %{"open" => v} when is_boolean(v) -> v
          %{open: v} when is_boolean(v) -> v
          _ -> nil
        end

      yours =
        case entry do
          %{"yours" => v} when is_boolean(v) -> v
          %{yours: v} when is_boolean(v) -> v
          _ -> if(is_boolean(fallback_yours), do: fallback_yours, else: nil)
        end

      shell =
        case entry["shell"] || entry[:shell] do
          s when is_binary(s) and s != "" -> s
          _ -> nil
        end

      sender = entry["sender"] || entry[:sender] || entry["who"] || entry[:who] || fallback_sender

      {:ok,
       %{
         ref: ref,
         sender: sender,
         yours: yours,
         mode: entry["mode"] || entry[:mode],
         kind: normalize_offer_kind(entry),
         shell: shell,
         usage: entry["usage"] || entry[:usage],
         expires_at_ms: entry["expires_at_ms"] || entry[:expires_at_ms],
         open: open,
         capabilities: List.wrap(entry["capabilities"] || entry[:capabilities]),
         active: active
       }}
    end
  end

  def normalize_offer(_, _opts), do: {:error, :invalid_ref}

  @doc """
  Checks whether `action_spec` is allowed for the normalized `offer` (`kind` and `open`).
  """
  @spec check_offer_action(map(), map()) ::
          :ok
          | {:error, :invalid_action | :invalid_name | :terminal_not_open | :unsupported_action}
  def check_offer_action(offer, action_spec) when is_map(offer) and is_map(action_spec) do
    action = fetch_optional(action_spec, [{"action", :action}])

    if not is_binary(action) do
      {:error, :invalid_action}
    else
      kind = normalize_offer_kind(offer)

      case kind do
        "desktop" ->
          cond do
            action not in @desktop_actions ->
              {:error, :unsupported_action}

            action == "read" ->
              case validate_desktop_name(fetch_optional(action_spec, [{"name", :name}])) do
                {:ok, _} -> :ok
                {:error, _} -> {:error, :invalid_name}
              end

            action in @open_terminal_only_actions and offer[:open] != true and
                offer["open"] != true ->
              {:error, :terminal_not_open}

            true ->
              :ok
          end

        "terminal" ->
          if action in @terminal_actions,
            do: :ok,
            else: {:error, :unsupported_action}

        "text" ->
          cond do
            action not in @text_actions ->
              {:error, :unsupported_action}

            action == "read" and not is_nil(fetch_optional(action_spec, [{"name", :name}])) ->
              {:error, :invalid_action}

            true ->
              :ok
          end

        _ ->
          {:error, :unsupported_action}
      end
    end
  end

  @doc """
  Validates and normalizes a structured `meeting` payload attached to a message.
  Returns `{:error, :invalid_meeting}` for non-map or malformed payloads.
  """
  @spec normalize_meeting(term()) :: {:ok, map()} | {:error, :invalid_meeting}
  def normalize_meeting(%{"kind" => kind, "call_id" => call_id} = meeting)
      when kind in @meeting_kinds and is_binary(call_id) do
    trimmed_call_id = String.trim(call_id)

    if trimmed_call_id == "" do
      {:error, :invalid_meeting}
    else
      case kind do
        "transcript" ->
          normalize_transcript_meeting(trimmed_call_id, meeting)

        _ ->
          base = %{"kind" => kind, "call_id" => trimmed_call_id}

          base =
            case meeting["ai_transcribing"] do
              b when is_boolean(b) -> Map.put(base, "ai_transcribing", b)
              _ -> base
            end

          base =
            case meeting["duration_sec"] do
              d when (is_integer(d) or is_float(d)) and d >= 0 -> Map.put(base, "duration_sec", d)
              _ -> base
            end

          {:ok, base}
      end
    end
  end

  def normalize_meeting(_), do: {:error, :invalid_meeting}

  defp normalize_transcript_meeting(call_id, meeting) do
    case meeting["words"] do
      words when is_binary(words) ->
        base = %{
          "kind" => "transcript",
          "call_id" => call_id,
          "words" => words
        }

        base =
          case meeting["seq"] do
            s when is_integer(s) and s >= 0 -> Map.put(base, "seq", s)
            _ -> base
          end

        base =
          case meeting["start_ms"] do
            ms when is_integer(ms) and ms >= 0 -> Map.put(base, "start_ms", ms)
            _ -> base
          end

        base =
          case meeting["end_ms"] do
            ms when is_integer(ms) and ms >= 0 -> Map.put(base, "end_ms", ms)
            _ -> base
          end

        base =
          case meeting["speaker"] do
            sp when is_binary(sp) -> Map.put(base, "speaker", sp)
            _ -> base
          end

        {:ok, base}

      _ ->
        {:error, :invalid_meeting}
    end
  end

  @doc """
  Decodes a JSON line from `room wait --follow` and normalizes embedded computer
  offer metadata (`kind`, `shell`, `open`, `yours`) and structured `meeting` events.
  """
  @spec decode_wait_line(String.t()) :: {:ok, map()} | {:error, :invalid_cli_output}
  def decode_wait_line(line) when is_binary(line) do
    case decode_cli_json(line) do
      {:ok, payload} -> {:ok, normalize_wait_payload(payload)}
      {:error, _} = err -> err
    end
  end

  defp normalize_wait_payload(payload) when is_map(payload) do
    payload
    |> normalize_computer_payload()
    |> normalize_messages_meetings()
  end

  defp normalize_computer_payload(payload) when is_map(payload) do
    payload
    |> normalize_offer_list_key("computers")
    |> normalize_offer_list_key("computer_offers")
    |> normalize_messages_offers()
  end

  defp normalize_messages_meetings(%{"messages" => messages} = payload) when is_list(messages) do
    Map.put(payload, "messages", Enum.map(messages, &normalize_message_meeting/1))
  end

  defp normalize_messages_meetings(payload) when is_map(payload) do
    normalize_message_meeting(payload)
  end

  defp normalize_message_meeting(msg) when is_map(msg) do
    case Map.fetch(msg, "meeting") do
      :error ->
        msg

      {:ok, raw_meeting} ->
        case normalize_meeting(raw_meeting) do
          {:ok, normalized} -> Map.put(msg, "meeting", normalized)
          {:error, :invalid_meeting} -> Map.delete(msg, "meeting")
        end
    end
  end

  defp normalize_message_meeting(other), do: other

  defp normalize_offer_list_key(payload, key) do
    case Map.get(payload, key) do
      list when is_list(list) ->
        normalized =
          Enum.map(list, fn entry ->
            case normalize_offer(entry) do
              {:ok, offer} -> offer_to_json_map(entry, offer)
              {:error, _} -> entry
            end
          end)

        Map.put(payload, key, normalized)

      _ ->
        payload
    end
  end

  defp normalize_messages_offers(%{"messages" => messages} = payload) when is_list(messages) do
    normalized =
      Enum.map(messages, fn
        %{"sig_verified" => true, "computer" => %{"type" => "offer"} = comp} = msg ->
          speaker_sender = get_in(msg, ["speaker", "who"]) || msg["who"]

          speaker_yours =
            case get_in(msg, ["speaker", "yours"]) do
              v when is_boolean(v) -> v
              _ -> if(is_boolean(msg["yours"]), do: msg["yours"], else: nil)
            end

          case normalize_offer(comp, sender: speaker_sender, yours: speaker_yours) do
            {:ok, offer} -> Map.put(msg, "computer", offer_to_json_map(comp, offer))
            {:error, _} -> msg
          end

        other ->
          other
      end)

    Map.put(payload, "messages", normalized)
  end

  defp normalize_messages_offers(payload), do: payload

  defp offer_to_json_map(raw, offer) do
    raw
    |> Map.put("ref", offer.ref)
    |> Map.put("kind", offer.kind)
    |> Map.put("shell", offer.shell)
    |> Map.put("open", offer.open)
    |> Map.put("yours", offer.yours)
    |> maybe_put_non_nil("sender", offer.sender)
    |> maybe_put_non_nil("expires_at_ms", offer.expires_at_ms)
    |> maybe_put_non_nil("usage", offer.usage)
  end

  defp maybe_put_non_nil(map, _key, nil), do: map
  defp maybe_put_non_nil(map, key, val), do: Map.put(map, key, val)

  defp fetch_optional(map, key_pairs) when is_map(map) do
    Enum.find_value(key_pairs, fn {str_key, atom_key} ->
      cond do
        Map.has_key?(map, str_key) -> Map.get(map, str_key)
        Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
        true -> nil
      end
    end)
  end

  defp fetch_optional_with_presence(map, key_pairs) when is_map(map) do
    Enum.reduce_while(key_pairs, :missing, fn {str_key, atom_key}, _acc ->
      cond do
        Map.has_key?(map, str_key) -> {:halt, {:ok, Map.get(map, str_key)}}
        Map.has_key?(map, atom_key) -> {:halt, {:ok, Map.get(map, atom_key)}}
        true -> {:cont, :missing}
      end
    end)
  end

  @doc false
  def build_args(command, server_url, home_dir, params \\ %{}) do
    base = ["--home", home_dir, "--server", server_url, "--json"]

    case command do
      :join ->
        wait_admit = clamp_wait_admit(params[:wait_admit_sec])

        {:ok,
         base ++
           [
             "room",
             "join",
             "--name",
             params.bot_name,
             "--wait-admit",
             Integer.to_string(wait_admit)
           ], params.invite <> "\n"}

      :wait ->
        timeout = params[:timeout_sec] || @default_wait_timeout_sec

        {:ok,
         base ++
           [
             "room",
             "wait",
             params.room_number,
             "--timeout",
             Integer.to_string(timeout),
             "--follow"
           ], nil}

      :send ->
        {:ok, base ++ ["room", "send", params.room_number, "-"], params.text}

      :history ->
        limit = params[:limit] || @default_history_limit

        {:ok,
         base ++ ["room", "history", params.room_number, "--limit", Integer.to_string(limit)],
         nil}

      :status ->
        {:ok, base ++ ["room", "status", params.room_number, "--computer"], nil}

      :meeting_ticket ->
        extra =
          case params[:name] do
            label when is_binary(label) and label != "" -> ["--name", label]
            _ -> []
          end

        {:ok, base ++ ["room", "meeting-ticket", params.room_number] ++ extra, nil}

      :leave ->
        {:ok, base ++ ["room", "leave", params.room_number, "--wipe"], nil}

      :computer ->
        build_computer_args(base, params.room_number, params.ref, params.action_spec)
    end
  end

  defp clamp_wait_admit(sec) when is_integer(sec) and sec >= 1, do: min(sec, 30)
  defp clamp_wait_admit(_), do: @default_wait_admit_sec

  defp build_computer_args(base, room_number, ref, action_spec) when is_map(action_spec) do
    raw_action = action_spec["action"] || action_spec[:action]

    if not is_binary(raw_action) do
      {:error, :invalid_action}
    else
      prefix = base ++ ["computer", room_number, ref]

      case raw_action do
        "list" ->
          {:ok, prefix ++ ["list"], nil}

        "create" ->
          name_raw = fetch_optional(action_spec, [{"name", :name}])
          text = fetch_optional(action_spec, [{"text", :text}, {"content", :content}])

          with {:ok, name} <- validate_desktop_name(name_raw),
               true <-
                 is_binary(text) and String.valid?(text) and byte_size(text) > 0 and
                   byte_size(text) <= @max_text_bytes do
            {:ok, prefix ++ ["create", name, "-"], text}
          else
            false -> {:error, :invalid_text}
            {:error, _} = err -> err
          end

        "append" ->
          name_raw = fetch_optional(action_spec, [{"name", :name}])
          text = fetch_optional(action_spec, [{"text", :text}, {"content", :content}])

          with {:ok, name} <- validate_desktop_name(name_raw),
               true <-
                 is_binary(text) and String.valid?(text) and byte_size(text) > 0 and
                   byte_size(text) <= @max_text_bytes do
            {:ok, prefix ++ ["append", name, "-"], text}
          else
            false -> {:error, :invalid_text}
            {:error, _} = err -> err
          end

        "replace" ->
          name_raw = fetch_optional(action_spec, [{"name", :name}])
          old = fetch_optional(action_spec, [{"old", :old}])

          text_res =
            fetch_optional_with_presence(action_spec, [{"text", :text}, {"content", :content}])

          with {:ok, name} <- validate_desktop_name(name_raw),
               true <- is_binary(old) and String.valid?(old) and byte_size(old) > 0,
               {:ok, text} <- text_res,
               true <-
                 is_binary(text) and String.valid?(text) and old != text and
                   byte_size(old) + byte_size(text) <= @max_text_bytes do
            payload = Jason.encode!(%{"old" => old, "text" => text})
            {:ok, prefix ++ ["replace", name, "-"], payload}
          else
            :missing -> {:error, :invalid_text}
            false -> {:error, :invalid_replace}
            {:error, _} = err -> err
          end

        "program" ->
          purpose_raw = fetch_optional(action_spec, [{"purpose", :purpose}])
          input = fetch_optional(action_spec, [{"text", :text}, {"input", :input}])

          with {:ok, purpose} <- validate_purpose(purpose_raw),
               true <-
                 is_binary(input) and String.valid?(input) and byte_size(input) > 0 and
                   byte_size(input) <= @max_terminal_input_bytes do
            {:ok, prefix ++ ["program", purpose, "-"], input}
          else
            false -> {:error, :invalid_input}
            {:error, _} = err -> err
          end

        "terminal" ->
          input = fetch_optional(action_spec, [{"input", :input}])

          if is_binary(input) and byte_size(input) <= @max_terminal_input_bytes do
            {:ok, prefix ++ ["terminal", "-"], input}
          else
            {:error, :invalid_input}
          end

        act when act in ["screen", "terminal_screen"] ->
          {:ok, prefix ++ ["screen"], nil}

        "enter" ->
          {:ok, prefix ++ ["enter"], nil}

        act when act in ["interrupt", "terminal_interrupt"] ->
          {:ok, prefix ++ ["interrupt"], nil}

        "read" ->
          case fetch_optional(action_spec, [{"name", :name}]) do
            nil ->
              {:ok, prefix ++ ["read"], nil}

            name_raw ->
              with {:ok, name} <- validate_desktop_name(name_raw) do
                {:ok, prefix ++ ["read", name], nil}
              end
          end

        "read_text" ->
          {:ok, prefix ++ ["read"], nil}

        act when act in ["save", "save_text"] ->
          content = fetch_optional(action_spec, [{"content", :content}])
          suggested = fetch_optional(action_spec, [{"suggested_name", :suggested_name}])

          with {:ok, name} <- validate_suggested_name(suggested),
               true <- is_binary(content) and byte_size(content) <= @max_text_bytes do
            {:ok, prefix ++ ["save", name, "-"], content}
          else
            false -> {:error, :invalid_content}
            {:error, _} = err -> err
          end

        act when act in ["copy", "copy_text"] ->
          content = fetch_optional(action_spec, [{"content", :content}])

          if is_binary(content) and byte_size(content) <= @max_text_bytes do
            {:ok, prefix ++ ["copy", "-"], content}
          else
            {:error, :invalid_content}
          end

        _other ->
          {:error, :unsupported_action}
      end
    end
  end

  # ---- behaviour implementation (real binary) ----

  @spec join(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def join(server_url, home_dir, invite, bot_name, opts \\ []) do
    wait_admit_sec = Keyword.get(opts, :wait_admit_sec, @default_wait_admit_sec)

    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_invite} <- validate_invite(invite),
         {:ok, valid_name} <- validate_bot_name(bot_name),
         {:ok, args, stdin} <-
           build_args(:join, server, home_dir, %{
             invite: valid_invite,
             bot_name: valid_name,
             wait_admit_sec: wait_admit_sec
           }) do
      run_json(home_dir, args, stdin, opts)
    end
  end

  @spec open_wait(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, port()} | {:error, term()}
  def open_wait(server_url, home_dir, room_number, opts \\ []) do
    timeout_sec = Keyword.get(opts, :timeout_sec, @default_wait_timeout_sec)

    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_room} <- validate_room_number(room_number),
         {:ok, bin} <- executable(),
         {:ok, args, nil} <-
           build_args(:wait, server, home_dir, %{
             room_number: valid_room,
             timeout_sec: timeout_sec
           }) do
      port =
        :erlang.open_port({:spawn_executable, bin}, [
          :binary,
          :exit_status,
          {:line, 65_536},
          {:args, args},
          {:env, cli_env()}
        ])

      {:ok, port}
    end
  rescue
    exception ->
      Logger.warning("monoid_link_wait_open_failed kind=#{inspect(exception.__struct__)}")
      {:error, :wait_open_failed}
  end

  @spec close_wait(term()) :: :ok
  def close_wait(port) when is_port(port) do
    os_pid =
      case :erlang.port_info(port, :os_pid) do
        {:os_pid, pid} when is_integer(pid) and pid > 1 -> pid
        _ -> nil
      end

    try do
      if Port.info(port), do: Port.close(port)
    rescue
      _ -> :ok
    end

    maybe_terminate_os_pid(os_pid)
    :ok
  end

  def close_wait(_handle), do: :ok

  defp maybe_terminate_os_pid(os_pid) when is_integer(os_pid) and os_pid > 1 do
    pid_str = Integer.to_string(os_pid)

    if pid_alive?(pid_str) do
      _ = System.cmd("kill", ["-TERM", pid_str], stderr_to_stdout: true)
      wait_exit_or_kill(pid_str, 4)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp maybe_terminate_os_pid(_), do: :ok

  defp wait_exit_or_kill(pid_str, 0) do
    if pid_alive?(pid_str) do
      _ = System.cmd("kill", ["-KILL", pid_str], stderr_to_stdout: true)
    end

    :ok
  end

  defp wait_exit_or_kill(pid_str, attempts) do
    if pid_alive?(pid_str) do
      wait_ref = SystemsRuntime.Proc.make_ref()

      SystemsClock.vreceive do
        {:os_pid_poll, ^wait_ref} -> :ok
      after
        50 -> wait_exit_or_kill(pid_str, attempts - 1)
      end
    else
      :ok
    end
  end

  defp pid_alive?(pid_str) do
    match?({_, 0}, System.cmd("kill", ["-0", pid_str], stderr_to_stdout: true))
  end

  @spec send_message(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def send_message(server_url, home_dir, room_number, text, opts \\ []) do
    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_room} <- validate_room_number(room_number),
         true <- is_binary(text) and byte_size(text) > 0 and byte_size(text) <= @max_message_bytes,
         {:ok, args, stdin} <-
           build_args(:send, server, home_dir, %{room_number: valid_room, text: text}) do
      run_json(home_dir, args, stdin, opts)
    else
      false -> {:error, :invalid_message}
      {:error, _} = err -> err
    end
  end

  @spec history(String.t(), String.t(), String.t(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def history(server_url, home_dir, room_number, limit \\ @default_history_limit, opts \\ []) do
    clamped =
      if is_integer(limit) and limit > 0, do: min(limit, 100), else: @default_history_limit

    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_room} <- validate_room_number(room_number),
         {:ok, args, nil} <-
           build_args(:history, server, home_dir, %{room_number: valid_room, limit: clamped}),
         {:ok, payload} <- run_json(home_dir, args, nil, opts) do
      {:ok, normalize_messages_meetings(payload)}
    end
  end

  @spec status(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def status(server_url, home_dir, room_number, opts \\ []) do
    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_room} <- validate_room_number(room_number),
         {:ok, args, nil} <- build_args(:status, server, home_dir, %{room_number: valid_room}),
         {:ok, payload} <- run_json(home_dir, args, nil, opts) do
      {:ok, normalize_computer_payload(payload)}
    end
  end

  @doc """
  Requests a short-lived `monoid.stream` meeting ticket via
  `monoid-link room meeting-ticket <room_number> [--name <label>] --json`.

  Distinguishes `{:ok, ticket_map}`, `{:error, :no_active_meeting}`, and other
  errors cleanly.
  """
  @spec meeting_ticket(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :no_active_meeting | term()}
  def meeting_ticket(server_url, home_dir, room_number, opts \\ []) do
    raw_name = Keyword.get(opts, :name)

    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_room} <- validate_room_number(room_number),
         {:ok, valid_name} <- validate_optional_meeting_name(raw_name),
         {:ok, args, nil} <-
           build_args(:meeting_ticket, server, home_dir, %{
             room_number: valid_room,
             name: valid_name
           }) do
      case run_json(home_dir, args, nil, opts) do
        {:ok, %{"ok" => true, "ticket" => ticket} = payload}
        when is_binary(ticket) and ticket != "" ->
          {:ok, normalize_meeting_ticket(payload)}

        {:ok, %{"ok" => false, "error" => "no_active_meeting"}} ->
          {:error, :no_active_meeting}

        {:ok, %{"ok" => false, "error" => code}} when is_binary(code) and code != "" ->
          {:error, {:meeting_ticket_failed, code}}

        {:ok, %{"ok" => false}} ->
          {:error, {:meeting_ticket_failed, "invalid_response"}}

        {:ok, _other} ->
          {:error, :invalid_cli_output}

        {:error, {:cli_error, "no_active_meeting", _status, _req_id}} ->
          {:error, :no_active_meeting}

        {:error, {:cli_error, "no_active_meeting", _status}} ->
          {:error, :no_active_meeting}

        {:error, _reason} = err ->
          err
      end
    end
  end

  defp validate_optional_meeting_name(nil), do: {:ok, nil}

  defp validate_optional_meeting_name(raw) when is_binary(raw) do
    if String.trim(raw) == "", do: {:ok, nil}, else: validate_bot_name(raw)
  end

  defp validate_optional_meeting_name(_), do: {:error, :invalid_bot_name}

  defp normalize_meeting_ticket(payload) do
    %{
      "call_id" => payload["call_id"],
      "stream_room_id" => payload["stream_room_id"],
      "ticket" => payload["ticket"],
      "exp_utc_s" => payload["exp_utc_s"],
      "participant_id" => payload["participant_id"],
      "candidate_pops" => List.wrap(payload["candidate_pops"])
    }
    |> Enum.reject(fn {k, v} -> k != "candidate_pops" and is_nil(v) end)
    |> Map.new()
  end

  @spec leave(String.t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, :timeout | :leave_failed | term()}
  def leave(server_url, home_dir, room_number, opts \\ []) do
    leave_opts = Keyword.put_new(opts, :timeout_ms, @default_leave_timeout_ms)

    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_room} <- validate_room_number(room_number),
         {:ok, args, nil} <- build_args(:leave, server, home_dir, %{room_number: valid_room}) do
      case run_json(home_dir, args, nil, leave_opts) do
        {:ok, %{"ok" => false, "code" => "already_running"}} -> {:error, :timeout}
        {:ok, %{"ok" => false}} -> {:error, :leave_failed}
        {:ok, _} -> :ok
        {:error, :timeout} -> {:error, :timeout}
        {:error, {:cli_error, "already_running", _status, _req_id}} -> {:error, :timeout}
        {:error, {:cli_error, "already_running", _status}} -> {:error, :timeout}
        {:error, _other} -> {:error, :leave_failed}
      end
    end
  end

  @spec computer(String.t(), String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def computer(server_url, home_dir, room_number, ref, action_spec, opts \\ []) do
    with {:ok, server} <- validate_server_url(server_url),
         {:ok, valid_room} <- validate_room_number(room_number),
         {:ok, valid_ref} <- validate_ref(ref),
         {:ok, args, stdin} <-
           build_args(:computer, server, home_dir, %{
             room_number: valid_room,
             ref: valid_ref,
             action_spec: action_spec
           }) do
      run_json(home_dir, args, stdin, opts)
    end
  end

  # ---- port execution (single-process exec, unlinked 0600 stdin fd, zero secrets in argv) ----

  defp run_json(home_dir, args, stdin, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_command_timeout_ms)

    with {:ok, bin} <- executable(),
         {:ok, raw} <- run_port(home_dir, bin, args, stdin, timeout_ms) do
      decode_cli_json(raw)
    end
  end

  defp run_port(home_dir, bin, args, stdin, timeout_ms) when is_binary(stdin) do
    with shell when is_binary(shell) <- System.find_executable("sh"),
         {:ok, tmp_file} <- write_private_stdin(home_dir, stdin) do
      # Open stdin fd 3, immediately unlink the 0600 file, and exec the target
      # binary so it owns the Port's exact :os_pid from start to finish.
      sh_args =
        ["-c", ~S(f=$1 b=$2; shift 2; exec 3<"$f"; rm -f "$f"; exec "$b" "$@" <&3 3<&-), "sh"] ++
          [tmp_file, bin] ++ args

      port =
        :erlang.open_port({:spawn_executable, shell}, [
          :binary,
          :exit_status,
          {:args, sh_args},
          {:env, cli_env()}
        ])

      try do
        collect_output(port, SystemsClock.monotonic_time(:millisecond) + timeout_ms, "")
      after
        close_wait(port)
        _ = File.rm(tmp_file)
      end
    else
      nil -> {:error, :shell_unavailable}
      {:error, _} = err -> err
    end
  end

  defp run_port(_home_dir, bin, args, nil, timeout_ms) do
    port =
      :erlang.open_port({:spawn_executable, bin}, [
        :binary,
        :exit_status,
        {:args, args},
        {:env, cli_env()}
      ])

    try do
      collect_output(port, SystemsClock.monotonic_time(:millisecond) + timeout_ms, "")
    after
      close_wait(port)
    end
  end

  defp write_private_stdin(home_dir, data) do
    name = ".stdin-" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)
    path = Path.join(home_dir, name)

    case File.open(path, [:write, :binary, :raw, :exclusive]) do
      {:ok, io} ->
        try do
          :ok = File.chmod(path, 0o600)
          :ok = IO.binwrite(io, data)
          {:ok, path}
        rescue
          _ ->
            _ = File.rm(path)
            {:error, :stdin_write_failed}
        after
          _ = File.close(io)
        end

      {:error, _} ->
        {:error, :stdin_write_failed}
    end
  end

  defp collect_output(port, deadline, acc) do
    remaining = max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

    SystemsClock.vreceive do
      :cancel_cli ->
        {:error, :cancelled}

      {^port, {:data, data}} ->
        if byte_size(acc) + byte_size(data) <= @max_output_bytes do
          collect_output(port, deadline, acc <> data)
        else
          {:error, :output_too_large}
        end

      {^port, {:exit_status, 0}} ->
        {:ok, acc}

      {^port, {:exit_status, status}} ->
        {:error, decode_error_output(acc, status)}
    after
      remaining -> {:error, :timeout}
    end
  end

  defp decode_cli_json(raw) do
    trimmed = String.trim(raw)

    case Jason.decode(trimmed) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_cli_output}
    end
  end

  defp decode_error_output(raw, status) do
    case Jason.decode(String.trim(raw)) do
      {:ok, %{"code" => code} = payload} when is_binary(code) ->
        req_id =
          case payload["request_id"] do
            id when is_binary(id) and id != "" -> id
            _ -> nil
          end

        {:cli_error, code, status, req_id}

      _ ->
        {:cli_exit, status}
    end
  end

  # Clear station/monoid env vars so `monoid-link room wait` never enters
  # station `use_job_start` mode. `:erlang.open_port/2` uses `false` to unset.
  @doc false
  @spec cli_env() :: [{charlist(), charlist() | false}]
  def cli_env do
    cleared =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(fn key ->
        key != "MONOID_LINK_STORAGE" and
          (String.starts_with?(key, "STILLFAIL_") or String.starts_with?(key, "MONOID_"))
      end)
      |> Enum.sort()
      |> Enum.map(&{String.to_charlist(&1), false})

    cleared ++ [{~c"MONOID_LINK_STORAGE", ~c"file"}]
  end
end
