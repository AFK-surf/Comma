defmodule SalixIM.Provider.Slack.QuestionCardTest do
  use ExUnit.Case, async: true

  alias SalixIM.Provider.Slack.QuestionCard, as: SlackQuestionCard
  alias SalixIM.QuestionCard

  test "renders 1-3 short single-select options without details as one-click buttons" do
    {:ok, question} =
      QuestionCard.normalize(%{
        "type" => "options",
        "locale" => "zh-CN",
        "assignee" => "U9",
        "options" => [
          %{"label" => "Approve", "recommended" => true},
          %{"label" => "Reject"},
          %{"label" => "Defer"}
        ]
      })

    [_waiting, actions] = SlackQuestionCard.blocks(question)
    elements = actions["elements"]

    assert length(elements) == 3
    assert Enum.all?(elements, &(&1["type"] == "button"))

    action_ids = Enum.map(elements, & &1["action_id"])
    assert length(Enum.uniq(action_ids)) == 3
    assert action_ids == ["bft_question_pick_0", "bft_question_pick_1", "bft_question_pick_2"]

    # Normalized order keeps the recommended option last and styles only it primary.
    assert Enum.map(elements, & &1["text"]["text"]) == ["Reject", "Defer", "Approve"]
    assert Enum.map(elements, & &1["style"]) == [nil, nil, "primary"]

    for {button, expected} <- Enum.zip(elements, ["Reject", "Defer", "Approve"]) do
      payload = %{"actions" => [button]}
      assert SlackQuestionCard.action?(payload)
      assert SlackQuestionCard.answer(payload) == {:ok, expected, "zh-CN"}
    end
  end

  test "accepts boundary 24-char label for one-click buttons and falls back to radio buttons at 25 chars" do
    exact_24 = String.duplicate("a", 24)
    over_24 = String.duplicate("b", 25)

    {:ok, short_question} =
      QuestionCard.normalize(%{
        "type" => "options",
        "options" => [%{"label" => exact_24, "detail" => "Now"}]
      })

    [%{"text" => details}, short_actions] = SlackQuestionCard.blocks(short_question)

    assert details == "- **#{exact_24}**: Now"

    assert [%{"type" => "button", "action_id" => "bft_question_pick_0"}] =
             short_actions["elements"]

    {:ok, long_question} =
      QuestionCard.normalize(%{
        "type" => "options",
        "options" => [%{"label" => over_24, "detail" => "Now"}, %{"label" => "Short"}]
      })

    [long_actions] = SlackQuestionCard.blocks(long_question)

    assert [
             %{"type" => "radio_buttons"},
             %{"type" => "button", "action_id" => "bft_question_send"}
           ] =
             long_actions["elements"]
  end

  test "one-click details follow button order and disappear after the answer" do
    label = "Ship <A>\n& B"

    for {locale, separator} <- [{"en", ": "}, {"zh-CN", "："}] do
      {:ok, question} =
        QuestionCard.normalize(%{
          "type" => "options",
          "locale" => locale,
          "assignee" => "U9",
          "options" => [
            %{"label" => label, "detail" => "  Now\r\n& <later>  ", "recommended" => true},
            %{"label" => "Wait", "detail" => "Keep testing"},
            %{"label" => "Cancel", "detail" => "  "}
          ]
        })

      assert [
               %{"type" => "markdown", "block_id" => "bft_question_details", "text" => details},
               %{"block_id" => "bft_question_waiting"},
               %{"block_id" => "bft_question_actions", "elements" => buttons}
             ] = blocks = SlackQuestionCard.blocks(question)

      assert details ==
               "- **Wait**#{separator}Keep testing\n" <>
                 "- **Ship &lt;A&gt; &amp; B**#{separator}Now &amp; &lt;later&gt;"

      assert Enum.map(buttons, & &1["style"]) == [nil, nil, "primary"]

      for {expected, index} <- Enum.with_index(["Wait", "Cancel", label]) do
        button = Enum.at(buttons, index)
        assert button["type"] == "button"
        assert button["action_id"] == "bft_question_pick_#{index}"
        assert button["text"]["text"] == expected
        assert SlackQuestionCard.answer(%{"actions" => [button]}) == {:ok, expected, locale}
      end

      body = %{"type" => "markdown", "text" => "Release?"}

      assert [^body, %{"type" => "context", "elements" => [%{"text" => answer}]}] =
               SlackQuestionCard.answered_blocks([body | blocks], "U9", "Wait", locale)

      assert answer =~ "✓ <@U9>"
      assert answer =~ "Wait"
    end
  end

  test "keeps radio buttons and confirm button for 4+ options or multiple selection" do
    {:ok, four_options} =
      QuestionCard.normalize(%{
        "type" => "options",
        "options" => [
          %{"label" => "One"},
          %{"label" => "Two"},
          %{"label" => "Three"},
          %{"label" => "Four"}
        ]
      })

    [four_actions] = SlackQuestionCard.blocks(four_options)

    assert [
             %{"type" => "radio_buttons"},
             %{"type" => "button", "action_id" => "bft_question_send"}
           ] =
             four_actions["elements"]

    multi_question = %{
      "type" => "options",
      "multiple" => true,
      "locale" => "en",
      "options" => [
        %{"label" => "A", "detail" => "", "recommended" => false},
        %{"label" => "B", "detail" => "", "recommended" => false}
      ]
    }

    [multi_actions] = SlackQuestionCard.blocks(multi_question)

    assert [
             %{"type" => "radio_buttons"},
             %{"type" => "button", "action_id" => "bft_question_send"}
           ] =
             multi_actions["elements"]
  end

  test "keeps text question card unchanged" do
    {:ok, text_question} =
      QuestionCard.normalize(%{
        "type" => "text",
        "locale" => "en",
        "placeholder" => "Enter reason"
      })

    blocks = SlackQuestionCard.blocks(text_question)

    assert [
             %{"type" => "input", "block_id" => "bft_question_text"},
             %{
               "type" => "actions",
               "block_id" => "bft_question_actions",
               "elements" => [%{"type" => "button", "action_id" => "bft_question_send"}]
             }
           ] = blocks
  end

  test "enforces 75-codepoint budget for ZWJ emojis while allowing 24 CJK or single-codepoint emojis" do
    zwj_family = "👨‍👩‍👧‍👦"
    # 11 graphemes, 77 Unicode codepoints (> 75 Slack button plain_text codepoint limit).
    zwj_over_budget = String.duplicate(zwj_family, 11)
    assert String.length(zwj_over_budget) == 11
    assert length(String.to_charlist(zwj_over_budget)) == 77

    {:ok, zwj_question} =
      QuestionCard.normalize(%{
        "type" => "options",
        "options" => [%{"label" => zwj_over_budget, "detail" => "Now"}, %{"label" => "Short"}]
      })

    zwj_blocks = SlackQuestionCard.blocks(zwj_question)
    zwj_actions = Enum.find(zwj_blocks, &(&1["block_id"] == "bft_question_actions"))

    assert [
             %{"type" => "radio_buttons", "options" => [zwj_option, _short_option]},
             %{"type" => "button", "action_id" => "bft_question_send", "value" => send_value} =
               send_btn
           ] =
             zwj_actions["elements"]

    rendered_label = zwj_option["text"]["text"]
    assert length(String.to_charlist(rendered_label)) <= 75
    assert String.ends_with?(rendered_label, "…")
    assert Jason.decode!(send_value)["l"] == [zwj_over_budget, "Short"]

    # Choosing the truncated radio option still decodes back to the full original label.
    submit_payload = %{
      "actions" => [send_btn],
      "state" => %{
        "values" => %{
          "bft_question_actions" => %{
            "bft_question_pick" => %{"selected_option" => zwj_option}
          }
        }
      }
    }

    assert SlackQuestionCard.answer(submit_payload) == {:ok, zwj_over_budget, "en"}

    cjk_24 = String.duplicate("测", 24)
    emoji_24 = String.duplicate("🚀", 24)

    {:ok, ok_unicode} =
      QuestionCard.normalize(%{
        "type" => "options",
        "options" => [%{"label" => cjk_24}, %{"label" => emoji_24}]
      })

    [ok_actions] = SlackQuestionCard.blocks(ok_unicode)

    assert [
             %{"type" => "button", "action_id" => "bft_question_pick_0"},
             %{"type" => "button", "action_id" => "bft_question_pick_1"}
           ] =
             ok_actions["elements"]
  end

  test "QuestionCard.normalize preserves multiple: true and rejects non-boolean multiple" do
    {:ok, normalized} =
      QuestionCard.normalize(%{
        "type" => "options",
        "multiple" => true,
        "options" => [%{"label" => "Yes"}, %{"label" => "No"}]
      })

    assert normalized["multiple"] == true

    [actions] = SlackQuestionCard.blocks(normalized)

    assert [
             %{"type" => "radio_buttons"},
             %{"type" => "button", "action_id" => "bft_question_send"}
           ] =
             actions["elements"]

    assert {:error, "question.multiple must be a boolean"} =
             QuestionCard.normalize(%{
               "type" => "options",
               "multiple" => "yes",
               "options" => [%{"label" => "Yes"}]
             })
  end

  test "preserves full 6x300B radio labels across the exact 2,000 and 2,001 codepoint JSON boundary" do
    first_five =
      for i <- 1..5 do
        String.duplicate("\"", 28) <> String.duplicate("x", 271) <> Integer.to_string(i)
      end

    # 27 quotes + 270 'x' + 2-byte combining acute + '6' = 300 bytes -> exact 2,000 JSON codepoints.
    sixth_2000 =
      String.duplicate("\"", 27) <> String.duplicate("x", 270) <> "\u0301" <> "6"

    labels_2000 = first_five ++ [sixth_2000]
    assert Enum.all?(labels_2000, &(byte_size(&1) == 300))

    assert length(String.to_charlist(Jason.encode!(%{"l" => labels_2000, "k" => "en"}))) == 2_000

    {:ok, q_2000} =
      QuestionCard.normalize(%{
        "type" => "options",
        "locale" => "en",
        "options" => Enum.map(labels_2000, &%{"label" => &1})
      })

    actions_2000 =
      q_2000
      |> SlackQuestionCard.blocks()
      |> Enum.find(&(&1["block_id"] == "bft_question_actions"))

    [%{"type" => "radio_buttons", "options" => options_2000}, send_2000] =
      actions_2000["elements"]

    assert String.starts_with?(send_2000["value"], "{")
    assert length(String.to_charlist(send_2000["value"])) == 2_000
    assert Jason.decode!(send_2000["value"])["l"] == labels_2000

    for {option, expected} <- Enum.zip(options_2000, labels_2000) do
      payload = %{
        "actions" => [send_2000],
        "state" => %{
          "values" => %{
            "bft_question_actions" => %{"bft_question_pick" => %{"selected_option" => option}}
          }
        }
      }

      assert SlackQuestionCard.answer(payload) == {:ok, expected, "en"}
    end

    # 28 quotes + 269 'x' + 2-byte combining acute + '6' = 300 bytes -> exact 2,001 JSON codepoints.
    sixth_2001 =
      String.duplicate("\"", 28) <> String.duplicate("x", 269) <> "\u0301" <> "6"

    labels_2001 = first_five ++ [sixth_2001]
    assert Enum.all?(labels_2001, &(byte_size(&1) == 300))

    assert length(String.to_charlist(Jason.encode!(%{"l" => labels_2001, "k" => "en"}))) == 2_001

    {:ok, q_2001} =
      QuestionCard.normalize(%{
        "type" => "options",
        "locale" => "en",
        "options" => Enum.map(labels_2001, &%{"label" => &1})
      })

    actions_2001 =
      q_2001
      |> SlackQuestionCard.blocks()
      |> Enum.find(&(&1["block_id"] == "bft_question_actions"))

    [%{"type" => "radio_buttons", "options" => options_2001}, send_2001] =
      actions_2001["elements"]

    assert String.starts_with?(send_2001["value"], "v1:en:")
    assert length(String.to_charlist(send_2001["value"])) <= 2_000

    # All 6 options share the exact same 74-char truncated prefix, yet each decodes to its distinct 300B label.
    rendered_texts = Enum.map(options_2001, & &1["text"]["text"])
    assert length(Enum.uniq(rendered_texts)) == 1
    assert Enum.all?(rendered_texts, &(length(String.to_charlist(&1)) <= 75))

    decoded_2001 =
      for option <- options_2001 do
        payload = %{
          "actions" => [send_2001],
          "state" => %{
            "values" => %{
              "bft_question_actions" => %{"bft_question_pick" => %{"selected_option" => option}}
            }
          }
        }

        assert {:ok, label, "en"} = SlackQuestionCard.answer(payload)
        label
      end

    assert decoded_2001 == labels_2001
  end

  test "v1 radio payload round-trips colons, backslashes, newlines, and quotes and degrades safely when malformed" do
    special_prefix = String.duplicate("\":\\\n", 40)

    labels =
      for i <- 1..6 do
        special_prefix <> String.duplicate("a", 300 - byte_size(special_prefix) - 1) <> "#{i}"
      end

    assert Enum.all?(labels, &(byte_size(&1) == 300))

    {:ok, question} =
      QuestionCard.normalize(%{
        "type" => "options",
        "locale" => "zh-CN",
        "options" => Enum.map(labels, &%{"label" => &1})
      })

    actions =
      question
      |> SlackQuestionCard.blocks()
      |> Enum.find(&(&1["block_id"] == "bft_question_actions"))

    [%{"type" => "radio_buttons", "options" => options}, send_btn] = actions["elements"]

    assert String.starts_with?(send_btn["value"], "v1:zh-CN:")
    assert length(String.to_charlist(send_btn["value"])) <= 2_000

    for {option, expected} <- Enum.zip(options, labels) do
      payload = %{
        "actions" => [send_btn],
        "state" => %{
          "values" => %{
            "bft_question_actions" => %{"bft_question_pick" => %{"selected_option" => option}}
          }
        }
      }

      assert SlackQuestionCard.answer(payload) == {:ok, expected, "zh-CN"}
    end

    # Malformed v1 payloads never crash and fall back to the selected option's plain text.
    malformed_values = [
      "v1:",
      "v1:en:",
      "v1:fr:3:abc",
      "v1:en:-1:a",
      "v1:en:+1:a",
      "v1:en:5:ab",
      "v1:en:1:" <> <<255>>,
      "v1:en:1:aEXTRA"
    ]

    for bad_value <- malformed_values do
      payload = %{
        "actions" => [%{"action_id" => "bft_question_send", "value" => bad_value}],
        "state" => %{
          "values" => %{
            "bft_question_actions" => %{
              "bft_question_pick" => %{
                "selected_option" => %{"value" => "0", "text" => %{"text" => "Fallback text"}}
              }
            }
          }
        }
      }

      assert SlackQuestionCard.answer(payload) == {:ok, "Fallback text", nil}
    end
  end
end
