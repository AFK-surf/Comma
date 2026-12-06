defmodule SalixIM.SlackInboundEventTest do
  use ExUnit.Case, async: true

  alias SalixIM.Provider.Slack.InboundEvent

  @connect %{
    "app_id" => "A_SELF",
    "bot_id" => "B_SELF",
    "bot_user_id" => "U_SELF"
  }

  describe "message admission and content normalization" do
    test "classifies human, agent, enqueueable, and deliverable shapes consistently" do
      file = %{"id" => "F1", "name" => "shot.png", "mimetype" => "image/png"}

      table_blocks = [
        %{
          "type" => "table",
          "rows" => [
            [%{"type" => "raw_text", "text" => "Service"}],
            [%{"type" => "raw_text", "text" => "Payments"}]
          ]
        }
      ]

      cases = [
        {
          "plain human text",
          %{"type" => "message", "user" => "U_HUMAN", "text" => "hello"},
          %{human: true, agent: true, enqueueable: true, deliverable: true}
        },
        {
          "human file_share without text",
          %{
            "type" => "message",
            "subtype" => "file_share",
            "user" => "U_HUMAN",
            "files" => [file]
          },
          %{human: true, agent: true, enqueueable: true, deliverable: true}
        },
        {
          "human file_share with caption and files",
          %{
            "type" => "message",
            "subtype" => "file_share",
            "user" => "U_HUMAN",
            "text" => "see attached",
            "files" => [file]
          },
          %{human: true, agent: true, enqueueable: true, deliverable: true}
        },
        {
          "malformed file_share with text but empty files list",
          %{
            "type" => "message",
            "subtype" => "file_share",
            "user" => "U_HUMAN",
            "text" => "caption only",
            "files" => []
          },
          %{human: false, agent: true, enqueueable: false, deliverable: true}
        },
        {
          "human thread_broadcast with text",
          %{
            "type" => "message",
            "subtype" => "thread_broadcast",
            "user" => "U_HUMAN",
            "text" => "broadcast update"
          },
          %{human: true, agent: true, enqueueable: true, deliverable: true}
        },
        {
          "human thread_broadcast with files only",
          %{
            "type" => "message",
            "subtype" => "thread_broadcast",
            "user" => "U_HUMAN",
            "files" => [file]
          },
          %{human: true, agent: true, enqueueable: true, deliverable: true}
        },
        {
          "peer bot_message without user",
          %{
            "type" => "message",
            "subtype" => "bot_message",
            "bot_id" => "B_OTHER",
            "text" => "peer reply"
          },
          %{human: false, agent: true, enqueueable: true, deliverable: true}
        },
        {
          "me_message stays excluded",
          %{
            "type" => "message",
            "subtype" => "me_message",
            "user" => "U_HUMAN",
            "text" => "waves"
          },
          %{human: false, agent: false, enqueueable: false, deliverable: true}
        },
        {
          "message_changed stays excluded",
          %{
            "type" => "message",
            "subtype" => "message_changed",
            "user" => "U_HUMAN",
            "text" => "edited"
          },
          %{human: false, agent: false, enqueueable: false, deliverable: true}
        },
        {
          "pure table block without text or files stays deliverable on legacy but not triage-admissible",
          %{"type" => "message", "user" => "U_HUMAN", "text" => "", "blocks" => table_blocks},
          %{human: false, agent: false, enqueueable: true, deliverable: true}
        },
        {
          "empty message with no text, files, or table blocks",
          %{"type" => "message", "user" => "U_HUMAN", "text" => "   ", "files" => ["not_a_map"]},
          %{human: false, agent: false, enqueueable: true, deliverable: false}
        },
        {
          "malformed map subtype with plain text never matches plain-message allowlists",
          %{
            "type" => "message",
            "subtype" => %{"unexpected" => "object"},
            "user" => "U_HUMAN",
            "text" => "hello"
          },
          %{human: false, agent: false, enqueueable: false, deliverable: true}
        },
        {
          "malformed list subtype with files keeps file-based enqueueable rule only",
          %{
            "type" => "message",
            "subtype" => ["unexpected"],
            "user" => "U_HUMAN",
            "text" => "hello",
            "files" => [file]
          },
          %{human: false, agent: false, enqueueable: true, deliverable: true}
        }
      ]

      for {label, event, expected} <- cases do
        assert InboundEvent.admissible_human_message?(event) == expected.human,
               "admissible_human_message? mismatch for #{label}"

        assert InboundEvent.admissible_agent_message?(event) == expected.agent,
               "admissible_agent_message? mismatch for #{label}"

        assert InboundEvent.enqueueable_message?(event) == expected.enqueueable,
               "enqueueable_message? mismatch for #{label}"

        assert InboundEvent.has_deliverable_content?(event) == expected.deliverable,
               "has_deliverable_content? mismatch for #{label}"
      end
    end
  end

  describe "thread and coordinate extraction" do
    test "resolves thread_ts directly and falls back to root for thread_broadcast" do
      assert InboundEvent.thread_ts(%{"ts" => "100.2", "thread_ts" => "100.1"}) == "100.1"
      assert InboundEvent.thread_reply?(%{"ts" => "100.2", "thread_ts" => "100.1"})
      refute InboundEvent.thread_reply?(%{"ts" => "100.1", "thread_ts" => "100.1"})

      broadcast_with_root_thread = %{
        "type" => "message",
        "subtype" => "thread_broadcast",
        "ts" => "100.3",
        "root" => %{"thread_ts" => "100.1", "ts" => "100.0"}
      }

      assert InboundEvent.thread_ts(broadcast_with_root_thread) == "100.1"
      assert InboundEvent.thread_reply?(broadcast_with_root_thread)

      broadcast_with_root_ts = %{
        "type" => "message",
        "subtype" => "thread_broadcast",
        "ts" => "100.3",
        "root" => %{"ts" => "100.1"}
      }

      assert InboundEvent.thread_ts(broadcast_with_root_ts) == "100.1"
      assert InboundEvent.thread_reply?(broadcast_with_root_ts)

      non_broadcast_with_root = %{
        "type" => "message",
        "ts" => "100.3",
        "root" => %{"ts" => "100.1"}
      }

      assert InboundEvent.thread_ts(non_broadcast_with_root) == ""
      refute InboundEvent.thread_reply?(non_broadcast_with_root)
    end

    test "extracts channel_id and user_id from both string and object shapes" do
      assert InboundEvent.channel_id(%{"channel" => "C1"}) == "C1"
      assert InboundEvent.channel_id(%{"channel" => %{"id" => "C2"}}) == "C2"
      assert InboundEvent.channel_id(%{"channel_id" => "C3"}) == "C3"

      assert InboundEvent.user_id(%{"user" => "U1"}) == "U1"
      assert InboundEvent.user_id(%{"user" => %{"id" => "U2"}}) == "U2"
      assert InboundEvent.user_id(%{}) == ""
    end
  end

  describe "authorship and own-connect echo detection" do
    test "preserves distinction between bot_authored? and app_authored?" do
      bare_app = %{"user" => "U_HUMAN", "app_id" => "A_SOME"}
      refute InboundEvent.bot_authored?(bare_app)
      assert InboundEvent.app_authored?(bare_app)

      with_bot_id = %{"bot_id" => "B_OTHER"}
      assert InboundEvent.bot_authored?(with_bot_id)
      assert InboundEvent.app_authored?(with_bot_id)

      with_bot_profile = %{"bot_profile" => %{"id" => "B_PROFILE"}}
      assert InboundEvent.bot_authored?(with_bot_profile)
      refute InboundEvent.app_authored?(with_bot_profile)
    end

    test "preserves ProviderHTTP and TriageCallbackRouter own-connect policies across identity combinations" do
      assert InboundEvent.from_own_connect?(@connect, %{"user" => "U_SELF"})
      assert InboundEvent.from_own_connect?(@connect, %{"bot_id" => "B_SELF"})
      assert InboundEvent.from_own_triage_connect?(@connect, %{"user" => "U_SELF"})
      assert InboundEvent.from_own_triage_connect?(@connect, %{"bot_id" => "B_SELF"})

      # ProviderHTTP treats non-blank user as authoritative; Triage checks user OR bot_id OR app_id.
      same_bot_different_user = %{"user" => "U_OTHER", "bot_id" => "B_SELF"}
      refute InboundEvent.from_own_connect?(@connect, same_bot_different_user)
      assert InboundEvent.from_own_triage_connect?(@connect, same_bot_different_user)

      # When connect lacks bot_user_id and a peer bot_message has no user, ProviderHTTP compares
      # bot_id/app_id while Triage fails closed (matching blank user == blank bot_user_id).
      connect_without_bot_user = %{"bot_id" => "B_SELF", "app_id" => "A_SELF"}

      peer_without_user = %{
        "subtype" => "bot_message",
        "bot_id" => "B_OTHER",
        "app_id" => "A_OTHER"
      }

      refute InboundEvent.from_own_connect?(connect_without_bot_user, peer_without_user)
      assert InboundEvent.from_own_triage_connect?(connect_without_bot_user, peer_without_user)

      # Bare app_id on a human-authored event must not flag as own_bot on ProviderHTTP.
      refute InboundEvent.from_own_connect?(@connect, %{
               "user" => "U_HUMAN",
               "app_id" => "A_SELF"
             })

      # A distinct user/bot_id sharing the same Slack app_id (e.g. a driver bot) is
      # admitted by ProviderHTTP (and labeled "bot"), while staying self-classified
      # on TriageCallbackRouter so provisioned wakeup does not expand.
      same_app_driver = %{
        "user" => "U_DRIVER",
        "bot_id" => "B_DRIVER",
        "app_id" => "A_SELF"
      }

      refute InboundEvent.from_own_connect?(@connect, same_app_driver)
      assert InboundEvent.from_own_triage_connect?(@connect, same_app_driver)
      assert InboundEvent.author_kind(@connect, same_app_driver) == "bot"

      # Peer bot with distinct identity is admitted by both boundaries.
      peer_with_user = %{
        "user" => "U_OTHER",
        "bot_id" => "B_OTHER",
        "app_id" => "A_OTHER"
      }

      refute InboundEvent.from_own_connect?(@connect, peer_with_user)
      refute InboundEvent.from_own_triage_connect?(@connect, peer_with_user)
      refute InboundEvent.from_own_connect?(@connect, peer_without_user)
      refute InboundEvent.from_own_triage_connect?(@connect, peer_without_user)

      # Legacy connect without bot_id or matching app_id fails closed for bot-id-only callbacks.
      legacy_connect = %{"bot_user_id" => "U_SELF"}
      assert InboundEvent.from_own_connect?(legacy_connect, %{"bot_id" => "B_UNKNOWN"})

      # When connect has app_id and peer event also supplies a different app_id, peer is distinct.
      connect_with_app_only = %{"bot_user_id" => "U_SELF", "app_id" => "A_SELF"}

      refute InboundEvent.from_own_connect?(connect_with_app_only, %{
               "bot_id" => "B_OTHER",
               "app_id" => "A_OTHER"
             })

      assert InboundEvent.from_own_connect?(connect_with_app_only, %{
               "bot_id" => "B_UNKNOWN"
             })
    end
  end

  describe "provisioned_ignore_reason/2 and diagnostic_fields/2" do
    test "classifies closed-set ignore reasons and bounded non-PII diagnostic fields" do
      file = %{"id" => "F1", "name" => "shot.png"}

      own_event = %{
        "type" => "message",
        "user" => "U_SELF",
        "bot_id" => "B_SELF",
        "text" => "bot echo",
        "ts" => "100.2",
        "thread_ts" => "100.1"
      }

      assert InboundEvent.provisioned_ignore_reason(@connect, own_event) == :own_bot_message

      assert InboundEvent.diagnostic_fields(@connect, own_event) == %{
               event_subtype: "",
               author_kind: "own_bot",
               has_text: true,
               has_files: false,
               is_thread_reply: true
             }

      file_reply = %{
        "type" => "message",
        "subtype" => "file_share",
        "user" => "U_HUMAN",
        "files" => [file],
        "ts" => "100.2",
        "thread_ts" => "100.1"
      }

      assert InboundEvent.provisioned_ignore_reason(@connect, file_reply) ==
               :triage_ambient_observation

      assert InboundEvent.diagnostic_fields(@connect, file_reply) == %{
               event_subtype: "file_share",
               author_kind: "human",
               has_text: false,
               has_files: true,
               is_thread_reply: true
             }

      assert InboundEvent.provisioned_ignore_reason(@connect, %{"type" => "reaction_added"}) ==
               :unsupported_event

      assert InboundEvent.provisioned_ignore_reason(@connect, %{
               "type" => "message",
               "subtype" => "me_message",
               "user" => "U_HUMAN",
               "text" => "waves"
             }) == :unsupported_event

      assert InboundEvent.provisioned_ignore_reason(@connect, %{
               "type" => "message",
               "user" => "U_HUMAN",
               "text" => ""
             }) == :empty_message

      assert InboundEvent.provisioned_ignore_reason(@connect, %{
               "type" => "message",
               "subtype" => "file_share",
               "user" => "U_HUMAN",
               "text" => "caption without files",
               "files" => []
             }) == :inadmissible_message

      assert InboundEvent.provisioned_ignore_reason(@connect, %{
               "type" => "app_mention",
               "user" => "U_HUMAN",
               "text" => "<@U_OTHER> hello"
             }) == :misdirected_app_mention

      # Unknown/untrusted subtype strings collapse to "other" for low-cardinality non-PII diagnostics.
      assert InboundEvent.diagnostic_fields(@connect, %{
               "type" => "message",
               "subtype" => "untrusted_custom_subtype_with_pii",
               "user" => "U_HUMAN",
               "app_id" => "A_OTHER_APP",
               "text" => "secret"
             }) == %{
               event_subtype: "other",
               author_kind: "app_user",
               has_text: true,
               has_files: false,
               is_thread_reply: false
             }

      # Non-scalar malformed JSON fields never raise String.Chars errors in diagnostics.
      assert InboundEvent.diagnostic_fields(@connect, %{
               "type" => %{"nested" => "type"},
               "subtype" => %{"secret" => "pii"},
               "text" => %{"secret" => "pii"},
               "user" => ["pii"],
               "channel" => ["pii"],
               "ts" => %{"raw" => "ts"},
               "thread_ts" => %{"raw" => "thread"}
             }) == %{
               event_subtype: "other",
               author_kind: "unknown",
               has_text: false,
               has_files: false,
               is_thread_reply: false
             }

      assert InboundEvent.provisioned_ignore_reason(@connect, nil) == :unsupported_event

      assert InboundEvent.diagnostic_fields(nil, nil) == %{
               event_subtype: "",
               author_kind: "unknown",
               has_text: false,
               has_files: false,
               is_thread_reply: false
             }
    end
  end
end
