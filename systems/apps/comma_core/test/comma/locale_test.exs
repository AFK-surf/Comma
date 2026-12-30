defmodule Comma.LocaleTest do
  use ExUnit.Case, async: false
  alias Comma.{Locale, HomeOnboarding}
  alias Comma.HomeOnboarding.{Geo, Holidays, Weather}

  test "account language precedes the primary request language and ignores country" do
    for tag <-
          ~w(zh zh-CN zh-Hans zh_Hans zh-SG zh-TW zh-HK zh-Hant zh-Hans-US zh-Hans-SG zh-MO zh-Hant-MO) ++
            [:zh, :zh_cn],
        do: assert(Locale.zh?(tag))

    for tag <- ["en", "en-US", :en], do: assert(Locale.normalize(tag) == "en")
    for tag <- [nil, "", "unknown"], do: assert(is_nil(Locale.normalize(tag)))
    conn = %{req_headers: [{"accept-language", "zh-Hans;q=0.9,en;q=0.8"}, {"cf-ipcountry", "US"}]}
    assert Locale.resolve(%{locale: :en}, conn) == "en"
    assert Locale.resolve(nil, conn) == "zh-CN"
    assert Locale.resolve(nil, nil) == "en"

    assert Locale.resolve(nil, %{req_headers: [{"Accept-Language", "fr-FR,zh-CN;q=0.9"}]}) ==
             "zh-CN"

    assert Locale.resolve(nil, %{"ACCEPT-LANGUAGE" => "fr, en-US, zh-CN"}) == "en"
  end

  test "request language uses the highest positive quality, preserving ties" do
    for {header, expected} <- [
          {"zh-CN;q=0, en-US", "en"},
          {"en;q=0.5, zh-CN;q=0.9", "zh-CN"},
          {"zh-MO;q=0.8, en;q=0.8", "zh-CN"},
          {"en;q=0.8, zh-Hans-US;q=0.8", "en"}
        ] do
      assert Locale.resolve(nil, %{"Accept-Language" => header}) == expected
    end
  end

  test "untitled canonical chats use the viewer's default title" do
    workspace = %{"id" => "ws", "salix_tenant_id" => "tenant", "default_group_id" => "grp"}
    chat = %{"kind" => "user_chat", "conversation_id" => "chat"}

    for {locale, expected} <- [{"zh-CN", "聊天"}, {"en-US", "Chat"}, {nil, "Chat"}] do
      presented = Comma.Conversations.present_canonical(workspace, chat, %{"locale" => locale})
      assert presented["title"] == expected
    end
  end

  defp specs(lang) do
    Enum.flat_map(
      ~w(google github slack linear notion feishu lark figma zoom),
      &HomeOnboarding.plugin_specs(&1, nil, user: %{"locale" => lang})
    )
  end

  test "two simultaneous viewers see their own language on the same ten untouched cards" do
    rows =
      Enum.map(
        specs("en"),
        &Map.merge(&1, %{"view_rev" => 1, "phase" => "hidden", "id" => &1["seed_key"], "col" => 1})
      )

    assert length(rows) == 10
    geo = fn -> flunk("unexpected geo lookup") end

    jobs =
      for lang <- ["zh-CN", "en"] do
        Task.async(fn ->
          HomeOnboarding.refresh_ephemeral_layout(%{"widgets" => rows}, geo, locale: lang)[
            "widgets"
          ]
        end)
      end

    [zh, en] = Task.await_many(jobs, :infinity)
    assert en == rows

    for {card, expected} <- Enum.zip(zh, specs("zh-CN")) do
      assert Map.take(card, Map.keys(expected)) == expected
      assert card["id"] == expected["seed_key"] and card["col"] == 1 and card["phase"] == "hidden"

      if card["kind"] == "builtin" do
        assert card["title"] == "会议"
      else
        view = card["ui_payload"]["view"]
        assert view["subtitle"] =~ ~r/\p{Han}/u
        assert card["ui_payload"]["summary"] =~ view["subtitle"]
        assert hd(view["children"])["text"] =~ ~r/\p{Han}/u

        if card["size"] == "large" do
          button = List.last(view["children"])
          assert button["label"] == "立即更新"
          assert button["action"] == %{"refresh" => true}
        else
          assert hd(view["children"])["text"] == "已就绪，打开 ⋯ 即可刷新。"
        end
      end
    end

    for row <- rows,
        patch <- [
          %{"view_rev" => 2},
          %{"loop_id" => "loop"},
          %{"schedule_id" => "schedule"},
          %{"phase" => "archived"},
          %{"seed_key" => nil, "kind" => "custom_ui"},
          %{"seed_key" => "app:unknown"}
        ] do
      protected = Map.merge(row, patch)
      assert HomeOnboarding.project_widget(protected, geo, locale: :zh) == protected
    end
  end

  test "only untouched default meetings titles are translated, including legacy rows" do
    geo = fn -> flunk("unexpected location lookup") end

    for key <- [nil, "builtin:meetings"] do
      row = %{
        "seed_key" => key,
        "kind" => "builtin",
        "builtin_type" => "meetings",
        "title" => "Meetings",
        "view_rev" => 1,
        "phase" => "pinned",
        "state_json" => %{"seedKey" => "default:weather", "note" => "preserve"}
      }

      zh = Map.put(row, "title", "会议")
      assert HomeOnboarding.project_widget(row, geo, locale: "zh-CN") == zh
      assert HomeOnboarding.project_widget(zh, geo, locale: "en") == row

      for patch <- [
            %{"title" => "Weekly"},
            %{"view_rev" => 2},
            %{"phase" => "archived"},
            %{"loop_id" => "loop"},
            %{"schedule_id" => "schedule"},
            %{"kind" => "custom_ui"},
            %{"builtin_type" => "other"},
            %{"seed_key" => "unknown"}
          ] do
        edited = Map.merge(row, patch)
        assert HomeOnboarding.project_widget(edited, geo, locale: "zh-CN") == edited
      end
    end
  end

  test "renaming a Feishu card preserves its title while localizing the action" do
    [app] = HomeOnboarding.plugin_specs("feishu")
    row = Map.merge(app, %{"title" => "我的飞书", "icon" => "star", "view_rev" => 1})
    card = HomeOnboarding.project_widget(row, nil, locale: "zh-CN")
    assert card["title"] == "我的飞书"
    assert card["icon"] == "star"
    [body, button] = card["ui_payload"]["view"]["children"]
    assert body["text"] =~ "汇总未读的飞书消息"
    assert button["label"] == "立即更新"
    assert button["action"] == %{"refresh" => true}
    english = HomeOnboarding.project_widget(card, nil, locale: "en")
    assert english["title"] == "我的飞书"
    assert english["ui_payload"] == app["ui_payload"]
  end

  test "weather and holiday content refresh without replacing custom titles" do
    geo = Geo.default("US")

    opts = [
      locale: "zh-CN",
      now: ~U[2032-01-01 16:00:00Z],
      fetcher: fn _ ->
        {:ok, %{temperature: 20, glyph: "haze", label: "霾"}}
      end
    ]

    for title <- ["Home Weather", "北京天气", "Paris Weather", "Paris天气"] do
      weather = %{
        "seed_key" => "default:weather",
        "view_rev" => 1,
        "title" => title,
        "state_json" => %{"city" => "Paris"}
      }

      projected = HomeOnboarding.project_widget(weather, geo, opts)
      expected = if String.starts_with?(title, "Paris"), do: geo.city <> "天气", else: title
      assert projected["title"] == expected
    end

    for {key, previous, default} <- [
          {"default:weather", "Paris Weather", geo.city <> "天气"},
          {"default:next_holiday", "Spring Festival", "元旦"},
          {"default:next_holiday", "成人の日", "元旦"}
        ] do
      row = %{"seed_key" => key, "view_rev" => 1, "title" => previous}
      projected = HomeOnboarding.project_widget(row, geo, opts)
      assert projected["title"] == default
      if key == "default:weather", do: assert(projected["ui_payload"]["summary"] =~ "霾")
      renamed = HomeOnboarding.project_widget(Map.put(row, "title", "我的日程"), geo, opts)
      assert renamed["title"] == "我的日程"
      assert renamed["ui_payload"] == projected["ui_payload"]
    end
  end

  test "holiday dates depend on country, names and countdown depend on language" do
    for country <- ~w(US CN JP HK TW SG GB DE FR ZZ) do
      en = Holidays.holidays_for_year(country, 2026)
      zh = Holidays.holidays_for_year(country, 2026, "zh-CN")
      assert length(en) > 0

      for {{name, date}, {translated, local_date}} <- Enum.zip(en, zh) do
        assert date == local_date
        refute name =~ ~r/\p{Han}/u
        refute translated =~ ~r/[a-zA-Z]/
      end

      for {lang, title, count} <- [{"zh-CN", "元旦", "今天"}, {"en", "New Year's Day", "Today"}] do
        spec = Holidays.build_widget_spec(%{country: country, locale: lang}, ~D[2026-01-01])
        assert spec["title"] == title
        assert spec["ui_payload"]["summary"] =~ count
      end
    end
  end

  test "weather shares only raw observations across languages, including failed lookups" do
    geo = Geo.default("US")

    live = fn _ ->
      {:ok,
       %{temperature: 23, high: 25, low: 16, weather_code: 2, tomorrow_high: 26, tomorrow_low: 17}}
    end

    for {lang, label, day, error} <- [
          {"zh-CN", "多云 · 最高 25° 最低 16°", "明天", "暂无法获取位置"},
          {"en", "Partly cloudy · H 25° L 16°", "Tomorrow", "Location unavailable"}
        ] do
      spec =
        Weather.build_widget_spec(geo, locale: lang, fetcher: live, now: ~U[2032-02-01 01:00:00Z])

      assert Jason.encode!(spec) =~ label
      assert Jason.encode!(spec) =~ day

      fallback =
        Weather.build_widget_spec(geo,
          locale: lang,
          fetcher: fn _ -> {:error, :offline} end,
          now: ~U[2032-02-01 02:00:00Z]
        )

      assert Jason.encode!(fallback) =~ error
    end
  end
end
