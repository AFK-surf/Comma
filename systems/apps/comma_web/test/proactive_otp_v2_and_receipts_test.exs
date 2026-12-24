defmodule CommaWeb.ProactiveOtpV2AndReceiptsTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  @moduletag :capture_log

  import Comma.WorkspaceTestSupport

  alias Comma.{Accounts, Conversations, Recommendations, Repo, RouterNotifications, RouterThreads}
  alias Comma.Data.{MemberSourceItem, MemberSourceState, WorkspaceMembership}
  alias CommaWeb.{HomeMail, ProactiveCheck, ProactiveOtpFastPath}
  alias CommaWeb.TestSupport.RouterClient
  alias SalixIM.{ConversationServer, ConversationSourceIdentity, MailInteraction}
  alias SalixStore.Ids

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    :ok
  end

  defp setup_owner_home! do
    tag = SystemsRuntime.Proc.unique_integer([:positive])
    {:ok, user} = Accounts.create_user(%{"email" => "lin-#{tag}@example.com"})
    {:ok, session} = Accounts.create_session(user["id"])
    workspace = create_ready_workspace!(user, %{"name" => "OTP v2 Test"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
    group_id = workspace["default_group_id"]
    assert {:ok, workspace, ctx, home} = HomeMail.context(user, session, group_id)

    %{
      user: user,
      session: session,
      workspace: workspace,
      profile: profile,
      group_id: group_id,
      ctx: ctx,
      home: home
    }
  end

  defp post_interaction(token, group_id, conv_id, msg_id, body) do
    RouterClient.request!(
      :post,
      "/v1/comma/groups/#{group_id}/conversations/#{conv_id}/messages/#{msg_id}/interactions",
      headers: [{"authorization", "Bearer " <> token}],
      json: body
    )
  end

  describe "direct_code wire protocol v2" do
    test "delivers inline source link, structured verification_code and plaintext-free previews, and keeps the code readable after 10 minutes" do
      f = setup_owner_home!()
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      msg_dt = DateTime.add(now, -60, :second)
      msg_ts = DateTime.to_iso8601(msg_dt)

      source_id = "ca_acme_mail"
      url = "https://mail.example.com/u/0/#inbox/acme-otp-1"

      Repo.insert!(%MemberSourceState{
        profile_id: f.profile.id,
        source_id: source_id,
        toolkit: "gmail",
        current_keys: ["acme-otp-1"],
        attempted_at: now,
        collected_at: now,
        baseline_at: DateTime.add(now, -3_600, :second)
      })

      record =
        Repo.insert!(%MemberSourceItem{
          profile_id: f.profile.id,
          source_id: source_id,
          toolkit: "gmail",
          item_key: "acme-otp-1",
          title: "Acme Cloud 登录验证码 482910（请勿泄露）",
          excerpt: "您的验证码为 482910",
          url: url,
          relationship: "awaiting_your_reply",
          facts: %{
            "messageTimestamp" => msg_ts,
            "sender" => "Acme Cloud <no-reply@acme.example>"
          },
          provider_ids: %{"messageId" => "acme-otp-1", "threadId" => "acme-otp-1"},
          context: %{"text" => "Acme Cloud 验证码：482910，10分钟内有效。"},
          fingerprint: "fp-acme-otp-1",
          baseline: false,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now
        })

      view = ProactiveCheck.view(record)

      item =
        view
        |> Map.put("decision", "interrupt")
        |> Map.put("urgency", "high")
        |> Map.put("role", "act")
        |> Map.put("link", "account")
        |> Map.put("pool", "code")
        |> Map.put("reason", "Verification code")
        |> Map.put("assessment", %{
          "role" => "act",
          "link" => "account",
          "cost" => "Verification code expires shortly",
          "due" => nil,
          "reversible" => true,
          "repeats" => false,
          "code" => true
        })

      {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(f.group_id, f.home)
      zh_copy = "Acme Cloud 验证码：482910。如果不是你本人操作，请忽略并检查账号安全。"

      assert {:ok, :routed} =
               ProactiveCheck.Delivery.dispose(
                 f.workspace,
                 f.ctx,
                 f.home,
                 f.profile,
                 conv,
                 item,
                 zh_copy,
                 now_ms,
                 :free,
                 locale: "zh-CN"
               )

      {:ok, raw_msgs} =
        SalixIM.Conversations.list_group_conversation_messages(f.group_id, f.home)

      code_msg =
        Enum.find(raw_msgs, fn m ->
          m["actor_type"] == "agent" and m["kind"] == "message" and
            get_in(m, ["metadata", "proactive_pool"]) == "code"
        end)

      assert is_map(code_msg)
      [block] = code_msg["content"]
      assert block["type"] == "text"

      assert block["text"] ==
               "Acme Cloud 验证码：482910。如果不是你本人操作，请忽略并检查账号安全。 [原邮件](#{url})"

      refute String.contains?(block["text"], "\n\n[")
      refute String.contains?(block["text"], "请勿泄露")

      assert block["verification_code"] == %{
               "code" => "482910",
               "service" => "Acme Cloud"
             }

      # Router no_wake context note omits plaintext OTP digits
      ctx_msg =
        Enum.find(raw_msgs, fn m ->
          get_in(m, ["metadata", "event_type"]) == "proactive_code_notified" and
            get_in(m, ["agent_input", :no_wake]) == true
        end)

      assert is_map(ctx_msg)
      ctx_raw_json = get_in(ctx_msg, ["agent_input", :content])
      refute String.contains?(ctx_raw_json, "482910")
      ctx_payload = Jason.decode!(ctx_raw_json)
      refute Map.has_key?(ctx_payload, "text")
      refute Map.has_key?(ctx_payload, "title")
      assert ctx_payload["service"] == "Acme Cloud"
      assert ctx_payload["pool"] == "code"
      assert ctx_payload["url"] == url
      assert ctx_payload["account_id"] == source_id

      # RouterNotifications preview never persists plaintext OTP digits 
      assert {:ok, notif_snap} =
               RouterNotifications.delivery_snapshot(f.user, f.session, f.group_id)

      assert notif_snap["latest_preview"] == "Acme Cloud 验证码"
      refute String.contains?(notif_snap["latest_preview"], "482910")

      # Reply to the OTP message to create a thread
      {:ok, user_participant} =
        ConversationServer.ensure_group_conversation_user_participant(f.group_id, f.home, %{
          "user_id" => f.user["id"]
        })

      {:ok, _reply_msg} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "user",
          "participant_id" => user_participant["participant_id"],
          "user_id" => f.user["id"],
          "reply_to_message_id" => code_msg["message_id"],
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Got it"}]
        })

      # Thread list root_preview never exposes plaintext OTP digits
      {:ok, threads_page} = RouterThreads.list_threads(f.user, f.session, f.group_id, f.home)

      otp_thread =
        Enum.find(threads_page["data"], &(&1["root_message_id"] == code_msg["message_id"]))

      assert is_map(otp_thread)
      refute String.contains?(otp_thread["root_preview"] || "", "482910")
      assert otp_thread["root_preview"] == "Acme Cloud 验证码"

      # Every Home read path keeps the code, fresh or old
      code_msg_id = code_msg["message_id"]

      stream_ctx = %{
        kind: "user_chat",
        workspace: f.workspace,
        conversation_id: f.home,
        source_conversation_id: f.home,
        user_id: f.user["id"]
      }

      for advance_ms <- [0, 11 * 60 * 1_000] do
        SystemsClock.advance(advance_ms)

        {:ok, got} = Conversations.get(f.user, f.session, f.group_id, f.home)
        {:ok, list_msgs} = Conversations.messages(f.user, f.session, f.group_id, f.home)
        {:ok, page} = Conversations.message_page(f.user, f.session, f.group_id, f.home, limit: 20)

        {:ok, ctx_msgs} =
          Conversations.message_context(f.user, f.session, f.group_id, f.home, code_msg_id)

        live_evt = Conversations.live_message_event(stream_ctx, code_msg_id)

        {:ok, thread_page} =
          RouterThreads.thread_messages(f.user, f.session, f.group_id, f.home, code_msg_id)

        found =
          for msgs <- [got["messages"], list_msgs, page["messages"], ctx_msgs],
              do: Enum.find(msgs, &(&1["message_id"] == code_msg_id))

        for message <- found ++ [live_evt["message"], thread_page["root"]] do
          assert [%{"text" => text, "verification_code" => vc}] = message["content"]
          assert text == block["text"]
          assert vc == %{"code" => "482910", "service" => "Acme Cloud"}
        end

        assert SalixIM.ReplyPreview.build_preview(hd(found))["text"] =~ "482910"
      end
    end

    test "strips code-leaking sender display name from service and skips verification_code when code only appears in URL" do
      now = SystemsClock.utc_now()
      msg_ts = DateTime.to_iso8601(DateTime.add(now, -30, :second))

      # Sender display name embeds the OTP (hyphenated) -> service must be omitted
      item_leaking_sender = %{
        "toolkit" => "gmail",
        "title" => "Acme Login 482910",
        "excerpt" => "Verification code: 482910",
        "facts" => %{
          "messageTimestamp" => msg_ts,
          "sender" => "Acme 482-910 <no-reply@acme.example>"
        },
        "context" => %{"text" => "Your verification code is 482910."}
      }

      vc =
        ProactiveOtpFastPath.verification_code_payload(
          item_leaking_sender,
          "Your verification code is 482 910."
        )

      assert vc["code"] == "482910"
      refute Map.has_key?(vc, "service")

      # Body without code (even if URL contains /a482910b) must NOT attach verification_code
      f = setup_owner_home!()
      now_ms = DateTime.to_unix(now, :millisecond)
      source_id = "ca_url_only"
      url_with_code = "https://mail.example.com/a482910b"

      Repo.insert!(%MemberSourceState{
        profile_id: f.profile.id,
        source_id: source_id,
        toolkit: "gmail",
        current_keys: ["url-only-1"],
        attempted_at: now,
        collected_at: now,
        baseline_at: DateTime.add(now, -3_600, :second)
      })

      record =
        Repo.insert!(%MemberSourceItem{
          profile_id: f.profile.id,
          source_id: source_id,
          toolkit: "gmail",
          item_key: "url-only-1",
          title: "Acme Cloud verification code",
          excerpt: "Verification code: 482910",
          url: url_with_code,
          relationship: "awaiting_your_reply",
          facts: %{
            "messageTimestamp" => msg_ts,
            "sender" => "Acme Cloud <no-reply@acme.example>"
          },
          provider_ids: %{"messageId" => "url-only-1", "threadId" => "url-only-1"},
          context: %{"text" => "Your verification code is 482910."},
          fingerprint: "fp-url-only-1",
          baseline: false,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now
        })

      item =
        record
        |> ProactiveCheck.view()
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "link" => "account",
          "pool" => "code",
          "reason" => "Verification code",
          "assessment" => %{
            "role" => "act",
            "link" => "account",
            "cost" => "Verification code expires shortly",
            "due" => nil,
            "reversible" => true,
            "repeats" => false,
            "code" => true
          }
        })

      {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(f.group_id, f.home)

      assert {:ok, :routed} =
               ProactiveCheck.Delivery.dispose(
                 f.workspace,
                 f.ctx,
                 f.home,
                 f.profile,
                 conv,
                 item,
                 "Acme Cloud sent a sign-in security notice.",
                 now_ms,
                 :free,
                 locale: "en-US"
               )

      {:ok, raw_msgs} =
        SalixIM.Conversations.list_group_conversation_messages(f.group_id, f.home)

      code_msg =
        Enum.find(raw_msgs, fn m ->
          m["actor_type"] == "agent" and m["kind"] == "message" and
            get_in(m, ["metadata", "proactive_pool"]) == "code"
        end)

      [delivered_block] = code_msg["content"]

      assert delivered_block["text"] ==
               "Acme Cloud sent a sign-in security notice. [Original email](#{url_with_code})"

      refute Map.has_key?(delivered_block, "verification_code")
    end
  end

  describe "POST /v1/comma/groups/:group_id/conversations/:conversation_id/messages/:message_id/interactions" do
    test "enforces auth, strict body whitelist, message ownership, pool/type checks, and idempotent persistence" do
      f = setup_owner_home!()
      router_agent_id = f.ctx.agent_id
      now_ms = SystemsClock.system_time(:millisecond)

      # Seed 1: verification code message
      {:ok, code_msg} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => router_agent_id,
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [
            %{
              "type" => "text",
              "text" => "Acme Cloud 验证码：482910。",
              "verification_code" => %{
                "code" => "482910",
                "service" => "Acme Cloud",
                "expires_at" => now_ms + 600_000
              }
            }
          ],
          "metadata" => %{
            "proactive_owner" => f.user["id"],
            "mail_source" => ~s(["ca_acme","msg_code_1"]),
            "proactive_pool" => "code"
          }
        })

      # Seed 2: ordinary proactive mail message
      {:ok, mail_msg} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => router_agent_id,
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Acme Cloud invoice ready."}],
          "metadata" => %{
            "proactive_owner" => f.user["id"],
            "mail_source" => ~s(["ca_acme","msg_mail_1"]),
            "proactive_pool" => "ordinary"
          }
        })

      # Seed 3: morning brief message
      {:ok, brief_msg} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => router_agent_id,
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Morning brief for today."}],
          "metadata" => %{
            "proactive_owner" => f.user["id"],
            "proactive_morning_brief" => true
          }
        })

      # Seed 4: plain agent message (not proactive)
      {:ok, plain_agent_msg} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => router_agent_id,
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Hello there."}],
          "metadata" => %{"proactive_owner" => f.user["id"]}
        })

      # Seed 5: user message (with forged proactive metadata)
      {:ok, user_participant} =
        ConversationServer.ensure_group_conversation_user_participant(f.group_id, f.home, %{
          "user_id" => f.user["id"]
        })

      {:ok, user_msg} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "user",
          "participant_id" => user_participant["participant_id"],
          "user_id" => f.user["id"],
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Hi"}],
          "metadata" => %{
            "proactive_owner" => f.user["id"],
            "mail_source" => ~s(["ca_acme","forged"])
          }
        })

      # 1. Valid copied on code message -> 204
      assert %{status: 204} =
               post_interaction(f.session["token"], f.group_id, f.home, code_msg["message_id"], %{
                 "action" => "copied"
               })

      {:ok, conv1} = SalixIM.Conversations.get_group_conversation_record(f.group_id, f.home)
      [r1] = MailInteraction.interaction_receipts(conv1, f.user["id"])
      assert r1["message_id"] == code_msg["message_id"]
      assert r1["action"] == "copied"
      assert r1["key"] == ~s(["ca_acme","msg_code_1"])
      assert r1["pool"] == "code"
      original_first_at = r1["first_at"]

      # Replay after advancing clock -> still 204, first_at unchanged
      SystemsClock.advance(30_000)

      assert %{status: 204} =
               post_interaction(f.session["token"], f.group_id, f.home, code_msg["message_id"], %{
                 "action" => "copied"
               })

      {:ok, conv2} = SalixIM.Conversations.get_group_conversation_record(f.group_id, f.home)
      [r1_replay] = MailInteraction.interaction_receipts(conv2, f.user["id"])
      assert r1_replay["first_at"] == original_first_at

      # 2. Valid link_opened on ordinary mail & morning brief -> 204
      assert %{status: 204} =
               post_interaction(f.session["token"], f.group_id, f.home, mail_msg["message_id"], %{
                 "action" => "link_opened"
               })

      assert %{status: 204} =
               post_interaction(
                 f.session["token"],
                 f.group_id,
                 f.home,
                 brief_msg["message_id"],
                 %{"action" => "link_opened"}
               )

      {:ok, conv3} = SalixIM.Conversations.get_group_conversation_record(f.group_id, f.home)
      receipts = MailInteraction.interaction_receipts(conv3, f.user["id"])
      assert length(receipts) == 3

      assert Enum.any?(receipts, fn r ->
               r["message_id"] == brief_msg["message_id"] and r["key"] == "morning_brief" and
                 r["pool"] == "morning_brief" and r["action"] == "link_opened"
             end)

      # 3. 422 when copied is sent for non-code proactive messages
      assert %{status: 422} =
               post_interaction(f.session["token"], f.group_id, f.home, mail_msg["message_id"], %{
                 "action" => "copied"
               })

      assert %{status: 422} =
               post_interaction(
                 f.session["token"],
                 f.group_id,
                 f.home,
                 brief_msg["message_id"],
                 %{"action" => "copied"}
               )

      # 4. 400 on extra keys or invalid action
      for bad_body <- [
            %{},
            %{"action" => "clicked"},
            %{"action" => "copied", "key" => "forged"},
            %{"action" => "link_opened", "pool" => "code"}
          ] do
        assert %{status: 400} =
                 post_interaction(
                   f.session["token"],
                   f.group_id,
                   f.home,
                   code_msg["message_id"],
                   bad_body
                 )
      end

      # 5. 404 on plain agent message, user message, missing message, invalid message_id, non-Home conv
      assert %{status: 404} =
               post_interaction(
                 f.session["token"],
                 f.group_id,
                 f.home,
                 plain_agent_msg["message_id"],
                 %{"action" => "link_opened"}
               )

      assert %{status: 404} =
               post_interaction(f.session["token"], f.group_id, f.home, user_msg["message_id"], %{
                 "action" => "link_opened"
               })

      assert %{status: 404} =
               post_interaction(
                 f.session["token"],
                 f.group_id,
                 f.home,
                 Ids.new_message_id(),
                 %{"action" => "link_opened"}
               )

      assert %{status: 404} =
               post_interaction(f.session["token"], f.group_id, f.home, "not-a-msg-id", %{
                 "action" => "link_opened"
               })

      assert %{status: 404} =
               post_interaction(
                 f.session["token"],
                 f.group_id,
                 Ids.new_conversation_id(),
                 code_msg["message_id"],
                 %{"action" => "copied"}
               )

      # 6. 403 on restricted session and non-owner workspace member
      {:ok, restricted_session} =
        Accounts.create_session(f.user["id"],
          restricted: true,
          session_source: "ops_api"
        )

      assert %{status: 403} =
               post_interaction(
                 restricted_session["token"],
                 f.group_id,
                 f.home,
                 code_msg["message_id"],
                 %{"action" => "copied"}
               )

      tag = SystemsRuntime.Proc.unique_integer([:positive])
      {:ok, other_user} = Accounts.create_user(%{"email" => "other-#{tag}@example.com"})
      {:ok, other_session} = Accounts.create_session(other_user["id"])

      Repo.insert!(%WorkspaceMembership{
        workspace_id: f.workspace["id"],
        user_id: other_user["id"],
        role: "member",
        status: "active"
      })

      assert %{status: status} =
               post_interaction(
                 other_session["token"],
                 f.group_id,
                 f.home,
                 code_msg["message_id"],
                 %{"action" => "copied"}
               )

      assert status in [403, 404]
    end

    test "real Router reply inherits unique proactive source metadata for 204 link_opened receipt, and multi-source batches do not guess" do
      f = setup_owner_home!()
      router_agent_id = f.ctx.agent_id

      {:ok, %{"participants" => ptps}} =
        SalixIM.Conversations.list_group_conversation_participants(f.group_id, f.home)

      router_ptp =
        Enum.find(ptps, &(&1["actor_type"] == "agent")) |> Map.fetch!("participant_id")

      # Trigger two real proactive mail.present events through ConversationActor
      key_1 = MailInteraction.key("ca_acme", "thread_router_1")
      key_2 = MailInteraction.key("ca_acme", "thread_router_2")

      assert {:ok, _} =
               ConversationServer.mail_interaction(
                 f.group_id,
                 f.home,
                 f.user["id"],
                 router_agent_id,
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "key" => key_1,
                   "request_id" => "req_router_1",
                   "pool" => "ordinary",
                   "account_id" => "ca_acme",
                   "thread_id" => "thread_router_1",
                   "message_id" => "m_router_1",
                   "subject" => "Acme Cloud billing update",
                   "text" => "Acme Cloud sent a billing update."
                 }
               )

      assert {:ok, _} =
               ConversationServer.mail_interaction(
                 f.group_id,
                 f.home,
                 f.user["id"],
                 router_agent_id,
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "key" => key_2,
                   "request_id" => "req_router_2",
                   "pool" => "signal",
                   "account_id" => "ca_acme",
                   "thread_id" => "thread_router_2",
                   "message_id" => "m_router_2",
                   "subject" => "Acme Cloud status note",
                   "text" => "Acme Cloud status note."
                 }
               )

      {:ok, raw_msgs} =
        SalixIM.Conversations.list_group_conversation_messages(f.group_id, f.home)

      src_event_1 =
        Enum.find(raw_msgs, fn m ->
          get_in(m, ["metadata", "event_type"]) == "mail.present" and
            get_in(m, ["metadata", "mail_source"]) == key_1
        end)

      src_event_2 =
        Enum.find(raw_msgs, fn m ->
          get_in(m, ["metadata", "event_type"]) == "mail.present" and
            get_in(m, ["metadata", "mail_source"]) == key_2
        end)

      assert get_in(src_event_1, ["metadata", "proactive_pool"]) == "ordinary"
      assert get_in(src_event_2, ["metadata", "proactive_pool"]) == "signal"

      {:ok, encoded_src_1} =
        ConversationSourceIdentity.encode(f.home, src_event_1["message_id"], router_ptp)

      {:ok, encoded_src_2} =
        ConversationSourceIdentity.encode(f.home, src_event_2["message_id"], router_ptp)

      # 1. Single proactive source -> Router visible reply inherits metadata via internal.ex
      assert {:ok, %{"message_id" => router_reply_id}} =
               SalixIM.Provider.call_api(router_agent_id, "internal", "internal.send_message", %{
                 "connect_id" => "internal",
                 "params" => %{
                   "conversation_id" => f.home,
                   "request_id" =>
                     "proactive_router_1_#{SystemsRuntime.Proc.unique_integer([:positive])}",
                   "content" => [
                     %{
                       "type" => "text",
                       "text" =>
                         "Acme Cloud sent a billing update. [Open](https://acme.example/1)"
                     }
                   ]
                 },
                 "tool_context" => %{
                   "activation_source_message_ids" => [encoded_src_1],
                   "source_message_ids" => [encoded_src_1]
                 }
               })

      {:ok, router_reply} =
        SalixIM.Conversations.get_group_conversation_message(f.group_id, f.home, router_reply_id)

      assert get_in(router_reply, ["metadata", "proactive_owner"]) == f.user["id"]
      assert get_in(router_reply, ["metadata", "mail_source"]) == key_1
      assert get_in(router_reply, ["metadata", "proactive_pool"]) == "ordinary"

      # Reporting link_opened on the real Router reply returns 204 and persists receipt
      assert %{status: 204} =
               post_interaction(f.session["token"], f.group_id, f.home, router_reply_id, %{
                 "action" => "link_opened"
               })

      {:ok, conv_after} = SalixIM.Conversations.get_group_conversation_record(f.group_id, f.home)
      [receipt] = MailInteraction.interaction_receipts(conv_after, f.user["id"])
      assert receipt["message_id"] == router_reply_id
      assert receipt["action"] == "link_opened"
      assert receipt["key"] == ~s(["ca_acme","thread_router_1"])
      assert receipt["pool"] == "ordinary"

      # 2. Multi-source proactive batch -> Router reply must NOT guess or attach proactive_owner/mail_source
      assert {:ok, %{"message_id" => batch_reply_id}} =
               SalixIM.Provider.call_api(router_agent_id, "internal", "internal.send_message", %{
                 "connect_id" => "internal",
                 "params" => %{
                   "conversation_id" => f.home,
                   "request_id" =>
                     "proactive_router_batch_#{SystemsRuntime.Proc.unique_integer([:positive])}",
                   "content" => [
                     %{"type" => "text", "text" => "Two updates arrived from Acme Cloud."}
                   ]
                 },
                 "tool_context" => %{
                   "activation_source_message_ids" => [encoded_src_1, encoded_src_2],
                   "source_message_ids" => [encoded_src_1, encoded_src_2]
                 }
               })

      {:ok, batch_reply} =
        SalixIM.Conversations.get_group_conversation_message(f.group_id, f.home, batch_reply_id)

      refute Map.has_key?(batch_reply["metadata"] || %{}, "proactive_owner")
      refute Map.has_key?(batch_reply["metadata"] || %{}, "mail_source")
      refute Map.has_key?(batch_reply["metadata"] || %{}, "proactive_pool")

      # 3. Mixed batch (proactive A + ordinary user message U):
      #    (a) explicit source_message_ids = [U] must NOT inherit A's proactive metadata -> 404
      #    (b) activation_source_message_ids = [A, U] with no explicit override must NOT inherit -> 404
      {:ok, user_participant} =
        ConversationServer.ensure_group_conversation_user_participant(f.group_id, f.home, %{
          "user_id" => f.user["id"]
        })

      {:ok, user_msg} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "user",
          "participant_id" => user_participant["participant_id"],
          "user_id" => f.user["id"],
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Quick question about lunch"}]
        })

      {:ok, encoded_user_u} =
        ConversationSourceIdentity.encode(f.home, user_msg["message_id"], router_ptp)

      assert {:ok, %{"message_id" => reply_explicit_u_id}} =
               SalixIM.Provider.call_api(router_agent_id, "internal", "internal.send_message", %{
                 "connect_id" => "internal",
                 "params" => %{
                   "conversation_id" => f.home,
                   "request_id" =>
                     "proactive_mixed_explicit_u_#{SystemsRuntime.Proc.unique_integer([:positive])}",
                   "content" => [%{"type" => "text", "text" => "Lunch sounds great!"}]
                 },
                 "tool_context" => %{
                   "activation_source_message_ids" => [encoded_src_1, encoded_user_u],
                   "source_message_ids" => [encoded_user_u]
                 }
               })

      {:ok, reply_explicit_u} =
        SalixIM.Conversations.get_group_conversation_message(
          f.group_id,
          f.home,
          reply_explicit_u_id
        )

      refute Map.has_key?(reply_explicit_u["metadata"] || %{}, "proactive_owner")
      refute Map.has_key?(reply_explicit_u["metadata"] || %{}, "mail_source")
      refute Map.has_key?(reply_explicit_u["metadata"] || %{}, "proactive_pool")

      assert %{status: 404} =
               post_interaction(f.session["token"], f.group_id, f.home, reply_explicit_u_id, %{
                 "action" => "link_opened"
               })

      assert {:ok, %{"message_id" => reply_mixed_no_explicit_id}} =
               SalixIM.Provider.call_api(router_agent_id, "internal", "internal.send_message", %{
                 "connect_id" => "internal",
                 "params" => %{
                   "conversation_id" => f.home,
                   "request_id" =>
                     "proactive_mixed_ambig_#{SystemsRuntime.Proc.unique_integer([:positive])}",
                   "content" => [%{"type" => "text", "text" => "Got both messages."}]
                 },
                 "tool_context" => %{
                   "activation_source_message_ids" => [encoded_src_1, encoded_user_u]
                 }
               })

      {:ok, reply_mixed_no_explicit} =
        SalixIM.Conversations.get_group_conversation_message(
          f.group_id,
          f.home,
          reply_mixed_no_explicit_id
        )

      refute Map.has_key?(reply_mixed_no_explicit["metadata"] || %{}, "proactive_owner")
      refute Map.has_key?(reply_mixed_no_explicit["metadata"] || %{}, "mail_source")
      refute Map.has_key?(reply_mixed_no_explicit["metadata"] || %{}, "proactive_pool")

      assert %{status: 404} =
               post_interaction(
                 f.session["token"],
                 f.group_id,
                 f.home,
                 reply_mixed_no_explicit_id,
                 %{"action" => "link_opened"}
               )
    end

    test "direct_code without unique extracted verification_code still hides plaintext in previews and stays readable after 10 minutes" do
      f = setup_owner_home!()
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      msg_dt = DateTime.add(now, -60, :second)
      msg_ts = DateTime.to_iso8601(msg_dt)
      source_id = "ca_multi_code"
      url = "https://mail.example.com/u/0/#inbox/acme-multi-1"

      Repo.insert!(%MemberSourceState{
        profile_id: f.profile.id,
        source_id: source_id,
        toolkit: "gmail",
        current_keys: ["acme-multi-1"],
        attempted_at: now,
        collected_at: now,
        baseline_at: DateTime.add(now, -3_600, :second)
      })

      # Title has 482910 and body has 482-910 -> extract_unique_code returns :none -> verification_code is nil
      record =
        Repo.insert!(%MemberSourceItem{
          profile_id: f.profile.id,
          source_id: source_id,
          toolkit: "gmail",
          item_key: "acme-multi-1",
          title: "Verification code: 482910",
          excerpt: "Verification code: 482-910",
          url: url,
          relationship: "awaiting_your_reply",
          facts: %{
            "messageTimestamp" => msg_ts,
            "sender" => "Acme Cloud <no-reply@acme.example>"
          },
          provider_ids: %{"messageId" => "acme-multi-1", "threadId" => "acme-multi-1"},
          context: %{"text" => "Verification code: 482-910"},
          fingerprint: "fp-acme-multi-1",
          baseline: false,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now
        })

      item =
        record
        |> ProactiveCheck.view()
        |> Map.merge(%{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "link" => "account",
          "pool" => "code",
          "reason" => "Verification code",
          "assessment" => %{
            "role" => "act",
            "link" => "account",
            "cost" => "Verification code expires shortly",
            "due" => nil,
            "reversible" => true,
            "repeats" => false,
            "code" => true
          }
        })

      {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(f.group_id, f.home)

      assert {:ok, :routed} =
               ProactiveCheck.Delivery.dispose(
                 f.workspace,
                 f.ctx,
                 f.home,
                 f.profile,
                 conv,
                 item,
                 "Your Acme Cloud verification code is 482910.",
                 now_ms,
                 :free,
                 locale: "en-US"
               )

      {:ok, raw_msgs} =
        SalixIM.Conversations.list_group_conversation_messages(f.group_id, f.home)

      code_msg =
        Enum.find(raw_msgs, fn m ->
          m["actor_type"] == "agent" and m["kind"] == "message" and
            get_in(m, ["metadata", "proactive_pool"]) == "code"
        end)

      assert is_map(code_msg)
      [raw_block] = code_msg["content"]
      refute Map.has_key?(raw_block, "verification_code")

      # 1. Persistent push notification preview and thread list root_preview omit plaintext code
      assert {:ok, notif_snap} =
               RouterNotifications.delivery_snapshot(f.user, f.session, f.group_id)

      assert notif_snap["latest_preview"] == "Verification code received"
      refute String.contains?(notif_snap["latest_preview"], "482910")

      {:ok, user_participant} =
        ConversationServer.ensure_group_conversation_user_participant(f.group_id, f.home, %{
          "user_id" => f.user["id"]
        })

      {:ok, _reply} =
        ConversationServer.append_group_conversation_message(f.group_id, f.home, %{
          "kind" => "message",
          "actor_type" => "user",
          "participant_id" => user_participant["participant_id"],
          "user_id" => f.user["id"],
          "reply_to_message_id" => code_msg["message_id"],
          "delivery_filter" => %{"participant_ids" => []},
          "content" => [%{"type" => "text", "text" => "Thanks"}]
        })

      {:ok, threads_page} = RouterThreads.list_threads(f.user, f.session, f.group_id, f.home)

      otp_thread =
        Enum.find(threads_page["data"], &(&1["root_message_id"] == code_msg["message_id"]))

      assert otp_thread["root_preview"] == "Verification code received"
      refute String.contains?(otp_thread["root_preview"], "482910")

      # 2. Reads keep the message as it was sent
      SystemsClock.advance(11 * 60 * 1_000)
      code_msg_id = code_msg["message_id"]

      {:ok, got} = Conversations.get(f.user, f.session, f.group_id, f.home)

      {:ok, thread} =
        RouterThreads.thread_messages(f.user, f.session, f.group_id, f.home, code_msg_id)

      found = Enum.find(got["messages"], &(&1["message_id"] == code_msg_id))
      assert found["content"] == code_msg["content"]
      assert thread["root"]["content"] == code_msg["content"]
      assert String.contains?(raw_block["text"], "482910")
    end
  end
end
