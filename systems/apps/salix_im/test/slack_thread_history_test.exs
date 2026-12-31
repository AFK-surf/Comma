defmodule SalixIM.SlackThreadHistoryTest do
  use SystemsClock.Case, async: true

  alias SalixIM.Provider.Slack.{MessageReferences, ThreadHistory}

  test "native Task result survives ordinary and forwarded history in visible order" do
    alias SalixIM.MessageRenderer.Surface
    alias SalixIM.Provider.Slack.MessageRenderer

    output =
      "Approved PR #67. No blockers. No blockers.\n\n" <>
        "[Review](https://github.com/example/project/pull/67#pullrequestreview-123)\n\n" <>
        "~~Merged~~ Nothing merged or deployed."

    assert {:ok, rendered} =
             MessageRenderer.render_surface(
               %Surface{
                 kind: :task_card,
                 id: "review-67",
                 title: "Review PR #67",
                 status: :complete,
                 output: output,
                 fallback: "Review PR #67"
               },
               []
             )

    direct =
      rendered
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.put("ts", "6.1")

    [summary] = ThreadHistory.result(%{"messages" => [direct]})["messages"]
    assert [card] = summary["task_cards"]
    assert card["title"] == "Review PR #67"
    assert card["status"] == "complete"
    assert card["output_complete"] == true
    assert card["output"] =~ "No blockers. No blockers."

    assert card["output"] =~
             "Review (https://github.com/example/project/pull/67#pullrequestreview-123)"

    assert card["output"] =~ "~~Merged~~ Nothing merged or deployed."
    refute Map.has_key?(summary, "blocks")

    forwarded = %{
      "ts" => "7.1",
      "text" => "Why no answer?",
      "attachments" => [
        Map.merge(direct, %{
          "is_msg_unfurl" => true,
          "channel_id" => "C_SOURCE",
          "text" => "Task Review PR #67: ready for review"
        })
      ]
    }

    [summary] = ThreadHistory.result(%{"messages" => [forwarded]})["messages"]
    assert [%{"task_cards" => [^card]}] = summary["source_references"]
    assert MessageReferences.content_suffix(forwarded) =~ "Nothing merged or deployed."
  end

  test "message unfurl attachments reject thread coordinates from untrusted or mismatched permalinks" do
    invalid_urls = [
      "https://evil.example/archives/C_SOURCE/p1788145186109259?thread_ts=1788141674.087469&cid=C_SOURCE",
      "https://comma.slack.com/archives/C_OTHER/p1788145186109259?thread_ts=1788141674.087469&cid=C_SOURCE",
      "https://comma.slack.com/archives/C_SOURCE/p1788145186109260?thread_ts=1788141674.087469&cid=C_SOURCE",
      "https://comma.slack.com/archives/C_SOURCE/p1788145186109259?thread_ts=1788141674.087469&cid=C_OTHER"
    ]

    for from_url <- invalid_urls do
      assert MessageReferences.from_message(%{
               "attachments" => [
                 %{
                   "is_msg_unfurl" => true,
                   "channel_id" => "C_SOURCE",
                   "ts" => "1788145186.109259",
                   "from_url" => from_url
                 }
               ]
             }) == [
               %{
                 "type" => "message_unfurl",
                 "channel_id" => "C_SOURCE",
                 "message_ts" => "1788145186.109259"
               }
             ]
    end
  end

  test "previous_messages keeps historical file metadata without private URLs" do
    [message] =
      ThreadHistory.previous_messages(
        [
          %{
            "ts" => "7.1",
            "text" => "image",
            "user" => "U1",
            "files" => [
              %{
                "id" => "F1",
                "name" => "image.png",
                "mimetype" => "image/png",
                "size" => 42,
                "url_private" => "https://private.example/F1"
              }
            ]
          }
        ],
        "7.2",
        10
      )

    assert message["files"] == [
             %{"id" => "F1", "name" => "image.png", "mimetype" => "image/png", "size" => 42}
           ]

    refute inspect(message) =~ "private.example"
  end

  test "full_summary surfaces pure Block Kit alert text without exposing raw blocks" do
    message = %{
      "ts" => "8.1",
      "text" => "",
      "bot_id" => "B_ALERT",
      "blocks" => [
        %{
          "type" => "header",
          "text" => %{"type" => "plain_text", "text" => "Deploy Backlog Alert"}
        },
        %{
          "type" => "section",
          "text" => %{"type" => "mrkdwn", "text" => "comma-deploy-http-v8 backlog: 32"}
        }
      ]
    }

    summary = ThreadHistory.summary(message)
    assert summary["text"] =~ "Deploy Backlog Alert"
    assert summary["text"] =~ "comma-deploy-http-v8 backlog: 32"
    refute Map.has_key?(summary, "blocks")
  end

  test "full_summary does not duplicate mirrored rich_text and appends extra block text to fallback" do
    mirrored = %{
      "ts" => "8.2",
      "user" => "U1",
      "text" => "hello from client",
      "blocks" => [
        %{
          "type" => "rich_text",
          "elements" => [
            %{
              "type" => "rich_text_section",
              "elements" => [%{"type" => "text", "text" => "hello from client"}]
            }
          ]
        }
      ]
    }

    assert ThreadHistory.summary(mirrored)["text"] == "hello from client"

    with_fallback = %{
      "ts" => "8.3",
      "bot_id" => "B_ALERT",
      "text" => "Alert triggered",
      "blocks" => [
        %{
          "type" => "section",
          "text" => %{"type" => "mrkdwn", "text" => "comma-deploy-http-v8 backlog: 32"}
        }
      ]
    }

    assert ThreadHistory.summary(with_fallback)["text"] ==
             "Alert triggered\ncomma-deploy-http-v8 backlog: 32"
  end

  test "full_summary excludes task_card, table, message_mention, msg unfurl, and signed files.slack.com URLs" do
    message = %{
      "ts" => "8.4",
      "text" => "",
      "blocks" => [
        %{
          "type" => "task_card",
          "task_id" => "t1",
          "title" => "TaskCardTitle",
          "status" => "complete",
          "output" => %{"type" => "rich_text", "elements" => []}
        },
        %{
          "type" => "table",
          "rows" => [
            [
              %{"type" => "raw_text", "text" => "TableCellHeader"},
              %{"type" => "raw_text", "text" => "TableCellVal"}
            ]
          ]
        },
        %{
          "type" => "rich_text",
          "elements" => [
            %{
              "type" => "rich_text_section",
              "elements" => [
                %{"type" => "text", "text" => "visible body "},
                %{
                  "type" => "message_mention",
                  "url" => "https://comma.slack.com/archives/C_SRC/p1700000000000100"
                },
                %{
                  "type" => "link",
                  "url" => "https://files.slack.com/files-pri/T1-F1/secret.png?t=signed_tok",
                  "text" => "secret.png"
                }
              ]
            }
          ]
        }
      ],
      "attachments" => [
        %{
          "is_msg_unfurl" => true,
          "channel_id" => "C_SRC",
          "ts" => "1700000000.000100",
          "text" => "UnfurledDuplicateBody"
        },
        %{
          "text" => "RegularAttachmentNote",
          "image_url" => "https://files.slack.com/files-pri/T1-F2/thumb.png?t=signed_thumb"
        }
      ]
    }

    summary = ThreadHistory.summary(message)
    assert summary["text"] =~ "visible body"
    assert summary["text"] =~ "secret.png"
    assert summary["text"] =~ "RegularAttachmentNote"
    refute summary["text"] =~ "TaskCardTitle"
    refute summary["text"] =~ "TableCellHeader"
    refute summary["text"] =~ "UnfurledDuplicateBody"
    refute summary["text"] =~ "files.slack.com"
    refute summary["text"] =~ "signed_tok"
    refute summary["text"] =~ "signed_thumb"
    refute summary["text"] =~ "p1700000000000100"
    refute Map.has_key?(summary, "blocks")
  end

  test "full_summary keeps attachment fields while excluding actions/control values and scrubs mrkdwn/bare files.slack.com URLs" do
    message = %{
      "ts" => "8.5",
      "text" => "",
      "blocks" => [
        %{
          "type" => "section",
          "text" => %{
            "type" => "mrkdwn",
            "text" =>
              "Check <https://files.slack.com/files-pri/T1-F1/out.log?t=xoxe-secret|out.log> " <>
                "<https://files.slack.com/files-pri/T1-F1/raw.log?t=xoxe-2|https://files.slack.com/files-pri/T1-F1/raw.log?t=xoxe-2> " <>
                "<https://files.slack.com/files-pri/T1-F1/a.png?t=xoxe-3> " <>
                "https://files.slack.com/files-pri/T1-F1/b.png?t=xoxe-4 " <>
                "and https://deploy.internal/run/9790"
          },
          "accessory" => %{
            "type" => "button",
            "text" => %{"type" => "plain_text", "text" => "AccessoryBtn"},
            "value" => "hidden_acc"
          }
        },
        %{
          "type" => "actions",
          "elements" => [
            %{
              "type" => "button",
              "text" => %{"type" => "plain_text", "text" => "ActionBtn"},
              "value" => "hidden_act"
            }
          ]
        }
      ],
      "attachments" => [
        %{
          "text" => "发布完成",
          "fields" => [%{"title" => "环境", "value" => "staging"}],
          "actions" => [
            %{"type" => "button", "text" => "查看", "value" => "internal_route_42"}
          ]
        }
      ]
    }

    summary = ThreadHistory.summary(message)
    assert summary["text"] =~ "发布完成"
    assert summary["text"] =~ "环境"
    assert summary["text"] =~ "staging"
    assert summary["text"] =~ "out.log"
    assert summary["text"] =~ "https://deploy.internal/run/9790"
    refute summary["text"] =~ "internal_route_42"
    refute summary["text"] =~ "hidden_acc"
    refute summary["text"] =~ "hidden_act"
    refute summary["text"] =~ "AccessoryBtn"
    refute summary["text"] =~ "ActionBtn"
    refute summary["text"] =~ "files.slack.com"
    refute summary["text"] =~ "xoxe-"
  end
end
