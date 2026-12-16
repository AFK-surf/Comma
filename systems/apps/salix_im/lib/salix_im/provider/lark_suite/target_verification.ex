defmodule SalixIM.Provider.LarkSuite.TargetVerification do
  @moduledoc """
  Shared Level 2 pre-send target verification and post-dispatch unknown-outcome
  classification for both Feishu and Lark (`SalixIM.Provider.LarkSuite.*`).
  """

  @max_label_chars 200
  @user_not_found_codes [41_001, 41_002, 41_010, 41_050, 230_001]
  @chat_not_found_codes [232_002, 230_002, 230_006, 230_013]
  @permission_codes [99_991_679, 99_991_672, 40_004, 40_014, 230_027, 234_019]
  @api_error_regex ~r/\A(?:Feishu|Lark)\s+API error\s+(\d+)\s+\(HTTP\s+(\d{3})\)/
  @http_error_regex ~r/\A(?:Feishu|Lark)\s+HTTP\s+(\d{3})(?:\s|\z)/
  @direct_user_id_types ~w(open_id user_id union_id)
  @email_regex ~r/^[^@\s]+@[^@\s]+\.[^@\s]+$/

  @unknown_delivery_message "Delivery outcome is unknown because the request timed out or lost connection after dispatch. " <>
                              "Do NOT resend this message and do NOT fall back to another messaging platform; check the target conversation or ask the user."

  @doc "Standard message returned when a post-dispatch send outcome is unknown."
  @spec unknown_delivery_message() :: String.t()
  def unknown_delivery_message, do: @unknown_delivery_message

  @doc """
  Verifies that a Feishu/Lark target (`"open_id"`, `"user_id"`, `"union_id"`, or
  `"chat_id"`) exists, is active/undissolved, and matches optional `recipient`.

  Returns `{:ok, %{label: label | nil, verified: boolean()}}` or one of:
    * `{:error, :target_not_found}`
    * `{:error, :target_inactive}`
    * `{:error, {:target_recipient_mismatch, details}}`
    * `{:error, :target_verification_unavailable}`
  """
  @spec verify_target(map(), String.t(), String.t(), String.t() | nil, map()) ::
          {:ok, map()} | {:error, term()}
  def verify_target(connect, target_type, target_id, recipient, region)
      when is_map(connect) and target_type in @direct_user_id_types and is_binary(target_id) and
             target_id != "" and is_map(region) do
    recipient = blank_to_nil(recipient)
    path = "/contact/v3/users/#{URI.encode_www_form(target_id)}"

    case region.api.get(connect, path, %{"user_id_type" => target_type}) do
      {:ok, %{"user" => %{} = user}} ->
        if contradictory_id?(user[target_type], target_id) do
          {:error, :target_verification_unavailable}
        else
          verify_user_record(user, recipient)
        end

      {:ok, %{} = _other} ->
        {:error, :target_verification_unavailable}

      {:error, reason} ->
        classify_user_lookup_error(reason, recipient)
    end
  rescue
    _ ->
      {:error, :target_verification_unavailable}
  end

  def verify_target(connect, "chat_id", target_id, recipient, region)
      when is_map(connect) and is_binary(target_id) and target_id != "" and is_map(region) do
    recipient = blank_to_nil(recipient)
    path = "/im/v1/chats/#{URI.encode_www_form(target_id)}"

    case region.api.get(connect, path, %{}) do
      {:ok, %{} = chat} ->
        verify_chat_record(chat, target_id, recipient)

      {:error, reason} ->
        classify_chat_lookup_error(reason, recipient)
    end
  rescue
    _ ->
      {:error, :target_verification_unavailable}
  end

  def verify_target(_connect, _target_type, _target_id, recipient, _region) do
    if present?(recipient),
      do: {:error, :target_verification_unavailable},
      else: {:ok, %{label: nil, verified: false}}
  end

  @doc """
  Checks a fetched Feishu/Lark user map for active status and optional
  `recipient` match.
  """
  @spec verify_user_record(map(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def verify_user_record(user, recipient \\ nil) when is_map(user) do
    recipient = blank_to_nil(recipient)

    cond do
      user_inactive?(user) ->
        {:error, :target_inactive}

      not valid_user_record?(user) ->
        {:error, :target_verification_unavailable}

      is_binary(recipient) and not user_matches_recipient?(user, recipient) ->
        {:error, {:target_recipient_mismatch, user_mismatch_details(user, recipient)}}

      true ->
        label = first_present([user["name"], user["en_name"]])

        {:ok,
         %{
           label: truncate_label(label),
           verified: is_binary(label),
           user: user
         }}
    end
  end

  @doc """
  Returns `true` if a Feishu/Lark user's `status` map indicates the user is
  resigned, frozen, exited, or not activated.
  """
  @spec user_inactive?(map()) :: boolean()
  def user_inactive?(%{"status" => %{} = status}) do
    status["is_resigned"] == true or
      status["is_frozen"] == true or
      status["is_exited"] == true or
      status["is_activated"] == false
  end

  def user_inactive?(_user), do: false

  @doc """
  Unified Level 2 pre-send target verification for native `im_api.feishu.*` /
  `im_api.lark.*` calls (`open_id`, `user_id`, `union_id`, `chat_id`, `email`).

  Returns `{:ok, {resolved_id_type, resolved_target_id}}` or `{:error, message}`.
  For verified `"email"` targets, resolves to `{"open_id", open_id}` so the
  actual send is bound to the verified user record rather than re-resolving the
  email at send time.
  """
  @spec verify_native_target(map(), String.t(), String.t(), String.t() | nil, map()) ::
          {:ok, {String.t(), String.t()}} | {:error, String.t()}
  def verify_native_target(connect, id_type, target_id, recipient, region)
      when id_type in @direct_user_id_types and is_binary(target_id) and target_id != "" do
    with :ok <- verify_native_user(connect, id_type, target_id, recipient, region) do
      {:ok, {id_type, target_id}}
    end
  end

  def verify_native_target(connect, "chat_id", target_id, recipient, region)
      when is_map(connect) and is_binary(target_id) and target_id != "" and is_map(region) do
    with :ok <- verify_native_chat(connect, target_id, recipient, region) do
      {:ok, {"chat_id", target_id}}
    end
  end

  def verify_native_target(connect, "email", target_id, recipient, region)
      when is_map(connect) and is_binary(target_id) and target_id != "" and is_map(region) do
    verify_email_target(connect, target_id, recipient, region)
  end

  def verify_native_target(_connect, id_type, target_id, _recipient, _region),
    do: {:ok, {id_type, target_id}}

  @doc """
  Verifies a direct user target for native `im_api.feishu.*` / `im_api.lark.*`
  calls and returns `:ok` or `{:error, message}`.
  """
  @spec verify_native_user(map(), String.t(), String.t(), String.t() | nil, map()) ::
          :ok | {:error, String.t()}
  def verify_native_user(connect, id_type, user_id, recipient, region)
      when id_type in @direct_user_id_types and is_binary(user_id) and user_id != "" do
    case verify_target(connect, id_type, user_id, recipient, region) do
      {:ok, _verified} -> :ok
      {:error, reason} -> {:error, format_native_error(reason, region, user_id)}
    end
  end

  def verify_native_user(_connect, _id_type, _user_id, _recipient, _region), do: :ok

  @doc """
  Verifies a chat target (`chat_id`) for native `im_api.feishu.*` /
  `im_api.lark.*` calls and returns `:ok` or `{:error, message}`.
  """
  @spec verify_native_chat(map(), String.t(), String.t() | nil, map()) ::
          :ok | {:error, String.t()}
  def verify_native_chat(connect, chat_id, recipient, region)
      when is_map(connect) and is_binary(chat_id) and chat_id != "" and is_map(region) do
    case verify_target(connect, "chat_id", chat_id, recipient, region) do
      {:ok, _verified} -> :ok
      {:error, reason} -> {:error, format_native_chat_error(reason, region, chat_id)}
    end
  end

  def verify_native_chat(_connect, _chat_id, _recipient, _region), do: :ok

  @doc """
  Verifies a Feishu/Lark email target (`user_id_type: "email"`) against the live
  directory via `POST /contact/v3/users/batch_get_id?user_id_type=open_id` and
  `GET /contact/v3/users/:open_id` (zero extra OAuth scopes).

  Returns `{:ok, {"open_id", open_id}}` when resolved via directory, or
  `{:ok, {"email", target_email}}` only when `recipient` is `nil` and the app
  lacks contact scope (`@permission_codes`). Any explicit `recipient` fails
  closed on missing scope or contradictory directory records.
  """
  @spec verify_email_target(map(), String.t(), String.t() | nil, map()) ::
          {:ok, {String.t(), String.t()}} | {:error, String.t()}
  def verify_email_target(connect, target_email, recipient, region)
      when is_map(connect) and is_binary(target_email) and target_email != "" and is_map(region) do
    normalized_target = normalize_email(target_email)
    recipient = blank_to_nil(recipient)

    cond do
      not (is_binary(normalized_target) and Regex.match?(@email_regex, normalized_target)) ->
        {:error,
         "#{region.product} target email #{inspect(target_email)} is invalid; nothing was sent."}

      is_binary(recipient) and Regex.match?(@email_regex, normalize_query(recipient)) and
          normalized_target != normalize_query(recipient) ->
        {:error,
         "#{region.product} recipient email #{inspect(recipient)} does not match target email #{target_email}; nothing was sent."}

      true ->
        verify_email_via_directory(connect, target_email, normalized_target, recipient, region)
    end
  end

  def verify_email_target(_connect, target_email, _recipient, _region),
    do: {:ok, {"email", target_email}}

  defp verify_email_via_directory(connect, target_email, normalized_target, recipient, region) do
    case region.api.post(
           connect,
           "/contact/v3/users/batch_get_id?user_id_type=open_id",
           %{"emails" => [target_email], "include_resigned" => true}
         ) do
      {:ok, %{"user_list" => users}} when is_list(users) ->
        if Enum.any?(users, &contradictory_batch_email?(&1, normalized_target)) do
          {:error, format_native_error(:target_verification_unavailable, region, target_email)}
        else
          open_ids =
            users
            |> Enum.map(fn
              %{} = item -> blank_to_nil(item["user_id"])
              _ -> nil
            end)
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()

          case open_ids do
            [] ->
              {:error, format_native_error(:target_not_found, region, target_email)}

            [open_id] ->
              verify_resolved_email_user(
                connect,
                open_id,
                target_email,
                normalized_target,
                recipient,
                region
              )

            [_, _ | _] ->
              {:error,
               format_native_error(:target_verification_unavailable, region, target_email)}
          end
        end

      {:ok, _other} ->
        {:error, format_native_error(:target_verification_unavailable, region, target_email)}

      {:error, reason} ->
        case classify_user_lookup_error(reason, recipient) do
          {:ok, %{verified: false}} ->
            {:ok, {"email", target_email}}

          {:error, err} ->
            {:error, format_native_error(err, region, target_email)}
        end
    end
  rescue
    _ ->
      {:error, format_native_error(:target_verification_unavailable, region, target_email)}
  end

  defp verify_resolved_email_user(
         connect,
         open_id,
         target_email,
         normalized_target,
         recipient,
         region
       ) do
    path = "/contact/v3/users/#{URI.encode_www_form(open_id)}"

    case region.api.get(connect, path, %{"user_id_type" => "open_id"}) do
      {:ok, %{"user" => %{} = user}} ->
        user_emails =
          [user["email"], user["enterprise_email"]]
          |> Enum.map(&normalize_email/1)
          |> Enum.reject(&is_nil/1)

        cond do
          contradictory_id?(user["open_id"], open_id) ->
            {:error, format_native_error(:target_verification_unavailable, region, target_email)}

          user_emails != [] and normalized_target not in user_emails ->
            {:error, format_native_error(:target_verification_unavailable, region, target_email)}

          true ->
            record_recipient =
              if is_binary(recipient) and Regex.match?(@email_regex, normalize_query(recipient)) and
                   user_emails == [] do
                nil
              else
                recipient
              end

            case verify_user_record(user, record_recipient) do
              {:ok, _verified} -> {:ok, {"open_id", open_id}}
              {:error, err} -> {:error, format_native_error(err, region, open_id)}
            end
        end

      {:ok, %{} = _other} ->
        {:error, format_native_error(:target_verification_unavailable, region, target_email)}

      {:error, reason} ->
        case classify_user_lookup_error(reason, recipient) do
          {:ok, %{verified: false}} ->
            {:ok, {"open_id", open_id}}

          {:error, err} ->
            {:error, format_native_error(err, region, target_email)}
        end
    end
  rescue
    _ ->
      {:error, format_native_error(:target_verification_unavailable, region, target_email)}
  end

  defp contradictory_batch_email?(%{} = item, normalized_target) do
    case normalize_email(item["email"]) do
      nil -> false
      returned -> returned != normalized_target
    end
  end

  defp contradictory_batch_email?(_item, _normalized_target), do: false

  defp contradictory_id?(returned, expected) do
    case blank_to_nil(returned) do
      nil -> false
      value -> value != expected
    end
  end

  @doc """
  Returns `true` when an error from a Feishu/Lark write request indicates an
  ambiguous post-dispatch transport/timeout/5xx outcome.
  """
  @spec ambiguous_write_error?(term()) :: boolean()
  def ambiguous_write_error?(reason) when is_binary(reason) do
    down = String.downcase(reason)

    if String.contains?(down, "tenant_access_token") do
      false
    else
      String.contains?(down, "write outcome unknown") or
        String.contains?(down, "http 502") or
        String.contains?(down, "http 503") or
        String.contains?(down, "http 504") or
        String.contains?(down, ":timeout") or
        String.contains?(down, "timeout") or
        String.contains?(down, ":closed") or
        String.contains?(down, "econnreset")
    end
  end

  def ambiguous_write_error?(:delivery_outcome_unknown), do: true
  def ambiguous_write_error?(:timeout), do: true
  def ambiguous_write_error?(:closed), do: true
  def ambiguous_write_error?(:econnreset), do: true
  def ambiguous_write_error?(_reason), do: false

  @doc """
  Maps an ambiguous Feishu/Lark write error in native `im_api.*` operations to
  an explicit `unknown_delivery_outcome_do_not_retry` error string.
  """
  @spec wrap_native_write_result({:ok, term()} | {:error, term()}) ::
          {:ok, term()} | {:error, term()}
  def wrap_native_write_result({:ok, _} = ok), do: ok

  def wrap_native_write_result({:error, reason}) do
    if ambiguous_write_error?(reason) do
      detail = if is_binary(reason), do: " (#{reason})", else: ""

      {:error, "unknown_delivery_outcome_do_not_retry: " <> @unknown_delivery_message <> detail}
    else
      {:error, reason}
    end
  end

  defp verify_chat_record(chat, target_id, recipient) do
    chat_status =
      chat["chat_status"]
      |> to_string()
      |> String.trim()
      |> String.downcase()

    has_chat_fields? =
      Enum.any?(
        [
          chat["name"],
          chat["chat_id"],
          chat["chat_status"],
          chat["chat_mode"],
          chat["chat_type"]
        ],
        &present?/1
      )

    cond do
      contradictory_id?(chat["chat_id"], target_id) ->
        {:error, :target_verification_unavailable}

      chat_status in ["dissolved", "disbanded"] ->
        {:error, :target_inactive}

      not has_chat_fields? ->
        {:error, :target_verification_unavailable}

      is_binary(recipient) and not chat_matches_recipient?(chat, target_id, recipient) ->
        {:error, {:target_recipient_mismatch, chat_mismatch_details(chat, target_id, recipient)}}

      true ->
        label = first_present([chat["name"]])

        {:ok,
         %{
           label: truncate_label(label),
           verified: is_binary(label),
           chat: chat
         }}
    end
  end

  defp user_matches_recipient?(user, recipient) do
    normalized = normalize_query(recipient)

    if Regex.match?(@email_regex, normalized) do
      [user["email"], user["enterprise_email"]]
      |> Enum.map(&normalize_email/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.any?(&(&1 == normalized))
    else
      stripped = String.trim_leading(normalized, "@")

      [
        user["name"],
        user["en_name"],
        user["open_id"],
        user["user_id"],
        user["union_id"],
        user["email"],
        user["enterprise_email"]
      ]
      |> Enum.map(&normalize_value/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.any?(&(&1 == normalized or &1 == stripped))
    end
  end

  defp chat_matches_recipient?(chat, target_id, recipient) do
    normalized = normalize_query(recipient)

    [chat["name"], chat["chat_id"], target_id]
    |> Enum.map(&normalize_value/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.any?(&(&1 == normalized))
  end

  defp user_mismatch_details(user, recipient) do
    actual =
      [user["name"], user["en_name"], user["email"], user["enterprise_email"]]
      |> Enum.map(&blank_to_nil/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.join(", ")

    %{
      expected: recipient,
      actual: if(actual == "", do: "unknown", else: actual)
    }
  end

  defp chat_mismatch_details(chat, target_id, recipient) do
    actual = first_present([chat["name"], chat["chat_id"], target_id]) || "unknown"
    %{expected: recipient, actual: actual}
  end

  defp valid_user_record?(user) do
    Enum.any?(
      [
        user["open_id"],
        user["user_id"],
        user["union_id"],
        user["name"],
        user["en_name"],
        user["nickname"],
        user["email"],
        user["enterprise_email"]
      ],
      &present?/1
    )
  end

  defp classify_user_lookup_error(reason, recipient),
    do: classify_lookup_error(reason, recipient, @user_not_found_codes)

  defp classify_chat_lookup_error(reason, recipient),
    do: classify_lookup_error(reason, recipient, @chat_not_found_codes)

  defp classify_lookup_error(reason, recipient, not_found_codes) do
    text = to_string(reason)

    if String.contains?(String.downcase(text), "tenant_access_token") do
      {:error, {:token_error, text}}
    else
      case parse_api_error_envelope(text) do
        {:api_error, _code, status} when status in 500..599 ->
          {:error, :target_verification_unavailable}

        {:http_error, status} when status in 500..599 ->
          {:error, :target_verification_unavailable}

        {:api_error, code, _status} ->
          cond do
            code in not_found_codes ->
              {:error, :target_not_found}

            code in @permission_codes and is_nil(recipient) ->
              {:ok, %{label: nil, verified: false}}

            true ->
              {:error, :target_verification_unavailable}
          end

        {:http_error, 404} ->
          {:error, :target_not_found}

        _unclassified ->
          {:error, :target_verification_unavailable}
      end
    end
  end

  defp parse_api_error_envelope(text) when is_binary(text) do
    cond do
      match = Regex.run(@api_error_regex, text) ->
        [_, code_str, status_str] = match
        {:api_error, String.to_integer(code_str), String.to_integer(status_str)}

      match = Regex.run(@http_error_regex, text) ->
        [_, status_str] = match
        {:http_error, String.to_integer(status_str)}

      true ->
        :unclassified
    end
  end

  defp format_native_error({:token_error, msg}, _region, _user_id), do: msg

  defp format_native_error(:target_not_found, region, user_id),
    do: "#{region.product} user #{user_id} was not found; nothing was sent."

  defp format_native_error(:target_inactive, region, user_id),
    do:
      "#{region.product} user #{user_id} is resigned, frozen, exited, or not activated; nothing was sent."

  defp format_native_error({:target_recipient_mismatch, details}, region, user_id),
    do:
      "#{region.product} user #{user_id} is #{details.actual}, not #{inspect(details.expected)}; nothing was sent."

  defp format_native_error(:target_verification_unavailable, region, user_id),
    do:
      "Could not verify #{region.product} recipient for #{user_id}; refusing to send without verification."

  defp format_native_chat_error({:token_error, msg}, _region, _chat_id), do: msg

  defp format_native_chat_error(:target_not_found, region, chat_id),
    do: "#{region.product} chat #{chat_id} was not found; nothing was sent."

  defp format_native_chat_error(:target_inactive, region, chat_id),
    do: "#{region.product} chat #{chat_id} is dissolved or disbanded; nothing was sent."

  defp format_native_chat_error({:target_recipient_mismatch, details}, region, chat_id),
    do:
      "#{region.product} chat #{chat_id} is #{details.actual}, not #{inspect(details.expected)}; nothing was sent."

  defp format_native_chat_error(:target_verification_unavailable, region, chat_id),
    do:
      "Could not verify #{region.product} chat #{chat_id}; refusing to send without verification."

  defp normalize_query(val) when is_binary(val) do
    val
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_query(_), do: ""

  defp normalize_email(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_email(_), do: nil

  defp normalize_value(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_value(_), do: nil

  defp truncate_label(nil), do: nil
  defp truncate_label(label), do: String.slice(label, 0, @max_label_chars)

  defp first_present(candidates) do
    Enum.find_value(candidates, &blank_to_nil/1)
  end

  defp present?(val), do: not is_nil(blank_to_nil(val))

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil
end
