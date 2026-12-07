defmodule Comma.RecommendationMemberSelectionTest do
  use ExUnit.Case, async: true

  alias Comma.RecommendationMemberSelection

  defp md(text), do: %{"kind" => "markdown", "text" => text}

  defp link(id),
    do: %{
      "kind" => "inline-link",
      "link" => %{
        "href" => "https://linear.app/team/issue/#{id}",
        "label" => id,
        "promptId" => id,
        "sourceId" => "linear"
      }
    }

  defp prompts(objectives),
    do: Map.new(objectives, fn {id, objective} -> {id, %{"objective" => objective}} end)

  defp hiding(ids), do: &(&1["promptId"] in ids)

  test "a member summary loses only the clauses of the hidden items" do
    summary = [
      md("Your briefing\n\nHere is what I suggest you focus on: Review PR 1 "),
      link("p1"),
      md("; Reply to Ada "),
      link("p2"),
      md("; Ship v2\\.4 "),
      link("p3"),
      md(".")
    ]

    prompts = prompts(%{"p1" => "Review PR 1.", "p2" => "Reply to Ada", "p3" => "Ship v2.4"})

    assert {:ok,
            [
              md("Your briefing\n\nHere is what I suggest you focus on: Review PR 1 "),
              link("p1"),
              md("; Ship v2\\.4 "),
              link("p3"),
              md(".")
            ]} ==
             RecommendationMemberSelection.without_summary_items(summary, prompts, hiding(["p2"]))

    assert {:ok, ^summary} =
             RecommendationMemberSelection.without_summary_items(summary, prompts, hiding([]))
  end

  test "a Chinese member summary keeps its own separators" do
    summary = [
      md("你的事项简报\n\n建议你先关注这几件事：回复 Ada "),
      link("p1"),
      md("；合并 PR "),
      link("p2"),
      md("。")
    ]

    prompts = prompts(%{"p1" => "回复 Ada", "p2" => "合并 PR。"})

    assert {:ok, [md("你的事项简报\n\n建议你先关注这几件事：合并 PR "), link("p2"), md("。")]} ==
             RecommendationMemberSelection.without_summary_items(summary, prompts, hiding(["p1"]))
  end

  test "model prose, or a summary with no cited item left, is not rebuilt" do
    prose = [md("Your briefing\n\nAda is waiting on "), link("p1"), md(" before the release.")]
    prompts = prompts(%{"p1" => "Reply to Ada"})

    assert :error =
             RecommendationMemberSelection.without_summary_items(prose, prompts, hiding([]))

    member = [
      md("Your briefing\n\nHere is what I suggest you focus on: Reply to Ada "),
      link("p1"),
      md(".")
    ]

    assert :error =
             RecommendationMemberSelection.without_summary_items(member, prompts, hiding(["p1"]))

    assert :error = RecommendationMemberSelection.without_summary_items(member, %{}, hiding([]))
  end

  test "Linear and Notion candidates older than 30 days are excluded in raw and pooled contexts" do
    now = ~U[2026-12-07 02:00:00Z]
    fresh = "2026-12-01T12:00:00Z"
    stale = "2025-12-29T12:00:00Z"

    raw_context = %{
      prepared_at: now,
      sources: %{
        "linear" => %{
          "sourceId" => "lin-1",
          "toolkit" => "linear",
          "data" => %{
            "issues" => %{
              "nodes" => [
                %{
                  "id" => "recent-lin",
                  "title" => "Active Linear issue",
                  "url" => "https://linear.app/team/issue/ENG-1",
                  "updatedAt" => fresh
                },
                %{
                  "id" => "stale-lin",
                  "title" => "2025 Linear backlog issue",
                  "url" => "https://linear.app/team/issue/ENG-2",
                  "updatedAt" => stale
                },
                %{
                  "id" => "missing-ts-lin",
                  "title" => "Linear issue without timestamp",
                  "url" => "https://linear.app/team/issue/ENG-3"
                }
              ]
            }
          }
        },
        "notion" => %{
          "sourceId" => "not-1",
          "toolkit" => "notion",
          "data" => %{
            "values" => [
              %{
                "id" => "recent-not",
                "title" => "Active Notion task",
                "url" => "https://www.notion.so/active",
                "modifiedTime" => fresh
              },
              %{
                "id" => "stale-not",
                "title" => "Old Notion task",
                "url" => "https://www.notion.so/stale",
                "modifiedTime" => stale
              }
            ]
          }
        }
      },
      references: %{
        "l1" => %{"sourceId" => "lin-1", "href" => "https://linear.app/team/issue/ENG-1"},
        "l2" => %{"sourceId" => "lin-1", "href" => "https://linear.app/team/issue/ENG-2"},
        "l3" => %{"sourceId" => "lin-1", "href" => "https://linear.app/team/issue/ENG-3"},
        "n1" => %{"sourceId" => "not-1", "href" => "https://www.notion.so/active"},
        "n2" => %{"sourceId" => "not-1", "href" => "https://www.notion.so/stale"}
      }
    }

    assert Enum.map(RecommendationMemberSelection.candidates(raw_context), & &1["id"]) == [
             "l1",
             "n1"
           ]

    pooled_context = %{
      prepared_at: now,
      sources: %{
        "s1" => %{"sourceId" => "lin-1", "toolkit" => "linear"},
        "s2" => %{"sourceId" => "not-1", "toolkit" => "notion"}
      },
      member_candidates: [
        %{
          "id" => "s1r1",
          "source" => "s1",
          "title" => "Active Linear issue",
          "facts" => %{"updatedAt" => fresh}
        },
        %{
          "id" => "s1r2",
          "source" => "s1",
          "title" => "2025 Linear backlog issue",
          "facts" => %{"updatedAt" => stale}
        },
        %{
          "id" => "s2r1",
          "source" => "s2",
          "title" => "Active Notion task",
          "facts" => %{"modifiedTime" => fresh}
        },
        %{
          "id" => "s2r2",
          "source" => "s2",
          "title" => "Old Notion task",
          "facts" => %{"modifiedTime" => stale}
        }
      ]
    }

    assert Enum.map(RecommendationMemberSelection.candidates(pooled_context), & &1["id"]) == [
             "s1r1",
             "s2r1"
           ]
  end

  test "open-work window tolerates minor provider clock skew and prepare_pool filters stale items up front" do
    now = SystemsClock.utc_now()

    ahead_2s =
      now |> DateTime.add(2, :second) |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    ahead_10m =
      now |> DateTime.add(600, :second) |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    stale =
      now
      |> DateTime.add(-31 * 86_400, :second)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    pool =
      Comma.RecommendationDraft.prepare_pool([
        %{
          source: %{"sourceId" => "lin-1", "toolkit" => "linear", "appName" => "Linear"},
          items: [
            %{
              "title" => "Slightly ahead Linear issue",
              "url" => "https://linear.app/team/issue/ENG-10",
              "facts" => %{"updatedAt" => ahead_2s}
            },
            %{
              "title" => "Far future Linear issue",
              "url" => "https://linear.app/team/issue/ENG-11",
              "facts" => %{"updatedAt" => ahead_10m}
            },
            %{
              "title" => "Stale Linear issue",
              "url" => "https://linear.app/team/issue/ENG-12",
              "facts" => %{"updatedAt" => stale}
            }
          ]
        },
        %{
          source: %{"sourceId" => "not-1", "toolkit" => "notion", "appName" => "Notion"},
          items: [
            %{
              "title" => "Slightly ahead Notion task",
              "url" => "https://www.notion.so/task-10",
              "facts" => %{"modifiedTime" => ahead_2s}
            },
            %{
              "title" => "Stale Notion task",
              "url" => "https://www.notion.so/task-11",
              "facts" => %{"modifiedTime" => stale}
            }
          ]
        }
      ])

    assert Enum.map(pool.member_candidates, & &1["title"]) == [
             "Slightly ahead Linear issue",
             "Slightly ahead Notion task"
           ]

    assert Enum.sort(Map.keys(pool.references)) ==
             Enum.sort(Enum.map(pool.member_candidates, & &1["id"]))
  end

  test "open-work window handles exact 30-day boundary and non-UTC ISO-8601 offsets" do
    now = ~U[2026-12-07 02:00:00Z]
    exact_30d = "2026-11-07T02:00:00Z"
    just_over_30d = "2026-11-07T01:59:59Z"
    offset_within = "2026-11-07T10:00:00+08:00"

    pooled = %{
      prepared_at: now,
      sources: %{"s1" => %{"sourceId" => "lin-1", "toolkit" => "linear"}},
      member_candidates: [
        %{"id" => "exact", "source" => "s1", "facts" => %{"updatedAt" => exact_30d}},
        %{"id" => "over", "source" => "s1", "facts" => %{"updatedAt" => just_over_30d}},
        %{"id" => "offset", "source" => "s1", "facts" => %{"updatedAt" => offset_within}}
      ]
    }

    assert Enum.map(RecommendationMemberSelection.candidates(pooled), & &1["id"]) == [
             "exact",
             "offset"
           ]
  end
end
