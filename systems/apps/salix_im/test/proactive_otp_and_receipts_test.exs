defmodule SalixIM.ProactiveOtpAndReceiptsTest do
  use SystemsClock.Case, async: true

  alias SalixIM.{ConversationMessage, MailInteraction, ReplyPreview}

  @now_ms 1_797_900_000_000
  @day_ms 86_400_000

  describe "ConversationMessage verification_code validation" do
    test "accepts valid agent text block with verification_code (with or without service)" do
      valid_with_service = %{
        "kind" => "message",
        "actor_type" => "agent",
        "content" => [
          %{
            "type" => "text",
            "text" => "Acme Cloud 验证码：482910。",
            "verification_code" => %{
              "code" => "482910",
              "service" => "Acme Cloud"
            }
          }
        ]
      }

      assert {:ok, _} = ConversationMessage.prepare(valid_with_service)

      valid_without_service = %{
        "kind" => "message",
        "actor_type" => "agent",
        "content" => [
          %{
            "type" => "text",
            "text" => "Your verification code is 482910.",
            "verification_code" => %{"code" => "482910"}
          }
        ]
      }

      assert {:ok, _} = ConversationMessage.prepare(valid_without_service)

      # An earlier server also wrote when the code expires.
      assert {:ok, _} =
               ConversationMessage.prepare(
                 put_in(
                   valid_without_service,
                   ["content", Access.at(0), "verification_code", "expires_at"],
                   @now_ms
                 )
               )
    end

    test "rejects user-forged or malformed verification_code blocks" do
      valid_block = %{
        "type" => "text",
        "text" => "Your verification code is 482910.",
        "verification_code" => %{
          "code" => "482910",
          "service" => "Acme Cloud",
          "expires_at" => @now_ms + 600_000
        }
      }

      # Non-agent actor cannot attach verification_code
      assert {:error, {:bad_request, _}} =
               ConversationMessage.prepare(%{
                 "kind" => "message",
                 "actor_type" => "user",
                 "content" => [valid_block]
               })

      for bad_vc <- [
            "482910",
            %{"code" => "", "expires_at" => @now_ms},
            %{"code" => "   ", "expires_at" => @now_ms},
            %{"code" => String.duplicate("9", 65), "expires_at" => @now_ms},
            %{"code" => "482910", "expires_at" => 0},
            %{"code" => "482910", "expires_at" => -1},
            %{"code" => "482910", "expires_at" => "soon"},
            %{"code" => "482910", "expires_at" => @now_ms, "service" => "   "},
            %{
              "code" => "482910",
              "expires_at" => @now_ms,
              "service" => String.duplicate("a", 101)
            },
            %{"code" => "482910", "expires_at" => @now_ms, "extra" => true}
          ] do
        assert {:error, {:bad_request, _}} =
                 ConversationMessage.prepare(%{
                   "kind" => "message",
                   "actor_type" => "agent",
                   "content" => [
                     %{"type" => "text", "text" => "Code 482910", "verification_code" => bad_vc}
                   ]
                 })
      end

      # Non-text block carrying verification_code is rejected
      assert {:error, {:bad_request, _}} =
               ConversationMessage.prepare(%{
                 "kind" => "message",
                 "actor_type" => "agent",
                 "content" => [
                   %{"type" => "text", "text" => "Fallback"},
                   %{
                     "type" => "image_url",
                     "image_url" => %{"url" => "https://example.com/a.png"},
                     "verification_code" => %{"code" => "482910", "expires_at" => @now_ms}
                   }
                 ]
               })
    end

    test "shared verification code matcher skips URLs, enforces word boundaries, and handles spaced/hyphenated codes" do
      # URL-only substring must not match
      refute ConversationMessage.contains_verification_code?(
               "Open [Original email](https://mail.example.com/a482910b)",
               "482910"
             )

      refute ConversationMessage.contains_verification_code?(
               "See https://mail.example.com/482910 for details",
               "482910"
             )

      refute ConversationMessage.contains_verification_code?(
               "Order 94829103 is ready",
               "482910"
             )

      # Spaced and hyphenated forms match
      assert ConversationMessage.contains_verification_code?(
               "Your code is 482 910.",
               "482910"
             )

      assert ConversationMessage.contains_verification_code?(
               "Your code is 482-910.",
               "482910"
             )
    end

    test "a reply quotes a verification code whatever its age" do
      target = %{
        "message_id" => "msg_otp_target",
        "actor_type" => "agent",
        "metadata" => %{
          "proactive_pool" => "code",
          "proactive_code_expires_at" => SystemsClock.system_time(:millisecond) - 1_000
        },
        "content" => [
          %{
            "type" => "text",
            "text" => "Acme Cloud 验证码：482910。",
            "verification_code" => %{
              "code" => "482910",
              "service" => "Acme Cloud",
              "expires_at" => SystemsClock.system_time(:millisecond) - 1_000
            }
          }
        ]
      }

      assert ReplyPreview.build_preview(target)["text"] == "Acme Cloud 验证码：482910。"
    end
  end

  describe "MailInteraction interaction_receipts" do
    test "records idempotent receipts without touching existing proactive preferences" do
      owner = "usr_lin"

      conv = %{
        "metadata" => %{
          "proactive" => %{
            owner => %{
              "enabled" => true,
              "quiet_window" => %{"from_ms" => @now_ms, "until_ms" => @now_ms + 3_600_000},
              "scope_rules" => %{"mail_sender:alerts@acme.example" => %{"mode" => "brief_only"}}
            }
          }
        }
      }

      long_key = "mail:" <> String.duplicate("k", 400)
      oversized_key = "mail:" <> String.duplicate("x", 650)

      conv =
        MailInteraction.record_interaction_receipt(
          conv,
          owner,
          %{"message_id" => "msg_1", "action" => "copied", "key" => long_key, "pool" => "code"},
          @now_ms,
          @now_ms
        )

      # Existing proactive keys untouched
      assert get_in(conv, ["metadata", "proactive", owner, "enabled"]) == true
      assert is_map(get_in(conv, ["metadata", "proactive", owner, "quiet_window"]))
      assert is_map(get_in(conv, ["metadata", "proactive", owner, "scope_rules"]))
      assert conv["updated_at"] == @now_ms

      # Pure idempotent replay with no pruning returns conversation unchanged (updated_at intact)
      replayed =
        MailInteraction.record_interaction_receipt(
          conv,
          owner,
          %{"message_id" => "msg_1", "action" => "copied", "key" => long_key, "pool" => "code"},
          @now_ms + 50_000,
          @now_ms + 50_000
        )

      assert replayed == conv
      assert replayed["updated_at"] == @now_ms

      # Different action on same message records separately; nil pool omitted; >600 byte key clipped to 600 bytes
      conv =
        MailInteraction.record_interaction_receipt(
          replayed,
          owner,
          %{
            "message_id" => "msg_1",
            "action" => "link_opened",
            "key" => oversized_key,
            "pool" => nil
          },
          @now_ms + 60_000,
          @now_ms + 60_000
        )

      receipts = MailInteraction.interaction_receipts(conv, owner, @now_ms + 60_000)
      assert length(receipts) == 2

      [first, second] = receipts
      assert first["message_id"] == "msg_1"
      assert first["action"] == "copied"
      assert first["pool"] == "code"
      assert first["first_at"] == @now_ms
      assert first["key"] == long_key
      assert byte_size(first["key"]) == 405

      assert second["message_id"] == "msg_1"
      assert second["action"] == "link_opened"
      assert byte_size(second["key"]) == 600
      assert second["first_at"] == @now_ms + 60_000

      refute Map.has_key?(second, "pool")
    end

    test "prunes receipts older than 14 days and caps at 200 evicting oldest first_at" do
      owner = "usr_lin"
      conv = %{"metadata" => %{}}

      # Seed 205 receipts spaced 1 second apart
      conv =
        Enum.reduce(1..205, conv, fn idx, acc ->
          MailInteraction.record_interaction_receipt(
            acc,
            owner,
            %{
              "message_id" => "msg_#{idx}",
              "action" => "link_opened",
              "key" => "src_#{idx}",
              "pool" => "ordinary"
            },
            @now_ms + idx * 1_000
          )
        end)

      stored = get_in(conv, ["metadata", "proactive", owner, "interaction_receipts"])
      assert map_size(stored) == 200

      receipts = MailInteraction.interaction_receipts(conv, owner, @now_ms + 205_000)
      assert length(receipts) == 200
      assert hd(receipts)["message_id"] == "msg_6"
      assert List.last(receipts)["message_id"] == "msg_205"

      # Advance past 14 days for all 200 entries; read returns empty and new write prunes stale ones
      after_14d = @now_ms + 205_000 + 14 * @day_ms + 1
      assert MailInteraction.interaction_receipts(conv, owner, after_14d) == []

      conv2 =
        MailInteraction.record_interaction_receipt(
          conv,
          owner,
          %{
            "message_id" => "msg_fresh",
            "action" => "copied",
            "key" => "src_fresh",
            "pool" => "code"
          },
          after_14d
        )

      stored2 = get_in(conv2, ["metadata", "proactive", owner, "interaction_receipts"])
      assert map_size(stored2) == 1

      assert [%{"message_id" => "msg_fresh"}] =
               MailInteraction.interaction_receipts(conv2, owner, after_14d)
    end
  end
end
