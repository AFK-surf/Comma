defmodule CommaWeb.ProactiveOtpFastPath do
  @moduledoc """
  Low-latency System-1 verification-code fast path for `CommaWeb.ProactiveCheck`.

  Before building heavy Notebook/research context or running the full screening
  LLM batch, fresh (`<= 10m`), non-junk, single-message Gmail/Outlook items that
  yield exactly one unambiguous deterministic code token are classified by
  `SalixAgent.Decide` (`jev-1.16`). Only high-confidence hits (`>= 9000 bp`)
  fast-pass straight into `direct_home` with a deterministic localized message;
  ambiguous tokens, sub-threshold scores, and Decide errors fail open to the
  normal screening LLM pipeline.
  """

  alias CommaWeb.ProactiveAttentionSource

  @threshold_bp 9_000
  @deadline_ms 1_500
  @max_age_ms 10 * 60 * 1000
  @future_skew_ms 60 * 1000

  @otp_hint_re ~r/\b(?:verification|verify|passcode|otp|one[- ]?time|login|sign[- ]?in|security|two[- ]?factor|2fa|mfa|auth(?:entication)?|c[óo]digo|code|pin)\b|验证码|校验码|动态码|登录码|安全码|一次性密码|認証コード|인증번호|인증코드/iu

  @tok_pat ~S"([0-9]{4,8}|[0-9]{3}[- ][0-9]{3}|(?=[A-Z0-9]{5,8}(?![A-Za-z0-9]))(?=[A-Z0-9]*\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{5,8})"
  @cue_words ~S"(?:verification\s*code|verify\s*code|login\s*code|sign[- ]?in\s*code|security\s*code|authentication\s*code|one[- ]?time\s*(?:code|passcode|password)|passcode|otp|c[óo]digo(?:\s+de\s+\w+){0,3}|验证码|校验码|动态码|登录码|安全码|認証コード|인증번호|인증코드|code)"

  @after_cue_re Regex.compile!(
                  "#{@cue_words}\\s*(?:is|for|below|here|es|为|是|:|：)?\\s*[:：\\-]?\\s*[\\r\\n\\s]{0,12}\\*{0,2}#{@tok_pat}\\*{0,2}(?![A-Za-z0-9])",
                  "iu"
                )
  @before_cue_re Regex.compile!(
                   "(?<![A-Za-z0-9])\\*{0,2}#{@tok_pat}\\*{0,2}\\s*(?:is\\s+(?:your|the)\\s+)?#{@cue_words}",
                   "iu"
                 )
  @use_verify_re Regex.compile!(
                   "(?:use|enter|input|输入|填写)\\s+(?:code\\s+)?\\*{0,2}#{@tok_pat}\\*{0,2}\\s+(?:to\\s+(?:verify|sign|log|confirm|complete)|完成|验证|登录)",
                   "iu"
                 )
  @standalone_re Regex.compile!(
                   "(?:^|\\n)\\s*\\*{0,2}#{@tok_pat}\\*{0,2}\\s*(?=\\n|$)",
                   "u"
                 )
  @spaced_digits_re ~r/(?:^|\n)\s*([0-9](?:[ \t]+[0-9]){3,7})\s*(?=\n|$)/u

  @doc "The calibrated Decide probability floor (in basis points) required to fast-pass an OTP."
  def threshold_bp, do: @threshold_bp

  @doc """
  Builds the inline `verification_code` payload for a `:direct_code` text block
  when `item` yields one unambiguous code present in `text`. Returns `nil`
  (fail closed) otherwise.
  """
  def verification_code_payload(item, text) when is_map(item) and is_binary(text) do
    with {:ok, code} <- extract_unique_code(item),
         true <- SalixIM.ConversationMessage.contains_verification_code?(text, code) do
      service = verification_code_service(item, code)

      %{"code" => code}
      |> then(fn map ->
        if is_binary(service) and service != "", do: Map.put(map, "service", service), else: map
      end)
    else
      _ -> nil
    end
  end

  def verification_code_payload(_item, _text), do: nil

  @doc """
  Classifies a verification-code matter's age against the shared 10-minute
  freshness window (`:fresh`, `:expired`, or `:unknown`).
  """
  def freshness(matter, now_ms) when is_map(matter) and is_integer(now_ms) do
    case ProactiveAttentionSource.age_from(matter) do
      %DateTime{} = at ->
        age_ms = now_ms - DateTime.to_unix(at, :millisecond)

        cond do
          age_ms > @max_age_ms -> :expired
          age_ms < -@future_skew_ms -> :unknown
          true -> :fresh
        end

      _ ->
        :unknown
    end
  end

  def freshness(_matter, _now_ms), do: :unknown

  @doc """
  Whether `matter` is eligible for the Decide OTP fast path before heavy batch
  screening, returning `{:ok, code}` when exactly one unambiguous code is
  extracted or `:none` otherwise.
  """
  def candidate_code(matter, now_ms) when is_map(matter) and is_integer(now_ms) do
    with true <- matter["toolkit"] in ~w(gmail outlook),
         true <- not CommaWeb.ProactiveTrust.untrusted?(matter),
         true <- matter["meeting_prep"] != true,
         true <- single_member?(matter),
         true <- complete_context?(matter),
         true <- freshness(matter, now_ms) == :fresh,
         true <- hint_match?(matter),
         {:ok, code} <- extract_unique_code(matter) do
      {:ok, code}
    else
      _ -> :none
    end
  end

  def candidate_code(_matter, _now_ms), do: :none

  @doc """
  Extracts one unambiguous verification code token from `matter`'s title,
  excerpt, and body after stripping URLs, emails, timestamps, IPs, copyright
  years, and currency amounts. Returns `{:ok, code}` only when a single unique
  token is found; otherwise `:none` (failing closed to full LLM screening).
  """
  def extract_unique_code(matter) when is_map(matter) do
    cleaned =
      [
        matter["title"] || "",
        matter["excerpt"] || "",
        String.slice(get_in(matter, ["context", "text"]) || "", 0, 2_400)
      ]
      |> Enum.map(&strip_noise/1)
      |> Enum.join("\n")

    anchored =
      (scan_tokens(@after_cue_re, cleaned) ++
         scan_tokens(@before_cue_re, cleaned) ++
         scan_tokens(@use_verify_re, cleaned))
      |> Enum.uniq()

    standalone =
      @standalone_re
      |> scan_tokens(cleaned)
      |> Enum.reject(&year_like?/1)
      |> Enum.uniq()

    spaced =
      @spaced_digits_re
      |> Regex.scan(cleaned)
      |> Enum.map(fn [_, tok] -> String.replace(tok, ~r/\s+/, "") end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    cond do
      length(anchored) == 1 ->
        {:ok, hd(anchored)}

      anchored == [] and length(standalone) == 1 ->
        {:ok, hd(standalone)}

      anchored == [] and standalone == [] and length(spaced) == 1 ->
        {:ok, hd(spaced)}

      true ->
        :none
    end
  end

  def extract_unique_code(_matter), do: :none

  @doc """
  Runs `SalixAgent.Decide` (`proactive_otp_fastpass`) for one eligible candidate
  with pre-extracted `code`. Returns `{:fast_pass, fast_item, message}` when
  `probability_bp >= #{@threshold_bp}`, or `:escalate` on sub-threshold scores
  or Decide errors.
  """
  def classify_and_build(ctx, matter, code, locale)
      when is_map(ctx) and is_map(matter) and is_binary(code) and code != "" do
    args = decide_request(matter)
    deadline = SystemsClock.monotonic_time(:millisecond) + @deadline_ms

    case SalixAgent.Decide.system_call(args, ctx,
           entrypoint: "proactive_otp_fastpass",
           admission_deadline: deadline,
           settlement: "record"
         ) do
      {:ok, answer} ->
        evaluate_answer(matter, code, locale, answer)

      {:error, _reason} ->
        :escalate
    end
  end

  def classify_and_build(_ctx, _matter, _code, _locale), do: :escalate

  @doc false
  def evaluate_answer(matter, code, locale, answer)
      when is_map(matter) and is_binary(code) and code != "" and is_map(answer) do
    bp = get_in(answer, ["answers", "active_login_code", "probability_bp"])

    if is_integer(bp) and bp >= @threshold_bp do
      reason = "Fast-passed by high-confidence Decide OTP screen"

      assessment = %{
        "role" => "act",
        "link" => "account",
        "cost" => "Verification code expires shortly",
        "due" => nil,
        "reversible" => true,
        "repeats" => false,
        "code" => true,
        "reason" => reason
      }

      fast_item =
        matter
        |> Map.put("locale", locale)
        |> Map.put("decision", "interrupt")
        |> Map.put("urgency", "high")
        |> Map.put("role", "act")
        |> Map.put("link", "account")
        |> Map.put("reason", reason)
        |> Map.put("assessment", assessment)

      message = format_message(service_label(matter), code, locale)
      {:fast_pass, fast_item, message}
    else
      :escalate
    end
  end

  def evaluate_answer(_matter, _code, _locale, _answer), do: :escalate

  @doc false
  def format_message(service, code, locale) do
    zh? = is_binary(locale) and String.starts_with?(String.downcase(locale), "zh")
    label = if is_binary(service), do: String.trim(service), else: ""

    if zh? do
      if label != "" do
        "#{label} 验证码：#{code}。如果不是你本人操作，请忽略并检查账号安全。"
      else
        "登录验证码：#{code}。如果不是你本人操作，请忽略并检查账号安全。"
      end
    else
      if label != "" do
        "Your #{label} verification code is #{code}. If this wasn't you, ignore it and check your account security."
      else
        "Your verification code is #{code}. If this wasn't you, ignore it and check your account security."
      end
    end
  end

  @doc "Builds the Decide request payload for OTP fast-path classification."
  def decide_request(matter) do
    %{
      "state" => %{
        "toolkit" => matter["toolkit"],
        "relationship" => matter["relationship"],
        "title" => String.slice(matter["title"] || "", 0, 240),
        "excerpt" => String.slice(matter["excerpt"] || "", 0, 400),
        "body" => String.slice(get_in(matter, ["context", "text"]) || "", 0, 1_200)
      },
      "questions" => %{
        "active_login_code" => %{
          "type" => "noul",
          "instructions" =>
            "Is this message delivering a fresh, single-use login, sign-in, 2FA, payment, or account verification code/OTP directly to the recipient right now (with the actual code present in the text)? Return false for marketing/promo/coupon/discount codes, order or invoice numbers, password-reset links without a code, security alerts without a code, recovery-code lists, newsletters, or human chat/Slack discussions merely talking about verification codes.",
          "criteria" => %{
            "true" =>
              "Automated login/2FA/account/payment verification message containing an actual one-time code for the recipient right now.",
            "false" =>
              "Not a live one-time verification code (e.g. promo/coupon code, alert without code, order ID, chat/Slack discussion about codes, general email)."
          }
        }
      }
    }
  end

  @doc false
  def service_label(matter) do
    sender_service_label(matter) || clean_title_label(matter["title"])
  end

  defp sender_service_label(matter) do
    from_quote =
      case matter["record"] do
        %{quote: %{"author" => author}} when is_binary(author) -> clean_sender(author)
        _ -> nil
      end

    from_facts =
      case get_in(matter, ["facts", "sender"]) do
        sender when is_binary(sender) -> clean_sender(sender)
        _ -> nil
      end

    from_quote || from_facts || sender_from_context(matter)
  end

  defp verification_code_service(item, code) do
    raw =
      case sender_service_label(item) do
        nil -> clean_title_label(item["title"])
        label -> label
      end

    case raw do
      label when is_binary(label) ->
        trimmed = String.trim(label)

        if trimmed == "" or service_leaks_code?(trimmed, code),
          do: nil,
          else: trimmed

      _ ->
        nil
    end
  end

  defp service_leaks_code?(label, code) when is_binary(label) and is_binary(code) do
    norm_code = normalize_code_chars(code)
    norm_code != "" and String.contains?(normalize_code_chars(label), norm_code)
  end

  defp normalize_code_chars(value) when is_binary(value) do
    value |> String.replace(~r/[\s-]+/u, "") |> String.downcase()
  end

  defp sender_from_context(matter) do
    text = get_in(matter, ["context", "text"]) || ""

    case Regex.run(~r/\A\s*(?:sender|from)\s*:\s*([^\r\n]+)/iu, text) do
      [_, raw] -> clean_sender(raw)
      _ -> nil
    end
  end

  defp clean_sender(raw) when is_binary(raw) do
    trimmed =
      raw
      |> String.replace(~r/<[^>]+>/u, "")
      |> String.replace(~r/^["'\s]+|["'\s]+$/u, "")
      |> String.trim()

    cond do
      trimmed == "" ->
        nil

      String.contains?(trimmed, "@") ->
        case String.split(trimmed, "@", parts: 2) do
          [_, domain] ->
            domain
            |> String.split(".")
            |> Enum.reject(&(&1 in ~w(mail email mg notify notifications no-reply noreply)))
            |> List.first()
            |> case do
              nil -> nil
              name -> String.slice(name, 0, 48)
            end

          _ ->
            nil
        end

      true ->
        String.slice(trimmed, 0, 48)
    end
  end

  defp clean_sender(_raw), do: nil

  defp clean_title_label(title) when is_binary(title) do
    trimmed = String.trim(title)
    if trimmed == "", do: nil, else: String.slice(trimmed, 0, 60)
  end

  defp clean_title_label(_title), do: nil

  defp single_member?(matter) do
    case matter["members"] do
      nil -> true
      [_single] -> true
      _ -> false
    end
  end

  defp complete_context?(matter) do
    get_in(matter, ["context", "truncated"]) != true and
      get_in(matter, ["context", "attachments"]) != "unread"
  end

  defp hint_match?(matter) do
    blob =
      [
        matter["title"] || "",
        matter["excerpt"] || "",
        String.slice(get_in(matter, ["context", "text"]) || "", 0, 1_200)
      ]
      |> Enum.join("\n")

    Regex.match?(@otp_hint_re, blob)
  end

  defp strip_noise(text) when is_binary(text) do
    text
    |> String.replace(~r/https?:\/\/\S+/iu, " ")
    |> String.replace(~r/\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/u, " ")
    |> String.replace(~r/\b\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2})?Z?)?\b/u, " ")
    |> String.replace(~r/\b\d{1,2}:\d{2}(?::\d{2})?\b/u, " ")
    |> String.replace(~r/\b\d{1,3}(?:\.\d{1,3}){3}\b/u, " ")
    |> String.replace(~r/(?:©|copyright)\s*\d{4}/iu, " ")
    |> String.replace(~r/[$€£¥]\s*\d[\d,.]*/u, " ")
  end

  defp strip_noise(_other), do: ""

  defp scan_tokens(regex, text) do
    regex
    |> Regex.scan(text)
    |> Enum.map(fn
      [_, tok] -> String.trim(tok)
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp year_like?(tok) do
    case Integer.parse(tok) do
      {n, ""} when n in 1990..2035 -> true
      _ -> false
    end
  end
end
