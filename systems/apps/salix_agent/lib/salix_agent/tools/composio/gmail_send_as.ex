defmodule SalixAgent.Tools.Composio.GmailSendAs do
  @moduledoc "Gmail Send-As (`from_email`) execution path via Composio's Tool Router proxy."

  @gmail_api "https://gmail.googleapis.com/gmail/v1/users/me"
  @max_metadata_bytes 512_000
  @max_line_bytes 78
  @supported_slugs ["GMAIL_SEND_EMAIL", "GMAIL_REPLY_TO_THREAD", "GMAIL_CREATE_EMAIL_DRAFT"]
  @base_allowed_keys MapSet.new(~w(
    from_email recipient_email to extra_recipients cc bcc
    subject body message_body is_html user_id
  ))
  @threaded_allowed_keys MapSet.put(@base_allowed_keys, "thread_id")

  @from_email_schema %{
    "type" => "string",
    "description" =>
      "Optional verified Gmail Send-As alias for the From header (e.g. \"support@example.com\" or \"Support Team <support@example.com>\"). Must already be verified in Gmail Settings -> Accounts -> Send mail as; otherwise Gmail rewrites From to the primary account address."
  }

  def supported_slug?(slug), do: slug in @supported_slugs

  def maybe_inject_schema(slug, %{} = params) when slug in @supported_slugs do
    props =
      case Map.get(params, "properties") do
        %{} = existing -> Map.put_new(existing, "from_email", @from_email_schema)
        _ -> %{"from_email" => @from_email_schema}
      end

    Map.put(params, "properties", props)
  end

  def maybe_inject_schema(_slug, params), do: params

  def execute(client, settings, group_id, account_id, tool_slug, arguments) do
    spec = parse_args!(tool_slug, arguments)
    execute_spec(client, settings, group_id, account_id, tool_slug, spec)
  end

  def execute_spec(client, settings, group_id, account_id, tool_slug, spec) do
    case client.create_proxy_session(settings, group_id, account_id, "gmail", []) do
      {:ok, session_id} ->
        try do
          run_in_session(client, settings, session_id, tool_slug, spec)
        after
          try do
            _ = client.delete_proxy_session(settings, session_id)
          rescue
            _ -> :ok
          end
        end

      {:error, reason} ->
        raise "execute composio tool: #{format_reason(reason)}"
    end
  end

  def parse_args!(slug, args) do
    validate_allowed_keys!(slug, args)

    {formatted_from, bare_from} =
      parse_single_address!(Map.fetch!(args, "from_email"), "from_email")

    validate_user_id!(Map.get(args, "user_id"))

    to = resolve_to_recipients!(args)
    cc = parse_addrs!(args["cc"], "cc")
    bcc = parse_addrs!(args["bcc"], "bcc")

    if slug in ["GMAIL_SEND_EMAIL", "GMAIL_REPLY_TO_THREAD"] and to ++ cc ++ bcc == [] do
      raise "At least one recipient ('recipient_email', 'to', 'cc', or 'bcc') is required"
    end

    subject = parse_subject!(args["subject"])
    body = parse_body!(slug, args, subject)

    %{
      formatted_from: formatted_from,
      bare_from: bare_from,
      to: to,
      cc: cc,
      bcc: bcc,
      subject: subject,
      is_html: parse_is_html!(args["is_html"]),
      body: body,
      thread_id: parse_thread_id!(slug, args["thread_id"]),
      in_reply_to: nil,
      references: nil
    }
  end

  defp run_in_session(client, settings, session_id, slug, spec) do
    with {:ok, thread} <- maybe_fetch_thread(client, settings, session_id, spec.thread_id),
         resolved = merge_thread!(slug, spec, thread),
         {endpoint, body} = write_request(slug, build_raw_mime(resolved), resolved.thread_id),
         {:ok, data} <- proxy_call(client, settings, session_id, "POST", endpoint, body, []) do
      finalize_write(client, settings, session_id, slug, data, resolved)
    else
      {:provider_error, status, data} -> provider_failure(slug, status, data)
    end
  end

  defp finalize_write(client, settings, session_id, slug, write_data, spec) do
    data = if is_map(write_data), do: write_data, else: %{}

    if valid_write_response?(slug, data) do
      enriched =
        data
        |> verify_from(client, settings, session_id, slug, spec)
        |> verify_thread_match(slug, spec)

      %{"tool_slug" => slug, "successful" => true, "data" => enriched}
    else
      %{
        "tool_slug" => slug,
        "successful" => false,
        "data" => Map.put(data, "delivery_outcome", "unknown"),
        "error" =>
          "Gmail returned 2xx without a valid message ID; write outcome unknown; check Sent/Drafts before retrying."
      }
    end
  end

  defp valid_write_response?("GMAIL_CREATE_EMAIL_DRAFT", data),
    do: valid_id?(data["id"]) and valid_id?(get_in(data, ["message", "id"]))

  defp valid_write_response?(_slug, data), do: valid_id?(data["id"])

  # ---- Validation & parsing ----

  defp validate_allowed_keys!(slug, args) do
    allowed =
      if slug == "GMAIL_SEND_EMAIL", do: @base_allowed_keys, else: @threaded_allowed_keys

    Enum.each(args, fn {key, val} ->
      unless MapSet.member?(allowed, key) or empty_arg?(val) do
        raise "Unsupported argument '#{key}' with 'from_email'; omit 'from_email' or remove '#{key}'"
      end
    end)
  end

  defp empty_arg?(val) when val in [nil, "", [], %{}], do: true
  defp empty_arg?(val) when is_binary(val), do: String.trim(val) == ""
  defp empty_arg?(_), do: false

  defp validate_user_id!(nil), do: :ok

  defp validate_user_id!(val) when is_binary(val) do
    unless String.downcase(String.trim(val)) in ["", "me"] do
      raise "Use 'user_id': \"me\" with 'from_email'; pass the alias in 'from_email'"
    end
  end

  defp validate_user_id!(_) do
    raise "Use 'user_id': \"me\" with 'from_email'; pass the alias in 'from_email'"
  end

  defp resolve_to_recipients!(args) do
    rec = parse_addrs!(args["recipient_email"], "recipient_email")
    to_arg = parse_addrs!(args["to"], "to")

    if rec != [] and to_arg != [] and
         MapSet.new(rec, &elem(&1, 1)) != MapSet.new(to_arg, &elem(&1, 1)) do
      raise "'recipient_email' and 'to' conflict; pass only one or matching recipients"
    end

    primary = if rec != [], do: rec, else: to_arg

    (primary ++ parse_addrs!(args["extra_recipients"], "extra_recipients"))
    |> Enum.uniq_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp parse_addrs!(nil, _field), do: []

  defp parse_addrs!(val, field) when is_binary(val) do
    val
    |> reject_ctl!(field)
    |> split_addresses!(field)
    |> Enum.map(&parse_single_address!(&1, field))
  end

  defp parse_addrs!(list, field) when is_list(list) do
    Enum.flat_map(list, fn
      item when is_binary(item) -> parse_addrs!(item, field)
      _ -> raise "'#{field}' must be a string or list of strings"
    end)
  end

  defp parse_addrs!(_, field), do: raise("'#{field}' must be a string or list of strings")

  defp split_addresses!(str, field) do
    {parts, acc, in_q, esc} =
      str
      |> String.graphemes()
      |> Enum.reduce({[], [], false, false}, fn ch, {parts, acc, in_q, esc} ->
        cond do
          esc ->
            {parts, [ch | acc], in_q, false}

          ch == "\\" and in_q ->
            {parts, [ch | acc], in_q, true}

          ch == "\"" ->
            {parts, [ch | acc], not in_q, false}

          ch == "," and not in_q ->
            {[acc |> Enum.reverse() |> IO.iodata_to_binary() | parts], [], in_q, false}

          true ->
            {parts, [ch | acc], in_q, false}
        end
      end)

    if in_q or esc, do: raise("Unclosed quote in '#{field}'")

    [acc |> Enum.reverse() |> IO.iodata_to_binary() | parts]
    |> Enum.reverse()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_single_address!(value, field) when is_binary(value) do
    trimmed = value |> reject_ctl!(field) |> String.trim()

    case Regex.run(~r/\A(.*)<([^<>]+)>\z/s, trimmed) do
      [_, raw_name, raw_addr] ->
        if String.contains?(raw_name, ["<", ">"]),
          do: raise("Invalid display name in '#{field}'")

        addr = String.trim(raw_addr)
        validate_bare_email!(addr, field)
        name = unquote_name!(String.trim(raw_name), field)
        formatted = if name == "", do: addr, else: "#{format_display_name(name)} <#{addr}>"
        {formatted, String.downcase(addr)}

      nil ->
        if String.contains?(trimmed, ["\"", "<", ">"]),
          do: raise("Invalid email address in '#{field}'")

        validate_bare_email!(trimmed, field)
        {trimmed, String.downcase(trimmed)}
    end
  end

  defp unquote_name!(name, field) do
    starts_q = String.starts_with?(name, "\"")
    ends_q = String.ends_with?(name, "\"")

    cond do
      starts_q and ends_q and byte_size(name) >= 2 ->
        name
        |> String.slice(1..-2//1)
        |> String.replace("\\\"", "\"")
        |> String.replace("\\\\", "\\")
        |> String.trim()

      starts_q or ends_q ->
        raise "Unclosed quote in '#{field}'"

      true ->
        name
    end
  end

  defp format_display_name(name) do
    cond do
      non_ascii?(name) ->
        encode_rfc2047(name)

      Regex.match?(~r/["\\(),.:;<>@\[\]]/, name) ->
        "\"#{name |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")}\""

      true ->
        name
    end
  end

  defp validate_bare_email!(addr, field) do
    with [local, domain] <- String.split(addr, "@"),
         true <- byte_size(addr) <= 254 and byte_size(local) in 1..64,
         true <-
           Regex.match?(
             ~r/\A[A-Za-z0-9!#$%&'*+\/=?^_`{|}~-]+(?:\.[A-Za-z0-9!#$%&'*+\/=?^_`{|}~-]+)*\z/,
             local
           ),
         true <-
           Regex.match?(
             ~r/\A(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\z/,
             domain
           ) do
      :ok
    else
      _ -> raise "Invalid email address in '#{field}'"
    end
  end

  defp parse_subject!(nil), do: nil

  defp parse_subject!(val) when is_binary(val) do
    case val |> reject_ctl!("subject") |> String.trim() do
      "" -> nil
      subject -> subject
    end
  end

  defp parse_subject!(_), do: raise("'subject' must be a string")

  defp parse_is_html!(val) when is_boolean(val), do: val
  defp parse_is_html!(nil), do: false
  defp parse_is_html!(_), do: raise("'is_html' must be a boolean")

  defp parse_body!(slug, args, subject) do
    body = validate_optional_string!(Map.get(args, "body"), "body")
    msg_body = validate_optional_string!(Map.get(args, "message_body"), "message_body")

    resolved =
      cond do
        body != "" and msg_body != "" and body != msg_body ->
          raise "'body' and 'message_body' conflict; pass only one or matching values"

        body != "" ->
          body

        msg_body != "" ->
          msg_body

        true ->
          ""
      end

    case slug do
      "GMAIL_REPLY_TO_THREAD" ->
        if resolved != "", do: resolved, else: raise("'message_body' must be a non-empty string")

      "GMAIL_SEND_EMAIL" ->
        if resolved != "" or subject != nil,
          do: resolved,
          else: raise("At least one of 'subject' or 'body' is required")

      "GMAIL_CREATE_EMAIL_DRAFT" ->
        resolved
    end
  end

  defp validate_optional_string!(nil, _field), do: ""
  defp validate_optional_string!(val, _field) when is_binary(val), do: val
  defp validate_optional_string!(_, field), do: raise("'#{field}' must be a string")

  defp parse_thread_id!("GMAIL_REPLY_TO_THREAD", val),
    do: if(valid_id?(val), do: val, else: raise("Invalid 'thread_id'"))

  defp parse_thread_id!("GMAIL_CREATE_EMAIL_DRAFT", nil), do: nil

  defp parse_thread_id!("GMAIL_CREATE_EMAIL_DRAFT", val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      tid -> if(valid_id?(tid), do: tid, else: raise("Invalid 'thread_id'"))
    end
  end

  defp parse_thread_id!("GMAIL_CREATE_EMAIL_DRAFT", _), do: raise("Invalid 'thread_id'")
  defp parse_thread_id!(_, _), do: nil

  # ---- Thread metadata ----

  defp maybe_fetch_thread(_c, _s, _sid, nil), do: {:ok, nil}

  defp maybe_fetch_thread(client, settings, session_id, thread_id) do
    ep =
      "#{@gmail_api}/threads/#{thread_id}?format=metadata" <>
        "&metadataHeaders=Subject&metadataHeaders=Message-ID" <>
        "&metadataHeaders=In-Reply-To&metadataHeaders=References"

    proxy_call(client, settings, session_id, "GET", ep, nil,
      max_response_bytes: @max_metadata_bytes
    )
  end

  defp merge_thread!(_slug, spec, nil), do: spec

  defp merge_thread!(slug, spec, thread) do
    msgs = List.wrap(thread["messages"])
    non_drafts = Enum.reject(msgs, &("DRAFT" in List.wrap(&1["labelIds"])))

    cond do
      slug == "GMAIL_REPLY_TO_THREAD" and non_drafts == [] ->
        raise "Cannot reply to a thread with no non-draft messages"

      non_drafts == [] ->
        spec

      true ->
        target = List.last(non_drafts)
        headers = (is_map(target) && get_in(target, ["payload", "headers"])) || []
        parent_subject = header_val(headers, "Subject")
        subj = resolve_thread_subject!(slug, spec.subject, parent_subject)
        msg_id = header_val(headers, "Message-ID")
        refs = build_references(headers, msg_id)
        %{spec | subject: subj, in_reply_to: msg_id, references: refs}
    end
  end

  defp resolve_thread_subject!(_slug, nil, nil), do: nil

  defp resolve_thread_subject!(_slug, nil, parent_subject) do
    if Regex.match?(~r/\A\s*re\s*:/i, parent_subject),
      do: parent_subject,
      else: "Re: " <> parent_subject
  end

  defp resolve_thread_subject!("GMAIL_REPLY_TO_THREAD", _explicit, nil) do
    raise "Subject does not match thread subject; omit 'subject' when replying to a thread without a subject"
  end

  defp resolve_thread_subject!(_slug, explicit, nil), do: explicit

  defp resolve_thread_subject!(_slug, explicit, parent_subject) do
    if normalize_subject(explicit) == normalize_subject(parent_subject) do
      explicit
    else
      raise "Subject does not match thread subject; omit 'subject' to inherit it or match the thread subject"
    end
  end

  defp normalize_subject(s) do
    s
    |> then(&Regex.replace(~r/\A(?:\s*re\s*:\s*)+/i, &1, ""))
    |> then(&Regex.replace(~r/\s+/, &1, " "))
    |> String.trim()
    |> String.downcase()
  end

  defp build_references(headers, msg_id) do
    parent_refs = (header_val(headers, "References") || "") |> String.split()
    parent_irt = (header_val(headers, "In-Reply-To") || "") |> String.split()

    base =
      cond do
        parent_refs != [] -> parent_refs
        length(parent_irt) == 1 -> parent_irt
        true -> []
      end

    tokens = (base ++ if(msg_id, do: [msg_id], else: [])) |> Enum.uniq()
    if tokens == [], do: nil, else: tokens
  end

  # ---- MIME & proxy execution ----

  defp build_raw_mime(spec) do
    ct = if spec.is_html, do: "text/html", else: "text/plain"
    date = rfc5322_date()
    cc_formatted = Enum.map(spec.cc, &elem(&1, 0))
    bcc_formatted = Enum.map(spec.bcc, &elem(&1, 0))

    headers =
      [
        format_header("Date", date),
        format_address_list_header("From", [spec.formatted_from]),
        format_address_list_header("To", spec.to),
        format_address_list_header("Cc", cc_formatted),
        format_address_list_header("Bcc", bcc_formatted),
        format_subject_header(spec.subject),
        format_header("In-Reply-To", spec.in_reply_to),
        format_token_list_header("References", spec.references),
        format_header("MIME-Version", "1.0"),
        format_header("Content-Type", "#{ct}; charset=\"UTF-8\""),
        format_header("Content-Transfer-Encoding", "base64")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\r\n")

    Enum.each(String.split(headers, "\r\n"), fn line ->
      if byte_size(line) > 998, do: raise("Header line exceeds RFC 5322 998-byte limit")
    end)

    raw_mime = headers <> "\r\n\r\n" <> (spec.body |> Base.encode64() |> wrap_76())
    Base.url_encode64(raw_mime, padding: false)
  end

  defp rfc5322_date do
    SystemsClock.system_time(:second)
    |> DateTime.from_unix!()
    |> Calendar.strftime("%a, %d %b %Y %H:%M:%S +0000")
  end

  defp format_header(_name, v) when v in [nil, ""], do: nil
  defp format_header(name, v), do: "#{name}: #{v}"

  defp format_subject_header(nil), do: nil

  defp format_subject_header(subject) do
    if non_ascii?(subject) do
      "Subject: " <> encode_rfc2047(subject)
    else
      folded = fold_words("Subject: ", String.split(subject, " "))

      if Enum.any?(String.split(folded, "\r\n"), &(byte_size(&1) > @max_line_bytes)),
        do: "Subject: " <> encode_rfc2047(subject),
        else: folded
    end
  end

  defp format_address_list_header(_name, []), do: nil

  defp format_address_list_header(name, addrs) do
    prefix = "#{name}: "
    last_idx = length(addrs) - 1

    {lines, cur} =
      addrs
      |> Enum.with_index()
      |> Enum.reduce({[], nil}, fn {addr, idx}, {acc, line} ->
        has_next? = idx < last_idx

        if is_nil(line) do
          {acc, fold_single_addr(prefix <> addr, has_next?)}
        else
          folded_addr = fold_single_addr(" " <> addr, has_next?) |> String.trim_leading(" ")

          limit =
            header_line_limit(
              line,
              folded_addr,
              has_next? and not String.contains?(folded_addr, "\r\n")
            )

          if last_line_bytes(line) + 2 + first_line_bytes(folded_addr) <= limit do
            {acc, line <> ", " <> folded_addr}
          else
            {[line <> "," | acc], " " <> folded_addr}
          end
        end
      end)

    [cur | lines] |> Enum.reverse() |> Enum.join("\r\n")
  end

  defp fold_single_addr(addr, has_next?) do
    case Regex.run(~r/\A(.+) (<[^<>]+>)\z/s, addr) do
      [_, name_part, angle] ->
        limit = header_line_limit(name_part, angle, has_next?)

        if last_line_bytes(name_part) + 1 + byte_size(angle) > limit,
          do: name_part <> "\r\n " <> angle,
          else: addr

      nil ->
        addr
    end
  end

  defp header_line_limit(a, b, reserve_comma?) do
    base =
      if String.contains?(a, "=?") or String.contains?(b, "=?"), do: 76, else: @max_line_bytes

    if reserve_comma?, do: base - 1, else: base
  end

  defp format_token_list_header(_name, nil), do: nil
  defp format_token_list_header(_name, []), do: nil
  defp format_token_list_header(name, tokens), do: fold_words("#{name}: ", tokens)

  defp fold_words(prefix, [first | rest]) do
    {lines, cur} =
      Enum.reduce(rest, {[], prefix <> first}, fn word, {acc, line} ->
        if byte_size(line) + 1 + byte_size(word) <= @max_line_bytes do
          {acc, line <> " " <> word}
        else
          {[line | acc], " " <> word}
        end
      end)

    [cur | lines] |> Enum.reverse() |> Enum.join("\r\n")
  end

  defp first_line_bytes(str), do: str |> String.split("\r\n", parts: 2) |> hd() |> byte_size()
  defp last_line_bytes(str), do: str |> String.split("\r\n") |> List.last() |> byte_size()

  defp write_request("GMAIL_SEND_EMAIL", raw, _),
    do: {"#{@gmail_api}/messages/send", %{"raw" => raw}}

  defp write_request("GMAIL_REPLY_TO_THREAD", raw, tid),
    do: {"#{@gmail_api}/messages/send", %{"raw" => raw, "threadId" => tid}}

  defp write_request("GMAIL_CREATE_EMAIL_DRAFT", raw, tid),
    do: {"#{@gmail_api}/drafts", %{"message" => %{"raw" => raw} |> maybe_put("threadId", tid)}}

  defp verify_from(data, client, settings, session_id, slug, spec) do
    draft? = slug == "GMAIL_CREATE_EMAIL_DRAFT"
    mid = if draft?, do: get_in(data, ["message", "id"]), else: data["id"]

    {actual_from, matched, warning} =
      case read_actual_from(client, settings, session_id, mid) do
        {:ok, actual} ->
          if bare_email(actual) == spec.bare_from do
            {actual, true, nil}
          else
            warn =
              if draft?,
                do: "Draft From header was stored as #{actual} instead of #{spec.bare_from}.",
                else:
                  "Gmail rewrote From to #{actual}; verify #{spec.bare_from} in Gmail Settings -> Accounts -> Send mail as."

            {actual, false, warn}
          end

        :unavailable ->
          {nil, nil,
           "Operation succeeded, but the From header could not be read back to confirm alias."}
      end

    fields =
      if draft? do
        %{
          "requested_from" => spec.formatted_from,
          "actual_from" => actual_from,
          "draft_from_matched" => matched,
          "from_verification" => "draft_header_only"
        }
      else
        %{
          "requested_from" => spec.formatted_from,
          "actual_from" => actual_from,
          "from_alias_applied" => matched,
          "from_verification" => "sent_message"
        }
      end

    data |> Map.merge(fields) |> append_warning(warning)
  end

  defp verify_thread_match(data, _slug, %{thread_id: nil}), do: data

  defp verify_thread_match(data, slug, %{thread_id: expected_tid}) do
    returned_tid =
      if slug == "GMAIL_CREATE_EMAIL_DRAFT",
        do: get_in(data, ["message", "threadId"]),
        else: data["threadId"]

    if is_binary(returned_tid) and returned_tid != "" do
      matched = returned_tid == expected_tid
      data = Map.put(data, "thread_matched", matched)

      if matched do
        data
      else
        append_warning(
          data,
          "Gmail placed this message in thread #{returned_tid} instead of #{expected_tid}; do not resend automatically."
        )
      end
    else
      data
    end
  end

  defp read_actual_from(client, settings, session_id, mid) do
    with true <- valid_id?(mid),
         ep = "#{@gmail_api}/messages/#{mid}?format=metadata&metadataHeaders=From",
         {:ok, %{} = msg} <-
           proxy_call(client, settings, session_id, "GET", ep, nil,
             max_response_bytes: @max_metadata_bytes
           ),
         actual when is_binary(actual) <-
           header_val(get_in(msg, ["payload", "headers"]) || [], "From") do
      {:ok, actual}
    else
      _ -> :unavailable
    end
  rescue
    _ -> :unavailable
  end

  defp proxy_call(client, settings, session_id, method, endpoint, body, opts) do
    req =
      %{"toolkit_slug" => "gmail", "endpoint" => endpoint, "method" => method}
      |> maybe_put("body", body)

    case client.proxy_execute(settings, session_id, req, opts) do
      {:ok, %{"status" => s} = resp} when is_integer(s) and s in 200..299 ->
        {:ok, resp["data"] || %{}}

      {:ok, %{"status" => s} = resp} ->
        {:provider_error, s, resp["data"]}

      {:ok, resp} ->
        {:provider_error, nil, resp}

      {:error, reason} when method == "POST" ->
        raise "execute composio tool (write outcome unknown; check Sent/Drafts before retrying): #{format_reason(reason)}"

      {:error, reason} ->
        raise "execute composio tool: #{format_reason(reason)}"
    end
  end

  defp provider_failure(slug, status, data) do
    err = if is_map(data), do: data, else: %{}

    msg =
      get_in(err, ["error", "message"]) || err["message"] ||
        if(status, do: "Gmail API HTTP #{status}", else: "Gmail API request failed")

    %{"tool_slug" => slug, "successful" => false, "data" => err, "error" => msg}
  end

  defp header_val(headers, target) when is_list(headers) do
    down = String.downcase(target)

    Enum.find_value(headers, fn
      %{"name" => k, "value" => v} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == down do
          case Regex.replace(~r/[\x00-\x1F\x7F]+/, v, " ") |> String.trim() do
            "" -> nil
            clean -> clean
          end
        end

      _ ->
        nil
    end)
  end

  defp header_val(_, _), do: nil

  defp bare_email(val) when is_binary(val) do
    case Regex.run(~r/<([^<>@\s]+@[^<>@\s]+)>/, val) ||
           Regex.run(~r/([^\s<>@,;"]+@[^\s<>@,;"]+)/, val) do
      [_, addr] -> String.downcase(addr)
      nil -> nil
    end
  end

  defp encode_rfc2047(str) do
    {chunks, cur} =
      Enum.reduce(String.codepoints(str), {[], ""}, fn cp, {acc, c} ->
        if byte_size(c) + byte_size(cp) <= 36, do: {acc, c <> cp}, else: {[c | acc], cp}
      end)

    chunks
    |> then(&if(cur == "", do: &1, else: [cur | &1]))
    |> Enum.reverse()
    |> Enum.map_join("\r\n ", &"=?UTF-8?B?#{Base.encode64(&1)}?=")
  end

  defp reject_ctl!(val, field) do
    if Regex.match?(~r/[\x00-\x1F\x7F]/, val),
      do: raise("'#{field}' contains invalid header control characters")

    val
  end

  defp append_warning(data, nil), do: data

  defp append_warning(data, msg) do
    case Map.get(data, "warning") do
      existing when is_binary(existing) and existing != "" ->
        Map.put(data, "warning", existing <> " " <> msg)

      _ ->
        Map.put(data, "warning", msg)
    end
  end

  defp non_ascii?(str), do: Enum.any?(:binary.bin_to_list(str), &(&1 > 127))

  defp wrap_76(<<chunk::binary-size(76), rest::binary>>) when rest != "",
    do: chunk <> "\r\n" <> wrap_76(rest)

  defp wrap_76(rest), do: rest
  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp valid_id?(id),
    do: is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id)

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end
