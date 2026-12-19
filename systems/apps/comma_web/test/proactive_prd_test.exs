defmodule CommaWeb.ProactivePrdTest do
  use ExUnit.Case, async: true

  alias CommaWeb.ProactivePrd

  defp base_read(extra \\ %{}) do
    Map.merge(
      %{
        "root_key" => "rk1:00000000000000000000000000000001",
        "anchor_key" => "slack:acme/C12345678/1700000000.000100",
        "anchor_type" => "slack",
        "title" => "Checkout architecture",
        "url" => "https://acme.slack.com/archives/C12345678/p1700000000000100",
        "owner_ids" => ["U_OWNER"],
        "messages" => [
          %{
            "id" => "1700000000.000100",
            "author_id" => "U_OWNER",
            "text" => "Should we use Stripe Checkout or Elements?"
          },
          %{
            "id" => "1700000001.000200",
            "author_id" => "U_PEER",
            "text" => "Stripe Checkout ships faster; Elements gives custom UI."
          }
        ],
        "edges" => []
      },
      extra
    )
  end

  test "defaults to prd format when intent_hint is absent or prototype" do
    assert ProactivePrd.deliverable_format(base_read()) == "prd"
    assert ProactivePrd.deliverable_format(base_read(%{"intent_hint" => "prototype"})) == "prd"

    {:ok, input} = ProactivePrd.input(base_read(), "en")
    refute Map.has_key?(input, "deliverableFormat")

    assert {:ok, %{title: "Checkout PRD", markdown: md}} =
             ProactivePrd.generate(
               base_read(),
               fn _in, opts ->
                 assert opts[:tools] == []
                 assert opts[:max_tokens] == ProactivePrd.max_tokens()

                 {:ok,
                  %{
                    "title" => "Checkout PRD",
                    "abstain" => false,
                    "verbatim_facts" => [
                      %{
                        "text" => "Owner asked about Stripe.",
                        "cites" => ["root#1700000000.000100"]
                      }
                    ],
                    "agreed_scope" => [
                      %{"text" => "Use Stripe Checkout.", "cites" => ["root#1700000001.000200"]}
                    ],
                    "deferred" => [],
                    "open_questions" => []
                  }}
               end,
               "en"
             )

    assert md =~ "## Verbatim facts"
    assert md =~ "## Agreed scope"
  end

  test "comparison format renders GFM table with escaped pipes and enforces citations" do
    read = base_read(%{"intent_hint" => "comparison"})
    assert ProactivePrd.deliverable_format(read) == "comparison"
    {:ok, input} = ProactivePrd.input(read, "en")
    assert input["deliverableFormat"] == "comparison"

    assert {:ok, %{title: "Stripe Options", markdown: md}} =
             ProactivePrd.generate(
               read,
               fn _in, _opts ->
                 {:ok,
                  %{
                    "title" => "Stripe Options",
                    "abstain" => false,
                    "table" => %{
                      "headers" => ["Option", "Speed | Effort"],
                      "rows" => [
                        ["Checkout", "Fast\nLow | Hosted"],
                        ["Elements", "a\\|b | Custom UI"]
                      ]
                    },
                    "takeaways" => [
                      %{
                        "text" => "Checkout ships faster.",
                        "cites" => ["root#1700000001.000200"]
                      }
                    ],
                    "open_questions" => [
                      %{
                        "text" => "Need custom branding?",
                        "cites" => ["root#1700000000.000100"]
                      }
                    ]
                  }}
               end,
               "en"
             )

    assert md =~ "| Option | Speed \\| Effort |"
    assert md =~ "| --- | --- |"
    assert md =~ "| Checkout | Fast Low \\| Hosted |"
    assert md =~ "| Elements | a\\\\\\|b \\| Custom UI |"
    assert md =~ "## Key takeaways"
    assert md =~ "## Open questions"

    # Mismatched column count is rejected as :invalid_draft
    assert {:error, :invalid_draft} =
             ProactivePrd.validate(
               %{
                 "title" => "Bad Table",
                 "abstain" => false,
                 "table" => %{"headers" => ["A", "B"], "rows" => [["only one"]]},
                 "takeaways" => [%{"text" => "ok", "cites" => ["root#1700000000.000100"]}],
                 "open_questions" => []
               },
               read
             )

    # Fabricated citation is rejected
    assert {:error, :invalid_citation} =
             ProactivePrd.validate(
               %{
                 "title" => "Bad Cite",
                 "abstain" => false,
                 "table" => %{"headers" => ["A", "B"], "rows" => [["1", "2"]]},
                 "takeaways" => [%{"text" => "ok", "cites" => ["root#fake"]}],
                 "open_questions" => []
               },
               read
             )
  end

  test "summary format renders Summary, Decisions, Action items and enforces citations" do
    read = base_read(%{"intent_hint" => "summary"})

    assert {:ok, %{title: "Checkout Summary", markdown: md}} =
             ProactivePrd.generate(
               read,
               fn _in, _opts ->
                 {:ok,
                  %{
                    "title" => "Checkout Summary",
                    "abstain" => false,
                    "summary" => [
                      %{
                        "text" => "Compared Checkout vs Elements.",
                        "cites" => ["root#1700000000.000100"]
                      }
                    ],
                    "decisions" => [
                      %{"text" => "Start with Checkout.", "cites" => ["root#1700000001.000200"]}
                    ],
                    "action_items" => [
                      %{
                        "text" => "Wire Stripe Checkout webhook.",
                        "cites" => ["root#1700000001.000200"]
                      }
                    ]
                  }}
               end,
               "en"
             )

    assert md =~ "## Summary"
    assert md =~ "## Decisions"
    assert md =~ "## Action items"

    assert {:error, :invalid_citation} =
             ProactivePrd.validate(
               %{
                 "title" => "Bad",
                 "abstain" => false,
                 "summary" => [%{"text" => "ok", "cites" => ["root#1700000000.000100"]}],
                 "decisions" => [],
                 "action_items" => [%{"text" => "invented", "cites" => ["root#nope"]}]
               },
               read
             )
  end

  test "reply_draft format renders quoted reply, optional subject, and supporting points" do
    read = base_read(%{"intent_hint" => "reply_draft"})

    assert {:ok, %{title: "Reply on Checkout", markdown: md}} =
             ProactivePrd.generate(
               read,
               fn _in, _opts ->
                 {:ok,
                  %{
                    "title" => "Reply on Checkout",
                    "abstain" => false,
                    "subject" => "Re: Checkout architecture",
                    "reply_body" =>
                      "Let's ship Stripe Checkout first.\n\nWe can revisit Elements in Q2.",
                    "supporting_points" => [
                      %{"text" => "Checkout ships faster.", "cites" => ["root#1700000001.000200"]}
                    ]
                  }}
               end,
               "en"
             )

    assert md =~ "## Suggested reply"
    assert md =~ "**Subject:** Re: Checkout architecture"
    assert md =~ "> Let's ship Stripe Checkout first."
    assert md =~ "> We can revisit Elements in Q2."
    assert md =~ "## Supporting points"

    assert {:error, :invalid_draft} =
             ProactivePrd.validate(
               %{
                 "title" => "Empty",
                 "abstain" => false,
                 "reply_body" => "   ",
                 "supporting_points" => [
                   %{"text" => "ok", "cites" => ["root#1700000000.000100"]}
                 ]
               },
               read
             )
  end
end
