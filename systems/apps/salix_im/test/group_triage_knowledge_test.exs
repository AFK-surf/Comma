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

  test "read_for_batch keeps long multibyte entries and drops person, credential-bearing or over-limit entries" do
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
             "value" => String.duplicate("发", 2_001)
           }
         },
         %{
           kind: "project_fact",
           payload: %{
             "knowledge_scope" => "project",
             "subject" => "发布流程",
             "value" => "每周一发布"
           }
         },
         # 300 characters, 900 bytes: within the 2,000-character write limit.
         %{
           kind: "decision",
           payload: %{
             "knowledge_scope" => "project",
             "subject" => "发布规范",
             "value" => String.duplicate("发布前先在内测群确认回滚方案。", 20)
           }
         },
         %{
           kind: "follow_up",
           next_check_at: ~U[2026-12-22 10:00:00.123456Z],
           payload: %{
             "knowledge_scope" => "project",
             "subject" => "灰度复查",
             "value" => "周二确认错误率"
           }
         }
       ]}
    end

    long_value = String.duplicate("发布前先在内测群确认回滚方案。", 20)

    assert [
             %{"kind" => "project_fact", "subject" => "发布流程", "value" => "每周一发布"},
             %{"kind" => "decision", "subject" => "发布规范", "value" => ^long_value},
             %{
               "kind" => "follow_up",
               "subject" => "灰度复查",
               "value" => "周二确认错误率",
               "next_check_at" => "2026-12-22T10:00:00Z"
             }
           ] =
             Knowledge.read_for_batch(
               {:ok, %{project_id: "prj_1", agent_id: "agt_1"}},
               @batch,
               context_reader: reader
             )

    assert_received {:reader_called, "prj_1", opts}
    assert opts[:kinds] == ["project_fact", "decision", "follow_up"]
    assert opts[:knowledge_scopes] == ["project"]
  end

  test "validate_candidates rejects follow_up on passive write side" do
    decision = %{
      "context_candidates" => [
        %{
          "kind" => "follow_up",
          "subject" => "灰度复查",
          "value" => "周二确认错误率",
          "confidence" => "explicit",
          "source_message_ids" => ["11"]
        }
      ]
    }

    assert [] == Knowledge.validate_candidates(decision, @batch)
  end

  test "a value the write side accepts by its character count is read back whole" do
    # 728 characters of 4 code points each: 8,008 bytes.
    value = String.duplicate("👩‍💻", 728)

    assert [%{"value" => ^value} = written] =
             Knowledge.validate_candidates(
               %{
                 "context_candidates" => [
                   %{
                     "kind" => "project_fact",
                     "subject" => "值班表情",
                     "value" => value,
                     "confidence" => "explicit",
                     "source_message_ids" => ["11"]
                   }
                 ]
               },
               @batch
             )

    reader = fn _project_id, _opts ->
      {:ok,
       [
         %{
           kind: "project_fact",
           payload: Map.put(written, "knowledge_scope", "project")
         }
       ]}
    end

    assert [%{"subject" => "值班表情", "value" => ^value}] =
             Knowledge.read_for_batch(
               {:ok, %{project_id: "prj_1", agent_id: "agt_1"}},
               @batch,
               context_reader: reader
             )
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

  test "omits message_ts when sent_at_ms is present without sent_at_verified: true" do
    batch = %{
      id: "ltb_unverified_ts",
      provider: "feishu",
      connect_id: "con_fs",
      chat_id: "oc_1",
      messages_json: [
        %{
          "message_id" => "om_missing_flag",
          "sender_id" => "ou_1",
          "sender_name" => "Lin",
          "text" => "unverified",
          "sent_at_ms" => 1_790_000_000_000
        },
        %{
          "message_id" => "om_false_flag",
          "sender_id" => "ou_1",
          "sender_name" => "Lin",
          "text" => "false",
          "sent_at_ms" => 1_790_000_000_000,
          "sent_at_verified" => false
        }
      ]
    }

    for msg_id <- ["om_missing_flag", "om_false_flag"] do
      [cand] =
        Knowledge.validate_candidates(
          %{
            "context_candidates" => [
              %{
                "kind" => "decision",
                "subject" => "deploy",
                "value" => "Friday",
                "confidence" => "explicit",
                "source_message_ids" => [msg_id]
              }
            ]
          },
          batch
        )

      assert [%{"source_ref" => "feishu://con_fs/oc_1/" <> ^msg_id} = attr] =
               cand["source_attribution"]

      refute Map.has_key?(attr, "message_ts")
    end
  end

  test "batch_query prefers structured query_text and skips invalid UTF-8" do
    only_attachment = %{
      @batch
      | messages_json: [
          %{
            "message_id" => "1",
            "text" => "[attached image: [draft]image.png]",
            "query_text" => ""
          }
        ]
    }

    assert Knowledge.batch_query(only_attachment) == ""

    parent = self()

    reader = fn _project_id, opts ->
      send(parent, {:reader_called, opts[:query]})
      {:ok, []}
    end

    assert [] ==
             Knowledge.read_for_batch(
               {:ok, %{project_id: "prj_1", agent_id: "agt_1"}},
               only_attachment,
               context_reader: reader
             )

    refute_received {:reader_called, _}

    # Invalid UTF-8 fragments are dropped without discarding valid fragments in the same batch.
    mixed_utf8 = %{
      @batch
      | messages_json: [
          %{
            "message_id" => "4",
            "text" => <<0xFF, 0xFE>>,
            "reply_to" => %{"message_id" => "3", "text" => <<0x80, 0x81>>}
          },
          %{
            "message_id" => "5",
            "text" => "deploy window",
            "reply_to" => %{"message_id" => "4", "text" => "quoted context"}
          }
        ]
    }

    assert Knowledge.batch_query(mixed_utf8) == "quoted context deploy window"
  end
end
