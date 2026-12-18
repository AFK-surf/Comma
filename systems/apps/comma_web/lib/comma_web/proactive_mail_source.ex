defmodule CommaWeb.ProactiveMailSource do
  @moduledoc "Bounded Gmail reads through the existing account-pinned Composio proxy."

  alias CommaWeb.ProactiveMailBounds

  @max_messages 20
  @max_text_bytes 8_000
  @max_thread_bytes 12_000

  # The native endpoint supplies MIME and thread identity together. Composio's
  # summary tools do not establish that a snippet is the complete message body.
  # The existing proxy adapter owns authentication and HTTP transport.
  def read(settings, group, account, message_id) do
    if valid_id?(message_id) do
      with {:ok, session} <-
             client().create_proxy_session(settings, group, account, "gmail",
               error_mode: :structured
             ) do
        try do
          with {:ok, profile} <- get(settings, session, "profile"),
               email when is_binary(email) and email != "" <- profile["emailAddress"],
               {:ok, message, result} <-
                 message_thread(&get(settings, session, &1), message_id, email) do
            {:ok, Map.merge(result, attachments(settings, session, message))}
          else
            {:error, _} = error -> error
            _ -> {:error, :invalid_mail_response}
          end
        after
          client().delete_proxy_session(settings, session)
        end
      end
    else
      {:error, :invalid_message_id}
    end
  end

  # A desktop URL can name a message or the whole thread. Only a missing
  # message permits the second lookup, on the same account.
  def anchored_thread(request, id, mailbox) do
    get = &request.("GET", "https://gmail.googleapis.com/gmail/v1/users/me/" <> &1, [])

    case message_thread(get, id, mailbox) do
      {:ok, _, mail} ->
        {:ok, mail}

      {:error, {:member_provider_http, 404}} ->
        with {:ok, %{"id" => ^id, "messages" => [%{} = first | _]} = thread} <-
               get.("threads/" <> id <> "?format=full") do
          normalize(first, thread, mailbox)
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_mail_response}
        end

      error ->
        error
    end
  end

  defp message_thread(get, id, mailbox) do
    with {:ok, %{"id" => ^id, "threadId" => tid} = message} <-
           get.("messages/" <> id <> "?format=full"),
         true <- valid_id?(tid) do
      with {:ok, thread} <- get.("threads/" <> tid <> "?format=full"),
           {:ok, mail} <- normalize(message, thread, mailbox) do
        {:ok, message, mail}
      else
        {:error, {:member_provider_http, 404}} -> {:error, :mail_thread_incomplete_or_too_large}
        error -> error
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_mail_response}
    end
  end

  # The read message's file parts, read as `CommaWeb.ProactiveMailAttachments`
  # says. A small file carries its bytes inline; a larger one is fetched.
  defp attachments(settings, session, message) do
    files =
      case parts(message["payload"] || %{}, 0) do
        {:ok, parts} -> Enum.filter(parts, &(&1["filename"] not in [nil, ""]))
        _ -> []
      end

    if files == [] do
      %{}
    else
      read = fn body -> attachment_bytes(settings, session, message["id"], body) end

      %{
        "attachments" =>
          files
          |> Enum.map(fn part ->
            size =
              case part["body"] do
                %{"size" => s} -> s
                _ -> nil
              end

            {part["filename"], part["mimeType"], size, part["body"]}
          end)
          |> CommaWeb.ProactiveMailAttachments.read(read),
        "attachments_read" => true
      }
    end
  end

  defp attachment_bytes(_settings, _session, _id, %{"data" => data}) when is_binary(data),
    do: decode(data)

  defp attachment_bytes(settings, session, id, %{"attachmentId" => attachment})
       when is_binary(attachment) do
    with true <- byte_size(attachment) <= 1_024 and Regex.match?(~r/^[A-Za-z0-9_-]+$/, attachment),
         {:ok, %{"data" => data}} when is_binary(data) <-
           get(settings, session, "messages/" <> id <> "/attachments/" <> attachment) do
      decode(data)
    else
      _ -> nil
    end
  end

  defp attachment_bytes(_settings, _session, _id, _body), do: nil

  defp decode(data) do
    case Base.url_decode64(data, padding: false) do
      {:ok, raw} -> raw
      _ -> nil
    end
  end

  def normalize(message, thread, email) do
    messages = thread["messages"]

    with true <- thread["id"] == message["threadId"] and not Map.has_key?(thread, "nextPageToken"),
         true <- is_list(messages) and messages != [],
         true <- Enum.all?(messages, &(is_map(&1) and &1["threadId"] == thread["id"])),
         true <- Enum.any?(messages, &(&1["id"] == message["id"])),
         {selected, omitted?} = select_messages(messages, message["id"]),
         {:ok, normalized} <- normalize_messages(selected),
         {:ok, kept, thread_complete} <-
           ProactiveMailBounds.fit_thread(normalized, message["id"], @max_thread_bytes, omitted?) do
      {:ok,
       %{
         "message_id" => message["id"],
         "thread_id" => thread["id"],
         "mailbox" => email,
         "url" =>
           "https://mail.google.com/mail/?authuser=" <>
             URI.encode_www_form(email) <>
             "#" <> message_folder(message["labelIds"]) <> "/" <> message["id"],
         "messages" => kept,
         "thread_complete" => thread_complete,
         "attachments_read" => false
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :mail_thread_incomplete_or_too_large}
    end
  end

  defp message_folder(labels) when is_list(labels) do
    cond do
      "SPAM" in labels -> "spam"
      "INBOX" in labels -> "inbox"
      "SENT" in labels -> "sent"
      true -> "all"
    end
  end

  defp message_folder(_labels), do: "all"

  defp select_messages(messages, _target_id) when length(messages) <= @max_messages,
    do: {messages, false}

  defp select_messages(messages, target_id) do
    {targets, others} = Enum.split_with(messages, &(&1["id"] == target_id))
    kept_targets = Enum.take(targets, @max_messages)
    remaining = max(@max_messages - length(kept_targets), 0)

    newest_others =
      others
      |> Enum.with_index()
      |> Enum.sort_by(fn {msg, idx} -> {internal_date_ms(msg), idx} end, :desc)
      |> Enum.take(remaining)
      |> Enum.map(&elem(&1, 0))

    selected = kept_targets ++ newest_others
    {selected, length(selected) < length(messages)}
  end

  defp internal_date_ms(message) do
    case Integer.parse(to_string(message["internalDate"] || "")) do
      {ms, ""} -> ms
      _ -> 0
    end
  end

  @doc "Plain text of one Gmail API message: its text/plain parts, else its HTML as text."
  def text(message) when is_map(message) do
    with {:ok, parts} <- parts(message["payload"] || %{}, 0), do: body_text(parts)
  end

  @doc "Whether one Gmail API message has a file part."
  def attachments?(message) when is_map(message) do
    case parts(message["payload"] || %{}, 0) do
      {:ok, parts} -> Enum.any?(parts, &(&1["filename"] not in [nil, ""]))
      _ -> false
    end
  end

  @doc """
  The body of one Gmail API message for its source quote: `{:mail, text}` from
  its text/plain parts, else `{:mail_html, html}`, so HTML mail keeps its lines.
  `nil` without a body.
  """
  def quote_body(message) when is_map(message) do
    with {:ok, parts} <- parts(message["payload"] || %{}, 0),
         {:ok, [{type, _data} | _] = bodies} <- bodies(parts) do
      body = Enum.map_join(bodies, "\n", &elem(&1, 1))

      cond do
        String.trim(body) == "" -> nil
        type == "text/html" -> {:mail_html, body}
        true -> {:mail, body}
      end
    else
      _ -> nil
    end
  end

  defp normalize_messages(messages) do
    Enum.reduce_while(messages, {:ok, []}, fn message, {:ok, acc} ->
      case normalize_message(message) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.sort_by(normalized, & &1["sent_at_ms"])}
      error -> error
    end
  end

  defp normalize_message(message) do
    payload = message["payload"] || %{}

    headers =
      Map.new(payload["headers"] || [], fn h -> {String.downcase(h["name"] || ""), h["value"]} end)

    with {:ok, parts} <- parts(payload, 0),
         {:ok, text} <- body_text(parts),
         attachments = parts |> Enum.map(& &1["filename"]) |> Enum.reject(&(&1 in [nil, ""])),
         true <- text != "" or attachments != [],
         {kept_text, truncated?} = ProactiveMailBounds.truncate_body(text, @max_text_bytes),
         true <- kept_text != "" or attachments != [],
         true <- valid_id?(message["id"]) and is_list(message["labelIds"]),
         {at, ""} <- Integer.parse(to_string(message["internalDate"] || "")) do
      normalized = %{
        "message_id" => message["id"],
        "subject" => headers["subject"] || "",
        "from" => headers["from"] || "",
        "to" => headers["to"] || "",
        "cc" => headers["cc"] || "",
        "body" => kept_text,
        "labels" => message["labelIds"],
        "sent_at_ms" => at,
        "attachments" => attachments
      }

      {:ok, if(truncated?, do: Map.put(normalized, "truncated", true), else: normalized)}
    else
      {:error, _} = error -> error
      _ -> {:error, :mail_body_unavailable_or_too_large}
    end
  end

  defp parts(_part, depth) when depth > 8, do: {:error, :mail_mime_too_deep}

  defp parts(part, depth) when is_map(part) do
    children = part["parts"] || []

    if is_list(children) and length(children) <= 32 do
      Enum.reduce_while(children, {:ok, [Map.delete(part, "parts")]}, fn child, {:ok, acc} ->
        case parts(child, depth + 1) do
          {:ok, nested} when length(nested) + length(acc) <= 64 -> {:cont, {:ok, acc ++ nested}}
          _ -> {:halt, {:error, :mail_mime_too_large}}
        end
      end)
    else
      {:error, :invalid_mail_mime}
    end
  end

  defp parts(_, _), do: {:error, :invalid_mail_mime}

  defp body_text(parts) do
    with {:ok, bodies} <- bodies(parts) do
      bodies
      |> Enum.map_join("\n", fn
        {"text/html", data} ->
          case Floki.parse_document(data) do
            {:ok, tree} -> tree |> Floki.filter_out("script,style") |> Floki.text(sep: " ")
            _ -> ""
          end

        {_plain, data} ->
          data
      end)
      |> String.trim()
      |> then(&{:ok, &1})
    end
  end

  @html_placeholder_part_re ~r/^(?:(?:sorry[!,.\s]+)?(?:this\s+(?:email|message)\s+(?:requires?\s+an?\s+html(?:-capable|-compatible)?\s+(?:email|mail)\s+client|is\s+only\s+available\s+in\s+html(?:\s+format)?|can\s+only\s+be\s+viewed\s+in\s+html(?:\s+format)?)|(?:please\s+)?(?:view|open|read)\s+this\s+(?:email|message)\s+in\s+an?\s+html(?:-capable|-compatible)?\s+(?:email|mail)\s+(?:client|viewer)|your\s+(?:email|mail)\s+client\s+(?:does\s+not|doesn't)\s+support\s+html(?:\s+(?:emails?|messages?))?|please\s+enable\s+html(?:\s+to\s+view\s+this\s+(?:email|message))?)[.!]*)$/i

  # The decoded inline bodies: substantive text/plain parts, else text/html parts.
  # Multipart transactional mail often pairs an HTML body (e.g. verification code)
  # with a one-line text/plain stub ("This message requires an HTML-capable email client.").
  defp bodies(parts) do
    inline = Enum.filter(parts, &(&1["filename"] in [nil, ""]))
    plain = Enum.filter(inline, &(&1["mimeType"] == "text/plain"))
    html = Enum.filter(inline, &(&1["mimeType"] == "text/html"))

    with {:ok, plain_bodies} <- decode_body_parts(plain) do
      cond do
        plain_bodies == [] and html != [] ->
          decode_body_parts(html)

        html != [] and all_html_placeholders?(plain_bodies) ->
          case decode_body_parts(html) do
            {:ok, [_ | _] = html_bodies} ->
              if html_bodies_readable?(html_bodies),
                do: {:ok, html_bodies},
                else: {:ok, plain_bodies}

            _ ->
              {:ok, plain_bodies}
          end

        true ->
          {:ok, plain_bodies}
      end
    end
  end

  defp all_html_placeholders?(plain_bodies) when is_list(plain_bodies) and plain_bodies != [] do
    Enum.all?(plain_bodies, fn {_mime, text} ->
      normalized =
        text
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()

      normalized == "" or
        (byte_size(normalized) <= 280 and Regex.match?(@html_placeholder_part_re, normalized))
    end)
  end

  defp all_html_placeholders?(_plain_bodies), do: false

  defp html_bodies_readable?(html_bodies) do
    html_bodies
    |> Enum.map_join("\n", fn {_mime, data} ->
      case Floki.parse_document(data) do
        {:ok, tree} -> tree |> Floki.filter_out("script,style") |> Floki.text(sep: " ")
        _ -> ""
      end
    end)
    |> String.trim() != ""
  end

  defp decode_body_parts(selected) do
    Enum.reduce_while(selected, {:ok, []}, fn part, {:ok, bodies} ->
      case Map.get(part, "body") do
        body when is_map(body) or is_nil(body) ->
          encoded = if is_map(body), do: body["data"]
          size = if is_map(body), do: body["size"]

          cond do
            encoded in [nil, ""] and size in [nil, 0] ->
              {:cont, {:ok, bodies}}

            is_binary(encoded) ->
              case Base.url_decode64(encoded, padding: false) do
                {:ok, ""} when size in [nil, 0] ->
                  {:cont, {:ok, bodies}}

                {:ok, data} when data != "" ->
                  if String.valid?(data),
                    do: {:cont, {:ok, [{part["mimeType"], data} | bodies]}},
                    else: {:halt, {:error, :mail_body_encoding_unavailable}}

                _ ->
                  {:halt, {:error, :mail_body_unavailable_or_too_large}}
              end

            true ->
              {:halt, {:error, :mail_body_unavailable_or_too_large}}
          end

        _ ->
          {:halt, {:error, :invalid_mail_mime}}
      end
    end)
    |> case do
      {:ok, bodies} -> {:ok, Enum.reverse(bodies)}
      error -> error
    end
  end

  defp get(settings, session, path) do
    case client().proxy_execute(
           settings,
           session,
           %{
             "toolkit_slug" => "gmail",
             "endpoint" => "https://gmail.googleapis.com/gmail/v1/users/me/" <> path,
             "method" => "GET"
           },
           error_mode: :structured,
           max_response_bytes: 512_000
         ) do
      {:ok, %{"status" => 200, "data" => data}} when is_map(data) -> {:ok, data}
      {:error, _} = error -> error
      _ -> {:error, :mail_provider_unavailable}
    end
  end

  defp valid_id?(id),
    do: is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/^[A-Za-z0-9_-]+$/, id)

  defp client, do: SystemsRuntime.get_env(:salix_web, :composio_client_mod, SalixStore.Composio)
end
