defmodule CommaWeb.ProactiveMorningBriefTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query

  alias Comma.{Accounts, OpenThreads, Recommendations, Repo}
  alias Comma.Data.{MemberSourceItem, MemberSourceState}
  alias CommaWeb.{HomeMail, ProactiveCheck, ProactiveMorningBrief}
  alias SalixIM.{Conversations, ConversationServer, MailInteraction}

  @confirmation_codes [
    single_digits: "Use 1 2 3 4 5 6 to confirm.",
    digit_pairs: "Use 12 34 56 to confirm.",
    formatted_digits: "Use **1 2 3** **4 5 6** to confirm."
  ]
  @brief_codes ~r/PIN: 12 34|PIN 123-4|A7 B9 K2|code: 4829|(?<!\d)482910(?!\d)|A7B9K2|ab12cd|ef34gh|1 2 3[\s*]+4 5 6|1-2-3-4-5-6|12[ -]34[ -]56|\b(?:123456|654321)\b/i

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

  describe "daily review boundaries" do
    setup context do
      {owner, workspace, profile, _, _} = setup_owner_workspace("Etc/UTC")

      sources =
        for id <- ~w(github gmail outlook),
            do: %{"connectionId" => id, "toolkit" => id, "enabled" => true}

      profile = Repo.update!(Ecto.Changeset.change(profile, sources: sources))
      at = Map.get(context, :collected_at, ~U[2026-12-24 10:00:00.000000Z])
      now = DateTime.add(at, 22, :hour)
      ms = DateTime.to_unix(at, :millisecond)

      for id <- ~w(github gmail outlook) do
        Repo.insert!(%MemberSourceState{
          profile_id: profile.id,
          source_id: id,
          toolkit: id,
          current_keys: ~w(one two three),
          attempted_at: at,
          collected_at: at,
          baseline_at: at
        })
      end

      insert = fn source, key, attention ->
        url =
          if source == "gmail",
            do: "https://mail.google.com/mail/u/0/#inbox/abc123",
            else: "https://github.com/acme/repo/issues/#{key}"

        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: source,
          toolkit: source,
          app: source,
          item_key: key,
          fingerprint: key,
          title: "Review the plan",
          url: url,
          first_seen_at: at,
          last_seen_at: at,
          changed_at: at,
          baseline: false,
          facts: %{"from" => "alice@example.com", "occurredAt" => DateTime.to_iso8601(at)},
          attention:
            Map.merge(
              %{
                "decision" => "briefing",
                "role" => "act",
                "outcome" => "quiet",
                "assessment" => %{"link" => "assigned"},
                "at" => ms,
                "reason" => "Review the plan"
              },
              attention
            )
        })
      end

      review = fn profile, conv ->
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          DateTime.to_unix(now, :millisecond),
          now,
          "Etc/UTC"
        )
      end

      home = fn url ->
        %{
          "metadata" => %{
            "mail_interactions" => %{
              "key" => %{
                "owner_id" => profile.user_id,
                "automatic" => true,
                "state" => "active",
                "account_id" => "github",
                "pool" => "ordinary",
                "source_url" => url,
                "subject" => "Review",
                "changed_at" => ms
              }
            }
          }
        }
      end

      thread = fn row ->
        assert {:ok, _} =
                 OpenThreads.upsert_assigned(
                   profile.id,
                   %{
                     "thread_key" => row.item_key,
                     "source_id" => row.source_id,
                     "toolkit" => row.toolkit,
                     "summary" => row.title,
                     "url" => row.url,
                     "due_on" => ~D[2026-12-27]
                   },
                   now: DateTime.add(at, -3600)
                 )

        [thread] = OpenThreads.list(profile.id, now)
        thread
      end

      %{
        profile: profile,
        owner: owner,
        workspace: workspace,
        at: at,
        ms: ms,
        insert: insert,
        review: review,
        home: home,
        thread: thread
      }
    end

    for mode <- [:three, :four, :timeout] do
      @tag :human_brief
      test "a return brief keeps three actions and a meeting (#{mode})", c do
        {:ok, _, ctx, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
        now = DateTime.add(c.at, 22, :hour)
        ms = DateTime.to_unix(now, :millisecond)

        {:ok, conv} = Conversations.get_group_conversation_record(ctx.group_id, home)
        window = %{"until_ms" => ms - 60_000, "from_ms" => ms - 172_800_000}

        metadata =
          Map.put(conv["metadata"] || %{}, "proactive", %{
            c.owner["id"] => %{"quiet_window" => window}
          })

        assert {:ok, _} =
                 ConversationServer.update_group_conversation(ctx.group_id, home, %{
                   "metadata" => metadata
                 })

        reason =
          String.duplicate("details ", 10) <> "deleted in 7 days unless you start Cloud Shell"

        for key <- ~w(one two three), do: c.insert.("github", key, %{"reason" => reason})
        c.insert.("gmail", "one", %{})
        event = c.insert.("outlook", "two", %{"outcome" => "routed"})

        Repo.update!(
          Ecto.Changeset.change(event,
            title: "Planning",
            url: "https://example.org/planning",
            facts: %{
              "start" => "2026-12-25T11:00:00Z",
              "end" => "2026-12-25T12:00:00Z",
              "attendeeCount" => 4,
              "attendeesSummary" => "a@x.com, b@x.com, , zanwei"
            }
          )
        )

        llm = fn [_, input], _ ->
          data = Jason.decode!(input.content)
          assert [meeting] = data["meetingsToday"]
          assert meeting["attendees"] == "zanwei"
          assert Enum.count(data["pendingDecisions"], &(&1["summary"] == reason)) == 3

          actions =
            Enum.take(data["pendingDecisions"], if(unquote(mode) == :three, do: 3, else: 4))

          if unquote(mode) == :timeout,
            do: {:error, :timeout},
            else: {:ok, selected(Enum.map(actions ++ [meeting], & &1["id"]))}
        end

        c = Map.merge(c, %{now: now, home: home})
        assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
        brief = posted_brief(c)
        text = hd(brief["content"])["text"]
        assert length(brief["metadata"]["proactive_router_context"]["items"]) == 4
        assert text =~ "https://example.org/planning"
        refute text =~ ", ,"

        if unquote(mode) == :timeout,
          do: assert(text =~ "Welcome back"),
          else: assert(text =~ "Before lunch:")
      end
    end

    @tag collected_at: ~U[2026-12-29 10:00:00.000000Z]
    test "the Home brief keeps an expiring service, a meeting and a direct request without closing omitted guidance",
         c do
      {:ok, _, _, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
      now = DateTime.add(c.at, 22, :hour)

      mail = fn key, title, sender, reason ->
        row = c.insert.("gmail", key, %{"reason" => reason})

        Repo.update!(
          Ecto.Changeset.change(row,
            url: String.pad_trailing(row.url <> key, 320, "a"),
            title: title,
            facts: Map.put(row.facts, "sender", sender)
          )
        )
      end

      guide = mail.("one", "以下介绍了向我们发送文件的方法。", "Support", "")

      thread =
        Repo.update!(Ecto.Changeset.change(c.thread.(guide), due_on: DateTime.to_date(now)))

      renewal = mail.("two", "你的订阅即将到期", "云笺 <team@example.org>", "订阅今天到期。请确认是否续费。")

      reply =
        mail.("three", "Re: motion-space/hanmo — Video export", nil, "请在今天提交导出文件并确认是否保留透明背景。")

      reply =
        Repo.update!(
          Ecto.Changeset.change(reply,
            facts: Map.put(reply.facts, "from", "Kai <kai@example.org>")
          )
        )

      meeting = c.insert.("outlook", "one", %{"outcome" => "routed"})

      event =
        Repo.update!(
          Ecto.Changeset.change(meeting,
            url: String.pad_trailing("https://calendar.google.com/event?eid=", 310, "b"),
            title: "Technical Design Review for Video Export Pipeline",
            facts: %{
              "start" => "2026-12-30T11:00:00Z",
              "end" => "2026-12-30T12:00:00Z",
              "attendeeCount" => 2,
              "attendeesSummary" => "Lin、Kai"
            }
          )
        )

      llm = fn [_, user], _ ->
        ledger = Jason.decode!(user.content)
        actions = Map.new(ledger["pendingDecisions"], &{&1["url"], &1})
        assert actions[guide.url]["title"] == guide.title
        assert actions[reply.url]["counterpart"] == "Kai"
        refute user.content =~ "@example.org"
        assert [meeting] = ledger["meetingsToday"]
        ids = [actions[renewal.url]["id"], meeting["id"], actions[reply.url]["id"]]

        {:ok,
         draft(
           [
             {hd(ids), "[订阅](item:#{hd(ids)})今天到期，你还打算续吗？"},
             {meeting["id"], "11 点有两个人参加[视频导出方案评审](item:#{meeting["id"]})。"},
             {List.last(ids), "[导出文件](item:#{List.last(ids)})要留透明背景吗？"}
           ],
           "早，有三件事。"
         )}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.deliver(
                 c.workspace,
                 c.profile,
                 %{id: "daily", trigger: "schedule"},
                 "zh-CN",
                 now: now,
                 llm_fn: llm
               )

      brief = posted_brief(%{workspace: c.workspace, home: home})
      text = hd(brief["content"])["text"]
      assert String.length(text) > 900 and visible_length(text) < 900
      assert text =~ "- [订阅](#{renewal.url})今天到期，你还打算续吗？"
      assert text =~ "- 11 点有两个人参加[视频导出方案评审](#{event.url})"
      assert text =~ "- [导出文件](#{reply.url})要留透明背景吗？"
      refute text =~ guide.title
      assert Repo.reload!(thread).status == "open"
      assert [] == brief["metadata"]["proactive_router_context"]["open_threads"]
      items = brief["metadata"]["proactive_router_context"]["items"]
      assert Enum.map(items, & &1["url"]) == [renewal.url, event.url, reply.url]

      assert Enum.map(Regex.scan(~r/\]\(([^)]+)\)/, text), &List.last/1) ==
               Enum.map(items, & &1["url"])
    end

    for mode <- [:selected, :timeout],
        {kind, reason} <-
          [
            paired_code: "Code: 12-34-56",
            grouped_pin: "PIN: 12 34",
            split_pin: "PIN 123-4",
            grouped_mixed: "PIN: A7 B9 K2",
            pin: "Use PIN 482910",
            spaced: "OTP: 1 2 3 4 5 6",
            repeated_space: "OTP: 1 2 3  4 5 6",
            mixed_space: "OTP: 1 2 3 \t4 5 6",
            stripped_link: "OTP: 123<https://example.org>456",
            lowercase: "OTP: ab12cd. OTP: ef34gh.",
            mixed_case: "OTP: Ab12Cd. OTP: Ef34Gh.",
            code_prefix: "Code: Ab12Cd. Code: Ef34Gh.",
            code_suffix: "Ab12Cd is your code. Ef34Gh is your code.",
            confirmation: "Use ab12cd to confirm. Use ef34gh to confirm.",
            numeric: "Use 123456 to confirm. Use 654321 to confirm.",
            markdown: "OTP: **1 2 3** **4 5 6**"
          ] ++ @confirmation_codes do
      test "optional codes stay out of the ledger and Home on #{mode} (#{kind})", c do
        {:ok, _, _, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
        c = Map.merge(c, %{home: home, now: DateTime.add(c.at, 22, :hour)})
        action = c.insert.("gmail", "one", %{"reason" => unquote(reason)})
        update = c.insert.("gmail", "two", %{"assessment" => %{"scope_brief_only" => true}})
        sender = ~s("OTP: AB12CD" <n@example.org>)

        for row <- [action, update] do
          Repo.update!(
            Ecto.Changeset.change(row,
              facts: Map.put(row.facts, "sender", sender),
              url: row.url <> row.item_key
            )
          )
        end

        other = c.insert.("github", "three", %{"reason" => "Code: 1-2-3-4-5-6"})
        urls = [action.url <> "one", other.url, update.url <> "two"]

        llm = fn [_, user], _ ->
          refute user.content =~ @brief_codes
          data = Jason.decode!(user.content)
          rows = data["pendingDecisions"] ++ data["rolledIntoBrief"]
          assert Enum.sort(Enum.map(rows, & &1["url"])) == Enum.sort(urls)

          case unquote(mode) do
            :selected -> {:ok, selected(Enum.map(rows, & &1["id"]))}
            :timeout -> {:error, :timeout}
          end
        end

        assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
        brief = posted_brief(c)
        text = hd(brief["content"])["text"]
        router = brief["metadata"]["proactive_router_context"]
        refute text =~ @brief_codes
        refute Jason.encode!(router) =~ @brief_codes
        assert Enum.sort(Enum.map(router["items"], & &1["url"])) == Enum.sort(urls)

        for {item, n} <- Enum.with_index(router["items"], 1) do
          assert item["number"] == n
          assert text =~ "[Review the plan](#{item["url"]})"
        end
      end
    end

    @tag :human_brief
    test "long Chinese summaries keep all 240 graphemes after punctuation", c do
      home = c.home.("https://example.org/notice")

      for prefix <- ["", "提醒："] do
        reason = prefix <> String.duplicate("请查收", 90)

        conv =
          put_in(home, ["metadata", "mail_interactions", "key", "decision"], %{"reason" => reason})

        assert [item] = c.review.(c.profile, conv).pending_decisions
        assert item["summary"] == String.slice(reason, 0, 240)
      end
    end

    @tag :human_brief
    test "plain login notices retain the account, date, location and IP", c do
      reason = "账号 alpha17 于 2026-12-29 22:03:43 从东京新 IP 192.0.2.18 登录，尚未确认。"
      home = c.home.("https://example.org/login")
      path = ["metadata", "mail_interactions", "key"]

      conv =
        home
        |> put_in(path ++ ["subject"], "New login")
        |> put_in(path ++ ["decision"], %{"reason" => reason})

      assert [%{"summary" => ^reason}] = c.review.(c.profile, conv).pending_decisions
    end

    @tag :human_brief
    test "login codes in raw decisions cannot authorize a source or leak into fallback", c do
      {:ok, _, _, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
      c = Map.merge(c, %{home: home, now: DateTime.add(c.at, 22, :hour)})
      secret = c.insert.("github", "one", %{"reason" => "Use code A7B9K2 to sign in."})
      short = c.insert.("github", "three", %{"reason" => "code: 4829"})
      control = c.insert.("github", "two", %{"reason" => "2026 code review for #9805"})

      llm = fn [_, input], _ ->
        refute input.content =~ @brief_codes
        assert [%{"url" => url}] = Jason.decode!(input.content)["pendingDecisions"]
        assert url == control.url
        {:error, :timeout}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      assert hd(brief["content"])["text"] =~ "2026 code review for #9805"
      refute Jason.encode!(brief) =~ @brief_codes
      refute hd(brief["content"])["text"] =~ short.url
      refute hd(brief["content"])["text"] =~ secret.url
    end

    test "version names survive in quiet actions, safe reasons and meetings", c do
      {:ok, _, _, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
      c = Map.merge(c, %{home: home, now: DateTime.add(c.at, 22, :hour)})

      reason =
        "Schedule a code review for the React19 and Node22 security patch. Verify sha256 hash"

      row = c.insert.("github", "one", %{"reason" => reason})
      Repo.update!(Ecto.Changeset.change(row, title: "React18 / React19"))
      meeting = c.insert.("outlook", "two", %{"outcome" => "routed"})

      Repo.update!(
        Ecto.Changeset.change(meeting,
          title: "Code review for React18 / React19",
          facts: %{
            "start" => "2026-12-25T11:00:00Z",
            "end" => "2026-12-25T12:00:00Z",
            "attendeeCount" => 2
          }
        )
      )

      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      assert text =~ "[React18 / React19](#{row.url}) — #{reason}"
      assert text =~ "11:00 [Code review for React18 / React19](#{meeting.url})"
      assert length(brief["metadata"]["proactive_router_context"]["items"]) == 2
    end

    test "an active Home decision keeps its heading when only the reason contains a code", c do
      url = "https://example.org/approval"
      entry = ["metadata", "mail_interactions", "key"]

      for {heading, reason} <- [
            {"Verify account", "PIN: 12 34"},
            {"Verify account", "PIN 123-4"},
            {"Verify account", "code: 4829"},
            {"Verify account", "Use 123456 today."},
            {"Verify account", "Use 1-2-3-4-5-6 today."},
            {"Verify account", "Use AB12CD today."},
            {"OTP settings", "Use ab12cd today."},
            {"Código", "Use Ab12Cd today."},
            {"認証コード", "Use Ab12Cd today."},
            {"인증번호", "Use Ab12Cd today."},
            {"인증코드", "Use Ab12Cd today."}
          ] do
        home = put_in(c.home.(url), entry ++ ["subject"], heading)
        conv = put_in(home, entry ++ ["decision"], %{"reason" => reason})
        assert [item] = c.review.(c.profile, conv).pending_decisions
        assert %{"title" => ^heading, "url" => ^url, "summary" => ""} = item
      end
    end

    test "a rejected code point cannot return through the decision reason", c do
      row = c.insert.("gmail", "one", %{"reason" => "OTP: AB12CD. OTP: EF34GH."})
      {:ok, _, _, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
      c = Map.merge(c, %{home: home, now: DateTime.add(c.at, 22, :hour)})

      llm = fn [_, user], _ ->
        [action] = Jason.decode!(user.content)["pendingDecisions"]
        refute user.content =~ ~r/AB12CD|EF34GH/

        {:ok, draft([{action["id"], "[Verify](item:#{action["id"]}) OTP: AB12CD."}])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      assert hd(brief["content"])["text"] =~ row.title
      refute inspect(brief["metadata"]["proactive_router_context"]) =~ ~r/AB12CD|EF34GH/
      refute hd(brief["content"])["text"] =~ ~r/AB12CD|EF34GH/
    end

    test "dismissed URLs including a prior location stay out of daily review", c do
      row = c.insert.("github", "one", %{})
      old = "https://github.com/acme/old/issues/1"
      Repo.update!(Ecto.Changeset.change(row, provider_ids: %{"_prior_urls" => [old]}))
      assert [_] = c.review.(c.profile, %{}).pending_decisions
      assert {:ok, _} = Recommendations.dismiss(c.owner, %{}, c.workspace["id"], "github", old)

      assert %{pending_decisions: [], recent_activity: []} =
               c.review.(Repo.reload!(c.profile), %{})
    end

    test "a handled source hides the current version but permits a new one", c do
      row = c.insert.("github", "one", %{})

      assert {:ok, _} =
               Recommendations.dismiss(c.owner, %{}, c.workspace["id"], "github", row.url,
                 reason: "handled"
               )

      profile = Repo.reload!(c.profile)
      [{key, entry}] = Map.to_list(profile.dismissed_items)
      profile = %{profile | dismissed_items: %{key => %{entry | "at" => c.ms}}}
      assert c.review.(profile, %{}).pending_decisions == []
      Repo.update!(Ecto.Changeset.change(row, changed_at: DateTime.add(c.at, 7200)))
      assert [_] = c.review.(profile, %{}).pending_decisions
    end

    test "a manual correction covers earlier evidence but allows a newer version", c do
      row = c.insert.("github", "one", %{})
      thread = c.thread.(row)

      Repo.update!(
        Ecto.Changeset.change(thread, status: "dismissed", corrected_at: DateTime.add(c.at, 3600))
      )

      assert c.review.(c.profile, %{}).pending_decisions == []
      noon = DateTime.add(c.at, 7200)

      Repo.update!(
        Ecto.Changeset.change(row,
          changed_at: noon,
          facts: %{"occurredAt" => DateTime.to_iso8601(noon)}
        )
      )

      assert [_] = c.review.(c.profile, %{}).pending_decisions
    end

    test "handling a version hides only its assignment until a newer version arrives", c do
      row = c.insert.("github", "one", %{"decision" => "signal"})
      thread = c.thread.(row)
      assert [_] = c.review.(c.profile, %{}).open_threads

      assert {:ok, _} =
               Recommendations.dismiss(c.owner, %{}, c.workspace["id"], "github", row.url,
                 reason: "handled"
               )

      profile = Repo.reload!(c.profile)
      [{key, entry}] = Map.to_list(profile.dismissed_items)
      profile = %{profile | dismissed_items: %{key => %{entry | "at" => c.ms}}}
      assert %{open_threads: [], review_open_threads: []} = c.review.(profile, %{})
      assert Repo.reload!(thread).status == "open"

      for kind <- ~w(promised blocked) do
        Repo.update!(Ecto.Changeset.change(Repo.reload!(thread), kind: kind))
        assert [%{"kind" => ^kind}] = c.review.(profile, %{}).open_threads
      end

      Repo.update!(Ecto.Changeset.change(Repo.reload!(thread), kind: "assigned"))
      Repo.update!(Ecto.Changeset.change(row, changed_at: DateTime.add(c.at, 7200)))
      assert %{open_threads: [_], review_open_threads: [_]} = c.review.(profile, %{})
    end

    test "a muted sender stays hidden after a message relocates even if another row reuses its URL",
         c do
      row = c.insert.("gmail", "one", %{"decision" => "signal"})
      thread = c.thread.(row)
      other = c.insert.("gmail", "two", %{"decision" => "signal"})
      Repo.update!(Ecto.Changeset.change(other, facts: %{"from" => "bob@example.com"}))
      rules = %{"mail_sender:alice@example.com" => %{"mode" => "muted"}}
      conv = %{"metadata" => %{"proactive" => %{c.profile.user_id => %{"scope_rules" => rules}}}}

      for field <- [:provider_ids, :facts] do
        attrs = %{url: row.url <> "-new", facts: row.facts, provider_ids: %{}}
        attrs = put_in(attrs, [field, "_prior_urls"], [row.url])
        Repo.update!(Ecto.Changeset.change(Repo.reload!(row), attrs))
        assert [_] = c.review.(c.profile, %{}).open_threads
        assert %{open_threads: [], review_open_threads: []} = c.review.(c.profile, conv)
        assert Repo.reload!(thread).status == "open"
      end
    end

    test "a muted sender cannot reappear through an assigned thread", c do
      row = c.insert.("gmail", "one", %{"due_at" => c.ms + 3 * 86_400_000})
      thread = c.thread.(row)
      assert [_] = c.review.(c.profile, %{}).pending_decisions
      rules = %{"mail_sender:alice@example.com" => %{"mode" => "muted"}}
      conv = %{"metadata" => %{"proactive" => %{c.profile.user_id => %{"scope_rules" => rules}}}}
      sections = c.review.(c.profile, conv)

      for key <-
            ~w(open_threads review_open_threads pending_decisions brief_only_items recent_activity)a do
        assert sections[key] == []
      end

      assert Repo.reload!(thread).status == "open"
    end

    @tag :human_brief
    test "a changed thread invalidates prose even when only its shared decision was selected",
         c do
      row = c.insert.("github", "one", %{})
      thread = c.thread.(row)
      Repo.update!(Ecto.Changeset.change(thread, quote: "Send the draft"))
      {:ok, _, _, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
      c = Map.merge(c, %{home: home, now: DateTime.add(c.at, 22, :hour)})

      llm = fn [_, user], _ ->
        ledger = Jason.decode!(user.content)
        assert [%{"quote" => "Send the draft"}] = ledger["openThreads"]
        assert [%{"id" => id}] = ledger["pendingDecisions"]
        Repo.update!(Ecto.Changeset.change(thread, quote: "Wait for approval"))

        {:ok, draft([{id, "Send [the draft](item:#{id}) today."}])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      refute text =~ "the draft"
      assert length(String.split(text, row.url)) == 2

      assert [%{"number" => 1, "kind" => "act", "id" => "pending_decisions-1", "url" => url}] =
               brief["metadata"]["proactive_router_context"]["items"]

      assert url == row.url
    end

    for {state, show, expected} <- [
          {:unchanged, [:meeting, :thread], [:meeting, :action]},
          {:unchanged, [:meeting, :thread, :action], [:meeting, :action]},
          {:closed, [:meeting, :thread], [:meeting]},
          {:closed, [:thread], []},
          {:closed, [:thread, :action], [:action]},
          {:changed, [:meeting, :thread], [:meeting]},
          {:other_source, [:meeting, :thread], [:meeting]}
        ] do
      @tag :slice3a_end
      @tag :linked_selection
      @tag thread_state: state
      test "selection #{inspect(show)} with a shared-link thread (#{state})",
           %{thread_state: state} = c do
        row = c.insert.("github", "one", %{})

        original =
          if state == :other_source,
            do: c.insert.("outlook", "one", %{"outcome" => "routed"}),
            else: row

        thread = c.thread.(original)
        update = c.insert.("github", "two", %{"decision" => "signal"})
        confirmation = DateTime.to_iso8601(DateTime.add(c.at, -1800))

        Repo.update!(
          Ecto.Changeset.change(update,
            title: "Review completed",
            facts: %{"occurredAt" => confirmation}
          )
        )

        meeting = c.insert.("outlook", "three", %{"outcome" => "routed"})

        Repo.update!(
          Ecto.Changeset.change(meeting,
            facts: %{
              "start" => "2026-12-25T09:00:00Z",
              "end" => "2026-12-25T10:00:00Z",
              "attendeeCount" => 2
            }
          )
        )

        {:ok, _, _, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
        c = Map.merge(c, %{home: home, now: DateTime.add(c.at, 22, :hour)})

        llm = fn [_, user], _ ->
          ledger = Jason.decode!(user.content)
          [action] = ledger["pendingDecisions"]
          [event] = ledger["meetingsToday"]
          assert [original] = ledger["openThreads"]
          assert original["id"] == thread.id
          assert Enum.any?(ledger["rolledIntoBrief"], &(&1["url"] == update.url))
          ids = %{meeting: event["id"], thread: thread.id, action: action["id"]}

          if state == :changed,
            do: Repo.update!(Ecto.Changeset.change(thread, quote: "Revised request"))

          closes =
            if state == :closed,
              do: [%{"id" => thread.id, "evidence_url" => update.url}],
              else: []

          {:ok,
           Map.put(selected(Enum.map(unquote(show), &Map.fetch!(ids, &1))), "closes", closes)}
        end

        result = deliver_review(c, llm_fn: llm)
        if state == :closed, do: assert(Repo.reload!(thread).status == "resolved")

        if unquote(expected) == [] do
          assert {:ok, :empty} = result

          {:ok, messages} =
            Conversations.list_group_conversation_messages(c.workspace["default_group_id"], home)

          refute Enum.any?(messages, &get_in(&1, ["metadata", "proactive_morning_brief"]))
        else
          assert {:ok, :delivered} = result
          brief = posted_brief(c)
          items = brief["metadata"]["proactive_router_context"]["items"]
          urls = %{meeting: meeting.url, action: row.url}
          expected = Enum.map(unquote(expected), &Map.fetch!(urls, &1))
          assert Enum.map(items, & &1["url"]) == expected
          if row.url in expected, do: assert(List.last(items)["kind"] == "act")

          assert Enum.map(
                   Regex.scan(~r/\]\(([^)]+)\)/, hd(brief["content"])["text"]),
                   &List.last/1
                 ) == expected
        end
      end
    end

    for kind <- ~w(act home_active), via <- [:decision, :thread], valid <- [true, false] do
      @tag :human_brief
      @tag :linked_coverage
      test "linked #{kind} via #{via} with valid sentence #{valid} on delivery and retry", c do
        {:ok, _, ctx, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
        c = Map.merge(c, %{home: home, ctx: ctx, now: DateTime.add(c.at, 22, :hour)})
        row = c.insert.("github", "one", %{})

        thread =
          Repo.update!(
            Ecto.Changeset.change(c.thread.(row),
              due_on: ~D[2026-12-25],
              evidence_at: c.at,
              next_recheck_at: c.at
            )
          )

        if unquote(kind) == "home_active",
          do: present_decision!(c, "one", row.url, true, "github")

        # This requested but unshown thread shares only the URL.
        assert {:ok, :ok} =
                 OpenThreads.upsert_assigned(
                   c.profile.id,
                   %{
                     source_id: "outlook",
                     toolkit: "outlook",
                     thread_key: "other",
                     summary: "Another review",
                     url: row.url,
                     due_on: thread.due_on
                   },
                   now: c.at
                 )

        other = Repo.get_by!(Comma.Data.OpenThread, profile_id: c.profile.id, thread_key: "other")

        meeting = c.insert.("outlook", "three", %{"outcome" => "routed"})

        Repo.update!(
          Ecto.Changeset.change(meeting,
            facts: %{
              "start" => "2026-12-25T09:00:00Z",
              "end" => "2026-12-25T10:00:00Z",
              "attendeeCount" => 2
            }
          )
        )

        llm = fn [_, user], _ ->
          ledger = Jason.decode!(user.content)
          assert [decision] = ledger["pendingDecisions"]
          assert decision["kind"] == unquote(kind)
          assert [event] = ledger["meetingsToday"]

          assert Enum.sort(Enum.map(ledger["openThreads"], & &1["id"])) ==
                   Enum.sort([thread.id, other.id])

          id = if unquote(via) == :thread, do: thread.id, else: decision["id"]
          sentence = if unquote(valid), do: "Check [the plan](item:#{id})."

          {:ok,
           draft(
             [
               {id, sentence},
               {other.id, nil},
               {event["id"], "Join [planning](item:#{event["id"]}) at nine."}
             ],
             "This morning."
           )}
        end

        assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
        versions = if unquote(valid), do: [OpenThreads.review_version(thread)], else: []
        due = if unquote(valid), do: ~U[2026-12-26 00:00:00.000000Z], else: thread.next_recheck_at
        urls = if unquote(valid), do: [row.url, meeting.url], else: [meeting.url]

        for retry <- [false, true] do
          if retry do
            Repo.update!(Ecto.Changeset.change(Repo.reload!(thread), next_recheck_at: c.at))
            assert {:ok, :already_delivered} = deliver_review(c, use_llm: false)
          end

          metadata = posted_brief(c)["metadata"]
          items = metadata["proactive_router_context"]["items"]
          assert Enum.map(items, & &1["url"]) == urls
          if unquote(valid), do: assert(hd(items)["kind"] == unquote(kind))
          assert metadata["proactive_thread_versions"] == versions
          assert %{status: "open", next_recheck_at: ^due} = Repo.reload!(thread)
          assert Repo.reload!(other).status == "open"
          assert Repo.reload!(other).next_recheck_at == other.next_recheck_at
        end
      end
    end

    for scenario <- [:brief_first, :reminder_first, :full_coverage] do
      @tag :slice3a_end
      test "coverage for a linked action beyond twelve promises (#{scenario})", c do
        row = c.insert.("github", "one", %{})

        t =
          Repo.update!(
            Ecto.Changeset.change(c.thread.(row), due_on: ~D[2026-12-25], evidence_at: c.at)
          )

        version = OpenThreads.review_version(t)
        id = "due:2026-12-25:" <> version

        promises =
          for i <- 1..12,
              do: %{
                "thread_key" => "promise-#{i}",
                "due_on" => if(unquote(scenario) == :full_coverage, do: ~D[2026-12-25]),
                "kind" => "promised",
                "status" => "open",
                "summary" => "Ship #{i}",
                "url" => "https://example.org/#{i}",
                "evidence_at" => c.at
              }

        assert {:ok, _} =
                 OpenThreads.record(c.profile.id, "github", "github", promises, now: c.at)

        group = c.workspace["default_group_id"]
        {:ok, _, ctx, home} = HomeMail.context(c.owner, %{}, group)
        c = Map.merge(c, %{home: home, now: DateTime.add(c.at, 22, :hour)})

        llm = fn [_, user], _ ->
          ledger = Jason.decode!(user.content)
          assert length(ledger["openThreads"]) == 12
          refute Enum.any?(ledger["openThreads"], &(&1["id"] == t.id))
          [action] = ledger["pendingDecisions"]

          others =
            if unquote(scenario) == :full_coverage,
              do: Enum.map(ledger["openThreads"], & &1["id"]),
              else: []

          {:ok, selected([action["id"] | others])}
        end

        if unquote(scenario) == :reminder_first do
          assert {:ok, _} =
                   ConversationServer.append_group_conversation_agent_message(
                     group,
                     home,
                     ctx.agent_id,
                     %{
                       "client_request_id" => "proactive-direct:" <> id,
                       "content" => [%{"type" => "text", "text" => t.summary}],
                       "metadata" => %{
                         "proactive_owner" => c.profile.user_id,
                         "proactive_due_thread" => id
                       }
                     }
                   )
        end

        assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
        brief = posted_brief(c)
        items = brief["metadata"]["proactive_router_context"]["items"]

        case unquote(scenario) do
          :full_coverage ->
            assert length(items) == 5
            assert hd(items)["url"] == row.url
            versions = brief["metadata"]["proactive_thread_versions"]
            assert length(versions) == 5
            assert version in versions

            by_id =
              Map.new(
                OpenThreads.list(c.profile.id, c.now),
                &{&1.id, OpenThreads.review_version(&1)}
              )

            assert versions == [
                     version | Enum.map(tl(items), &Map.fetch!(by_id, &1["id"]))
                   ]

            assert Enum.all?(tl(versions), &(&1 in Map.values(by_id)))

          :brief_first ->
            assert [^version] = brief["metadata"]["proactive_thread_versions"]
            assert Enum.map(items, & &1["url"]) == [row.url]

            assert {:error, :withdrawn} =
                     ConversationServer.mail_interaction(
                       group,
                       home,
                       c.profile.user_id,
                       ctx.agent_id,
                       %{
                         "action" => "present",
                         "automatic" => true,
                         "account_id" => "github",
                         "key" => MailInteraction.key("github", "one"),
                         "thread_id" => "one",
                         "message_id" => id,
                         "request_id" => id,
                         "subject" => t.summary,
                         "source_url" => t.url,
                         "pool" => "ordinary"
                       }
                     )

          :reminder_first ->
            refute Enum.any?(items, &(&1["url"] == row.url))
        end
      end
    end

    @tag :slice3a_end
    test "a visible action cannot commit a stale deadline binding", c do
      row = c.insert.("github", "one", %{})

      thread =
        Repo.update!(
          Ecto.Changeset.change(c.thread.(row), due_on: ~D[2026-12-25], evidence_at: c.at)
        )

      change =
        on_second_check(fn ->
          Repo.update!(Ecto.Changeset.change(thread, quote: "Revised request"))
        end)

      c = Map.put(c, :now, DateTime.add(c.at, 22, :hour))
      assert {:ok, :skipped} = deliver_review(c, use_llm: false, automatic_fn: change)
    end

    @tag :slice3a_fix
    test "an Outlook reply cannot restore withdrawn mail or cancel its independent deadline", c do
      mail = %{
        "toolkit" => "outlook",
        "item_key" => "archive",
        "title" => "Review",
        "url" => "https://outlook.office.com/mail/archive",
        "facts" => %{"messageTimestamp" => DateTime.to_iso8601(c.at), "sender" => "a@example.org"},
        "provider_ids" => %{"threadId" => "review"}
      }

      collect = fn items, n ->
        source = %{
          "toolkit" => "outlook",
          "items" => items,
          "bound" => %{"truncated" => n > 2},
          "answered_threads" => if(n == 3, do: %{"review" => (c.ms + 2000) * 1000}, else: %{})
        }

        assert {:ok, _} =
                 Comma.MemberSourceItems.record(
                   c.profile.id,
                   %{collected: %{"outlook" => source}},
                   ~w(outlook gmail github),
                   DateTime.add(c.at, n)
                 )
      end

      collect.([mail], 1)
      row = Repo.get_by!(MemberSourceItem, profile_id: c.profile.id, item_key: "archive")
      due = SystemsClock.system_time(:millisecond) - 1

      attention = %{
        "decision" => "briefing",
        "role" => "act",
        "outcome" => "quiet",
        "at" => c.ms,
        "assessment" => %{"link" => "assigned"},
        "due_at" => due
      }

      assert 1 = Comma.MemberSourceItems.settle_if_pending([row], attention)
      assert [_] = c.review.(c.profile, %{}).pending_decisions
      collect.([], 2)
      assert Repo.reload!(row).attention["quiet_hold_until"] == 0

      for {items, n} <- [{[], 3}, {[mail], 4}, {[], 5}] do
        collect.(items, n)
        assert c.review.(c.profile, %{}).pending_decisions == []
        assert %{"quiet_hold_until" => 0, "due_at" => ^due} = Repo.reload!(row).attention
        assert [pending] = Comma.MemberSourceItems.pending(c.profile.id, 4)
        assert pending.id == row.id
      end
    end

    @tag :slice3a_fix
    test "a due reminder covers only its account and version of a quiet action", c do
      row = c.insert.("github", "one", %{})

      thread =
        Repo.update!(
          Ecto.Changeset.change(c.thread.(row), due_on: ~D[2026-12-25], evidence_at: c.at)
        )

      conv =
        put_in(
          c.home.(row.url),
          ["metadata", "mail_interactions", "key", "message_id"],
          "due:2026-12-25:" <> OpenThreads.review_version(thread)
        )

      assert c.review.(c.profile, conv).pending_decisions == []
      other = c.insert.("gmail", "two", %{})
      Repo.update!(Ecto.Changeset.change(other, url: row.url))
      assert [%{"source_id" => "gmail"}] = c.review.(c.profile, conv).pending_decisions
      Repo.delete!(other)
      Repo.update!(Ecto.Changeset.change(row, changed_at: DateTime.add(c.at, 1)))
      assert [%{"source_id" => "github"}] = c.review.(c.profile, conv).pending_decisions
      Repo.update!(Ecto.Changeset.change(Repo.reload!(row), changed_at: c.at))
      Repo.update!(Ecto.Changeset.change(thread, quote: "Revised request"))
      assert [%{"source_id" => "github"}] = c.review.(c.profile, conv).pending_decisions
    end

    @tag :slice3a_fix
    test "a due delivery at the final check removes the matching quiet action", c do
      row = c.insert.("github", "one", %{})

      thread =
        Repo.update!(
          Ecto.Changeset.change(c.thread.(row), due_on: ~D[2026-12-25], evidence_at: c.at)
        )

      {:ok, _, ctx, home} = HomeMail.context(c.owner, %{}, c.workspace["default_group_id"])
      c = Map.merge(c, %{ctx: ctx, home: home, now: DateTime.add(c.at, 22, :hour)})

      check =
        on_second_check(fn ->
          present_decision!(
            c,
            "due",
            row.url,
            true,
            "github",
            "due:2026-12-25:" <> OpenThreads.review_version(thread)
          )
        end)

      assert {:ok, :empty} = deliver_review(c, use_llm: false, automatic_fn: check)
    end

    @tag :slice3a
    test "a later truncated read cannot restore an archived action until the message returns",
         c do
      collect = fn items, truncated, seconds ->
        source = %{
          "toolkit" => "gmail",
          "app" => "Gmail",
          "bound" => %{"truncated" => truncated},
          "items" => items
        }

        assert {:ok, _} =
                 Comma.MemberSourceItems.record(
                   c.profile.id,
                   %{collected: %{"gmail" => source}},
                   ~w(gmail github),
                   DateTime.add(c.at, seconds)
                 )
      end

      mail = %{
        "toolkit" => "gmail",
        "item_key" => "archived",
        "app" => "Gmail",
        "title" => "Review the plan",
        "url" => "https://mail.google.com/mail/u/0/#inbox/abc123",
        "facts" => %{"from" => "alice@example.com"},
        "relationship" => "unread_in_inbox"
      }

      collect.([mail], false, 1)
      row = Repo.get_by!(MemberSourceItem, profile_id: c.profile.id, item_key: "archived")

      attention = %{
        "decision" => "briefing",
        "role" => "act",
        "outcome" => "quiet",
        "at" => c.ms + 1000,
        "assessment" => %{"link" => "assigned"},
        "due_at" => c.ms + 86_400_000
      }

      Repo.update!(Ecto.Changeset.change(row, attention: attention))
      collect.([], true, 2)
      assert [%{"url" => url}] = c.review.(c.profile, %{}).pending_decisions
      assert url == row.url
      collect.([], false, 3)
      assert c.review.(c.profile, %{}).pending_decisions == []
      assert Repo.reload!(row).attention["quiet_hold_until"] == 0
      assert 1 = Comma.MemberSourceItems.settle_if_pending([row], attention)
      collect.([], true, 4)
      assert c.review.(c.profile, %{}).pending_decisions == []
      assert Repo.reload!(row).attention["due_at"] == attention["due_at"]
      collect.([mail], true, 5)
      assert [%{"url" => ^url}] = c.review.(c.profile, %{}).pending_decisions
      collect.([], true, 6)
      assert [%{"url" => ^url}] = c.review.(c.profile, %{}).pending_decisions
    end

    @tag :daily_list
    test "a current quiet action outlives the window for signals and brief-only items", c do
      old = c.ms - 3 * 3_600_000
      keep = c.insert.("github", "one", %{"at" => old})
      c.insert.("github", "two", %{"at" => old, "decision" => "signal"})
      c.insert.("github", "three", %{"at" => old, "assessment" => %{"scope_brief_only" => true}})
      assert %{pending_decisions: [item], brief_only_items: []} = c.review.(c.profile, %{})
      assert item["url"] == keep.url
    end

    @tag :daily_list
    test "only recently seen off-page actions from healthy sources can return", c do
      keep = c.insert.("github", "off", %{})
      c.insert.("github", "signal", %{"decision" => "signal"})

      c.insert.("github", "muted", %{
        "assessment" => %{"link" => "assigned", "quiet_reason" => "portrait_muted"}
      })

      c.insert.("github", "withdrawn", %{"quiet_hold_until" => 0})
      c.insert.("github", "held", %{"outcome" => "deferred"})
      c.insert.("github", "done", %{"outcome" => "routed"})
      old = c.insert.("github", "old", %{})
      Repo.update!(Ecto.Changeset.change(old, last_seen_at: DateTime.add(c.at, -7201)))
      assert %{pending_decisions: [item], brief_only_items: []} = c.review.(c.profile, %{})
      assert item["url"] == keep.url

      state = Repo.get_by!(MemberSourceState, profile_id: c.profile.id, source_id: "github")

      Repo.update!(
        Ecto.Changeset.change(state,
          failure: %{"error" => "offline"},
          attempted_at: DateTime.add(c.at, 1)
        )
      )

      assert c.review.(c.profile, %{}).pending_decisions == []
    end

    @tag :daily_list
    test "a changed off-page version cannot use the old decision", c do
      row = c.insert.("github", "off", %{})

      llm = fn [_, user], _ ->
        assert [%{"url" => url} = item] = Jason.decode!(user.content)["pendingDecisions"]
        assert url == row.url
        SystemsRuntime.Proc.send(self(), :reviewed_off_page)
        Repo.update!(Ecto.Changeset.change(row, fingerprint: "v2"))
        {:ok, selected([item["id"]])}
      end

      assert {:ok, :empty} =
               deliver_review(Map.put(c, :now, DateTime.add(c.at, 22, :hour)), llm_fn: llm)

      assert_received :reviewed_off_page
    end

    @tag :daily_list
    test "the last permission check cannot publish a superseded off-page action", c do
      row = c.insert.("github", "off", %{})

      change =
        on_second_check(fn -> Repo.update!(Ecto.Changeset.change(row, fingerprint: "new")) end)

      c = Map.put(c, :now, DateTime.add(c.at, 22, :hour))
      assert {:ok, :skipped} = deliver_review(c, use_llm: false, automatic_fn: change)
    end

    test "act signals remain updates and never duplicate a pending or open URL", c do
      row = c.insert.("gmail", "one", %{"decision" => "signal"})
      row = Repo.update!(Ecto.Changeset.change(row, facts: Map.put(row.facts, "sender", "Dana")))

      assert %{pending_decisions: [], brief_only_items: [%{"counterpart" => "Dana"}]} =
               c.review.(c.profile, %{})

      assert c.review.(c.profile, c.home.(row.url)).brief_only_items == []
      c.thread.(row)
      assert %{open_threads: [_], brief_only_items: []} = c.review.(c.profile, %{})
    end

    test "Home leads equal-risk actions and timestamps sort numerically", c do
      a = c.insert.("github", "one", %{"at" => to_string(c.ms + 1)})
      b = c.insert.("github", "two", %{"at" => c.ms + 2})
      url = "https://github.com/acme/repo/issues/three"
      rows = c.review.(c.profile, c.home.(url)).pending_decisions
      assert Enum.map(rows, & &1["url"]) == [url, b.url, a.url]
      assert Enum.all?(rows, &is_integer(&1["at"]))
    end

    test "explicit brief-only rules include only settled quiet items through the review time",
         c do
      att = %{"assessment" => %{"scope_brief_only" => true}}
      one = c.insert.("github", "one", att)
      c.insert.("github", "two", Map.put(att, "outcome", "deferred"))
      c.insert.("github", "three", Map.put(att, "at", c.ms + 86_400_000))
      assert Enum.map(c.review.(c.profile, %{}).brief_only_items, & &1["url"]) == [one.url]
    end
  end

  test "verified updates and open actions reach the daily brief unless muted after screening" do
    alias CommaWeb.ProactiveCheck.Delivery

    {_, workspace, profile, ctx, home} = setup_owner_workspace("Etc/UTC")
    source = %{"connectionId" => "github", "toolkit" => "github", "enabled" => true}
    profile = Repo.update!(Ecto.Changeset.change(profile, sources: [source]))
    now = SystemsClock.utc_now()
    ms = DateTime.to_unix(now, :millisecond)
    keys = ~w(client muted action)

    Repo.insert!(%MemberSourceState{
      profile_id: profile.id,
      source_id: "github",
      toolkit: "github",
      current_keys: keys,
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    screened =
      for key <- keys do
        row =
          Repo.insert!(%MemberSourceItem{
            profile_id: profile.id,
            source_id: "github",
            toolkit: "github",
            app: "GitHub",
            item_key: key,
            fingerprint: "fp-#{key}",
            title: "Release plan",
            url: "https://github.com/acme/#{key}/pull/42",
            relationship: "open_in_your_repo",
            facts: %{"occurredAt" => DateTime.to_iso8601(now)},
            first_seen_at: now,
            last_seen_at: now,
            changed_at: now,
            baseline: false
          })

        matter = Delivery.view(row)

        answer =
          if key == "action" do
            %{
              "decision" => "briefing",
              "role" => "act",
              "link" => "assigned",
              "quietReason" => nil,
              "reason" => "Review next week"
            }
          else
            %{
              "decision" => "signal",
              "link" => "portrait",
              "role" => "reference",
              "reason" => "Plan changed",
              "message" => "The fix ships tomorrow."
            }
          end

        {matter, ProactiveCheck.decide(Map.put(answer, "id", matter["id"]), matter, now)}
      end

    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group_id, home)

    assert {:ok, :quiet} =
             Delivery.route_screened(workspace, ctx, home, profile, conv, screened, ms)

    {:ok, conv} = Conversations.get_group_conversation_record(ctx.group_id, home)
    assert MailInteraction.entries(conv) == %{}
    [{client, _}, {muted, _}, {action, _}] = screened

    assert %{
             "decision" => "signal",
             "outcome" => "quiet",
             "role" => "reference",
             "reason" => "Plan changed",
             "assessment" =>
               %{"link" => "portrait", "message" => "The fix ships tomorrow."} = assessment
           } =
             Repo.reload!(client["record"]).attention

    refute assessment["scope_brief_only"]

    rules = %{"github_repo:acme/muted" => %{"mode" => "muted"}}

    conversation = %{
      "metadata" => %{"proactive" => %{profile.user_id => %{"scope_rules" => rules}}}
    }

    morning = DateTime.add(now, 3600)

    sections =
      ProactiveMorningBrief.gather_sections(
        profile,
        conversation,
        morning,
        DateTime.to_unix(morning, :millisecond),
        morning,
        "Etc/UTC"
      )

    assert Enum.map(sections.brief_only_items, & &1["url"]) == [client["url"]]
    assert Enum.map(sections.pending_decisions, & &1["url"]) == [action["url"]]
    assert Enum.any?(sections.recent_activity, &(&1["url"] == client["url"]))
    refute Enum.any?(sections.recent_activity, &(&1["url"] == muted["url"]))

    handled = %{
      "owner_id" => profile.user_id,
      "state" => "handled",
      "account_id" => "github",
      "source_url" => action["url"],
      "changed_at" => ms + 1
    }

    done = put_in(conversation, ["metadata", "mail_interactions"], %{"done" => handled})

    review = fn conv ->
      ProactiveMorningBrief.gather_sections(
        profile,
        conv,
        morning,
        DateTime.to_unix(morning, :millisecond),
        morning,
        "Etc/UTC"
      )
    end

    assert review.(done).pending_decisions == []

    entry = %{
      "thread_key" => "release",
      "kind" => "promised",
      "status" => "open",
      "summary" => "Review release",
      "url" => action["url"],
      "evidence_at" => now
    }

    assert {:ok, _} = OpenThreads.record(profile.id, "github", "github", [entry], now: now)
    [thread] = OpenThreads.list(profile.id, now)

    assert {:ok, _} =
             OpenThreads.record(profile.id, "github", "github", [],
               now: morning,
               closed: [thread.id]
             )

    assert review.(conversation).pending_decisions == []
  end

  describe "dated open thread reviews" do
    setup do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")

      source = %{
        "connectionId" => "shared",
        "appId" => "slack",
        "toolkit" => "slack",
        "enabled" => true
      }

      profile = Repo.update!(Ecto.Changeset.change(profile, sources: [source]))
      now = ~U[2026-12-17 16:00:00.000000Z]
      {:ok, owner: owner, workspace: workspace, profile: profile, now: now, home: home, ctx: ctx}
    end

    for mode <- [:disabled, :timeout, :invalid] do
      @tag :human_brief
      test "a source PIN stays out of Home and repaired Router context on #{mode}", c do
        url = "https://example.org/access"
        present_decision!(c, "access", url, true, "shared", nil, "PIN: 12 34")
        c = %{c | now: SystemsClock.utc_now()}
        control = assign!(c.profile, "control", nil, c.now)
        Repo.update!(Ecto.Changeset.change(control, summary: "Plan for 2026 and PR #9770"))
        secret = assign!(c.profile, "private", nil, c.now)
        Repo.update!(Ecto.Changeset.change(secret, summary: "PIN: 7351"))

        llm = fn [_, user], _ ->
          refute user.content =~ ~r/PIN:|(?<!\d)7351(?!\d)/
          [%{"id" => id}] = Jason.decode!(user.content)["pendingDecisions"]

          case unquote(mode) do
            :disabled ->
              flunk("unexpected review")

            :timeout ->
              {:error, :timeout}

            :invalid ->
              {:ok,
               draft(
                 [
                   {id, "Review [PIN: 12 34](item:#{id})."},
                   {control.id, "Read [Plan](item:#{control.id}) for 2026 and PR #9770."}
                 ],
                 "Two things."
               )}
          end
        end

        assert {:error, {:router_context_failed, _}} =
                 deliver_review(c,
                   use_llm: unquote(mode) != :disabled,
                   llm_fn: llm,
                   ctx_fn: fn _, _, _, _ -> {:error, :offline} end
                 )

        assert {:ok, :already_delivered} = deliver_review(c, use_llm: false)
        brief = posted_brief(c)
        text = hd(brief["content"])["text"]
        assert text =~ url
        assert text =~ "for 2026 and PR #9770"

        {:ok, messages} =
          Conversations.list_group_conversation_messages(c.workspace["default_group_id"], c.home)

        event =
          Enum.find(
            messages,
            &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
          )

        router = Jason.decode!(hd(event["content"])["text"])
        assert router["text"] == text
        assert router["items"] == brief["metadata"]["proactive_router_context"]["items"]
        refute Jason.encode!([text, brief["metadata"], router]) =~ ~r/PIN:|(?<!\d)7351(?!\d)/
      end
    end

    @tag :human_brief
    test "the year of a code review survives source screening", c do
      row = assign!(c.profile, "review", nil, c.now)
      Repo.update!(Ecto.Changeset.change(row, summary: "The 2026 code review starts today."))
      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      assert hd(posted_brief(c)["content"])["text"] =~ "2026 code review"
    end

    for {name, locale, draft, accept} <- [
          {:year, "en", "The 2026 [code review](item:A) starts today.", true},
          {:version, "en", "Your [React19 migration](item:A) starts today.", true},
          {:mixed, "zh-CN", "你的 [React19 迁移](item:A) 今天开始。", true},
          {:short, "zh-CN", "看看[计划](item:A)。", true},
          {:place, "en", "Your [Los Angeles meeting](item:A) starts today.", true},
          {:name, "en", "Meet [王伟](item:A) at noon.", true},
          {:wrong_body, "zh-CN", "Please review [方案](item:A) today.", false},
          {:pin, "en", "Your [review](item:A) PIN: 2026.", false},
          {:otp, "en", "Use [React19](item:A) as your OTP.", false},
          {:account, "en", "Review [login](item:A) for alpha17 in 2026.", true},
          {:login, "en", "Check [login](item:A) for React19 on 2026-12-31 at 12:34.", true},
          {:mixed_login_no_hint, "en", "Your [login](item:A) needs aB12Cd.", false},
          {:mixed_login, "en", "Your [login](item:A) needs PIN Abcd12.", false},
          {:mixed_code, "en", "Your [login](item:A) needs code aB12Cd.", false}
        ] do
      @tag :human_brief
      test "message language and code context: #{name}", c do
        a = assign!(c.profile, "migration", nil, c.now)
        message = String.replace(unquote(draft), "item:A", "item:" <> a.id)
        llm = fn _, _ -> {:ok, draft([{a.id, message}])} end

        assert {:ok, :delivered} =
                 ProactiveMorningBrief.deliver(
                   c.workspace,
                   c.profile,
                   %{id: "review", trigger: "schedule"},
                   unquote(locale),
                   now: c.now,
                   llm_fn: llm
                 )

        text = hd(posted_brief(c)["content"])["text"]

        if unquote(accept),
          do: assert(text == String.replace(unquote(draft), "item:A", a.url)),
          else: assert(text =~ "[#{a.summary}](#{a.url})")
      end
    end

    @tag :human_brief
    test "due review preserves short source text and the 100 character limit through screening",
         c do
      seed_healthy_source_states!(c.profile.id, ["shared"], c.now)

      [short, long, private] =
        for {key, summary} <- [
              {"brackets", "[]"},
              {"long", String.duplicate("details ", 25)},
              {"address", "person@example.org"}
            ] do
          row = assign!(c.profile, key, ~D[2026-12-18], c.now)
          Repo.update!(Ecto.Changeset.change(row, summary: summary))
        end

      llm = fn _, _ -> {:ok, %{"closes" => []}} end

      assert {:ok, %{threads: threads, today: today}} =
               ProactiveMorningBrief.review_due_threads(c.workspace, c.profile, "en",
                 now: c.now,
                 screen_limit: 3,
                 llm_fn: llm
               )

      matters = Map.new(threads, &{&1["id"], ProactiveCheck.due_matter(&1, c.profile, today)})
      assert matters[short.id]["title"] == "[]"
      assert matters[long.id]["title"] =~ "details"

      assert matters[private.id]["title"] == "Follow-up"
      refute inspect(matters) =~ "person@example.org"

      for row <- [short, long, private] do
        matter = matters[row.id]
        assert matter["url"] == row.url
        assert String.length(matter["title"]) in 1..100
        assert matter["excerpt"] == matter["title"]
        assert matter["priorAttention"]["decisionNeeded"] == matter["title"]
      end
    end

    @tag :human_brief
    test "one review writes localized prose in display order with server links and Home numbers",
         c do
      [a, b, d | _] = for n <- 1..10, do: assign!(c.profile, "note-#{n}", nil, c.now)

      llm = fn [_, user], opts ->
        assert opts[:max_tokens] == 8_192
        assert opts[:timeout_ms] == 45_000
        assert ProactiveMorningBrief.timeout(%Oban.Job{}) > opts[:timeout_ms]
        send(self(), :reviewed)
        assert Jason.decode!(user.content)["outputLanguage"] == "zh-CN"

        {:ok,
         draft(
           [
             {b.id, "先定下2026年的[版本](item:#{b.id})吧。"},
             {a.id, "[清单](item:#{a.id})上还差你的签字。"},
             {d.id, "别忘了告诉团队[交接时间](item:#{d.id})。"}
           ],
           "早，发布前还有三件事。"
         )}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.deliver(
                 c.workspace,
                 c.profile,
                 %{id: "daily", trigger: "schedule"},
                 "zh-CN",
                 now: c.now,
                 llm_fn: llm
               )

      assert_received :reviewed
      refute_received :reviewed
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]

      assert text ==
               "早，发布前还有三件事。\n\n- 先定下2026年的[版本](#{b.url})吧。\n- [清单](#{a.url})上还差你的签字。\n- 别忘了告诉团队[交接时间](#{d.url})。"

      assert Enum.map(
               brief["metadata"]["proactive_router_context"]["items"],
               &{&1["number"], &1["id"], &1["url"]}
             ) ==
               [{1, b.id, b.url}, {2, a.id, a.url}, {3, d.id, d.url}]
    end

    @tag :human_brief
    test "a single sentence keeps years and pull request numbers without a template", c do
      a = assign!(c.profile, "release", nil, c.now)

      llm = fn _, _ ->
        {:ok,
         draft([{a.id, "Your 2026 security review is waiting on [PR #9805](item:#{a.id})."}])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)

      assert hd(brief["content"])["text"] ==
               "Your 2026 security review is waiting on [PR #9805](#{a.url})."

      assert [%{"number" => 1, "id" => id, "summary" => summary}] =
               brief["metadata"]["proactive_router_context"]["items"]

      assert {id, summary} == {a.id, a.summary}
    end

    for {name, bad} <- [
          wrong: "Send [it](item:wrong).",
          missing: "Send it.",
          duplicate: "Read [it](item:A) and [it](item:A).",
          direct: "Send [it](https://example.org/other).",
          blank: "Read [](item:A).",
          generic: "Read [Source](item:A).",
          image: "See ![it](item:A).",
          extra: "Send [it](item:A) item:A",
          slack: "Send [it](item:A) U12345678",
          email: "Mail [it](item:A) to user@example.org",
          url: "Read [it](item:A) www.example.org",
          control: "Read [it](item:A)\nnow.",
          marker: "Read [it](item:A) {comma:send}",
          ellipsis: "Read [it](item:A)…",
          split: "Use [it](item:A) **123** **456**",
          otp: "Read [it](item:A) 123456",
          pin: "Use PIN 482910 with [it](item:A).",
          grouped: "Use PIN: 12 34 with [it](item:A).",
          grouped_mixed: "Use PIN A7 B9 K2 with [it](item:A).",
          split_pin: "Enter PIN 123-4 for [it](item:A).",
          short: "Enter code: 4829 for [it](item:A).",
          login: "Use code A7B9K2 to sign in [here](item:A).",
          encoded: "Read [it](item:A) &#49;&#50;&#51;&#52;"
        ] do
      @tag :human_brief
      test "only the unsafe sentence falls back for #{name}", c do
        [a, b] = for key <- ~w(first second), do: assign!(c.profile, key, nil, c.now)
        bad = String.replace(unquote(bad), "item:A", "item:#{a.id}")

        llm = fn _, _ ->
          {:ok, draft([{a.id, bad}, {b.id, "Meet [王伟](item:#{b.id}) at noon."}], "Before lunch.")}
        end

        assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
        brief = posted_brief(c)

        assert hd(brief["content"])["text"] ==
                 "Before lunch.\n\n- [#{a.summary}](#{a.url})\n- Meet [王伟](#{b.url}) at noon."

        refute inspect(brief["metadata"]["proactive_router_context"]) =~
                 ~r/(?<!\d)482910(?!\d)|A7B9K2/
      end
    end

    @tag :human_brief
    test "a word inside a source name does not change the English sentence", c do
      meeting = assign!(c.profile, "meeting", nil, c.now)
      Repo.update!(Ecto.Changeset.change(meeting, summary: "特别会议"))
      reply = draft([{meeting.id, "Join [the special meeting](item:#{meeting.id}) at noon."}])
      assert {:ok, :delivered} = deliver_review(c, llm_fn: fn _, _ -> {:ok, reply} end)

      assert hd(posted_brief(c)["content"])["text"] ==
               "Join [the special meeting](#{meeting.url}) at noon."
    end

    @tag :human_brief
    test "the fallback date does not turn a login notice into a code", c do
      row = assign!(c.profile, "login", ~D[2026-12-18], c.now)
      Repo.update!(Ecto.Changeset.change(row, summary: "Review login"))
      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      assert hd(posted_brief(c)["content"])["text"] =~ "[Review login](#{row.url}) [2026-12-18]"
    end

    for linked <- [true, false] do
      @tag :human_brief
      test "a row without a source rejects only its own invented link #{linked}", c do
        a = assign!(c.profile, "first", nil, c.now)
        b = assign!(c.profile, "second", nil, c.now)
        Repo.update!(Ecto.Changeset.change(b, url: "http://example.org/invalid"))
        line = if unquote(linked), do: "Send [the notes](item:#{b.id}).", else: "Send the notes."

        llm = fn _, _ ->
          {:ok, draft([{a.id, "Review [the plan](item:#{a.id})."}, {b.id, line}], "Two things.")}
        end

        assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
        brief = posted_brief(c)
        text = hd(brief["content"])["text"]
        assert text =~ "Review [the plan](#{a.url})."
        assert text =~ if(unquote(linked), do: b.summary, else: line)

        assert Enum.map(
                 brief["metadata"]["proactive_router_context"]["items"],
                 &{&1["number"], &1["url"]}
               ) == [{1, a.url}, {2, nil}]
      end
    end

    @tag :human_brief
    test "a fresh thread forces a complete deterministic re-render", c do
      a = assign!(c.profile, "first", nil, c.now)

      llm = fn _, _ ->
        assign!(c.profile, "second", nil, c.now)

        {:ok, draft([{a.id, "You only need [this](item:#{a.id})."}])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      text = hd(posted_brief(c)["content"])["text"]
      refute text =~ "You only need"
      assert text =~ "[Review release first]"
      assert text =~ "[Review release second]"
    end

    @tag :human_brief
    test "a malformed selection stays eligible when its neighbor is delivered", c do
      [a, b] = for key <- ~w(first second), do: assign!(c.profile, key, ~D[2026-12-18], c.now)
      reply = draft([{a.id, nil}, {b.id, "Check [the plan](item:#{b.id})."}])
      assert {:ok, :delivered} = deliver_review(c, llm_fn: fn _, _ -> {:ok, reply} end)
      brief = posted_brief(c)
      assert hd(brief["content"])["text"] == "Check [the plan](#{b.url})."
      assert brief["metadata"]["proactive_thread_versions"] == [OpenThreads.review_version(b)]
      assert {:ok, :already_delivered} = deliver_review(c, use_llm: false)
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == a.id
      assert pending.next_recheck_at == a.next_recheck_at
    end

    @tag :human_brief
    test "only deliberate omissions and visible items defer due reminders", c do
      rows = for n <- 1..7, do: assign!(c.profile, "task-#{n}", ~D[2026-12-18], c.now)
      requested = Enum.take(rows, 6)
      clipped = List.last(requested)
      shown = Enum.take(rows, 5)
      llm = fn _, _ -> {:ok, selected(Enum.map(requested, & &1.id))} end
      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      assert length(Regex.scan(~r/^- /m, text)) == 5
      for row <- shown, do: assert(text =~ "[Review the plan](#{row.url})")
      refute text =~ clipped.url
      refute text =~ List.last(rows).url

      assert Enum.map(brief["metadata"]["proactive_router_context"]["items"], & &1["id"]) ==
               Enum.map(shown, & &1.id)

      assert Enum.sort(brief["metadata"]["proactive_thread_versions"]) ==
               Enum.sort(Enum.map(rows -- [clipped], &OpenThreads.review_version/1))

      assert {:ok, :already_delivered} = deliver_review(c, use_llm: false)
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == clipped.id
      assert pending.next_recheck_at == clipped.next_recheck_at
      for row <- rows, do: assert(Repo.reload!(row).status == "open")
    end

    for cap <- [:away, :length] do
      @tag :human_brief
      test "the #{cap} limit does not cool a requested due thread", c do
        rows = for n <- 1..4, do: assign!(c.profile, "task-#{n}", ~D[2026-12-18], c.now)

        if unquote(cap) == :away do
          ms = DateTime.to_unix(c.now, :millisecond)
          {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
          window = %{"until_ms" => ms - 60_000, "from_ms" => ms - 172_800_000}

          metadata =
            Map.put(conv["metadata"] || %{}, "proactive", %{
              c.owner["id"] => %{"quiet_window" => window}
            })

          assert {:ok, _} =
                   ConversationServer.update_group_conversation(c.ctx.group_id, c.home, %{
                     "metadata" => metadata
                   })
        end

        prefix = if unquote(cap) == :length, do: String.duplicate("detail ", 31), else: ""

        reply =
          draft(Enum.map(rows, &{&1.id, prefix <> "Check [the plan](item:#{&1.id})."}), "Today.")

        assert {:ok, :delivered} = deliver_review(c, llm_fn: fn _, _ -> {:ok, reply} end)
        brief = posted_brief(c)
        assert length(brief["metadata"]["proactive_router_context"]["items"]) == 3
        assert length(brief["metadata"]["proactive_thread_versions"]) == 3
        assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
        assert pending.id == List.last(rows).id
      end
    end

    @tag :human_brief
    test "undated promises stay eligible for fourteen days with complete conditions", c do
      summaries = [
        String.duplicate("details ", 11) <> "still lacks gemini-4-neon and gemini-4-helium",
        String.duplicate("details ", 10) <> "deleted in 7 days unless you start Cloud Shell",
        String.duplicate("details ", 29) <> "unconditionally tomorrow"
      ]

      for {s, n} <- Enum.with_index(summaries) do
        row = assign!(c.profile, "note-#{n}", nil, DateTime.add(c.now, -5, :day))
        Repo.update!(Ecto.Changeset.change(row, kind: "promised", summary: s))
      end

      old = assign!(c.profile, "expired", nil, DateTime.add(c.now, -15, :day))
      Repo.update!(Ecto.Changeset.change(old, kind: "promised"))

      sections =
        ProactiveMorningBrief.gather_sections(
          c.profile,
          %{},
          c.now,
          DateTime.to_unix(c.now, :millisecond),
          c.now,
          "Etc/UTC"
        )

      assert Enum.sort(Enum.map(sections.review_open_threads, & &1["summary"])) ==
               Enum.sort(
                 Enum.take(summaries, 2) ++ [String.trim(String.duplicate("details ", 29))]
               )
    end

    @tag :slice2_r1
    test "an old brief cannot correct a revised thread", c do
      t = assign!(c.profile, "version", ~D[2026-12-18], c.now)
      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      brief = posted_brief(c)
      ctx = CommaWeb.ProactiveTurn.owner(c.ctx, c.owner["id"], "done", brief["message_id"])
      version = Comma.OpenThreads.review_version(t)
      Repo.update!(Ecto.Changeset.change(t, summary: "Replacement request"))

      assert {:error, :proactive_target_required} =
               Comma.OpenThreads.set_status(c.profile.id, t.id, "resolved", c.now, version)

      assert {:error, :proactive_target_required} =
               CommaWeb.Proactive.thread(%{"id" => t.id, "status" => "resolved"}, ctx)

      assert Repo.reload!(t).status == "open"
    end

    @tag :slice2_r1
    test "a link shared by two accounts cannot authorize either thread through the brief", c do
      [source] = c.profile.sources

      profile =
        Repo.update!(
          Ecto.Changeset.change(c.profile,
            sources: [source, Map.put(source, "connectionId", "second")]
          )
        )

      a = assign!(profile, "one", ~D[2026-12-18], c.now)
      b = assign!(profile, "two", ~D[2026-12-18], c.now)
      Repo.update!(Ecto.Changeset.change(b, url: a.url, source_id: "second"))
      llm = fn _, _ -> {:ok, %{"message" => "Please [review the release](#{a.url}) today."}} end
      assert {:ok, :delivered} = deliver_review(%{c | profile: profile}, llm_fn: llm)
      brief = posted_brief(c)
      assert brief["metadata"]["proactive_router_context"]["open_threads"] == []
      ctx = CommaWeb.ProactiveTurn.owner(c.ctx, c.owner["id"], "done", brief["message_id"])

      for t <- [a, b],
          do:
            assert(
              {:error, :proactive_target_required} =
                CommaWeb.Proactive.thread(%{"id" => t.id, "status" => "resolved"}, ctx)
            )
    end

    @tag :boundary
    test "a reply can resolve the second displayed thread but cannot select an unrelated one",
         c do
      for n <- 1..2, do: assign!(c.profile, "shown-#{n}", ~D[2026-12-18], c.now)
      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      brief = posted_brief(c)
      [first, second] = brief["metadata"]["proactive_router_context"]["open_threads"]
      hidden = assign!(c.profile, "hidden", ~D[2026-12-18], c.now)
      ctx = CommaWeb.ProactiveTurn.owner(c.ctx, c.owner["id"], "第二件我已经搞定了", brief["message_id"])
      resolve = fn id -> CommaWeb.Proactive.thread(%{"id" => id, "status" => "resolved"}, ctx) end
      assert {:error, :proactive_target_required} = resolve.(hidden.id)
      assert {:ok, %{"status" => "resolved"}} = resolve.(second["id"])
      assert Repo.get!(Comma.Data.OpenThread, first["id"]).status == "open"
    end

    test "Slack channel labels and mail display names survive in the ledger and Home", c do
      ids =
        for {key, name} <- [{"slack", "<#C12345678|release>"}, {"mail", "Dana <d@example.org>"}] do
          t = assign!(c.profile, key, nil, c.now)
          Repo.update!(Ecto.Changeset.change(t, counterpart: name))
          t.id
        end

      llm = fn [_, user], _ ->
        by_id =
          Map.new(Jason.decode!(user.content)["openThreads"], &{&1["id"], &1["counterpart"]})

        assert Enum.map(ids, &by_id[&1]) == ["#release", "Dana"]

        {:ok,
         draft(
           [
             {hd(ids), "Check [the post](item:#{hd(ids)}) in #release."},
             {List.last(ids), "Dana sent [the draft](item:#{List.last(ids)})."}
           ],
           "Two reviews."
         )}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      assert text =~ "in #release."
      assert text =~ "Dana sent [the draft]"
      items = brief["metadata"]["proactive_router_context"]["items"]
      assert Enum.map(items, & &1["counterpart"]) == ["#release", "Dana"]
      refute inspect(brief) =~ ~r/C12345678|d@example.org/
    end

    @tag :human_brief
    test "a sensitive opening gets a neutral replacement without losing sound sentences", c do
      rows = for key <- ~w(first second), do: assign!(c.profile, key, nil, c.now)
      reply = %{selected(Enum.map(rows, & &1.id)) | "intro" => "Use PIN 482910 to sign in."}
      assert {:ok, :delivered} = deliver_review(c, llm_fn: fn _, _ -> {:ok, reply} end)
      brief = posted_brief(c)
      refute Jason.encode!(brief) =~ ~r/(?<!\d)482910(?!\d)/
      assert hd(brief["content"])["text"] =~ "On your radar today:"

      for row <- rows,
          do: assert(hd(brief["content"])["text"] =~ "Please [Review the plan](#{row.url}).")
    end

    test "a repeated ID cannot assign two drafts to a single source", c do
      t = assign!(c.profile, "request", nil, c.now)
      other = assign!(c.profile, "other", nil, c.now)

      llm = fn _, _ ->
        {:ok, selected([t.id, t.id])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      text = hd(posted_brief(c)["content"])["text"]
      assert text =~ "[#{t.summary}](#{t.url})"
      assert text =~ "[#{other.summary}](#{other.url})"
      refute text =~ "Before lunch:"
    end

    test "ambiguous codes and OTP hints cannot enter a brief through a rewritten summary", c do
      single = assign!(c.profile, "private", nil, c.now)
      Repo.update!(Ecto.Changeset.change(single, quote: "OTP: AB12CD."))

      points =
        for {{quote, point}, n} <-
              Enum.with_index(
                [
                  {"OTP: AB12CD. OTP: EF34GH.", "OTP: AB12CD."},
                  {"OTP: AB12CD。OTP: EF34GH。", "OTP: AB12CD。"},
                  {"Use AB12CD to confirm。Use EF34GH to confirm。", "Use AB12CD to confirm。"},
                  {"Use AB12CD to confirm. Use EF34GH to confirm.",
                   "Use AB12CD to confirm. Use EF34GH to confirm."},
                  {"Request a new OTP.", "Request a new OTP."},
                  {"验证码如下。AB12CD。", "AB12CD。"},
                  {"AB12CD。", "AB12CD。"},
                  {"AB12CD。EF34GH！", "AB12CD。EF34GH！"},
                  {"Please send the slides.", "Please send the slides."}
                ],
                1
              ) do
          t = assign!(c.profile, "notes-#{n}", nil, c.now)
          Repo.update!(Ecto.Changeset.change(t, quote: quote))
          %{"id" => t.id, "title" => "Slide review", "summary" => point}
        end

      ids = Enum.map(points, & &1["id"])

      sections =
        ProactiveMorningBrief.gather_sections(
          c.profile,
          %{},
          c.now,
          DateTime.to_unix(c.now, :millisecond),
          c.now,
          "Etc/UTC"
        )

      for item <- sections.open_threads do
        refute inspect(item["_quote"]) =~ ~r/AB12CD|EF34GH/
      end

      llm = fn [_, user], _ ->
        refute user.content =~ ~r/AB12CD|EF34GH/

        assert Enum.sort(Enum.map(Jason.decode!(user.content)["openThreads"], & &1["id"])) ==
                 Enum.sort(ids)

        chosen = Enum.take(points, -5)

        {:ok,
         draft(
           Enum.map(chosen, fn item ->
             {item["id"], "Read [Slide review](item:#{item["id"]}) #{item["summary"]}"}
           end),
           "Before lunch:"
         )}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      assert text =~ "Please send the slides."

      assert Enum.map(brief["metadata"]["proactive_router_context"]["items"], & &1["id"]) ==
               Enum.take(ids, -5)

      refute text =~ ~r/AB12CD|EF34GH|OTP/
      refute inspect(brief["metadata"]["proactive_router_context"]) =~ ~r/AB12CD|EF34GH|OTP/
    end

    for {kind, quote} <-
          [
            confirmation: "Use ab12cd to confirm. Use ef34gh to confirm.",
            long_markdown: String.duplicate("Notes ", 20) <> "OTP: **1 2 3** **4 5 6**",
            localized: "認証コード: 123456. 認証コード: 654321."
          ] ++ @confirmation_codes do
      test "a thread keeps its source but omits a #{kind} code quote", c do
        t = assign!(c.profile, "review", nil, c.now)
        Repo.update!(Ecto.Changeset.change(t, quote: unquote(quote)))

        llm = fn [_, user], _ ->
          assert [%{"id" => id}] = Jason.decode!(user.content)["openThreads"]
          assert id == t.id
          refute user.content =~ @brief_codes

          {:ok, draft([{id, "Use [Confirm](item:#{id}) " <> unquote(quote)}])}
        end

        assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
        brief = posted_brief(c)
        text = hd(brief["content"])["text"]
        assert text =~ "1. [#{t.summary}](#{t.url})"
        refute text =~ @brief_codes
        router = brief["metadata"]["proactive_router_context"]
        assert [%{"number" => 1, "url" => url, "id" => id}] = router["items"]
        assert {id, url} == {t.id, t.url}
        refute Jason.encode!(router) =~ @brief_codes
      end
    end

    test "a pair of product versions without a verification cue stays visible", c do
      t = assign!(c.profile, "migration", nil, c.now)
      summary = "Plan the migration from React18 to React19"
      Repo.update!(Ecto.Changeset.change(t, summary: summary))

      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      assert hd(posted_brief(c)["content"])["text"] =~ "1. [#{summary}](#{t.url})"
    end

    test "a thread keeps its title and source without an unsafe name or quote", c do
      t = assign!(c.profile, "account", nil, c.now)

      Repo.update!(
        Ecto.Changeset.change(t,
          summary: "Verify account",
          quote: "Use AB12CD today.",
          counterpart: ~s("OTP: AB12CD / OTP: EF34GH" <n@example.org>)
        )
      )

      llm = fn [_, user], _ ->
        [item] = Jason.decode!(user.content)["openThreads"]
        assert item["id"] == t.id
        refute user.content =~ ~r/AB12CD|EF34GH/

        {:ok, draft([{t.id, "[Verify account](item:#{t.id}) Use AB12CD today."}])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      assert hd(brief["content"])["text"] =~ "1. [Verify account](#{t.url})"
      refute inspect(brief) =~ ~r/AB12CD|EF34GH/
    end

    test "only the lines that fit in a skipped review defer their threads", c do
      assert_fallback_coverage(c, use_llm: false)
    end

    test "missing closes does not verify hidden threads", c do
      assert_fallback_coverage(c, llm_fn: fn _, _ -> {:ok, %{"message" => ""}} end)
    end

    test "non-list closes does not verify hidden threads", c do
      assert_fallback_coverage(c,
        llm_fn: fn _, _ ->
          {:ok, %{"message" => "", "closes" => "not reviewed"}}
        end
      )
    end

    test "malformed closes do not cool threads outside the selection", c do
      shown = assign!(c.profile, "shown", ~D[2026-12-18], c.now)
      hidden = assign!(c.profile, "hidden", ~D[2026-12-18], c.now)

      llm = fn _, _ ->
        {:ok, %{selected([shown.id]) | "closes" => [nil]}}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      text = hd(posted_brief(c)["content"])["text"]
      assert text =~ shown.url
      refute text =~ hidden.url
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == hidden.id
    end

    test "selection without a closure review covers only the visible thread", c do
      shown = assign!(c.profile, "shown", ~D[2026-12-18], c.now)
      hidden = assign!(c.profile, "hidden", ~D[2026-12-18], c.now)

      llm = fn _, _ ->
        {:ok, Map.delete(selected([shown.id]), "closes")}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      assert [remaining] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert remaining.id == hidden.id
      brief = posted_brief(c)

      assert Enum.map(brief["metadata"]["proactive_router_context"]["open_threads"], & &1["id"]) ==
               [shown.id]

      ctx = CommaWeb.ProactiveTurn.owner(c.ctx, c.owner["id"], "done", brief["message_id"])

      assert {:error, :proactive_target_required} =
               CommaWeb.Proactive.thread(%{"id" => hidden.id, "status" => "resolved"}, ctx)
    end

    test "the last Home read skips due candidates when a quiet window starts", c do
      assert_last_read_skips(c, fn group, home, owner, now_ms ->
        ConversationServer.configure_proactive_quiet_window(group, home, owner, %{
          "until_ms" => now_ms + 3_600_000,
          "from_ms" => now_ms - 1_000,
          "request_id" => "late-quiet"
        })
      end)
    end

    test "the last Home read skips due candidates when the owner disables messages", c do
      assert_last_read_skips(c, fn group, home, owner, _now_ms ->
        ConversationServer.configure_proactive(group, home, owner, false, "late-disable")
      end)
    end

    test "a committed brief repairs lost cooldowns for the entire verified batch exactly once",
         c do
      for n <- 1..4, do: assign!(c.profile, "repair-#{n}", ~D[2026-12-18], c.now)
      llm = fn _, _ -> {:ok, %{"message" => "", "closes" => []}} end

      # Home commits in Salix. Roll back only the Comma transaction.
      assert {:error, :lost_write} =
               Repo.transaction(fn ->
                 assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
                 assert [] = OpenThreads.due_for_recheck(c.profile, c.now)
                 Repo.rollback(:lost_write)
               end)

      assert length(OpenThreads.due_for_recheck(c.profile, c.now)) == 4

      for _ <- 1..2 do
        assert {:ok, :already_delivered} = deliver_review(c, use_llm: false)
        assert [] = OpenThreads.due_for_recheck(c.profile, c.now)
      end

      next_day = %{c | now: DateTime.add(c.now, 1, :day)}

      assert {:ok, :already_delivered} =
               deliver_review(next_day, local_date: "2026-12-18", use_llm: false)

      assert length(OpenThreads.due_for_recheck(c.profile, next_day.now)) == 4
    end

    test "a rejected delivery does not cool the batch", c do
      t = assign!(c.profile, "rejected", ~D[2026-12-18], c.now)
      reject = on_second_check(fn -> :deny end)
      assert {:ok, :skipped} = deliver_review(c, use_llm: false, automatic_fn: reject)
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == t.id
    end

    test "the final permission check cannot return a concurrently dismissed thread", c do
      t = assign!(c.profile, "dismiss", ~D[2026-12-18], c.now)

      check =
        on_second_check(fn ->
          assert {:ok, _} = OpenThreads.set_status(c.profile.id, t.id, "dismissed", c.now)
        end)

      assert {:ok, []} =
               ProactiveMorningBrief.review_due_threads(c.workspace, c.profile, "en",
                 now: c.now,
                 use_llm: false,
                 automatic_fn: check
               )

      assert Repo.reload!(t).status == "dismissed"
    end

    test "a late extraction with an earlier timestamp cannot cool a rescheduled thread", c do
      t = assign!(c.profile, "late", ~D[2026-12-17], DateTime.add(c.now, -120, :second))

      check =
        on_second_check(fn ->
          assign!(c.profile, "late", ~D[2026-12-18], DateTime.add(c.now, -60, :second))
        end)

      assert {:ok, :skipped} = deliver_review(c, use_llm: false, automatic_fn: check)
      assert Repo.reload!(t).due_on == ~D[2026-12-18]
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == t.id
    end

    test "an older writer can move a due date forward without losing today's review", c do
      t = assign!(c.profile, "mixed", ~D[2026-12-30], c.now)
      Repo.update!(Ecto.Changeset.change(t, due_on: ~D[2026-12-18]))
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == t.id
      assert assign!(c.profile, "mixed", ~D[2026-12-18], c.now).next_recheck_at == c.now
      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      assert [] = OpenThreads.due_for_recheck(c.profile, c.now)
    end

    test "uses local midnight, includes old rows, and excludes undated, future and foreign threads",
         %{profile: profile, workspace: workspace, now: now} do
      today = assign!(profile, "today", ~D[2026-12-18], now)
      older = assign!(profile, "older", ~D[2026-12-16], now)
      future = assign!(profile, "future", ~D[2026-12-19], now)
      undated = assign!(profile, "undated", nil, DateTime.add(now, -8, :day))
      assert today.next_recheck_at == now
      assert older.next_recheck_at == DateTime.add(now, -2, :day)
      assert future.next_recheck_at == DateTime.add(now, 1, :day)
      assert is_nil(undated.next_recheck_at)
      Repo.update!(Ecto.Changeset.change(older, next_recheck_at: nil))

      {_, _, other, _, _} = setup_owner_workspace("Asia/Shanghai")
      other = Repo.update!(Ecto.Changeset.change(other, sources: profile.sources))
      foreign = assign!(other, "today", ~D[2026-12-18], now)
      assert [legacy] = OpenThreads.due_for_recheck(profile, DateTime.add(now, -1, :second))
      assert legacy.id == older.id

      assert {:ok, candidates} =
               ProactiveMorningBrief.review_due_threads(workspace, profile, "en",
                 now: now,
                 use_llm: false
               )

      assert Enum.map(candidates, & &1["id"]) == [older.id, today.id]

      assert {:ok, :skipped} =
               ProactiveMorningBrief.review_due_threads(workspace, other, "en",
                 now: now,
                 use_llm: false
               )

      assert Repo.reload!(foreign).next_recheck_at == now
    end

    test "clears closed or removed dates and recomputes on reopen or reschedule",
         %{profile: profile, now: now} do
      t = assign!(profile, "a", ~D[2026-12-18], now)

      for status <- ~w(dismissed resolved) do
        assert {:ok, closed} = OpenThreads.set_status(profile.id, t.id, status, now)
        assert is_nil(closed.next_recheck_at)
        assert [] = OpenThreads.due_for_recheck(profile, now)
        assert {:ok, reopened} = OpenThreads.set_status(profile.id, t.id, "open", now)
        assert reopened.next_recheck_at == now
      end

      assert is_nil(assign!(profile, "a", nil, now).next_recheck_at)

      assert assign!(profile, "a", ~D[2026-12-19], now).next_recheck_at ==
               DateTime.add(now, 1, :day)

      assert {:ok, 1} = OpenThreads.resolve_by_url(profile.id, t.url, now: now)
      assert is_nil(Repo.reload!(t).next_recheck_at)
      assert [] = OpenThreads.due_for_recheck(profile, DateTime.add(now, 2, :day))
    end

    test "a committed brief suppresses the reviewed thread until the next local day",
         %{workspace: workspace, profile: profile, now: now} do
      t = assign!(profile, "repeat", ~D[2026-12-17], now)

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "brief", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 use_llm: false
               )

      tomorrow = DateTime.add(now, 1, :day)
      assert assign!(profile, "repeat", ~D[2026-12-17], now).next_recheck_at == tomorrow

      assert {:ok, []} =
               ProactiveMorningBrief.review_due_threads(workspace, profile, "en",
                 now: now,
                 use_llm: false
               )

      assert [ready] = OpenThreads.due_for_recheck(profile, tomorrow)
      assert ready.id == t.id
    end

    test "moves local dates and brief cooldowns across a daylight saving transition",
         %{owner: owner, workspace: ws, profile: profile, now: now} do
      due = assign!(profile, "spring", ~D[2027-03-14], now)
      assert {:ok, _} = Recommendations.get(owner, %{}, ws["id"], "America/New_York")
      assert Repo.reload!(due).next_recheck_at == ~U[2027-03-14 05:00:00.000000Z]

      # Refresh the evidence so the thread remains within retention.
      start = ~U[2027-03-14 05:00:00.000000Z]
      assign!(profile, "spring", ~D[2027-03-14], start)

      :ok =
        OpenThreads.defer_reviewed(
          profile.id,
          [OpenThreads.review_version(Repo.reload!(due))],
          "2027-03-14",
          start
        )

      assert Repo.reload!(due).next_recheck_at == ~U[2027-03-15 04:00:00.000000Z]
      assert {:ok, _} = Recommendations.get(owner, %{}, ws["id"], "Asia/Shanghai")
      assert Repo.reload!(due).next_recheck_at == ~U[2027-03-14 16:00:00.000000Z]
    end

    test "closes only grounded review entries and returns no unreviewed replacement",
         %{profile: profile, workspace: workspace, now: now} do
      seed_healthy_source_states!(profile.id, ["shared"], now)
      closed = assign!(profile, "closed", ~D[2026-12-17], DateTime.add(now, -1, :hour))
      open = assign!(profile, "open", ~D[2026-12-18], now)
      url = insert_confirmation!(profile, now)

      llm = fn [_, user], opts ->
        assert opts[:max_tokens] == 4_096
        assert opts[:timeout_ms] == 15_000

        assert %{"openThreads" => [_, _], "recentActivity" => [%{"url" => ^url}]} =
                 Jason.decode!(user.content)

        assign!(profile, "new", ~D[2026-12-18], now)

        {:ok,
         %{
           "closes" => [
             %{"id" => closed.id, "evidence_url" => url},
             %{"id" => open.id, "evidence_url" => "https://example.com/unverified"}
           ]
         }}
      end

      assert {:ok, %{threads: [candidate]}} =
               ProactiveMorningBrief.review_due_threads(workspace, profile, "en",
                 now: now,
                 screen_limit: 3,
                 llm_fn: llm
               )

      assert candidate["id"] == open.id
      assert %{status: "resolved", next_recheck_at: nil, corrected_at: nil} = Repo.reload!(closed)
    end

    test "the brief keeps selected follow-ups after a verified closure without settling omissions",
         c do
      seed_healthy_source_states!(c.profile.id, ["shared"], c.now)
      earlier = DateTime.add(c.now, -6, :day)
      missed = assign!(c.profile, "entry", ~D[2026-12-13], earlier)
      for n <- 1..2, do: assign!(c.profile, "other-#{n}", ~D[2026-12-13], earlier)
      risk = assign!(c.profile, "access", ~D[2026-12-14], earlier)
      finished = assign!(c.profile, "confirmed", ~D[2026-12-15], earlier)
      promise = assign!(c.profile, "notes", ~D[2026-12-17], earlier)
      Repo.update!(Ecto.Changeset.change(missed, summary: "Enter before the session ends"))

      Repo.update!(
        Ecto.Changeset.change(risk,
          summary: "Export records before access ends",
          quote: "Do not let Yahoo! approve the transfer!"
        )
      )

      Repo.update!(
        Ecto.Changeset.change(promise,
          kind: "promised",
          summary: "Send notes",
          quote: "I will send the notes"
        )
      )

      url = insert_confirmation!(c.profile, c.now)

      llm = fn [_, user], _ ->
        threads = Jason.decode!(user.content)["openThreads"]
        assert Enum.any?(threads, &(&1["id"] == missed.id))

        assert Enum.any?(
                 threads,
                 &(&1["id"] == promise.id and &1["quote"] == "I will send the notes")
               )

        {:ok,
         %{
           draft(
             [
               {risk.id, "[Transfer](item:#{risk.id}): Do not approve yet."},
               {promise.id, "You promised to [send the notes](item:#{promise.id}) yesterday."}
             ],
             "Two loose ends:"
           )
           | "closes" => [%{"id" => finished.id, "evidence_url" => url}]
         }}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      assert Repo.reload!(finished).status == "resolved"
      for thread <- [missed, risk, promise], do: assert(Repo.reload!(thread).status == "open")
      assert [] = OpenThreads.due_for_recheck(c.profile, c.now)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      assert text =~ "[Transfer](#{risk.url})"

      assert text =~
               "- You promised to [send the notes](#{promise.url}) yesterday."

      assert text =~ "Do not approve yet."
      assert text =~ promise.url
      refute text =~ missed.url
      refute text =~ finished.url
      shown = brief["metadata"]["proactive_router_context"]["open_threads"]
      assert Enum.map(shown, & &1["id"]) == [risk.id, promise.id]
      refute Enum.any?(shown, &Map.has_key?(&1, "quote"))
    end

    @tag :daily_list
    test "a decision can come between two threads", c do
      now = SystemsClock.utc_now()
      due = DateTime.to_date(now)
      a = assign!(c.profile, "alpha", due, now)
      b = assign!(c.profile, "beta", due, now)
      url = "https://example.com/decision"
      present_decision!(c, "decide", url, true)

      llm = fn [_, user], _ ->
        [decision] = Jason.decode!(user.content)["pendingDecisions"]
        {:ok, selected([b.id, decision["id"], a.id])}
      end

      assert {:ok, :delivered} = deliver_review(%{c | now: SystemsClock.utc_now()}, llm_fn: llm)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      urls = [b.url, url, a.url]
      assert Enum.map(Regex.scan(~r/\]\(([^)]+)\)/, text), &List.last/1) == urls
      assert Enum.map(brief["metadata"]["proactive_router_context"]["items"], & &1["url"]) == urls
    end

    @tag :daily_list
    test "the same visible ordinals survive a skipped row and a Router repair", c do
      [first, omitted, last] =
        for name <- ~w(first omitted last) do
          t = assign!(c.profile, name, ~D[2026-12-18], c.now)

          Repo.update!(
            Ecto.Changeset.change(t,
              counterpart:
                if(name == "first", do: "Dana <d@example.org>", else: "address@example.org"),
              summary:
                if(name == "omitted",
                  do: "A" <> String.duplicate("\u0301", 4096),
                  else: t.summary
                )
            )
          )
        end

      llm = fn [_, user], _ ->
        threads = Map.new(Jason.decode!(user.content)["openThreads"], &{&1["id"], &1})
        assert threads[first.id]["counterpart"] == "Dana"
        assert is_nil(threads[last.id]["counterpart"])
        refute user.content =~ "@example.org"
        {:ok, draft(for(t <- [first, omitted, last], do: {t.id, "Read this."}), "Before lunch.")}
      end

      assert {:error, {:router_context_failed, _}} =
               deliver_review(c, llm_fn: llm, ctx_fn: fn _, _, _, _ -> {:error, :offline} end)

      assert {:ok, :already_delivered} = deliver_review(c, use_llm: false)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      assert [one, two] = Regex.scan(~r/^\d+\. .+$/m, text) |> List.flatten()
      assert String.starts_with?(one, "1. ") and one =~ first.url
      assert String.starts_with?(two, "2. ") and two =~ last.url
      stored = brief["metadata"]["proactive_router_context"]
      assert Enum.map(stored["items"], & &1["id"]) == [first.id, last.id]
      refute inspect(stored) =~ omitted.id
      assert length(brief["metadata"]["proactive_thread_versions"]) == 2
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == omitted.id

      {:ok, messages} =
        Conversations.list_group_conversation_messages(c.workspace["default_group_id"], c.home)

      event =
        Enum.find(
          messages,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
        )

      repaired = Jason.decode!(hd(event["content"])["text"])
      assert repaired["text"] == text
      assert repaired["items"] == stored["items"]
      assert one =~ "Dana: [Review release first]"
      refute inspect({text, stored, repaired}) =~ "@example.org"
      refute inspect(repaired) =~ omitted.url
    end

    @tag :daily_list
    test "five selected rows fit with their original links and no section reordering", c do
      rows =
        for size <- [219, 91, 63, 43, 91] |> Enum.with_index(1) do
          {length, n} = size
          t = assign!(c.profile, "fit-#{n}", ~D[2026-12-18], c.now)

          Repo.update!(
            Ecto.Changeset.change(t,
              url: String.pad_trailing(t.url, length, "x"),
              summary: "Check release #{n} " <> String.duplicate("detail ", 10),
              counterpart: "Release engineering"
            )
          )
        end

      ids = Enum.map(rows, & &1.id)
      llm = fn _, _ -> {:ok, selected(ids)} end
      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      urls = Enum.map(rows, & &1.url)
      assert visible_length(text) <= 900
      assert :ok = ProactiveMorningBrief.verify_brief_text(text, MapSet.new(urls))
      assert Enum.map(Regex.scan(~r/\]\(([^)]+)\)/, text), &List.last/1) == urls
      items = brief["metadata"]["proactive_router_context"]["items"]
      assert Enum.map(items, & &1["id"]) == ids
      assert Enum.map(items, & &1["number"]) == [1, 2, 3, 4, 5]

      assert length(Regex.scan(~r/^- /m, text)) == 5
    end

    @tag :daily_list
    test "a trailing backslash cannot break a label and bare web addresses stay out", c do
      t = assign!(c.profile, "label", ~D[2026-12-18], c.now)
      Repo.update!(Ecto.Changeset.change(t, summary: "www.example.org Review\\"))
      assert {:ok, :delivered} = deliver_review(c, use_llm: false)
      text = hd(posted_brief(c)["content"])["text"]
      assert text =~ "1. [Review](#{t.url}) [2026-12-18]"

      assert {:error, :unverified_brief_url} =
               ProactiveMorningBrief.verify_brief_text("www.example.org", MapSet.new())
    end

    for invalid <- ["\t", "(", ")", "\\"] do
      @tag :slice3a
      test "a URL containing #{inspect(invalid)} cannot become a link", c do
        t = assign!(c.profile, "unsafe", ~D[2026-12-18], c.now)
        url = t.url <> unquote(invalid) <> "broken"
        Repo.update!(Ecto.Changeset.change(t, url: url))
        assert {:ok, :delivered} = deliver_review(c, use_llm: false)
        brief = posted_brief(c)
        refute hd(brief["content"])["text"] =~ t.url
        assert [item] = brief["metadata"]["proactive_router_context"]["items"]
        assert is_nil(item["url"])

        assert {:error, :unverified_brief_url} =
                 ProactiveMorningBrief.verify_brief_text("[Review](#{url})", MapSet.new([url]))
      end
    end

    for action <- ["handled", "present"] do
      test "a final #{action} on the same Home key prevents a stale decision", c do
        url = "https://example.org/approval"
        present_decision!(c, "approval", url, false)
        now = SystemsClock.utc_now()
        key = MailInteraction.key("shared", "approval")

        check =
          on_second_check(fn ->
            assert {:ok, _} =
                     ConversationServer.mail_interaction(
                       c.ctx.group_id,
                       c.home,
                       c.owner["id"],
                       c.ctx.agent_id,
                       %{
                         "action" => unquote(action),
                         "key" => key,
                         "owner_id" => c.owner["id"],
                         "account_id" => "shared",
                         "generation" => 1,
                         "automatic" => true,
                         "thread_id" => "approval",
                         "message_id" => "replacement",
                         "text" => "Review approval",
                         "subject" => "Review approval",
                         "source_url" => url,
                         "pool" => "ordinary",
                         "request_id" => "change-approval"
                       }
                     )
          end)

        assert {:ok, :skipped} =
                 deliver_review(%{c | now: now}, use_llm: false, automatic_fn: check)

        {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
        entry = MailInteraction.entries(conv)[key]
        assert entry["generation"] == 2
        assert entry["state"] == if(unquote(action) == "present", do: "active", else: "handled")
        {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)
        refute Enum.any?(messages, &get_in(&1, ["metadata", "proactive_morning_brief"]))
      end
    end

    test "an irreversible decision with only an address still has a numbered source", c do
      url = "https://example.org/account"
      present_decision!(c, "account", url, false, "shared", nil, "alice@example.org")

      assert {:ok, :delivered} =
               deliver_review(%{c | now: SystemsClock.utc_now()}, use_llm: false)

      brief = posted_brief(c)
      text = hd(brief["content"])["text"]
      assert text =~ "[Follow-up](#{url})"
      refute text =~ "alice"

      assert [%{"number" => 1, "url" => ^url, "irreversible" => true}] =
               brief["metadata"]["proactive_router_context"]["items"]
    end

    test "a security patch version cannot hide an irreversible Home decision", c do
      url = "https://example.org/approval"
      subject = "Approve React19 security patch"
      present_decision!(c, "approval", url, false, "shared", nil, subject)

      assert {:ok, :delivered} =
               deliver_review(%{c | now: SystemsClock.utc_now()}, use_llm: false)

      brief = posted_brief(c)
      assert hd(brief["content"])["text"] =~ "[#{subject}](#{url})"

      assert [%{"number" => 1, "url" => ^url, "irreversible" => true}] =
               brief["metadata"]["proactive_router_context"]["items"]
    end

    test "muting the channel at the last check blocks an unchanged Home decision", c do
      url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000000000100"
      present_decision!(c, "approval", url, false)
      check = on_second_check(fn -> mute_release!(c) end)

      assert {:ok, :skipped} =
               deliver_review(%{c | now: SystemsClock.utc_now()},
                 use_llm: false,
                 automatic_fn: check
               )

      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
      entry = MailInteraction.entries(conv)[MailInteraction.key("shared", "approval")]
      assert %{"generation" => 1, "state" => "active"} = entry
      {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)
      refute Enum.any?(messages, &get_in(&1, ["metadata", "proactive_morning_brief"]))
    end

    for change <- [:edit, :mute] do
      @tag :slice3a
      test "a final #{change} of a visible thread prevents the Home write", c do
        t = assign!(c.profile, "latest", nil, c.now)

        t =
          Repo.update!(
            Ecto.Changeset.change(t,
              url: "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000000000100"
            )
          )

        check =
          on_second_check(fn ->
            case unquote(change) do
              :edit ->
                Repo.update!(Ecto.Changeset.change(t, quote: "changed"))

              :mute ->
                mute_release!(c)
            end
          end)

        assert {:ok, :skipped} = deliver_review(c, use_llm: false, automatic_fn: check)
        {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)
        refute Enum.any?(messages, &get_in(&1, ["metadata", "proactive_morning_brief"]))
      end
    end

    test "an empty selection stands without message text", c do
      t = assign!(c.profile, "session", ~D[2026-12-15], DateTime.add(c.now, -5, :day))
      llm = fn _, _ -> {:ok, selected([])} end
      assert {:ok, :empty} = deliver_review(c, llm_fn: llm)
      assert Repo.reload!(t).status == "open"
      assert [pending] = OpenThreads.due_for_recheck(c.profile, c.now)
      assert pending.id == t.id
    end

    test "an empty selection cannot hide a promise added during review", c do
      old = assign!(c.profile, "entry", ~D[2026-12-15], DateTime.add(c.now, -5, :day))

      llm = fn _, _ ->
        t = assign!(c.profile, "notes", ~D[2026-12-18], c.now)
        Repo.update!(Ecto.Changeset.change(t, kind: "promised", summary: "Share the notes"))
        {:ok, selected([])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      text = hd(posted_brief(c)["content"])["text"]
      assert text =~ "Share the notes"
      refute text =~ old.url
      assert Repo.reload!(old).status == "open"
    end

    test "a changed quote invalidates the polished brief even when the visible fields match", c do
      t = assign!(c.profile, "notes", ~D[2026-12-18], c.now)
      t = Repo.update!(Ecto.Changeset.change(t, kind: "promised", quote: "I will send Alpha"))

      llm = fn [_, input], _ ->
        assert [%{"quote" => "I will send Alpha"}] = Jason.decode!(input.content)["openThreads"]

        Repo.update!(
          Ecto.Changeset.change(t,
            quote: "I will send Beta",
            changed_at: DateTime.add(c.now, 1, :second)
          )
        )

        {:ok, draft([{t.id, "I will send [Alpha](item:#{t.id})."}])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      text = hd(posted_brief(c)["content"])["text"]
      refute text =~ "Alpha"
      assert text =~ t.summary
      assert text =~ t.url
      assert Repo.reload!(t).quote == "I will send Beta"
    end

    @tag :slice3a_fix
    test "a blank rendered thread does not take a number", c do
      blank = assign!(c.profile, "blank", nil, c.now)
      Repo.update!(Ecto.Changeset.change(blank, summary: "[]", url: "http://example.org/invalid"))
      kept = assign!(c.profile, "kept", nil, c.now)
      llm = fn _, _ -> {:ok, selected([blank.id, kept.id])} end
      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      brief = posted_brief(c)
      assert [item] = brief["metadata"]["proactive_router_context"]["items"]
      assert item["number"] == 1 and item["id"] == kept.id
      assert hd(brief["content"])["text"] == "Please [Review the plan](#{kept.url})."
    end

    @tag :slice3a_fix
    test "due review deduplicates against the three newest decisions even when the brief promotes a risk",
         c do
      now = SystemsClock.utc_now()
      today = now |> DateTime.shift_zone!(c.profile.timezone) |> DateTime.to_date()
      risk = assign!(c.profile, "records", today, now)
      recent = assign!(c.profile, "c", today, now)
      present_decision!(c, "records", risk.url, false)
      present_decision!(c, "c", recent.url, true)
      for id <- ~w(b a), do: present_decision!(c, id, "https://example.com/release/#{id}", true)

      now = SystemsClock.utc_now()

      assert {:ok, [candidate]} =
               ProactiveMorningBrief.review_due_threads(c.workspace, c.profile, "en",
                 now: now,
                 use_llm: false
               )

      assert candidate["id"] == risk.id

      llm = fn [_, input], _ ->
        brief = Jason.decode!(input.content)
        assert hd(brief["pendingDecisions"])["url"] == risk.url
        assert Enum.any?(brief["pendingDecisions"], &(&1["url"] == recent.url))
        assert Enum.any?(brief["openThreads"], &(&1["id"] == recent.id))
        SystemsRuntime.Proc.send(self(), :reviewed_duplicate)
        {:error, :timeout}
      end

      assert {:ok, :delivered} = deliver_review(%{c | now: now}, llm_fn: llm)
      assert_received :reviewed_duplicate

      assert Enum.count(
               posted_brief(c)["metadata"]["proactive_router_context"]["items"],
               &(&1["url"] == recent.url)
             ) == 1
    end

    for count <- [1, 12] do
      test "an irreversible pending decision survives #{count} expired opportunities on timeout",
           c do
        now = SystemsClock.utc_now()
        today = now |> DateTime.shift_zone!(c.profile.timezone) |> DateTime.to_date()
        earlier = DateTime.add(now, -6, :day)
        risk = assign!(c.profile, "records", Date.add(today, -2), earlier)
        url = String.pad_trailing(risk.url, 424, "a")
        Repo.update!(Ecto.Changeset.change(risk, url: url))
        present_decision!(c, "records", url, false)
        now = SystemsClock.utc_now()

        old =
          for n <- 1..unquote(count) do
            t = assign!(c.profile, "old-#{n}", Date.add(today, -4), earlier)

            Repo.update!(
              Ecto.Changeset.change(t,
                summary: String.pad_trailing(t.summary, 100, "x"),
                counterpart: String.pad_trailing("Operations", 48, "y")
              )
            )
          end

        promise =
          if unquote(count) > 1 do
            t = assign!(c.profile, "notes", Date.add(today, -1), earlier)

            Repo.update!(
              Ecto.Changeset.change(t, kind: "promised", summary: "I will send the notes")
            )
          end

        llm = fn [_, input], _ ->
          assert [%{"url" => ^url}] = Jason.decode!(input.content)["pendingDecisions"]
          {:error, :timeout}
        end

        assert {:ok, :delivered} = deliver_review(%{c | now: now}, llm_fn: llm)
        text = hd(posted_brief(c)["content"])["text"]
        assert text =~ url
        [first | rest] = Regex.scan(~r/\]\(([^)]+)\)/, text) |> Enum.map(&List.last/1)
        assert first == url

        if promise do
          assert hd(rest) == promise.url
          assert length(rest) in 2..8
        else
          assert rest == [hd(old).url]
        end

        assert visible_length(text) <= 900
      end
    end

    test "older assignments cannot crowd promises or renewed risks out of review or fallback",
         c do
      for n <- 1..12,
          do: assign!(c.profile, "old-#{n}", ~D[2026-12-13], DateTime.add(c.now, -6, :day))

      risk = assign!(c.profile, "access", ~D[2026-12-14], c.now)
      promise = assign!(c.profile, "notes", ~D[2026-12-17], DateTime.add(c.now, -3, :day))

      Repo.update!(
        Ecto.Changeset.change(promise, kind: "promised", quote: "I will send the notes")
      )

      llm = fn [_, user], _ ->
        threads = Jason.decode!(user.content)["openThreads"]
        assert length(threads) == 12
        assert Enum.any?(threads, &(&1["id"] == promise.id))
        assert Enum.any?(threads, &(&1["id"] == risk.id))
        {:error, :timeout}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      text = hd(posted_brief(c)["content"])["text"]
      assert text =~ risk.url
      assert text =~ promise.url
    end

    test "a stale selection cannot hide a changed thread", c do
      t = assign!(c.profile, "entry", ~D[2026-12-13], DateTime.add(c.now, -6, :day))

      llm = fn _, _ ->
        Repo.update!(
          Ecto.Changeset.change(t, summary: "Confirm the new slot", due_on: ~D[2026-12-18])
        )

        {:ok, selected([])}
      end

      assert {:ok, :delivered} = deliver_review(c, llm_fn: llm)
      assert hd(posted_brief(c)["content"])["text"] =~ "Confirm the new slot"
      assert Repo.reload!(t).status == "open"
    end

    test "a complete morning review covers all four due versions",
         %{profile: profile, workspace: workspace, now: now} do
      for n <- 1..4, do: assign!(profile, "batch-#{n}", ~D[2026-12-18], now)

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "batch", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: fn _, _ -> {:ok, %{"message" => "", "closes" => []}} end
               )

      assert [] = OpenThreads.due_for_recheck(profile, now)
      assert length(OpenThreads.due_for_recheck(profile, DateTime.add(now, 1, :day))) == 4
    end

    test "expired threads and tracked closures leave the due set", %{profile: profile, now: now} do
      entry = %{
        "thread_key" => "tracked",
        "kind" => "promised",
        "status" => "open",
        "due_on" => ~D[2026-12-18],
        "summary" => "Publish the release",
        "url" => "https://example.com/release",
        "evidence_at" => now
      }

      assert {:ok, _} = OpenThreads.record(profile.id, "shared", "slack", [entry], now: now)
      assert [t] = OpenThreads.due_for_recheck(profile, now)
      assert t.next_recheck_at == now
      assert [] = OpenThreads.due_for_recheck(profile, DateTime.add(now, 46, :day))

      assert {:ok, _} =
               OpenThreads.record(profile.id, "shared", "slack", [], now: now, closed: [t.id])

      assert %{status: "resolved", next_recheck_at: nil} = Repo.reload!(t)
      assert [] = OpenThreads.due_for_recheck(profile, now)
    end

    test "a correction during review cannot become a wake candidate",
         %{workspace: workspace, profile: profile, now: now} do
      t = assign!(profile, "withdrawn", ~D[2026-12-18], now)

      llm = fn _, _ ->
        {:ok, _} = OpenThreads.set_status(profile.id, t.id, "dismissed", now)
        {:ok, %{"message" => "", "closes" => []}}
      end

      assert {:ok, []} =
               ProactiveMorningBrief.review_due_threads(workspace, profile, "en",
                 now: now,
                 llm_fn: llm
               )

      assert Repo.reload!(t).status == "dismissed"
    end
  end

  defp insert_confirmation!(profile, now) do
    url = "https://example.com/confirmed"

    Repo.insert!(%MemberSourceItem{
      profile_id: profile.id,
      source_id: "shared",
      toolkit: "slack",
      item_key: "confirmation",
      url: url,
      app: "Slack",
      title: "Release confirmed",
      excerpt: "Done",
      relationship: "mentioned",
      facts: %{"messageTimestamp" => DateTime.to_iso8601(now)},
      fingerprint: "v1:confirmation",
      baseline: false,
      attention: %{"outcome" => "quiet", "at" => DateTime.to_unix(now, :millisecond)},
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    url
  end

  defp assert_last_read_skips(c, change) do
    now = SystemsClock.utc_now()
    assign!(c.profile, "late-change", DateTime.to_date(now), now)

    read = fn group, home ->
      assert {:ok, _} = change.(group, home, c.owner["id"], DateTime.to_unix(now, :millisecond))
      Conversations.get_group_conversation_record(group, home)
    end

    assert {:ok, :skipped} =
             ProactiveMorningBrief.review_due_threads(c.workspace, c.profile, "en",
               now: now,
               use_llm: false,
               conversation_fn: read
             )
  end

  defp present_decision!(
         c,
         id,
         url,
         reversible,
         account \\ "shared",
         message \\ nil,
         subject \\ nil
       ) do
    group = c.workspace["default_group_id"]
    key = MailInteraction.key(account, id)

    assert {:ok, _} =
             ConversationServer.mail_interaction(
               group,
               c.home,
               c.owner["id"],
               c.ctx.agent_id,
               %{
                 "action" => "present",
                 "key" => key,
                 "account_id" => account,
                 "owner_id" => c.owner["id"],
                 "channel" => "slack",
                 "thread_id" => id,
                 "message_id" => message || "warning-#{id}",
                 "subject" => subject || "Review #{id}",
                 "text" => "Review #{id}",
                 "source_url" => url,
                 "automatic" => true,
                 "assessment" => %{"reversible" => reversible},
                 "urgency" => "high",
                 "pool" => "ordinary",
                 "request_id" => "present-#{id}"
               }
             )

    {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
    entry = MailInteraction.entries(conv)[key]
    assert %{"state" => "active", "automatic" => true, "changed_at" => at} = entry
    now = SystemsClock.utc_now()
    assert (DateTime.to_unix(now, :millisecond) - at) in 0..86_399_999
  end

  defp posted_brief(c) do
    {:ok, messages} =
      Conversations.list_group_conversation_messages(c.workspace["default_group_id"], c.home)

    [brief] = Enum.filter(messages, &get_in(&1, ["metadata", "proactive_morning_brief"]))
    brief
  end

  defp assert_fallback_coverage(c, opts) do
    threads =
      for n <- 1..10 do
        t = assign!(c.profile, "long-#{n}", ~D[2026-12-18], c.now)

        Repo.update!(
          Ecto.Changeset.change(t,
            summary: String.pad_trailing(t.summary, 100, "x"),
            counterpart: "Release engineering"
          )
        )
      end

    assert {:ok, :delivered} = deliver_review(c, opts)

    text = hd(posted_brief(c)["content"])["text"]
    shown = Enum.filter(threads, &String.contains?(text, "(#{&1.url})"))
    assert length(shown) == 5
    assert text =~ "1. Release engineering: [Review release long-"
    pending = OpenThreads.due_for_recheck(c.profile, c.now)

    assert Enum.sort(Enum.map(pending, & &1.id)) ==
             Enum.sort(Enum.map(threads -- shown, & &1.id))
  end

  defp visible_length(text) do
    assert byte_size(text) <= 8192

    text
    |> String.replace(~r/\[([^\]]+)\]\([^)]+\)/, "\\1")
    |> String.replace("**", "")
    |> String.length()
  end

  defp mute_release!(c) do
    assert {:ok, _} =
             ConversationServer.configure_proactive_scope_rule(
               c.ctx.group_id,
               c.home,
               c.owner["id"],
               "slack_channel:C0BEVT4QPC7",
               "muted",
               "#release",
               "mute-release"
             )
  end

  defp on_second_check(action) do
    calls = :atomics.new(1, [])

    fn _, _ ->
      result = if :atomics.add_get(calls, 1, 1) == 2, do: action.()
      {:ok, result != :deny}
    end
  end

  defp selected(ids) do
    draft(
      Enum.map(ids, &{&1, "Please [Review the plan](item:#{&1})."}),
      if(length(ids) > 1, do: "Before lunch:", else: "")
    )
  end

  defp draft(pairs, intro \\ "") do
    %{
      "intro" => intro,
      "items" => Enum.map(pairs, fn {id, text} -> %{"id" => id, "text" => text} end),
      "closes" => []
    }
  end

  defp deliver_review(c, opts) do
    ProactiveMorningBrief.deliver(
      c.workspace,
      c.profile,
      %{id: "review", trigger: "schedule"},
      "en",
      Keyword.put(opts, :now, c.now)
    )
  end

  defp assign!(profile, key, due, now) do
    assert {:ok, :ok} =
             OpenThreads.upsert_assigned(
               profile.id,
               %{
                 source_id: "shared",
                 toolkit: "slack",
                 thread_key: key,
                 summary: "Review release #{key}",
                 url: "https://example.com/release/#{key}",
                 due_on: due,
                 evidence_at: now
               },
               now: now
             )

    Repo.get_by!(Comma.Data.OpenThread, profile_id: profile.id, thread_key: key)
  end

  describe "ProactiveMorningBrief" do
    test "stays strictly silent on an empty day and ignores non-scheduled Routine runs" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 00:00:00.000000Z]

      assert {:ok, :not_scheduled} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-manual", trigger: "manual"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      assert {:ok, :empty} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-empty", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)
      refute Enum.any?(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
    end

    test "leaves matters held by quiet hours to normal delivery and aggregates today's non-solo meetings, open threads, and past-24h scope_brief_only items into one idempotent Home-only brief" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      # 2026-12-18 08:00 Asia/Shanghai == 2026-12-18 00:00 UTC
      now = ~U[2026-12-18 00:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      # 1) Matter held overnight until quiet hours end at 09:00, after this 08:00 brief
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "def_1",
        url: "https://acme.slack.com/archives/C01234567/p1795000001000100",
        app: "Slack",
        title: "Approve release v2.4 hotfix",
        excerpt: "Waiting on your go/no-go before noon",
        relationship: "mentioned_you",
        facts: %{"channelName" => "release"},
        fingerprint: "v3:def1",
        baseline: false,
        attention: %{
          "outcome" => "deferred",
          "role" => "act",
          "reason" => "quiet_hours",
          "judged_reason" => "Release is blocked on your approval",
          "at" => now_ms - 3 * 3_600_000,
          "next_at" => now_ms + 3_600_000
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      # 2) Past-24h scope_brief_only downgraded item (and negative control: scope_muted excluded!)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "bo_1",
        url: "https://acme.slack.com/archives/C01234568/p1795000002000100",
        app: "Slack",
        title: "Weekly marketing digest",
        excerpt: "Campaign clicks up 12%",
        relationship: "in_watched_channel",
        facts: %{"channelName" => "marketing"},
        fingerprint: "v3:bo1",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "at" => now_ms - 5 * 3_600_000,
          "assessment" => %{
            "scope_brief_only" => true,
            "scope_label" => "#marketing"
          }
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "muted_1",
        url: "https://acme.slack.com/archives/C01234569/p1795000003000100",
        app: "Slack",
        title: "Muted noisy bot spam",
        excerpt: "Ignored noise",
        relationship: "in_watched_channel",
        facts: %{"channelName" => "noise"},
        fingerprint: "v3:m1",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "at" => now_ms - 2 * 3_600_000,
          "assessment" => %{"scope_muted" => true}
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ~w(def_1 bo_1 muted_1),
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      # Negative control: items from a disconnected/disabled source must NOT leak into the brief.
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_disabled_slack",
        toolkit: "slack",
        item_key: "disabled_1",
        url: "https://acme.slack.com/archives/C01234570/p1795000004000100",
        app: "Slack",
        title: "Disconnected workspace secret",
        excerpt: "Should never appear",
        relationship: "mentioned_you",
        facts: %{"channelName" => "private"},
        fingerprint: "v3:dis1",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "at" => now_ms - 3_600_000,
          "assessment" => %{"scope_brief_only" => true, "scope_label" => "#private"}
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_disabled_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["disabled_1"],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      # Negative control: active Home MailInteraction entries from a disabled source or code pool
      # must NEVER leak into the morning brief.
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_disabled_gmail", "t_disabled"),
          "owner_id" => owner["id"],
          "account_id" => "src_disabled_gmail",
          "channel" => "gmail",
          "thread_id" => "t_disabled",
          "message_id" => "m_disabled",
          "subject" => "Disabled Gmail thread",
          "text" => "Disabled Gmail thread",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/disabled_1",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "request_id" => "req-brief-disabled-home"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_slack", "t_code"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_code",
          "message_id" => "m_code",
          "subject" => "Your verification code is 123-456",
          "text" => "Your verification code is 123-456",
          "source_url" => "https://acme.slack.com/archives/C01234567/p1795000099000100",
          "automatic" => true,
          "urgency" => "critical",
          "pool" => "code",
          "request_id" => "req-brief-code-home"
        })

      # An unacted Home matter from an enabled source is a pending decision.
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_slack", "t_vendor"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_vendor",
          "message_id" => "m_vendor",
          "subject" => "Pick the vendor contract",
          "text" => "Pick the vendor contract",
          "source_url" => "https://acme.slack.com/archives/C01234567/p1795000098000100",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "request_id" => "req-brief-vendor-home"
        })

      # 3) Today's non-solo meeting at 10:00 Asia/Shanghai (02:00 UTC) + solo focus block (excluded)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_1",
        url: "https://calendar.google.com/event?eid=design_review",
        app: "Google Calendar",
        title: "Q1 Roadmap Design Review",
        excerpt: "Align on Q1 milestones",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T02:00:00Z"},
          "end" => %{"dateTime" => "2026-12-18T03:00:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Alice, Bob"
        },
        fingerprint: "v3:mtg1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_solo",
        url: "https://calendar.google.com/event?eid=solo_focus",
        app: "Google Calendar",
        title: "Solo Focus Block",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T04:00:00Z"},
          "end" => %{"dateTime" => "2026-12-18T05:00:00Z"},
          "attendeeCount" => 0
        },
        fingerprint: "v3:solo",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_midnight_next_day",
        url: "https://calendar.google.com/event?eid=next_day_midnight",
        app: "Google Calendar",
        title: "Tomorrow Midnight Kickoff",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T16:00:00Z"},
          "end" => %{"dateTime" => "2026-12-18T16:30:00Z"},
          "attendeeCount" => 3
        },
        fingerprint: "v3:midnight_next",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        app: "Google Calendar",
        current_keys: ~w(mtg_1 mtg_solo mtg_midnight_next_day),
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      # 4) Actionable open thread (promised, due today) + negative control OTP open thread
      {:ok, %{open: 2}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01234567:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send updated pricing sheet to Ian",
              "quote" => "I'll send the sheet tomorrow",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01234567/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -20 * 3_600, :second)
            },
            %{
              "thread_key" => "C01234567:1795000000.000200",
              "kind" => "promised",
              "status" => "open",
              "summary" => "跟进登录验证码 123-456",
              "quote" => "验证码 123-456",
              "counterpart" => "Ops",
              "url" => "https://acme.slack.com/archives/C01234567/p1795000000000200",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -2 * 3_600, :second)
            }
          ],
          now: now
        )

      # Even if optional LLM polish attempts markdown-label URL smuggling, deliver/5 falls back
      # cleanly to the verified deterministic template!
      bad_llm = fn _msgs, _opts ->
        {:ok,
         %{
           "message" =>
             "See [https://evil.invalid/phish](https://acme.slack.com/archives/C01234568/p1795000002000100) today!"
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-1", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 llm_fn: bad_llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msgs =
        Enum.filter(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      assert length(brief_msgs) == 1
      [brief_msg] = brief_msgs
      assert brief_msg["delivery_filter"] == %{"participant_ids" => []}
      text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]

      assert text =~ "2026-12-18"
      assert text =~ "Pick the vendor contract"
      refute text =~ "Approve release v2.4 hotfix"
      assert text =~ "10:00"
      assert text =~ "Q1 Roadmap Design Review"
      assert text =~ "Send updated pricing sheet to Ian"
      assert text =~ "Weekly marketing digest"
      refute text =~ "Solo Focus Block"
      refute text =~ "Tomorrow Midnight Kickoff"
      refute text =~ "Muted noisy bot spam"
      refute text =~ "Disconnected workspace secret"
      refute text =~ "Disabled Gmail thread"
      refute text =~ "123-456"
      refute text =~ "evil.invalid"
      assert visible_length(text) <= 900

      # Structured no_wake router_context app_event persisted for Home follow-up continuity.
      ctx_event =
        Enum.find(
          msgs,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
        )

      assert is_map(ctx_event)
      assert get_in(ctx_event, ["metadata", "context_only"]) == true
      refute inspect(ctx_event) =~ "123-456"
      refute inspect(ctx_event) =~ "Tomorrow Midnight Kickoff"
      refute inspect(ctx_event) =~ "Approve release v2.4 hotfix"

      # The brief leaves the held matter waiting for its own delivery at 09:00.
      held = Repo.get_by!(MemberSourceItem, profile_id: profile.id, item_key: "def_1")
      assert %{"outcome" => "deferred", "next_at" => next_at} = held.attention
      assert next_at == now_ms + 3_600_000

      # Router context must carry the displayed order and full brief text even though
      # ConversationServer.append_group_conversation_agent_message returns a receipt only.
      ctx_json = Enum.find(ctx_event["content"], &(&1["type"] == "text"))["text"]
      router_ctx = Jason.decode!(ctx_json)
      assert router_ctx["event"] == "proactive_morning_brief_posted"
      assert router_ctx["text"] == text

      assert Enum.map(router_ctx["items"], & &1["url"]) ==
               Enum.map(Regex.scan(~r/\]\(([^)]+)\)/, text), &List.last/1)

      assert Enum.map(router_ctx["items"], & &1["number"]) ==
               Enum.to_list(1..length(router_ctx["items"]))

      # Zero new MailInteraction.entries pollution: only the 3 pre-seeded entries remain.
      {:ok, home_conv} = Conversations.get_group_conversation_record(group_id, home)
      assert 3 == map_size(MailInteraction.entries(home_conv))

      # Idempotency per local date: second run on same local date does NOT duplicate.
      assert {:ok, :already_delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-2", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      # Automatic messages OFF -> skipped on next local day.
      {:ok, _} =
        ConversationServer.configure_proactive(
          group_id,
          home,
          owner["id"],
          false,
          "req-off-brief"
        )

      next_day = DateTime.add(now, 86_400, :second)

      assert {:ok, :skipped} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sched-next", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: next_day,
                 use_llm: false
               )
    end

    test "numbers a selected thread with its original link and skips multi-member team workspaces" do
      {owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 08:00:00.000000Z]

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack_2",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_slack_2",
          "slack",
          [
            %{
              "thread_key" => "C09999999:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Share launch checklist with Maya",
              "quote" => "Will share today",
              "counterpart" => "Maya",
              "url" => "https://acme.slack.com/archives/C09999999/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -3_600, :second)
            }
          ],
          now: now
        )

      good_llm = fn [_, user], _opts ->
        [thread] = Jason.decode!(user.content)["openThreads"]

        {:ok, draft([{thread["id"], "Share launch checklist"}])}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-good-llm", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: good_llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      assert text =~ "1. [Share launch checklist with Maya]"
      assert text =~ "https://acme.slack.com/archives/C09999999/p1795000000000100"

      # Multi-member team workspace is skipped (personal brief stays sole-owner only).
      {:ok, teammate} =
        Accounts.create_user(%{
          "email" =>
            "teammate-brief-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
        })

      {:ok, _member} =
        Comma.Repo.insert(%Comma.Data.WorkspaceMembership{
          workspace_id: workspace["id"],
          user_id: teammate["id"],
          role: "member",
          status: "active"
        })

      next_day = DateTime.add(now, 86_400, :second)

      assert {:ok, :skipped} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-team-skip", trigger: "schedule"},
                 %{},
                 "en",
                 now: next_day,
                 use_llm: false
               )

      assert is_map(owner)
    end

    test "rejects empty header-only LLM polish, skips if a used source is disabled mid-polish, repairs router_context on retry, and bounds remaining_today_ms strictly to local midnight" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 00:00:00.000000Z]

      # At 23:40 Asia/Shanghai (15:40 UTC), remaining_today_ms must be 20 min, not 1h.
      late_utc = ~U[2026-12-18 15:40:00.000000Z]
      {:ok, late_local} = DateTime.shift_zone(late_utc, "Asia/Shanghai")

      assert 20 * 60_000 ==
               ProactiveMorningBrief.remaining_today_ms(
                 late_local,
                 "Asia/Shanghai",
                 DateTime.to_unix(late_utc, :millisecond)
               )

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_mid_1",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_mid_1",
          "slack",
          [
            %{
              "thread_key" => "C08888888:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send launch summary to Leo",
              "quote" => "Will send today",
              "counterpart" => "Leo",
              "url" => "https://acme.slack.com/archives/C08888888/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -3_600, :second)
            }
          ],
          now: now
        )

      # Header-only polish is rejected -> falls back to verified deterministic template,
      # and router_context failure is repaired on retry without duplicating Home message.
      header_only_llm = fn _, _ -> {:ok, %{"message" => "**今日晨报（2026-12-18）**"}} end

      assert {:error, {:router_context_failed, :unavailable}} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-hdr", trigger: "schedule"},
                 "zh-CN",
                 now: now,
                 llm_fn: header_only_llm,
                 ctx_fn: fn _, _, _, _ -> {:error, :unavailable} end
               )

      assert {:ok, :already_delivered} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-hdr-retry", trigger: "schedule"},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msgs =
        Enum.filter(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      assert length(brief_msgs) == 1
      text = Enum.find(hd(brief_msgs)["content"], &(&1["type"] == "text"))["text"]
      assert text =~ "Send launch summary to Leo"

      assert 1 ==
               Enum.count(
                 msgs,
                 &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
               )

      # Disabling the used source mid-polish skips delivery cleanly on the next day.
      next_day = DateTime.add(now, 86_400, :second)

      disabling_llm = fn _, _ ->
        profile
        |> Ecto.Changeset.change(%{sources: []})
        |> Repo.update!()

        {:ok,
         %{
           "message" =>
             "Morning: [Send launch summary to Leo](https://acme.slack.com/archives/C08888888/p1795000000000100)"
         }}
      end

      assert {:ok, :skipped} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-disable-mid", trigger: "schedule"},
                 "en",
                 now: next_day,
                 llm_fn: disabling_llm
               )
    end

    test "Oban worker retries router_context repair once with pinned local_date, and skips repair if a winning source was disabled before retry" do
      {_owner, _workspace, profile, _ctx, home} = setup_owner_workspace("Asia/Shanghai")
      now = ~U[2026-12-18 00:00:00.000000Z]
      parent = SystemsRuntime.Proc.self()

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_oban_1",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_oban_1",
          "slack",
          [
            %{
              "thread_key" => "C07777777:1795000000.000100",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send API spec to Nina",
              "quote" => "Sending today",
              "counterpart" => "Nina",
              "url" => "https://acme.slack.com/archives/C07777777/p1795000000000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -3_600, :second)
            }
          ],
          now: now
        )

      # Scheduled Routine publication enqueues one deduplicated Oban job pinned to 2026-12-18.
      assert {:ok, job} =
               ProactiveMorningBrief.maybe_enqueue(
                 profile,
                 %{id: "run-oban-1", trigger: "schedule"},
                 "en",
                 now: now
               )

      assert {:ok, _} =
               ProactiveMorningBrief.maybe_enqueue(
                 profile,
                 %{id: "run-oban-dup", trigger: "schedule"},
                 "en",
                 now: now
               )

      assert 1 ==
               Repo.aggregate(
                 from(j in Oban.Job,
                   where:
                     j.worker == "CommaWeb.ProactiveMorningBrief" and
                       fragment("?->>'profile_id' = ?", j.args, ^profile.id)
                 ),
                 :count
               )

      llm_fn = fn _, _ ->
        SystemsRuntime.Proc.send(parent, :oban_brief_llm)

        {:ok,
         %{
           "message" =>
             "Morning! Follow up: [Send API spec to Nina](https://acme.slack.com/archives/C07777777/p1795000000000100)"
         }}
      end

      # Attempt 1: Home commits, router_context fails -> worker returns error for Oban retry.
      assert {:error, {:router_context_failed, :unavailable}} =
               ProactiveMorningBrief.perform_job(job,
                 now: now,
                 llm_fn: llm_fn,
                 ctx_fn: fn _, _, _, _ -> {:error, :unavailable} end
               )

      assert_received :oban_brief_llm

      # Attempt 2: transient Home read error (:unavailable) propagates as retryable error
      # instead of collapsing to :ok/:skipped.
      assert {:error, :unavailable} =
               ProactiveMorningBrief.perform_job(job,
                 now: now,
                 llm_fn: llm_fn,
                 automatic_fn: fn _, _ -> {:error, :unavailable} end
               )

      refute_received :oban_brief_llm

      # Attempt 3: recovers and repairs router_context cleanly with ZERO second LLM call.
      assert :ok = ProactiveMorningBrief.perform_job(job, now: now, llm_fn: llm_fn)
      refute_received :oban_brief_llm

      {:ok, ws} = Comma.Workspaces.get(profile.workspace_id)
      group_id = ws["default_group_id"]
      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      assert 1 ==
               Enum.count(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      assert 1 ==
               Enum.count(
                 msgs,
                 &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
               )

      # Next day: if Home committed and router_context failed, disabling the winning source
      # before Oban retry MUST skip router_context repair (never leak disabled source to Router).
      next_day = DateTime.add(now, 86_400, :second)

      assert {:ok, job2} =
               ProactiveMorningBrief.maybe_enqueue(
                 profile,
                 %{id: "run-oban-2", trigger: "schedule"},
                 "en",
                 now: next_day
               )

      assert {:error, {:router_context_failed, :unavailable}} =
               ProactiveMorningBrief.perform_job(job2,
                 now: next_day,
                 use_llm: false,
                 ctx_fn: fn _, _, _, _ -> {:error, :unavailable} end
               )

      profile
      |> Ecto.Changeset.change(%{sources: []})
      |> Repo.update!()

      assert :ok =
               ProactiveMorningBrief.perform_job(job2,
                 now: next_day,
                 use_llm: false,
                 ctx_fn: fn _, _, _, _ ->
                   SystemsRuntime.Proc.send(parent, :unexpected_disabled_repair_ctx)
                   {:ok, %{}}
                 end
               )

      refute_received :unexpected_disabled_repair_ctx
    end

    test "parses Outlook naive dateTime + timeZone meetings via ProactiveKernel (keeping same-day 10:05 and excluding next-day 00:00)" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-18 08:00:00.000000Z]

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_outlook_cal",
              "toolkit" => "outlook",
              "appId" => "outlook",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_outlook_cal",
        toolkit: "outlook",
        item_key: "out_same_day",
        url: "https://outlook.office.com/calendar/item/same_day",
        app: "Outlook",
        title: "Outlook Architecture Sync",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-18T10:05:00", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-12-18T10:35:00", "timeZone" => "UTC"},
          "attendeeCount" => 3
        },
        fingerprint: "v3:out_same",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_outlook_cal",
        toolkit: "outlook",
        item_key: "out_next_midnight",
        url: "https://outlook.office.com/calendar/item/next_mid",
        app: "Outlook",
        title: "Outlook Next Day Midnight",
        excerpt: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-19T00:00:00", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2026-12-19T00:30:00", "timeZone" => "UTC"},
          "attendeeCount" => 3
        },
        fingerprint: "v3:out_next",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_outlook_cal",
        toolkit: "outlook",
        app: "Outlook",
        current_keys: ~w(out_same_day out_next_midnight),
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      assert {:ok, :delivered} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-outlook-cal", trigger: "schedule"},
                 "en",
                 now: now,
                 use_llm: false
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      assert text =~ "10:05"
      assert text =~ "Outlook Architecture Sync"
      refute text =~ "Outlook Next Day Midnight"
    end

    test "excludes digitless mail OTP subjects, strips Slack angle-bracket links cleanly, deduplicates open threads against pending decisions, and preserves readable summaries" do
      {owner, _workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      now = ~U[2026-12-18 01:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      {:ok, ws} = Comma.Workspaces.get(profile.workspace_id)
      group_id = ws["default_group_id"]

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_mail",
              "toolkit" => "gmail",
              "appId" => "gmail",
              "enabled" => true
            },
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

      # 1. Digitless HTML-only OTP mail in active MailInteraction (must be excluded).
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_mail", "otp_thread_1"),
          "owner_id" => owner["id"],
          "account_id" => "src_mail",
          "channel" => "gmail",
          "thread_id" => "otp_thread_1",
          "message_id" => "otp_msg_1",
          "subject" => "Your PopVPN Verification Code",
          "text" => "Your PopVPN Verification Code",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/otp1",
          "request_id" => "present:otp1"
        })

      # 2. Active Slack item with raw <https://...> link and long English summary (no <> leftover, clean ellipsis).
      slack_url = "https://afk-ai.slack.com/archives/C01234567/p1797569118357699"
      sl_key = MailInteraction.key("src_slack", "sl_thread_1")

      {:ok, p_slack} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => sl_key,
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "sl_thread_1",
          "message_id" => "sl_msg_1",
          "subject" => "已合入并出包：修复 PR：<https://github.com/AFK-surf/Cue/pull/8094> \uE005",
          "text" => "已合入并出包：修复 PR：<https://github.com/AFK-surf/Cue/pull/8094> \uE005",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "source_url" => slack_url,
          "request_id" => "present:sl1"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "notify",
          "key" => sl_key,
          "generation" => p_slack["generation"],
          "request_id" => "notify:sl1",
          "reason" =>
            "claude-monoid reported that both Windows and macOS installers finished building cleanly"
        })

      # 3. Active Gmail matter that ALSO exists in OpenThreads -> must appear once, not twice.
      shared_url = "https://mail.google.com/mail/u/0/#inbox/shared_netflix_1"

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_mail", "nf_thread_1"),
          "owner_id" => owner["id"],
          "account_id" => "src_mail",
          "channel" => "gmail",
          "thread_id" => "nf_thread_1",
          "message_id" => "nf_msg_1",
          "subject" => "Reactivate Netflix subscription",
          "text" => "Reactivate Netflix subscription",
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "source_url" => shared_url,
          "request_id" => "present:nf1"
        })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_mail",
        toolkit: "gmail",
        app: "Gmail",
        current_keys: [],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      {:ok, %{open: 2}} =
        OpenThreads.record(
          profile.id,
          "src_mail",
          "gmail",
          [
            %{
              "thread_key" => "nf_thread_1",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Reactivate Netflix subscription",
              "quote" => "Reactivate Netflix subscription",
              "counterpart" => "Netflix",
              "url" => shared_url,
              "due_on" => ~D[2026-12-19],
              "evidence_at" => now
            },
            %{
              "thread_key" => "otp_thread_2",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Your OTP",
              "quote" => "Your OTP",
              "counterpart" => "Auth",
              "url" => "https://mail.google.com/mail/u/0/#inbox/your_otp_1",
              "due_on" => ~D[2026-12-19],
              "evidence_at" => now
            }
          ],
          now: now
        )

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: [],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      {:ok, %{open: 3}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "sl_thread_query_variant",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Same Slack message with thread_ts query",
              "quote" => "Same Slack message",
              "counterpart" => "Monoid",
              "url" => slack_url <> "?thread_ts=1797561096.162839&cid=C01234567",
              "due_on" => ~D[2026-12-19],
              "evidence_at" => now
            }
          ],
          now: now
        )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      local_now = DateTime.shift_zone!(now, "Asia/Shanghai")

      sections =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      # Digitless OTP mail excluded; duplicate OpenThread URL excluded.
      refute Enum.any?(sections.pending_decisions, &(&1["title"] =~ "PopVPN"))
      assert sections.open_threads == []

      {:ok, rendered} = ProactiveMorningBrief.render_deterministic(sections, "2026-12-18", true)
      refute rendered =~ "PopVPN"
      refute rendered =~ "<>"
      refute rendered =~ "\uE005"
      assert rendered =~ "both Windows and macOS installers finished building cleanly"
    end

    # `held_h`: hours from the arrival at 23:00 to the end of the hold. `after_ms`: when the
    # brief runs, from that end.
    for {name, held_h, after_ms} <- [
          {"on the latest page", 10, -3_600_000},
          {"off the latest page", 10, -3_600_000},
          {"behind 60 newer deferred items", 10, -3_600_000},
          {"after a quiet window of days, before the check runs", 59, 2_000}
        ] do
      @tag held: {name, held_h, after_ms}
      test "a held obligation stays out of the brief with the open thread it left: #{name}",
           %{held: {name, held_h, after_ms}} do
        assert_held_obligation_waits(name, held_h, after_ms)
      end
    end

    test "a withdrawn mail no longer hides its follow-up" do
      {_owner, _workspace, profile, _ctx, _home} = setup_owner_workspace("Etc/UTC")
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)
      url = "https://mail.google.com/mail/u/0/#inbox/archived"

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [%{"connectionId" => "src_mail", "toolkit" => "gmail", "enabled" => true}]
        })
        |> Repo.update!()

      state =
        Repo.insert!(%MemberSourceState{
          profile_id: profile.id,
          source_id: "src_mail",
          toolkit: "gmail",
          app: "Gmail",
          bound: %{"truncated" => false},
          current_keys: ["archived"],
          collected_at: now,
          baseline_at: now,
          attempted_at: now
        })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_mail",
        toolkit: "gmail",
        app: "Gmail",
        item_key: "archived",
        fingerprint: "v3:archived",
        url: url,
        title: "Send the invoice",
        relationship: "direct_email",
        baseline: false,
        attention: %{
          "outcome" => "deferred",
          "reason" => "quiet_hours",
          "at" => now_ms - 3_600_000,
          "next_at" => now_ms + 3_600_000
        },
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_mail",
          "gmail",
          [
            %{
              "thread_key" => "archived",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send the invoice",
              "quote" => "Send the invoice",
              "url" => url,
              "evidence_at" => now
            }
          ],
          now: now
        )

      follow_ups = fn ->
        profile
        |> ProactiveMorningBrief.gather_sections(%{}, now, now_ms, now, "Etc/UTC")
        |> Map.fetch!(:open_threads)
        |> Enum.map(& &1["url"])
      end

      assert follow_ups.() == []

      # A complete mailbox read no longer returns the mail: nothing will deliver it.
      state |> Ecto.Changeset.change(current_keys: []) |> Repo.update!()
      assert follow_ups.() == [url]
    end

    test "excludes signal and prep matters from pending_decisions without shadowing matching open_threads" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["deferred_ordinary_1"],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      signal_url = "https://afk-ai.slack.com/archives/C0BAJ7A71H8/p1797584733356529"
      prep_url = "https://calendar.google.com/calendar/event?eid=meeting-prep-1"
      legacy_signal_url = "https://afk-ai.slack.com/archives/C0BAJ7A71H8/p1797584733359999"
      decision_url = "https://afk-ai.slack.com/archives/C0CS287C316/p1797583807334609"

      # 1. Active Home MailInteraction with pool="signal" must NOT enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_signal_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_signal_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_signal_1",
          "message_id" => "msg_signal_1",
          "subject" => "Windows cutover live (FYI status update)",
          "source_url" => signal_url,
          "pool" => "signal",
          "urgency" => "normal",
          "decision" => "signal",
          "reason" => "Cutover shipped; asks nothing of owner",
          "assessment" => %{"signal" => true, "role" => "reference"},
          "text" => "Windows cutover is live."
        })

      # 2. Active Home MailInteraction with pool="prep" must NOT enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_prep_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_prep_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_prep_1",
          "message_id" => "msg_prep_1",
          "subject" => "Stand-up in 20 minutes",
          "source_url" => prep_url,
          "pool" => "prep",
          "urgency" => "normal",
          "decision" => "signal",
          "reason" => "Pre-meeting brief",
          "assessment" => %{"prep" => true, "signal" => true},
          "text" => "Stand-up starts soon."
        })

      # 2b. Legacy nil-pool MailInteraction with assessment.signal=true must NOT enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_legacy_signal_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_legacy_signal_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_legacy_signal_1",
          "message_id" => "msg_legacy_signal_1",
          "subject" => "Beta build shipped cleanly",
          "source_url" => legacy_signal_url,
          "urgency" => "normal",
          "decision" => "signal",
          "reason" => "Status update only",
          "assessment" => %{"signal" => true},
          "text" => "Beta shipped."
        })

      # 3. Active Home MailInteraction with pool="ordinary" MUST enter pending_decisions
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "automatic" => true,
          "key" => MailInteraction.key("src_slack", "mi_decision_1"),
          "owner_id" => owner["id"],
          "request_id" => "req_decision_1",
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "mi_decision_1",
          "message_id" => "msg_decision_1",
          "subject" => "Approve PR #13780 for tonight's release?",
          "source_url" => decision_url,
          "pool" => "ordinary",
          "urgency" => "high",
          "decision" => "interrupt",
          "reason" => "Waiting on owner release decision",
          "assessment" => %{"role" => "act"},
          "text" => "Need your go/no-go."
        })

      # 4. An ordinary matter that quiet hours hold must NOT enter: it is delivered when they end
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        item_key: "deferred_ordinary_1",
        fingerprint: "fp_deferred_ordinary_1",
        title: "Sign off staging rollback checklist",
        excerpt: "Waiting on your go/no-go before window closes",
        url: "https://afk-ai.slack.com/archives/C0C8DGLFR5G/p1797584841263999",
        relationship: "mentioned_you",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now,
        attention: %{
          "outcome" => "deferred",
          "pool" => "ordinary",
          "decision" => "interrupt",
          "reason" => "quiet_hours",
          "at" => now_ms - 120_000,
          "assessment" => %{"role" => "act"}
        }
      })

      # 5. Real OpenThread on the same URL as the excluded signal item must NOT be shadowed
      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "ot_not_shadowed_by_signal",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Confirm Mac cutover timeline next week",
              "quote" => "I will confirm Mac cutover next week",
              "counterpart" => "Team",
              "url" => signal_url,
              "due_on" => Date.add(DateTime.to_date(now), 4),
              "evidence_at" => now
            }
          ],
          now: now
        )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      local_now = DateTime.shift_zone!(now, "Asia/Shanghai")

      sections =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      assert Enum.map(sections.pending_decisions, & &1["url"]) == [decision_url]
      assert Enum.map(sections.open_threads, & &1["url"]) == [signal_url]
    end

    test "a year-like number beside a verification cue is treated as a code" do
      {_owner, _workspace, profile, _ctx, _home} = setup_owner_workspace("Asia/Shanghai")
      now = ~U[2026-12-18 00:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
        })
        |> Repo.update!()

      titles = [
        "Use 2026 as your MFA code",
        "2FA code for sign-in: 2026",
        "Enter 2026 for 2FA",
        "OTP for sign-in: 2026",
        "Plan the 2026 rollout"
      ]

      for {title, index} <- Enum.with_index(titles) do
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          item_key: "year-#{index}",
          url: "https://acme.slack.com/archives/C01234567/p179500000#{index}000300",
          app: "Slack",
          title: title,
          excerpt: "",
          relationship: "mentioned_you",
          facts: %{},
          fingerprint: "v3:year-#{index}",
          baseline: false,
          attention: %{
            "outcome" => "quiet",
            "at" => now_ms - 3_600_000,
            "assessment" => %{"scope_brief_only" => true}
          },
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now
        })
      end

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: for(index <- 0..4, do: "year-#{index}"),
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      sections =
        ProactiveMorningBrief.gather_sections(profile, %{}, now, now_ms, now, "Etc/UTC")

      assert Enum.map(sections.brief_only_items, & &1["title"]) == ["Plan the 2026 rollout"]
    end

    test "visible graphemes and UTF-8 bytes have independent inclusive limits" do
      url = String.pad_trailing("https://example.com/", 512, "x")
      allowed = MapSet.new([url])
      visible = "**Morning**\n" <> String.duplicate("👍🏽", 886) <> "[Source](#{url})"
      assert visible_length(visible) == 900
      assert :ok = ProactiveMorningBrief.verify_brief_text(visible, allowed)

      assert {:error, :brief_too_long} =
               ProactiveMorningBrief.verify_brief_text(visible <> "x", allowed)

      raw = "ab" <> String.duplicate("\u0301", 4095)
      assert :ok = ProactiveMorningBrief.verify_brief_text(raw, allowed)

      assert {:error, :brief_too_long} =
               ProactiveMorningBrief.verify_brief_text(raw <> "x", allowed)

      assert {:error, :unverified_brief_url} =
               ProactiveMorningBrief.verify_brief_text(
                 "[Source](#{url}x)",
                 MapSet.new([url <> "x"])
               )
    end

    test "each numbered line must carry exactly its own link, including rows without a URL" do
      a = "https://example.org/1"
      b = "https://example.org/2"
      items = [%{"number" => 1, "url" => a}, %{"number" => 2}, %{"number" => 3, "url" => b}]
      verify = &ProactiveMorningBrief.verify_brief_text(&1, MapSet.new([a, b]), items)
      text = "1. [Source](#{a})\n2. No link\n3. [Source](#{b})"
      assert :ok = verify.(text)
      assert :ok = verify.(String.replace(text, "\n", "\r\n"))

      for invalid <- [
            text <> "\n[Source](#{a})",
            text <> "\r\n#{b}",
            String.replace(text, "No link", "[x]()"),
            String.replace(text, "[Source](#{a})", "[](#{a})"),
            String.replace(text, "[Source](#{a})", "Missing"),
            String.replace(text, "[Source](#{a})", "[Broken\\](#{a}) elsewhere"),
            "1. [Source](#{b})\n2. No link\n3. [Source](#{a})",
            String.replace(text, "2.", "3."),
            String.replace(text, "No link", "[Source](#{a})"),
            text <> " [Source](#{b})",
            text <> " #{a}"
          ] do
        assert {:error, :unverified_brief_row} = verify.(invalid)
      end
    end

    @tag :human_brief
    test "complete names and Unicode word boundaries survive projection" do
      first = String.duplicate("A", 40)
      next = String.duplicate("B", 25)

      sections = %{
        pending_decisions: [
          %{"title" => "Report", "summary" => String.duplicate("word ", 47) <> "παράδειγμα"}
        ],
        meetings: [%{"title" => "Planning", "attendees" => first <> ", " <> next}],
        open_threads: [],
        brief_only_items: []
      }

      assert {:ok, text} =
               ProactiveMorningBrief.render_deterministic(sections, "2026-12-18", false)

      assert text =~ "Planning (#{first})"
      refute text =~ "παρά"
    end

    @tag :human_brief
    test "fallback preserves action, meeting, names and whole words ahead of undated chat" do
      sections = %{
        pending_decisions: [
          %{
            "title" => "Check account",
            "summary" => String.duplicate("word ", 19) <> "unless notified",
            "url" => "https://example.org/account"
          }
        ],
        meetings: [
          %{
            "title" => "Planning",
            "time" => "11:00",
            "attendees" => "a@example.org, b@example.org, , Lee <lee@example.org>, Sam",
            "url" => "https://example.org/meet"
          },
          %{"title" => "Review", "time" => "12:00", "attendees" => "a@example.org, b@example.org"}
        ],
        open_threads: for(n <- 1..10, do: %{"kind" => "promised", "summary" => "Chat #{n}"}),
        brief_only_items: []
      }

      assert {:ok, text} =
               ProactiveMorningBrief.render_deterministic(sections, "2026-12-18", false)

      assert text =~ "[Check account](https://example.org/account)"
      assert text =~ "11:00 [Planning](https://example.org/meet) (Lee, Sam)"
      assert text =~ "12:00 Review"
      refute text =~ ~r/\(,|（,|@|Review ?[（(]|unles\b|Source/
      refute text =~ "…"
      assert text =~ "unless notified"
      assert text =~ "Tell me which item"
      assert length(Regex.scan(~r/^\d+\. /m, text)) == 5
    end

    test "a second selected thread fits before a second verbose decision" do
      url = "https://example.com/" <> String.duplicate("a", 225)

      sections = %{
        pending_decisions: for(n <- 1..2, do: %{"title" => "Decide", "url" => "#{url}/#{n}"}),
        meetings: [%{"title" => "Planning", "url" => "https://example.com/plan"}],
        open_threads: [
          %{"kind" => "assigned", "summary" => "Check access", "url" => "#{url}/access"},
          %{"kind" => "promised", "summary" => "Send notes (draft)", "url" => "#{url}/notes"}
        ],
        brief_only_items: []
      }

      assert {:ok, text} =
               ProactiveMorningBrief.render_deterministic(sections, "2026-12-18", false)

      assert visible_length(text) <= 900
      assert text =~ "#{url}/access"
      assert text =~ "#{url}/notes"
      assert text =~ "Send notes (draft)"
      assert text =~ "Planning"

      older = %{"kind" => "assigned", "summary" => "Earlier slot", "url" => "#{url}/first"}
      crowded = %{sections | open_threads: [older | sections.open_threads]}

      assert {:ok, text} =
               ProactiveMorningBrief.render_deterministic(crowded, "2026-12-18", false)

      assert text =~ "#{url}/notes"
    end

    test "render_deterministic balances budget across non-empty sections so verbose decisions never crowd out meetings or open_threads" do
      long_summary =
        "Review the latest draft and confirm the final rollout schedule with the release team."

      sections = %{
        pending_decisions:
          for i <- 1..3 do
            %{
              "title" =>
                "Pending decision item number #{i} with long realistic Slack subject text",
              "url" =>
                "https://afk-ai.slack.com/archives/C0CS287C316/p179758380733460#{i}?thread_ts=1797473579.55767#{i}",
              "summary" => long_summary
            }
          end,
        meetings: [
          %{
            "time" => "10:30",
            "title" => "Weekly product sync",
            "url" => "https://calendar.google.com/calendar/event?eid=sync-1030",
            "attendees" => "Alex, Sam"
          },
          %{
            "time" => "14:00",
            "title" => "Architecture review",
            "url" => "https://calendar.google.com/calendar/event?eid=arch-1400",
            "attendees" => "Lena"
          }
        ],
        open_threads: [
          %{
            "summary" => "Arc is sunsetting in 7 days — export spaces",
            "url" => "https://outlook.live.com/owa/?ItemID=arc-sunset-2026-12-22",
            "counterpart" => "Arc",
            "due_on" => "2026-12-22"
          },
          %{
            "summary" => "Build new kernel host version",
            "url" => "https://afk-ai.slack.com/archives/C0BEVT4QPC7/p1797575404363639",
            "counterpart" => "catsjuice",
            "due_on" => nil
          }
        ],
        brief_only_items: [
          %{
            "scope_label" => "#builds",
            "title" => "Nightly build digest",
            "url" => "https://afk-ai.slack.com/archives/C0BUILDS001/p1797580000000001"
          }
        ]
      }

      {:ok, rendered} = ProactiveMorningBrief.render_deterministic(sections, "2026-12-18", false)

      assert visible_length(rendered) <= 900
      assert rendered =~ "Pending decision"
      assert rendered =~ "10:30"
      assert rendered =~ "Arc is sunsetting"
      refute rendered =~ "Nightly build digest"
      refute String.ends_with?(rendered, ":")
    end

    test "excludes items dismissed on desktop (tr_dismiss) within the past 24 hours" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      profile =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

      dismissed_url = "https://afk-ai.slack.com/archives/C0CS287C316/p1797583807334609"
      kept_url = "https://afk-ai.slack.com/archives/C0CS287C316/p1797583807334700"

      # Record a desktop tr_observe + tr_dismiss for dismissed_url
      root_key = "rk1:" <> String.duplicate("9", 32)
      mail_key = MailInteraction.tr_key(root_key)

      {:ok, observed} =
        ConversationServer.mail_tr(group_id, home, owner["id"], %{
          "action" => "tr_observe",
          "key" => mail_key,
          "root_key" => root_key,
          "anchor" => "slack:afk-ai/C0CS287C316/1797583807.334609",
          "title" => "Dismissed desktop thread",
          "source_url" => dismissed_url,
          "evidence_rev" => "rev1",
          "edges" => [],
          "reopen" => false
        })

      {:ok, _} =
        ConversationServer.mail_tr(group_id, home, owner["id"], %{
          "action" => "tr_dismiss",
          "key" => mail_key,
          "intent_epoch" => observed["message_id"]
        })

      # Add two active Home matters: one matching dismissed_url, one different
      for {id, url, subj} <- [
            {"mi_dismissed", dismissed_url, "Already dismissed on desktop"},
            {"mi_kept", kept_url, "Still needs attention"}
          ] do
        {:ok, _} =
          ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
            "action" => "present",
            "automatic" => true,
            "key" => MailInteraction.key("src_slack", id),
            "owner_id" => owner["id"],
            "request_id" => "req_" <> id,
            "account_id" => "src_slack",
            "channel" => "slack",
            "thread_id" => id,
            "message_id" => "msg_" <> id,
            "subject" => subj,
            "source_url" => url,
            "pool" => "ordinary",
            "urgency" => "normal",
            "decision" => "notify",
            "reason" => "Needs owner review",
            "assessment" => %{"role" => "decision"},
            "text" => subj
          })
      end

      # Also add an OpenThread matching dismissed_url (with query params)
      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "sl_desktop_dismissed",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Desktop dismissed promise",
              "quote" => "Desktop dismissed promise",
              "counterpart" => "Alex",
              "url" => dismissed_url <> "?thread_ts=1797583807.334609",
              "due_on" => DateTime.to_date(now),
              "evidence_at" => now
            }
          ],
          now: now
        )

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)
      local_now = DateTime.shift_zone!(now, "Asia/Shanghai")

      sections =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      refute Enum.any?(sections.pending_decisions, &(&1["url"] == dismissed_url))
      assert Enum.any?(sections.pending_decisions, &(&1["url"] == kept_url))
      assert sections.open_threads == []

      # B1 + N5: Feishu message ID (`om_*`) & Gmail fragment only suppress the dismissed item, not siblings;
      # brief_only_items also excludes desktop-dismissed URLs.
      feishu_a = "https://applink.feishu.cn/client/message/open?id=om_dismissed_a"
      feishu_b = "https://applink.feishu.cn/client/message/open?id=om_kept_b"
      gmail_a = "https://mail.google.com/mail/u/0/#inbox/msg_dismissed_a"
      gmail_b = "https://mail.google.com/mail/u/0/#inbox/msg_kept_b"

      for {tag, rk, url} <- [
            {"fa", "rk1:" <> String.duplicate("c", 32), feishu_a},
            {"ga", "rk1:" <> String.duplicate("d", 32), gmail_a}
          ] do
        mk = MailInteraction.tr_key(rk)

        {:ok, obs} =
          ConversationServer.mail_tr(group_id, home, owner["id"], %{
            "action" => "tr_observe",
            "key" => mk,
            "root_key" => rk,
            "anchor" => "github:afk-surf/cue/issues/1",
            "title" => "Dismissed " <> tag,
            "source_url" => url,
            "evidence_rev" => "rev1",
            "edges" => [],
            "reopen" => false
          })

        {:ok, _} =
          ConversationServer.mail_tr(group_id, home, owner["id"], %{
            "action" => "tr_dismiss",
            "key" => mk,
            "intent_epoch" => obs["message_id"]
          })
      end

      for {id, url, subj} <- [
            {"mi_feishu_a", feishu_a, "Feishu A dismissed"},
            {"mi_feishu_b", feishu_b, "Feishu B kept"},
            {"mi_gmail_a", gmail_a, "Gmail A dismissed"},
            {"mi_gmail_b", gmail_b, "Gmail B kept"}
          ] do
        {:ok, _} =
          ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
            "action" => "present",
            "automatic" => true,
            "key" => MailInteraction.key("src_slack", id),
            "owner_id" => owner["id"],
            "request_id" => "req_" <> id,
            "account_id" => "src_slack",
            "channel" => "slack",
            "thread_id" => id,
            "message_id" => "msg_" <> id,
            "subject" => subj,
            "source_url" => url,
            "pool" => "ordinary",
            "urgency" => "normal",
            "decision" => "notify",
            "reason" => "Needs owner review",
            "assessment" => %{"role" => "decision"},
            "text" => subj
          })
      end

      update_url = "https://afk-ai.slack.com/archives/C0CS287C316/p1797583807334800"

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        current_keys: ["brief_dismissed", "brief_kept"],
        collected_at: now,
        baseline_at: now,
        attempted_at: now
      })

      {:ok, _} =
        Repo.insert(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          app: "Slack",
          item_key: "brief_dismissed",
          fingerprint: "fp_brief_dismissed",
          title: "Brief item dismissed on desktop",
          url: dismissed_url,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now,
          attention: %{
            "decision" => "briefing",
            "outcome" => "quiet",
            "reason" => "scope_brief_only",
            "assessment" => %{"scope_brief_only" => true},
            "at" => now_ms
          }
        })

      {:ok, _} =
        Repo.insert(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_slack",
          toolkit: "slack",
          app: "Slack",
          item_key: "brief_kept",
          fingerprint: "fp_brief_kept",
          title: "Brief item still relevant",
          url: update_url,
          first_seen_at: now,
          last_seen_at: now,
          changed_at: now,
          attention: %{
            "decision" => "briefing",
            "outcome" => "quiet",
            "reason" => "scope_brief_only",
            "assessment" => %{"scope_brief_only" => true},
            "at" => now_ms
          }
        })

      {:ok, conv2} = Conversations.get_group_conversation_record(group_id, home)

      sections2 =
        ProactiveMorningBrief.gather_sections(
          profile,
          conv2,
          now,
          now_ms,
          local_now,
          "Asia/Shanghai"
        )

      refute Enum.any?(sections2.pending_decisions, &(&1["url"] in [feishu_a, gmail_a]))
      assert Enum.any?(sections2.pending_decisions, &(&1["url"] == feishu_b))
      assert Enum.any?(sections2.pending_decisions, &(&1["url"] == gmail_b))
      refute Enum.any?(sections2.brief_only_items, &(&1["url"] == dismissed_url))
      assert Enum.any?(sections2.brief_only_items, &(&1["url"] == update_url))
    end

    test "follows owner's most recent typed Home message language over fallback UI locale" do
      {_owner, workspace, profile, ctx, _home} = setup_owner_workspace("Asia/Shanghai")
      group_id = ctx.group_id
      now = ~U[2026-12-18 00:00:00.000000Z]

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack_lang",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack_lang",
          "slack",
          [
            %{
              "thread_key" => "C09999999:1795000001.000200",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send updated billing sheet to Lin",
              "quote" => "I will send the updated billing sheet today",
              "counterpart" => "Lin",
              "url" => "https://acme.slack.com/archives/C09999999/p1795000001000200",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -2 * 3_600, :second)
            }
          ],
          now: now
        )

      # Owner recently typed Chinese in Home even though fallback UI locale is "en".
      {:ok, _} =
        SalixIM.RouterConversationInput.append_user_message(group_id, %{
          "content" => "今天帮我盯一下账单更新"
        })

      parent = self()

      ctx_fn = fn _group_id, _req_id, payload, _meta ->
        SystemsRuntime.Proc.send(parent, {:morning_ctx, Jason.decode!(payload.content)})
        {:ok, %{"message_id" => "ctx-msg-1"}}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.deliver(
                 workspace,
                 profile,
                 %{id: "run-lang-1", trigger: "schedule"},
                 "en",
                 now: now,
                 use_llm: false,
                 ctx_fn: ctx_fn
               )

      assert_received {:morning_ctx, router_ctx}
      assert router_ctx["locale"] == "zh-CN"
      assert router_ctx["text"] =~ "今日晨报"
      assert match?([_ | _], router_ctx["items"])
    end
  end

  defp assert_held_obligation_waits(name, held_h, after_ms) do
    {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")

    profile =
      profile
      |> Ecto.Changeset.change(%{
        sources: [%{"connectionId" => "src_slack", "toolkit" => "slack", "enabled" => true}]
      })
      |> Repo.update!()

    # 23:00 local: the matter arrives in the night, due in six days.
    today = DateTime.to_date(SystemsClock.utc_now())
    night = DateTime.new!(Date.add(today, 1), ~T[15:00:00.000000], "Etc/UTC")
    SystemsClock.advance(DateTime.diff(night, SystemsClock.utc_now(), :millisecond))
    night_ms = DateTime.to_unix(night, :millisecond)
    held_url = "https://acme.slack.com/archives/C01234567/p1795000011000100"
    prior_url = "https://acme.slack.com/archives/C01234567/p1795000010000100"
    other_url = "https://acme.slack.com/archives/C01234567/p1795000012000100"

    Repo.insert!(%MemberSourceState{
      profile_id: profile.id,
      source_id: "src_slack",
      toolkit: "slack",
      app: "Slack",
      current_keys: ["held"],
      collected_at: night,
      baseline_at: night,
      attempted_at: night
    })

    record =
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        item_key: "held",
        fingerprint: "v3:held",
        url: held_url,
        title: "Sign the vendor contract",
        excerpt: "Legal waits for you",
        relationship: "mentioned_you",
        facts: %{},
        provider_ids: %{"_prior_urls" => [prior_url]},
        baseline: false,
        first_seen_at: night,
        last_seen_at: night,
        changed_at: night
      })

    assessment = %{
      "role" => "act",
      "link" => "named",
      "cost" => "",
      "reversible" => true,
      "due" => night |> DateTime.add(6 * 86_400, :second) |> DateTime.to_iso8601()
    }

    item =
      record
      |> ProactiveCheck.view(night_ms)
      |> Map.merge(%{
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Legal waits for a signature",
        "assessment" => assessment
      })

    ends_ms = night_ms + held_h * 3_600_000

    if held_h > 24 do
      {:ok, _} =
        ConversationServer.configure_proactive_quiet_window(
          ctx.group_id,
          home,
          owner["id"],
          %{
            "from_ms" => night_ms - 1_000,
            "until_ms" => ends_ms,
            "request_id" => "brief-held-window"
          }
        )
    end

    {:ok, conversation} = Conversations.get_group_conversation_record(ctx.group_id, home)

    assert {:ok, :deferred} =
             ProactiveCheck.Delivery.dispose(
               workspace,
               ctx,
               home,
               profile,
               conversation,
               item,
               "Please sign.",
               night_ms,
               :free
             )

    assert [%{kind: "assigned", url: ^held_url}] = OpenThreads.list(profile.id, night)
    held = Repo.get!(MemberSourceItem, record.id).attention
    assert held["next_at"] == ends_ms

    {:ok, %{open: 3}} =
      OpenThreads.record(
        profile.id,
        "src_slack",
        "slack",
        for {summary, url} <- [{"Moved copy", prior_url}, {"Send the pricing sheet", other_url}] do
          %{
            "thread_key" => url,
            "kind" => "promised",
            "status" => "open",
            "summary" => summary,
            "quote" => summary,
            "counterpart" => "Lin",
            "url" => url,
            "evidence_at" => night
          }
        end,
        now: night
      )

    newer = if name =~ "60 newer", do: for(n <- 1..60, do: "newer-#{n}"), else: []

    for key <- newer do
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        app: "Slack",
        item_key: key,
        fingerprint: "v3:" <> key,
        url: "https://acme.slack.com/archives/C01234567/" <> key,
        title: "Unrelated",
        relationship: "mentioned_you",
        baseline: false,
        attention: %{"outcome" => "deferred", "at" => night_ms + 1, "next_at" => ends_ms + 60_000},
        first_seen_at: night,
        last_seen_at: night,
        changed_at: night
      })
    end

    SystemsClock.advance(ends_ms + after_ms - SystemsClock.system_time(:millisecond))
    morning = SystemsClock.utc_now()
    assert held["outcome"] == "deferred"
    ms = DateTime.to_unix(morning, :millisecond)

    assert [] ==
             Comma.MemberSourceItems.daily_review_items(
               profile.id,
               ["src_slack"],
               ms - 86_400_000,
               ms,
               40
             )

    assert Repo.reload!(record).attention["next_at"] == ends_ms

    page = if name =~ "off the latest page", do: [], else: ["held" | newer]

    Repo.update_all(from(s in MemberSourceState, where: s.profile_id == ^profile.id),
      set: [current_keys: page, collected_at: morning, attempted_at: morning]
    )

    test_pid = self()

    llm = fn messages, _opts ->
      SystemsRuntime.Proc.send(test_pid, {:brief_input, inspect(messages, limit: :infinity)})
      {:error, :unavailable}
    end

    assert {:ok, :delivered} =
             ProactiveMorningBrief.maybe_deliver(
               workspace,
               profile,
               %{id: "run-held", trigger: "schedule"},
               %{},
               "en",
               now: morning,
               llm_fn: llm
             )

    assert_received {:brief_input, input}
    {:ok, messages} = Conversations.list_group_conversation_messages(ctx.group_id, home)

    text_of = fn message ->
      Enum.find(message["content"], &(&1["type"] == "text"))["text"]
    end

    brief = Enum.find(messages, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

    router_context =
      Enum.find(
        messages,
        &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
      )

    for output <- [input, text_of.(brief), text_of.(router_context)] do
      assert output =~ "Send the pricing sheet"
      refute output =~ "Sign the vendor contract"
      refute output =~ "Moved copy"
    end

    # The matter is untouched and comes up for its own delivery when the hold ends.
    assert Repo.get!(MemberSourceItem, record.id).attention == held
    if after_ms < 0, do: assert(Comma.MemberSourceItems.pending(profile.id, 24) == [])
    SystemsClock.advance(max(-after_ms, 0) + 1_000)
    assert [%{id: id}] = Comma.MemberSourceItems.pending(profile.id, 24)
    assert id == record.id
  end

  describe "daily ledger review and cross-source open_threads closure" do
    test "closes grounded open_threads from pool + Home handled activity, rejects hallucinated/older/corrected closures, and omits closed threads from deterministic fallback" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      pr_url = "https://github.com/acme/app/pull/42"
      home_url = "https://acme.slack.com/archives/C01/p1795000009000100"
      old_url = "https://github.com/acme/app/pull/10"

      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      # Newer pool activity (merged PR) + older pool activity + untrusted + OTP negative controls
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "pr_42",
        url: pr_url,
        app: "GitHub",
        title: "PR #42 merged: Q4 pricing sheet",
        excerpt: "Merged to main by Ian",
        relationship: "your_pull_request",
        facts: %{
          "state" => "merged",
          "updated_at" => DateTime.to_iso8601(DateTime.add(now, -2 * 3_600, :second))
        },
        fingerprint: "v3:pr42",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms - 2 * 3_600_000},
        first_seen_at: DateTime.add(now, -2 * 3_600, :second),
        last_seen_at: DateTime.add(now, -2 * 3_600, :second),
        changed_at: DateTime.add(now, -2 * 3_600, :second)
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "pr_10_old",
        url: old_url,
        app: "GitHub",
        title: "Old PR #10 merged",
        excerpt: "Older than the thread evidence",
        relationship: "your_pull_request",
        facts: %{
          "state" => "merged",
          "updated_at" => DateTime.to_iso8601(DateTime.add(now, -10 * 3_600, :second))
        },
        fingerprint: "v3:pr10",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms - 10 * 3_600_000},
        first_seen_at: DateTime.add(now, -10 * 3_600, :second),
        last_seen_at: DateTime.add(now, -10 * 3_600, :second),
        changed_at: DateTime.add(now, -10 * 3_600, :second)
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "otp_activity",
        url: "https://acme.slack.com/archives/C01/p1795000099000100",
        app: "Slack",
        title: "Your login verification code is 998-112",
        excerpt: "Use 998-112 to sign in",
        relationship: "direct_message_to_you",
        facts: %{},
        fingerprint: "v3:otp998",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
        first_seen_at: DateTime.add(now, -3_600, :second),
        last_seen_at: DateTime.add(now, -3_600, :second),
        changed_at: DateTime.add(now, -3_600, :second)
      })

      # Home handled entry (within 48h)
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_slack", "t_handled_contract"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_handled_contract",
          "message_id" => "m_handled_contract",
          "subject" => "Signed vendor contract",
          "text" => "Signed vendor contract",
          "source_url" => home_url,
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "request_id" => "req-handled-present"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "handled",
          "key" => MailInteraction.key("src_slack", "t_handled_contract"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "generation" => 1,
          "resolution" => %{"summary" => "Owner signed and returned contract", "url" => home_url},
          "request_id" => "req-handled-resolve"
        })

      SystemsClock.advance(60_000)
      now = SystemsClock.utc_now()
      today = DateTime.to_date(now)

      # Seed 5 open threads: 2 valid closures, 1 user-corrected (protected), 1 newer than evidence, 1 fake URL
      {:ok, %{open: 5}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_pool",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Merge Q4 pricing PR",
              "quote" => "Will merge PR #42",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01/p1795000001000100",
              "due_on" => today,
              "evidence_at" => DateTime.add(now, -20 * 3_600, :second)
            },
            %{
              "thread_key" => "C01:t_home",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Sign vendor contract",
              "quote" => "I'll sign it",
              "counterpart" => "Legal",
              "url" => "https://acme.slack.com/archives/C01/p1795000002000100",
              "due_on" => today,
              "evidence_at" => DateTime.add(now, -12 * 3_600, :second)
            },
            %{
              "thread_key" => "C01:t_corrected",
              "kind" => "promised",
              "status" => "open",
              "summary" => "User-corrected open thread",
              "quote" => "Keep this open",
              "counterpart" => "Maya",
              "url" => "https://acme.slack.com/archives/C01/p1795000003000100",
              "due_on" => today,
              "evidence_at" => DateTime.add(now, -20 * 3_600, :second)
            },
            %{
              "thread_key" => "C01:t_newer_than_ev",
              "kind" => "promised",
              "status" => "open",
              "summary" => "New promise after old PR",
              "quote" => "Follow up on PR #10",
              "counterpart" => "Leo",
              "url" => "https://acme.slack.com/archives/C01/p1795000004000100",
              "due_on" => today,
              "evidence_at" => DateTime.add(now, -1 * 3_600, :second)
            },
            %{
              "thread_key" => "C01:t_fake_url",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send board slides",
              "quote" => "Will send slides",
              "counterpart" => "Sam",
              "url" => "https://acme.slack.com/archives/C01/p1795000005000100",
              "due_on" => today,
              "evidence_at" => DateTime.add(now, -20 * 3_600, :second)
            }
          ],
          now: now
        )

      threads_by_key =
        OpenThreads.list(profile.id, now)
        |> Map.new(&{&1.thread_key, &1})

      # Mark t_corrected as user-corrected
      corrected_ts = DateTime.add(now, -3_600, :second)

      Repo.update_all(
        from(t in Comma.Data.OpenThread, where: t.id == ^threads_by_key["C01:t_corrected"].id),
        set: [corrected_at: corrected_ts]
      )

      test_pid = self()

      # Return valid closes + invalid closes + a smuggled URL in message so deterministic fallback runs
      llm = fn messages, _opts ->
        user_payload =
          messages
          |> Enum.find(&(&1.role == "user"))
          |> Map.fetch!(:content)
          |> Jason.decode!()

        SystemsRuntime.Proc.send(test_pid, {:brief_payload, user_payload})

        {:ok,
         %{
           "message" => "Bad [link](https://evil.invalid/phish)",
           "closes" => [
             %{
               "id" => threads_by_key["C01:t_pool"].id,
               "reason" => "PR #42 merged",
               "evidence_url" => pr_url
             },
             %{
               "id" => threads_by_key["C01:t_home"].id,
               "reason" => "Handled in Home",
               "evidence_url" => home_url
             },
             %{
               "id" => threads_by_key["C01:t_corrected"].id,
               "reason" => "Should be blocked by corrected_at",
               "evidence_url" => pr_url
             },
             %{
               "id" => threads_by_key["C01:t_newer_than_ev"].id,
               "reason" => "Older evidence should be rejected",
               "evidence_url" => old_url
             },
             %{
               "id" => threads_by_key["C01:t_fake_url"].id,
               "reason" => "Hallucinated URL",
               "evidence_url" => "https://github.com/acme/app/pull/99999"
             }
           ]
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-ledger-close", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      assert_received {:brief_payload, payload}
      activity_urls = Enum.map(payload["recentActivity"], & &1["url"])
      assert pr_url in activity_urls
      assert home_url in activity_urls
      refute Enum.any?(payload["recentActivity"], &String.contains?(&1["title"] || "", "998-112"))

      # Verify DB state: only the 2 grounded uncorrected threads were resolved, and corrected_at stayed nil
      reloaded =
        Repo.all(from(t in Comma.Data.OpenThread, where: t.profile_id == ^profile.id))
        |> Map.new(&{&1.thread_key, &1})

      assert reloaded["C01:t_pool"].status == "resolved"
      assert is_nil(reloaded["C01:t_pool"].corrected_at)

      assert reloaded["C01:t_home"].status == "resolved"
      assert is_nil(reloaded["C01:t_home"].corrected_at)

      assert reloaded["C01:t_corrected"].status == "open"
      assert reloaded["C01:t_corrected"].corrected_at == corrected_ts

      assert reloaded["C01:t_newer_than_ev"].status == "open"
      assert reloaded["C01:t_fake_url"].status == "open"

      # Deterministic fallback and router_context MUST NOT mention closed threads
      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      refute brief_text =~ "Merge Q4 pricing PR"
      refute brief_text =~ "Sign vendor contract"
      refute brief_text =~ "evil.invalid"
      assert brief_text =~ "User-corrected open thread"
      assert brief_text =~ "Send board slides"

      ctx_event =
        Enum.find(
          msgs,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_morning_brief_posted")
        )

      ctx_text = Enum.find(ctx_event["content"], &(&1["type"] == "text"))["text"]
      refute ctx_text =~ "Merge Q4 pricing PR"
      refute ctx_text =~ "Sign vendor contract"
    end

    test "returns {:ok, :empty} and posts no brief when verified closures empty all four sections" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      pr_url = "https://github.com/acme/app/pull/88"
      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "pr_88",
        url: pr_url,
        app: "GitHub",
        title: "PR #88 merged: release notes",
        excerpt: "Merged",
        relationship: "your_pull_request",
        facts: %{
          "state" => "merged",
          "updated_at" => DateTime.to_iso8601(DateTime.add(now, -3_600, :second))
        },
        fingerprint: "v3:pr88",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
        first_seen_at: DateTime.add(now, -3_600, :second),
        last_seen_at: DateTime.add(now, -3_600, :second),
        changed_at: DateTime.add(now, -3_600, :second)
      })

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_only",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Ship release notes PR",
              "quote" => "Will merge today",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01/p1795000010000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -10 * 3_600, :second)
            }
          ],
          now: now
        )

      [only_thread] = OpenThreads.list(profile.id, now)

      llm = fn _messages, _opts ->
        {:ok,
         %{
           "message" => "",
           "closes" => [
             %{"id" => only_thread.id, "reason" => "Merged in PR #88", "evidence_url" => pr_url}
           ]
         }}
      end

      assert {:ok, :empty} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-close-all", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      reloaded = Repo.get!(Comma.Data.OpenThread, only_thread.id)
      assert reloaded.status == "resolved"
      assert is_nil(reloaded.corrected_at)

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)
      refute Enum.any?(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
    end

    test "does not apply closures if a used source is disabled mid-polish" do
      {_owner, workspace, profile, _ctx, _home} = setup_owner_workspace("Asia/Shanghai")
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      pr_url = "https://github.com/acme/app/pull/89"
      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "pr_89",
        url: pr_url,
        app: "GitHub",
        title: "PR #89 merged",
        excerpt: "Merged",
        relationship: "your_pull_request",
        facts: %{
          "state" => "merged",
          "updated_at" => DateTime.to_iso8601(DateTime.add(now, -3_600, :second))
        },
        fingerprint: "v3:pr89",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
        first_seen_at: DateTime.add(now, -3_600, :second),
        last_seen_at: DateTime.add(now, -3_600, :second),
        changed_at: DateTime.add(now, -3_600, :second)
      })

      {:ok, %{open: 1}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_mid_disable",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Ship PR #89",
              "quote" => "Will merge",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01/p1795000011000100",
              "due_on" => ~D[2026-12-18],
              "evidence_at" => DateTime.add(now, -10 * 3_600, :second)
            }
          ],
          now: now
        )

      [thread] = OpenThreads.list(profile.id, now)
      test_pid = self()

      llm = fn messages, _opts ->
        payload = Jason.decode!(List.last(messages).content)
        send(test_pid, {:mid_disable_payload, payload})

        # Disable ONLY the evidence source (src_github), keeping src_slack enabled
        Repo.get!(Comma.Data.RecommendationProfile, profile.id)
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

        {:ok,
         %{
           "message" => "",
           "closes" => [
             %{"id" => thread.id, "reason" => "Merged", "evidence_url" => pr_url}
           ]
         }}
      end

      assert {:ok, :skipped} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-mid-disable", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      assert_received {:mid_disable_payload, payload}
      assert pr_url in Enum.map(payload["recentActivity"], & &1["url"])
      assert Repo.get!(Comma.Data.OpenThread, thread.id).status == "open"
    end

    test "blocks self-ref/future/draft/dismissed/pending/OTP-in-reason evidence, prevents late T2 reopen, handles concurrent dismiss, and unifies exposed set" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      t1 = DateTime.add(now, -20 * 3_600, :second)
      t2 = DateTime.add(now, -10 * 3_600, :second)
      t3 = DateTime.add(now, -2 * 3_600, :second)

      self_url = "https://acme.slack.com/archives/C01/p1795000020000100"
      future_url = "https://github.com/acme/app/pull/501"
      draft_url = "https://github.com/acme/app/pull/502"
      valid_close_url = "https://github.com/acme/app/pull/503"
      dismissed_home_url = "https://acme.slack.com/archives/C01/p1795000021000100"
      otp_reason_url = "https://acme.slack.com/archives/C01/p1795000022000100"

      # Same-timestamp seen item at thread's own URL (must NOT self-close)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "self_ref",
        url: self_url,
        app: "Slack",
        title: "Self-ref thread message",
        excerpt: "I will handle this",
        relationship: "mentioned_you",
        facts: %{"messageTimestamp" => DateTime.to_iso8601(t1)},
        fingerprint: "v3:selfref",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => DateTime.to_unix(t1, :millisecond)},
        first_seen_at: t1,
        last_seen_at: t1,
        changed_at: t1
      })

      # Future timestamp item (must be filtered out)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "future_pr",
        url: future_url,
        app: "GitHub",
        title: "Future PR #501",
        excerpt: "From the future",
        relationship: "your_pull_request",
        facts: %{"updated_at" => DateTime.to_iso8601(DateTime.add(now, 3_600, :second))},
        fingerprint: "v3:future",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms},
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      # Draft PR item (must be filtered out)
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "draft_pr",
        url: draft_url,
        app: "GitHub",
        title: "Draft PR #502",
        excerpt: "WIP",
        relationship: "your_pull_request",
        facts: %{"draft" => true},
        fingerprint: "v3:draft",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
        first_seen_at: t3,
        last_seen_at: t3,
        changed_at: t3
      })

      # Valid newer PR item at T3
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "valid_pr",
        url: valid_close_url,
        app: "GitHub",
        title: "PR #503 merged: API migration",
        excerpt: "Merged to main",
        relationship: "your_pull_request",
        facts: %{"state" => "merged", "updated_at" => DateTime.to_iso8601(t3)},
        fingerprint: "v3:valid503",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => DateTime.to_unix(t3, :millisecond)},
        first_seen_at: t3,
        last_seen_at: t3,
        changed_at: t3
      })

      # Home handled entries: one dismissed (must be excluded), one with OTP in decision.reason (must be excluded)
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_slack", "t_home_dismissed"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_home_dismissed",
          "message_id" => "m_home_dismissed",
          "subject" => "Dismissed card",
          "text" => "Dismissed card",
          "source_url" => dismissed_home_url,
          "automatic" => true,
          "urgency" => "normal",
          "pool" => "ordinary",
          "request_id" => "req-dismiss-present"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "handled",
          "key" => MailInteraction.key("src_slack", "t_home_dismissed"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "generation" => 1,
          "resolution" => %{"kind" => "card_dismissed", "url" => dismissed_home_url},
          "request_id" => "req-dismiss-resolve"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_slack", "t_home_otp_reason"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_home_otp_reason",
          "message_id" => "m_home_otp_reason",
          "subject" => "Account alert",
          "text" => "Account alert",
          "source_url" => otp_reason_url,
          "automatic" => true,
          "urgency" => "high",
          "pool" => "ordinary",
          "decision" => "interrupt",
          "reason" => "Your verification code is 774-209",
          "request_id" => "req-otp-reason-present"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "notify",
          "key" => MailInteraction.key("src_slack", "t_home_otp_reason"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "generation" => 1,
          "reason" => "Your verification code is 774-209",
          "request_id" => "req-otp-reason-notify"
        })

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "handled",
          "key" => MailInteraction.key("src_slack", "t_home_otp_reason"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "generation" => 1,
          "resolution" => %{"url" => otp_reason_url},
          "request_id" => "req-otp-reason-resolve"
        })

      SystemsClock.advance(60_000)
      now = SystemsClock.utc_now()
      today = DateTime.to_date(now)

      # Seed 3 open threads: one closed validly at T3, one self-ref target, one concurrently dismissed during llm_fn
      {:ok, %{open: 3}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_close_t3",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Ship API migration PR",
              "quote" => "Will merge PR #503",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01/p1795000023000100",
              "due_on" => today,
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_self_ref",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Handle self-ref task",
              "quote" => "I will handle this",
              "counterpart" => "Maya",
              "url" => self_url,
              "due_on" => today,
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_concurrent_dismiss",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Concurrent dismissed promise",
              "quote" => "Will check later",
              "counterpart" => "Leo",
              "url" => "https://acme.slack.com/archives/C01/p1795000024000100",
              "due_on" => today,
              "evidence_at" => t1
            }
          ],
          now: now
        )

      threads_by_key =
        OpenThreads.list(profile.id, now) |> Map.new(&{&1.thread_key, &1})

      test_pid = self()

      llm = fn messages, _opts ->
        user_payload =
          messages
          |> Enum.find(&(&1.role == "user"))
          |> Map.fetch!(:content)
          |> Jason.decode!()

        SystemsRuntime.Proc.send(test_pid, {:r1_brief_payload, user_payload})

        # Concurrently dismiss t_concurrent_dismiss while LLM is running
        Repo.update_all(
          from(t in Comma.Data.OpenThread,
            where: t.id == ^threads_by_key["C01:t_concurrent_dismiss"].id
          ),
          set: [status: "dismissed", corrected_at: now]
        )

        {:ok,
         %{
           "message" =>
             "Remaining: [Concurrent dismissed](https://acme.slack.com/archives/C01/p1795000024000100) and [Self-ref](#{self_url})",
           "closes" => [
             %{
               "id" => threads_by_key["C01:t_close_t3"].id,
               "reason" => "Merged PR #503",
               "evidence_url" => valid_close_url
             },
             %{
               "id" => threads_by_key["C01:t_self_ref"].id,
               "reason" => "Self-reference should fail",
               "evidence_url" => self_url
             }
           ]
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r1-hardening", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      assert_received {:r1_brief_payload, payload}
      act_urls = Enum.map(payload["recentActivity"], & &1["url"])
      assert valid_close_url in act_urls
      refute future_url in act_urls
      refute draft_url in act_urls
      refute dismissed_home_url in act_urls
      refute otp_reason_url in act_urls

      # Self-ref thread stayed open; valid T3 thread resolved AND advanced evidence_at to T3
      closed_row = Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_close_t3"].id)
      assert closed_row.status == "resolved"
      assert is_nil(closed_row.corrected_at)
      assert DateTime.compare(closed_row.evidence_at, t3) == :eq

      assert Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_self_ref"].id).status ==
               "open"

      # Late T2 open record MUST NOT reopen the thread closed at T3!
      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_close_t3",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Ship API migration PR",
              "quote" => "Late T2 replay",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01/p1795000023000100",
              "evidence_at" => t2
            }
          ],
          now: now
        )

      assert Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_close_t3"].id).status ==
               "resolved"

      # Concurrently dismissed thread MUST NOT appear in final delivered text or router_context
      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      refute brief_text =~ "Concurrent dismissed"
      assert brief_text =~ "Handle self-ref task"
    end

    test "blocks projected drafts, Outlook events, OTP URLs, stale updates, reverted Home entries, and forces deterministic re-render" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            },
            %{
              "connectionId" => "src_outlook",
              "toolkit" => "outlook",
              "appId" => "outlook",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      seed_healthy_source_states!(profile.id, ~w(src_slack src_github src_outlook), now)

      t1 = DateTime.add(now, -6 * 3_600, :second)
      t2 = DateTime.add(now, -2 * 3_600, :second)
      t2_iso = DateTime.to_iso8601(t2)

      # Verify real RecommendationMemberSelection projection preserves GitHub draft: true
      draft_url = "https://github.com/acme/app/pull/701"

      [projected_draft] =
        Comma.RecommendationMemberSelection.candidates(%{
          prepared_at: now,
          references: %{
            "ref_draft_701" => %{"sourceId" => "src_github", "href" => draft_url}
          },
          sources: %{
            "github" => %{
              "sourceId" => "src_github",
              "toolkit" => "github",
              "data" => %{
                "issues" => [
                  %{
                    "id" => 701,
                    "number" => 701,
                    "title" => "WIP real draft PR",
                    "html_url" => draft_url,
                    "state" => "open",
                    "draft" => true,
                    "updated_at" => t2_iso
                  }
                ]
              }
            }
          }
        })

      assert projected_draft["facts"]["draft"] == true

      # Insert negative-control pool items: real projected draft, Outlook event, dismissed, no external timestamp, OTP URL
      for attrs <- [
            %{
              source_id: "src_github",
              toolkit: "github",
              item_key: "pr_draft_701",
              url: projected_draft["url"],
              app: "GitHub",
              title: projected_draft["title"],
              excerpt: projected_draft["excerpt"] || "WIP",
              relationship: projected_draft["relationship"] || "your_pull_request",
              facts: projected_draft["facts"],
              fingerprint: "v3:draft701",
              attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000}
            },
            %{
              source_id: "src_outlook",
              toolkit: "outlook",
              item_key: "outlook_ev_1",
              url: "https://outlook.office.com/calendar/item/ev1",
              app: "Outlook",
              title: "Weekly sync",
              excerpt: "Calendar event",
              relationship: "invited_you",
              facts: %{"kind" => "event", "updated_at" => t2_iso},
              fingerprint: "v3:outev1",
              attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000}
            },
            %{
              source_id: "src_github",
              toolkit: "github",
              item_key: "dismissed_pr",
              url: "https://github.com/acme/app/pull/702",
              app: "GitHub",
              title: "Dismissed PR #702",
              excerpt: "Merged",
              relationship: "your_pull_request",
              facts: %{"state" => "merged", "updated_at" => t2_iso},
              fingerprint: "v3:dis702",
              attention: %{"outcome" => "dismissed", "at" => now_ms - 3_600_000}
            },
            %{
              source_id: "src_github",
              toolkit: "github",
              item_key: "no_ts_pr",
              url: "https://github.com/acme/app/pull/703",
              app: "GitHub",
              title: "No external ts PR #703",
              excerpt: "Merged",
              relationship: "your_pull_request",
              facts: %{"state" => "merged"},
              fingerprint: "v3:nots703",
              attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000}
            },
            %{
              source_id: "src_slack",
              toolkit: "slack",
              item_key: "otp_url_item",
              url: "https://acme.example.com/login?otp=847291",
              app: "Slack",
              title: "Sign in link",
              excerpt: "Click to continue",
              relationship: "direct_message_to_you",
              facts: %{"updated_at" => t2_iso},
              fingerprint: "v3:otpurl",
              attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000}
            },
            %{
              source_id: "src_github",
              toolkit: "github",
              item_key: "valid_pr_704",
              url: "https://github.com/acme/app/pull/704",
              app: "GitHub",
              title: "PR #704 merged: billing fix",
              excerpt: "Merged",
              relationship: "your_pull_request",
              facts: %{"state" => "merged", "updated_at" => t2_iso},
              fingerprint: "v3:pr704",
              attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000}
            },
            # Also a brief_only item sharing the exact URL of the thread that will be closed
            %{
              source_id: "src_slack",
              toolkit: "slack",
              item_key: "brief_dup_closed",
              url: "https://acme.slack.com/archives/C01/p1795000070000100",
              app: "Slack",
              title: "Ship billing fix PR",
              excerpt: "Reminder",
              relationship: "mentioned_you",
              facts: %{"updated_at" => DateTime.to_iso8601(t1)},
              fingerprint: "v3:briefdup",
              attention: %{
                "outcome" => "quiet",
                "at" => now_ms - 3_600_000,
                "assessment" => %{
                  "scope_brief_only" => true,
                  "scope_label" => "#eng"
                }
              }
            }
          ] do
        Repo.insert!(
          Map.merge(
            %MemberSourceItem{
              profile_id: profile.id,
              baseline: false,
              first_seen_at: t2,
              last_seen_at: t2,
              changed_at: t2
            },
            attrs
          )
        )
      end

      Repo.update_all(
        from(s in Comma.Data.MemberSourceState,
          where: s.profile_id == ^profile.id and s.source_id == "src_slack"
        ),
        set: [current_keys: ["brief_dup_closed"]]
      )

      # Verify brief_dup_closed is genuinely eligible as a brief_only item before dedupe/closure
      assert Enum.any?(
               Comma.MemberSourceItems.recent_brief_only_items(
                 profile.id,
                 now_ms - 86_400_000,
                 now_ms,
                 8
               ),
               &(&1.item_key == "brief_dup_closed")
             )

      # Home handled entry that will be reverted to active during llm_fn
      reverted_home_key = MailInteraction.key("src_slack", "t_revert_home")
      reverted_home_url = "https://acme.slack.com/archives/C01/p1795000071000100"

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => reverted_home_key,
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_revert_home",
          "message_id" => "m_rev_1",
          "subject" => "Reverted Home item",
          "text" => "Reverted Home item",
          "source_url" => reverted_home_url,
          "automatic" => true,
          "urgency" => "normal",
          "pool" => "ordinary",
          "request_id" => "req-rev-present-1"
        })

      {:ok, handled_rev_entry} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "handled",
          "key" => reverted_home_key,
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "generation" => 1,
          "resolution" => %{"summary" => "Done", "url" => reverted_home_url},
          "request_id" => "req-rev-handled-1"
        })

      {:ok, %{open: 3}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_close_rerender",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Ship billing fix PR",
              "quote" => "Will merge",
              "counterpart" => "Ian",
              "url" => "https://acme.slack.com/archives/C01/p1795000070000100",
              "due_on" => ~D[2026-12-20],
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_stale_updated",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Thread updated mid-polish",
              "quote" => "Initial quote",
              "counterpart" => "Ada",
              "url" => "https://acme.slack.com/archives/C01/p1795000072000100",
              "due_on" => ~D[2026-12-21],
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_home_reverted",
              "kind" => "assigned",
              "status" => "open",
              "summary" => "Thread relying on reverted Home item",
              "quote" => "Assigned",
              "counterpart" => "Lin",
              "url" => "https://acme.slack.com/archives/C01/p1795000073000100",
              "due_on" => ~D[2026-12-21],
              "evidence_at" => t1
            }
          ],
          now: now
        )

      threads_by_key =
        OpenThreads.list(profile.id) |> Map.new(&{&1.thread_key, &1})

      test_pid = self()

      llm = fn messages, _opts ->
        payload = Jason.decode!(List.last(messages).content)
        send(test_pid, {:r2_payload, payload})

        # 1. Update t_stale_updated's changed_at mid-polish (same evidence_at, newer changed_at)
        Repo.update_all(
          from(t in Comma.Data.OpenThread,
            where: t.id == ^threads_by_key["C01:t_stale_updated"].id
          ),
          set: [changed_at: DateTime.add(now, 30, :second)]
        )

        # 2. Revert the Home entry from handled back to active mid-polish
        {:ok, _} =
          ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
            "action" => "present",
            "key" => reverted_home_key,
            "generation" => handled_rev_entry["generation"],
            "owner_id" => owner["id"],
            "account_id" => "src_slack",
            "channel" => "slack",
            "thread_id" => "t_revert_home",
            "message_id" => "m_rev_2",
            "subject" => "Reverted Home item",
            "text" => "Back to active",
            "source_url" => reverted_home_url,
            "automatic" => true,
            "urgency" => "normal",
            "pool" => "ordinary",
            "request_id" => "req-rev-present-2"
          })

        # Return prose that still nags about the closed item + attempts all 3 closures
        {:ok,
         %{
           "message" =>
             "**Open threads**\n- STILL NAGGING: [Ship billing fix PR](https://acme.slack.com/archives/C01/p1795000070000100)\n- [Thread updated mid-polish](https://acme.slack.com/archives/C01/p1795000072000100)",
           "closes" => [
             %{
               "id" => threads_by_key["C01:t_close_rerender"].id,
               "reason" => "Merged in PR #704",
               "evidence_url" => "https://github.com/acme/app/pull/704"
             },
             %{
               "id" => threads_by_key["C01:t_stale_updated"].id,
               "reason" => "Stale snapshot",
               "evidence_url" => "https://github.com/acme/app/pull/704"
             },
             %{
               "id" => threads_by_key["C01:t_home_reverted"].id,
               "reason" => "Home was handled",
               "evidence_url" => reverted_home_url
             }
           ]
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r2-guards", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      assert_received {:r2_payload, payload}
      act_urls = Enum.map(payload["recentActivity"], & &1["url"])
      assert "https://github.com/acme/app/pull/704" in act_urls
      refute "https://github.com/acme/app/pull/701" in act_urls
      refute "https://outlook.office.com/calendar/item/ev1" in act_urls
      refute "https://github.com/acme/app/pull/702" in act_urls
      refute "https://github.com/acme/app/pull/703" in act_urls
      refute "https://acme.example.com/login?otp=847291" in act_urls

      # Only t_close_rerender closed; stale-updated and home-reverted stayed open
      assert Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_close_rerender"].id).status ==
               "resolved"

      assert Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_stale_updated"].id).status ==
               "open"

      assert Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_home_reverted"].id).status ==
               "open"

      # Closure forced deterministic re-render AND stripped matching URL from brief_only_items
      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      refute brief_text =~ "STILL NAGGING"
      refute brief_text =~ "Ship billing fix PR"
      assert brief_text =~ "Thread updated mid-polish"
      assert brief_text =~ "Thread relying on reverted Home item"
    end

    test "re-reads all sections after llm_fn, enforces live pool locks, merges GitHub drafts, and blocks #fragment OTP URLs" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      t1 = DateTime.add(now, -6 * 3_600, :second)
      t2 = DateTime.add(now, -2 * 3_600, :second)
      t2_iso = DateTime.to_iso8601(t2)

      # 1. R3 #8: Upstream RecommendationOAuthSource -> RecommendationMemberSelection -> Morning Brief
      #    mention comes BEFORE authored (without draft on mention), while authored carries draft: true;
      #    assigned and review_items carry draft: true directly.
      mention_pr_url = "https://github.com/acme/app/pull/801"
      assigned_pr_url = "https://github.com/acme/app/pull/802"
      review_pr_url = "https://github.com/acme/app/pull/803"

      mention_item =
        CommaWeb.RecommendationOAuthSource.github_mention(
          %{
            "id" => 801,
            "number" => 801,
            "title" => "Mentioned draft PR",
            "html_url" => mention_pr_url,
            "state" => "open",
            "updated_at" => t2_iso,
            "pull_request" => %{}
          },
          %{
            "id" => 8010,
            "html_url" => "#{mention_pr_url}#issuecomment-8010",
            "body" => "@owner please look",
            "user" => %{"login" => "teammate"}
          }
        )

      oauth_data =
        CommaWeb.RecommendationOAuthSource.github_items(
          42,
          [
            %{
              "id" => 802,
              "number" => 802,
              "title" => "Assigned draft PR",
              "html_url" => assigned_pr_url,
              "state" => "open",
              "draft" => true,
              "updated_at" => t2_iso,
              "pull_request" => %{},
              "assignees" => [%{"id" => 42}]
            }
          ],
          [
            %{
              "id" => 803,
              "number" => 803,
              "title" => "Review draft PR",
              "html_url" => review_pr_url,
              "state" => "open",
              "draft" => true,
              "updated_at" => t2_iso,
              "pull_request" => %{}
            }
          ],
          [mention_item],
          [
            %{
              "id" => 801,
              "number" => 801,
              "title" => "Mentioned draft PR",
              "html_url" => mention_pr_url,
              "state" => "open",
              "draft" => true,
              "updated_at" => t2_iso,
              "pull_request" => %{},
              "memberRelation" => "authored_by_you"
            }
          ],
          []
        )

      projected_drafts =
        Comma.RecommendationMemberSelection.candidates(%{
          prepared_at: now,
          references: %{
            "r1" => %{"sourceId" => "src_github", "href" => "#{mention_pr_url}#issuecomment-8010"},
            "r2" => %{"sourceId" => "src_github", "href" => assigned_pr_url},
            "r3" => %{"sourceId" => "src_github", "href" => review_pr_url}
          },
          sources: %{
            "github" => %{
              "sourceId" => "src_github",
              "toolkit" => "github",
              "data" => oauth_data
            }
          }
        })

      assert MapSet.new(Enum.map(projected_drafts, & &1["url"])) ==
               MapSet.new([
                 "#{mention_pr_url}#issuecomment-8010",
                 assigned_pr_url,
                 review_pr_url
               ])

      assert Enum.all?(projected_drafts, &(&1["facts"]["draft"] == true))

      for {cand, idx} <- Enum.with_index(projected_drafts, 1) do
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_github",
          toolkit: "github",
          item_key: "oauth_draft_#{idx}",
          url: cand["url"],
          app: "GitHub",
          title: cand["title"],
          excerpt: cand["excerpt"] || "WIP",
          relationship: cand["relationship"] || "your_pull_request",
          facts: cand["facts"],
          fingerprint: "v3:oauth_draft_#{idx}",
          baseline: false,
          attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
          first_seen_at: t2,
          last_seen_at: t2,
          changed_at: t2
        })
      end

      # 2. R3 #9: Pool items that mutate mid-polish to quiet+code=true and dismissed
      code_ev_url = "https://github.com/acme/app/pull/804"
      dismissed_ev_url = "https://github.com/acme/app/pull/805"

      code_ev_item =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_github",
          toolkit: "github",
          item_key: "pr_turns_code",
          url: code_ev_url,
          app: "GitHub",
          title: "PR #804 merged",
          excerpt: "Merged",
          relationship: "your_pull_request",
          facts: %{"state" => "merged", "updated_at" => t2_iso},
          fingerprint: "v3:pr804",
          baseline: false,
          attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
          first_seen_at: t2,
          last_seen_at: t2,
          changed_at: t2
        })

      dismissed_ev_item =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_github",
          toolkit: "github",
          item_key: "pr_turns_dismissed",
          url: dismissed_ev_url,
          app: "GitHub",
          title: "PR #805 merged",
          excerpt: "Merged",
          relationship: "your_pull_request",
          facts: %{"state" => "merged", "updated_at" => t2_iso},
          fingerprint: "v3:pr805",
          baseline: false,
          attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
          first_seen_at: t2,
          last_seen_at: t2,
          changed_at: t2
        })

      # 3. R3 #10: Sensitive #fragment OTP URLs in recent_activity, pending_decisions, open_threads, brief_only
      frag_otp_activity_url = "https://acme.example.com/app#/verify?otp=847291"
      frag_token_pending_url = "https://acme.example.com/app#token=secret999"
      frag_otp_thread_url = "https://acme.example.com/app#/verify?code=123456"
      frag_otp_brief_only_url = "https://acme.example.com/app#/passcode/123456"
      safe_brief_only_url = "https://acme.slack.com/archives/C01/p1795000079000100"

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "safe_brief_control",
        url: safe_brief_only_url,
        app: "Slack",
        title: "Safe brief only item",
        excerpt: "Regular update",
        relationship: "mentioned_you",
        facts: %{"updated_at" => t2_iso},
        fingerprint: "v3:safebrief",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "at" => now_ms - 3_600_000,
          "assessment" => %{"scope_brief_only" => true, "scope_label" => "#ops"}
        },
        first_seen_at: t2,
        last_seen_at: t2,
        changed_at: t2
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "frag_otp_act",
        url: frag_otp_activity_url,
        app: "Slack",
        title: "Verify link",
        excerpt: "Open app",
        relationship: "mentioned_you",
        facts: %{"updated_at" => t2_iso},
        fingerprint: "v3:fragact",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => now_ms - 3_600_000},
        first_seen_at: t2,
        last_seen_at: t2,
        changed_at: t2
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "frag_otp_brief",
        url: frag_otp_brief_only_url,
        app: "Slack",
        title: "Brief only OTP link",
        excerpt: "Verify",
        relationship: "mentioned_you",
        facts: %{"updated_at" => t2_iso},
        fingerprint: "v3:fragbrief",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "at" => now_ms - 3_600_000,
          "assessment" => %{"scope_brief_only" => true, "scope_label" => "#ops"}
        },
        first_seen_at: t2,
        last_seen_at: t2,
        changed_at: t2
      })

      Repo.update_all(
        from(s in Comma.Data.MemberSourceState,
          where: s.profile_id == ^profile.id and s.source_id == "src_slack"
        ),
        set: [current_keys: ["frag_otp_brief", "safe_brief_control"]]
      )

      # Pending Home decision with #token= fragment (must be blocked), plus one valid active Home decision
      # that will be marked handled mid-polish (R3 #7)
      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => MailInteraction.key("src_slack", "t_frag_token"),
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_frag_token",
          "message_id" => "m_frag_token",
          "subject" => "Sensitive fragment decision",
          "text" => "Sensitive fragment decision",
          "source_url" => frag_token_pending_url,
          "automatic" => true,
          "urgency" => "normal",
          "pool" => "ordinary",
          "request_id" => "req-frag-token"
        })

      handled_mid_key = MailInteraction.key("src_slack", "t_handled_mid")
      handled_mid_url = "https://acme.slack.com/archives/C01/p1795000080000100"

      {:ok, _} =
        ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
          "action" => "present",
          "key" => handled_mid_key,
          "owner_id" => owner["id"],
          "account_id" => "src_slack",
          "channel" => "slack",
          "thread_id" => "t_handled_mid",
          "message_id" => "m_handled_mid",
          "subject" => "Active decision handled mid-polish",
          "text" => "Please approve",
          "source_url" => handled_mid_url,
          "automatic" => true,
          "urgency" => "normal",
          "pool" => "ordinary",
          "request_id" => "req-handled-mid-present"
        })

      # Open threads: one mutated mid-polish + rejected close, one blocked by live code=true, one blocked by live dismissed, one with #fragment OTP URL
      {:ok, %{open: 4}} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_mutated_rejected",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Original summary before edit",
              "quote" => "Will send",
              "counterpart" => "Kai",
              "url" => "https://acme.slack.com/archives/C01/p1795000081000100",
              "due_on" => ~D[2026-12-20],
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_live_code",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Thread citing item that turns code=true",
              "quote" => "Will verify",
              "counterpart" => "Noa",
              "url" => "https://acme.slack.com/archives/C01/p1795000082000100",
              "due_on" => ~D[2026-12-20],
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_live_dismissed",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Thread citing item that turns dismissed",
              "quote" => "Will check",
              "counterpart" => "Eli",
              "url" => "https://acme.slack.com/archives/C01/p1795000083000100",
              "due_on" => ~D[2026-12-20],
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_frag_otp_thread",
              "kind" => "promised",
              "status" => "open",
              "summary" => "OTP fragment open thread",
              "quote" => "Open link",
              "counterpart" => "Sam",
              "url" => frag_otp_thread_url,
              "due_on" => ~D[2026-12-20],
              "evidence_at" => t1
            }
          ],
          now: now
        )

      threads_by_key = OpenThreads.list(profile.id, now) |> Map.new(&{&1.thread_key, &1})
      test_pid = self()

      llm = fn messages, _opts ->
        payload = Jason.decode!(List.last(messages).content)
        send(test_pid, {:r4_payload, payload})

        # R3 #7a: Mutate open_thread summary & due_on mid-polish
        Repo.update_all(
          from(t in Comma.Data.OpenThread,
            where: t.id == ^threads_by_key["C01:t_mutated_rejected"].id
          ),
          set: [summary: "Updated summary after edit", due_on: ~D[2026-12-25]]
        )

        # R3 #7b: Mark initially active Home decision as handled mid-polish
        {:ok, _} =
          ConversationServer.mail_interaction(group_id, home, owner["id"], ctx.agent_id, %{
            "action" => "handled",
            "key" => handled_mid_key,
            "owner_id" => owner["id"],
            "account_id" => "src_slack",
            "generation" => 1,
            "resolution" => %{"summary" => "Approved", "url" => handled_mid_url},
            "request_id" => "req-handled-mid-done"
          })

        # R3 #9: Mutate pool evidence items mid-polish (one to quiet+code=true, one to dismissed)
        Repo.update_all(
          from(i in MemberSourceItem, where: i.id == ^code_ev_item.id),
          set: [attention: %{"outcome" => "quiet", "assessment" => %{"code" => true}}]
        )

        Repo.update_all(
          from(i in MemberSourceItem, where: i.id == ^dismissed_ev_item.id),
          set: [attention: %{"outcome" => "dismissed"}]
        )

        # Model returns prose omitting the rejected-close thread & still showing the handled decision
        {:ok,
         %{
           "message" =>
             "**Needs your decision**\n- [Active decision handled mid-polish](#{handled_mid_url})",
           "closes" => [
             %{
               "id" => threads_by_key["C01:t_mutated_rejected"].id,
               "reason" => "Bogus non-existent evidence",
               "evidence_url" => "https://github.com/acme/app/pull/9999"
             },
             %{
               "id" => threads_by_key["C01:t_live_code"].id,
               "reason" => "Merged 804",
               "evidence_url" => code_ev_url
             },
             %{
               "id" => threads_by_key["C01:t_live_dismissed"].id,
               "reason" => "Merged 805",
               "evidence_url" => dismissed_ev_url
             }
           ]
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r4-guards", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      assert_received {:r4_payload, payload}
      act_urls = Enum.map(payload["recentActivity"], & &1["url"])
      assert code_ev_url in act_urls
      assert dismissed_ev_url in act_urls
      refute "#{mention_pr_url}#issuecomment-8010" in act_urls
      refute mention_pr_url in act_urls
      refute assigned_pr_url in act_urls
      refute review_pr_url in act_urls
      refute frag_otp_activity_url in act_urls

      # R3 #10: Sensitive #fragment URLs excluded from all sections in model input (with positive control in rolledIntoBrief)
      refute Enum.any?(payload["pendingDecisions"] || [], &(&1["url"] == frag_token_pending_url))
      refute Enum.any?(payload["openThreads"] || [], &(&1["url"] == frag_otp_thread_url))
      rolled = Map.fetch!(payload, "rolledIntoBrief")
      assert Enum.any?(rolled, &(&1["url"] == safe_brief_only_url))
      refute Enum.any?(rolled, &(&1["url"] == frag_otp_brief_only_url))

      # R3 #9: Both live-mutated pool evidence closures were rejected inside FOR SHARE lock
      assert Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_live_code"].id).status ==
               "open"

      assert Repo.get!(Comma.Data.OpenThread, threads_by_key["C01:t_live_dismissed"].id).status ==
               "open"

      # R3 #7: Deterministic re-render from sections_after reflects updated summary/due_on and omits handled Home decision
      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      router_ctx = get_in(brief_msg, ["metadata", "proactive_router_context"])

      refute brief_text =~ "Active decision handled mid-polish"
      refute Enum.any?(router_ctx["pending_decisions"], &(&1["url"] == handled_mid_url))
      assert brief_text =~ "Updated summary after edit"
      refute brief_text =~ "Original summary before edit"

      mutated_in_ctx =
        Enum.find(
          router_ctx["open_threads"],
          &(&1["id"] == threads_by_key["C01:t_mutated_rejected"].id)
        )

      assert mutated_in_ctx["summary"] == "Updated summary after edit"
      assert mutated_in_ctx["due_on"] == "2026-12-25"
    end

    test "isolates extra review context, fails closed on Home re-read, and dedupes resolved threads" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-22 09:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      t1 = DateTime.add(now, -5 * 3_600, :second)
      t2 = DateTime.add(now, -2 * 3_600, :second)
      t3 = DateTime.add(now, -30 * 60, :second)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            },
            %{
              "connectionId" => "src_cal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      Repo.insert!(
        %Comma.Data.MemberSourceState{
          profile_id: profile.id,
          source_id: "src_cal",
          toolkit: "googlecalendar",
          collected_at: now,
          attempted_at: now,
          current_keys: ["mtg_1"]
        },
        on_conflict: :nothing
      )

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_cal",
        toolkit: "googlecalendar",
        item_key: "mtg_1",
        url: "https://calendar.google.com/event/mtg_1",
        app: "Google Calendar",
        title: "Design review",
        excerpt: "Sync",
        relationship: "invited_you",
        facts: %{
          "start" => DateTime.to_iso8601(DateTime.add(now, 2 * 3_600, :second)),
          "end" => DateTime.to_iso8601(DateTime.add(now, 3 * 3_600, :second)),
          "attendeeCount" => 2
        },
        fingerprint: "v3:mtg1",
        baseline: false,
        first_seen_at: t1,
        last_seen_at: t1,
        changed_at: t1
      })

      # Seed source B (src_github) recentActivity item that will be disabled mid-polish
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "pr_secret_b",
        url: "https://github.com/acme/secret/pull/901",
        app: "GitHub",
        title: "Secret from source B",
        excerpt: "Private update",
        relationship: "your_pull_request",
        facts: %{"state" => "merged", "updated_at" => DateTime.to_iso8601(t2)},
        fingerprint: "v3:pr901",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => DateTime.to_unix(t2, :millisecond)},
        first_seen_at: t2,
        last_seen_at: t2,
        changed_at: t2
      })

      # Persisted resolved OpenThreads (simulating re-entry after prior closure + crash before send):
      #   - resolved_old_url: brief_only item has timestamp t1 <= t2 -> must be excluded
      #   - resolved_new_url: brief_only item has timestamp t3 > t2 -> must be kept!
      resolved_old_url = "https://acme.slack.com/archives/C01/p1795000091000100"
      resolved_new_url = "https://acme.slack.com/archives/C01/p1795000092000100"

      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_already_resolved_old",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Already resolved old",
              "quote" => "Will do",
              "counterpart" => "Kai",
              "url" => resolved_old_url,
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:t_already_resolved_new",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Already resolved then updated",
              "quote" => "Will do",
              "counterpart" => "Lin",
              "url" => resolved_new_url,
              "evidence_at" => t1
            }
          ],
          now: t1
        )

      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:t_already_resolved_old",
              "kind" => "promised",
              "status" => "resolved",
              "summary" => "Already resolved old",
              "quote" => "Done",
              "counterpart" => "Kai",
              "url" => resolved_old_url,
              "evidence_at" => t2
            },
            %{
              "thread_key" => "C01:t_already_resolved_new",
              "kind" => "promised",
              "status" => "resolved",
              "summary" => "Already resolved then updated",
              "quote" => "Done",
              "counterpart" => "Lin",
              "url" => resolved_new_url,
              "evidence_at" => t2
            }
          ],
          now: t2
        )

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "brief_resolved_old",
        url: resolved_old_url,
        app: "Slack",
        title: "Stale brief duplicate of resolved thread",
        excerpt: "Old msg",
        relationship: "mentioned_you",
        facts: %{"updated_at" => DateTime.to_iso8601(t1)},
        fingerprint: "v3:brold",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "at" => now_ms - 3_600_000,
          "assessment" => %{"scope_brief_only" => true, "scope_label" => "#eng"}
        },
        first_seen_at: t1,
        last_seen_at: t1,
        changed_at: t1
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "brief_resolved_new",
        url: resolved_new_url,
        app: "Slack",
        title: "Newer brief activity after resolve",
        excerpt: "Follow-up",
        relationship: "mentioned_you",
        facts: %{"updated_at" => DateTime.to_iso8601(t3)},
        fingerprint: "v3:brnew",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "at" => now_ms - 1_800_000,
          "assessment" => %{"scope_brief_only" => true, "scope_label" => "#eng"}
        },
        first_seen_at: t3,
        last_seen_at: t3,
        changed_at: t3
      })

      Repo.update_all(
        from(s in Comma.Data.MemberSourceState,
          where: s.profile_id == ^profile.id and s.source_id == "src_slack"
        ),
        set: [current_keys: ["brief_resolved_old", "brief_resolved_new"]]
      )

      # 1. Home re-read failure returns retryable error instead of falling back to stale conversation
      assert {:error, :home_read_unavailable} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r5-home-err", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 use_llm: false,
                 conversation_fn: fn _gid, _hid -> {:error, :home_read_unavailable} end
               )

      # 2. Model sees recentActivity (source B) + valid source A link, disables source B mid-polish,
      #    returns closes: [] with unlinked "Secret from source B" text -> deterministic re-render omits source B
      llm = fn _messages, _opts ->
        Repo.get!(Comma.Data.RecommendationProfile, profile.id)
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_cal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

        {:ok,
         %{
           "message" =>
             "**Morning brief**\n- [Design review](https://calendar.google.com/event/mtg_1)\n- Note: Secret from source B was merged.",
           "closes" => []
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r5-isolation", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      router_ctx = get_in(brief_msg, ["metadata", "proactive_router_context"])

      refute brief_text =~ "Secret from source B"
      refute brief_text =~ "Stale brief duplicate of resolved thread"
      assert brief_text =~ "Newer brief activity after resolve"
      refute Enum.any?(router_ctx["brief_only_items"], &(&1["url"] == resolved_old_url))
      assert Enum.any?(router_ctx["brief_only_items"], &(&1["url"] == resolved_new_url))
    end

    test "re-renders deterministically when attendee_count changes mid-polish without extra review context" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-22 09:00:00.000000Z]
      t1 = DateTime.add(now, -5 * 3_600, :second)

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_cal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      Repo.insert!(
        %Comma.Data.MemberSourceState{
          profile_id: profile.id,
          source_id: "src_cal",
          toolkit: "googlecalendar",
          collected_at: now,
          attempted_at: now,
          current_keys: ["mtg_only"]
        },
        on_conflict: :nothing
      )

      meeting =
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_cal",
          toolkit: "googlecalendar",
          item_key: "mtg_only",
          url: "https://calendar.google.com/event/mtg_only",
          app: "Google Calendar",
          title: "Architecture sync",
          excerpt: "Sync",
          relationship: "invited_you",
          facts: %{
            "start" => DateTime.to_iso8601(DateTime.add(now, 2 * 3_600, :second)),
            "end" => DateTime.to_iso8601(DateTime.add(now, 3 * 3_600, :second)),
            "attendeeCount" => 2
          },
          fingerprint: "v3:mtg_only",
          baseline: false,
          first_seen_at: t1,
          last_seen_at: t1,
          changed_at: t1
        })

      llm = fn messages, _opts ->
        payload = messages |> Enum.at(1) |> Map.fetch!(:content) |> Jason.decode!()
        assert Map.get(payload, "recentActivity", []) == []
        assert Map.get(payload, "openThreads", []) == []

        Repo.update_all(
          from(i in MemberSourceItem, where: i.id == ^meeting.id),
          set: [
            facts: %{
              "start" => DateTime.to_iso8601(DateTime.add(now, 2 * 3_600, :second)),
              "end" => DateTime.to_iso8601(DateTime.add(now, 3 * 3_600, :second)),
              "attendeeCount" => 5
            }
          ]
        )

        {:ok,
         %{
           "message" =>
             "Custom LLM prose: [Architecture sync](https://calendar.google.com/event/mtg_only) with 2 attendees.",
           "closes" => []
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r6-attendee", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      router_ctx = get_in(brief_msg, ["metadata", "proactive_router_context"])

      refute brief_text =~ "Custom LLM prose"
      assert brief_text =~ "Architecture sync"
      assert [mtg_ctx] = router_ctx["meetings"]
      assert mtg_ctx["attendee_count"] == 5
    end

    test "keeps open sibling on same URL when only one kind closes (initial and re-entry)" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-22 09:00:00.000000Z]
      t1 = DateTime.add(now, -5 * 3_600, :second)
      t2 = DateTime.add(now, -2 * 3_600, :second)
      shared_url = "https://acme.slack.com/archives/C01/p1795000095000100"
      evidence_url = "https://github.com/acme/repo/pull/777"

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:shared_sibling",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Send PR #777",
              "quote" => "I'll push the PR today",
              "counterpart" => "Kai",
              "url" => shared_url,
              "evidence_at" => t1
            },
            %{
              "thread_key" => "C01:shared_sibling",
              "kind" => "blocked",
              "status" => "open",
              "summary" => "Waiting on staging credentials from Ops",
              "quote" => "Still blocked on staging creds",
              "counterpart" => "Ops",
              "url" => shared_url,
              "evidence_at" => t1
            }
          ],
          now: t1
        )

      [promised_thread] =
        OpenThreads.list(profile.id, now) |> Enum.filter(&(&1.kind == "promised"))

      [blocked_thread] =
        OpenThreads.list(profile.id, now) |> Enum.filter(&(&1.kind == "blocked"))

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "pr_777",
        url: evidence_url,
        app: "GitHub",
        title: "PR #777 merged",
        excerpt: "Merged",
        relationship: "your_pull_request",
        facts: %{"state" => "merged", "updated_at" => DateTime.to_iso8601(t2)},
        fingerprint: "v3:pr777",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => DateTime.to_unix(t2, :millisecond)},
        first_seen_at: t2,
        last_seen_at: t2,
        changed_at: t2
      })

      llm = fn _messages, _opts ->
        {:ok,
         %{
           "message" => "**Morning brief**",
           "closes" => [
             %{
               "id" => promised_thread.id,
               "reason" => "PR #777 merged",
               "evidence_url" => evidence_url
             }
           ]
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r6-sibling-1", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      router_ctx = get_in(brief_msg, ["metadata", "proactive_router_context"])

      refute brief_text =~ "Send PR #777"
      assert brief_text =~ "Waiting on staging credentials from Ops"
      assert Enum.map(router_ctx["open_threads"], & &1["id"]) == [blocked_thread.id]

      # Re-entry (next day with same DB state): still shows the open blocked sibling identically
      next_day = DateTime.add(now, 86_400, :second)

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r6-sibling-2", trigger: "schedule"},
                 %{},
                 "en",
                 now: next_day,
                 use_llm: false
               )

      {:ok, msgs2} = Conversations.list_group_conversation_messages(group_id, home)

      reentry_msg =
        msgs2
        |> Enum.filter(&(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
        |> List.last()

      reentry_text = Enum.find(reentry_msg["content"], &(&1["type"] == "text"))["text"]
      reentry_ctx = get_in(reentry_msg, ["metadata", "proactive_router_context"])

      refute reentry_text =~ "Send PR #777"
      assert reentry_text =~ "Waiting on staging credentials from Ops"
      assert Enum.map(reentry_ctx["open_threads"], & &1["id"]) == [blocked_thread.id]
    end

    test "same-turn closure at t2 keeps newer t3 brief_only item on initial run and re-entry" do
      {_owner, workspace, profile, _ctx, home} = setup_owner_workspace("UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-22 09:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      t1 = DateTime.add(now, -5 * 3_600, :second)
      t2 = DateTime.add(now, -3 * 3_600, :second)
      t3 = DateTime.add(now, -30 * 60, :second)
      thread_url = "https://acme.slack.com/archives/C01/p1795000096000100"
      evidence_url = "https://github.com/acme/repo/pull/778"

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_github",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      seed_healthy_source_states!(profile.id, ~w(src_slack src_github), now)

      {:ok, _} =
        OpenThreads.record(
          profile.id,
          "src_slack",
          "slack",
          [
            %{
              "thread_key" => "C01:same_turn_t2",
              "kind" => "promised",
              "status" => "open",
              "summary" => "Ship PR #778",
              "quote" => "Will ship PR #778",
              "counterpart" => "Kai",
              "url" => thread_url,
              "evidence_at" => t1
            }
          ],
          now: t1
        )

      [thread] = OpenThreads.list(profile.id, now)

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_github",
        toolkit: "github",
        item_key: "pr_778",
        url: evidence_url,
        app: "GitHub",
        title: "PR #778 merged",
        excerpt: "Merged",
        relationship: "your_pull_request",
        facts: %{"state" => "merged", "updated_at" => DateTime.to_iso8601(t2)},
        fingerprint: "v3:pr778",
        baseline: false,
        attention: %{"outcome" => "quiet", "at" => DateTime.to_unix(t2, :millisecond)},
        first_seen_at: t2,
        last_seen_at: t2,
        changed_at: t2
      })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_slack",
        toolkit: "slack",
        item_key: "brief_newer_t3",
        url: thread_url,
        app: "Slack",
        title: "New follow-up comment at t3",
        excerpt: "Also check canary metrics",
        relationship: "mentioned_you",
        facts: %{"updated_at" => DateTime.to_iso8601(t3)},
        fingerprint: "v3:br_t3",
        baseline: false,
        attention: %{
          "outcome" => "quiet",
          "at" => now_ms - 1_800_000,
          "assessment" => %{"scope_brief_only" => true, "scope_label" => "#eng"}
        },
        first_seen_at: t3,
        last_seen_at: t3,
        changed_at: t3
      })

      Repo.update_all(
        from(s in Comma.Data.MemberSourceState,
          where: s.profile_id == ^profile.id and s.source_id == "src_slack"
        ),
        set: [current_keys: ["brief_newer_t3"]]
      )

      llm = fn _messages, _opts ->
        {:ok,
         %{
           "message" => "**Morning brief**",
           "closes" => [
             %{
               "id" => thread.id,
               "reason" => "PR #778 merged",
               "evidence_url" => evidence_url
             }
           ]
         }}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r6-t3-1", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 llm_fn: llm
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]
      router_ctx = get_in(brief_msg, ["metadata", "proactive_router_context"])

      refute brief_text =~ "Ship PR #778"
      assert brief_text =~ "New follow-up comment at t3"
      assert Enum.any?(router_ctx["brief_only_items"], &(&1["url"] == thread_url))

      # Re-entry with persisted resolved thread (next calendar day at 08:15Z, within 24h lookback): identical brief_only retention
      reentry_now = ~U[2026-12-23 08:15:00.000000Z]

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-r6-t3-2", trigger: "schedule"},
                 %{},
                 "en",
                 now: reentry_now,
                 use_llm: false
               )

      {:ok, msgs2} = Conversations.list_group_conversation_messages(group_id, home)

      reentry_msg =
        msgs2
        |> Enum.filter(&(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
        |> List.last()

      reentry_text = Enum.find(reentry_msg["content"], &(&1["type"] == "text"))["text"]
      reentry_ctx = get_in(reentry_msg, ["metadata", "proactive_router_context"])

      refute reentry_text =~ "Ship PR #778"
      assert reentry_text =~ "New follow-up comment at t3"
      assert Enum.any?(reentry_ctx["brief_only_items"], &(&1["url"] == thread_url))
    end

    test "appends 1-line reflection check-in on non-empty brief, writes router_context + metadata, skips empty briefs, skips disabled sources, and omits when exceeding 900 chars" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Asia/Shanghai")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-22 00:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      old_72h = now_ms - 72 * 3_600_000

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_gh",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            },
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            },
            %{
              "connectionId" => "src_disabled",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => false
            }
          ]
        })
        |> Repo.update()

      # Seed 3 unengaged automatic notifications from enabled src_gh and 4 from disabled src_disabled.
      gh_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 3, "Noise alert")
      disabled_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 4, "Disabled alert")
      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)

      unengaged_entries =
        gh_ids
        |> Enum.with_index(1)
        |> Map.new(fn {msg_id, i} ->
          {"gh-noise-#{i}",
           %{
             "owner_id" => owner["id"],
             "automatic" => true,
             "account_id" => "src_gh",
             "state" => "active",
             "home_message_id" => msg_id,
             "subject" => "Routine CI digest ##{i}",
             "source_url" => "https://github.com/AFK-surf/noise-repo/pull/#{i}",
             "decision" => %{"decision" => "notify"},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_72h
           }}
        end)
        |> Map.merge(
          disabled_ids
          |> Enum.with_index(1)
          |> Map.new(fn {msg_id, i} ->
            {"disabled-noise-#{i}",
             %{
               "owner_id" => owner["id"],
               "automatic" => true,
               "account_id" => "src_disabled",
               "state" => "active",
               "home_message_id" => msg_id,
               "subject" => "Disabled source digest ##{i}",
               "source_url" => "https://github.com/AFK-surf/disabled-repo/pull/#{i}",
               "decision" => %{"decision" => "notify"},
               "assessment" => %{"link" => "portrait"},
               "changed_at" => old_72h
             }}
          end)
        )

      updated_meta = Map.put(conv["metadata"] || %{}, "mail_interactions", unengaged_entries)

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, home, %{
                 "metadata" => updated_meta
               })

      # 1) Empty brief MUST stay strictly :empty even with borderline noise candidates present.
      assert {:ok, :empty} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-empty-refl", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false
               )

      # 2) Add a real meeting so the brief is non-empty -> appends check-in for enabled src_gh (skipping disabled src_disabled even though it has count=4!).
      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_refl_1",
        url: "https://calendar.google.com/event?eid=refl1",
        app: "Google Calendar",
        title: "Product Sync",
        excerpt: "Weekly sync",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-22T02:00:00Z"},
          "end" => %{"dateTime" => "2026-12-22T03:00:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Alex, Sam"
        },
        fingerprint: "v3:mtg_refl_1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        app: "Google Calendar",
        collected_at: now,
        baseline_at: now,
        attempted_at: now,
        current_keys: ["mtg_refl_1"]
      })

      test_pid = self()

      ctx_fn = fn _gid, _req_id, payload, _meta ->
        send(test_pid, {:router_ctx_payload, Jason.decode!(payload.content)})
        {:ok, %{}}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-zh-refl", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: now,
                 use_llm: false,
                 ctx_fn: ctx_fn
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]

      assert brief_text =~ "顺带一问：过去两周来自 AFK-surf/noise-repo 的 3 条常规提醒你都没点开"
      assert visible_length(brief_text) <= 900

      expected_token =
        CommaWeb.MemberPortrait.reflection_dedupe_token("github_repo:afk-surf/noise-repo")

      assert get_in(brief_msg, ["metadata", "proactive_reflection_bucket"]) == expected_token

      assert get_in(brief_msg, ["metadata", "proactive_router_context", "reflection_checkin"]) ==
               %{
                 "bucket" => expected_token,
                 "label" => "AFK-surf/noise-repo",
                 "unengaged" => 3
               }

      assert_received {:router_ctx_payload, posted_ctx}

      assert posted_ctx["reflection_checkin"] == %{
               "bucket" => expected_token,
               "label" => "AFK-surf/noise-repo",
               "unengaged" => 3
             }

      # 3) Next day (within 30-day cooldown): same bucket is NOT asked again.
      next_day = ~U[2026-12-23 00:00:00.000000Z]

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_refl_2",
        url: "https://calendar.google.com/event?eid=refl2",
        app: "Google Calendar",
        title: "Design Review",
        excerpt: "Review",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-23T02:00:00Z"},
          "end" => %{"dateTime" => "2026-12-23T03:00:00Z"},
          "attendeeCount" => 2,
          "attendeesSummary" => "Sam"
        },
        fingerprint: "v3:mtg_refl_2",
        baseline: false,
        first_seen_at: next_day,
        last_seen_at: next_day,
        changed_at: next_day
      })

      Repo.update_all(
        from(s in MemberSourceState,
          where: s.profile_id == ^profile.id and s.source_id == "src_gcal"
        ),
        set: [current_keys: ["mtg_refl_2"], collected_at: next_day, attempted_at: next_day]
      )

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-day2-dedup", trigger: "schedule"},
                 %{},
                 "zh-CN",
                 now: next_day,
                 use_llm: false,
                 ctx_fn: ctx_fn
               )

      {:ok, msgs2} = Conversations.list_group_conversation_messages(group_id, home)

      day2_msg =
        msgs2
        |> Enum.filter(&(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
        |> List.last()

      day2_text = Enum.find(day2_msg["content"], &(&1["type"] == "text"))["text"]
      refute day2_text =~ "顺带一问"
      assert get_in(day2_msg, ["metadata", "proactive_reflection_bucket"]) == nil

      assert get_in(day2_msg, ["metadata", "proactive_router_context", "reflection_checkin"]) ==
               nil

      _ = ctx
    end

    test "omits a reflection that would exceed 900 visible graphemes" do
      assert_reflection_omitted(:visible)
    end

    test "omits a reflection that would exceed 8192 bytes with visible space left" do
      assert_reflection_omitted(:bytes)
    end

    defp assert_reflection_omitted(limit) do
      {owner, workspace, profile, _ctx, home} = setup_owner_workspace("Etc/UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-22 08:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      old_72h = now_ms - 72 * 3_600_000

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_gh",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            },
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)

      entries =
        Map.new(1..3, fn i ->
          {"gh-long-#{i}",
           %{
             "owner_id" => owner["id"],
             "automatic" => true,
             "account_id" => "src_gh",
             "state" => "active",
             "home_message_id" => "msg-gh-long-#{i}",
             "subject" => "Routine CI ##{i}",
             "source_url" => "https://github.com/AFK-surf/long-brief-repo/pull/#{i}",
             "decision" => %{"decision" => "notify"},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_72h
           }}
        end)

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, home, %{
                 "metadata" => Map.put(conv["metadata"] || %{}, "mail_interactions", entries)
               })

      urls =
        for n <- 1..5 do
          url = String.pad_trailing("https://calendar.google.com/event?eid=long#{n}", 380, "x")

          Repo.insert!(%MemberSourceItem{
            profile_id: profile.id,
            source_id: "src_gcal",
            toolkit: "googlecalendar",
            item_key: "mtg_long_#{n}",
            url: url,
            app: "Google Calendar",
            title:
              case limit do
                :visible -> String.pad_trailing("Architecture Review #{n}", 80, "x")
                :bytes -> "Architecture Review #{n}A" <> String.duplicate("\u0301", 568)
              end,
            excerpt: "Sync",
            relationship: "your_recent_inbox_and_upcoming_events",
            facts: %{
              "start" => %{"dateTime" => "2026-12-22T10:00:00Z"},
              "end" => %{"dateTime" => "2026-12-22T11:00:00Z"},
              "attendeeCount" => 4,
              "attendeesSummary" => String.pad_trailing("Alex, Sam, Pat, Taylor ", 60, "y")
            },
            fingerprint: "v3:mtg_long_1",
            baseline: false,
            first_seen_at: now,
            last_seen_at: now,
            changed_at: now
          })

          url
        end

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        app: "Google Calendar",
        collected_at: now,
        baseline_at: now,
        attempted_at: now,
        current_keys: Enum.map(1..5, &"mtg_long_#{&1}")
      })

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-long-refl", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 use_llm: false
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]

      case limit do
        :visible ->
          assert visible_length(brief_text) in 800..900

        :bytes ->
          assert visible_length(brief_text) < 700
          assert byte_size(brief_text) in 8100..8192
      end

      for url <- urls, do: assert(brief_text =~ url)
      refute brief_text =~ "Quick check:"
      assert get_in(brief_msg, ["metadata", "proactive_reflection_bucket"]) == nil
    end

    test "deduplicates reflection across 30-day PG briefs even when 15+ newer Home messages push yesterday's brief out of history, and fail-closes reflection only on DB error" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Etc/UTC")
      group_id = workspace["default_group_id"]
      day1 = ~U[2026-12-22 08:00:00.000000Z]
      day1_ms = DateTime.to_unix(day1, :millisecond)
      old_72h = day1_ms - 72 * 3_600_000

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_gh",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            },
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      pg_dedup_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 3, "PG dedup alert")
      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)

      entries =
        pg_dedup_ids
        |> Enum.with_index(1)
        |> Map.new(fn {msg_id, i} ->
          {"gh-pgdedup-#{i}",
           %{
             "owner_id" => owner["id"],
             "automatic" => true,
             "account_id" => "src_gh",
             "state" => "active",
             "home_message_id" => msg_id,
             "subject" => "CI Digest ##{i}",
             "source_url" => "https://github.com/AFK-surf/pg-dedup-repo/pull/#{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_72h},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_72h
           }}
        end)

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, home, %{
                 "metadata" => Map.put(conv["metadata"] || %{}, "mail_interactions", entries)
               })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_pg_1",
        url: "https://calendar.google.com/event?eid=pg1",
        app: "Google Calendar",
        title: "Daily Standup",
        excerpt: "Sync",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-22T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-22T10:30:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Alex, Sam"
        },
        fingerprint: "v3:mtg_pg_1",
        baseline: false,
        first_seen_at: day1,
        last_seen_at: day1,
        changed_at: day1
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        app: "Google Calendar",
        collected_at: day1,
        baseline_at: day1,
        attempted_at: day1,
        current_keys: ["mtg_pg_1"]
      })

      # Day 1: brief asks reflection question and includes src_gh in proactive_used_source_ids
      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-pg-d1", trigger: "schedule"},
                 %{},
                 "en",
                 now: day1,
                 use_llm: false
               )

      {:ok, msgs1} = Conversations.list_group_conversation_messages(group_id, home)

      day1_msg =
        Enum.find(msgs1, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      assert get_in(day1_msg, ["metadata", "proactive_reflection_bucket"]) ==
               CommaWeb.MemberPortrait.reflection_dedupe_token(
                 "github_repo:afk-surf/pg-dedup-repo"
               )

      assert "src_gh" in get_in(day1_msg, ["metadata", "proactive_used_source_ids"])

      # Insert 15 newer messages in Home so Day 1's brief is pushed out of the last-12 history window
      Enum.each(1..15, fn idx ->
        assert {:ok, _} =
                 ConversationServer.append_group_conversation_agent_message(
                   group_id,
                   home,
                   ctx.agent_id,
                   %{"content" => [%{"type" => "text", "text" => "chatter #{idx}"}]}
                 )
      end)

      day2 = ~U[2026-12-23 08:00:00.000000Z]

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_pg_2",
        url: "https://calendar.google.com/event?eid=pg2",
        app: "Google Calendar",
        title: "Planning",
        excerpt: "Sync",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-23T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-23T10:30:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Alex, Sam"
        },
        fingerprint: "v3:mtg_pg_2",
        baseline: false,
        first_seen_at: day2,
        last_seen_at: day2,
        changed_at: day2
      })

      Repo.update_all(
        from(s in MemberSourceState,
          where: s.profile_id == ^profile.id and s.source_id == "src_gcal"
        ),
        set: [current_keys: ["mtg_pg_2"], collected_at: day2, attempted_at: day2]
      )

      # Day 2: still deduplicated via 30-day PG lookup despite >12 newer messages!
      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-pg-d2", trigger: "schedule"},
                 %{},
                 "en",
                 now: day2,
                 use_llm: false
               )

      {:ok, msgs2} = Conversations.list_group_conversation_messages(group_id, home)

      day2_msg =
        msgs2
        |> Enum.filter(&(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
        |> List.last()

      day2_text = Enum.find(day2_msg["content"], &(&1["type"] == "text"))["text"]
      refute day2_text =~ "Quick check:"
      assert get_in(day2_msg, ["metadata", "proactive_reflection_bucket"]) == nil

      # Day 3: if recent_briefs_fn returns an error, fail-closed skips ONLY the reflection line and delivers core brief
      day3 = ~U[2026-12-24 08:00:00.000000Z]

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_pg_3",
        url: "https://calendar.google.com/event?eid=pg3",
        app: "Google Calendar",
        title: "Retro",
        excerpt: "Sync",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-24T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-24T10:30:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Alex, Sam"
        },
        fingerprint: "v3:mtg_pg_3",
        baseline: false,
        first_seen_at: day3,
        last_seen_at: day3,
        changed_at: day3
      })

      Repo.update_all(
        from(s in MemberSourceState,
          where: s.profile_id == ^profile.id and s.source_id == "src_gcal"
        ),
        set: [current_keys: ["mtg_pg_3"], collected_at: day3, attempted_at: day3]
      )

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-pg-d3", trigger: "schedule"},
                 %{},
                 "en",
                 now: day3,
                 use_llm: false,
                 recent_briefs_fn: fn _scope, _ids -> {:error, :db_unavailable} end
               )

      {:ok, msgs3} = Conversations.list_group_conversation_messages(group_id, home)

      day3_msg =
        msgs3
        |> Enum.filter(&(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
        |> List.last()

      day3_text = Enum.find(day3_msg["content"], &(&1["type"] == "text"))["text"]
      assert day3_text =~ "Retro"
      refute day3_text =~ "Quick check:"
    end

    test "downgrades cleanly to core brief without reflection line if reflection source is disabled just before posting" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Etc/UTC")
      group_id = workspace["default_group_id"]
      now = ~U[2026-12-22 08:00:00.000000Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      old_72h = now_ms - 72 * 3_600_000

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_gh",
              "toolkit" => "github",
              "appId" => "github",
              "enabled" => true
            },
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      race_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 3, "Race alert")
      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)

      entries =
        race_ids
        |> Enum.with_index(1)
        |> Map.new(fn {msg_id, i} ->
          {"gh-race-#{i}",
           %{
             "owner_id" => owner["id"],
             "automatic" => true,
             "account_id" => "src_gh",
             "state" => "active",
             "home_message_id" => msg_id,
             "subject" => "CI Race ##{i}",
             "source_url" => "https://github.com/AFK-surf/race-repo/pull/#{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_72h},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_72h
           }}
        end)

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, home, %{
                 "metadata" => Map.put(conv["metadata"] || %{}, "mail_interactions", entries)
               })

      Repo.insert!(%MemberSourceItem{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        item_key: "mtg_race_1",
        url: "https://calendar.google.com/event?eid=race1",
        app: "Google Calendar",
        title: "Design Sync",
        excerpt: "Sync",
        relationship: "your_recent_inbox_and_upcoming_events",
        facts: %{
          "start" => %{"dateTime" => "2026-12-22T10:00:00Z"},
          "end" => %{"dateTime" => "2026-12-22T10:30:00Z"},
          "attendeeCount" => 2,
          "attendeesSummary" => "Sam"
        },
        fingerprint: "v3:mtg_race_1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      Repo.insert!(%MemberSourceState{
        profile_id: profile.id,
        source_id: "src_gcal",
        toolkit: "googlecalendar",
        app: "Google Calendar",
        collected_at: now,
        baseline_at: now,
        attempted_at: now,
        current_keys: ["mtg_race_1"]
      })

      # Simulate disabling src_gh right when recent_briefs_fn runs (after fresh_enabled_ids was read, before post_home_brief's still_deliverable?)
      recent_briefs_fn = fn _scope, _ids ->
        Repo.get!(Comma.Data.RecommendationProfile, profile.id)
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update!()

        {:ok, []}
      end

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-race-downgrade", trigger: "schedule"},
                 %{},
                 "en",
                 now: now,
                 use_llm: false,
                 recent_briefs_fn: recent_briefs_fn
               )

      {:ok, msgs} = Conversations.list_group_conversation_messages(group_id, home)

      brief_msg =
        Enum.find(msgs, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      brief_text = Enum.find(brief_msg["content"], &(&1["type"] == "text"))["text"]

      assert brief_text =~ "Design Sync"
      refute brief_text =~ "Quick check:"
      assert get_in(brief_msg, ["metadata", "proactive_reflection_bucket"]) == nil
      assert get_in(brief_msg, ["metadata", "proactive_used_source_ids"]) == ["src_gcal"]
    end

    test "supports Slack/Feishu check-ins, compacted dismissed, cross-window replies, 29d22h dedupe, and repair guard" do
      {owner, workspace, profile, ctx, home} = setup_owner_workspace("Etc/UTC")
      group_id = workspace["default_group_id"]
      day1 = ~U[2026-12-22 08:00:00.000000Z]
      day1_ms = DateTime.to_unix(day1, :millisecond)
      old_72h = day1_ms - 72 * 3_600_000

      {:ok, profile} =
        profile
        |> Ecto.Changeset.change(%{
          sources: [
            %{
              "connectionId" => "src_slack",
              "toolkit" => "slack",
              "appId" => "slack",
              "enabled" => true
            },
            %{
              "connectionId" => "src_feishu",
              "toolkit" => "feishu",
              "appId" => "feishu",
              "enabled" => true
            },
            %{
              "connectionId" => "src_gcal",
              "toolkit" => "googlecalendar",
              "appId" => "googlecalendar",
              "enabled" => true
            }
          ]
        })
        |> Repo.update()

      # 1) Create a Direct Home alert message + real owner reply, plus a close-action card + close reply,
      # then push them out of the 24-msg window with 25 chatter messages AND archive them (payload -> NULL in PG)
      {:ok, direct_msg} =
        ConversationServer.append_group_conversation_agent_message(
          group_id,
          home,
          ctx.agent_id,
          %{"content" => [%{"type" => "text", "text" => "Replied Slack alert"}]}
        )

      {:ok, _reply_msg} =
        SalixIM.RouterConversationInput.append_user_message(
          group_id,
          %{
            "user_id" => owner["id"],
            "reply_to_message_id" => direct_msg["message_id"],
            "content" => [%{"type" => "text", "text" => "Got it, handling now"}]
          }
        )

      replied_extra_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 3, "Replied extra")
      unsafe_feishu_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 4, "Unsafe label")
      build_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 3, "Build alert")

      Enum.each(1..25, fn idx ->
        assert {:ok, _} =
                 ConversationServer.append_group_conversation_agent_message(
                   group_id,
                   home,
                   ctx.agent_id,
                   %{"content" => [%{"type" => "text", "text" => "chatter #{idx}"}]}
                 )
      end)

      # Explicitly archive messages so PG payload is set to NULL and reply_window_for_targets MUST hydrate from archive!
      assert {:ok, _} = ConversationServer.archive_messages(group_id, home)

      # Seed: (a) compacted >7d dismissed entry with %{"dismissed" => true}, (b) replied Slack bucket (must NOT be asked),
      # (c) higher-count unsafe label "Build oc_abcd_efgh" (must be rejected BEFORE Enum.take(1)),
      # (d) unengaged Slack #build (slack_channel:C222222222) which becomes the fallback winner
      {:ok, conv} = Conversations.get_group_conversation_record(group_id, home)

      entries =
        %{
          "compacted-dismissed" => %{
            "owner_id" => owner["id"],
            "automatic" => true,
            "account_id" => "src_slack",
            "state" => "handled",
            "resolution" => %{"dismissed" => true},
            "subject" => "Old dismissed item",
            "source_url" => "https://acme.slack.com/archives/C999999999/p1",
            "decision" => %{"decision" => "notify", "decided_at" => day1_ms - 9 * 86_400_000},
            "changed_at" => day1_ms - 9 * 86_400_000
          }
        }
        |> Map.merge(
          [direct_msg["message_id"] | replied_extra_ids]
          |> Enum.with_index(1)
          |> Map.new(fn {msg_id, i} ->
            {"replied-slack-#{i}",
             %{
               "owner_id" => owner["id"],
               "automatic" => true,
               "account_id" => "src_slack",
               "channel" => "#replied-chan",
               "scope" => %{"key" => "slack_channel:C111111111", "label" => "#replied-chan"},
               "state" => "active",
               "home_message_id" => msg_id,
               "subject" => "Alert ##{i}",
               "decision" => %{"decision" => "notify", "decided_at" => old_72h},
               "assessment" => %{"link" => "portrait"},
               "changed_at" => old_72h
             }}
          end)
        )
        |> Map.merge(
          unsafe_feishu_ids
          |> Enum.with_index(1)
          |> Map.new(fn {msg_id, i} ->
            {"unsafe-oc-#{i}",
             %{
               "owner_id" => owner["id"],
               "automatic" => true,
               "account_id" => "src_feishu",
               "channel" => "Build oc_abcd_efgh",
               "scope" => %{
                 "key" => "feishu_chat:oc_abcd_efgh",
                 "label" => "Build oc_abcd_efgh"
               },
               "state" => "active",
               "home_message_id" => msg_id,
               "subject" => "Unsafe Feishu ##{i}",
               "decision" => %{"decision" => "notify", "decided_at" => old_72h},
               "assessment" => %{"link" => "portrait"},
               "changed_at" => old_72h
             }}
          end)
        )
        |> Map.merge(
          build_ids
          |> Enum.with_index(1)
          |> Map.new(fn {msg_id, i} ->
            {"slack-build-#{i}",
             %{
               "owner_id" => owner["id"],
               "automatic" => true,
               "account_id" => "src_slack",
               "channel" => "#build",
               "scope" => %{"key" => "slack_channel:C222222222", "label" => "#build"},
               "state" => "active",
               "home_message_id" => msg_id,
               "subject" => "Build failed ##{i}",
               "advised_text" => if(i == 1, do: "Build failed on main", else: nil),
               "source_url" => "https://acme.slack.com/archives/C222222222/p#{i}",
               "decision" => %{"decision" => "notify", "decided_at" => old_72h},
               "assessment" => %{"link" => "portrait"},
               "changed_at" => old_72h
             }}
          end)
        )

      assert {:ok, updated_conv} =
               ConversationServer.update_group_conversation(group_id, home, %{
                 "metadata" => Map.put(conv["metadata"] || %{}, "mail_interactions", entries)
               })

      # Verify compacted %{"dismissed" => true} does NOT crash Screening.matched_prior_advice
      # and still returns the active positive-control match (correct argument order: matters first, items second)
      matters = CommaWeb.ProactiveCheck.Screening.matters(updated_conv, owner["id"], day1)

      matched =
        CommaWeb.ProactiveCheck.Screening.matched_prior_advice(
          matters,
          [
            %{"url" => "https://acme.slack.com/archives/C999999999/p1"},
            %{"url" => "https://acme.slack.com/archives/C222222222/p1"}
          ]
        )

      assert Enum.any?(matched, &(&1["priorAdvice"] == "Build failed on main"))

      seed_meeting = fn date_dt, key, title ->
        Repo.insert!(%MemberSourceItem{
          profile_id: profile.id,
          source_id: "src_gcal",
          toolkit: "googlecalendar",
          item_key: key,
          url: "https://calendar.google.com/event?eid=#{key}",
          app: "Google Calendar",
          title: title,
          excerpt: "Sync",
          relationship: "your_recent_inbox_and_upcoming_events",
          facts: %{
            "start" => %{"dateTime" => DateTime.to_iso8601(DateTime.add(date_dt, 3_600, :second))},
            "end" => %{"dateTime" => DateTime.to_iso8601(DateTime.add(date_dt, 5_400, :second))},
            "attendeeCount" => 2,
            "attendeesSummary" => "Sam"
          },
          fingerprint: "v3:#{key}",
          baseline: false,
          first_seen_at: date_dt,
          last_seen_at: date_dt,
          changed_at: date_dt
        })

        Repo.insert!(
          %MemberSourceState{
            profile_id: profile.id,
            source_id: "src_gcal",
            toolkit: "googlecalendar",
            app: "Google Calendar",
            collected_at: date_dt,
            baseline_at: date_dt,
            attempted_at: date_dt,
            current_keys: [key]
          },
          on_conflict: {:replace, [:collected_at, :attempted_at, :current_keys]},
          conflict_target: [:profile_id, :source_id]
        )
      end

      seed_meeting.(day1, "mtg_sf_1", "Standup 1")

      # Deliver Day 1: #replied-chan is skipped (replied 25+ msgs ago!), #build IS asked with opaque scope token & no raw C222222222!
      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sf-1", trigger: "schedule"},
                 %{},
                 "en",
                 now: day1,
                 use_llm: false
               )

      {:ok, msgs1} = Conversations.list_group_conversation_messages(group_id, home)

      brief1 =
        Enum.find(msgs1, &(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))

      text1 = Enum.find(brief1["content"], &(&1["type"] == "text"))["text"]
      assert text1 =~ "#build"
      refute text1 =~ "#replied-chan"
      refute text1 =~ "C222222222"

      bucket1 = get_in(brief1, ["metadata", "proactive_reflection_bucket"])

      assert bucket1 ==
               CommaWeb.MemberPortrait.reflection_dedupe_token("slack_channel:C222222222")

      refute bucket1 =~ "C222222222"

      # 2) At 29d 22h later (30th calendar day, pushed out of last 12 msgs), #build is STILL deduplicated!
      # Add 15 chatter messages & shift #build entries to stay inside 14d window relative to day30
      day30 = DateTime.add(day1, 29 * 86_400 + 22 * 3_600, :second)
      day30_ms = DateTime.to_unix(day30, :millisecond)
      old_72h_d30 = day30_ms - 72 * 3_600_000

      Enum.each(1..15, fn idx ->
        assert {:ok, _} =
                 ConversationServer.append_group_conversation_agent_message(
                   group_id,
                   home,
                   ctx.agent_id,
                   %{"content" => [%{"type" => "text", "text" => "late chatter #{idx}"}]}
                 )
      end)

      d30_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 3, "Build d30")
      {:ok, conv2} = Conversations.get_group_conversation_record(group_id, home)

      d30_entries =
        d30_ids
        |> Enum.with_index(1)
        |> Map.new(fn {msg_id, i} ->
          {"slack-build-d30-#{i}",
           %{
             "owner_id" => owner["id"],
             "automatic" => true,
             "account_id" => "src_slack",
             "channel" => "#build",
             "scope" => %{"key" => "slack_channel:C222222222", "label" => "#build"},
             "state" => "active",
             "home_message_id" => msg_id,
             "subject" => "Build failed ##{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_72h_d30},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_72h_d30
           }}
        end)

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, home, %{
                 "metadata" => Map.put(conv2["metadata"] || %{}, "mail_interactions", d30_entries)
               })

      seed_meeting.(day30, "mtg_sf_30", "Standup 30")

      assert {:ok, :delivered} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sf-30", trigger: "schedule"},
                 %{},
                 "en",
                 now: day30,
                 use_llm: false
               )

      {:ok, msgs30} = Conversations.list_group_conversation_messages(group_id, home)

      brief30 =
        msgs30
        |> Enum.filter(&(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
        |> List.last()

      text30 = Enum.find(brief30["content"], &(&1["type"] == "text"))["text"]
      refute text30 =~ "Quick check:"

      # 3) Feishu group (feishu_chat:oc_abcdef12) check-in works with no raw oc_ ID, and repair_committed_delivery skips if src_feishu is disabled during retry!
      day31 = DateTime.add(day30, 86_400, :second)
      day31_ms = DateTime.to_unix(day31, :millisecond)
      old_72h_d31 = day31_ms - 72 * 3_600_000

      feishu_ids = append_home_alert_ids!(group_id, home, ctx.agent_id, 3, "Feishu CI")
      {:ok, conv3} = Conversations.get_group_conversation_record(group_id, home)

      feishu_entries =
        feishu_ids
        |> Enum.with_index(1)
        |> Map.new(fn {msg_id, i} ->
          {"feishu-grp-#{i}",
           %{
             "owner_id" => owner["id"],
             "automatic" => true,
             "account_id" => "src_feishu",
             "channel" => "Build Alerts",
             "scope" => %{"key" => "feishu_chat:oc_abcdef12", "label" => "Build Alerts"},
             "state" => "active",
             "home_message_id" => msg_id,
             "subject" => "Feishu CI ##{i}",
             "decision" => %{"decision" => "notify", "decided_at" => old_72h_d31},
             "assessment" => %{"link" => "portrait"},
             "changed_at" => old_72h_d31
           }}
        end)

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, home, %{
                 "metadata" =>
                   Map.put(conv3["metadata"] || %{}, "mail_interactions", feishu_entries)
               })

      seed_meeting.(day31, "mtg_sf_31", "Standup 31")

      # First attempt: Home brief commits with Feishu reflection, but ctx_fn fails transiently
      assert {:error, {:router_context_failed, :temp_down}} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sf-31", trigger: "schedule"},
                 %{},
                 "en",
                 now: day31,
                 use_llm: false,
                 ctx_fn: fn _, _, _, _ -> {:error, :temp_down} end
               )

      {:ok, msgs31} = Conversations.list_group_conversation_messages(group_id, home)

      brief31 =
        msgs31
        |> Enum.filter(&(get_in(&1, ["metadata", "proactive_morning_brief"]) == true))
        |> List.last()

      text31 = Enum.find(brief31["content"], &(&1["type"] == "text"))["text"]
      assert text31 =~ "Build Alerts"
      refute text31 =~ "oc_abcdef12"
      assert "src_feishu" in get_in(brief31, ["metadata", "proactive_used_source_ids"])

      # Now disable src_feishu before retry -> repair_committed_delivery must return :skipped and NOT call ctx_fn
      Repo.get!(Comma.Data.RecommendationProfile, profile.id)
      |> Ecto.Changeset.change(%{
        sources: [
          %{
            "connectionId" => "src_gcal",
            "toolkit" => "googlecalendar",
            "appId" => "googlecalendar",
            "enabled" => true
          }
        ]
      })
      |> Repo.update!()

      test_pid = self()

      assert {:ok, :skipped} =
               ProactiveMorningBrief.maybe_deliver(
                 workspace,
                 profile,
                 %{id: "run-sf-31", trigger: "schedule"},
                 %{},
                 "en",
                 now: day31,
                 use_llm: false,
                 ctx_fn: fn _, _, _, _ ->
                   send(test_pid, :unexpected_ctx_call)
                   {:ok, %{}}
                 end
               )

      refute_received :unexpected_ctx_call
    end
  end

  defp append_home_alert_ids!(group_id, home, agent_id, count, prefix) do
    Enum.map(1..count, fn idx ->
      {:ok, msg} =
        ConversationServer.append_group_conversation_agent_message(
          group_id,
          home,
          agent_id,
          %{"content" => [%{"type" => "text", "text" => "#{prefix} ##{idx}"}]}
        )

      msg["message_id"]
    end)
  end

  defp seed_healthy_source_states!(profile_id, source_ids, now) do
    Enum.each(source_ids, fn sid ->
      toolkit =
        cond do
          String.contains?(sid, "github") -> "github"
          String.contains?(sid, "gmail") -> "gmail"
          true -> "slack"
        end

      Repo.insert!(
        %Comma.Data.MemberSourceState{
          profile_id: profile_id,
          source_id: sid,
          toolkit: toolkit,
          collected_at: now,
          attempted_at: now,
          current_keys: []
        },
        on_conflict: :nothing
      )
    end)
  end

  defp setup_owner_workspace(timezone) do
    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "morning-brief-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Morning Brief Test"})
    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], owner["id"])

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(%{timezone: timezone})
      |> Repo.update()

    {:ok, workspace, ctx, home} = HomeMail.context(owner, %{}, workspace["default_group_id"])
    {owner, workspace, profile, ctx, home}
  end
end
