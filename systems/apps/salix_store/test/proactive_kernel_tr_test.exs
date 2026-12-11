defmodule SalixStore.ProactiveKernelTrTest do
  use ExUnit.Case, async: true

  alias SalixStore.ProactiveKernel

  @root "https://acme.slack.com/archives/C0FEATURE1/p1796900000000100"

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
end
