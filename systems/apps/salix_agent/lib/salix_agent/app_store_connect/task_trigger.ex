defmodule SalixAgent.AppStoreConnect.TaskTrigger do
  @moduledoc """
  Evaluates completed or in-progress iOS engineering Tasks to decide whether
  Comma should surface a high-signal ASO nudge, and enforces a durable 7-day
  per-`(tenant_id, group_id, repo_key, trigger_kind)` cooldown in `asc_aso_nudges`.
  """

  alias SalixStore.Repo

  @default_cooldown_seconds 7 * 24 * 60 * 60

  @ios_file_patterns [
    ~r/\.xcodeproj(\/|$)/i,
    ~r/\.xcworkspace(\/|$)/i,
    ~r/(^|\/)Info\.plist$/i,
    ~r/(^|\/)Package\.swift$/i,
    ~r/(^|\/)Podfile$/i,
    ~r/\.swift$/i,
    ~r/\.storyboard$/i,
    ~r/\.xib$/i,
    ~r/\.xcstrings$/i,
    ~r/\.lproj\//i,
    ~r/(^|\/)Localizable\.strings$/i,
    ~r/AppIcon\.appiconset/i,
    ~r/PrivacyInfo\.xcprivacy$/i,
    ~r/ExportOptions\.plist$/i,
    ~r/\.storekit$/i
  ]

  @localization_file_patterns [
    ~r/\.xcstrings$/i,
    ~r/\.lproj\//i,
    ~r/(^|\/)Localizable\.strings$/i,
    ~r/(^|\/)InfoPlist\.strings$/i
  ]

  @release_file_patterns [
    ~r/(^|\/)ExportOptions\.plist$/i,
    ~r/(^|\/)CHANGELOG(\.md)?$/i,
    ~r/(^|\/)RELEASE_NOTES(\.md)?$/i,
    ~r/(^|\/)Fastfile$/i
  ]

  @user_facing_file_patterns [
    ~r/(View|Screen|ViewController|Sheet|Dialog|Paywall|Onboarding|Widget|LiveActivity)\.swift$/i,
    ~r/(^|\/)(Views|Screens|Onboarding|Paywall|Settings|Widgets)\//i,
    ~r/\.storekit$/i,
    ~r/AppIcon\.appiconset/i
  ]

  @test_only_file_patterns [
    ~r/Tests?\.swift$/i,
    ~r/(^|\/)(Tests|UITests|UnitTests|__tests__)\//i,
    ~r/\.github\/workflows\//i
  ]

  @ios_text_regex ~r/(?:^|[^\p{L}\p{N}_])(ios|xcode|testflight|app\s*store(\s*connect)?|swiftui|uikit|cocoapods|xcodeproj|xcworkspace|ipa)(?:$|[^\p{L}\p{N}_])/iu
  @post_launch_text_regex ~r/(post[- ]?launch|went\s+live|live\s+on\s+(the\s+)?app\s*store|approved\s+by\s+app\s*review|ready\s+for\s+sale|published\s+to\s+(the\s+)?app\s*store|shipped\s+to\s+(the\s+)?app\s*store|上架后|已上架|上架完成|审核通过|已上线|上线后|App\s*Store\s*上架)/iu
  @release_text_regex ~r/(\b(release|version\s+bump|bump\s+version|app\s*store|testflight|submit\s+to\s+apple|launch|what'?s\s+new|v\d+\.\d+)\b|提审|发版|发布|上架|新版本|版本更新)/iu
  @localization_text_regex ~r/(\b(localiz(e|ation)|i18n|l10n|translat(e|ion)|xcstrings|multi-?language|locale)\b|多语言|本地化|国际化)/iu
  @low_signal_text_regex ~r/\A\s*(fix|bugfix|hotfix|refactor|chore|ci|test|tests|lint|style|format|docs|deps|build|perf)(\([^)]*\))?:/i
  @low_signal_body_regex ~r/\b(typo|whitespace|dead\s+code|flaky\s+test|unit\s+test|refactor|lint\s+fix|formatting)\b/i
  @feature_text_regex ~r/\b(feat|feature|new\s+screen|new\s+view|redesign|onboarding|paywall|subscription|widget|live\s+activity|dark\s+mode|share\s+extension|introduce|launch|user-facing)\b/i

  @doc """
  Evaluate an iOS Task payload and classify whether it warrants an ASO nudge.
  """
  @spec evaluate(map()) ::
          {:suggest,
           %{
             trigger_kind: String.t(),
             repo_key: String.t(),
             summary: String.t(),
             suggested_actions: [String.t()]
           }}
          | {:skip, :not_ios_task | :low_signal_change}
  def evaluate(payload) when is_map(payload) do
    files = extract_files(payload)
    title = extract_string(payload, [:title, "title"])
    summary = extract_string(payload, [:summary, "summary"])
    text = String.trim(title <> " " <> summary)
    repo_key = normalize_repo_key(payload)

    is_ios? =
      truthy?(fetch(payload, [:is_ios_repo, "is_ios_repo"])) or
        truthy?(fetch(payload, [:first_ios_repo, "first_ios_repo"])) or
        Enum.any?(files, &ios_file?/1) or
        Regex.match?(@ios_text_regex, text)

    cond do
      not is_ios? ->
        {:skip, :not_ios_task}

      post_launch?(payload, text) ->
        suggest("post_launch", repo_key, title, summary)

      truthy?(fetch(payload, [:version_changed, "version_changed"])) ->
        suggest("release_prep", repo_key, title, summary)

      low_signal_only?(files, title, text) ->
        {:skip, :low_signal_change}

      truthy?(fetch(payload, [:first_ios_repo, "first_ios_repo"])) ->
        suggest("first_ios_repo", repo_key, title, summary)

      truthy?(fetch(payload, [:localization_changed, "localization_changed"])) or
        Enum.any?(files, &localization_file?/1) or
          (files != [] and Regex.match?(@localization_text_regex, text)) ->
        suggest("localization_change", repo_key, title, summary)

      release_prep?(files, text) ->
        suggest("release_prep", repo_key, title, summary)

      user_facing_feature?(files, text) ->
        suggest("user_facing_feature", repo_key, title, summary)

      true ->
        {:skip, :low_signal_change}
    end
  end

  def evaluate(_), do: {:skip, :not_ios_task}

  @doc """
  Enforce the 7-day cooldown in `asc_aso_nudges` for `(tenant_id, group_id, repo_key, trigger_kind)`.
  """
  @spec check_and_record_nudge(String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, :allowed}
          | {:ok, :cooldown, DateTime.t()}
          | {:skip, :scope_retired}
          | {:error, term()}
  def check_and_record_nudge(tenant_id, group_id, repo_key, trigger_kind, opts \\ [])

  def check_and_record_nudge(tenant_id, group_id, repo_key, trigger_kind, opts)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(repo_key) and repo_key != "" and is_binary(trigger_kind) and
             trigger_kind != "" and is_list(opts) do
    now = SystemsClock.utc_now()
    cooldown_seconds = Keyword.get(opts, :cooldown_seconds, @default_cooldown_seconds)
    task_id = clean_string(Keyword.get(opts, :task_id))

    tx_result =
      Repo.transaction(fn ->
        with {:ok, _} <-
               Repo.query(
                 "SELECT pg_advisory_xact_lock_shared(hashtextextended('asc_tenant:' || $1, 0))",
                 [tenant_id]
               ),
             {:ok, _} <-
               Repo.query(
                 "SELECT pg_advisory_xact_lock(hashtextextended('asc_group:' || $1 || ':' || $2, 0))",
                 [tenant_id, group_id]
               ),
             {:ok, %{rows: retired_rows}} <-
               Repo.query(
                 """
                 SELECT 1
                 FROM asc_retired_scopes
                 WHERE scope_key IN ($1, $2)
                 LIMIT 1
                 """,
                 ["tenant:" <> tenant_id, "group:" <> group_id]
               ) do
          if retired_rows != [] do
            {:skip, :scope_retired}
          else
            record_nudge_in_tx(
              tenant_id,
              group_id,
              repo_key,
              trigger_kind,
              now,
              cooldown_seconds,
              task_id
            )
          end
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case tx_result do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  def check_and_record_nudge(_, _, _, _, _), do: {:error, :invalid_input}

  @doc """
  Concise 1-sentence plain user-facing reason for `plugin.request_install`.
  """
  @spec install_recommendation_reason(map() | String.t(), map()) :: String.t()
  def install_recommendation_reason(suggestion_or_kind, payload \\ %{})

  def install_recommendation_reason(%{trigger_kind: kind} = suggestion, payload) do
    text =
      [
        extract_string(payload, [:title, "title"]),
        extract_string(payload, [:summary, "summary"]),
        Map.get(suggestion, :summary) || ""
      ]
      |> Enum.join(" ")

    install_recommendation_reason_for(kind, if(cjk_text?(text), do: :zh, else: :en))
  end

  def install_recommendation_reason(kind, payload) when is_binary(kind) do
    text =
      [
        extract_string(payload, [:title, "title"]),
        extract_string(payload, [:summary, "summary"])
      ]
      |> Enum.join(" ")

    install_recommendation_reason_for(kind, if(cjk_text?(text), do: :zh, else: :en))
  end

  # ---- Internal helpers ----

  defp record_nudge_in_tx(
         tenant_id,
         group_id,
         repo_key,
         trigger_kind,
         now,
         cooldown_seconds,
         task_id
       ) do
    case Repo.query(
           """
           SELECT id, last_nudged_at
           FROM asc_aso_nudges
           WHERE tenant_id = $1 AND group_id = $2 AND repo_key = $3 AND trigger_kind = $4
           FOR UPDATE
           """,
           [tenant_id, group_id, repo_key, trigger_kind]
         ) do
      {:ok, %{rows: [[existing_id, last_nudged_at]]}} ->
        elapsed = DateTime.diff(now, last_nudged_at, :second)

        if elapsed < cooldown_seconds do
          {:ok, :cooldown, DateTime.add(last_nudged_at, cooldown_seconds, :second)}
        else
          case Repo.query(
                 """
                 UPDATE asc_aso_nudges
                 SET last_nudged_at = $2, last_task_id = $3, updated_at = $2
                 WHERE id = $1
                 """,
                 [existing_id, now, task_id]
               ) do
            {:ok, _} -> {:ok, :allowed}
            {:error, reason} -> Repo.rollback(reason)
          end
        end

      {:ok, %{rows: []}} ->
        id = "asc_nudge_" <> random_id()

        case Repo.query(
               """
               INSERT INTO asc_aso_nudges (
                 id, tenant_id, group_id, repo_key, trigger_kind,
                 last_nudged_at, last_task_id, created_at, updated_at
               ) VALUES ($1, $2, $3, $4, $5, $6, $7, $6, $6)
               """,
               [id, tenant_id, group_id, repo_key, trigger_kind, now, task_id]
             ) do
          {:ok, _} -> {:ok, :allowed}
          {:error, reason} -> Repo.rollback(reason)
        end

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp suggest("post_launch", repo_key, title, summary) do
    {:suggest,
     %{
       trigger_kind: "post_launch",
       repo_key: repo_key,
       summary:
         build_summary(
           "iOS App Store launch detected — ready for post-launch ASO",
           title,
           summary
         ),
       suggested_actions: [
         "Run post-launch store check with asc.public_market (keyword rankings, autocomplete suggestions, competitors)",
         "Connect App Store Connect in-task via Comma Browser sign-in to track reviews, ratings, and live listing details",
         "Set up a weekly post-launch Loop Task to monitor 1-2★ reviews and store listing conversion"
       ]
     }}
  end

  defp suggest("release_prep", repo_key, title, summary) do
    {:suggest,
     %{
       trigger_kind: "release_prep",
       repo_key: repo_key,
       summary: build_summary("iOS release preparation detected", title, summary),
       suggested_actions: [
         "Draft release notes (whatsNew) and verify character limits",
         "Audit App Store keywords and subtitle before submission",
         "Check screenshot coverage for updated screens"
       ]
     }}
  end

  defp suggest("localization_change", repo_key, title, summary) do
    {:suggest,
     %{
       trigger_kind: "localization_change",
       repo_key: repo_key,
       summary: build_summary("iOS localization changes detected", title, summary),
       suggested_actions: [
         "Sync localized App Store metadata (title, subtitle, keywords, description) for newly added or updated locales",
         "Run asc.public_market search in target storefronts to validate localized keyword demand"
       ]
     }}
  end

  defp suggest("first_ios_repo", repo_key, title, summary) do
    {:suggest,
     %{
       trigger_kind: "first_ios_repo",
       repo_key: repo_key,
       summary: build_summary("First iOS repository detected in workspace", title, summary),
       suggested_actions: [
         "Run store baseline check with asc.public_market",
         "Connect App Store Connect in-task via Comma Browser sign-in when live store details or reviews are needed"
       ]
     }}
  end

  defp suggest("user_facing_feature", repo_key, title, summary) do
    {:suggest,
     %{
       trigger_kind: "user_facing_feature",
       repo_key: repo_key,
       summary: build_summary("User-facing iOS feature change detected", title, summary),
       suggested_actions: [
         "Highlight the new feature in draft promotionalText, whatsNew, and description",
         "Refresh App Store screenshots to showcase the new UI"
       ]
     }}
  end

  defp build_summary(prefix, title, summary) do
    detail =
      cond do
        title != "" -> title
        summary != "" -> summary
        true -> nil
      end

    if is_binary(detail), do: "#{prefix}: #{String.slice(detail, 0, 140)}", else: prefix
  end

  defp install_recommendation_reason_for("post_launch", :zh),
    do: "帮你检查这次上架后的 App Store 页面，并跟进第一批用户评价。"

  defp install_recommendation_reason_for("release_prep", :zh),
    do: "帮你检查这次 iOS 发版的 App Store 标题、关键词、更新说明和截图。"

  defp install_recommendation_reason_for("localization_change", :zh),
    do: "帮你检查这次新增多语言的 App Store 商店文案和各语种关键词。"

  defp install_recommendation_reason_for("user_facing_feature", :zh),
    do: "帮你把这次新功能补充进 App Store 商店文案、关键词和截图。"

  defp install_recommendation_reason_for(_other, :zh),
    do: "帮你检查这个 iOS 应用的 App Store 页面，并同步商店草稿和用户评价。"

  defp install_recommendation_reason_for("post_launch", :en),
    do: "Check your App Store page after this launch and follow early customer reviews."

  defp install_recommendation_reason_for("release_prep", :en),
    do:
      "Check your App Store title, keywords, release notes, and screenshots for this iOS release."

  defp install_recommendation_reason_for("localization_change", :en),
    do: "Check your localized App Store copy and keywords across the updated languages."

  defp install_recommendation_reason_for("user_facing_feature", :en),
    do: "Update your App Store copy, keywords, and screenshots to highlight this new feature."

  defp install_recommendation_reason_for(_other, :en),
    do:
      "Check your iOS App Store page, sync store drafts, and follow customer reviews in this Task."

  defp cjk_text?(text) when is_binary(text), do: Regex.match?(~r/[\x{4E00}-\x{9FFF}]/u, text)
  defp cjk_text?(_), do: false

  defp post_launch?(payload, text) do
    truthy?(fetch(payload, [:post_launch, "post_launch"])) or
      Regex.match?(@post_launch_text_regex, text)
  end

  defp release_prep?(files, text) do
    Regex.match?(@release_text_regex, text) or
      (Enum.any?(files, &release_file?/1) and not low_signal_title?(text))
  end

  defp low_signal_only?(files, title, text) do
    tests_only? = files != [] and Enum.all?(files, &test_only_file?/1)
    low_title? = low_signal_title?(title)

    low_body? =
      Regex.match?(@low_signal_body_regex, text) and not Regex.match?(@feature_text_regex, text)

    tests_only? or low_title? or low_body?
  end

  defp user_facing_feature?(files, text) do
    Regex.match?(@feature_text_regex, text) or Enum.any?(files, &user_facing_file?/1)
  end

  defp low_signal_title?(text) when is_binary(text),
    do: Regex.match?(@low_signal_text_regex, text)

  defp low_signal_title?(_), do: false

  defp ios_file?(path), do: Enum.any?(@ios_file_patterns, &Regex.match?(&1, path))

  defp localization_file?(path),
    do: Enum.any?(@localization_file_patterns, &Regex.match?(&1, path))

  defp release_file?(path), do: Enum.any?(@release_file_patterns, &Regex.match?(&1, path))
  defp user_facing_file?(path), do: Enum.any?(@user_facing_file_patterns, &Regex.match?(&1, path))
  defp test_only_file?(path), do: Enum.any?(@test_only_file_patterns, &Regex.match?(&1, path))

  defp extract_files(payload) do
    payload
    |> fetch([:files, "files"])
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp extract_string(payload, keys) do
    case fetch(payload, keys) do
      val when is_binary(val) -> String.trim(val)
      _ -> ""
    end
  end

  defp normalize_repo_key(payload) do
    case fetch(payload, [:repo_key, "repo_key", :repo, "repo"]) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: "default", else: trimmed

      _ ->
        "default"
    end
  end

  defp fetch(map, keys) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, val} when not is_nil(val) -> val
        _ -> nil
      end
    end)
  end

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(_), do: false

  defp clean_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp clean_string(_), do: nil

  defp random_id, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(16), padding: false)
end
