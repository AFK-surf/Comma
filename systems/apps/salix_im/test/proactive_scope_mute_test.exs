defmodule SalixIM.ProactiveScopeMuteTest do
  use SystemsClock.Case, async: true

  alias SalixIM.{MailInteraction, ProactiveScope}

  @owner "usr_owner_scope"
  @now_ms 1_797_560_000_000
  @day_ms 86_400_000

  describe "ProactiveScope canonical extraction" do
    test "derives Slack group channels, rejects Slack DMs and raw IDs, parses GitHub repos and strict RFC 5322 email senders" do
      slack_group = %{
        "toolkit" => "slack",
        "url" => "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000000000100",
        "facts" => %{"channelName" => "marketing-alerts"}
      }

      assert ProactiveScope.from_item(slack_group) == %{
               "key" => "slack_channel:C0BEVT4QPC7",
               "label" => "#marketing-alerts"
             }

      assert ProactiveScope.key_from_item(Map.put(slack_group, "facts", %{})) ==
               "slack_channel:C0BEVT4QPC7"

      # Raw channel ID (including all-alpha Slack IDs without digits) or missing channelName is never promptable.
      assert nil ==
               ProactiveScope.from_item(%{
                 "toolkit" => "slack",
                 "url" => "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000000000100",
                 "facts" => %{"channelName" => "C0BEVT4QPC7"}
               })

      assert nil ==
               ProactiveScope.from_item(%{
                 "toolkit" => "slack",
                 "url" => "https://acme.slack.com/archives/CABCDEFGH/p1795000000000100",
                 "facts" => %{"channelName" => "CABCDEFGH"}
               })

      assert nil ==
               ProactiveScope.compact(%{
                 "key" => "slack_channel:CABCDEFGH",
                 "label" => "#CABCDEFGH"
               })

      # 1:1 Slack DMs (D*) are NEVER channel-muted.
      slack_dm = %{
        "toolkit" => "slack",
        "url" => "https://acme.slack.com/archives/D0BEVT4QPC7/p1795000000000100",
        "facts" => %{"channelName" => "alice"}
      }

      assert nil == ProactiveScope.from_item(slack_dm)
      assert nil == ProactiveScope.key_from_item(slack_dm)

      # GitHub repository scope normalizes lowercase.
      gh_item = %{
        "toolkit" => "github",
        "url" => "https://github.com/AFK-surf/Cue/pull/8106"
      }

      assert ProactiveScope.from_item(gh_item) == %{
               "key" => "github_repo:afk-surf/cue",
               "label" => "AFK-surf/Cue"
             }

      # Gmail sender ignores spoofed display-name email and rejects >=160-char silently sliced values.
      gmail_spoof = %{
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/msg1",
        "facts" => %{"sender" => "\"ops@other.org\" <Alerts@Vendor.COM>"}
      }

      assert ProactiveScope.from_item(gmail_spoof) == %{
               "key" => "mail_sender:alerts@vendor.com",
               "label" => "alerts@vendor.com"
             }

      long_sliced =
        String.duplicate("a", 64) <>
          "@" <> String.duplicate("b", 60) <> "." <> String.duplicate("c", 30) <> ".org"

      assert String.length(long_sliced) == 160

      assert nil ==
               ProactiveScope.from_item(%{
                 "toolkit" => "gmail",
                 "url" => "https://mail.google.com/mail/u/0/#inbox/msg2",
                 "facts" => %{"sender" => long_sliced}
               })

      # Apostrophe local-part and >80-char valid emails preserve their full domain in `label`.
      apostrophe_mail = %{
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/msg3",
        "facts" => %{"from" => "", "sender" => "Sean <o'connor@example.org>"}
      }

      assert ProactiveScope.from_item(apostrophe_mail) == %{
               "key" => "mail_sender:o'connor@example.org",
               "label" => "o'connor@example.org"
             }

      long_valid_email =
        String.duplicate("a", 50) <> "@" <> String.duplicate("b", 50) <> ".example.org"

      assert String.length(long_valid_email) < 160

      assert ProactiveScope.from_item(%{
               "toolkit" => "gmail",
               "url" => "https://mail.google.com/mail/u/0/#inbox/msg4",
               "facts" => %{"sender" => long_valid_email}
             }) == %{
               "key" => "mail_sender:" <> long_valid_email,
               "label" => long_valid_email
             }
    end
  end

  describe "MailInteraction scope rules, 2nd-dismiss prompt eligibility, cooldowns, and capacity" do
    test "prompts strictly on 2nd distinct dismissal within 14 days, honors 30-day cooldown, clear resets floor, and enforces 64-rule bound" do
      scope = %{"key" => "slack_channel:C0BEVT4QPC7", "label" => "#marketing-alerts"}

      conv_with_1 = %{
        "metadata" => %{
          "mail_interactions" => %{
            "k1" => dismissed_entry("k1", scope, @now_ms - 2 * @day_ms)
          }
        }
      }

      refute MailInteraction.should_prompt_scope_mute?(conv_with_1, @owner, scope, @now_ms)

      # Stale 15-day-old dismissal does not pair with a fresh dismissal.
      conv_with_stale = %{
        "metadata" => %{
          "mail_interactions" => %{
            "k1" => dismissed_entry("k1", scope, @now_ms - 15 * @day_ms),
            "k2" => dismissed_entry("k2", scope, @now_ms - 1_000)
          }
        }
      }

      refute MailInteraction.should_prompt_scope_mute?(conv_with_stale, @owner, scope, @now_ms)

      # 2nd distinct dismissal within 14 days triggers prompt.
      conv_with_2 = %{
        "metadata" => %{
          "mail_interactions" => %{
            "k1" => dismissed_entry("k1", scope, @now_ms - 3 * @day_ms),
            "k2" => dismissed_entry("k2", scope, @now_ms - 1_000)
          }
        }
      }

      assert MailInteraction.should_prompt_scope_mute?(conv_with_2, @owner, scope, @now_ms)

      # Automatic switch OFF suppresses prompt.
      conv_off = MailInteraction.configure(conv_with_2, @owner, false, "req-off", "t1")
      refute MailInteraction.should_prompt_scope_mute?(conv_off, @owner, scope, @now_ms)

      # 2-phase reserve -> abort on append failure burns NO cooldown; reserve -> finalize stamps 30-day cooldown.
      {:ok, reserved_fail} =
        MailInteraction.reserve_scope_prompt(
          conv_with_2,
          @owner,
          scope,
          "sp-fail",
          @now_ms,
          "t2a"
        )

      {:ok, aborted} =
        MailInteraction.abort_scope_prompt(reserved_fail, @owner, scope["key"], "sp-fail", "t2b")

      assert MailInteraction.should_prompt_scope_mute?(aborted, @owner, scope, @now_ms)
      assert %{} == MailInteraction.scope_rules(aborted, @owner)

      # Reserve -> finalize failure leaves recoverable pending_prompt_id so a subsequent retry reuses
      # the exact same prompt_id (zero duplicate card) and finalize stamps the 30-day cooldown.
      {:ok, reserved} =
        MailInteraction.reserve_scope_prompt(conv_with_2, @owner, scope, "sp-1", @now_ms, "t2")

      assert MailInteraction.should_prompt_scope_mute?(reserved, @owner, scope, @now_ms)

      assert {:ok, ^reserved} =
               MailInteraction.reserve_scope_prompt(
                 reserved,
                 @owner,
                 scope,
                 "sp-other",
                 @now_ms + 1_000,
                 "t2c"
               )

      assert get_in(MailInteraction.scope_rules(reserved, @owner), [
               scope["key"],
               "pending_prompt_id"
             ]) == "sp-1"

      {:ok, prompted} =
        MailInteraction.finalize_scope_prompt(
          reserved,
          @owner,
          scope["key"],
          "sp-1",
          @now_ms,
          "t2d"
        )

      assert {:error, :scope_already_prompted} =
               MailInteraction.reserve_scope_prompt(
                 prompted,
                 @owner,
                 scope,
                 "sp-2",
                 @now_ms,
                 "t3"
               )

      refute MailInteraction.should_prompt_scope_mute?(prompted, @owner, scope, @now_ms + @day_ms)

      # Configuring `muted` consumes `pending_prompt_id`, exposes it in active_scope_rules; `clear` removes it and advances cleared_at floor.
      muted =
        MailInteraction.configure_scope_rule(
          prompted,
          @owner,
          scope["key"],
          "muted",
          scope["label"],
          "sr-1",
          @now_ms + 5_000,
          "t4",
          expected_prompt_id: "sp-1"
        )

      assert %{
               "slack_channel:C0BEVT4QPC7" => %{"mode" => "muted", "label" => "#marketing-alerts"}
             } =
               MailInteraction.active_scope_rules(muted, @owner, @now_ms + 5_000)

      cleared =
        MailInteraction.configure_scope_rule(
          muted,
          @owner,
          scope["key"],
          "clear",
          scope["label"],
          "sr-2",
          @now_ms + 10_000,
          "t5"
        )

      assert %{} == MailInteraction.active_scope_rules(cleared, @owner, @now_ms + 10_000)
      # Old dismissals before cleared_at do NOT immediately re-prompt after unmute.
      refute MailInteraction.should_prompt_scope_mute?(cleared, @owner, scope, @now_ms + 15_000)

      # 64-rule capacity evicts non-enforcement/oldest entries first rather than growing unbounded.
      filled =
        Enum.reduce(1..70, cleared, fn i, acc ->
          key = "github_repo:org/repo-#{i}"

          MailInteraction.configure_scope_rule(
            acc,
            @owner,
            key,
            if(i <= 5, do: "keep", else: "muted"),
            "org/repo-#{i}",
            "fill-#{i}",
            @now_ms + i * 1_000,
            "t-#{i}"
          )
        end)

      assert map_size(MailInteraction.scope_rules(filled, @owner)) == 64
      # Enforcement rules survive ahead of lower-tier `keep` entries.
      assert MailInteraction.active_scope_rules(filled, @owner)["github_repo:org/repo-70"]["mode"] ==
               "muted"

      # P1 #3 regression: 63 active muted rules + 1 active 30-day `keep` cooldown must NEVER
      # evict the active `keep` when a 65th scope triggers automatic prompting.
      full_63 =
        Enum.reduce(1..63, cleared, fn i, acc ->
          key = "github_repo:org/active-#{i}"

          MailInteraction.configure_scope_rule(
            acc,
            @owner,
            key,
            "muted",
            "org/active-#{i}",
            "act-#{i}",
            @now_ms + i * 1_000,
            "ta-#{i}"
          )
        end)

      scope_a = %{"key" => "github_repo:org/keep-a", "label" => "org/keep-a"}

      full_63_plus_keep =
        MailInteraction.configure_scope_rule(
          full_63,
          @owner,
          scope_a["key"],
          "keep",
          scope_a["label"],
          "keep-a-1",
          @now_ms + 64_000,
          "ta-keep"
        )

      scope_b = %{"key" => "github_repo:org/new-b", "label" => "org/new-b"}

      full_with_b_dismissals =
        put_in(full_63_plus_keep, ["metadata", "mail_interactions"], %{
          "b1" => dismissed_entry("b1", scope_b, @now_ms - 2_000),
          "b2" => dismissed_entry("b2", scope_b, @now_ms - 1_000)
        })

      refute MailInteraction.should_prompt_scope_mute?(
               full_with_b_dismissals,
               @owner,
               scope_b,
               @now_ms + 65_000
             )

      assert {:error, :scope_rules_capacity} =
               MailInteraction.reserve_scope_prompt(
                 full_with_b_dismissals,
                 @owner,
                 scope_b,
                 "sp-b",
                 @now_ms + 65_000,
                 "ta-b"
               )

      assert get_in(MailInteraction.scope_rules(full_with_b_dismissals, @owner), [
               scope_a["key"],
               "mode"
             ]) == "keep"

      # P1 #2 regression: 63 active rules + cleared A -> B prompts (reclaiming cleared A) -> B mutes ->
      # replaying A's old prompt Q (`expected_prompt_id: "sp-a"`) is a strict NO-OP and NEVER recreates A
      # or evicts another active rule.
      full_63_plus_cleared_a =
        MailInteraction.configure_scope_rule(
          full_63,
          @owner,
          scope_a["key"],
          "clear",
          scope_a["label"],
          "clear-a-1",
          @now_ms + 64_000,
          "ta-clear"
        )

      {:ok, b_reserved} =
        MailInteraction.reserve_scope_prompt(
          full_63_plus_cleared_a,
          @owner,
          scope_b,
          "sp-b-2",
          @now_ms + 65_000,
          "tb-1"
        )

      refute Map.has_key?(MailInteraction.scope_rules(b_reserved, @owner), scope_a["key"])

      b_muted =
        MailInteraction.configure_scope_rule(
          b_reserved,
          @owner,
          scope_b["key"],
          "muted",
          scope_b["label"],
          "sr-b-2",
          @now_ms + 66_000,
          "tb-2",
          expected_prompt_id: "sp-b-2"
        )

      assert map_size(MailInteraction.active_scope_rules(b_muted, @owner)) == 64

      stale_evicted_replay =
        MailInteraction.configure_scope_rule(
          b_muted,
          @owner,
          scope_a["key"],
          "muted",
          scope_a["label"],
          "sr-prompt-a-old",
          @now_ms + 67_000,
          "tb-3",
          expected_prompt_id: "sp-a-old"
        )

      assert stale_evicted_replay == b_muted

      refute Map.has_key?(
               MailInteraction.active_scope_rules(stale_evicted_replay, @owner),
               scope_a["key"]
             )

      assert map_size(MailInteraction.active_scope_rules(stale_evicted_replay, @owner)) == 64

      # P2 regression: an unanswered finalized prompt whose 30-day cooldown has expired becomes
      # reclaimable so 64 unanswered scopes never permanently lock out the 65th scope.
      {:ok, a_reserved} =
        MailInteraction.reserve_scope_prompt(full_63, @owner, scope_a, "sp-old-a", @now_ms, "tp1")

      {:ok, a_finalized} =
        MailInteraction.finalize_scope_prompt(
          a_reserved,
          @owner,
          scope_a["key"],
          "sp-old-a",
          @now_ms,
          "tp2"
        )

      assert {:error, :scope_rules_capacity} =
               MailInteraction.reserve_scope_prompt(
                 a_finalized,
                 @owner,
                 scope_b,
                 "sp-b-early",
                 @now_ms + 5 * @day_ms,
                 "tp3"
               )

      assert {:ok, b_reclaimed} =
               MailInteraction.reserve_scope_prompt(
                 a_finalized,
                 @owner,
                 scope_b,
                 "sp-b-after30",
                 @now_ms + 31 * @day_ms,
                 "tp4"
               )

      refute Map.has_key?(MailInteraction.scope_rules(b_reclaimed, @owner), scope_a["key"])
      assert Map.has_key?(MailInteraction.scope_rules(b_reclaimed, @owner), scope_b["key"])
    end

    test "supports site_host scopes, anchor key extraction, and desktop tr_dismiss unification" do
      assert ProactiveScope.valid_key?("site_host:notion.so")
      assert ProactiveScope.valid_key?("site_host:docs.google.com")
      refute ProactiveScope.valid_key?("site_host:Notion.so")
      refute ProactiveScope.valid_key?("site_host:notion.so/page")
      refute ProactiveScope.valid_key?("site_host:notion..so")

      assert ProactiveScope.key_from_anchor(%{
               "type" => "slack",
               "channel" => "C012345678",
               "key" => "slack:acme/C012345678/1700000000.000100"
             }) == "slack_channel:C012345678"

      # Never returns a scope key for 1:1 Slack DMs (D*)
      assert ProactiveScope.key_from_anchor(%{
               "type" => "slack",
               "channel" => "D012345678",
               "key" => "slack:acme/D012345678/1700000000.000100"
             }) == nil

      assert ProactiveScope.key_from_anchor(%{
               "type" => "github",
               "owner" => "AFK-surf",
               "repo" => "Cue",
               "key" => "github:afk-surf/cue/pull/1"
             }) == "github_repo:afk-surf/cue"

      assert ProactiveScope.key_from_anchor(%{
               "type" => "notion",
               "key" => "notion:" <> String.duplicate("a", 32)
             }) ==
               "site_host:notion.so"

      assert ProactiveScope.key_from_anchor(%{
               "type" => "drive",
               "key" => "drive:" <> String.duplicate("b", 24)
             }) ==
               "site_host:docs.google.com"

      assert ProactiveScope.keys_from_anchor(%{
               "type" => "drive",
               "key" => "drive:" <> String.duplicate("b", 24)
             }) == ["site_host:docs.google.com", "site_host:drive.google.com"]

      # Two desktop Notion tr_dismiss entries count toward should_prompt_scope_mute?
      notion_scope = %{"key" => "site_host:notion.so", "label" => "notion.so"}
      notion_conv = %{"metadata" => %{"proactive" => %{@owner => %{"enabled" => true}}}}

      notion_conv =
        Enum.reduce(1..2, notion_conv, fn idx, acc ->
          rk = "rk1:" <> String.duplicate(Integer.to_string(idx), 32)
          mk = MailInteraction.tr_key(rk)
          page_id = String.duplicate(Integer.to_string(idx), 32)

          acc =
            MailInteraction.tr_apply(
              acc,
              @owner,
              %{
                "action" => "tr_observe",
                "key" => mk,
                "root_key" => rk,
                "anchor" => "notion:" <> page_id,
                "title" => "Notion Doc #{idx}",
                "source_url" => "https://www.notion.so/" <> page_id,
                "evidence_rev" => "rev#{idx}",
                "edges" => [],
                "reopen" => false
              },
              @now_ms + idx * 1_000,
              "tn#{idx}"
            )

          obs = MailInteraction.tr_entries(acc)[mk]

          MailInteraction.tr_apply(
            acc,
            @owner,
            %{
              "action" => "tr_dismiss",
              "key" => mk,
              "intent_epoch" => obs["message_id"]
            },
            @now_ms + idx * 1_000 + 500,
            "tnd#{idx}"
          )
        end)

      assert MailInteraction.should_prompt_scope_mute?(
               notion_conv,
               @owner,
               notion_scope,
               @now_ms + 10_000
             )

      # tr_dismiss stamps resolution="dismissed" and changed_at=now, and integrates with
      # tr_dismissed_recently?, scope_muted_or_brief_only?, and should_prompt_scope_mute?
      root_key = "rk1:" <> String.duplicate("1", 32)
      mail_key = MailInteraction.tr_key(root_key)
      slack_url = "https://acme.slack.com/archives/C012345678/p1700000000000100"

      conv = %{"metadata" => %{"proactive" => %{@owner => %{"enabled" => true}}}}

      conv =
        MailInteraction.tr_apply(
          conv,
          @owner,
          %{
            "action" => "tr_observe",
            "key" => mail_key,
            "root_key" => root_key,
            "anchor" => "slack:acme/C012345678/1700000000.000100",
            "title" => "Release checklist",
            "source_url" => slack_url,
            "evidence_rev" => "rev1",
            "edges" => [],
            "reopen" => false
          },
          @now_ms,
          "ts1"
        )

      observed = MailInteraction.tr_entries(conv)[mail_key]

      conv =
        MailInteraction.tr_apply(
          conv,
          @owner,
          %{
            "action" => "tr_dismiss",
            "key" => mail_key,
            "intent_epoch" => observed["message_id"]
          },
          @now_ms + 1_000,
          "ts2"
        )

      dismissed = MailInteraction.tr_entries(conv)[mail_key]

      assert dismissed["state"] == "handled"
      assert dismissed["resolution"] == "dismissed"
      assert dismissed["changed_at"] == @now_ms + 1_000

      assert MailInteraction.tr_dismissed_recently?(conv, @owner, root_key, @now_ms)
      assert MailInteraction.tr_dismissed_recently?(conv, @owner, slack_url, @now_ms)

      assert MailInteraction.tr_dismissed_recently?(
               conv,
               @owner,
               slack_url <> "?thread_ts=1700000000.000100",
               @now_ms
             )

      refute MailInteraction.tr_dismissed_recently?(conv, @owner, root_key, @now_ms + 5_000)

      # Configure muted rule -> scope_muted_or_brief_only? returns true; clear -> false
      muted_conv =
        MailInteraction.configure_scope_rule(
          conv,
          @owner,
          "site_host:notion.so",
          "muted",
          "notion.so",
          "req-mute-1",
          @now_ms + 2_000,
          "ts3"
        )

      assert MailInteraction.scope_muted_or_brief_only?(muted_conv, @owner, "site_host:notion.so")

      cleared_conv =
        MailInteraction.configure_scope_rule(
          muted_conv,
          @owner,
          "site_host:notion.so",
          "clear",
          "notion.so",
          "req-clear-1",
          @now_ms + 3_000,
          "ts4"
        )

      refute MailInteraction.scope_muted_or_brief_only?(
               cleared_conv,
               @owner,
               "site_host:notion.so"
             )

      # N2: trailing newline rejected by \A..\z
      refute ProactiveScope.valid_key?("site_host:notion.so\n")

      # R1: Home item key_from_item / from_item match @doc_site_hosts and integrate with scope_muted_or_brief_only?
      notion_item = %{"url" => "https://www.notion.so/acme/Spec-0123456789abcdef0123456789abcdef"}
      docs_item = %{"url" => "https://docs.google.com/document/d/abc12345678901234567890/edit"}
      dm_item = %{"url" => "https://acme.slack.com/archives/D012345678/p1700000000000100"}

      assert ProactiveScope.key_from_item(notion_item) == "site_host:notion.so"

      assert ProactiveScope.from_item(notion_item) == %{
               "key" => "site_host:notion.so",
               "label" => "notion.so"
             }

      assert ProactiveScope.key_from_item(docs_item) == "site_host:docs.google.com"
      assert ProactiveScope.key_from_item(dm_item) == nil

      assert MailInteraction.scope_muted_or_brief_only?(
               muted_conv,
               @owner,
               ProactiveScope.key_from_item(notion_item)
             )

      # N1: Slack D* DM desktop tr entry must never fall back to site_host:
      assert ProactiveScope.key_from_entry(%{
               "source_url" => "https://acme.slack.com/archives/D012345678/p1700000000000100",
               "tr" => %{"anchor" => "slack:acme/D012345678/1700000000.000100"}
             }) == nil

      # B1: Feishu openChatId and Gmail fragment distinguish items on the same platform
      feishu_a = "https://applink.feishu.cn/client/chat/open?openChatId=oc_aaa111"
      feishu_b = "https://applink.feishu.cn/client/chat/open?openChatId=oc_bbb222"
      gmail_a = "https://mail.google.com/mail/u/0/#inbox/msg_aaa111"
      gmail_b = "https://mail.google.com/mail/u/0/#inbox/msg_bbb222"

      url_conv = %{"metadata" => %{"proactive" => %{@owner => %{"enabled" => true}}}}

      url_conv =
        Enum.reduce(
          [
            {"feishu_a", "rk1:" <> String.duplicate("a", 32), feishu_a},
            {"gmail_a", "rk1:" <> String.duplicate("b", 32), gmail_a}
          ],
          url_conv,
          fn {tag, rk, url}, acc ->
            mk = MailInteraction.tr_key(rk)

            acc =
              MailInteraction.tr_apply(
                acc,
                @owner,
                %{
                  "action" => "tr_observe",
                  "key" => mk,
                  "root_key" => rk,
                  "anchor" => "github:acme/repo/issues/1",
                  "title" => tag,
                  "source_url" => url,
                  "evidence_rev" => "rev1",
                  "edges" => [],
                  "reopen" => false
                },
                @now_ms,
                "t_" <> tag
              )

            obs = MailInteraction.tr_entries(acc)[mk]

            MailInteraction.tr_apply(
              acc,
              @owner,
              %{
                "action" => "tr_dismiss",
                "key" => mk,
                "intent_epoch" => obs["message_id"]
              },
              @now_ms + 500,
              "td_" <> tag
            )
          end
        )

      assert MailInteraction.tr_dismissed_recently?(url_conv, @owner, feishu_a, @now_ms)
      refute MailInteraction.tr_dismissed_recently?(url_conv, @owner, feishu_b, @now_ms)
      assert MailInteraction.tr_dismissed_recently?(url_conv, @owner, gmail_a, @now_ms)
      refute MailInteraction.tr_dismissed_recently?(url_conv, @owner, gmail_b, @now_ms)

      # N5: reopen clears resolution and dismissed_at so reopened topic is no longer treated as dismissed
      rk_reopen = "rk1:" <> String.duplicate("a", 32)
      mk_reopen = MailInteraction.tr_key(rk_reopen)

      reopened_conv =
        MailInteraction.tr_apply(
          url_conv,
          @owner,
          %{
            "action" => "tr_observe",
            "key" => mk_reopen,
            "root_key" => rk_reopen,
            "anchor" => "github:acme/repo/issues/1",
            "title" => "feishu_a reopened",
            "source_url" => feishu_a,
            "evidence_rev" => "rev2",
            "edges" => [],
            "reopen" => true
          },
          @now_ms + 2_000,
          "tr_reopen"
        )

      reopened_entry = MailInteraction.tr_entries(reopened_conv)[mk_reopen]
      refute Map.has_key?(reopened_entry, "resolution")
      refute Map.has_key?(reopened_entry, "dismissed_at")
      refute MailInteraction.tr_dismissed_recently?(reopened_conv, @owner, feishu_a, @now_ms)

      # B2: steering 3 times uses tr["steered"] and does NOT consume automatic tr["drafted"] rerun quota
      steer_conv =
        MailInteraction.tr_apply(
          reopened_conv,
          @owner,
          %{
            "action" => "tr_draft",
            "key" => mk_reopen,
            "intent_epoch" => reopened_entry["message_id"],
            "draft_id" => "dr_steer_decouple",
            "draft_rev" => 1,
            "evidence_rev" => "rev2"
          },
          @now_ms + 3_000,
          "td_1"
        )

      steer_conv =
        Enum.reduce(2..4, steer_conv, fn rev, acc ->
          MailInteraction.tr_apply(
            acc,
            @owner,
            %{
              "action" => "tr_draft",
              "key" => mk_reopen,
              "intent_epoch" => reopened_entry["message_id"],
              "draft_id" => "dr_steer_decouple",
              "draft_rev" => rev,
              "evidence_rev" => "rev2",
              "steer" => true
            },
            @now_ms + 3_000 + rev * 100,
            "ts_#{rev}"
          )
        end)

      assert MailInteraction.tr_steered_count(
               MailInteraction.tr_entries(steer_conv)[mk_reopen],
               @now_ms + 4_000
             ) == 3

      # Automatic non-steer rerun still succeeds (drafted only has 1 entry, <= 2 reruns)
      rerun_conv =
        MailInteraction.tr_apply(
          steer_conv,
          @owner,
          %{
            "action" => "tr_draft",
            "key" => mk_reopen,
            "intent_epoch" => reopened_entry["message_id"],
            "draft_id" => "dr_steer_decouple",
            "draft_rev" => 5,
            "evidence_rev" => "rev3"
          },
          @now_ms + 5_000,
          "td_rerun"
        )

      assert get_in(MailInteraction.tr_entries(rerun_conv)[mk_reopen], [
               "tr",
               "draft",
               "draft_rev"
             ]) ==
               5
    end
  end

  describe "Feishu/Lark document site_host scope and desktop_note page_origin" do
    test "doc_site_key_from_url supports Feishu/Lark doc paths and rejects messenger/mail/chat routes" do
      for url <- [
            "https://acme.feishu.cn/docx/abc123",
            "https://acme.feishu.cn/docs/doc456",
            "https://acme.feishu.cn/wiki/wik789",
            "https://acme.feishu.cn/sheets/sht111",
            "https://acme.feishu.cn/base/bas222",
            "https://acme.feishu.cn/minutes/min333",
            "https://acme.feishu.cn/mindnotes/mnd444",
            "https://www.feishu.cn/docx/root1"
          ] do
        expected =
          if String.contains?(url, "acme."),
            do: "site_host:acme.feishu.cn",
            else: "site_host:feishu.cn"

        assert ProactiveScope.doc_site_key_from_url(url) == expected
        assert ProactiveScope.key_from_item(%{"url" => url}) == expected

        assert ProactiveScope.from_item(%{"url" => url}) == %{
                 "key" => expected,
                 "label" => String.replace_prefix(expected, "site_host:", "")
               }
      end

      assert ProactiveScope.doc_site_key_from_url("https://team.larksuite.com/docx/xyz") ==
               "site_host:team.larksuite.com"

      for rejected <- [
            "https://acme.feishu.cn/messenger/chat",
            "https://acme.feishu.cn/mail/inbox",
            "https://acme.feishu.cn/client/chat/123",
            "https://acme.feishu.cn/client/message/456",
            "https://team.larksuite.com/messenger/",
            "https://team.larksuite.com/mail/",
            "https://acme.feishu.cn/docx/../messenger",
            "https://acme.feishu.cn/docx/%2e%2e/messenger",
            "https://acme.feishu.cn/docx/%2E%2E/mail",
            "https://acme.feishu.cn/docx/..\\messenger",
            "http://acme.feishu.cn/docx/insecure",
            "https://user:pass@acme.feishu.cn/docx/userinfo"
          ] do
        assert ProactiveScope.doc_site_key_from_url(rejected) == nil
        assert ProactiveScope.key_from_item(%{"url" => rejected}) == nil
      end
    end

    test "site_host_from_origin and keys_from_anchor cover subdomain and parent domain for desktop_note" do
      assert ProactiveScope.site_host_from_origin("https://ACME.Feishu.CN") == "acme.feishu.cn"
      assert ProactiveScope.site_host_from_origin("https://www.feishu.cn/") == "feishu.cn"
      assert ProactiveScope.site_host_from_origin("http://acme.feishu.cn") == nil
      assert ProactiveScope.site_host_from_origin("https://user@acme.feishu.cn") == nil
      assert ProactiveScope.site_host_from_origin("https://acme.feishu.cn/docx/abc") == nil
      assert ProactiveScope.site_host_from_origin("not-a-url") == nil

      assert ProactiveScope.keys_from_anchor(%{
               "type" => "desktop_note",
               "site_host" => "acme.feishu.cn"
             }) == ["site_host:acme.feishu.cn", "site_host:feishu.cn"]

      assert ProactiveScope.keys_from_anchor(%{
               "type" => "desktop_note",
               "site_host" => "team.larksuite.com"
             }) == ["site_host:team.larksuite.com", "site_host:larksuite.com"]

      assert ProactiveScope.keys_from_anchor(%{"type" => "desktop_note"}) == []
    end

    test "tr_observe persists site_host scope so 2 desktop_note dismissals feed should_prompt_scope_mute?" do
      scope = %{"key" => "site_host:acme.feishu.cn", "label" => "acme.feishu.cn"}
      conv = %{"metadata" => %{}}

      conv =
        Enum.reduce(1..2, conv, fn i, acc ->
          rk = "rk1:feishu_doc_#{i}"
          mk = MailInteraction.tr_key(rk)

          acc =
            MailInteraction.tr_apply(
              acc,
              @owner,
              %{
                "action" => "tr_observe",
                "key" => mk,
                "root_key" => rk,
                "anchor" => "desktop_note:" <> String.duplicate("a#{i}", 16),
                "title" => "Feishu Doc #{i}",
                "evidence_rev" => "rev_#{i}",
                "edges" => [],
                "scope" => scope
              },
              @now_ms - (3 - i) * 10_000,
              "obs_#{i}"
            )

          entry = MailInteraction.tr_entries(acc)[mk]
          assert ProactiveScope.key_from_entry(entry) == "site_host:acme.feishu.cn"

          MailInteraction.tr_apply(
            acc,
            @owner,
            %{
              "action" => "tr_dismiss",
              "key" => mk,
              "intent_epoch" => entry["message_id"]
            },
            @now_ms - (3 - i) * 5_000,
            "dis_#{i}"
          )
        end)

      assert MailInteraction.should_prompt_scope_mute?(conv, @owner, scope, @now_ms)
    end
  end

  describe "MailInteraction.configure_quiet_window/5" do
    test "supports active, future scheduled, clear, 7-day cap, reason truncation, idempotency, and rejects invalid inputs" do
      base = %{"metadata" => %{}}
      two_hours = 2 * 3_600_000
      seven_days = 7 * 86_400_000

      # 1) Active quiet window (default from_ms = now_ms) with >120 char reason truncated.
      long_reason = "  " <> String.duplicate("a", 150) <> "  "

      active =
        MailInteraction.configure_quiet_window(
          base,
          @owner,
          %{"until_ms" => @now_ms + two_hours, "reason" => long_reason, "request_id" => "qw-1"},
          @now_ms
        )

      qw = MailInteraction.quiet_window(active, @owner, @now_ms)
      assert qw["from_ms"] == @now_ms
      assert qw["until_ms"] == @now_ms + two_hours
      assert String.length(qw["reason"]) == 120
      assert qw["updated_at"] == @now_ms
      assert MailInteraction.upcoming_or_active_quiet_window(active, @owner, @now_ms) == qw

      # Still active 1ms before until_ms; nil at until_ms.
      assert MailInteraction.quiet_window(active, @owner, @now_ms + two_hours - 1) == qw
      assert MailInteraction.quiet_window(active, @owner, @now_ms + two_hours) == nil

      assert MailInteraction.upcoming_or_active_quiet_window(
               active,
               @owner,
               @now_ms + two_hours
             ) == nil

      # Idempotent replay on same request_id (both same timestamp and +5s retry with omitted from_ms);
      # conflict on different payload.
      assert MailInteraction.configure_quiet_window(
               active,
               @owner,
               %{
                 "until_ms" => @now_ms + two_hours,
                 "reason" => long_reason,
                 "request_id" => "qw-1"
               },
               @now_ms
             ) == active

      assert MailInteraction.configure_quiet_window(
               active,
               @owner,
               %{
                 "until_ms" => @now_ms + two_hours,
                 "reason" => long_reason,
                 "request_id" => "qw-1"
               },
               @now_ms + 5_000
             ) == active

      assert {:error, :mail_request_conflict} =
               MailInteraction.configure_quiet_window(
                 active,
                 @owner,
                 %{"until_ms" => @now_ms + two_hours + 60_000, "request_id" => "qw-1"},
                 @now_ms
               )

      # 2) Future scheduled quiet window (from_ms > now_ms).
      future_from = @now_ms + 3_600_000
      future_until = future_from + two_hours

      scheduled =
        MailInteraction.configure_quiet_window(
          active,
          @owner,
          %{
            "from_ms" => future_from,
            "until_ms" => future_until,
            "reason" => "下午飞北京",
            "request_id" => "qw-2"
          },
          @now_ms
        )

      assert MailInteraction.quiet_window(scheduled, @owner, @now_ms) == nil
      assert MailInteraction.quiet_window(scheduled, @owner, future_from - 1) == nil

      assert %{"from_ms" => ^future_from, "until_ms" => ^future_until, "reason" => "下午飞北京"} =
               MailInteraction.upcoming_or_active_quiet_window(scheduled, @owner, @now_ms)

      assert %{"from_ms" => ^future_from, "until_ms" => ^future_until} =
               MailInteraction.quiet_window(scheduled, @owner, future_from)

      # 3) Clear via clear: true and via until_ms: nil.
      cleared_1 =
        MailInteraction.configure_quiet_window(
          scheduled,
          @owner,
          %{"clear" => true, "request_id" => "qw-3"},
          @now_ms
        )

      assert MailInteraction.upcoming_or_active_quiet_window(cleared_1, @owner, @now_ms) == nil
      assert MailInteraction.quiet_window(cleared_1, @owner, future_from) == nil

      cleared_2 =
        MailInteraction.configure_quiet_window(
          scheduled,
          @owner,
          %{"until_ms" => nil, "request_id" => "qw-4"},
          @now_ms
        )

      assert MailInteraction.upcoming_or_active_quiet_window(cleared_2, @owner, @now_ms) == nil

      # 4) Exact 7-day window succeeds; 7 days + 1ms is rejected.
      max_ok =
        MailInteraction.configure_quiet_window(
          base,
          @owner,
          %{"from_ms" => @now_ms, "until_ms" => @now_ms + seven_days},
          @now_ms
        )

      assert MailInteraction.quiet_window(max_ok, @owner, @now_ms)["until_ms"] ==
               @now_ms + seven_days

      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(
                 base,
                 @owner,
                 %{"from_ms" => @now_ms, "until_ms" => @now_ms + seven_days + 1},
                 @now_ms
               )

      # 5) Invalid inputs rejected.
      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(base, @owner, %{}, @now_ms)

      # Out-of-range timestamps rejected (far future > 365d, negative, extreme int).
      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(
                 base,
                 @owner,
                 %{
                   "from_ms" => @now_ms + 400 * 86_400_000,
                   "until_ms" => @now_ms + 401 * 86_400_000
                 },
                 @now_ms
               )

      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(
                 base,
                 @owner,
                 %{"from_ms" => -1_000, "until_ms" => @now_ms + 60_000},
                 @now_ms
               )

      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(
                 base,
                 @owner,
                 %{
                   "from_ms" => 999_999_999_999_999_999,
                   "until_ms" => 999_999_999_999_999_999 + 60_000
                 },
                 @now_ms
               )

      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(
                 base,
                 @owner,
                 %{"until_ms" => @now_ms},
                 @now_ms
               )

      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(
                 base,
                 @owner,
                 %{"from_ms" => @now_ms + 10_000, "until_ms" => @now_ms + 5_000},
                 @now_ms
               )

      assert {:error, :invalid_proactive_quiet_window} =
               MailInteraction.configure_quiet_window(
                 base,
                 @owner,
                 %{"until_ms" => "not-an-int"},
                 @now_ms
               )
    end
  end

  defp dismissed_entry(key, scope, changed_at) do
    %{
      "owner_id" => @owner,
      "automatic" => true,
      "state" => "handled",
      "changed_at" => changed_at,
      "scope" => scope,
      "resolution" => %{"dismissed" => true, "kind" => "card_dismissed"},
      "key" => key
    }
  end
end
