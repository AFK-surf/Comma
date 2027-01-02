defmodule SalixIM.PhotonIMessage do
  @moduledoc """
  Narrow Req adapter for the Photon v2 REST API, the second
  transport of Comma iMessage. It serves two project modes. On shared-pool
  (Free and Pro) lines, each person gets a line assignment, and a line sends
  only in a direct Space to a peer that has messaged it since its assignment.
  A dedicated (Business) project owns its lines, and many people use one line.

  Photon publishes OpenAPI clients for TypeScript, Python, Go and Rust, but no
  Elixir client. This module covers only the calls Comma uses.
  Redirects and Req retries are disabled. The bearer belongs to one
  configured origin, and an ambiguous send is not evidence that nothing was sent.
  A send that gets no answer, or a 408, 502, 503 or 504, is repeated with the
  same idempotency key, for which Photon answers with the stored result.
  A `202` is Photon acceptance, not Apple delivery. Only a text sent again with
  its `resend_token` is deduplicated across calls.
  """

  require Logger

  alias SalixIM.PhotonDeliveryGuard

  @base_url "https://api.photon.codes"
  @max_image_bytes 20 * 1024 * 1024
  @max_model_image_source_bytes 10 * 1024 * 1024
  @model_image_timeout_ms 8_000
  # Static image formats accepted by `SalixMedia.ImageInput` and all LLM providers
  # after conversion. GIF is excluded from group auto-attach because animated GIFs
  # are rejected by providers and common as group stickers.
  @model_image_mimes MapSet.new(
                       ~w(image/png image/jpeg image/webp image/heic image/heif image/bmp image/x-ms-bmp image/tiff image/avif)
                     )
  @model_image_extensions %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".webp" => "image/webp",
    ".heic" => "image/heic",
    ".heif" => "image/heif",
    ".bmp" => "image/bmp",
    ".tif" => "image/tiff",
    ".tiff" => "image/tiff",
    ".avif" => "image/avif"
  }
  # Photon documents a 100 MiB default limit per uploaded file (Advanced
  # iMessage attachments). The v2 OpenAPI names only 413 PAYLOAD_TOO_LARGE.
  # The same cap bounds an inbound download.
  @max_file_bytes 100 * 1024 * 1024
  @request_timeout_ms 15_000
  # A streamed upload of up to @max_file_bytes. The Agent tool deadline for
  # `imessage.send_file` is longer than this upload plus one send.
  @upload_timeout_ms 120_000
  # One send: at most three requests with one idempotency key, inside the
  # Agent tool deadline of 30 s.
  @send_attempts 3
  @send_budget_ms 20_000
  @send_retry_delay_ms 500
  # A text whose outcome stayed unknown can be sent again with its token for a day.
  @resend_max_age_ms 24 * 60 * 60 * 1_000
  @resend_pages 5
  # Allowance for a Photon clock that is behind this one.
  @resend_skew_ms 10_000
  # Types that `MIME` does not know. Other names use `MIME.from_path/1`.
  @extra_types %{
    ".aif" => "audio/aiff",
    ".aiff" => "audio/aiff",
    ".caf" => "audio/x-caf",
    ".flac" => "audio/flac",
    ".m4a" => "audio/mp4",
    ".m4v" => "video/x-m4v",
    ".mkv" => "video/x-matroska",
    ".vcf" => "text/vcard"
  }
  @webhook_tolerance_seconds 300
  @assignment_pages 5
  @list_page_size 100
  # Photon limits a project to 50 dedicated lines of each type.
  @line_page_size 100
  @max_xml_tag_bytes 2_048
  @auxiliary_content_types MapSet.new([
                             "typing",
                             "profile",
                             "space.typing.update",
                             "space.profile.share"
                           ])
  @sms_downgrade_transports MapSet.new(["sms", "rcs", "relay_unknown"])
  @delivery_state_page_size 25
  @delivery_state_timeout_ms 2_000
  @delivery_state_threshold 3
  @delivery_state_probe_interval_ms 6 * 60 * 60 * 1_000

  def config, do: SystemsRuntime.get_env(:salix_im, :imessage_photon, [])

  def configured? do
    config()[:enabled] == true and
      Enum.all?([:project_id, :api_key, :webhook_secret], fn key ->
        is_binary(config()[key]) and String.trim(config()[key]) != ""
      end)
  end

  @doc "True when Photon iMessage group replies are enabled."
  def group_replies_enabled?, do: config()[:group_replies] == true

  @doc "The largest file, in bytes, that Comma uploads to or downloads from Photon."
  def max_file_bytes, do: @max_file_bytes

  @doc "The content type Photon gets for an uploaded file name."
  def content_type(filename) do
    ext = filename |> to_string() |> Path.extname() |> String.downcase()
    @extra_types[ext] || MIME.from_path(to_string(filename))
  end

  @doc "A file name extension, without the dot, for a content type. `nil` when unknown."
  def extension(type) when is_binary(type) do
    Enum.find_value(@extra_types, fn {ext, known} ->
      known == type and String.trim_leading(ext, ".")
    end) ||
      List.first(MIME.extensions(type))
  end

  def extension(_type), do: nil

  def project_id, do: config()[:project_id]
  # Receiver progress and connect records are keyed by the Photon project.
  def relay_id, do: "photon:" <> (project_id() || "")
  def identity, do: config()[:identity] || "Comma"

  @doc """
  Normalizes an iMessage handle as Photon matches it: E.164 for a phone
  number, lowercase for an email address. Returns `nil` for anything else.
  A phone number needs its country code, after `+` or the international `00`;
  spaces, dots, dashes and brackets are ignored.
  """
  def normalize_handle(value) when is_binary(value) do
    trimmed = String.trim(value)

    if String.contains?(trimmed, "@") do
      email = String.downcase(trimmed)
      if Regex.match?(~r/^[^\s@]+@[^\s@]+\.[a-z]{2,}$/, email), do: email
    else
      phone =
        trimmed
        |> String.replace(~r/[\s\p{Z}().\-\x{2010}-\x{2015}]/u, "")
        |> String.replace(~r/^(\x{FF0B}|00)/u, "+")

      if Regex.match?(~r/^\+[1-9]\d{6,14}$/, phone), do: phone
    end
  end

  def normalize_handle(_value), do: nil

  # ---- webhook ----

  @doc """
  Verifies Photon v2 Standard Webhooks over the unmodified body and delivery
  ID. The destination secret is base64 after `whsec_`; `webhook-signature`
  contains space-separated `v1,<base64 HMAC-SHA256>` signatures for rotation.
  The timestamp must be within five minutes.
  """
  def verify_webhook(raw_body, id, timestamp, signatures)
      when is_binary(raw_body) and is_binary(id) and id != "" and
             is_binary(timestamp) and is_binary(signatures) do
    with "whsec_" <> encoded <- config()[:webhook_secret],
         {:ok, key} when byte_size(key) > 0 <- Base.decode64(encoded),
         {seconds, ""} <- Integer.parse(timestamp),
         true <-
           abs(DateTime.to_unix(SystemsClock.utc_now()) - seconds) <= @webhook_tolerance_seconds do
      expected =
        :crypto.mac(:hmac, :sha256, key, id <> "." <> timestamp <> "." <> raw_body)
        |> Base.encode64()

      valid? =
        signatures
        |> String.split()
        |> Enum.any?(fn
          "v1," <> signature -> Plug.Crypto.secure_compare(expected, signature)
          _ -> false
        end)

      if valid?, do: :ok, else: {:error, :unauthorized}
    else
      _ -> {:error, :unauthorized}
    end
  end

  def verify_webhook(_raw_body, _id, _timestamp, _signatures), do: {:error, :unauthorized}

  @doc """
  Parses a verified Photon webhook body into `{:received, message}`,
  `{:failed, summary}`, `{:accepted, summary}`, `{:delivered, summary}`,
  or `:ignore`.
  """
  def webhook_event(raw_body) when is_binary(raw_body) do
    case Jason.decode(raw_body) do
      {:ok,
       %{
         "type" => "message.received",
         "data" => %{"object" => %{"platform" => "imessage", "id" => id} = message}
       }}
      when is_binary(id) ->
        {:received, message}

      {:ok,
       %{
         "type" => "message.failed",
         "data" => %{"object" => %{"platform" => "imessage", "id" => id} = message}
       }}
      when is_binary(id) ->
        failure = if is_map(message["failure"]), do: message["failure"], else: %{}
        failure_title = bounded_failure_text(failure["title"])
        failure_detail = bounded_failure_text(failure["detail"])

        {:failed,
         %{
           message_id: id,
           space_id: get_in(message, ["space", "id"]),
           content_type: get_in(message, ["content", "type"]),
           failure_code: failure["code"],
           failure_status: failure["status"],
           failure_title: failure_title,
           failure_detail: failure_detail,
           failure_message:
             failure_detail || failure_title || bounded_failure_text(failure["message"]),
           message_transport: message_transport(message),
           created_at_ms: parse_iso8601_ms(message["createdAt"])
         }}

      {:ok,
       %{
         "type" => "message.accepted",
         "data" => %{"object" => %{"platform" => "imessage", "id" => id} = message}
       }}
      when is_binary(id) and id != "" ->
        {:accepted,
         %{
           message_id: id,
           space_id: space_id_from(message),
           space_kind: bounded_field_text(nested_field(message, "space", "kind"), 32),
           content_type: content_type_from(message),
           message_transport: message_transport(message),
           acceptance_code: bounded_field_text(nested_field(message, "acceptance", "code"), 64),
           acceptance_message:
             bounded_failure_text(nested_field(message, "acceptance", "message")),
           created_at_ms: parse_iso8601_ms(message["createdAt"])
         }}

      {:ok,
       %{
         "type" => "message.delivered",
         "data" => %{"object" => %{"platform" => "imessage", "id" => id} = message}
       }}
      when is_binary(id) and id != "" ->
        {:delivered,
         %{
           message_id: id,
           space_id: space_id_from(message),
           space_kind: bounded_field_text(nested_field(message, "space", "kind"), 32),
           content_type: content_type_from(message),
           message_transport: message_transport(message),
           created_at_ms: parse_iso8601_ms(message["createdAt"])
         }}

      _other ->
        :ignore
    end
  end

  def webhook_event(_raw_body), do: :ignore

  @doc """
  Extracts safe, content-free metadata from a verified Photon webhook body that
  `webhook_event/1` returned `:ignore` for, so status transitions or unexpected
  event shapes remain observable without logging message content.
  """
  def ignored_webhook_summary(raw_body) when is_binary(raw_body) do
    case Jason.decode(raw_body) do
      {:ok, %{} = body} ->
        object =
          case get_in(body, ["data", "object"]) do
            %{} = map -> map
            _other -> %{}
          end

        %{
          event_type: bounded_field_text(body["type"], 64) || "unknown",
          platform: bounded_field_text(object["platform"], 32),
          message_id: bounded_field_text(object["id"], 128),
          space_id: bounded_field_text(space_id_from(object), 128),
          content_type: bounded_field_text(content_type_from(object), 64),
          message_status: bounded_field_text(object["status"], 64),
          message_transport: message_transport(object)
        }

      {:ok, _other} ->
        %{event_type: "non_object"}

      {:error, _reason} ->
        %{event_type: "invalid_json"}
    end
  end

  def ignored_webhook_summary(_raw_body), do: %{event_type: "invalid_body"}

  defp bounded_failure_text(value), do: bounded_field_text(value, 240)

  defp bounded_field_text(value, max_len) when is_binary(value) and is_integer(max_len) do
    case String.trim(value) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, max_len)
    end
  end

  defp bounded_field_text(_value, _max_len), do: nil

  defp parse_iso8601_ms(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_iso8601_ms(_value), do: nil

  defp space_id_from(%{"space" => %{"id" => id}}) when is_binary(id), do: id
  defp space_id_from(%{"spaceId" => id}) when is_binary(id), do: id
  defp space_id_from(_map), do: nil

  defp content_type_from(%{"content" => %{"type" => type}}) when is_binary(type), do: type
  defp content_type_from(_map), do: nil

  defp nested_field(map, key1, key2) when is_map(map) do
    case Map.get(map, key1) do
      %{} = inner -> Map.get(inner, key2)
      _ -> nil
    end
  end

  defp nested_field(_map, _key1, _key2), do: nil

  @doc "The received Message a verified webhook body carries, or nil."
  def webhook_message(raw_body) when is_binary(raw_body) do
    case webhook_event(raw_body) do
      {:received, message} -> message
      _other -> nil
    end
  end

  # ---- binding setup ----

  @doc """
  Gives the handle a line for its connection code. A dedicated project uses one
  of its own lines and has no assignment. A shared project registers the handle
  and assigns it a pooled line.
  """
  def line_for(handle) do
    case request(:get, "/platforms/imessage") do
      {:ok, %{"mode" => "dedicated"}} ->
        dedicated_line(handle)

      {:ok, _settings} ->
        with {:ok, _user_id} <- register_user(handle), do: assign_line(handle)

      error ->
        error
    end
  end

  @doc "True when this Photon project runs in dedicated-line mode."
  def dedicated_mode? do
    case request(:get, "/platforms/imessage") do
      {:ok, %{"mode" => "dedicated"}} -> true
      _ -> false
    end
  end

  @doc """
  The line for an attempt that names no handle, chosen by `key`.
  Only a dedicated project has one: a shared project assigns lines per handle.
  """
  def dedicated_line_for(key) do
    case request(:get, "/platforms/imessage") do
      {:ok, %{"mode" => "dedicated"}} -> dedicated_line(key)
      {:ok, _settings} -> {:error, :imessage_handle_required}
      error -> error
    end
  end

  # A handle keeps its line while the project's set of healthy lines stays the same.
  # A binding keeps its Space when lines change, so this affects new attempts only.
  defp dedicated_line(handle) do
    params = [ability: "imessage", state: "active", pageSize: @line_page_size]

    case request(:get, "/platforms/resources", params: params) do
      {:ok, %{"resources" => resources}} when is_list(resources) ->
        candidates =
          Enum.flat_map(resources, fn
            %{"detail" => %{"phoneNumber" => line} = detail}
            when is_binary(line) and line != "" ->
              case imessage_health_status(detail) do
                "unavailable" -> []
                status -> [{line, status}]
              end

            _ ->
              []
          end)

        lines =
          case for({line, "available"} <- candidates, do: line) do
            [_ | _] = available -> available
            [] -> Enum.map(candidates, &elem(&1, 0))
          end

        case Enum.sort(lines) do
          [] ->
            {:error, :imessage_capacity_reached}

          lines ->
            line = Enum.at(lines, :erlang.phash2(handle, length(lines)))
            {:ok, %{"assignment_id" => nil, "line_handle" => line}}
        end

      {:ok, _body} ->
        {:error, :imessage_unavailable}

      error ->
        error
    end
  end

  defp imessage_health_status(%{"imessageHealth" => %{"overallStatus" => status}})
       when is_binary(status) do
    case status |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp imessage_health_status(_detail), do: nil

  @doc "Registers the handle as a project User. Shared lines message only project Users."
  def register_user(handle) do
    case request(:post, "/users", json: %{"platform" => "imessage", "handle" => handle}) do
      {:ok, %{"id" => id}} when is_binary(id) -> {:ok, id}
      {:ok, _body} -> {:error, :imessage_unavailable}
      error -> error
    end
  end

  @doc """
  Assigns a pooled shared line to the handle and returns the line number.
  An existing assignment for the handle is reused.
  """
  def assign_line(handle) do
    case request(:post, "/platforms/imessage/assignments",
           json: %{"handle" => handle},
           headers: [{"idempotency-key", idempotency_key("assign")}]
         ) do
      {:ok, assignment} ->
        assignment_result(assignment)

      {:error, {:photon, 409, %{"code" => "ASSIGNMENT_EXISTS"}}} ->
        find_assignment(handle, nil, @assignment_pages)

      {:error, {:photon, 409, %{"code" => "SHARED_LINE_CAP_EXCEEDED"}}} ->
        {:error, :imessage_capacity_reached}

      {:error, {:photon, 503, %{"code" => "SHARED_LINE_POOL_EXHAUSTED"}}} ->
        {:error, :imessage_capacity_reached}

      error ->
        error
    end
  end

  @doc "Lists active assignments, at most `pages` pages of 200."
  def list_assignments(pages \\ @assignment_pages), do: list_assignments(nil, pages, [])

  defp list_assignments(_token, 0, acc), do: {:ok, acc}

  defp list_assignments(token, pages, acc) do
    params = [pageSize: 200] ++ if(token, do: [pageToken: token], else: [])

    case request(:get, "/platforms/imessage/assignments", params: params) do
      {:ok, %{"assignments" => items} = page} when is_list(items) ->
        acc = acc ++ Enum.filter(items, &is_map/1)

        case page["nextPageToken"] do
          next when is_binary(next) and next != "" -> list_assignments(next, pages - 1, acc)
          _ -> {:ok, acc}
        end

      {:ok, _body} ->
        {:error, :imessage_unavailable}

      error ->
        error
    end
  end

  defp find_assignment(handle, _token, pages) do
    with {:ok, assignments} <- list_assignments(pages) do
      assignments
      |> Enum.find(&(normalize_handle(&1["handle"]) == handle and is_nil(&1["releasedAt"])))
      |> case do
        nil -> {:error, :imessage_unavailable}
        assignment -> assignment_result(assignment)
      end
    end
  end

  defp assignment_result(%{"assignmentId" => id, "assignedPhoneNumber" => line})
       when is_binary(id) and id != "" and is_binary(line) and line != "",
       do: {:ok, %{"assignment_id" => id, "line_handle" => line}}

  defp assignment_result(_assignment), do: {:error, :imessage_unavailable}

  @doc "Releases a line assignment. A missing assignment is already released."
  def release_assignment(assignment_id) when is_binary(assignment_id) and assignment_id != "" do
    case request(:delete, "/platforms/imessage/assignments/#{URI.encode_www_form(assignment_id)}") do
      {:ok, _} -> :ok
      {:error, {:photon, 404, _}} -> :ok
      error -> error
    end
  end

  def release_assignment(_assignment_id), do: :ok

  # ---- receive ----

  @doc """
  Lists received iMessage Messages created at or after `since`, oldest first.
  Photon lists are eventually consistent, so callers re-read an overlap window.
  """
  def list_received(%DateTime{} = since, page_token \\ nil),
    do: list_messages("received", since, page_token)

  defp list_messages(direction, since, page_token) do
    params =
      [
        platform: "imessage",
        direction: direction,
        createdSince: DateTime.to_iso8601(since),
        orderBy: "created_at",
        order: "asc",
        pageSize: @list_page_size
      ] ++ if(page_token, do: [pageToken: page_token], else: [])

    case request(:get, "/messages", params: params) do
      {:ok, %{"items" => items} = page} when is_list(items) ->
        {:ok, Enum.filter(items, &is_map/1), page["nextPageToken"]}

      {:ok, _body} ->
        {:error, :imessage_unavailable}

      error ->
        error
    end
  end

  @doc """
  Lists the newest received Messages of one Space, newest first, one page.
  Photon refuses a time window or platform together with a Space filter.
  """
  def list_space_received(space_id, perspective_user_id, page_size)
      when is_binary(space_id) and is_binary(perspective_user_id) do
    params = [
      direction: "received",
      spaceId: space_id,
      perspectiveUserId: perspective_user_id,
      order: "desc",
      pageSize: page_size
    ]

    case request(:get, "/messages", params: params) do
      {:ok, %{"items" => items}} when is_list(items) -> {:ok, Enum.filter(items, &is_map/1)}
      {:ok, _body} -> {:error, :imessage_unavailable}
      error -> error
    end
  end

  def list_space_received(_space_id, _perspective_user_id, _page_size),
    do: {:error, :imessage_unavailable}

  @doc """
  Lists the newest Messages of one Space in both directions, newest first, one page.
  """
  def list_space_messages(space_id, perspective_user_id, page_size \\ 25, opts \\ [])

  def list_space_messages(space_id, perspective_user_id, page_size, opts)
      when is_binary(space_id) and space_id != "" and
             is_binary(perspective_user_id) and perspective_user_id != "" and
             is_integer(page_size) and page_size > 0 and is_list(opts) do
    params = [
      spaceId: space_id,
      perspectiveUserId: perspective_user_id,
      order: "desc",
      pageSize: page_size,
      includeDeleted: false
    ]

    req_opts =
      case Keyword.get(opts, :timeout_ms) do
        ms when is_integer(ms) and ms > 0 -> [params: params, timeout_ms: ms]
        _ -> [params: params]
      end

    case request(:get, "/messages", req_opts) do
      {:ok, %{"items" => items}} when is_list(items) -> {:ok, Enum.filter(items, &is_map/1)}
      {:ok, _body} -> {:error, :imessage_unavailable}
      error -> error
    end
  end

  def list_space_messages(_space_id, _perspective_user_id, _page_size, _opts),
    do: {:error, :imessage_unavailable}

  @doc """
  Stateless authoritative delivery-health check for a Photon direct Space,
  derived from the newest messages returned by `list_space_messages/4`.

  Returns `:ok` on healthy Spaces, after the self-healing probe interval
  (default 6 hours), or fail-open on any Photon API error, timeout, or missing
  configuration. Returns `{:undelivered, info}` when at least `threshold`
  (default 3) consecutive qualifying outbound failures or non-NANP SMS
  downgrades precede any non-SMS inbound or non-SMS `delivered` boundary.
  """
  def delivery_state(space_id, agent_user_id, recipient_handle, opts \\ [])

  def delivery_state(space_id, agent_user_id, recipient_handle, opts)
      when is_binary(space_id) and space_id != "" and
             is_binary(agent_user_id) and agent_user_id != "" and is_list(opts) do
    page_size = Keyword.get(opts, :page_size, @delivery_state_page_size)
    timeout_ms = Keyword.get(opts, :timeout_ms, @delivery_state_timeout_ms)
    threshold = Keyword.get(opts, :threshold, @delivery_state_threshold)
    probe_interval_ms = Keyword.get(opts, :probe_interval_ms, @delivery_state_probe_interval_ms)

    case list_space_messages(space_id, agent_user_id, page_size, timeout_ms: timeout_ms) do
      {:ok, items} ->
        non_nanp? = non_nanp_phone_handle?(recipient_handle)

        acc =
          Enum.reduce_while(
            items,
            %{
              bad_count: 0,
              latest_bad_reason: nil,
              oldest_bad_id: nil,
              latest_outbound_at_ms: nil
            },
            fn msg, acc ->
              classify_delivery_state_message(msg, agent_user_id, non_nanp?, acc)
            end
          )

        if acc.bad_count >= threshold and is_integer(acc.latest_outbound_at_ms) and
             SystemsClock.system_time(:millisecond) - acc.latest_outbound_at_ms <
               probe_interval_ms do
          {:undelivered,
           %{
             reason: acc.latest_bad_reason,
             count: acc.bad_count,
             first_bad_message_id: acc.oldest_bad_id,
             latest_outbound_at_ms: acc.latest_outbound_at_ms
           }}
        else
          :ok
        end

      _error ->
        :ok
    end
  end

  def delivery_state(_space_id, _agent_user_id, _recipient_handle, _opts), do: :ok

  defp classify_delivery_state_message(msg, agent_user_id, non_nanp?, acc) do
    content_type = content_type_from(msg)

    if is_binary(content_type) and MapSet.member?(@auxiliary_content_types, content_type) do
      {:cont, acc}
    else
      transport = message_transport(msg)
      sent_by_id = nested_field(msg, "sentBy", "id")
      inbound? = msg["status"] == "received" or sent_by_id != agent_user_id

      cond do
        inbound? and transport != "sms" ->
          {:halt, acc}

        inbound? ->
          {:cont, acc}

        true ->
          acc =
            if is_nil(acc.latest_outbound_at_ms) do
              %{acc | latest_outbound_at_ms: parse_iso8601_ms(msg["createdAt"])}
            else
              acc
            end

          cond do
            msg["status"] == "delivered" ->
              {:halt, acc}

            delivery_state_failed?(msg) ->
              {:cont, record_bad_message(acc, :failed, msg["id"])}

            msg["status"] == "accepted" and non_nanp? and
              is_binary(transport) and MapSet.member?(@sms_downgrade_transports, transport) ->
              {:cont, record_bad_message(acc, :sms_downgrade, msg["id"])}

            true ->
              {:cont, acc}
          end
      end
    end
  end

  defp record_bad_message(acc, reason, msg_id) do
    %{
      acc
      | bad_count: acc.bad_count + 1,
        latest_bad_reason: acc.latest_bad_reason || reason,
        oldest_bad_id: if(is_binary(msg_id) and msg_id != "", do: msg_id, else: acc.oldest_bad_id)
    }
  end

  defp delivery_state_failed?(%{"status" => "failed", "failure" => %{} = failure}) do
    status = failure["status"]
    code = failure["code"]

    (is_integer(status) and (status in 500..599 or status == 429)) or
      PhotonDeliveryGuard.delivery_failure_code?(code)
  end

  defp delivery_state_failed?(_msg), do: false

  defp non_nanp_phone_handle?(handle) when is_binary(handle) do
    normalized = normalize_handle(handle) || String.trim(handle)
    String.starts_with?(normalized, "+") and not String.starts_with?(normalized, "+1")
  end

  defp non_nanp_phone_handle?(_handle), do: false

  @doc """
  Maps one received Photon Message to the transport-neutral iMessage event
  that `CommaWeb.IMessageIntegration.handle_event/1` handles.
  Read receipts, typing and other content without text or attachments map to `:ignore`.
  """
  def to_event(%{"id" => id, "sentBy" => sent_by, "space" => space, "content" => content} = msg)
      when is_binary(id) and is_map(sent_by) and is_map(space) and is_map(content) do
    participants = List.wrap(space["participantIds"])
    is_group = group_space?(space, participants)

    agent_user_id =
      if is_group do
        get_in(msg, ["receivedBy", "id"])
      else
        get_in(msg, ["receivedBy", "id"]) || Enum.find(participants, &(&1 != sent_by["id"]))
      end

    {text, attachments, mentions} = parse_content(content)

    bot_mentioned =
      is_binary(agent_user_id) and agent_user_id != "" and
        Enum.any?(mentions, &(&1["user"] == agent_user_id))

    if (text in [nil, ""] and attachments == []) or msg["status"] not in [nil, "received"] do
      :ignore
    else
      {:ok,
       %{
         "event_id" => id,
         "type" => "message",
         "transport" => "photon",
         "message" =>
           %{
             "message_id" => id,
             "sender_handle" => normalize_handle(sent_by["handle"]) || "",
             "chat_guid" => space["id"],
             "agent_user_id" => agent_user_id,
             "is_group" => is_group,
             "text" => text,
             "attachments" => attachments,
             "mentions" => mentions,
             "bot_mentioned" => bot_mentioned,
             "reply_to_message_id" => msg["parentMessageId"]
           }
           |> put_created_at(msg["createdAt"])
           |> put_message_transport(message_transport(msg))
       }}
    end
  end

  def to_event(_message), do: :ignore

  defp message_transport(msg) do
    case get_in(msg, ["metadata", "transport"]) do
      value when is_binary(value) ->
        case value |> String.trim() |> String.downcase() do
          "" -> nil
          normalized -> normalized
        end

      _other ->
        nil
    end
  end

  defp put_created_at(map, created_at) when is_binary(created_at) and created_at != "",
    do: Map.put(map, "created_at", created_at)

  defp put_created_at(map, _created_at), do: map

  defp put_message_transport(map, transport) when is_binary(transport),
    do: Map.put(map, "message_transport", transport)

  defp put_message_transport(map, _transport), do: map

  # Photon iMessage group spaces can list only the agent and one sender in
  # `participantIds`, so `space["kind"]` is authoritative when present.
  defp group_space?(%{"kind" => "direct"}, participants), do: length(participants) != 2

  defp group_space?(%{"kind" => kind}, _participants) when is_binary(kind) and kind != "",
    do: true

  defp group_space?(_space, participants), do: length(participants) != 2

  @doc """
  Parses Photon message content into `{text, attachments, mentions}`.
  Only `type: "text"` with `format: "xml"` is scanned for `<mention>` tags;
  all other formats yield `mentions == []`. Tags are tokenized before XML
  entities are unescaped so `&lt;mention ...&gt;` stays plain text.
  """
  def parse_content(%{"type" => "text", "format" => "xml", "text" => text})
      when is_binary(text) do
    cleaned = String.replace(text, <<0>>, "")
    {rendered, mentions} = parse_xml_text(cleaned)
    {rendered, [], mentions}
  end

  # Pasted text can hold NUL characters, which PostgreSQL text and jsonb refuse.
  # Keeping one would fail every later receiver pass.
  def parse_content(%{"type" => "text", "text" => text}) when is_binary(text),
    do: {String.replace(text, <<0>>, ""), [], []}

  # iMessage reports a voice memo as an `audio/*` attachment. The v2 schema
  # also reserves `voice` and `sticker` content types with the same attachment ID.
  def parse_content(%{"type" => type, "attachmentId" => id})
      when type in ["attachment", "voice", "sticker"] and is_binary(id) and id != "",
      do: {nil, [%{"attachment_id" => id}], []}

  def parse_content(%{"type" => "app"} = content) do
    layout = if is_map(content["layout"]), do: content["layout"], else: %{}

    text_parts =
      [
        layout["title"],
        layout["subtitle"],
        layout["imageTitle"],
        layout["imageSubtitle"],
        content["fallbackText"],
        content["url"]
      ]
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.map(&(&1 |> String.replace(<<0>>, "") |> String.trim()))
      |> Enum.uniq()

    text = if text_parts == [], do: nil, else: Enum.join(text_parts, " — ")

    attachments =
      case layout["imageAttachmentId"] do
        id when is_binary(id) and id != "" -> [%{"attachment_id" => id}]
        _ -> []
      end

    {text, attachments, []}
  end

  def parse_content(%{"type" => "group", "parts" => parts}) when is_list(parts) do
    parsed = Enum.map(parts, &parse_content/1)
    texts = parsed |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 in [nil, ""]))
    text = if texts == [], do: nil, else: Enum.join(texts, "\n")
    attachments = Enum.flat_map(parsed, &elem(&1, 1))
    mentions = Enum.flat_map(parsed, &elem(&1, 2))
    {text, attachments, mentions}
  end

  def parse_content(_content), do: {nil, [], []}

  # Hand-written XML lexical scanner: splits tags before unescaping XML entities
  # so escaped tags like `&lt;mention user="..."&gt;` can never forge a mention.
  defp parse_xml_text(binary) do
    tokens = tokenize_xml(binary, [])
    render_xml_tokens(tokens, [], [])
  end

  defp tokenize_xml(<<>>, acc), do: Enum.reverse(acc)

  defp tokenize_xml(binary, acc) do
    case :binary.match(binary, "<") do
      :nomatch ->
        Enum.reverse([{:text, binary} | acc])

      {0, 1} ->
        case scan_xml_tag(binary) do
          {:tag, inner, rest} ->
            tokenize_xml(rest, [{:tag, inner} | acc])

          :literal ->
            <<char::binary-size(1), rest::binary>> = binary
            tokenize_xml(rest, [{:text, char} | acc])
        end

      {pos, 1} ->
        <<head::binary-size(^pos), rest::binary>> = binary
        tokenize_xml(rest, [{:text, head} | acc])
    end
  end

  # Recognizes `<name ...>`, `</name>`, `<name .../>` where name starts with ASCII letter.
  defp scan_xml_tag(<<"</", first, _rest::binary>> = bin)
       when first in ?a..?z or first in ?A..?Z do
    find_tag_end(bin, 2, nil)
  end

  defp scan_xml_tag(<<"<", first, _rest::binary>> = bin)
       when first in ?a..?z or first in ?A..?Z do
    find_tag_end(bin, 1, nil)
  end

  defp scan_xml_tag(_bin), do: :literal

  defp find_tag_end(bin, pos, _quote)
       when pos >= byte_size(bin) or pos > @max_xml_tag_bytes,
       do: :literal

  defp find_tag_end(bin, pos, nil) do
    case :binary.at(bin, pos) do
      ?> ->
        inner = binary_part(bin, 1, pos - 1)
        rest = binary_part(bin, pos + 1, byte_size(bin) - pos - 1)
        {:tag, inner, rest}

      ?" ->
        find_tag_end(bin, pos + 1, ?")

      ?' ->
        find_tag_end(bin, pos + 1, ?')

      _ ->
        find_tag_end(bin, pos + 1, nil)
    end
  end

  defp find_tag_end(bin, pos, quote_char) do
    if :binary.at(bin, pos) == quote_char do
      find_tag_end(bin, pos + 1, nil)
    else
      find_tag_end(bin, pos + 1, quote_char)
    end
  end

  defp render_xml_tokens([], text_acc, mentions_acc) do
    text = text_acc |> Enum.reverse() |> IO.iodata_to_binary()
    {text, Enum.reverse(mentions_acc)}
  end

  defp render_xml_tokens([{:text, raw} | rest], text_acc, mentions_acc) do
    render_xml_tokens(rest, [unescape_xml(raw) | text_acc], mentions_acc)
  end

  defp render_xml_tokens([{:tag, inner} | rest], text_acc, mentions_acc) do
    case classify_tag(inner) do
      {:open, "mention", attrs} ->
        case take_until_close_mention(rest, []) do
          {:ok, inner_text, after_close} ->
            mention = build_mention(attrs, inner_text)

            mentions_acc =
              if is_map(mention), do: [mention | mentions_acc], else: mentions_acc

            rendered = format_mention_display(inner_text)
            render_xml_tokens(after_close, [rendered | text_acc], mentions_acc)

          :unclosed ->
            render_xml_tokens(rest, text_acc, mentions_acc)
        end

      _other_tag ->
        # Strip known/unknown XML tags (`<b>`, `<i>`, `<u>`, `<s>`, `<effect>`, `<emoji>`, closing tags), keeping inner text.
        render_xml_tokens(rest, text_acc, mentions_acc)
    end
  end

  defp take_until_close_mention([], _acc), do: :unclosed

  defp take_until_close_mention([{:tag, inner} | rest], acc) do
    case classify_tag(inner) do
      {:close, "mention"} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}

      _ ->
        take_until_close_mention(rest, acc)
    end
  end

  defp take_until_close_mention([{:text, raw} | rest], acc) do
    take_until_close_mention(rest, [unescape_xml(raw) | acc])
  end

  defp classify_tag(inner) do
    trimmed = String.trim(inner)

    cond do
      String.starts_with?(trimmed, "/") ->
        name =
          trimmed
          |> String.trim_leading("/")
          |> String.trim()
          |> String.downcase()

        {:close, name}

      String.ends_with?(trimmed, "/") ->
        {:self_closing, tag_name(trimmed)}

      true ->
        case Regex.run(~r/^([A-Za-z][A-Za-z0-9:_-]*)(?:\s+(.*))?$/s, trimmed) do
          [_, name] ->
            {:open, String.downcase(name), %{}}

          [_, name, attr_str] ->
            {:open, String.downcase(name), parse_xml_attrs(attr_str)}

          _ ->
            :other
        end
    end
  end

  defp tag_name(trimmed) do
    case Regex.run(~r/^([A-Za-z][A-Za-z0-9:_-]*)/, trimmed) do
      [_, name] -> String.downcase(name)
      _ -> ""
    end
  end

  defp parse_xml_attrs(str) do
    Regex.scan(~r/([A-Za-z][A-Za-z0-9:_-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/, str)
    |> Enum.reduce(%{}, fn
      [_, name, dq], acc -> Map.put(acc, String.downcase(name), unescape_xml(dq))
      [_, name, "", sq], acc -> Map.put(acc, String.downcase(name), unescape_xml(sq))
      [_, name, dq, _], acc -> Map.put(acc, String.downcase(name), unescape_xml(dq))
      _, acc -> acc
    end)
  end

  defp build_mention(attrs, display) do
    user = attrs["user"] && String.trim(attrs["user"])
    handle = normalize_handle(attrs["handle"])

    mention =
      %{}
      |> then(fn m ->
        if is_binary(user) and user != "", do: Map.put(m, "user", user), else: m
      end)
      |> then(fn m -> if is_binary(handle), do: Map.put(m, "handle", handle), else: m end)

    if map_size(mention) > 0 do
      if display != "", do: Map.put(mention, "display", display), else: mention
    else
      nil
    end
  end

  defp format_mention_display(""), do: ""
  defp format_mention_display("@" <> _ = display), do: display
  defp format_mention_display(display), do: "@" <> display

  defp unescape_xml(text) when is_binary(text) do
    Regex.replace(~r/&(amp|lt|gt|quot|apos);/, text, fn
      "&amp;" -> "&"
      "&lt;" -> "<"
      "&gt;" -> ">"
      "&quot;" -> "\""
      "&apos;" -> "'"
    end)
  end

  @doc "Reads attachment metadata: content type, file name and size."
  def get_attachment(attachment_id, opts \\ [])

  def get_attachment(attachment_id, opts)
      when is_binary(attachment_id) and attachment_id != "" do
    case request(
           :get,
           "/attachments/#{URI.encode_www_form(attachment_id)}",
           Keyword.take(opts, [:timeout_ms])
         ) do
      {:ok, %{"contentType" => type} = attachment} when is_binary(type) ->
        {:ok,
         %{
           "attachment_id" => attachment_id,
           "content_type" => type,
           "name" => attachment["filename"],
           "size" => attachment["sizeBytes"]
         }}

      {:ok, _body} ->
        {:error, :imessage_image_unavailable}

      error ->
        error
    end
  end

  def get_attachment(_attachment_id, _opts), do: {:error, :imessage_image_unavailable}

  @doc """
  Streams an attachment into a blob. A download larger than `max_bytes`
  stops and returns `{:size_limit, size, max_bytes}`.
  """
  def download_attachment(agent_id, attachment_id, max_bytes \\ @max_file_bytes)

  def download_attachment(agent_id, attachment_id, max_bytes)
      when is_binary(attachment_id) and attachment_id != "" do
    alias SalixStore.Blob
    state_key = {__MODULE__, SystemsRuntime.Proc.make_ref()}
    Process.put(state_key, Blob.put_stream_init(agent_id))

    try do
      with :ok <- require_configured() do
        response =
          Req.get(url("/attachments/#{URI.encode_www_form(attachment_id)}/content"),
            headers: headers(),
            retry: false,
            redirect: false,
            decode_body: false,
            receive_timeout: SystemsClock.timeout(@request_timeout_ms),
            plug: req_options()[:plug],
            into: fn {:data, chunk}, {req, resp} ->
              size = (resp.private[:photon_bytes] || 0) + byte_size(chunk)

              cond do
                resp.status != 200 ->
                  {:halt, {req, Req.Response.put_private(resp, :photon_error, true)}}

                size > max_bytes ->
                  {:halt,
                   {req,
                    Req.Response.put_private(resp, :photon_error, {:size_limit, size, max_bytes})}}

                true ->
                  case Blob.put_stream_step(Process.get(state_key), chunk) do
                    {:ok, state} ->
                      Process.put(state_key, state)
                      {:cont, {req, Req.Response.put_private(resp, :photon_bytes, size)}}

                    {:error, _, state} ->
                      Process.put(state_key, state)
                      {:halt, {req, Req.Response.put_private(resp, :photon_error, true)}}
                  end
              end
            end
          )

        case response do
          {:ok, %{status: 200, private: private}} when not is_map_key(private, :photon_error) ->
            with {:ok, ref} <- Blob.put_stream_finish(Process.get(state_key)) do
              Process.delete(state_key)
              {:ok, %{ref: ref, size: private[:photon_bytes] || 0}}
            end

          {:ok, %{private: %{photon_error: {:size_limit, _, _} = limit}}} ->
            {:error, limit}

          _ ->
            {:error, :imessage_image_unavailable}
        end
      end
    after
      if state = Process.get(state_key), do: Blob.put_stream_abort(state)
      Process.delete(state_key)
    end
  end

  def download_attachment(_agent_id, _attachment_id, _max_bytes),
    do: {:error, :imessage_image_unavailable}

  @doc """
  Streams an attachment directly into memory up to `max_bytes` without writing
  to blob storage. Intended for stateless, short-lived inspection such as group
  reply image previews.
  """
  def download_attachment_bytes(
        attachment_id,
        max_bytes \\ @max_model_image_source_bytes,
        opts \\ []
      )

  def download_attachment_bytes(attachment_id, max_bytes, opts)
      when is_binary(attachment_id) and attachment_id != "" and is_integer(max_bytes) and
             max_bytes > 0 do
    timeout_ms = Keyword.get(opts, :timeout_ms, @model_image_timeout_ms)
    deadline_ms = opts[:deadline_ms]

    with :ok <- require_configured() do
      fetch = fn ->
        Req.get(url("/attachments/#{URI.encode_www_form(attachment_id)}/content"),
          headers: headers(),
          retry: false,
          redirect: false,
          decode_body: false,
          receive_timeout: SystemsClock.timeout(timeout_ms),
          plug: req_options()[:plug],
          into: fn {:data, chunk}, {req, resp} ->
            size = (resp.private[:photon_bytes] || 0) + byte_size(chunk)

            cond do
              resp.status != 200 ->
                {:halt, {req, Req.Response.put_private(resp, :photon_error, true)}}

              is_integer(deadline_ms) and SystemsClock.monotonic_time(:millisecond) >= deadline_ms ->
                {:halt, {req, Req.Response.put_private(resp, :photon_error, :timeout)}}

              size > max_bytes ->
                {:halt,
                 {req,
                  Req.Response.put_private(resp, :photon_error, {:size_limit, size, max_bytes})}}

              true ->
                chunks = [chunk | resp.private[:photon_chunks] || []]

                resp =
                  resp
                  |> Req.Response.put_private(:photon_bytes, size)
                  |> Req.Response.put_private(:photon_chunks, chunks)

                {:cont, {req, resp}}
            end
          end
        )
      end

      response =
        case SystemsClock.run_bounded(fetch, timeout_ms) do
          {:ok, result} -> result
          _exit_or_timeout -> {:error, :timeout}
        end

      case response do
        {:ok, %{status: 200, private: private}} when not is_map_key(private, :photon_error) ->
          bytes =
            private |> Map.get(:photon_chunks, []) |> Enum.reverse() |> IO.iodata_to_binary()

          {:ok, bytes}

        {:ok, %{private: %{photon_error: {:size_limit, _, _} = limit}}} ->
          {:error, limit}

        {:ok, %{private: %{photon_error: :timeout}}} ->
          {:error, :timeout}

        {:error, :timeout} ->
          {:error, :timeout}

        _ ->
          {:error, :imessage_image_unavailable}
      end
    end
  end

  def download_attachment_bytes(_attachment_id, _max_bytes, _opts),
    do: {:error, :imessage_image_unavailable}

  @doc """
  Fetches a static image attachment from Photon and prepares a bounded preview
  (converting HEIC/HEIF/BMP/TIFF/AVIF and scaling large images via
  `SalixMedia.ImageInput`) suitable for inline multimodal LLM input.
  """
  def fetch_image_for_model(attachment_id, opts \\ [])

  def fetch_image_for_model(attachment_id, opts)
      when is_binary(attachment_id) and attachment_id != "" do
    get_fun = Keyword.get(opts, :get_attachment, &get_attachment/1)
    download_fun = Keyword.get(opts, :download_bytes, &download_attachment_bytes/3)
    prepare_fun = Keyword.get(opts, :prepare_image, &SalixMedia.ImageInput.prepare/2)
    max_source_bytes = Keyword.get(opts, :max_source_bytes, @max_model_image_source_bytes)

    with {:ok, meta} <- get_fun.(attachment_id),
         :ok <- check_model_image_size(meta["size"], max_source_bytes),
         {:ok, mime} <- model_image_mime(meta["content_type"], meta["name"]),
         {:ok, bytes} <- download_fun.(attachment_id, max_source_bytes, opts),
         {:ok, preview, preview_mime} <- prepare_fun.(bytes, mime) do
      {:ok,
       %{
         attachment_id: attachment_id,
         mime: preview_mime,
         data: preview,
         name: meta["name"]
       }}
    end
  end

  def fetch_image_for_model(_attachment_id, _opts), do: {:error, :imessage_image_unavailable}

  @doc """
  Fetches a Photon attachment for model input: prepares static images through
  `SalixMedia.ImageInput` and short videos (`.mp4`/`.mov`/`.m4v`/`.webm`/`.mkv`,
  up to 25 MiB) into sampled keyframes via `SalixMedia.VideoInput`. Non-visual,
  oversized, or unreadable attachments return `{:unreadable, meta}` with explicit
  metadata and failure reason instead of an opaque error.
  """
  def fetch_media_for_model(attachment_id, opts \\ [])

  def fetch_media_for_model(attachment_id, opts)
      when is_binary(attachment_id) and attachment_id != "" do
    download_fun = Keyword.get(opts, :download_bytes, &download_attachment_bytes/3)
    prepare_fun = Keyword.get(opts, :prepare_image, &SalixMedia.ImageInput.prepare/2)

    extract_video_fun =
      Keyword.get(opts, :extract_video_frames, &SalixMedia.VideoInput.extract_frames/3)

    max_image_bytes = Keyword.get(opts, :max_source_bytes, @max_model_image_source_bytes)

    max_video_bytes =
      Keyword.get(opts, :max_video_source_bytes, SalixMedia.VideoInput.max_source_bytes())

    max_video_frames = Keyword.get(opts, :max_video_frames, 4)

    with {:ok, meta_timeout} <- stage_timeout_ms(opts, @model_image_timeout_ms),
         {:ok, meta} when is_map(meta) <- fetch_attachment_meta(attachment_id, meta_timeout, opts) do
      content_type = meta["content_type"]
      name = meta["name"]
      size = meta["size"]

      cond do
        match?({:ok, _mime}, model_image_mime(content_type, name)) ->
          {:ok, mime} = model_image_mime(content_type, name)

          with {:ok, dl_timeout} <- stage_timeout_ms(opts, @model_image_timeout_ms),
               :ok <- check_model_image_size(size, max_image_bytes),
               {:ok, bytes} <-
                 download_fun.(
                   attachment_id,
                   max_image_bytes,
                   Keyword.put(opts, :timeout_ms, dl_timeout)
                 ),
               {:ok, preview, preview_mime} <- prepare_fun.(bytes, mime) do
            {:ok,
             %{
               kind: :image,
               attachment_id: attachment_id,
               mime: preview_mime,
               data: preview,
               name: name,
               size: size
             }}
          else
            {:error, reason} ->
              {:unreadable,
               unreadable_media(
                 attachment_id,
                 "image",
                 meta,
                 normalize_media_error(reason)
               )}
          end

        match?({:ok, _mime}, SalixMedia.VideoInput.mime_for(content_type, name)) ->
          {:ok, mime} = SalixMedia.VideoInput.mime_for(content_type, name)
          extract_frames? = Keyword.get(opts, :extract_frames, true)

          with {:ok, dl_timeout} <- stage_timeout_ms(opts, 20_000),
               :ok <- check_model_image_size(size, max_video_bytes),
               {:ok, bytes} <-
                 download_fun.(
                   attachment_id,
                   max_video_bytes,
                   Keyword.put(opts, :timeout_ms, dl_timeout)
                 ) do
            cond do
              not extract_frames? ->
                {:unreadable,
                 unreadable_media(
                   attachment_id,
                   "video",
                   meta,
                   :preview_budget_exceeded
                 )
                 |> Map.put(:raw_bytes, bytes)}

              deadline_insufficient?(opts[:deadline_ms], 1_000) ->
                {:unreadable,
                 unreadable_media(
                   attachment_id,
                   "video",
                   meta,
                   :video_preview_timeout
                 )
                 |> Map.put(:raw_bytes, bytes)}

              true ->
                extract_opts =
                  [max_frames: max_video_frames]
                  |> Keyword.merge(
                    Keyword.take(opts, [:deadline_ms, :probe_timeout_ms, :extract_timeout_ms])
                  )

                case extract_video_fun.(bytes, mime, extract_opts) do
                  {:ok, extracted} ->
                    {:ok,
                     %{
                       kind: :video,
                       attachment_id: attachment_id,
                       mime: mime,
                       name: name,
                       size: size || byte_size(bytes),
                       duration_ms: extracted.duration_ms,
                       has_audio?: extracted.has_audio?,
                       frames: extracted.frames,
                       raw_bytes: bytes
                     }}

                  {:error, reason} ->
                    {:unreadable,
                     unreadable_media(
                       attachment_id,
                       "video",
                       meta,
                       normalize_media_error(reason)
                     )
                     |> Map.put(:raw_bytes, bytes)}
                end
            end
          else
            {:error, reason} ->
              {:unreadable,
               unreadable_media(
                 attachment_id,
                 "video",
                 meta,
                 normalize_media_error(reason)
               )}
          end

        true ->
          {:unreadable,
           unreadable_media(
             attachment_id,
             classify_media_kind(content_type, name),
             meta,
             :unsupported_format
           )}
      end
    else
      {:error, reason} ->
        {:unreadable,
         %{
           attachment_id: attachment_id,
           kind: "attachment",
           name: nil,
           mime: nil,
           size: nil,
           reason: normalize_media_error(reason)
         }}
    end
  end

  def fetch_media_for_model(_attachment_id, _opts) do
    {:unreadable,
     %{
       attachment_id: nil,
       kind: "attachment",
       name: nil,
       mime: nil,
       size: nil,
       reason: :unavailable
     }}
  end

  defp fetch_attachment_meta(attachment_id, timeout_ms, opts) do
    case Keyword.fetch(opts, :get_attachment) do
      {:ok, fun} when is_function(fun, 1) -> fun.(attachment_id)
      {:ok, fun} when is_function(fun, 2) -> fun.(attachment_id, timeout_ms: timeout_ms)
      :error -> get_attachment(attachment_id, timeout_ms: timeout_ms)
    end
  end

  defp stage_timeout_ms(opts, default_ms) do
    case opts[:deadline_ms] do
      deadline_ms when is_integer(deadline_ms) ->
        remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :video_preview_timeout}
        else
          {:ok, min(default_ms, remaining)}
        end

      _ ->
        {:ok, Keyword.get(opts, :timeout_ms, default_ms)}
    end
  end

  defp deadline_insufficient?(deadline_ms, min_ms) when is_integer(deadline_ms) do
    deadline_ms - SystemsClock.monotonic_time(:millisecond) < min_ms
  end

  defp deadline_insufficient?(_deadline_ms, _min_ms), do: false

  defp unreadable_media(attachment_id, kind, meta, reason) do
    %{
      attachment_id: attachment_id,
      kind: kind,
      name: meta["name"],
      mime: normalize_image_mime(meta["content_type"]),
      size: meta["size"],
      reason: reason
    }
  end

  defp normalize_media_error({:size_limit, _, _}), do: :oversized
  defp normalize_media_error(:imessage_image_unavailable), do: :unavailable
  defp normalize_media_error(reason) when is_atom(reason), do: reason
  defp normalize_media_error(_reason), do: :unavailable

  defp classify_media_kind(content_type, name) do
    mime = normalize_image_mime(content_type) || ""

    ext =
      if is_binary(name),
        do: name |> String.trim() |> Path.extname() |> String.downcase(),
        else: ""

    cond do
      mime == "image/gif" or ext == ".gif" -> "gif"
      String.starts_with?(mime, "video/") -> "video"
      String.starts_with?(mime, "audio/") -> "audio"
      mime == "application/pdf" or ext == ".pdf" -> "pdf"
      String.starts_with?(mime, "image/") -> "image"
      true -> "file"
    end
  end

  defp check_model_image_size(size, max_bytes) when is_integer(size) and size > max_bytes,
    do: {:error, :oversized}

  defp check_model_image_size(_size, _max_bytes), do: :ok

  defp model_image_mime(content_type, name) do
    normalized = normalize_image_mime(content_type)

    cond do
      is_binary(normalized) and MapSet.member?(@model_image_mimes, normalized) ->
        {:ok, normalized}

      normalized in [nil, "", "application/octet-stream"] ->
        extension_image_mime(name)

      true ->
        {:error, :unsupported_format}
    end
  end

  defp normalize_image_mime(value) when is_binary(value) do
    case value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase() do
      "image/jpg" -> "image/jpeg"
      "" -> nil
      other -> other
    end
  end

  defp normalize_image_mime(_value), do: nil

  defp extension_image_mime(name) when is_binary(name) do
    ext = name |> String.trim() |> Path.extname() |> String.downcase()

    case Map.fetch(@model_image_extensions, ext) do
      {:ok, mime} -> {:ok, mime}
      :error -> {:error, :unsupported_format}
    end
  end

  defp extension_image_mime(_name), do: {:error, :unsupported_format}

  # ---- send ----

  @doc """
  Sends text with an optional parent. An explicit unsupported-reply refusal permits one ordinary send.

  An unknown outcome carries a `resend_token`. A later call with the same text
  and that token first looks for the text among the Messages Photon sent, and
  sends only when it is not there, with the idempotency key and parent of the
  first send.
  """
  def send_text(sender_id, space_id, text, parent_id \\ nil, resend_token \\ nil)

  def send_text(sender_id, space_id, text, parent_id, nil),
    do: send_content(sender_id, space_id, text_content(text), parent_id)

  def send_text(sender_id, space_id, text, new_parent_id, resend_token) do
    content = text_content(text)

    with {:ok, key, since, parent_id} <- parse_resend_token(resend_token) do
      case find_sent(sender_id, space_id, text, since, nil, @resend_pages) do
        {:ok, id} ->
          {:ok, %{"id" => id, "message_id" => id, "resend" => "already_sent"}}

        # Photon answers a repeated key with the failed Message, so use a new key.
        :failed ->
          send_content(sender_id, space_id, content, parent_id)

        :none ->
          case send_content(sender_id, space_id, content, parent_id, key, since) do
            # The text is not the text of the token. Photon sent nothing: send it as a new text.
            {:error, %{"provider_code" => "IDEMPOTENCY_KEY_REUSED"}} ->
              with {:ok, message} <- send_content(sender_id, space_id, content, new_parent_id) do
                {:ok, Map.put(message, "resend", "sent_as_new_text")}
              end

            result ->
              result
          end

        :unverified ->
          offer_resend(SalixIM.IMessageRelay.delivery_unknown(), content, key, since, parent_id)
      end
    end
  end

  defp text_content(text), do: %{"type" => "text", "format" => "plain", "text" => text}

  @doc """
  Sends text with a caller-supplied deterministic idempotency key.
  If Photon reports `IDEMPOTENCY_KEY_REUSED`, treats the message as already
  sent rather than resending or failing.
  """
  def send_text_idempotent(sender_id, space_id, text, parent_id, idempotency_key)
      when is_binary(sender_id) and sender_id != "" and
             is_binary(space_id) and space_id != "" and
             is_binary(text) and text != "" and
             (is_nil(parent_id) or is_binary(parent_id)) and
             is_binary(idempotency_key) and idempotency_key != "" do
    case send_content(sender_id, space_id, text_content(text), parent_id, idempotency_key, nil) do
      {:error, %{"provider_code" => "IDEMPOTENCY_KEY_REUSED"}} ->
        {:ok, %{"idempotency_key" => idempotency_key, "already_sent" => true}}

      other ->
        other
    end
  end

  defp resend_token(key, since, parent_id) do
    %{"k" => key, "t" => since, "p" => parent_id}
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  defp parse_resend_token(token) do
    with true <- is_binary(token),
         {:ok, json} <- Base.url_decode64(token, padding: false),
         {:ok, %{"k" => "comma-send-" <> _ = key, "t" => since} = fields}
         when is_integer(since) and byte_size(key) <= 64 <- Jason.decode(json),
         parent_id when is_nil(parent_id) or is_binary(parent_id) <- fields["p"] do
      if SystemsClock.system_time(:millisecond) - since > @resend_max_age_ms do
        not_sent(
          "imessage_resend_expired",
          "This resend_token is older than 24 hours. Nothing was sent. Do not send that text again."
        )
      else
        {:ok, key, since, parent_id}
      end
    else
      _ ->
        not_sent(
          "imessage_resend_token_invalid",
          "resend_token is not a token from an imessage_delivery_unknown result. Nothing was sent."
        )
    end
  end

  # Looks for the text among the Messages this sender sent to the Space since
  # the first send. Photon lists are eventually consistent: the idempotency key
  # covers a Message that is not listed yet.
  defp find_sent(sender_id, space_id, text, since, page_token, pages) do
    created_since = DateTime.from_unix!(since - @resend_skew_ms, :millisecond)

    case list_messages("sent", created_since, page_token) do
      {:ok, items, next} ->
        found =
          Enum.filter(
            items,
            &match?(
              %{
                "id" => id,
                "space" => %{"id" => ^space_id},
                "sentBy" => %{"id" => ^sender_id},
                "content" => %{"type" => "text", "text" => ^text}
              }
              when is_binary(id) and id != "",
              &1
            )
          )

        cond do
          sent = Enum.find(found, &(&1["status"] != "failed")) -> {:ok, sent["id"]}
          found != [] -> :failed
          is_nil(next) -> :none
          pages > 1 -> find_sent(sender_id, space_id, text, since, next, pages - 1)
          true -> :unverified
        end

      _ ->
        :unverified
    end
  end

  defp offer_resend(
         {:error, %{"code" => "imessage_delivery_unknown"} = unknown},
         %{"type" => "text"},
         key,
         since,
         parent_id
       ) do
    {:error,
     Map.merge(unknown, %{
       "resend_token" => resend_token(key, since, parent_id),
       "message" =>
         "Photon did not acknowledge this send. The message may already have been sent. " <>
           "Do not send it again in this turn, send a failure notice, or claim delivery. " <>
           "End this turn now with end_turn and outcome=blocked. " <>
           "Use a private reason: iMessage delivery is unknown. " <>
           "Do not ask through iMessage or wait_for a human response. " <>
           "This stops only this send. When the person writes again and this text still matters, " <>
           "first call imessage.send_message with exactly this text and this resend_token. " <>
           "That call sends the text only if Photon does not have it. " <>
           "Then answer the new message in a second call without the token."
     })}
  end

  defp offer_resend(result, _content, _key, _since, _parent_id), do: result

  @doc """
  Adds a tapback (`❤️ 👍 👎 😂 ‼️ ❓`) or emoji reaction on `parent_id`.
  Photon removes a reaction only by the reaction's own Message ID. Comma does
  not keep that ID, so a removal is refused before any request.
  """
  def send_reaction(sender_id, space_id, parent_id, emoji, "add") do
    send_content(
      sender_id,
      space_id,
      %{"type" => "reaction", "reaction" => emoji},
      parent_id
    )
  end

  def send_reaction(_sender_id, _space_id, _parent_id, _emoji, "remove"),
    do: reaction_unsupported(%{})

  @doc "Reads one Message, for a reply or quote target."
  def get_message(message_id) when is_binary(message_id) and message_id != "" do
    case request(:get, "/messages/#{URI.encode_www_form(message_id)}") do
      {:ok, %{"id" => id} = message} when is_binary(id) -> {:ok, message}
      {:ok, _body} -> {:error, :imessage_unavailable}
      error -> error
    end
  end

  def get_message(_message_id), do: {:error, {:photon, 404, %{"code" => "MESSAGE_NOT_FOUND"}}}

  @doc """
  Starts (`true`) or stops (`false`) the line's typing indicator in a Space
  via `POST /messages` with `content.type == "typing"`.
  Photon answers 202 and does not refresh it: the caller repeats `true`.
  The request waits at most 2 seconds, because typing is presentation only.
  """
  def set_typing(sender_id, space_id, typing?) when is_boolean(typing?) do
    case request(:post, "/messages",
           json: %{
             "senderId" => sender_id,
             "spaceId" => space_id,
             "content" => %{"type" => "typing", "active" => typing?}
           },
           timeout_ms: 2_000,
           receive_timeout: SystemsClock.timeout(2_000),
           connect_options: [timeout: 2_000]
         ) do
      {:ok, _message} -> :ok
      error -> error
    end
  end

  @doc """
  Uploads the image, then sends it. An upload failure sends nothing.
  """
  def send_image(sender_id, space_id, upload, parent_id \\ nil) do
    if byte_size(upload.data) > @max_image_bytes do
      {:error, :imessage_image_too_large}
    else
      key = idempotency_key("send")
      filename = upload.filename || "image"

      with_reserved_upload(
        space_id,
        key,
        fn ->
          case upload_attachment(
                 filename,
                 byte_size(upload.data),
                 [upload.data],
                 @request_timeout_ms
               ) do
            {:ok, attachment_id} -> {:ok, attachment_id}
            {:error, :too_large} -> {:error, :imessage_image_too_large}
            {:error, _} -> {:error, :imessage_image_unavailable}
          end
        end,
        fn attachment_id, reservation ->
          send_attachment(sender_id, space_id, attachment_id, parent_id, key, reservation)
        end
      )
    end
  end

  @doc """
  Uploads a file of any type from a stream of `size` bytes, then sends it.
  The upload streams the bytes and does not hold the whole file in memory.
  A file over `max_file_bytes/0` or an empty file is refused before any request.
  An upload failure sends nothing.
  """
  def send_file(sender_id, space_id, file, parent_id \\ nil)

  def send_file(_sender_id, _space_id, %{size: size}, _parent_id)
      when not is_integer(size) or size <= 0,
      do: not_sent("imessage_file_empty", "The file is empty. Nothing was sent.")

  def send_file(_sender_id, _space_id, %{size: size}, _parent_id)
      when size > @max_file_bytes,
      do: file_too_large(size)

  def send_file(sender_id, space_id, %{stream: stream, size: size} = file, parent_id) do
    key = idempotency_key("send")
    filename = Path.basename(to_string(file[:filename] || "file"))

    with_reserved_upload(
      space_id,
      key,
      fn ->
        case upload_attachment(filename, size, stream, @upload_timeout_ms) do
          {:ok, attachment_id} ->
            {:ok, attachment_id}

          {:error, :too_large} ->
            file_too_large(size)

          {:error, _} ->
            # The upload did not finish, so no Message names the file.
            {:error,
             %{
               "code" => "imessage_upload_failed",
               "delivery_status" => "not_sent",
               "retryable" => true,
               "message" => "Photon did not accept the file upload. Nothing was sent."
             }}
        end
      end,
      fn attachment_id, reservation ->
        send_attachment(sender_id, space_id, attachment_id, parent_id, key, reservation)
      end
    )
  end

  defp file_too_large(size) do
    not_sent(
      "imessage_file_too_large",
      "The file is #{size} bytes. iMessage files are limited to #{@max_file_bytes} bytes (100 MiB). " <>
        "Nothing was sent. Send a smaller or compressed file, or a link."
    )
  end

  defp not_sent(code, message),
    do:
      {:error,
       %{
         "code" => code,
         "delivery_status" => "not_sent",
         "retryable" => false,
         "message" => message
       }}

  defp send_attachment(sender_id, space_id, attachment_id, parent_id, key, reservation) do
    send_content(
      sender_id,
      space_id,
      %{"type" => "attachment", "attachmentId" => attachment_id},
      parent_id,
      key,
      nil,
      reservation: reservation
    )
  end

  # One multipart/related request: JSON metadata, then the file bytes.
  # `body` is iodata parts or a stream; its byte count must equal `size`.
  defp upload_attachment(filename, size, body, timeout_ms) do
    content_type = content_type(filename)
    boundary = Base.encode16(SystemsRuntime.Proc.random_bytes(16), case: :lower)

    meta =
      Jason.encode!(%{
        "contentType" => content_type,
        "sizeBytes" => size,
        "filename" => Path.basename(filename)
      })

    head =
      IO.iodata_to_binary([
        "--#{boundary}\r\ncontent-type: application/json\r\n\r\n",
        meta,
        "\r\n--#{boundary}\r\ncontent-type: #{content_type}\r\n\r\n"
      ])

    tail = "\r\n--#{boundary}--\r\n"

    case request(:post, "/attachments",
           body: Stream.concat([[head], body, [tail]]),
           timeout_ms: timeout_ms,
           headers: [
             {"content-type", "multipart/related; boundary=#{boundary}"},
             {"content-length", Integer.to_string(byte_size(head) + size + byte_size(tail))},
             {"idempotency-key", idempotency_key("upload")}
           ]
         ) do
      {:ok, %{"id" => id}} when is_binary(id) and id != "" -> {:ok, id}
      {:error, {:photon, 413, _}} -> {:error, :too_large}
      _ -> {:error, :unavailable}
    end
  end

  defp reserve_send(space_id, key) do
    if configured?(), do: PhotonDeliveryGuard.admit_send(space_id, key), else: {:ok, :bypassed}
  end

  defp with_reserved_upload(space_id, key, upload_fun, send_fun) do
    with {:ok, reservation} <- reserve_send(space_id, key) do
      uploaded =
        try do
          upload_fun.()
        rescue
          exception ->
            PhotonDeliveryGuard.release_send(space_id, reservation)
            reraise exception, __STACKTRACE__
        catch
          kind, reason ->
            PhotonDeliveryGuard.release_send(space_id, reservation)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      case uploaded do
        {:ok, attachment_id} ->
          send_fun.(attachment_id, reservation)

        error ->
          PhotonDeliveryGuard.release_send(space_id, reservation)
          error
      end
    end
  end

  defp send_content(
         sender_id,
         space_id,
         content,
         parent_id,
         explicit_key \\ nil,
         since \\ nil,
         opts \\ []
       ) do
    with :ok <- require_configured() do
      body = %{"spaceId" => space_id, "senderId" => sender_id, "content" => content}
      body = if parent_id, do: Map.put(body, "parentMessageId", parent_id), else: body

      key = explicit_key || idempotency_key("send")
      since = since || SystemsClock.system_time(:millisecond)

      with {:ok, reservation} <- acquire_send_reservation(space_id, key, opts) do
        deadline = SystemsClock.monotonic_time(:millisecond) + @send_budget_ms
        result = post_message(body, key, deadline, 1)

        # These observed v2 refusals prove that the reply send was rejected before
        # dispatch. Never downgrade an ambiguous send.
        case result do
          {:error,
           {:photon, 409,
            %{
              "code" => "SPACE_NOT_SENDABLE",
              "detail" => "Replies are not supported for this Space"
            } =
                problem}}
          when is_binary(parent_id) ->
            reply_fallback_or_reject(
              sender_id,
              space_id,
              content,
              explicit_key,
              since,
              problem,
              reservation
            )

          {:error, {:photon, 422, %{"code" => "MESSAGE_TYPE_UNSUPPORTED"} = problem}}
          when is_binary(parent_id) ->
            reply_fallback_or_reject(
              sender_id,
              space_id,
              content,
              explicit_key,
              since,
              problem,
              reservation
            )

          {:error, {:photon, 422, %{"code" => "UNSUPPORTED_CONTENT"} = problem}} ->
            outcome =
              if content["type"] == "reaction",
                do: reaction_unsupported(problem),
                else: sent(result, space_id, content)

            maybe_release_reservation(space_id, reservation, outcome)
            outcome

          _ ->
            outcome =
              result |> sent(space_id, content) |> offer_resend(content, key, since, parent_id)

            maybe_release_reservation(space_id, reservation, outcome)
            outcome
        end
      end
    end
  end

  defp acquire_send_reservation(space_id, key, opts) do
    case Keyword.fetch(opts, :reservation) do
      {:ok, reservation} -> PhotonDeliveryGuard.revalidate_send(space_id, reservation, key)
      :error -> PhotonDeliveryGuard.admit_send(space_id, key)
    end
  end

  defp maybe_release_reservation(space_id, reservation, outcome) do
    case outcome do
      {:error, %{"delivery_status" => "not_sent"}} ->
        PhotonDeliveryGuard.release_send(space_id, reservation)

      {:error, :imessage_unavailable} ->
        PhotonDeliveryGuard.release_send(space_id, reservation)

      _ ->
        :ok
    end
  end

  defp reply_fallback_or_reject(
         sender_id,
         space_id,
         content,
         explicit_key,
         since,
         problem,
         reservation
       ) do
    case content["type"] do
      type when type in ["text", "attachment"] ->
        fallback_key =
          if is_binary(explicit_key) and explicit_key != "",
            do: binary_part(explicit_key, 0, min(byte_size(explicit_key), 58)) <> "-plain",
            else: idempotency_key("send")

        with {:ok, message} <-
               send_content(sender_id, space_id, content, nil, fallback_key, since,
                 reservation: reservation
               ) do
          {:ok, Map.put(message, "reply_fallback", "ordinary_message")}
        end

      "reaction" ->
        outcome = reaction_unsupported(problem)
        maybe_release_reservation(space_id, reservation, outcome)
        outcome
    end
  end

  # Photon keeps the result of a send under its idempotency key, so a repeat
  # with the same key and body cannot send a second Message.
  defp post_message(body, key, deadline, attempt) do
    left = deadline - SystemsClock.monotonic_time(:millisecond)

    result =
      request(:post, "/messages",
        json: body,
        headers: [{"idempotency-key", key}],
        timeout_ms: left |> min(@request_timeout_ms) |> max(1_000)
      )

    if unacknowledged?(result) and attempt < @send_attempts and
         deadline - SystemsClock.monotonic_time(:millisecond) > @send_retry_delay_ms + 1_000 do
      SystemsClock.sleep(@send_retry_delay_ms)
      post_message(body, key, deadline, attempt + 1)
    else
      result
    end
  end

  # No answer, or an answer that does not say whether Photon took the send.
  defp unacknowledged?({:error, {:photon, status, problem}}),
    do: status in [:transport, 408, 502, 503, 504] or send_in_progress?(status, problem)

  defp unacknowledged?(_result), do: false

  # The first request with this key is still running in Photon.
  defp send_in_progress?(status, problem),
    do: status == 409 and problem["code"] == "IDEMPOTENCY_REQUEST_IN_PROGRESS"

  defp reaction_unsupported(problem) do
    rejected(
      "imessage_reaction_unsupported",
      "Photon does not support this reaction in this chat. Nothing was sent. " <>
        "Do not retry the reaction or reconnect. You can send an ordinary text answer.",
      problem
    )
  end

  # A 2xx replay can return a Message that already settled as failed.
  defp sent({:ok, %{"id" => id, "status" => "failed"} = message}, _space_id, _content)
       when is_binary(id) and id != "" do
    problem = if is_map(message["failure"]), do: message["failure"], else: %{}
    status = problem["status"]

    if is_integer(status) and status in 400..499 and status != 408 do
      rejected(
        "imessage_send_rejected",
        "Photon refused this iMessage send (#{problem["code"] || status}). Nothing was sent. " <>
          "Do not retry the same send. Check the provider reason before changing the connection.",
        problem
      )
    else
      unknown({:error, {:photon, status || :failed, problem}})
    end
  end

  # A clear 4xx means Photon refused the request before acceptance.
  defp sent({:ok, %{"id" => id} = message}, space_id, content)
       when is_binary(id) and id != "" do
    Logger.info("imessage_photon_message_accepted",
      message_id: id,
      space_id: bounded_field_text(space_id_from(message) || space_id, 128),
      content_type:
        bounded_field_text(
          content_type_from(message) || (is_map(content) && content["type"]),
          64
        ),
      message_status: bounded_field_text(message["status"], 64),
      message_transport: message_transport(message)
    )

    {:ok, Map.put(message, "message_id", id)}
  end

  defp sent({:error, :imessage_unavailable} = error, _space_id, _content), do: error

  defp sent(
         {:error, {:photon, 409, %{"code" => "IDEMPOTENCY_REQUEST_IN_PROGRESS"}}} = result,
         _space_id,
         _content
       ),
       do: unknown(result)

  defp sent({:error, {:photon, status, problem}}, _space_id, _content)
       when status in 400..499 and status != 408 do
    rejected(
      "imessage_send_rejected",
      "Photon refused this iMessage send (#{problem["code"] || status}). Nothing was sent. " <>
        "Do not retry the same send. Check the provider reason before changing the connection.",
      problem
    )
  end

  defp sent(result, _space_id, _content), do: unknown(result)

  # The log names what Photon answered. The Agent gets only the outcome.
  defp unknown(result) do
    {status, problem} =
      case result do
        {:error, {:photon, status, %{} = problem}} -> {status, problem}
        _accepted_without_id -> {:no_message_id, %{}}
      end

    Logger.warning("imessage_photon_send_unacknowledged",
      status: status,
      provider_code: problem["code"],
      provider_request_id: problem["requestId"]
    )

    SalixIM.IMessageRelay.delivery_unknown()
  end

  defp rejected(code, message, problem) do
    {:error,
     %{
       "code" => code,
       "delivery_status" => "not_sent",
       "retryable" => false,
       "message" => message,
       "provider_code" => problem["code"],
       "provider_detail" => problem["detail"],
       "provider_request_id" => problem["requestId"]
     }
     |> Map.reject(fn {_key, value} -> is_nil(value) end)}
  end

  # ---- HTTP ----

  defp request(method, path, opts \\ []) do
    observe("imessage_photon_request", fn -> do_request(method, path, opts) end)
  end

  defp do_request(method, path, opts) do
    with :ok <- require_configured() do
      {extra_headers, opts} = Keyword.pop(opts, :headers, [])
      {timeout_ms, opts} = Keyword.pop(opts, :timeout_ms, @request_timeout_ms)

      options =
        Keyword.merge(
          [
            method: method,
            url: url(path),
            headers: headers() ++ extra_headers,
            retry: false,
            redirect: false,
            decode_body: false,
            receive_timeout: SystemsClock.timeout(timeout_ms),
            connect_options: [timeout: 5_000]
          ],
          Keyword.merge(req_options(), opts)
        )

      response =
        case SystemsClock.run_bounded(fn -> Req.request(options) end, timeout_ms) do
          {:ok, response} -> response
          _exit_or_timeout -> {:error, :timeout}
        end

      case response do
        {:ok, %{status: status, body: body}} when status in 200..299 ->
          case decode(body) do
            %{} = map -> {:ok, map}
            _ -> {:error, {:photon, status, %{}}}
          end

        {:ok, %{status: status, body: body}} ->
          {:error, {:photon, status, problem_details(decode(body))}}

        _ ->
          {:error, {:photon, :transport, %{}}}
      end
    end
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp decode(body), do: body

  defp problem_details(body) when is_map(body) do
    for key <- ["code", "detail", "requestId"],
        value = body[key],
        is_binary(value),
        into: %{},
        do: {key, String.slice(value, 0, 1_000)}
  end

  defp problem_details(_body), do: %{}

  defp observe(operation, fun) do
    started = SystemsClock.monotonic_time()
    result = fun.()
    outcome = if match?({:ok, _}, result), do: "ok", else: "unavailable"
    emit(operation, outcome, started)
    result
  end

  defp emit(operation, outcome, started) do
    SystemsRuntime.Telemetry.execute(
      [:salix, :operation, :stop],
      %{duration: SystemsClock.monotonic_time() - started},
      %{component: "salix_im", operation: operation, surface: "comma", outcome: outcome}
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp idempotency_key(kind),
    do:
      "comma-#{kind}-" <>
        Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

  defp require_configured, do: if(configured?(), do: :ok, else: {:error, :imessage_unavailable})
  defp req_options, do: config()[:req_options] || []

  defp url(path) do
    base = String.trim_trailing(config()[:base_url] || @base_url, "/")
    base <> "/v1/projects/" <> URI.encode_www_form(project_id()) <> path
  end

  defp headers, do: [{"authorization", "Bearer " <> config()[:api_key]}]
end
