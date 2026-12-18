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
