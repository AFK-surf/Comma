defmodule CommaWeb.AppStoreConnectStudio.SummaryFormatter do
  @moduledoc """
  Localized (English / Chinese) formatting for App Store Connect Studio New Tab
  summary snapshots produced by `SalixAgent.AppStoreConnect.Summary`.
  """

  def resolve_lang(accept_language, query_params, user) do
    # The client's own language setting (the `locale` query) wins over the browser's header.
    raw =
      clean_str(Map.get(query_params || %{}, "locale")) ||
        clean_str(accept_language) ||
        clean_str(is_map(user) && Map.get(user, "locale")) ||
        "en"

    primary =
      raw
      |> String.split(",")
      |> List.first("")
      |> String.split(";")
      |> List.first("")
      |> String.trim()
      |> String.downcase()

    if String.starts_with?(primary, "zh"), do: :zh, else: :en
  end

  def format_response(app_id, snapshot, lang, cached?) do
    facts = Map.get(snapshot, :facts) || Map.get(snapshot, "facts") || []

    items =
      Enum.map(facts, fn {view, fact} ->
        {text, tone} = format_item(view, fact, lang)
        %{"view" => view, "text" => text, "tone" => tone}
      end)

    %{
      "app_id" => app_id,
      "cached" => cached?,
      "generated_at" => Map.get(snapshot, :generated_at) || Map.get(snapshot, "generated_at"),
      "items" => items
    }
  end

  def format_item(_view, %{status: :unavailable}, :zh), do: {"暂未加载", "neutral"}
  def format_item(_view, %{status: :unavailable}, :en), do: {"Unavailable", "neutral"}

  # TestFlight
  def format_item("testflight", %{invalid: n}, :zh) when is_integer(n) and n > 0,
    do: {"#{n} 个构建处理失败", "attention"}

  def format_item("testflight", %{invalid: 1}, :en), do: {"1 failed build", "attention"}

  def format_item("testflight", %{invalid: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} failed builds", "attention"}

  def format_item("testflight", %{expiring_soon: n, min_expiring_days: d}, :zh)
      when is_integer(n) and n > 0 and is_integer(d),
      do: {"#{n} 个构建 #{d} 天内过期", "attention"}

  def format_item("testflight", %{expiring_soon: 1, min_expiring_days: d}, :en)
      when is_integer(d),
      do: {"1 build expires in #{d}d", "attention"}

  def format_item("testflight", %{expiring_soon: n, min_expiring_days: d}, :en)
      when is_integer(n) and n > 1 and is_integer(d),
      do: {"#{n} builds expire in #{d}d", "attention"}

  def format_item("testflight", %{processing: n}, :zh) when is_integer(n) and n > 0,
    do: {"#{n} 个构建处理中", "progress"}

  def format_item("testflight", %{processing: 1}, :en), do: {"1 build processing", "progress"}

  def format_item("testflight", %{processing: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} builds processing", "progress"}

  def format_item("testflight", %{latest_version: ver, active: act}, :zh)
      when is_binary(ver) and ver != "",
      do: {"最新构建 ##{ver}，#{act || 0} 个可用", "neutral"}

  def format_item("testflight", %{latest_version: ver, active: act}, :en)
      when is_binary(ver) and ver != "",
      do: {"Latest ##{ver}, #{act || 0} active", "neutral"}

  def format_item("testflight", _fact, :zh), do: {"暂无 TestFlight 构建", "neutral"}
  def format_item("testflight", _fact, :en), do: {"No TestFlight builds", "neutral"}

  # ASO
  def format_item("aso", %{unanswered_low: n}, :zh) when is_integer(n) and n > 0,
    do: {"#{n} 条差评待回复", "attention"}

  def format_item("aso", %{unanswered_low: 1}, :en),
    do: {"1 low-rating review needs reply", "attention"}

  def format_item("aso", %{unanswered_low: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} low-rating reviews need reply", "attention"}

  def format_item("aso", %{unanswered: n}, :zh) when is_integer(n) and n > 0,
    do: {"#{n} 条新评价待回复", "attention"}

  def format_item("aso", %{unanswered: 1}, :en), do: {"1 review needs reply", "attention"}

  def format_item("aso", %{unanswered: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} reviews need reply", "attention"}

  def format_item("aso", %{recent_count: c, avg_rating: avg}, :zh)
      when is_integer(c) and c > 0 and is_number(avg),
      do: {"近期均分 #{avg}，评价已全部回复", "neutral"}

  def format_item("aso", %{recent_count: c, avg_rating: avg}, :en)
      when is_integer(c) and c > 0 and is_number(avg),
      do: {"Recent #{avg}★, all replied", "neutral"}

  def format_item("aso", _fact, :zh), do: {"暂无用户评价", "neutral"}
  def format_item("aso", _fact, :en), do: {"No customer reviews yet", "neutral"}

  # App Review
  def format_item("app-review", %{version: ver, state: state}, :zh)
      when is_binary(ver) and
             state in ~w(REJECTED METADATA_REJECTED INVALID_BINARY DEVELOPER_REJECTED),
      do: {"#{ver} 审核被拒", "attention"}

  def format_item("app-review", %{version: ver, state: state}, :en)
      when is_binary(ver) and
             state in ~w(REJECTED METADATA_REJECTED INVALID_BINARY DEVELOPER_REJECTED),
      do: {"#{ver} rejected", "attention"}

  def format_item("app-review", %{version: ver, state: "IN_REVIEW"}, :zh) when is_binary(ver),
    do: {"#{ver} 审核中", "progress"}

  def format_item("app-review", %{version: ver, state: "IN_REVIEW"}, :en) when is_binary(ver),
    do: {"#{ver} in review", "progress"}

  def format_item("app-review", %{version: ver, state: "WAITING_FOR_REVIEW"}, :zh)
      when is_binary(ver),
      do: {"#{ver} 等待审核", "progress"}

  def format_item("app-review", %{version: ver, state: "WAITING_FOR_REVIEW"}, :en)
      when is_binary(ver),
      do: {"#{ver} waiting for review", "progress"}

  def format_item("app-review", %{version: ver, state: state}, :zh)
      when is_binary(ver) and
             state in ~w(PENDING_DEVELOPER_RELEASE PENDING_APPLE_RELEASE PROCESSING_FOR_APP_STORE),
      do: {"#{ver} 待发布", "progress"}

  def format_item("app-review", %{version: ver, state: state}, :en)
      when is_binary(ver) and
             state in ~w(PENDING_DEVELOPER_RELEASE PENDING_APPLE_RELEASE PROCESSING_FOR_APP_STORE),
      do: {"#{ver} pending release", "progress"}

  def format_item("app-review", %{version: ver, state: "PREPARE_FOR_SUBMISSION"}, :zh)
      when is_binary(ver),
      do: {"#{ver} 准备提交", "neutral"}

  def format_item("app-review", %{version: ver, state: "PREPARE_FOR_SUBMISSION"}, :en)
      when is_binary(ver),
      do: {"#{ver} ready to submit", "neutral"}

  def format_item("app-review", %{version: ver, state: state}, :zh)
      when is_binary(ver) and state in ~w(READY_FOR_SALE READY_FOR_DISTRIBUTION),
      do: {"#{ver} 已上架", "neutral"}

  def format_item("app-review", %{version: ver, state: state}, :en)
      when is_binary(ver) and state in ~w(READY_FOR_SALE READY_FOR_DISTRIBUTION),
      do: {"#{ver} live", "neutral"}

  def format_item("app-review", %{version: ver}, :zh) when is_binary(ver),
    do: {"当前版本 #{ver}", "neutral"}

  def format_item("app-review", %{version: ver}, :en) when is_binary(ver),
    do: {"Version #{ver}", "neutral"}

  def format_item("app-review", _fact, :zh), do: {"暂无版本提交", "neutral"}
  def format_item("app-review", _fact, :en), do: {"No submissions yet", "neutral"}

  # Sales Reports
  def format_item("sales-reports", %{vendor_available: false}, :zh),
    do: {"暂未开通销售报告访问", "neutral"}

  def format_item("sales-reports", %{vendor_available: false}, :en),
    do: {"Sales access unavailable", "neutral"}

  def format_item("sales-reports", %{period: :week, units: u}, :zh) when is_integer(u),
    do: {"上周 #{u} 次下载", "neutral"}

  def format_item("sales-reports", %{period: :week, units: u}, :en) when is_integer(u),
    do: {"#{u} units last week", "neutral"}

  def format_item("sales-reports", %{period: :day, units: u}, :zh) when is_integer(u),
    do: {"昨日 #{u} 次下载", "neutral"}

  def format_item("sales-reports", %{period: :day, units: u}, :en) when is_integer(u),
    do: {"#{u} units yesterday", "neutral"}

  def format_item("sales-reports", _fact, :zh), do: {"近期暂无销售数据", "neutral"}
  def format_item("sales-reports", _fact, :en), do: {"No recent sales data", "neutral"}

  # Xcode Cloud
  def format_item("xcode-cloud", %{configured: false}, :zh), do: {"未配置 Xcode Cloud", "neutral"}
  def format_item("xcode-cloud", %{configured: false}, :en), do: {"Not configured", "neutral"}

  def format_item("xcode-cloud", %{has_runs: false}, :zh),
    do: {"已配置，暂无构建记录", "neutral"}

  def format_item("xcode-cloud", %{has_runs: false}, :en),
    do: {"Configured, no builds yet", "neutral"}

  def format_item("xcode-cloud", %{execution_progress: p, number: num}, :zh)
      when p in ~w(PENDING RUNNING),
      do: {"##{num} 构建进行中", "progress"}

  def format_item("xcode-cloud", %{execution_progress: p, number: num}, :en)
      when p in ~w(PENDING RUNNING),
      do: {"Build ##{num} running", "progress"}

  def format_item("xcode-cloud", %{completion_status: s}, :zh) when s in ~w(FAILED ERRORED),
    do: {"最近一次构建失败", "attention"}

  def format_item("xcode-cloud", %{completion_status: s}, :en) when s in ~w(FAILED ERRORED),
    do: {"Latest build failed", "attention"}

  def format_item("xcode-cloud", %{completion_status: "SUCCEEDED", number: num}, :zh),
    do: {"##{num} 构建通过", "neutral"}

  def format_item("xcode-cloud", %{completion_status: "SUCCEEDED", number: num}, :en),
    do: {"Build ##{num} passed", "neutral"}

  def format_item("xcode-cloud", %{completion_status: "CANCELED", number: num}, :zh),
    do: {"##{num} 构建已取消", "neutral"}

  def format_item("xcode-cloud", %{completion_status: "CANCELED", number: num}, :en),
    do: {"Build ##{num} canceled", "neutral"}

  def format_item("xcode-cloud", _fact, :zh), do: {"已配置 Xcode Cloud", "neutral"}
  def format_item("xcode-cloud", _fact, :en), do: {"Xcode Cloud active", "neutral"}

  # App Info
  def format_item("app-info", %{state: s}, :zh)
      when s in ~w(REJECTED DEVELOPER_REJECTED METADATA_REJECTED),
      do: {"App 信息需修改", "attention"}

  def format_item("app-info", %{state: s}, :en)
      when s in ~w(REJECTED DEVELOPER_REJECTED METADATA_REJECTED),
      do: {"App info needs fixes", "attention"}

  def format_item("app-info", %{state: s}, :zh) when s in ~w(IN_REVIEW WAITING_FOR_REVIEW),
    do: {"App 信息审核中", "progress"}

  def format_item("app-info", %{state: s}, :en) when s in ~w(IN_REVIEW WAITING_FOR_REVIEW),
    do: {"App info in review", "progress"}

  def format_item("app-info", %{state: "PREPARE_FOR_SUBMISSION"}, :zh),
    do: {"有待提交的草稿信息", "neutral"}

  def format_item("app-info", %{state: "PREPARE_FOR_SUBMISSION"}, :en),
    do: {"Draft info ready", "neutral"}

  def format_item("app-info", %{state: s}, :zh)
      when s in ~w(READY_FOR_SALE READY_FOR_DISTRIBUTION),
      do: {"App 信息已就绪", "neutral"}

  def format_item("app-info", %{state: s}, :en)
      when s in ~w(READY_FOR_SALE READY_FOR_DISTRIBUTION),
      do: {"App info live", "neutral"}

  def format_item("app-info", _fact, :zh), do: {"查看分类与年龄分级", "neutral"}
  def format_item("app-info", _fact, :en), do: {"Categories & age rating", "neutral"}

  # IAP
  def format_item("iap", %{attention: n}, :zh) when is_integer(n) and n > 0,
    do: {"#{n} 个内购项需补充信息", "attention"}

  def format_item("iap", %{attention: 1}, :en), do: {"1 IAP needs attention", "attention"}

  def format_item("iap", %{attention: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} IAPs need attention", "attention"}

  def format_item("iap", %{in_review: n}, :zh) when is_integer(n) and n > 0,
    do: {"#{n} 个内购项审核中", "progress"}

  def format_item("iap", %{in_review: 1}, :en), do: {"1 IAP in review", "progress"}

  def format_item("iap", %{in_review: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} IAPs in review", "progress"}

  def format_item("iap", %{total: n}, :zh) when is_integer(n) and n > 0,
    do: {"#{n} 个内购项目", "neutral"}

  def format_item("iap", %{total: 1}, :en), do: {"1 in-app purchase", "neutral"}

  def format_item("iap", %{total: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} in-app purchases", "neutral"}

  def format_item("iap", _fact, :zh), do: {"暂无内购项目", "neutral"}
  def format_item("iap", _fact, :en), do: {"No in-app purchases", "neutral"}

  # App Clips
  def format_item("app-clips", %{count: n}, :zh) when is_integer(n) and n > 0,
    do: {"已配置 #{n} 个 App Clip", "neutral"}

  def format_item("app-clips", %{count: 1}, :en), do: {"1 App Clip configured", "neutral"}

  def format_item("app-clips", %{count: n}, :en) when is_integer(n) and n > 1,
    do: {"#{n} App Clips configured", "neutral"}

  def format_item("app-clips", _fact, :zh), do: {"未配置 App Clip", "neutral"}
  def format_item("app-clips", _fact, :en), do: {"No App Clips configured", "neutral"}

  def format_item(_view, _fact, :zh), do: {"正常", "neutral"}
  def format_item(_view, _fact, :en), do: {"Ready", "neutral"}

  defp clean_str(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp clean_str(_), do: nil
end
