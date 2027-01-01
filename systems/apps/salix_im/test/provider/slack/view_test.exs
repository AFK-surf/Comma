defmodule SalixIM.Provider.Slack.ViewTest do
  use SystemsClock.Case, async: true

  alias SalixIM.Provider.Slack.MessageRenderer, as: SlackMessageRenderer
  alias SalixIM.Provider.Slack.QuestionCard, as: SlackQuestionCard
  alias SalixIM.Provider.Slack.View, as: SlackView
  alias SalixIM.QuestionCard

  @classic_block_types ~w(header section context divider rich_text table)
  @interactive_types ~w(actions input button checkboxes feedback_buttons icon_button radio_buttons workflow_button)

  test "renders surface into classic header, context, sections, divider, and footer blocks" do
    view = %{
      "type" => "surface",
      "title" => "Deploy Summary <prod>",
      "subtitle" => "Release v42",
      "badge" => "Healthy",
      "meta" => "us-west-1",
      "source" => "CI Pipeline",
      "observedAt" => "2026-12-23T10:00:00Z",
      "children" => [
        %{"type" => "text", "text" => "Key highlights", "role" => "heading"},
        %{"type" => "text", "text" => "All checks passed & rollout is live."},
        %{"type" => "text", "text" => "mix test --seed 0", "role" => "mono"},
        %{"type" => "text", "text" => "Minor latency note", "role" => "caption"},
        %{"type" => "divider"},
        %{
          "type" => "row",
          "children" => [
            %{"type" => "badge", "label" => "canary"},
            %{"type" => "badge", "label" => "green"}
          ]
        },
        %{"type" => "progress", "label" => "Rollout", "value" => 75, "max" => 100}
      ]
    }

    assert {:ok, %{text: fallback, blocks: blocks}} = SlackView.render(view)
    assert_classic_noninteractive(blocks)

    assert [
             %{
               "type" => "header",
               "text" => %{
                 "type" => "plain_text",
                 "text" => "Deploy Summary <prod>",
                 "emoji" => true
               }
             },
             %{
               "type" => "context",
               "elements" => [%{"text" => "[Healthy] · Release v42 · us-west-1"}]
             },
             %{"type" => "section", "text" => %{"text" => "*Key highlights*"}},
             %{
               "type" => "section",
               "text" => %{"text" => "All checks passed &amp; rollout is live."}
             },
             %{"type" => "section", "text" => %{"text" => "`mix test --seed 0`"}},
             %{"type" => "context", "elements" => [%{"text" => "Minor latency note"}]},
             %{"type" => "divider"},
             %{"type" => "context", "elements" => [%{"text" => "`canary`  `green`"}]},
             %{"type" => "section", "text" => %{"text" => progress_text}},
             %{
               "type" => "context",
               "elements" => [%{"text" => "CI Pipeline · 2026-12-23T10:00:00Z"}]
             }
           ] = blocks

    assert progress_text =~ "*Rollout*"
    assert progress_text =~ "75%"
    assert fallback =~ "Deploy Summary &lt;prod&gt;"
    assert fallback =~ "CI Pipeline · 2026-12-23T10:00:00Z"
  end

  test "degrades oversized titles, collapse, grid/row, and charts to classic blocks only" do
    # 1. Oversized title (>150 chars) degrades to bold section; long body chunks at <= 3000 chars
    long_title = String.duplicate("T", 180)
    long_body = String.duplicate("a", 3_500)

    assert {:ok, %{blocks: [title_block | body_blocks]}} =
             SlackView.render(%{
               "type" => "surface",
               "title" => long_title,
               "children" => [%{"type" => "text", "text" => long_body}]
             })

    assert title_block["type"] == "section"
    assert title_block["text"]["text"] == "*#{long_title}*"
    assert length(body_blocks) == 2
    Enum.each(body_blocks, &assert(cp_len(&1["text"]["text"]) <= 3_000))

    # 2. Surface with grid of metrics, 2 charts, and nested collapse renders strictly classic blocks
    rich_surface = %{
      "type" => "surface",
      "title" => "Service Overview",
      "subtitle" => "Last 24h",
      "children" => [
        %{
          "type" => "grid",
          "cols" => 2,
          "children" => [
            %{
              "type" => "metric",
              "label" => "RPS",
              "value" => 420,
              "delta" => %{"value" => "+5%", "direction" => "up"}
            },
            %{"type" => "metric", "label" => "Errors", "value" => 0.1, "unit" => "%"}
          ]
        },
        %{
          "type" => "chart",
          "chart" => "line",
          "title" => "Latency",
          "unit" => "ms",
          "labels" => ["10:00", "11:00"],
          "values" => [90, 82]
        },
        %{
          "type" => "chart",
          "chart" => "bar",
          "title" => "Requests",
          "labels" => ["Mon", "Tue"],
          "series" => [
            %{"name" => "OK", "values" => [90, 95]},
            %{"name" => "Err", "values" => [2, 1]}
          ]
        },
        %{
          "type" => "collapse",
          "title" => "Diagnostics",
          "subtitle" => "2 notes",
          "body" => [
            %{
              "type" => "collapse",
              "title" => "Inner",
              "body" => [%{"type" => "text", "text" => "Healthy"}]
            }
          ]
        }
      ]
    }

    assert {:ok, %{blocks: blocks}} = SlackView.render(rich_surface)
    assert_classic_noninteractive(blocks)

    assert Enum.map(blocks, & &1["type"]) == [
             "header",
             "context",
             "section",
             "section",
             "table",
             "section",
             "section",
             "section",
             "section",
             "section"
           ]

    # Metrics coalesce into section.fields
    metrics_section = Enum.at(blocks, 2)
    assert length(metrics_section["fields"]) == 2
    assert hd(metrics_section["fields"])["text"] =~ "↑ +5%"

    # First chart renders as classic native table; second chart degrades to section mrkdwn table
    assert Enum.count(blocks, &(&1["type"] == "table")) == 1
    assert Enum.at(blocks, 3)["text"]["text"] == "*Latency*"
    assert Enum.at(blocks, 5)["text"]["text"] == "*Requests*"
    assert Enum.at(blocks, 6)["text"]["text"] =~ "*Category | OK | Err*"

    # Collapse flattens to bold section headings + body
    assert Enum.at(blocks, 7)["text"]["text"] == "*Diagnostics — 2 notes*"
    assert Enum.at(blocks, 8)["text"]["text"] == "*Inner*"
    assert Enum.at(blocks, 9)["text"]["text"] == "Healthy"

    # 3. 16 metrics inside grid chunk at Slack's 10-field limit
    sixteen_metrics = %{
      "type" => "grid",
      "cols" => 3,
      "children" => for(i <- 1..16, do: %{"type" => "metric", "label" => "M#{i}", "value" => i})
    }

    assert {:ok, %{blocks: metric_blocks}} = SlackView.render(sixteen_metrics)
    assert_classic_noninteractive(metric_blocks)
    assert Enum.map(metric_blocks, &length(&1["fields"])) == [10, 6]
  end

  test "draws a Home widget as a chat message shows it, its rows as lines and nothing to expand" do
    view = %{
      "type" => "surface",
      "title" => "Invar",
      "children" => [
        %{"type" => "metric", "label" => "Tile only", "value" => 1, "when" => "$size=regular"},
        %{"type" => "text", "text" => "Everywhere else", "when" => "$size!=regular"},
        %{
          "type" => "inset",
          "children" => [
            %{
              "type" => "list",
              "items" => [
                %{
                  "title" => "icons-v0.1.4",
                  "subtitle" => "Release",
                  "badge" => "New",
                  "action" => %{"openUrl" => "https://example.com/releases"}
                },
                %{"title" => "Plain <row>", "meta" => "2 left"},
                %{"title" => "Large tile row", "when" => "$size=large"}
              ]
            }
          ]
        },
        %{"type" => "button", "label" => "Open", "action" => %{"expand" => true}}
      ]
    }

    assert {:ok, %{text: fallback, blocks: blocks}} = SlackView.render(view)
    assert_classic_noninteractive(blocks)
    shown = Jason.encode!(blocks)

    assert shown =~ "Everywhere else"
    assert shown =~ "https://example.com/releases|icons-v0.1.4"
    assert shown =~ "Release"
    assert shown =~ "Plain &lt;row&gt;"
    assert shown =~ "2 left"
    for hidden <- ["Tile only", "Large tile row", "Open"], do: refute(shown =~ hidden)
    assert fallback =~ "icons-v0.1.4"

    proposal =
      put_in(view, ["children"], [
        %{"type" => "list", "items" => [%{"title" => "Row", "action" => %{"request" => "Go"}}]}
      ])

    assert {:error, _} = SlackView.render(proposal)
  end

  test "says in words what a widget draws: a scale, shares, a day and steps" do
    view = %{
      "type" => "surface",
      "title" => "Today",
      "children" => [
        %{"type" => "gauge", "value" => 11, "min" => 4, "max" => 12, "valueText" => "11°"},
        %{"type" => "metric", "value" => 7500, "unit" => "$"},
        %{
          "type" => "progress",
          "label" => "Release",
          "segments" => [
            %{"label" => "Done", "value" => 5, "tone" => "success"},
            %{"label" => "Doing", "value" => 2, "valueText" => "two"}
          ],
          "max" => 8
        },
        %{
          "type" => "list",
          "marker" => "bar",
          "items" => [%{"lead" => "10:00", "title" => "Stand-up", "subtitle" => "Room 2"}]
        },
        %{
          "type" => "list",
          "marker" => "number",
          "items" => [
            %{"title" => "Whisk"},
            %{"title" => "Never shown", "when" => "$size=large"},
            %{"title" => "Fry"}
          ]
        },
        %{"type" => "tabs", "items" => [%{"label" => "Notes", "body" => []}]}
      ]
    }

    assert {:ok, %{text: fallback, blocks: blocks}} = SlackView.render(view)
    assert_classic_noninteractive(blocks)
    shown = Jason.encode!(blocks)

    for said <- ["11°", "$7,500", "Release", "Done 5", "Doing two", "10:00", "Room 2", "Notes"] do
      assert shown =~ said
      assert fallback =~ said
    end

    # 7 of the scale's 8 degrees, and the steps counted over the ones that show.
    assert shown =~ String.duplicate("█", 9) <> "░"
    assert fallback =~ "1. Whisk"
    assert fallback =~ "2. Fry"
    refute fallback =~ "Never shown"
  end

  test "sets a figure as the clients do: thousands apart, one sign, none on words" do
    for {value, unit, said} <- [
          {1_234_567, "", "1,234,567"},
          {2026, "", "2026"},
          {2026, "年", "2026 年"},
          {7500, "步", "7,500 步"},
          {-1200.5, "$", "-$1,200.5"},
          {"1,200", "$", "$1,200"},
          {"$1,200", "$", "$1,200"},
          {"~12k", "US$", "~US$12k"},
          {"N/A", "$", "N/A"},
          {"—", "¥", "—"},
          {"82%", "%", "82%"},
          {82, "%", "82%"},
          {"—", "%", "—"}
        ] do
      assert {:ok, %{text: ^said}} =
               SlackView.render(%{"type" => "metric", "value" => value, "unit" => unit})
    end

    assert {:ok, %{text: "Used 12,000  ·  Free 400"}} =
             SlackView.render(%{
               "type" => "progress",
               "segments" => [
                 %{"label" => "Used", "value" => 12_000},
                 %{"label" => "Free", "value" => 400}
               ]
             })
  end

  test "sets a chart's and a slider's figures the same way" do
    chart = %{
      "type" => "chart",
      "chart" => "bar",
      "title" => "Sales",
      "unit" => "¥",
      "labels" => ["Mon", "Tue"],
      "values" => [12_000, 900]
    }

    assert {:ok, %{text: fallback, blocks: blocks}} = SlackView.render(chart)

    for said <- ["¥12,000", "¥900"], text <- [Jason.encode!(blocks), fallback] do
      assert text =~ said
    end

    slider = %{
      "type" => "slider",
      "bind" => "b",
      "label" => "Budget",
      "min" => 0,
      "max" => 500,
      "unit" => "$"
    }

    assert {:ok, %{text: "Budget ($0–500)"}} = SlackView.render(slider)
    assert {:ok, %{text: "Budget: $1,500"}} = SlackView.render(slider, %{"b" => 1500})
  end

  test "marks where a thing stands and names its people" do
    view = %{
      "type" => "surface",
      "title" => "Release",
      "status" => "active",
      "people" => ["Lin", "Mei"],
      "children" => [
        %{"type" => "badge", "label" => "Signed", "status" => "done"},
        %{
          "type" => "list",
          "items" => [
            %{"title" => "Store shots", "status" => "waiting", "people" => ["Sam"]},
            %{"title" => "Icons", "status" => "failed"},
            %{"title" => "Notes", "status" => "todo"}
          ]
        }
      ]
    }

    assert {:ok, %{text: fallback, blocks: blocks}} = SlackView.render(view)
    assert_classic_noninteractive(blocks)
    shown = Jason.encode!(blocks)

    for said <- ["🔄 · Lin, Mei", "✅ Signed", "Sam"],
        text <- [shown, fallback],
        do: assert(text =~ said)

    for said <- ["⏳ Store shots", "❌ Icons", "⚪ Notes"], do: assert(fallback =~ said)
  end

  test "chunks kv fields at 10, limits native table to 1 per message, and renders diff rich_text" do
    view = %{
      "type" => "stack",
      "children" => [
        %{
          "type" => "kv",
          "items" =>
            for(i <- 1..13, do: %{"label" => "K#{i}", "value" => "v#{i}", "mono" => i == 2})
        },
        %{
          "type" => "table",
          "columns" => ["Service", "Latency", "Status"],
          "align" => ["left", "right", "center"],
          "rows" => [
            ["api", %{"text" => "42ms", "mono" => true}, %{"text" => "ok", "badge" => "v2"}],
            ["worker", nil, true]
          ]
        },
        %{
          "type" => "table",
          "columns" => ["Region", "Nodes"],
          "rows" => [["us-west", 4]]
        },
        %{
          "type" => "diff",
          "title" => "Release date",
          "segments" => [
            %{"kind" => "same", "text" => "Ship "},
            %{"kind" => "del", "text" => "Friday"},
            %{"kind" => "add", "text" => "Monday"}
          ]
        }
      ]
    }

    assert {:ok, %{blocks: blocks, text: fallback}} = SlackView.render(view)
    assert_classic_noninteractive(blocks)

    field_sections = Enum.filter(blocks, &Map.has_key?(&1, "fields"))
    assert Enum.map(field_sections, &length(&1["fields"])) == [10, 3]
    assert Enum.at(hd(field_sections)["fields"], 1)["text"] =~ "`v2`"

    native_tables = Enum.filter(blocks, &(&1["type"] == "table"))
    assert length(native_tables) == 1
    [table] = native_tables
    assert Enum.map(table["column_settings"], & &1["align"]) == ["left", "right", "center"]

    assert get_in(table, [
             "rows",
             Access.at(1),
             Access.at(1),
             "elements",
             Access.at(0),
             "elements"
           ]) ==
             [%{"type" => "text", "text" => "42ms", "style" => %{"code" => true}}]

    assert get_in(table, [
             "rows",
             Access.at(2),
             Access.at(1),
             "elements",
             Access.at(0),
             "elements"
           ]) ==
             [%{"type" => "text", "text" => "—"}]

    assert Enum.any?(
             blocks,
             &(&1["type"] == "section" and (&1["text"]["text"] || "") =~ "*Region | Nodes*")
           )

    rich = Enum.find(blocks, &(&1["type"] == "rich_text"))

    assert get_in(rich, ["elements", Access.at(0), "elements"]) == [
             %{"type" => "text", "text" => "Ship "},
             %{"type" => "text", "text" => "Friday", "style" => %{"strike" => true}},
             %{"type" => "text", "text" => "Monday", "style" => %{"bold" => true}}
           ]

    assert fallback =~ "[-Friday-]"
    assert fallback =~ "[+Monday+]"
  end

  test "renders links and openUrl buttons as non-interactive links (zero action_id) and rejects unsafe URLs" do
    view = %{
      "type" => "stack",
      "children" => [
        %{
          "type" => "link",
          "label" => "Runbook",
          "href" => "https://docs.example.test/runbook",
          "detail" => "On-call steps"
        },
        %{
          "type" => "row",
          "children" => [
            %{
              "type" => "button",
              "label" => "Open Dashboard",
              "variant" => "primary",
              "action" => %{"openUrl" => "https://status.example.test/dashboard"}
            },
            %{
              "type" => "button",
              "label" => "Logs",
              "action" => %{"openUrl" => "https://status.example.test/logs"}
            }
          ]
        }
      ]
    }

    assert {:ok, %{blocks: [link_block, buttons_block]}} = SlackView.render(view)

    assert link_block["text"]["text"] ==
             "<https://docs.example.test/runbook|Runbook> — On-call steps"

    assert buttons_block["text"]["text"] ==
             "*<https://status.example.test/dashboard|Open Dashboard>*  ·  <https://status.example.test/logs|Logs>"

    assert_classic_noninteractive([link_block, buttons_block])

    for bad_url <- [
          "http://example.test/insecure",
          "javascript:alert(1)",
          "data:text/html,<h1>x</h1>",
          "ftp://example.test/file",
          "https://user:secret@example.test/private"
        ] do
      assert {:error, r1} =
               SlackView.render(%{"type" => "link", "label" => "Bad", "href" => bad_url})

      assert r1 =~ "invalid view" or r1 =~ "HTTPS"

      assert {:error, r2} =
               SlackView.render(%{
                 "type" => "button",
                 "label" => "Bad",
                 "action" => %{"openUrl" => bad_url}
               })

      assert r2 =~ "invalid view" or r2 =~ "HTTPS"
    end
  end

  test "explicitly rejects button.action.request anywhere in the tree regardless of position or when visibility" do
    direct = %{
      "type" => "button",
      "label" => "Approve",
      "action" => %{"request" => "Approve deploy"}
    }

    hidden_request = Map.put(direct, "when", "show")
    normal_text = %{"type" => "text", "text" => "Summary"}

    stack_after_text = %{"type" => "stack", "children" => [normal_text, hidden_request]}
    stack_before_text = %{"type" => "stack", "children" => [hidden_request, normal_text]}

    nested_second_tab = %{
      "type" => "tabs",
      "id" => "t1",
      "items" => [
        %{"id" => "a", "label" => "Tab 1", "body" => [normal_text]},
        %{
          "id" => "b",
          "label" => "Tab 2",
          "body" => [
            %{"type" => "collapse", "title" => "Hidden", "when" => "show", "body" => [direct]}
          ]
        }
      ]
    }

    for view <- [direct, stack_after_text, stack_before_text, nested_second_tab],
        state <- [%{"show" => false}, nil] do
      assert {:error, reason} = SlackView.render(view, state)
      assert reason =~ "button.action.request"
      assert reason =~ "question"
    end
  end

  test "evaluates when against empty map when state is nil, trims blank strings, and never leaks hidden titles" do
    hidden_surface = %{
      "type" => "surface",
      "title" => "Secret Title",
      "when" => "show",
      "children" => [%{"type" => "text", "text" => "Secret body"}]
    }

    for state <- [%{"show" => false}, nil, %{"show" => "   "}] do
      assert {:ok, %{text: "Structured view", blocks: [ctx]}} =
               SlackView.render(hidden_surface, state)

      assert ctx == %{
               "type" => "context",
               "elements" => [
                 %{"type" => "mrkdwn", "text" => "Structured view", "verbatim" => true}
               ]
             }

      refute Jason.encode!(ctx) =~ "Secret"
    end

    nil_state_truthy = %{
      "type" => "stack",
      "children" => [
        %{"type" => "text", "text" => "Negated visible", "when" => "!show"},
        %{"type" => "text", "text" => "Not prod visible", "when" => "env!=prod"},
        %{"type" => "text", "text" => "Hidden eq", "when" => "env=prod"}
      ]
    }

    assert {:ok, %{blocks: blocks, text: fallback}} = SlackView.render(nil_state_truthy, nil)
    assert Enum.map(blocks, & &1["text"]["text"]) == ["Negated visible", "Not prod visible"]
    assert fallback == "Negated visible\nNot prod visible"
  end

  test "normalizes empty table headers before 10k budget check and enforces UTF-8 codepoint limits without splitting graphemes" do
    # Empty header normalizes to "—" (1 cp) + 20 * 500 = 10,001 > 10,000 => degrades to section
    edge_table = %{
      "type" => "table",
      "columns" => [""],
      "rows" => for(_ <- 1..20, do: [String.duplicate("x", 500)])
    }

    assert {:ok, %{blocks: table_blocks}} = SlackView.render(edge_table)
    refute Enum.any?(table_blocks, &(&1["type"] == "table"))
    assert Enum.all?(table_blocks, &(&1["type"] == "section"))

    # 150 graphemes of "e\u0301" = 300 codepoints (> 150 cp header limit)
    combining_title = String.duplicate("e\u0301", 150)

    assert {:ok, %{blocks: [title_block | _]}} =
             SlackView.render(%{
               "type" => "surface",
               "title" => combining_title,
               "children" => [%{"type" => "text", "text" => "Body"}]
             })

    assert title_block["type"] == "section"

    # Oversized single grapheme advances safely with ellipsis without splitting the grapheme
    oversized_grapheme = "e" <> String.duplicate("\u0301", 2_005)

    assert {:ok, %{blocks: [ctx_block]}} =
             SlackView.render(%{
               "type" => "text",
               "text" => oversized_grapheme,
               "role" => "caption"
             })

    assert get_in(ctx_block, ["elements", Access.at(0), "text"]) == "…"
  end

  test "keeps links atomic, packs long openUrl buttons across sections, and escapes auto-generated fallback without double-escaping" do
    long_url = "https://example.test/" <> String.duplicate("a", 2_964)

    assert {:ok, %{blocks: [link_b, detail_b]}} =
             SlackView.render(%{
               "type" => "link",
               "label" => "A|B",
               "href" => long_url,
               "detail" => "Extra context"
             })

    assert link_b["text"]["text"] == "<#{long_url}|A|B>"
    assert cp_len(link_b["text"]["text"]) <= 3_000
    assert detail_b["text"]["text"] == "Extra context"

    too_long_url = "https://example.test/" <> String.duplicate("b", 2_978)

    assert {:error, err} =
             SlackView.render(%{"type" => "link", "label" => "X", "href" => too_long_url})

    assert err =~ "3000-character section limit"

    url_2995 = "https://example.test/" <> String.duplicate("d", 2_974)
    assert cp_len(url_2995) == 2_995

    assert {:error, zwj_err} =
             SlackView.render(%{"type" => "link", "label" => "👩‍💻", "href" => url_2995})

    assert zwj_err =~ "3000-character section limit"

    url_2996 = "https://example.test/" <> String.duplicate("e", 2_975)
    assert cp_len(url_2996) == 2_996

    assert {:error, comb_err} =
             SlackView.render(%{"type" => "link", "label" => "e\u0301", "href" => url_2996})

    assert comb_err =~ "3000-character section limit"

    med_url = "https://example.test/" <> String.duplicate("c", 1_600)

    assert {:ok, %{blocks: [btn_sec1, btn_sec2]}} =
             SlackView.render(%{
               "type" => "row",
               "children" => [
                 %{"type" => "button", "label" => "One", "action" => %{"openUrl" => med_url}},
                 %{"type" => "button", "label" => "Two", "action" => %{"openUrl" => med_url}}
               ]
             })

    assert btn_sec1["text"]["text"] == "<#{med_url}|One>"
    assert btn_sec2["text"]["text"] == "<#{med_url}|Two>"

    assert {:ok, %{text: fb, blocks: [sec]}} =
             SlackView.render(%{"type" => "text", "text" => "Ping <@U123> and <!here>"})

    assert fb == "Ping &lt;@U123&gt; and &lt;!here&gt;"
    assert sec["text"]["text"] == "Ping &lt;@U123&gt; and &lt;!here&gt;"

    assert {:ok, %{text: svg_fb, blocks: [svg_ctx]}} =
             SlackView.render(%{
               "type" => "svg",
               "viewBox" => "0 0 10 10",
               "ariaLabel" => "Alert <!here> & <@U123>",
               "shapes" => [%{"type" => "rect", "x" => 0, "y" => 0, "width" => 1, "height" => 1}]
             })

    assert svg_fb == "Alert &lt;!here&gt; &amp; &lt;@U123&gt;"
    assert get_in(svg_ctx, ["elements", Access.at(0), "text"]) == svg_fb
    refute svg_fb =~ "&amp;lt;"
  end

  test "formats numbers byte-identically to viewTree.ts, evaluates numeric when conditions, and supports {{ }} and { key } trimming" do
    num_view = %{
      "type" => "stack",
      "children" => [
        %{"type" => "metric", "label" => "Small", "value" => 0.00001},
        %{"type" => "metric", "label" => "Micro", "value" => 1.0e-6},
        %{"type" => "metric", "label" => "Tiny", "value" => 1.0e-7},
        %{"type" => "metric", "label" => "Huge", "value" => 1.0e260},
        %{"type" => "metric", "label" => "HugeFrac", "value" => 1.5e260},
        %{"type" => "metric", "label" => "NegZero", "value" => -0.0},
        %{"type" => "metric", "label" => "Sum", "value" => 0.1 + 0.2},
        %{"type" => "metric", "label" => "E20", "value" => 1.0e20},
        %{"type" => "metric", "label" => "E21", "value" => 1.0e21}
      ]
    }

    assert {:ok, %{text: num_fb}} = SlackView.render(num_view)
    assert num_fb =~ "Small: 0.00001"
    assert num_fb =~ "Micro: 0.000001"
    assert num_fb =~ "Tiny: 1e-7"
    assert num_fb =~ "Huge: 1e+260"
    assert num_fb =~ "HugeFrac: 1.5e+260"
    assert num_fb =~ "NegZero: 0"
    assert num_fb =~ "Sum: 0.3"
    assert num_fb =~ "E20: 100,000,000,000,000,000,000"
    assert num_fb =~ "E21: 1e+21"

    state = %{"rate" => 0.00001, "tiny" => 1.0e-7, "huge" => 1.0e260, "sum" => 0.1 + 0.2}

    for hidden_when <- ["rate!=0.00001", "tiny!=1e-7", "huge!=1e+260"] do
      hidden_surface = %{
        "type" => "surface",
        "title" => "Hidden",
        "when" => hidden_when,
        "children" => [%{"type" => "text", "text" => "Body"}]
      }

      assert {:ok, %{text: "Structured view", blocks: blocks}} =
               SlackView.render(hidden_surface, state)

      refute Jason.encode!(blocks) =~ "Hidden"
    end

    for ts <- [1_700_000_000_001, 1_700_000_000_001.0] do
      assert {:ok, %{text: "1700000000000"}} =
               SlackView.render(%{"type" => "text", "text" => "{ts}"}, %{"ts" => ts})

      assert {:ok, %{text: "MatchedTs"}} =
               SlackView.render(
                 %{"type" => "text", "text" => "MatchedTs", "when" => "ts=1700000000000"},
                 %{"ts" => ts}
               )
    end

    for {val, expected} <- [
          {5.0e-324, "5e-324"},
          {1.2e-322, "1.2e-322"},
          {1.25e-321, "1.25e-321"},
          {1.23e-320, "1.23e-320"},
          {1.5e-319, "1.5e-319"},
          {1.234567e-316, "1.234567e-316"}
        ] do
      assert {:ok, %{text: ^expected}} =
               SlackView.render(%{"type" => "text", "text" => "{rate}"}, %{"rate" => val})
    end

    huge_int = Integer.pow(10, 400)

    assert {:ok, %{text: boundary_fb}} =
             SlackView.render(
               %{
                 "type" => "stack",
                 "children" => [
                   %{"type" => "text", "text" => "half-int:{a}"},
                   %{"type" => "text", "text" => "half-float:{b}"},
                   %{"type" => "text", "text" => "overflow:{c}"},
                   %{"type" => "text", "text" => "should-hide", "when" => "c"},
                   %{"type" => "text", "text" => "falsy-ok", "when" => "!c"}
                 ]
               },
               %{"a" => 1_000_000_000_005, "b" => 1.234567890125, "c" => huge_int}
             )

    assert boundary_fb =~ "half-int:1000000000010"
    assert boundary_fb =~ "half-float:1.23456789012"
    assert boundary_fb =~ "overflow:0"
    refute boundary_fb =~ "should-hide"
    assert boundary_fb =~ "falsy-ok"

    tpl_view = %{
      "type" => "text",
      "text" => "Literal {{foo}}, live {foo}, spaced { foo }, expr {foo+1}"
    }

    assert {:ok, %{text: "Literal {foo}, live bar, spaced bar, expr {foo+1}"}} =
             SlackView.render(tpl_view, %{"foo" => "bar"})

    assert {:ok, %{text: "Literal {foo}, live {foo}, spaced { foo }, expr {foo+1}"}} =
             SlackView.render(tpl_view, nil)
  end

  test "chunks multi-newline and CRLF long text safely and caps fallback at 4000 codepoints" do
    boundary_nl = String.duplicate("a", 2_999) <> "\n\n\n" <> String.duplicate("b", 200)
    mid_nl = String.duplicate("a", 2_000) <> "\n\n\n" <> String.duplicate("b", 1_500)
    crlf_text = String.duplicate("x", 1_900) <> "\r\n" <> String.duplicate("y", 1_800)

    assert {:ok, %{blocks: [b1, b2]}} =
             SlackView.render(%{"type" => "text", "text" => boundary_nl})

    assert b1["text"]["text"] == String.duplicate("a", 2_999)
    assert b2["text"]["text"] == String.duplicate("b", 200)

    assert {:ok, %{blocks: [n1, n2]}} = SlackView.render(%{"type" => "text", "text" => mid_nl})
    assert n1["text"]["text"] == String.duplicate("a", 2_000) <> "\n\n"
    assert n2["text"]["text"] == String.duplicate("b", 1_500)

    assert {:ok, %{blocks: [c1, c2]}} = SlackView.render(%{"type" => "text", "text" => crlf_text})
    assert cp_len(c1["text"]["text"]) <= 3_000
    assert cp_len(c2["text"]["text"]) <= 3_000
    assert c1["text"]["text"] <> c2["text"]["text"] == crlf_text

    long_stack = %{
      "type" => "stack",
      "children" =>
        for(i <- 1..10, do: %{"type" => "text", "text" => "L#{i}-" <> String.duplicate("z", 900)})
    }

    assert {:ok, %{text: fb}} = SlackView.render(long_stack)
    assert cp_len(fb) == 4_000
  end

  test "flattens tabs, renders range_bar, and keeps unsupported controls in fallback only" do
    view = %{
      "type" => "stack",
      "children" => [
        %{
          "type" => "tabs",
          "id" => "tabs",
          "items" => [
            %{
              "id" => "a",
              "label" => "Overview",
              "badge" => "2",
              "body" => [%{"type" => "text", "text" => "Tab A"}]
            },
            %{
              "id" => "b",
              "label" => "Details",
              "body" => [%{"type" => "text", "text" => "Tab B"}]
            }
          ]
        },
        %{
          "type" => "range_bar",
          "label" => "Coverage",
          "min" => 0,
          "max" => 24,
          "ranges" => [%{"label" => "Tokyo", "start" => 9, "end" => 18}]
        },
        %{"type" => "toggle", "bind" => "alerts", "label" => "Alerts"},
        %{
          "type" => "slider",
          "bind" => "limit",
          "label" => "Rate limit",
          "min" => 10,
          "max" => 100,
          "unit" => "rps"
        },
        %{
          "type" => "stepper",
          "bind" => "replicas",
          "label" => "Replicas",
          "min" => 1,
          "max" => 10
        },
        %{
          "type" => "segmented",
          "bind" => "mode",
          "label" => "Mode",
          "options" => [
            %{"value" => "fast", "label" => "Fast"},
            %{"value" => "safe", "label" => "Safe"}
          ]
        },
        %{
          "type" => "svg",
          "viewBox" => "0 0 100 50",
          "ariaLabel" => "Topology",
          "shapes" => [%{"type" => "circle", "cx" => 50, "cy" => 25, "r" => 10}]
        }
      ]
    }

    state = %{"alerts" => true, "limit" => 60, "replicas" => 3, "mode" => "safe"}
    assert {:ok, %{blocks: blocks, text: fallback}} = SlackView.render(view, state)
    assert_classic_noninteractive(blocks)

    encoded = Jason.encode!(blocks)
    assert encoded =~ "Overview [2]"
    assert encoded =~ "Tab B"
    assert encoded =~ "Tokyo: 9–18"

    assert fallback =~ "Alerts: true"
    assert fallback =~ "Rate limit: 60 rps"
    assert fallback =~ "Replicas: 3"
    assert fallback =~ "Mode: safe"
    assert fallback =~ "Topology"

    svg_only = %{
      "type" => "svg",
      "viewBox" => "0 0 100 50",
      "ariaLabel" => "Network graph",
      "shapes" => [%{"type" => "rect", "x" => 0, "y" => 0, "width" => 10, "height" => 10}]
    }

    assert {:ok, %{blocks: [%{"type" => "context"} = ctx], text: "Network graph"}} =
             SlackView.render(svg_only)

    assert get_in(ctx, ["elements", Access.at(0), "text"]) == "Network graph"
  end

  test "caps rendered blocks at 50 and leaves room for question cards when combined" do
    many_texts = for i <- 1..65, do: %{"type" => "text", "text" => "Line #{i}"}

    assert {:ok, %{blocks: blocks}} =
             SlackView.render(%{"type" => "stack", "children" => many_texts})

    assert length(blocks) == 50
    assert :ok = SlackMessageRenderer.validate_block_limit(blocks)
    assert get_in(List.last(blocks), ["elements", Access.at(0), "text"]) =~ "omitted"

    {:ok, question} =
      QuestionCard.normalize(%{
        "type" => "options",
        "assignee" => "U123",
        "options" => [
          %{"label" => "Proceed", "recommended" => true},
          %{"label" => "Hold", "detail" => "Wait for review"}
        ]
      })

    q_blocks = SlackQuestionCard.blocks(question)
    assert [%{"block_id" => "bft_question_details"}, _, _] = q_blocks
    combined = SlackView.cap_blocks(blocks, 50 - length(q_blocks)) ++ q_blocks
    assert length(combined) == 50
    assert :ok = SlackMessageRenderer.validate_block_limit(combined)
    assert Enum.take(combined, -length(q_blocks)) == q_blocks

    assert Enum.count(combined, fn block ->
             text = get_in(block, ["elements", Access.at(0), "text"])
             is_binary(text) and text =~ "omitted"
           end) == 1
  end

  test "returns structured errors for malformed views without swallowing failures" do
    for invalid <- [
          "not-a-map",
          %{},
          %{"type" => "unknown_widget"},
          %{"type" => "text", "text" => ""},
          %{"type" => "kv", "items" => []},
          %{"type" => "table", "columns" => ["A"], "rows" => [["a", "b"]]}
        ] do
      assert {:error, reason} = SlackView.render(invalid)
      assert is_binary(reason) and reason =~ "invalid view"
    end
  end

  test "renders the minimal ops status surface/kv/divider/text skeleton cleanly" do
    view = %{
      "type" => "surface",
      "title" => "Ops Status",
      "children" => [
        %{"type" => "kv", "items" => [%{"label" => "Service", "value" => "Degraded"}]},
        %{"type" => "divider"},
        %{"type" => "text", "text" => "Next step"}
      ]
    }

    assert {:ok, %{text: fallback, blocks: blocks}} = SlackView.render(view)
    assert fallback =~ "Ops Status"
    assert fallback =~ "Degraded"
    assert fallback =~ "Next step"
    assert Enum.any?(blocks, &(&1["type"] == "header"))
    assert Enum.any?(blocks, &(&1["type"] == "divider"))
    assert_classic_noninteractive(blocks)
  end

  defp cp_len(s) when is_binary(s), do: for(<<_::utf8 <- s>>, reduce: 0, do: (n -> n + 1))

  defp assert_classic_noninteractive(blocks) when is_list(blocks) do
    Enum.each(blocks, fn block ->
      assert block["type"] in @classic_block_types
      refute_interactive(block)
    end)
  end

  defp refute_interactive(value) when is_list(value), do: Enum.each(value, &refute_interactive/1)

  defp refute_interactive(%{} = value) do
    refute value["type"] in @interactive_types
    refute Map.has_key?(value, "action_id")
    Enum.each(value, fn {_k, v} -> refute_interactive(v) end)
  end

  defp refute_interactive(_), do: :ok

  test "omits Home-only refresh action buttons from Slack blocks and fallback text" do
    view = %{
      "type" => "surface",
      "title" => "GitHub",
      "children" => [
        %{"type" => "text", "text" => "GitHub activity ready"},
        %{
          "type" => "button",
          "label" => "Update now",
          "variant" => "secondary",
          "action" => %{"refresh" => true}
        }
      ]
    }

    {:ok, %{text: text, blocks: blocks}} = SalixIM.Provider.Slack.View.render(view, %{}, [])
    assert text =~ "GitHub activity ready"
    refute text =~ "Update now"
    refute Jason.encode!(blocks) =~ "Update now"
  end
end
