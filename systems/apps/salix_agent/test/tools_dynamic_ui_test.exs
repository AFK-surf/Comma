defmodule SalixAgent.Tools.DynamicUITest do
  use SystemsClock.Case, async: true
  alias SalixAgent.Tools.DynamicUI
  alias SalixStore.DynamicUIView

  defp input do
    %{
      "html" => "<p id=\"temperature\">26 °C</p>",
      "script" => "comma.text('temperature', comma.data.temperature)",
      "data" => %{"temperature" => "27 °C"},
      "summary" => "Singapore: 27 °C"
    }
  end

  # Markup alone: a script would have to name its elements.
  # The same check for a Group with Home Spaces.
  defp home(args), do: DynamicUI.validate(args, home: true)

  defp html_only(html), do: %{input() | "html" => html, "script" => ""}

  test "accepts data-backed local interaction without executing the script" do
    assert {:ok, %{"version" => 1, "data" => %{"temperature" => "27 °C"}}} =
             DynamicUI.validate(input())
  end

  test "accepts composed widget shells and local actions" do
    html = """
    <div class="widget-grid"><section class="card span-2">
      <div class="widget-head"><h2 class="widget-title">Weather</h2><small class="widget-meta">Observed today</small></div>
      <div class="widget-body"><div class="feature motion-enter"><comma-icon name="partly-cloudy" class="icon-hero tone-warm" aria-label="Partly cloudy"></comma-icon></div><p class="hero">26<span class="unit">°C</span></p><p class="sub">Cloudy</p></div>
      <div class="widget-footer"><button id="refresh" class="primary">Refresh</button></div>
    </section></div>
    """

    assert {:ok, _} =
             DynamicUI.validate(%{
               input()
               | "html" => html,
                 "script" => "comma.on('refresh','click',()=>comma.request('Refresh weather'))"
             })
  end

  test "accepts whole-item HTTPS links and rejects unsafe or nested actions" do
    assert {:ok, _} =
             DynamicUI.validate(
               html_only(
                 ~s(<a href="https://example.test/train"><strong>18:01</strong><span>G1510</span></a>)
               )
             )

    for html <- [
          ~s|<a href="javascript:alert(1)">Train</a>|,
          ~s(<a href="https://user:secret@example.test">Train</a>),
          ~s(<a href="https://example.test"><button>Buy</button></a>)
        ] do
      assert {:error, "html", _, _} = DynamicUI.validate(html_only(html))
    end
  end

  test "accepts HTTPS presentation resources but rejects active requests and unsafe markup" do
    html =
      ~s(<img class="external-photo" src="https://example.test/image.png" alt="Landscape"><link rel="stylesheet" href="https://example.test/theme.css"><script src="https://example.test/library.js"></script>)

    assert {:ok, _} = DynamicUI.validate(html_only(html))

    for markup <- [
          "<img src='http://example.test/x' alt='x'>",
          "<script>alert(1)</script>",
          "<script src='https://example.test/a.js'>alert(1)</script>",
          "<link rel='preload' href='https://example.test/x'>",
          "<div src='https://example.test/x'></div>"
        ] do
      assert {:error, "html", _, _} = DynamicUI.validate(html_only(markup))
    end

    assert {:error, "script", _, _} =
             DynamicUI.validate(Map.put(input(), "script", "fetch('https://example.test/x')"))
  end

  test "accepts line breaks and an omitted optional version reference in calendar cells" do
    args =
      Map.merge(input(), %{
        "html" => "<table><tbody><tr><td>25<br/><small>Holiday</small></td></tr></tbody></table>",
        "script" => "",
        "previous_ui_ref" => nil
      })

    assert {:ok, _} = DynamicUI.validate(args)

    assert {:error, "html", reason, _} =
             DynamicUI.validate(Map.put(args, "html", "<section><iframe></iframe></section>"))

    assert reason =~ "<iframe>"
    assert reason =~ "node 2"
  end

  test "the help example is a declarative view with its state, not a card call" do
    example = DynamicUI.example_params()
    refute Map.has_key?(example, "html")
    refute Map.has_key?(example, "script")
    assert {:ok, %{"version" => 4, "state" => %{"servings" => 7}}} = DynamicUI.validate(example)

    {result, _events} = DynamicUI.create(example, %{agent_id: "agt1_help_example"})
    assert Jason.decode!(result)["content"]["title"] == "Bagel Recipe Scaler"
  end

  test "a legacy card's data still passes the card contract" do
    legacy = legacy_place_card()
    assert {:ok, _} = DynamicUI.validate(legacy)

    empty = put_in(legacy, ["data", "place", "places"], [])
    assert {:error, "data", reason, _} = DynamicUI.validate(empty)
    assert reason =~ "comma.card card (place)"
  end

  test "a card's data fits the one Worker message that carries it" do
    item = fn index, title ->
      %{
        "source" => "zanwei",
        "title" => "##{4000 + index} #{title}",
        "at" => "2026-10-22T09:25:00Z",
        "status" => %{"label" => "已合并", "tone" => "brand"},
        "href" => "https://github.com/AFK-surf/Cue/pull/#{4000 + index}",
        "filterKeys" => ["all", "merged"]
      }
    end

    feed = fn title ->
      card("feed", %{
        "title" => "今天的 PR",
        "items" => Enum.map(0..59, &item.(&1, title))
      })
    end

    # A day's pull requests with plain titles fit.
    assert {:ok, _} = DynamicUI.validate(feed.("fix(chat): keep attachments downloading"))

    # 60 items at the 160-character title limit do not: the client would stop the widget.
    assert {:error, "data", reason, _} = DynamicUI.validate(feed.(String.duplicate("修", 160)))
    assert reason =~ "comma.data.card is over 31 KiB"
  end

  test "each SDK update names an element of the kind the runtime updates" do
    chart = %{
      input()
      | "html" => ~s(<comma-chart id="conversion" aria-label="Conversions"></comma-chart>),
        "script" => "comma.chart('conversion',comma.data.conversion);",
        "data" => %{"conversion" => %{"labels" => ["a"], "values" => [1], "type" => "bar"}}
    }

    assert {:ok, _} = DynamicUI.validate(chart)

    # The runtime stops the whole widget when an update's target is missing or
    # of another kind, as a chart aimed at a section did in a daily report.
    assert {:error, "script", reason, suggestion} =
             DynamicUI.validate(%{chart | "html" => ~s(<section id="conversion"></section>)})

    assert reason =~ "comma.chart target conversion is not a comma-chart"
    assert suggestion =~ ~s(<comma-chart id="conversion">)

    for {html, script, expected} <- [
          {~s(<p id="a"></p>), "comma.text('b','x')", "comma.text target b is not in html"},
          {~s(<p id="a"></p>), "comma.value('a','1')", "comma.value target a is not a input"},
          {~s(<div id="a"></div>), "comma.table('a',comma.data.t)",
           "comma.table target a is not a table"},
          {~s(<table><tbody id="a"></tbody></table>), "comma.text('a','x')",
           "cannot update table structure at a"}
        ] do
      assert {:error, "script", reason, _} =
               DynamicUI.validate(%{input() | "html" => html, "script" => script})

      assert reason =~ expected
    end

    # Targets the script computes are the runtime's to check.
    assert {:ok, _} =
             DynamicUI.validate(%{
               input()
               | "html" => ~s(<p id="row-1"></p><progress id="done"></progress>),
                 "script" =>
                   "comma.text('row-'+1,'x');comma.value('done','1');comma.visible('row-1',true)"
             })
  end

  test "card data takes a status as text and a total as a number" do
    hosts =
      card("feed", %{
        "title" => "服务器",
        "items" => [%{"source" => "API", "title" => "salix-prod-1", "status" => "正常"}]
      })

    assert {:ok, _} = DynamicUI.validate(hosts)

    split =
      card("composition", %{
        "title" => "合并 PR 按领域",
        "total" => 47,
        "segments" => [%{"label" => "clients", "value" => 21}]
      })

    assert {:ok, _} = DynamicUI.validate(split)
  end

  test "bars take a number per category, a table one cell per column, a change its text" do
    bars = fn value ->
      card("bars", %{
        "title" => "流量来源",
        "items" => [%{"label" => "直接访问", "value" => value, "compare" => 96}]
      })
    end

    assert {:ok, _} = DynamicUI.validate(bars.(118))
    assert {:error, "data", reason, _} = DynamicUI.validate(bars.("118"))
    assert reason =~ "items[0].value must be a number"

    table = fn rows ->
      card("table", %{
        "title" => "热销商品",
        "columns" => ["商品", "销量", "较上周"],
        "rows" => rows
      })
    end

    assert {:ok, _} =
             DynamicUI.validate(
               table.([
                 ["机械键盘", 312, %{"text" => "↑2", "tone" => "success"}],
                 ["鼠标", 287, nil],
                 ["支架", "", "—"]
               ])
             )

    assert {:error, "data", reason, _} = DynamicUI.validate(table.([["机械键盘", 312]]))
    assert reason =~ "rows[0] needs 3 entries, as many as columns"

    # A change reads with its unit, so a bare number is not one.
    metric = fn change ->
      card("metric", %{
        "title" => "流量",
        "metrics" => [
          %{"label" => "访客", "value" => "181", "delta" => %{"value" => change}}
        ]
      })
    end

    assert {:ok, _} = DynamicUI.validate(metric.("37.6%"))
    assert {:error, "data", reason, _} = DynamicUI.validate(metric.(37.6))
    assert reason =~ "metrics[0].delta.value must be text"
  end

  test "a widget takes the lowest runtime level that shows it" do
    level = fn input ->
      {:ok, %{"version" => version}} = DynamicUI.validate(input)
      version
    end

    forecast = %{"title" => "新加坡", "current" => %{"temperature" => 27, "condition" => "clear"}}
    bars = %{"title" => "流量来源", "items" => [%{"label" => "直接访问", "value" => 128}]}

    chart = fn data ->
      %{
        input()
        | "html" => ~s(<comma-chart id="trend" aria-label="Trend"></comma-chart>),
          "script" => "comma.chart('trend', comma.data.trend);",
          "data" => %{"trend" => data}
      }
    end

    # Text, a kind and a one-series chart that every runtime shows.
    assert level.(input()) == 1
    assert level.(card("forecast", forecast)) == 1
    assert level.(chart.(%{"type" => "line", "labels" => ["a"], "values" => [1]})) == 1

    # A kind and a chart form that the first runtime does not show.
    assert level.(card("bars", bars)) == 2

    assert level.(
             chart.(%{
               "type" => "line",
               "labels" => ["a"],
               "series" => [%{"name" => "访客", "values" => [1]}]
             })
           ) == 2

    # Places with coordinates draw on a map, and a route is a newer kind.
    place = %{"name" => "Blue Bottle", "distance" => "650 m"}
    spot = %{"name" => "虹桥 T2", "lat" => 31.1945, "lng" => 121.3275}
    assert level.(card("place", %{"title" => "咖啡", "places" => [place]})) == 2

    assert level.(
             card("place", %{
               "title" => "咖啡",
               "places" => [Map.merge(place, %{"lat" => 31.23, "lng" => 121.46})]
             })
           ) == 3

    assert level.(
             card("route", %{
               "title" => "去机场",
               "origin" => %{spot | "name" => "当前位置"},
               "destination" => spot,
               "duration" => "28 分钟"
             })
           ) == 3

    # A kind the script computes cannot be read, so the widget takes the highest level a
    # legacy widget can need. The view tree's level is not one: a client that predates it
    # still shows the widget.
    computed = card("forecast", forecast)

    assert level.(%{
             computed
             | "script" => "comma.card('card', comma.data.kind, comma.data.card);",
               "data" => Map.put(computed["data"], "kind", "forecast")
           }) == 3

    # A card reached through an alias cannot be read either.
    for script <- [
          "const { card } = comma; card('card', 'forecast', comma.data.card);",
          "comma['card']('card', 'forecast', comma.data.card);",
          "comma.card.call(null, 'card', 'forecast', comma.data.card);"
        ] do
      assert level.(%{computed | "script" => script}) == 3
    end
  end

  defp legacy_place_card do
    %{
      "html" => ~s(<section id="card"></section>),
      "script" => "comma.card('card', 'place', comma.data.place);",
      "data" => %{
        "place" => %{
          "title" => "Cafés near Jing'an Temple",
          "source" => "Amap",
          "observedAt" => "2026-10-21T09:00:00Z",
          "places" => [
            %{
              "name" => "Seesaw Yuyuan Road",
              "category" => "Café",
              "note" => "Roastery in an old villa, quiet on weekends",
              "rating" => 4.5,
              "reviews" => "1,120 reviews",
              "status" => %{"label" => "Open", "tone" => "success"},
              "distance" => "1.6 km",
              "eta" => "8 min by bike"
            }
          ]
        }
      },
      "summary" => "Seesaw Yuyuan Road near Jing'an Temple: 4.5, 1.6 km. Source: Amap."
    }
  end

  defp card(kind, data) do
    %{
      input()
      | "html" => "<section id=\"card\"></section>",
        "script" => "comma.card('card', '#{kind}', comma.data.card, 'compact');",
        "data" => %{"card" => data}
    }
  end

  test "create extracts an optional concise title from declarative views and CIR code" do
    ctx = %{agent_id: "agt1_title_test", intelligent_ui_enabled: true}

    {view_result, _events} =
      DynamicUI.create(
        %{
          "view" => %{
            "type" => "surface",
            "title" => "Weather Forecast",
            "children" => [%{"type" => "text", "text" => "27 °C"}]
          },
          "summary" => "27 °C"
        },
        ctx
      )

    assert Jason.decode!(view_result)["content"]["title"] == "Weather Forecast"

    {cir_result, _events} =
      DynamicUI.create(
        %{
          "code" =>
            ~s(<UI title="Nearby 8 Cafés" summary="8 cafés"><Surface><Text>8 cafés</Text></Surface></UI>),
          "summary" => "8 cafés"
        },
        ctx
      )

    assert Jason.decode!(cir_result)["content"]["title"] == "Nearby 8 Cafés"

    {plain_result, _events} =
      DynamicUI.create(
        %{
          "view" => %{"type" => "text", "text" => "27 °C"},
          "summary" => "27 °C"
        },
        ctx
      )

    refute Map.has_key?(Jason.decode!(plain_result)["content"], "title")
  end

  describe "declarative view trees (level 4)" do
    defp declarative_input(view, state \\ %{"servings" => 7, "showTips" => true}) do
      %{
        "view" => view,
        "state" => state,
        "summary" => "Bagel recipe scaled to 7 servings: 525g bread flour, 315g water, 14g salt."
      }
    end

    test "accepts rich composable declarative view trees and assigns version 4" do
      view = %{
        "type" => "surface",
        "title" => "Bagel Recipe Scaler",
        "subtitle" => "Adjust servings to scale ingredients",
        "source" => "Kitchen Notes",
        "observedAt" => "2026-12-19T10:00:00Z",
        "children" => [
          %{
            "type" => "slider",
            "bind" => "servings",
            "label" => "Bagels",
            "min" => 1,
            "max" => 24,
            "step" => 1,
            "unit" => "pcs"
          },
          %{
            "type" => "grid",
            "cols" => 3,
            "children" => [
              %{
                "type" => "metric",
                "label" => "Flour",
                "value" => "{servings * 75}",
                "unit" => "g"
              },
              %{
                "type" => "metric",
                "label" => "Water",
                "value" => "{servings * 45}",
                "unit" => "g"
              },
              %{"type" => "metric", "label" => "Salt", "value" => "{servings * 2}", "unit" => "g"}
            ]
          },
          %{"type" => "toggle", "bind" => "showTips", "label" => "Show baking tips"},
          %{
            "type" => "text",
            "when" => "showTips",
            "role" => "caption",
            "text" => "Boil each bagel 60s per side before baking."
          },
          %{
            "type" => "row",
            "gap" => "sm",
            "children" => [
              %{
                "type" => "button",
                "label" => "+1 bagel",
                "variant" => "secondary",
                "action" => %{"inc" => "servings", "by" => 1, "min" => 1, "max" => 24}
              },
              %{
                "type" => "button",
                "label" => "Add to shopping list",
                "variant" => "primary",
                "action" => %{"request" => "Add ingredients for {servings} bagels to my list"}
              }
            ]
          }
        ]
      }

      assert {:ok, %{"version" => 4, "view" => ^view, "state" => %{"servings" => 7}}} =
               DynamicUI.validate(declarative_input(view))

      ctx = %{agent_id: "agt1_view_title"}
      {res, _events} = DynamicUI.create(declarative_input(view), ctx)
      block = Jason.decode!(res)["content"]
      assert block["version"] == 4
      assert block["title"] == "Bagel Recipe Scaler"
    end

    test "rejects a card node in a view: card templates stay in legacy comma.card widgets" do
      view = %{
        "type" => "stack",
        "children" => [
          %{
            "type" => "card",
            "kind" => "metric",
            "data" => %{
              "title" => "Latency",
              "metrics" => [%{"label" => "P95", "value" => "42", "unit" => "ms"}]
            }
          }
        ]
      }

      assert {:error, "view", reason, hint} = DynamicUI.validate(declarative_input(view, %{}))
      assert reason =~ ~s(Unsupported view node type "card")
      assert hint =~ "comma.card"
    end

    test "rejects data next to a view: a view reads state" do
      args =
        declarative_input(%{"type" => "text", "text" => "{n}"}) |> Map.put("data", %{"n" => 3})

      assert {:error, "data", _, hint} = DynamicUI.validate(args)
      assert hint =~ "state"

      empty = declarative_input(%{"type" => "text", "text" => "Hi"}) |> Map.put("data", %{})
      assert {:ok, _} = DynamicUI.validate(empty)
    end

    test "rejects a state key with a hyphen, which {expr} reads as minus" do
      view = %{"type" => "text", "text" => "{bagel_count * 75}"}
      assert {:ok, _} = DynamicUI.validate(declarative_input(view, %{"bagel_count" => 7}))

      assert {:error, "state", _, hint} =
               DynamicUI.validate(declarative_input(view, %{"bagel-count" => 7}))

      assert hint =~ "snake_case"

      stepper = %{
        "type" => "stepper",
        "bind" => "bagel-count",
        "label" => "N",
        "min" => 1,
        "max" => 9
      }

      assert {:error, "view", _, _} = DynamicUI.validate(declarative_input(stepper, %{}))
    end

    test "answers a viewBox past float range with a repair hint, never a crash" do
      huge = String.duplicate("9", 310)

      for box <- ["0 0 #{huge} 10", "0 0 10 #{huge}", "#{huge} 0 10 10"] do
        node = %{
          "type" => "svg",
          "viewBox" => box,
          "shapes" => [%{"type" => "circle", "cx" => 1, "cy" => 1, "r" => 1}]
        }

        assert {:error, "view", reason, _} = DynamicUI.validate(declarative_input(node, %{}))
        assert reason =~ "viewBox"
      end
    end

    test "rejects mixing declarative view with legacy html or script" do
      mixed =
        declarative_input(%{"type" => "text", "text" => "Hello"})
        |> Map.put("html", "<p>Legacy</p>")

      assert {:error, "view", reason, _} = DynamicUI.validate(mixed)
      assert reason =~ "not both"
    end

    test "rejects adversarial edge cases: unsafe urls, bad controls, mismatched tables" do
      # Invalid slider range
      bad_slider = %{
        "type" => "slider",
        "bind" => "x",
        "label" => "Broken",
        "min" => 10,
        "max" => 5
      }

      assert {:error, "view", _, _} = DynamicUI.validate(declarative_input(bad_slider, %{}))

      # Mismatched table row length
      bad_table = %{
        "type" => "table",
        "columns" => ["A", "B"],
        "rows" => [["only-one"]]
      }

      assert {:error, "view", reason, _} = DynamicUI.validate(declarative_input(bad_table, %{}))
      assert reason =~ "table.rows[0] must have 2 cells"

      # Duplicate tab ids
      dup_tabs = %{
        "type" => "tabs",
        "id" => "t1",
        "items" => [
          %{"id" => "a", "label" => "One", "body" => []},
          %{"id" => "a", "label" => "Two", "body" => []}
        ]
      }

      assert {:error, "view", _, _} = DynamicUI.validate(declarative_input(dup_tabs, %{}))

      # Unsafe openUrl & link href
      bad_btn = %{
        "type" => "button",
        "label" => "Click",
        "action" => %{"openUrl" => "javascript:alert(1)"}
      }

      assert {:error, "view", _, _} = DynamicUI.validate(declarative_input(bad_btn, %{}))

      bad_link = %{"type" => "link", "label" => "Creds", "href" => "https://u:p@example.test"}
      assert {:error, "view", _, _} = DynamicUI.validate(declarative_input(bad_link, %{}))

      # Multiple actions in one button
      multi_act = %{
        "type" => "button",
        "label" => "Both",
        "action" => %{"toggle" => "a", "request" => "hi"}
      }

      assert {:error, "view", _, _} = DynamicUI.validate(declarative_input(multi_act, %{}))

      # Non-scalar state value
      assert {:error, "state", _, _} =
               DynamicUI.validate(
                 declarative_input(%{"type" => "text", "text" => "ok"}, %{"nested" => %{"a" => 1}})
               )
    end

    test "rejects a tree nested deeper than 12 levels" do
      nested = fn levels ->
        Enum.reduce(1..levels, %{"type" => "text", "text" => "leaf"}, fn _, child ->
          %{"type" => "stack", "children" => [child]}
        end)
      end

      assert {:ok, _} = home(declarative_input(nested.(12), %{}))
      assert {:error, "view", reason, _} = home(declarative_input(nested.(13), %{}))
      assert reason =~ "depth"
    end

    test "rejects a tree of more than 250 nodes" do
      wide = fn nodes ->
        %{
          "type" => "stack",
          "children" => List.duplicate(%{"type" => "text", "text" => "leaf"}, nodes - 1)
        }
      end

      assert {:ok, _} = home(declarative_input(wide.(250), %{}))
      assert {:error, "view", reason, _} = home(declarative_input(wide.(251), %{}))
      assert reason =~ "nodes"
    end

    test "accepts the stepper, segmented, diff, range_bar and svg primitives" do
      view = %{
        "type" => "surface",
        "title" => "Draft review",
        "children" => [
          %{
            "type" => "stepper",
            "bind" => "servings",
            "label" => "Bagels",
            "min" => 1,
            "max" => 24
          },
          %{
            "type" => "segmented",
            "bind" => "mode",
            "options" => [
              %{"value" => "diff", "label" => "Diff"},
              %{"value" => "new", "label" => "Revised"}
            ]
          },
          %{
            "type" => "diff",
            "when" => "mode=diff",
            "segments" => [
              %{"kind" => "same", "text" => "We ship "},
              %{"kind" => "del", "text" => "Friday"},
              %{"kind" => "add", "text" => "Monday"}
            ]
          },
          %{
            "type" => "range_bar",
            "min" => 0,
            "max" => 24,
            "ticks" => ["0", "6", "12", "18", "24"],
            "ranges" => [
              %{"label" => "Tokyo", "start" => 9, "end" => 18},
              %{"label" => "Overlap", "start" => 9, "end" => 11, "tone" => "brand"}
            ]
          },
          %{
            "type" => "svg",
            "viewBox" => "0 0 120 60",
            "ariaLabel" => "Sun path",
            "shapes" => [
              %{"type" => "path", "d" => "M 0 60 Q 60 -20 120 60", "dash" => true},
              %{
                "type" => "circle",
                "cx" => 60,
                "cy" => 20,
                "r" => 4,
                "fill" => true,
                "tone" => "warning"
              },
              %{"type" => "text", "x" => 60, "y" => 58, "text" => "Noon", "anchor" => "middle"}
            ]
          }
        ]
      }

      assert {:ok, %{"version" => 4}} =
               DynamicUI.validate(declarative_input(view, %{"servings" => 7, "mode" => "diff"}))
    end

    test "rejects unsafe or malformed new primitives" do
      bad = [
        %{"type" => "stepper", "bind" => "n", "label" => "N", "min" => 5, "max" => 5},
        %{"type" => "segmented", "bind" => "m", "options" => [%{"value" => "a", "label" => "A"}]},
        %{"type" => "diff", "segments" => [%{"kind" => "move", "text" => "x"}]},
        %{
          "type" => "range_bar",
          "min" => 0,
          "max" => 10,
          "ranges" => [%{"start" => 8, "end" => 12}]
        },
        %{
          "type" => "svg",
          "viewBox" => "0 0 10 10",
          "shapes" => [%{"type" => "image", "href" => "https://x.test/a.png"}]
        },
        %{
          "type" => "svg",
          "viewBox" => "0 0 10 10",
          "shapes" => [%{"type" => "path", "d" => "M0 0 url(javascript:alert(1))"}]
        },
        %{
          "type" => "svg",
          "viewBox" => "0 0 10 10",
          "shapes" => List.duplicate(%{"type" => "circle", "cx" => 1, "cy" => 1, "r" => 1}, 65)
        },
        %{"type" => "toggle", "bind" => "__proto__", "label" => "Proto"},
        %{
          "type" => "svg",
          "viewBox" => "0 0 10 10",
          "shapes" => [%{"type" => "circle", "cx" => 1, "cy" => 1, "r" => -1}]
        },
        %{
          "type" => "svg",
          "viewBox" => "0 0 10 10",
          "shapes" => [%{"type" => "rect", "x" => 0, "y" => 0, "width" => -4, "height" => 2}]
        },
        %{
          "type" => "svg",
          "viewBox" => "0 0 10 10",
          "shapes" => [
            %{"type" => "rect", "x" => 0, "y" => 0, "width" => 4, "height" => 2, "rx" => -1}
          ]
        }
      ]

      for node <- bad do
        assert {:error, "view", _, _} = DynamicUI.validate(declarative_input(node, %{})),
               inspect(node)
      end
    end

    test "declarative_only mode accepts declarative views and rejects legacy html/script/data" do
      example = DynamicUI.example_params()
      assert {:ok, %{"version" => 4}} = DynamicUI.validate(example, declarative_only: true)

      valid = declarative_input(%{"type" => "text", "text" => "26 °C"}, %{})
      assert {:ok, %{"version" => 4}} = DynamicUI.validate(valid, declarative_only: true)

      for rejected <- [
            input(),
            Map.put(valid, "html", "<p>Legacy</p>"),
            Map.put(valid, "script", ""),
            Map.put(valid, "data", %{}),
            %{"view" => %{}, "summary" => "Empty"},
            %{"summary" => "No view"},
            "not-a-map"
          ] do
        assert {:error, "view", reason, _hint} =
                 DynamicUI.validate(rejected, declarative_only: true),
               inspect(rejected)

        assert reason =~ "declarative view"
      end
    end

    test "router role create persists declarative view with nil origin_task_id and rejects legacy fields" do
      router_ctx = %{agent_id: "agt1_router_ui", role: "router"}
      example = DynamicUI.example_params()

      {result, [event]} = DynamicUI.create(example, router_ctx)
      decoded = Jason.decode!(result)
      block = decoded["content"]

      assert block["type"] == "dynamic_ui"
      assert block["origin_task_id"] == nil
      assert block["version"] == 4
      assert block["ui_ref"] == decoded["ui_ref"]
      assert String.starts_with?(block["path"], "/.salix/ui/")
      assert event["ref"]["uuid"] == decoded["ui_ref"]

      for legacy_args <- [
            input(),
            Map.put(example, "html", "<p>Hi</p>"),
            Map.put(example, "script", ""),
            Map.put(example, "data", %{})
          ] do
        err = DynamicUI.create(legacy_args, router_ctx) |> Jason.decode!()
        assert err["error"] == "invalid_dynamic_ui"
        assert err["field"] == "view"
      end

      string_role_err =
        DynamicUI.create(input(), %{"agent_id" => "agt1_router_ui", "role" => "router"})
        |> Jason.decode!()

      assert string_role_err["error"] == "invalid_dynamic_ui"

      # Worker role also freezes legacy html/script writes in favor of CIR code / declarative view.
      worker_err =
        DynamicUI.create(input(), %{agent_id: "agt1_worker_ui", role: "worker"})
        |> Jason.decode!()

      assert worker_err["error"] == "invalid_dynamic_ui"
      assert worker_err["field"] == "view"
    end
  end

  describe "Home widgets (level 5)" do
    # The widgets every renderer draws in its own tests and pictures.
    @home_widgets Path.expand("../../../../clients/shared/home-widgets.json", __DIR__)
    @external_resource @home_widgets
    # Cards the same renderers draw in a chat message.
    @chat_widgets Path.expand("../../../../clients/shared/chat-widgets.json", __DIR__)
    @external_resource @chat_widgets

    defp surface(children), do: %{"type" => "surface", "title" => "T", "children" => children}
    defp text(attrs \\ %{}), do: Map.merge(%{"type" => "text", "text" => "Hi"}, attrs)
    defp list(item), do: %{"type" => "list", "items" => [item]}
    defp segment, do: %{"label" => "Part", "value" => 2}

    defp validated(child),
      do: home(%{"view" => surface([child]), "summary" => "s"})

    test "accepts the shared Home widgets as they are and marks them for level 5 runtimes" do
      widgets = @home_widgets |> File.read!() |> Jason.decode!()
      assert map_size(widgets) == 8

      for {_name, widget} <- widgets do
        view = widget["view"]

        assert {:ok, %{"version" => 5, "view" => ^view}} =
                 home(Map.delete(widget, "version"))
      end
    end

    test "accepts the shared chat cards as they are, at the level each one names" do
      for {name, widget} <- @chat_widgets |> File.read!() |> Jason.decode!() do
        {view, version} = {widget["view"], widget["version"]}

        assert {:ok, %{"version" => ^version, "view" => ^view}} =
                 home(Map.delete(widget, "version")),
               name
      end
    end

    test "raises the level for each drawing and tone a level 4 runtime lacks" do
      chart = %{"type" => "chart", "chart" => "bar", "labels" => ["a", "b"], "values" => [1, 2]}

      for child <- [
            %{"type" => "gauge", "value" => 3, "ends" => ["0", "5"], "max" => 5},
            %{"type" => "progress", "value" => 3, "steps" => 5},
            %{"type" => "progress", "segments" => List.duplicate(segment(), 2), "max" => 9},
            %{"type" => "metric", "value" => "11°"},
            text(%{"role" => "label"}),
            text(%{"tone" => "info"}),
            %{
              "type" => "kv",
              "items" => [%{"label" => "L", "value" => "v", "tone" => "info"}]
            },
            %{
              "type" => "table",
              "columns" => ["A"],
              "rows" => [[%{"text" => "x", "tone" => "info"}]]
            },
            %{chart | "chart" => "dots"},
            Map.put(chart, "highlight", "b"),
            Map.put(chart, "max", 4),
            Map.put(chart, "from", [0, 1]),
            Map.put(chart, "tone", "success")
          ] do
        assert {:ok, %{"version" => 5}} = validated(child)
      end

      for child <- [
            chart,
            %{"type" => "progress", "value" => 3, "tone" => "success"},
            %{"type" => "metric", "label" => "L", "value" => 1}
          ] do
        assert {:ok, %{"version" => 4}} = validated(child)
      end

      for attrs <- [
            %{"status" => "active"},
            %{"people" => ["Lin"]}
          ] do
        view = Map.merge(surface([text()]), attrs)
        assert {:ok, %{"version" => 5}} = home(%{"view" => view, "summary" => "s"})
      end

      # A ground is not the author's to colour: a view that still asks for one is an ordinary card.
      tinted = Map.merge(surface([text()]), %{"tint" => true, "tone" => "brand"})
      assert {:ok, %{"version" => 4}} = home(%{"view" => tinted, "summary" => "s"})

      badge = %{"type" => "badge", "label" => "Signed"}
      assert {:ok, %{"version" => 4}} = validated(badge)
      assert {:ok, %{"version" => 5}} = validated(Map.put(badge, "status", "done"))
    end

    test "rejects a drawing whose parts do not fit together" do
      chart = %{"type" => "chart", "chart" => "bar", "labels" => ["a", "b"], "values" => [1, 2]}

      for child <- [
            %{"type" => "gauge", "min" => 0, "max" => 5},
            %{"type" => "gauge", "value" => 3, "min" => 5, "max" => 5},
            %{"type" => "gauge", "value" => 3, "ends" => ["0"]},
            %{"type" => "gauge", "value" => 3, "style" => "dial"},
            %{"type" => "progress", "steps" => 5},
            %{"type" => "progress", "value" => 3, "steps" => 1},
            %{"type" => "progress", "segments" => [segment()]},
            %{"type" => "progress", "segments" => List.duplicate(segment(), 2), "steps" => 4},
            %{"type" => "progress", "segments" => [segment(), %{segment() | "value" => -1}]},
            Map.put(chart, "highlight", "c"),
            Map.put(chart, "from", [0]),
            Map.merge(chart, %{"chart" => "line", "max" => 4}),
            Map.merge(chart, %{"chart" => "line", "from" => [0, 0]}),
            %{
              "type" => "chart",
              "chart" => "dots",
              "labels" => ["a"],
              "series" => [%{"name" => "S", "values" => [1]}]
            },
            Map.put(list(%{"title" => "Row"}), "marker", "star"),
            list(%{"title" => "Row", "lead" => String.duplicate("x", 17)})
          ] do
        assert {:error, "view", _, _} = validated(child)
      end
    end

    test "names a tab its author left without an id" do
      tab = fn attrs -> Map.merge(%{"label" => "One", "body" => [text()]}, attrs) end

      nested = %{"type" => "tabs", "items" => [tab.(%{}), tab.(%{})]}

      tabs = %{
        "type" => "tabs",
        "items" => [tab.(%{"id" => "tab2"}), tab.(%{}), tab.(%{"body" => [nested]})]
      }

      assert {:ok, %{"view" => %{"children" => [filled]}}} = validated(tabs)
      ids = Enum.map(filled["items"], & &1["id"])
      assert hd(ids) == "tab2"
      assert Enum.all?(ids, &is_binary/1)
      assert Enum.uniq(ids) == ids

      # Outer and nested tabs nodes receive distinct tree-wide incrementing IDs
      nested_filled = filled["items"] |> Enum.at(2) |> Map.fetch!("body") |> hd()
      assert is_binary(filled["id"])
      assert is_binary(nested_filled["id"])
      assert filled["id"] != nested_filled["id"]

      # A tab with no label, or two of one id, is still the author's to answer.
      assert {:error, "view", _, _} =
               validated(%{"type" => "tabs", "items" => [%{"body" => [text()]}]})

      assert {:error, "view", _, _} =
               validated(%{
                 "type" => "tabs",
                 "items" => List.duplicate(tab.(%{"id" => "a"}), 2)
               })
    end

    test "shows in chat what expanded shows, unless the author laid chat out" do
      shown = fn children ->
        {:ok, %{"view" => view}} =
          home(%{"view" => surface(children), "summary" => "s"})

        for size <- ~w(regular large expanded chat), into: %{} do
          texts =
            for node <- view["children"],
                is_nil(node["when"]) or DynamicUIView.size_match(node["when"], size),
                do: node["text"]

          {size, texts}
        end
      end

      at = fn text, condition -> text(%{"text" => text, "when" => condition}) end

      home =
        shown.([
          at.("one number", "$size=regular"),
          at.("rows", "$size=large|expanded"),
          at.("all", "$size=expanded"),
          at.("tile", "$size!=expanded"),
          at.("three", "$size=regular|large|expanded")
        ])

      assert home["regular"] == ["one number", "tile", "three"]
      assert home["large"] == ["rows", "tile", "three"]
      assert home["expanded"] == ["rows", "all", "three"]
      assert home["chat"] == home["expanded"]

      # Per-node completion: a sibling mentioning `chat` (e.g. `$size!=chat` or `$size=chat`)
      # does not suppress completion on other nodes, and `$size!=regular|large|expanded` maps to chat-only.
      mixed =
        shown.([
          at.("all", "$size=expanded"),
          at.("home only", "$size!=chat"),
          at.("chat only", "$size!=regular|large|expanded"),
          at.("message", "$size=chat")
        ])

      assert mixed["expanded"] == ["all", "home only"]
      assert mixed["chat"] == ["all", "chat only", "message"]
      assert mixed["regular"] == ["home only"]
      assert mixed["large"] == ["home only"]
    end

    test "keeps the title of an inset as a label at its top" do
      inset = %{"type" => "inset", "title" => "Candidate A", "children" => [text()]}

      assert {:ok, %{"view" => %{"children" => [%{"children" => [label, body]} = shown]}}} =
               validated(inset)

      assert %{"type" => "text", "role" => "label", "text" => "Candidate A"} = label
      assert body == text()
      refute Map.has_key?(shown, "title")
    end

    test "raises the level only for what an older runtime would show in part" do
      for child <- [
            %{"type" => "inset", "children" => [text()]},
            list(%{"title" => "Row"}),
            text(%{"when" => "$size=large|expanded"}),
            text(%{"when" => "$size != regular"}),
            %{"type" => "button", "label" => "Open", "action" => %{"expand" => true}},
            %{
              "type" => "button",
              "label" => "Send",
              "action" => %{"request" => "Save\n{$state}"}
            },
            %{"type" => "collapse", "title" => "More", "body" => [list(%{"title" => "Row"})]}
          ] do
        assert {:ok, %{"version" => 5}} = validated(child)
      end

      assert {:ok, %{"version" => 4}} =
               validated(text(%{"lines" => 2, "emphasis" => ["Hi"], "when" => "ready"}))
    end

    test "takes a condition of at most 80 characters, on a size as on a key" do
      padded = fn condition, length ->
        text(%{"when" => String.replace(condition, "=", "=" <> String.duplicate(" ", length))})
      end

      assert {:ok, _} = validated(padded.("$size=large", 69))
      assert {:error, "view", _, _} = validated(padded.("$size=large", 70))
      assert {:error, "view", _, _} = validated(padded.("ready=large", 70))
    end

    test "rejects a condition, row, icon or action no renderer reads" do
      for child <- [
            list(%{"title" => "Row", "status" => "late"}),
            list(%{"title" => "Row", "people" => "Lin"}),
            list(%{"title" => "Row", "people" => []}),
            list(%{"title" => "Row", "people" => ["Lin", " "]}),
            list(%{"title" => "Row", "people" => List.duplicate("Lin", 13)}),
            %{"type" => "badge", "label" => "Signed", "status" => "ok"},
            text(%{"when" => "$size"}),
            text(%{"when" => "!$size"}),
            text(%{"when" => "$size=xl"}),
            text(%{"when" => "$size=regular|"}),
            text(%{"when" => "$size=regular|large|expanded|chat|chat"}),
            text(%{"when" => "$theme=dark"}),
            text(%{"lines" => 0}),
            text(%{"lines" => 7}),
            text(%{"emphasis" => "Hi"}),
            text(%{"emphasis" => [""]}),
            %{"type" => "list", "items" => []},
            %{"type" => "list", "items" => List.duplicate(%{"title" => "Row"}, 25)},
            list(%{"subtitle" => "No title"}),
            list(%{"title" => "Row", "icon" => 123}),
            list(%{"title" => "Row", "at" => "yesterday"}),
            list(%{"title" => "Row", "action" => %{"openUrl" => "http://example.com"}}),
            list(%{"title" => "Row", "action" => %{"expand" => false}}),
            %{"type" => "button", "label" => "Open", "action" => %{"expand" => "large"}}
          ] do
        assert {:error, "view", _, _} = validated(child)
      end

      assert {:error, "view", _, _} =
               home(%{
                 "view" => Map.put(surface([text()]), "density", "tight"),
                 "summary" => "s"
               })
    end

    test "normalizes harmless icon, enum casing, whitespace, and badge slips without rejecting" do
      view = %{
        "type" => "surface",
        "title" => "GitHub Stars",
        "icon" => "rocket",
        "tone" => " Brand ",
        "density" => " Compact ",
        "badge" => %{"label" => " Live "},
        "observedAt" => " 2026-12-28T02:00:00Z ",
        "children" => [
          %{
            "type" => "stack",
            "gap" => " MD ",
            "children" => [
              %{
                "type" => "list",
                "items" => [
                  %{
                    "title" => "design-dna",
                    "icon" => " GitHub ",
                    "status" => " Active ",
                    "badge" => %{"label" => "2,371"}
                  },
                  %{
                    "title" => "Weather",
                    "icon" => "partly_cloudy"
                  },
                  %{
                    "title" => "Unknown icon dropped",
                    "icon" => "sparkles"
                  }
                ]
              }
            ]
          }
        ]
      }

      assert {:ok, %{"version" => 5, "view" => normalized}} =
               home(%{"view" => view, "summary" => "GitHub stars: 2,371"})

      refute Map.has_key?(normalized, "icon")
      assert normalized["tone"] == "brand"
      assert normalized["density"] == "compact"
      assert normalized["badge"] == "Live"
      assert normalized["observedAt"] == "2026-12-28T02:00:00Z"

      [%{"gap" => "md", "children" => [%{"items" => [item1, item2, item3]}]}] =
        normalized["children"]

      assert item1["icon"] == "github"
      assert item1["status"] == "active"
      assert item1["badge"] == "2,371"
      assert item2["icon"] == "partly-cloudy"
      refute Map.has_key?(item3, "icon")
    end
  end

  describe "Intelligent UI CIR v1 code and Worker html/script freeze" do
    test "ui.create gates restricted JSX code behind feature flag and compiles to CIR v1 (version 6) when enabled" do
      code = """
      <UI title="Deployments" icon="activity" summary="3 active deploys">
        const data = useData({ count: 1 });
        const [expanded, setExpanded] = useState(false, { persist: true });
        <Surface>
          <Stack>
            <Metric label="Deploys" value={data.count} />
            <Toggle bind="expanded" label="Details" onChange={() => setExpanded(!expanded)} />
          </Stack>
        </Surface>
      </UI>
      """

      # Default (flag off) rejects code so <= Level 5 clients are never blinded
      assert {:error, "code", reason, _} =
               DynamicUI.validate(
                 %{"code" => code, "summary" => "3 active deploys"},
                 declarative_only: true
               )

      assert reason =~ "not enabled"

      # Enabled via context flag compiles cleanly to CIR v1 (version 6)
      {res_json, _events} =
        DynamicUI.create(
          %{
            "code" => code,
            "data" => %{"count" => 3},
            "summary" => "3 active deploys"
          },
          %{agent_id: "agt1_cir_create", role: "worker", intelligent_ui_enabled: true}
        )

      res = Jason.decode!(res_json)
      assert is_binary(res["ui_ref"])
      assert res["content"]["version"] == 6
      assert res["content"]["title"] == "Deployments"
      assert res["content"]["summary"] == "3 active deploys"
      assert String.starts_with?(res["content"]["path"], "/.salix/ui/")
    end

    test "ui.create freezes legacy html/script writes for Worker role as well as Router" do
      for role <- ["worker", "router"] do
        res_json =
          DynamicUI.create(
            %{
              "html" => "<p>Legacy HTML</p>",
              "script" => "comma.request('hi')",
              "summary" => "Legacy"
            },
            %{agent_id: "agt1_freeze_#{role}", role: role}
          )

        res = Jason.decode!(res_json)
        assert res["error"] == "invalid_dynamic_ui"
        assert res["reason"] =~ "frozen"
      end
    end

    test "R4 P1: unpinned chat ui.create with >2 metrics succeeds without triggering Home tile budget" do
      code = """
      <UI title="Chat Metrics" summary="3 metrics in chat">
        <Surface>
          <Metric label="A" value={1} />
          <Metric label="B" value={2} />
          <Metric label="C" value={3} />
        </Surface>
      </UI>
      """

      {res_json, _events} =
        DynamicUI.create(
          %{"code" => code, "summary" => "3 metrics in chat"},
          %{
            agent_id: "agt1_chat_3m",
            group_id: "grp_chat_3m",
            role: "worker",
            intelligent_ui_enabled: true
          }
        )

      res = Jason.decode!(res_json)
      assert is_binary(res["ui_ref"])
      assert res["content"]["version"] == 6
    end

    test "IntelligentUI enabled replaces 9.2 KB legacy manual with <=110-word generalized guide" do
      guide = DynamicUI.intelligent_ui_manual()
      words = guide |> String.split(~r/\s+/, trim: true) |> length()
      assert words <= 110

      legacy_router = DynamicUI.router_manual(true, false)
      cir_router = DynamicUI.router_manual(true, true)
      assert byte_size(cir_router) < byte_size(legacy_router) - 6_000

      legacy_worker = DynamicUI.manual(true, false)
      cir_worker = DynamicUI.manual(true, true)
      assert byte_size(cir_worker) < byte_size(legacy_worker) - 6_000
    end

    test "ui.create pin schema exposes owns_source & base_view_rev and handles conflict tuples cleanly" do
      schema = DynamicUI.schema(true, true)
      pin_props = schema["properties"]["pin"]["properties"]
      assert Map.has_key?(pin_props, "owns_source")
      assert Map.has_key?(pin_props, "base_view_rev")

      ws = "grp_dui_pin_cas_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      :ok = SalixStore.HomeSpaces.ensure_default_space(ws)

      ctx = %{
        agent_id: "agt_dui_cas",
        group_id: ws,
        tenant_id: "ten1_test",
        role: "router",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true
      }

      base_view = %{
        "type" => "surface",
        "title" => "Starter",
        "children" => [%{"type" => "text", "text" => "Initial"}]
      }

      {:ok, widget} =
        SalixStore.HomeWidgets.create(ws, %{
          "kind" => "custom_ui",
          "phase" => "pinned",
          "title" => "Starter",
          "ui_ref" => SystemsRuntime.Proc.uuid(),
          "ui_payload" => %{"version" => 5, "summary" => "Starter", "view" => base_view}
        })

      {:ok, bumped} =
        SalixStore.HomeWidgets.update(ws, widget["id"], %{
          "ui_payload" => %{"version" => 5, "summary" => "Bumped", "view" => base_view}
        })

      assert bumped["view_rev"] == 2

      next_view = %{
        "type" => "surface",
        "title" => "Fresh",
        "children" => [%{"type" => "text", "text" => "Updated"}]
      }

      # Stale base_view_rev returns structured pin conflict without crashing
      {conflict_json, _events} =
        DynamicUI.create(
          %{
            "view" => next_view,
            "summary" => "Fresh",
            "pin" => %{"widget_id" => widget["id"], "base_view_rev" => 1}
          },
          ctx
        )

      conflict = Jason.decode!(conflict_json)
      assert conflict["pinned"] == false
      assert conflict["pin_error"] == "conflict"
      assert conflict["latest"]["id"] == widget["id"]
      assert conflict["latest"]["view_rev"] == 2
      refute Map.has_key?(conflict["latest"], "ui_payload")

      # Matching base_view_rev replaces pinned widget in place
      {ok_json, _events} =
        DynamicUI.create(
          %{
            "view" => next_view,
            "summary" => "Fresh",
            "pin" => %{"widget_id" => widget["id"], "base_view_rev" => 2}
          },
          ctx
        )

      ok = Jason.decode!(ok_json)
      assert ok["pinned"] == true
      assert ok["widget_id"] == widget["id"]
      assert ok["widget"]["view_rev"] == 3
    end

    test "native refresh action validates in v5, strips in Level4, hides in Slack, and compiles in CIR v1" do
      refresh_view = %{
        "type" => "surface",
        "title" => "GitHub",
        "children" => [
          %{
            "type" => "button",
            "label" => "Update now",
            "variant" => "secondary",
            "action" => %{"refresh" => true}
          }
        ]
      }

      assert :ok = SalixStore.DynamicUIView.validate(refresh_view, %{})

      assert {:error, "view", _, _} =
               SalixStore.DynamicUIView.validate(
                 put_in(refresh_view, ["children", Access.at(0), "action"], %{"refresh" => false}),
                 %{}
               )

      assert {:error, "view", _, _} =
               SalixStore.DynamicUIView.Level4.validate(refresh_view, %{})

      jsx = """
      <UI title="GitHub" summary="GitHub starter">
        <Surface>
          <Button label="Update now" onPress={() => refresh()} />
        </Surface>
      </UI>
      """

      assert {:ok, cir} = SalixStore.IntelligentUI.Compiler.compile(jsx)
      assert [["refresh"]] in cir["handlers"]
    end

    test "pinned CIR enforces small budget, surfaces medium/large soft advisories, and unpinned complex chat cards pass unrestricted" do
      ws = "grp_dui_3size_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      :ok = SalixStore.HomeSpaces.ensure_default_space(ws)

      ctx = %{
        agent_id: "agt_dui_3size",
        group_id: ws,
        tenant_id: "ten1_test",
        role: "router",
        guest_policy: :ordinary,
        collaboration_policy: :ordinary,
        home_spaces_enabled: true,
        intelligent_ui_enabled: true
      }

      # 1. Unpinned complex chat card (multiple Grids + 8 Metrics + 14 List items + 5 Buttons) passes with no advisories
      complex_chat_code = """
      <UI title="Complex Chat" summary="Complex multi-grid chat card">
        <Surface>
          <Grid cols={4}>
            <Metric label="M1" value={1} />
            <Metric label="M2" value={2} />
            <Metric label="M3" value={3} />
            <Metric label="M4" value={4} />
          </Grid>
          <Grid cols={4}>
            <Metric label="M5" value={5} />
            <Metric label="M6" value={6} />
            <Metric label="M7" value={7} />
            <Metric label="M8" value={8} />
          </Grid>
          <List>
            <Item title="I1" /><Item title="I2" /><Item title="I3" /><Item title="I4" />
            <Item title="I5" /><Item title="I6" /><Item title="I7" /><Item title="I8" />
            <Item title="I9" /><Item title="I10" /><Item title="I11" /><Item title="I12" />
            <Item title="I13" /><Item title="I14" />
          </List>
          <Row>
            <Button label="B1" onPress={() => expand()} />
            <Button label="B2" onPress={() => expand()} />
            <Button label="B3" onPress={() => expand()} />
            <Button label="B4" onPress={() => expand()} />
            <Button label="B5" onPress={() => expand()} />
          </Row>
        </Surface>
      </UI>
      """

      {chat_json, _events} =
        DynamicUI.create(
          %{"code" => complex_chat_code, "summary" => "Complex multi-grid chat card"},
          ctx
        )

      chat_res = Jason.decode!(chat_json)
      assert is_binary(chat_res["ui_ref"])
      assert chat_res["content"]["version"] == 6
      refute Map.has_key?(chat_res, "advisories")

      # 2. Pinned card exceeding small budget is strictly rejected
      small_overflow_code = """
      <UI title="Too Dense Small" summary="3 metrics without size gating">
        <Surface>
          <Metric label="A" value={1} />
          <Metric label="B" value={2} />
          <Metric label="C" value={3} />
        </Surface>
      </UI>
      """

      rejected_json =
        DynamicUI.create(
          %{
            "code" => small_overflow_code,
            "summary" => "3 metrics without size gating",
            "pin" => %{"title" => "Too Dense Small", "size" => "small"}
          },
          ctx
        )

      rejected = Jason.decode!(rejected_json)
      assert rejected["error"] == "invalid_dynamic_ui"
      assert rejected["field"] == "layout"
      assert rejected["reason"] =~ "Small"

      # 3. Pinned 4-branch <Match> within all budgets succeeds with no advisories
      balanced_pin_code = """
      <UI title="Balanced Tile" summary="Three-size balanced widget">
        <Surface>
          <Match
            small={<Metric label="Core" value={99} />}
            medium={
              <Grid cols={2}>
                <Metric label="Core" value={99} />
                <Metric label="Delta" value="+4%" />
              </Grid>
            }
            large={
              <Stack>
                <Grid cols={2}>
                  <Metric label="Core" value={99} />
                  <Metric label="Delta" value="+4%" />
                </Grid>
                <List>
                  <Item title="Row 1" />
                  <Item title="Row 2" />
                </List>
              </Stack>
            }
            default={<Text>Full view</Text>}
          />
        </Surface>
      </UI>
      """

      {ok_pin_json, _events} =
        DynamicUI.create(
          %{
            "code" => balanced_pin_code,
            "summary" => "Three-size balanced widget",
            "pin" => %{"title" => "Balanced Tile", "size" => "medium"}
          },
          ctx
        )

      ok_pin = Jason.decode!(ok_pin_json)
      assert ok_pin["pinned"] == true
      assert is_binary(ok_pin["widget_id"])
      refute Map.has_key?(ok_pin, "advisories")

      # 4. Pinned card with small in budget but medium/large over recommended budget succeeds with advisories
      advisory_pin_code = """
      <UI title="Advisory Tile" summary="Medium and large advisory widget">
        <Surface>
          <Match
            small={<Metric label="Core" value={1} />}
            medium={
              <Stack>
                <Metric label="M1" value={1} />
                <Metric label="M2" value={2} />
                <Metric label="M3" value={3} />
                <Metric label="M4" value={4} />
                <Metric label="M5" value={5} />
              </Stack>
            }
            large={
              <Stack>
                <Metric label="L1" value={1} />
                <Metric label="L2" value={2} />
                <Metric label="L3" value={3} />
                <Metric label="L4" value={4} />
                <Metric label="L5" value={5} />
                <Metric label="L6" value={6} />
                <Metric label="L7" value={7} />
              </Stack>
            }
            default={<Text>Full view</Text>}
          />
        </Surface>
      </UI>
      """

      {adv_pin_json, _events} =
        DynamicUI.create(
          %{
            "code" => advisory_pin_code,
            "summary" => "Medium and large advisory widget",
            "pin" => %{"title" => "Advisory Tile", "size" => "large"}
          },
          ctx
        )

      adv_pin = Jason.decode!(adv_pin_json)
      assert adv_pin["pinned"] == true
      assert is_list(adv_pin["advisories"])
      assert Enum.any?(adv_pin["advisories"], &(&1 =~ "Medium"))
      assert Enum.any?(adv_pin["advisories"], &(&1 =~ "Large"))

      # 5. Pin conflict (stale base_view_rev) does NOT surface advisories even when medium/large exceed budget
      {conflict_pin_json, _events} =
        DynamicUI.create(
          %{
            "code" => advisory_pin_code,
            "summary" => "Conflict update",
            "pin" => %{
              "widget_id" => adv_pin["widget_id"],
              "base_view_rev" => 99
            }
          },
          ctx
        )

      conflict_pin = Jason.decode!(conflict_pin_json)
      assert conflict_pin["pinned"] == false
      assert conflict_pin["pin_error"] == "conflict"
      refute Map.has_key?(conflict_pin, "advisories")

      # 6. Pin validation error (invalid base_view_rev) also does NOT surface advisories
      {err_pin_json, _events} =
        DynamicUI.create(
          %{
            "code" => advisory_pin_code,
            "summary" => "Invalid rev update",
            "pin" => %{
              "widget_id" => adv_pin["widget_id"],
              "base_view_rev" => 0
            }
          },
          ctx
        )

      err_pin = Jason.decode!(err_pin_json)
      assert err_pin["pinned"] == false
      assert is_binary(err_pin["pin_error"])
      refute Map.has_key?(err_pin, "advisories")
    end
  end
end
