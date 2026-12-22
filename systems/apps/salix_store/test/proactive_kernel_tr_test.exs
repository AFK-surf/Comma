defmodule SalixStore.ProactiveKernelTrTest do
  use ExUnit.Case, async: true

  alias SalixStore.ProactiveKernel

  @root "https://acme.slack.com/archives/C0FEATURE1/p1796900000000100"

  test "message links and companion anchors share four slots in first-seen order" do
    urls = for n <- 1..3, do: "https://github.com/acme/team/issues/#{n}"

    extras =
      for n <- 3..5 do
        {:ok, anchor} = ProactiveKernel.anchor_from_key("github", "github:acme/team/issues/#{n}")
        anchor
      end

    edges = ProactiveKernel.evidence_edges("root", urls, extras)
    assert Enum.map(edges, & &1["key"]) == Enum.map(1..4, &"github:acme/team/issues/#{&1}")
  end

  test "mail anchors preserve case, decode one path segment and never match weak addresses" do
    for {type, id, url} <- [
          {"gmail", "Abc123_z", "https://mail.google.com/mail/u/10/#inbox/Abc123_z"},
          {"gmail", "XYZ-9876", "https://mail.google.com/mail/u/0/#label/Work%20Items/XYZ-9876"},
          {"outlook", "a+CD12==", "https://outlook.live.com/mail/id/a%2BCD12%3D%3D"},
          {"outlook", "a+CD12==", "https://outlook.live.com/mail/0/inbox/id/a+CD12=="},
          {"gmail", "XYZ-9876", "https://mail.google.com/mail/u/0/#sent/XYZ-9876"},
          {"outlook", "AAMk123=", "https://outlook.office.com/mail/inbox/id/AAMk123%3D"},
          {"outlook", "AAMk12_-", "https://outlook.live.com/mail/0/id/AAMk12_-"},
          {"outlook", "ABCDEFG=", "https://outlook.office365.com/mail/id/ABCDEFG="}
        ] do
      key = type <> ":" <> id

      assert {:ok, %{"key" => ^key, "type" => ^type, "mail_id" => ^id} = a} =
               ProactiveKernel.anchor(url)

      assert {:ok, ^a} = ProactiveKernel.anchor_from_key(type, key)

      assert [%{"kind" => "thread", "key" => ^key}] =
               ProactiveKernel.evidence_edges("other", [url])
    end

    for url <- [
          "https://mail.google.com.bad/mail/u/0/#inbox/Abc123_z",
          "https://mail.google.com/mail/u/a/#sent/Abc123_z",
          "https://mail.google.com/mail/u/0/#../Abc123_z",
          "https://mail.google.com/mail/u/0/#inbox/Abc123_z/extra",
          "https://outlook.live.com/mail/../id/abcdefgh",
          "https://outlook.office.com/mail/inbox/id/a%2Fb12345678",
          "https://outlook.office.com/mail/id/%252e%252e123456",
          "https://outlook.live.com/mail/id/abc=defghi",
          "https://outlook.live.com/mail/id/abcdefgh===",
          "https://outlook.live.com/mail/id/abc%20defghi",
          "https://outlook.live.com/mail/id/abc%5Cdefghi",
          "https://outlook.live.com/mail/id/abc%00defghi",
          "https://outlook.live.com/mail/id/abc.defghi",
          "https://outlook.office365.com/mail/id/abcdefghi/extra",
          "https://outlook.office.com:8888/mail/id/abcdefghi"
        ],
        do: assert({:error, :invalid_anchor} == ProactiveKernel.anchor(url), url)

    for folder <- ~w(inbox all sent starred snoozed drafts imp) do
      assert {:ok, _} =
               ProactiveKernel.anchor("https://mail.google.com/mail/u/0/##{folder}/abcdefgh")
    end

    for folder <-
          ~w(other label label/ label/a/b label/. label/ab..c label/%2e%2e label/a%2fb label/%252F label/%5C label/%C2%80 label/%FF) do
      assert {:error, :invalid_anchor} =
               ProactiveKernel.anchor("https://mail.google.com/mail/u/0/##{folder}/abcdefgh")
    end

    for {type, max} <- [{"gmail", 128}, {"outlook", 256}] do
      assert {:ok, _} =
               ProactiveKernel.anchor_from_key(type, type <> ":" <> String.duplicate("x", max))

      for bad <- [
            "email:user@example.com",
            "1234567",
            "abcdefgh\n",
            "abcdefgh/foo",
            String.duplicate("x", max + 1)
          ] do
        assert {:error, :invalid_anchor} =
                 ProactiveKernel.anchor_from_key(type, type <> ":" <> bad)
      end
    end

    assert {:error, :invalid_anchor} =
             ProactiveKernel.anchor_from_key("email", "email:user@example.com")
  end

  test "the strict anchor grammar keeps workspace host and Linear slug and refuses everything else" do
    assert {:ok, %{"key" => "slack:acme/C0FEATURE1/1796900000.000100"}} =
             ProactiveKernel.anchor(@root)

    assert {:ok, %{"key" => "slack:acme/C0FEATURE1/1796900000.000100"}} =
             ProactiveKernel.anchor(
               "https://acme.slack.com/archives/C0FEATURE1/p1796900060000200?thread_ts=1796900000.000100"
             )

    assert {:ok, %{"key" => "github:acme/billing/issues/42"}} =
             ProactiveKernel.anchor("https://github.com/Acme/Billing/issues/42")

    assert {:ok, %{"key" => "github_run:acme/billing/123"}} =
             ProactiveKernel.anchor("https://github.com/acme/billing/actions/runs/123")

    assert {:ok, %{"key" => "linear:acme/ENG-123"}} =
             ProactiveKernel.anchor("https://linear.app/acme/issue/eng-123/export-csv")

    assert {:ok, %{"key" => "linear:other-org/ENG-123"}} =
             ProactiveKernel.anchor("https://linear.app/other-org/issue/ENG-123")

    assert {:ok, %{"key" => "notion:0123456789abcdef0123456789abcdef"}} =
             ProactiveKernel.anchor(
               "https://www.notion.so/acme/Spec-0123456789ABCDEF0123456789abcdef"
             )

    assert {:ok, %{"key" => "drive:1AbCdEfGhIjKlMnOpQrStUv"}} =
             ProactiveKernel.anchor(
               "https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUv/edit"
             )

    for {url, reason} <- [
          {"https://acme.slack.com/archives/D0DIRECT1/p1796900000000100",
           :dm_or_private_group_out_of_scope},
          {"https://acme.slack.com/archives/G0PRIVATE/p1796900000000100",
           :dm_or_private_group_out_of_scope},
          {"http://github.com/acme/billing/issues/42", :invalid_anchor},
          {"https://user:pass@github.com/acme/billing/issues/42", :invalid_anchor},
          {"https://github.com.evil.example/acme/billing/issues/42", :invalid_anchor},
          {"https://a.b.slack.com/archives/C0FEATURE1/p1796900000000100", :invalid_anchor},
          {"https://github.com:8443/acme/billing/issues/42", :invalid_anchor},
          {"https://linear.app/issue/ENG-123", :invalid_anchor},
          {"https://github.com/acme/billing/issues/0", :invalid_anchor}
        ] do
      assert ProactiveKernel.anchor(url) == {:error, reason}, url
    end

    # A client key is checked against the same grammar.
    assert {:ok, %{"channel" => "C0FEATURE1"}} =
             ProactiveKernel.anchor_from_key("slack", "slack:acme/C0FEATURE1/1796900000.000100")

    assert {:error, :invalid_anchor} = ProactiveKernel.anchor_from_key("linear", "linear:ENG-123")

    assert {:error, :invalid_anchor} =
             ProactiveKernel.anchor_from_key("slack", "slack:C1/1.000001")
  end

  test "Feishu and Lark bind only live IM IDs to the corresponding region" do
    for {type, domain} <- [{"feishu", "feishu.cn"}, {"lark", "larksuite.com"}] do
      app = "https://applink.#{domain}"
      web = "https://acme.#{domain}/messenger"
      chat = app <> "/client/chat/open?openChatId=oc_launch"
      thread = web <> "/thread/omt_plan"

      for {url, id} <- [
            {chat, "oc_launch"},
            {web <> "/chat/oc_launch", "oc_launch"},
            {thread, "omt_plan"},
            {app <> "/client/message/open?id=om_one", "om_one"},
            {web <> "/message/om_one", "om_one"}
          ] do
        key = type <> ":" <> id

        assert {:ok, %{"type" => ^type, "key" => ^key, "im_id" => ^id} = a} =
                 ProactiveKernel.anchor(url)

        assert {:ok, ^a} = ProactiveKernel.anchor_from_key(type, key)
      end

      assert [%{"kind" => "thread", "url" => ^thread}] =
               ProactiveKernel.evidence_edges(type <> ":oc_launch", [chat, thread, thread])

      for url <- [
            app <> "/client/message/link/open?token=snapshot",
            app <> "/client/chat/open?openChatId=om_wrong",
            chat <> "&openChatId=oc_other",
            web <> "/thread/oc_wrong",
            web <> "/thread/omt_plan/extra",
            "https://acme.#{domain}.example/messenger/thread/omt_plan"
          ] do
        assert {:error, :invalid_anchor} = ProactiveKernel.anchor(url)
      end

      for key <- ["#{type}:oc_", "#{type}:om_one\n", "#{type}:omt_a/b", "other:oc_launch"] do
        assert {:error, :invalid_anchor} = ProactiveKernel.anchor_from_key(type, key)
      end
    end
  end

  test "the root key is immutable, short and scoped by owner, Workspace and account subject" do
    {:ok, anchor} = ProactiveKernel.anchor(@root)
    key = ProactiveKernel.root_key("usr_1", "wsp_1", "slack:T1:U1", anchor["key"])

    assert byte_size(key) == 36 and String.starts_with?(key, "rk1:")

    # 15 links pasted later are evidence edges, never part of the root key.
    links = for n <- 1..15, do: "https://github.com/acme/billing/issues/#{n}"
    edges = ProactiveKernel.evidence_edges(anchor["key"], links ++ [@root])
    assert length(edges) == 4
    assert Enum.all?(edges, &(&1["kind"] == "ticket"))
    assert ProactiveKernel.root_key("usr_1", "wsp_1", "slack:T1:U1", anchor["key"]) == key

    # Two Linear organizations never share a key; another account never shares a root.
    {:ok, a} = ProactiveKernel.anchor("https://linear.app/acme/issue/ENG-123")
    {:ok, b} = ProactiveKernel.anchor("https://linear.app/globex/issue/ENG-123")

    refute ProactiveKernel.root_key("u", "w", "s", a["key"]) ==
             ProactiveKernel.root_key("u", "w", "s", b["key"])

    refute ProactiveKernel.root_key("usr_1", "wsp_1", "slack:T1:U2", anchor["key"]) == key
  end

  test "documents never join a root and a ticket joins only on a mutual reference" do
    {:ok, root} = ProactiveKernel.anchor(@root)

    [doc, ticket] =
      ProactiveKernel.evidence_edges(root["key"], [
        "https://www.notion.so/acme/Spec-0123456789abcdef0123456789abcdef",
        "https://github.com/acme/billing/issues/42"
      ])

    assert doc["kind"] == "document" and ProactiveKernel.document_anchor?(doc["type"])
    refute ProactiveKernel.mutual_ticket_edge?(root["key"], doc, [root["key"]])
    refute ProactiveKernel.mutual_ticket_edge?(root["key"], ticket, [])
    assert ProactiveKernel.mutual_ticket_edge?(root["key"], ticket, [root["key"]])
  end

  test "evidence_rev covers human words, including the owner's, and ignores bots and reactions" do
    base = %{
      "root_key" => "rk1:x",
      "source_subjects" => ["slack:T1:U1"],
      "messages" => [
        %{"id" => "1.000100", "author_id" => "UPM", "text" => String.duplicate("a", 1_201)}
      ],
      "edges" => []
    }

    rev = ProactiveKernel.evidence_rev(base)

    with_bot =
      update_in(base["messages"], fn m ->
        m ++
          [
            %{"id" => "1.000200", "author_id" => "B1", "bot" => true, "text" => "unfurl"},
            %{
              "id" => "1.000300",
              "author_id" => "U2",
              "subtype" => "channel_join",
              "text" => "joined"
            }
          ]
      end)

    assert ProactiveKernel.evidence_rev(with_bot) == rev
    # A reaction is not a message: the provider read carries it elsewhere.
    assert ProactiveKernel.evidence_rev(Map.put(base, "reactions", [%{"name" => "+1"}])) == rev

    hold =
      update_in(
        base["messages"],
        &(&1 ++ [%{"id" => "1.000400", "author_id" => "UOWNER", "text" => "hold off"}])
      )

    refute ProactiveKernel.evidence_rev(hold) == rev

    edited =
      update_in(base["messages"], fn [m] -> [Map.put(m, "edited_ts", "2.000000")] end)

    refute ProactiveKernel.evidence_rev(edited) == rev
  end

  test "a T/R root meets the legacy station worker anchors, so an accepted Task absorbs R" do
    {:ok, gh} = ProactiveKernel.anchor("https://github.com/Acme/Billing/issues/42")
    {:ok, slack} = ProactiveKernel.anchor(@root)

    # What `ProactiveCheck.active_worker_anchors/1` produces for a running Task.
    workers =
      ProactiveKernel.strong_keys(%{
        "title" => "Export",
        "url" => "https://github.com/Acme/Billing/issues/42",
        "excerpt" =>
          "thread https://acme.slack.com/archives/C0FEATURE1/p1796900000000100?thread_ts=1796900000.000100"
      })
      |> Enum.map(&ProactiveKernel.legacy_key_normal/1)

    for anchor <- [gh, slack] do
      assert ProactiveKernel.absorb_by_worker?(
               false,
               false,
               false,
               [ProactiveKernel.worker_match_key(anchor)],
               workers
             )
    end

    # The legacy keys themselves stay unchanged for persisted matters.
    assert "linear:ENG-123" in ProactiveKernel.keys(%{
             "url" => "https://linear.app/acme/issue/ENG-123"
           })
  end

  test "arbitration prefers R, needs owner responsibility, and never reopens a dismissal" do
    base = %{
      tr: %{},
      intent_epoch: "e1",
      accepted?: false,
      r?: true,
      t?: true,
      owner_responsible?: true,
      complete?: true,
      at_anchor?: true
    }

    assert ProactiveKernel.tr_lane(base) == {:lane, "R"}
    # A root seen for the first time has no matter and no epoch yet.
    assert ProactiveKernel.tr_lane(%{base | intent_epoch: nil}) == {:lane, "R"}
    assert ProactiveKernel.tr_lane(%{base | owner_responsible?: false}) == {:lane, "T"}
    assert ProactiveKernel.tr_lane(%{base | complete?: false}) == {:lane, "T"}
    assert ProactiveKernel.tr_lane(%{base | tr: %{"r_failed" => "e1"}}) == {:lane, "T", :fallback}

    assert ProactiveKernel.tr_lane(%{base | tr: %{"r_failed" => "e1"}, at_anchor?: false}) ==
             {:skip, :abstain}

    # An ordinary T does not depend on the pause at the anchor.
    assert ProactiveKernel.tr_lane(%{base | r?: false, at_anchor?: false}) == {:lane, "T"}
    assert ProactiveKernel.tr_lane(%{base | accepted?: true}) == {:skip, :already_accepted}

    assert ProactiveKernel.tr_lane(%{base | tr: %{"dismissed" => "e1"}}) ==
             {:skip, :already_handled}

    assert ProactiveKernel.tr_lane(%{base | tr: %{"lane" => "T", "delivered" => "e1"}}) ==
             {:skip, :already_handled}

    assert ProactiveKernel.tr_lane(%{base | r?: false, t?: false}) == {:skip, :abstain}
  end

  test "canonical_identity_keys enforces P1-1/P1-2/P2-1 boundaries across all anchor types" do
    cases = [
      {"https://acme.slack.com/archives/C01234567/p1700000000000100",
       "slack:C01234567/1700000000.000100", "slack:C01234567/1700000000.000100"},
      {"https://github.com/Acme/Api/pull/42", "github:acme/api/42", "github:acme/api/42"},
      {"https://github.com/Acme/Api/actions/runs/987654", "github-run:acme/api/987654",
       "github-run:acme/api/987654"},
      {"https://linear.app/acme/issue/ENG-42", "linear:ENG-42", "linear:acme/ENG-42"},
      {"https://acme.feishu.cn/messenger/thread/omt_thread123456", "feishu:omt_thread123456",
       "feishu:omt_thread123456"},
      {"https://applink.larksuite.com/client/message/open?id=om_msg123456", "lark:om_msg123456",
       "lark:om_msg123456"},
      {"https://mail.google.com/mail/u/0/#inbox/18c4a1234567890a", "gmail:18c4a1234567890a",
       "gmail:thread:18c4a1234567890a"},
      {"https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a1234567890a",
       "gmail:18c4a1234567890a", "gmail:thread:18c4a1234567890a"},
      {"https://outlook.office.com/mail/inbox/id/AAMkAGI2TG93AAA%3D", "outlook:AAMkAGI2TG93AAA=",
       "outlook:message:AAMkAGI2TG93AAA="},
      {"https://outlook.cloud.microsoft/mail/id/AAMkAGI2TG93AAA%3D", "outlook:AAMkAGI2TG93AAA=",
       "outlook:message:AAMkAGI2TG93AAA="}
    ]

    for {url, expected_worker_key, expected_identity_key} <- cases do
      {:ok, anchor} = ProactiveKernel.anchor(url)
      assert ProactiveKernel.worker_match_key(anchor) == expected_worker_key

      assert expected_worker_key in Enum.map(
               ProactiveKernel.keys(%{"url" => url}),
               &ProactiveKernel.legacy_key_normal/1
             )

      assert expected_identity_key in ProactiveKernel.canonical_identity_keys(anchor)
      assert expected_identity_key in ProactiveKernel.canonical_identity_keys(url)
      assert ProactiveKernel.canonical_identity_match?(anchor, %{"url" => url})
    end

    # P2-1: Desktop Gmail thread anchor T matches cloud Gmail item carrying threadId T + messageId M + authuser#inbox/M
    {:ok, gmail_desktop} =
      ProactiveKernel.anchor("https://mail.google.com/mail/u/0/#inbox/18c4a1234567890a")

    gmail_cloud = %{
      "account_id" => "ca_gmail_1",
      "toolkit" => "gmail",
      "url" => "https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a9999999999b",
      "provider_ids" => %{
        "threadId" => "18c4a1234567890a",
        "messageId" => "18c4a9999999999b"
      }
    }

    assert ProactiveKernel.canonical_identity_match?(gmail_desktop, gmail_cloud)
    # Message ID M must NOT be aliased into gmail:thread:M.
    refute "gmail:thread:18c4a9999999999b" in ProactiveKernel.canonical_identity_keys(gmail_cloud)

    # P2-1: Desktop Outlook outlook.cloud.microsoft matches cloud Outlook item by outlook:message:<id>.
    {:ok, outlook_desktop} =
      ProactiveKernel.anchor("https://outlook.cloud.microsoft/mail/id/AAMkAGI2TG93AAA%3D")

    outlook_cloud = %{
      "account_id" => "ca_outlook_1",
      "toolkit" => "outlook",
      "provider_ids" => %{"messageId" => "AAMkAGI2TG93AAA=", "threadId" => "AAQkThread123"}
    }

    assert ProactiveKernel.canonical_identity_match?(outlook_desktop, outlook_cloud)

    # P1-1: Chat-level Feishu/Lark `oc_*` links NEVER emit cross-source suppression keys.
    feishu_chat_url = "https://applink.feishu.cn/client/chat/open?openChatId=oc_chat123456"
    {:ok, feishu_chat_anchor} = ProactiveKernel.anchor(feishu_chat_url)
    assert ProactiveKernel.worker_match_key(feishu_chat_anchor) == "feishu:oc_chat123456"
    assert MapSet.size(ProactiveKernel.canonical_identity_keys(feishu_chat_anchor)) == 0
    assert MapSet.size(ProactiveKernel.canonical_identity_keys(feishu_chat_url)) == 0

    refute ProactiveKernel.canonical_identity_match?(
             %{"url" => feishu_chat_url, "provider_ids" => %{"chat_id" => "oc_chat123456"}},
             %{"url" => feishu_chat_url, "provider_ids" => %{"open_chat_id" => "oc_chat123456"}}
           )

    # P1-2: Prose mentions in title/excerpt/summary and document anchors never trigger cross-source match.
    {:ok, pr_anchor} = ProactiveKernel.anchor("https://github.com/acme/billing/pull/88")

    slack_mentioning_pr = %{
      "url" => "https://acme.slack.com/archives/C01234567/p1700000000000200",
      "title" => "Please look at https://github.com/acme/billing/pull/88",
      "excerpt" => "Unrelated request mentioning https://github.com/acme/billing/pull/88"
    }

    refute ProactiveKernel.canonical_identity_match?(pr_anchor, slack_mentioning_pr)

    {:ok, notion_anchor} =
      ProactiveKernel.anchor("https://www.notion.so/acme/Spec-0123456789abcdef0123456789abcdef")

    {:ok, drive_anchor} =
      ProactiveKernel.anchor("https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUvWx/edit")

    assert MapSet.size(ProactiveKernel.canonical_identity_keys(notion_anchor)) == 0
    assert MapSet.size(ProactiveKernel.canonical_identity_keys(drive_anchor)) == 0

    # P1-2: Linear workspace slug is preserved so alpha/ENG-42 never collides with beta/ENG-42.
    {:ok, lin_alpha} = ProactiveKernel.anchor("https://linear.app/alpha/issue/ENG-42")
    {:ok, lin_beta} = ProactiveKernel.anchor("https://linear.app/beta/issue/ENG-42")
    refute ProactiveKernel.canonical_identity_match?(lin_alpha, lin_beta)
    assert ProactiveKernel.canonical_identity_match?(lin_alpha, "linear:alpha/ENG-42")

    # P2-1: Gmail/Outlook message IDs vs thread IDs stay distinct even with `ca_*` account_id.
    gmail_msg = %{
      "account_id" => "ca_conn_gmail_1",
      "toolkit" => "gmail",
      "provider_ids" => %{"message_id" => "18c4a1234567890a"}
    }

    gmail_thread = %{
      "account_id" => "ca_conn_gmail_1",
      "toolkit" => "gmail",
      "provider_ids" => %{"thread_id" => "18c4a1234567890a"}
    }

    refute ProactiveKernel.canonical_identity_match?(gmail_msg, gmail_thread)
    assert "gmail:message:18c4a1234567890a" in ProactiveKernel.canonical_identity_keys(gmail_msg)

    assert "gmail:thread:18c4a1234567890a" in ProactiveKernel.canonical_identity_keys(
             gmail_thread
           )

    # R4-2: Historical Home Gmail entry (no provider_ids, no anchor_type, snake_case thread_id/message_id)
    # matches desktop thread T and does NOT alias message M2 into gmail:thread:M2.
    historical_home_gmail = %{
      "account_id" => "ca_conn_gmail_1",
      "thread_id" => "18c4a1234567890a",
      "message_id" => "18c4a2222222222b",
      "source_url" =>
        "https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a2222222222b"
    }

    hist_keys = ProactiveKernel.canonical_identity_keys(historical_home_gmail)
    assert "gmail:thread:18c4a1234567890a" in hist_keys
    assert "gmail:message:18c4a2222222222b" in hist_keys
    refute "gmail:thread:18c4a2222222222b" in hist_keys
    assert ProactiveKernel.canonical_identity_match?(gmail_desktop, historical_home_gmail)

    # R4-2: Synthetic fallback IDs (`routine:`, `slack:`, `rk1:`, `meeting_prep:`, 64-char sha256 hex)
    # are rejected and never emitted as mail provider identity keys.
    sha64 = String.duplicate("a", 64)

    for fake_id <- [
          "routine:" <> sha64,
          "slack:C01234567/1700000000.000100",
          "meeting_prep:evt_123",
          sha64
        ] do
      synthetic_entry = %{
        "account_id" => "ca_conn_gmail_1",
        "toolkit" => "gmail",
        "thread_id" => fake_id,
        "message_id" => fake_id
      }

      assert MapSet.size(ProactiveKernel.canonical_identity_keys(synthetic_entry)) == 0
    end

    rk_entry = %{
      "account_id" => "ca_conn_gmail_1",
      "toolkit" => "gmail",
      "thread_id" => "rk1:" <> String.duplicate("b", 32),
      "message_id" => "rk1:" <> String.duplicate("b", 32)
    }

    rk_keys = ProactiveKernel.canonical_identity_keys(rk_entry)
    refute Enum.any?(rk_keys, &String.starts_with?(&1, "gmail:"))

    # R5-1: Blank toolkit falls through to anchor_type; TR entry reads provider_ids without aliasing M as thread.
    blank_toolkit_gmail = %{
      "toolkit" => "",
      "anchor_type" => "gmail",
      "url" => nil,
      "provider_ids" => %{"threadId" => "18c4a9999999999t", "messageId" => "18c4a1111111111a"}
    }

    bt_keys = ProactiveKernel.canonical_identity_keys(blank_toolkit_gmail)
    assert "gmail:thread:18c4a9999999999t" in bt_keys
    assert "gmail:message:18c4a1111111111a" in bt_keys
    refute "gmail:thread:18c4a1111111111a" in bt_keys

    tr_gmail_entry = %{
      "account_id" => "proactive_root",
      "thread_id" => "rk1:" <> String.duplicate("e", 32),
      "message_id" => "ep_12345",
      "source_url" =>
        "https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a1111111111a",
      "provider_ids" => %{"threadId" => "18c4a9999999999t", "messageId" => "18c4a1111111111a"},
      "tr" => %{"anchor" => "gmail:18c4a1111111111a"}
    }

    tr_keys = ProactiveKernel.canonical_identity_keys(tr_gmail_entry)
    assert "gmail:thread:18c4a9999999999t" in tr_keys
    assert "gmail:message:18c4a1111111111a" in tr_keys
    refute "gmail:thread:18c4a1111111111a" in tr_keys
    refute "gmail:message:ep_12345" in tr_keys

    # R6 P2-1: Blank source_url does not shadow a valid url in infer_provider_type.
    blank_src_url_gmail = %{
      "source_url" => "",
      "url" => "https://mail.google.com/mail/?authuser=owner@example.com#inbox/18c4a1111111111a",
      "provider_ids" => %{"threadId" => "18c4a9999999999t", "messageId" => "18c4a1111111111a"}
    }

    bsu_keys = ProactiveKernel.canonical_identity_keys(blank_src_url_gmail)
    assert "gmail:thread:18c4a9999999999t" in bsu_keys
    assert "gmail:message:18c4a1111111111a" in bsu_keys
    refute "gmail:thread:18c4a1111111111a" in bsu_keys
  end
end
