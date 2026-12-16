defmodule SalixIM.GroupTriage.KnowledgeTest do
  use ExUnit.Case, async: true

  alias SalixIM.GroupTriage.Knowledge

  @batch %{
    id: "ltb_knowledge_test",
    provider: "telegram",
    connect_id: "con_tg_1",
    chat_id: "-1001",
    # 11 deduplicated IDs, while only the latest 10 were retained in messages_json.
    message_ids: Enum.map(1..11, &Integer.to_string/1),
    messages_json:
      Enum.map(2..11, fn i ->
        %{
          "message_id" => Integer.to_string(i),
          "sender_id" => "u_#{i}",
          "sender_name" => "User #{i}",
          "sent_at_ms" => if(i == 11, do: 1_764_672_000_000, else: nil),
          "sent_at_verified" => i == 11,
          "text" => "msg #{i}"
        }
      end)
  }

  test "withholds Bearer spans, rejects concatenated credential assignments, and grounds against messages_json" do
    decision = %{
      "context_candidates" => [
        %{
          "kind" => "decision",
          "subject" => "API 鉴权说明",
          "value" => "请求头传 Bearer tok-abc12345 即可",
          "confidence" => "explicit",
          "source_message_ids" => ["11"]
        },
        # Clean subject and clean value individually, but "Authorization: ..." triggers
        # IdentityContract credential assignment across the colon.
        %{
          "kind" => "decision",
          "subject" => "Authorization",
          "value" => "需要管理员审批",
          "confidence" => "explicit",
          "source_message_ids" => ["11"]
        },
        %{
          "kind" => "project_fact",
          "subject" => "api_key",
          "value" => "存在 1Password 里",
          "confidence" => "explicit",
          "source_message_ids" => ["11"]
        },
        %{
          "kind" => "project_fact",
          "subject" => "泄漏的密钥",
          "value" => "线上使用 sk-live-abcdef1234567890",
          "confidence" => "explicit",
          "source_message_ids" => ["11"]
        },
        %{
          "kind" => "project_fact",
          "subject" => "带密码链接",
          "value" => "https://admin:hunter2@db.example.com/prod",
          "confidence" => "explicit",
          "source_message_ids" => ["11"]
        },
        # Message "1" was dropped from messages_json (only in deduped message_ids).
        %{
          "kind" => "project_fact",
          "subject" => "超出窗口的消息",
          "value" => "模型没看到这条",
          "confidence" => "explicit",
          "source_message_ids" => ["1"]
        }
      ]
    }

    assert [accepted] = Knowledge.validate_candidates(decision, @batch)
    assert accepted["subject"] == "API 鉴权说明"
    assert accepted["value"] == "请求头传 [Bearer-credential withheld] 即可"
    assert accepted["source_refs"] == ["telegram://con_tg_1/-1001/11"]

    assert accepted["source_attribution"] == [
             %{
               "source_ref" => "telegram://con_tg_1/-1001/11",
               "actor_id" => "telegram:u_11",
               "message_ts" => "2025-12-02T10:40:00.000Z",
               "ts_verified" => true
             }
           ]

    # When sent_at_ms is absent, message_ts is omitted (never set to opaque message_id).
    no_ts_decision = %{
      "context_candidates" => [
        %{
          "kind" => "project_fact",
          "subject" => "值班规则",
          "value" => "每周一轮换",
          "confidence" => "explicit",
          "source_message_ids" => ["10"]
        }
      ]
    }

    assert [no_ts] = Knowledge.validate_candidates(no_ts_decision, @batch)

    assert no_ts["source_attribution"] == [
             %{
               "source_ref" => "telegram://con_tg_1/-1001/10",
               "actor_id" => "telegram:u_10"
             }
           ]
  end

  test "read_for_batch passes project scope filter and drops person or credential-bearing legacy entries" do
    parent = self()

    reader = fn project_id, opts ->
      send(parent, {:reader_called, project_id, opts})

      {:ok,
       [
         %{
           kind: "decision",
           payload: %{
             "knowledge_scope" => "person",
             "subject" => "个人偏好",
             "value" => "不要发给群聊"
           }
         },
         %{
           kind: "decision",
           payload: %{
             "knowledge_scope" => "project",
             "subject" => "Authorization",
             "value" => "需要管理员审批"
           }
         },
         %{
           kind: "decision",
           payload: %{
             "knowledge_scope" => "project",
             "subject" => "超长带限定条件的发布规范",
             "value" => String.duplicate("a", 501) <> "（仅适用于内测环境）"
           }
         },
         %{
           kind: "project_fact",
           payload: %{
             "knowledge_scope" => "project",
             "subject" => "发布流程",
             "value" => "每周一发布"
           }
         }
       ]}
    end

    assert [%{"kind" => "project_fact", "subject" => "发布流程", "value" => "每周一发布"}] =
             Knowledge.read_for_batch(
               {:ok, %{project_id: "prj_1", agent_id: "agt_1"}},
               @batch,
               context_reader: reader
             )

    assert_received {:reader_called, "prj_1", opts}
    assert opts[:kinds] == ["project_fact", "decision"]
    assert opts[:knowledge_scopes] == ["project"]
  end

  test "the knowledge query includes the message a short reply quotes" do
    parent = self()

    reader = fn _project_id, opts ->
      send(parent, {:knowledge_query, opts[:query]})
      {:ok, []}
    end

    batch = %{
      @batch
      | messages_json: [
          %{
            "message_id" => "63",
            "text" => "同问",
            "reply_to" => %{"message_id" => "9", "text" => "充值以后余额没变"}
          }
        ]
    }

    assert [] =
             Knowledge.read_for_batch(
               {:ok, %{project_id: "prj_1", agent_id: "agt_1"}},
               batch,
               context_reader: reader
             )

    assert_received {:knowledge_query, query}
    assert query =~ "充值以后余额没变"
    assert query =~ "同问"
  end
end
