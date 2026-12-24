defmodule CommaWeb.ProactiveDesktopFocusProjectionTest do
  @moduledoc """
  Tests for the read-only Desktop -> Cloud context projection
  (`ProactiveOwnerContext.desktop_focus/5`, `ProactiveOwnerContext.project_desktop_focus/6`,
  `ProactiveNotebook`, `ProactiveCheck.attention_input/9`, and
  `RecommendationRenderer.attention_messages/5`).
  """

  use SystemsClock.Case, async: false

  @moduletag :capture_log

  alias Comma.Data.{
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{Accounts, ProactiveDrafts, Repo}

  alias CommaWeb.{
    HomeMail,
    ProactiveCheck,
    ProactiveNotebook,
    ProactiveOwnerContext,
    ProactiveTr,
    RecommendationRenderer
  }

  alias SalixIM.{Conversations, MailInteraction}
  alias SalixStore.Ids

  @now ~U[2026-12-20 12:00:00.000000Z]
  @now_ms DateTime.to_unix(@now, :millisecond)

  @slack_url "https://acme.slack.com/archives/C0FOCUS01/p1797760000000100"
  @github_url "https://github.com/acme/payments/pull/42"
  @github_run_url "https://github.com/acme/payments/actions/runs/9001"
  @linear_url "https://linear.app/acme/issue/PAY-19"
  @gmail_url "https://mail.google.com/mail/u/0/#inbox/abc123"

  defp base_profile(owner_id, sources \\ nil) do
    %{
      id: "prof_focus_test",
      user_id: owner_id,
      timezone: "UTC",
      sources:
        sources ||
          [
            %{
              "id" => "ca_slack",
              "connectionId" => "ca_slack",
              "toolkit" => "slack",
              "subject" => "sl:T1:U1",
              "enabled" => true
            },
            %{
              "id" => "ca_github",
              "connectionId" => "ca_github",
              "toolkit" => "github",
              "subject" => "gh:101",
              "enabled" => true
            },
            %{
              "id" => "ca_linear",
              "connectionId" => "ca_linear",
              "toolkit" => "linear",
              "subject" => "lin:org1:u1",
              "enabled" => true
            },
            %{
              "id" => "ca_gmail",
              "connectionId" => "ca_gmail",
              "toolkit" => "gmail",
              "subject" => "lin@example.com",
              "enabled" => true
            },
            %{
              "id" => "ca_feishu",
              "connectionId" => "ca_feishu",
              "toolkit" => "feishu",
              "subject" => "fs:t1:u1",
              "enabled" => true
            },
            %{
              "id" => "ca_lark",
              "connectionId" => "ca_lark",
              "toolkit" => "lark",
              "subject" => "lk:t1:u1",
              "enabled" => true
            }
          ]
    }
  end

  defp ref_github, do: %{"id" => "ca_github", "toolkit" => "github", "subject" => "gh:101"}
  defp ref_slack, do: %{"id" => "ca_slack", "toolkit" => "slack", "subject" => "sl:T1:U1"}
  defp ref_linear, do: %{"id" => "ca_linear", "toolkit" => "linear", "subject" => "lin:org1:u1"}
  defp ref_gmail, do: %{"id" => "ca_gmail", "toolkit" => "gmail", "subject" => "lin@example.com"}
  defp ref_feishu, do: %{"id" => "ca_feishu", "toolkit" => "feishu", "subject" => "fs:t1:u1"}
  defp ref_lark, do: %{"id" => "ca_lark", "toolkit" => "lark", "subject" => "lk:t1:u1"}

  defp accept_and_link!(conv, owner, root, ts, task_id) do
    conv
    |> tr!(owner, "tr_accept", root, ts, %{"lane" => "T", "target" => %{"kind" => "sandbox"}})
    |> then(fn c ->
      rec = MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["acceptance_receipt"]

      tr!(c, owner, "tr_link_task", root, ts, %{
        "task_id" => task_id,
        "delegate_request_id" => rec["delegate_request_id"]
      })
    end)
  end

  defp tr!(conv, owner, action, root, now_ms, extra \\ %{}) do
    existing = MailInteraction.tr_entries(conv)[MailInteraction.tr_key(root)] || %{}

    command =
      Map.merge(
        %{
          "action" => action,
          "key" => MailInteraction.tr_key(root),
          "root_key" => root,
          "anchor" => "github:acme/payments/pull/#{root}",
          "title" => "PR #{root}",
          "source_url" => "https://github.com/acme/payments/pull/#{root}",
          "request_id" => "req-#{action}-#{root}-#{now_ms}",
          "evidence_rev" => "ev1:#{root}",
          "intent_epoch" => existing["message_id"]
        },
        extra
      )

    %{} = MailInteraction.tr_apply(conv, owner, command, now_ms, "df")
  end

  defp draft_row(overrides) do
    Map.merge(
      %{
        id: "pdr_default",
        draft_rev: 1,
        root_key: "rk_default",
        mail_key: MailInteraction.tr_key("rk_default"),
        title: "Payment retry PRD",
        artifact_kind: "prd",
        artifact_mime: nil,
        expires_at: DateTime.add(@now, 3_600, :second),
        intent_epoch: "epoch_1",
        contributing_sources: [
          %{"source_id" => "ca_github", "toolkit" => "github", "account_subject" => "gh:101"}
        ]
      },
      overrides
    )
  end

  defp db_fixture! do
    owner_sandbox = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner_sandbox) end)

    SalixAgent.TestSupport.configure_control_fixtures!()

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "role" => "router"
      })

    SalixAgent.TestSupport.create_control_group!(group, %{"router_agent_id" => router["agent_id"]})

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "lin-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com",
        "name" => "Lin"
      })

    {:ok, session} = Accounts.create_session(user["id"])

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_df_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "test",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_df_#{tenant}",
        name: "Personal",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner"
    })

    base_conn = %{
      "tenant" => tenant,
      "status" => "active",
      "scopes" => ["read"],
      "comma_member" => %{"user_id" => user["id"], "workspace_id" => workspace.id}
    }

    :ok =
      SalixStore.OAuth.put(
        "df-sl-conn-#{tenant}",
        Map.merge(base_conn, %{
          "connection_id" => "df-sl-conn-#{tenant}",
          "provider" => "slack",
          "access_token" => "df-sl-tok",
          "metadata" => %{"metadata" => %{"authed_user_id" => "UDFT1", "team_id" => "TDF1"}}
        })
      )

    {:ok, sl_bind, _} =
      Salix.Control.OAuthBindings.put(tenant, group, "slack", "slack", "df-sl-conn-#{tenant}")

    :ok =
      SalixStore.OAuth.put(
        "df-gh-conn-#{tenant}",
        Map.merge(base_conn, %{
          "connection_id" => "df-gh-conn-#{tenant}",
          "provider" => "github",
          "access_token" => "df-gh-tok",
          "metadata" => %{"metadata" => %{"user_id" => 101, "login" => "lin"}}
        })
      )

    {:ok, gh_bind, _} =
      Salix.Control.OAuthBindings.put(tenant, group, "github", "github", "df-gh-conn-#{tenant}")

    sl_bid = sl_bind["binding_id"]
    gh_bid = gh_bind["binding_id"]

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: workspace.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "UTC"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(
        sources: [
          %{
            "id" => sl_bid,
            "connectionId" => sl_bid,
            "kind" => "managed_oauth",
            "appId" => "slack",
            "toolkit" => "slack",
            "enabled" => true
          },
          %{
            "id" => gh_bid,
            "connectionId" => gh_bid,
            "kind" => "managed_oauth",
            "appId" => "github",
            "toolkit" => "github",
            "enabled" => true
          }
        ]
      )
      |> Repo.update!()

    {:ok, ws_map, home_ctx, home} = HomeMail.context(user, session, group)

    sl_src = Enum.find(profile.sources, &(&1["connectionId"] == sl_bid))
    gh_src = Enum.find(profile.sources, &(&1["connectionId"] == gh_bid))
    {:ok, sl_id} = CommaWeb.RecommendationMemberIdentity.resolve(ws_map, user["id"], sl_src)
    {:ok, gh_id} = CommaWeb.RecommendationMemberIdentity.resolve(ws_map, user["id"], gh_src)
    sl_subj = Comma.ProactiveRootIdentity.subject("slack", sl_id)
    gh_subj = Comma.ProactiveRootIdentity.subject("github", gh_id)

    %{
      user: user,
      workspace: workspace,
      ws_map: ws_map,
      home_ctx: home_ctx,
      home: home,
      profile: profile,
      sl_bid: sl_bid,
      gh_bid: gh_bid,
      sl_subj: sl_subj,
      gh_subj: gh_subj,
      sl_ref: %{"id" => sl_bid, "toolkit" => "slack", "subject" => sl_subj},
      gh_ref: %{"id" => gh_bid, "toolkit" => "github", "subject" => gh_subj}
    }
  end

  describe "project_desktop_focus/6 positive projection, ordering, and bounds" do
    test "projects draft_ready, draft_steered, 72h accepted_task, and 24h dismissed with safe fields" do
      owner = "u_focus_1"
      profile = base_profile(owner)

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_ready", @now_ms - 5_000, %{
          "anchor" => "slack:acme/C0FOCUS01/1797760000.000100",
          "source_url" => @slack_url,
          "title" => "Fallback Slack subject",
          "source_refs" => [ref_slack()]
        })
        |> tr!(owner, "tr_draft", "rk_ready", @now_ms - 4_000, %{
          "draft_id" => "pdr_ready",
          "draft_rev" => 1,
          "source_refs" => [ref_slack()]
        })
        |> tr!(owner, "tr_observe", "rk_steered", @now_ms - 3_000, %{
          "anchor" => "github_run:acme/payments/actions/runs/9001",
          "source_url" => @github_run_url,
          "title" => "CI run fallback",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_steered", @now_ms - 2_500, %{
          "draft_id" => "pdr_steered",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_steered", @now_ms - 2_000, %{
          "draft_id" => "pdr_steered",
          "draft_rev" => 2,
          "steer" => true,
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_observe", "rk_accepted", @now_ms - 71 * 3_600_000, %{
          "anchor" => "linear:acme/PAY-19",
          "source_url" => @linear_url,
          "title" => "  Fix\tcheckout\nlatency  ",
          "source_refs" => [ref_linear()]
        })
        |> accept_and_link!(owner, "rk_accepted", @now_ms - 71 * 3_600_000, "task_linear_19")
        |> tr!(owner, "tr_observe", "rk_dismissed", @now_ms - 23 * 3_600_000, %{
          "anchor" => "gmail:abc123",
          "source_url" => @gmail_url,
          "title" => "Vendor newsletter",
          "source_refs" => [ref_gmail()]
        })
        |> tr!(owner, "tr_dismiss", "rk_dismissed", @now_ms - 23 * 3_600_000)

      steered_key = MailInteraction.tr_key("rk_steered")
      entries = MailInteraction.tr_entries(conv)
      ready_epoch = entries[MailInteraction.tr_key("rk_ready")]["message_id"]
      steered_epoch = entries[steered_key]["message_id"]

      drafts = [
        draft_row(%{
          id: "pdr_ready",
          root_key: "rk_ready",
          title: "Launch\u0007 checklist\nfor billing",
          artifact_kind: "prd",
          intent_epoch: ready_epoch,
          contributing_sources: [
            %{"source_id" => "ca_slack", "toolkit" => "slack", "account_subject" => "sl:T1:U1"}
          ],
          body_markdown: "SECRET_DRAFT_BODY_MUST_NOT_LEAK",
          artifact_bytes: <<1, 2, 3>>
        }),
        draft_row(%{
          id: "pdr_steered",
          draft_rev: 2,
          root_key: "rk_steered",
          title: "Interactive CI breakdown",
          artifact_kind: "demo",
          intent_epoch: steered_epoch,
          contributing_sources: [
            %{"source_id" => "ca_github", "toolkit" => "github", "account_subject" => "gh:101"}
          ]
        })
      ]

      projected =
        ProactiveOwnerContext.project_desktop_focus(entries, drafts, owner, profile, conv, @now)

      assert Enum.map(projected, & &1["status"]) == [
               "draft_steered",
               "draft_ready",
               "dismissed",
               "accepted_task"
             ]

      [steered, ready, dismissed, accepted] = projected

      assert steered == %{
               "status" => "draft_steered",
               "title" => "Interactive CI breakdown",
               "url" => @github_run_url,
               "toolkit" => "github",
               "kind" => "demo",
               "updatedAt" =>
                 DateTime.to_iso8601(DateTime.from_unix!(@now_ms - 2_000, :millisecond))
             }

      assert ready["title"] == "Launch checklist for billing"
      assert ready["toolkit"] == "slack"
      assert ready["kind"] == "prd"
      refute Map.has_key?(ready, "body_markdown")
      refute Map.has_key?(ready, "artifact_bytes")

      assert accepted["title"] == "Fix checkout latency"
      assert accepted["toolkit"] == "linear"
      refute Map.has_key?(accepted, "kind")

      assert dismissed["title"] == "Vendor newsletter"
      assert dismissed["toolkit"] == "gmail"
      refute Map.has_key?(dismissed, "kind")

      refute Jason.encode!(projected) =~ "SECRET_DRAFT_BODY_MUST_NOT_LEAK"
    end

    test "enforces 8-item cap, 1,200-byte JSON cap, title truncation, and deterministic tie-break ordering" do
      owner = "u_focus_caps"
      profile = base_profile(owner)

      long_title = String.duplicate("a", 200)
      long_valid_url = "https://github.com/acme/payments/pull/" <> String.duplicate("9", 260)

      # 12 accepted items with short titles -> capped at 8, deterministic tie-break on equal ts.
      short_conv =
        Enum.reduce(1..12, %{"metadata" => %{}}, fn i, acc ->
          root = "rk_#{String.pad_leading(Integer.to_string(i), 2, "0")}"
          # Tie timestamps for i in 1..4 so key tie-break is exercised.
          ts = if i <= 4, do: @now_ms - 1_000, else: @now_ms - i * 1_000

          acc
          |> tr!(owner, "tr_observe", root, ts, %{
            "anchor" => "github:acme/p/pull/#{i}",
            "source_url" => "https://g.co/#{i}",
            "title" => "Item #{i}",
            "source_refs" => [ref_github()]
          })
          |> accept_and_link!(owner, root, ts, "task_short_#{i}")
        end)

      short_projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(short_conv),
          [],
          owner,
          profile,
          short_conv,
          @now
        )

      assert length(short_projected) == 8
      assert byte_size(Jason.encode!(short_projected)) <= 1_200

      assert Enum.take(short_projected, 4) |> Enum.map(& &1["title"]) == [
               "Item 1",
               "Item 2",
               "Item 3",
               "Item 4"
             ]

      # Long titles + valid <=512B URLs trigger the 1,200-byte JSON cap and title truncation without URL truncation.
      heavy_conv =
        Enum.reduce(1..8, %{"metadata" => %{}}, fn i, acc ->
          root = "heavy_#{i}"
          ts = @now_ms - i * 1_000

          acc
          |> tr!(owner, "tr_observe", root, ts, %{
            "anchor" => "github:acme/payments/pull/#{i}",
            "source_url" => long_valid_url,
            "title" => long_title,
            "source_refs" => [ref_github()]
          })
          |> accept_and_link!(owner, root, ts, "task_heavy_#{i}")
        end)

      heavy_projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(heavy_conv),
          [],
          owner,
          profile,
          heavy_conv,
          @now
        )

      assert length(heavy_projected) > 0
      assert length(heavy_projected) < 8
      assert byte_size(Jason.encode!(heavy_projected)) <= 1_200

      for item <- heavy_projected do
        assert byte_size(item["title"]) <= 120
        assert item["url"] == long_valid_url
      end
    end

    test "12 newer passive draft_ready items do not crowd out 3 older explicit feedback items" do
      owner = "u_focus_reserve_explicit"
      profile = base_profile(owner)

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "exp_acc", @now_ms - 60_000, %{
          "anchor" => "github:acme/payments/pull/1001",
          "source_url" => "https://github.com/acme/payments/pull/1001",
          "title" => "Accepted billing retry",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "exp_acc", @now_ms - 60_000, "task_exp_acc")
        |> tr!(owner, "tr_observe", "exp_dis", @now_ms - 55_000, %{
          "anchor" => "github:acme/payments/pull/1002",
          "source_url" => "https://github.com/acme/payments/pull/1002",
          "title" => "Dismissed noisy digest",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_dismiss", "exp_dis", @now_ms - 55_000)
        |> tr!(owner, "tr_observe", "exp_str", @now_ms - 51_000, %{
          "anchor" => "github:acme/payments/pull/1003",
          "source_url" => "https://github.com/acme/payments/pull/1003",
          "title" => "Steered rollout plan",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "exp_str", @now_ms - 50_500, %{
          "draft_id" => "pdr_exp_str",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "exp_str", @now_ms - 50_000, %{
          "draft_id" => "pdr_exp_str",
          "draft_rev" => 2,
          "steer" => true,
          "source_refs" => [ref_github()]
        })

      {conv, passive_drafts} =
        Enum.reduce(1..12, {conv, []}, fn i, {c, rows} ->
          root = "pas_#{String.pad_leading(Integer.to_string(i), 2, "0")}"
          draft_id = "pdr_#{root}"
          ts = @now_ms - 30_000 + i * 1_000

          c =
            c
            |> tr!(owner, "tr_observe", root, ts - 100, %{
              "anchor" => "github:acme/payments/pull/#{2000 + i}",
              "source_url" => "https://g.co/p/#{i}",
              "title" => "Passive #{i}",
              "source_refs" => [ref_github()]
            })
            |> tr!(owner, "tr_draft", root, ts, %{
              "draft_id" => draft_id,
              "draft_rev" => 1,
              "source_refs" => [ref_github()]
            })

          epoch = MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["message_id"]

          row =
            draft_row(%{
              id: draft_id,
              root_key: root,
              title: "Passive #{i}",
              intent_epoch: epoch
            })

          {c, [row | rows]}
        end)

      entries = MailInteraction.tr_entries(conv)
      steered_epoch = entries[MailInteraction.tr_key("exp_str")]["message_id"]

      drafts = [
        draft_row(%{
          id: "pdr_exp_str",
          draft_rev: 2,
          root_key: "exp_str",
          title: "Steered rollout plan",
          intent_epoch: steered_epoch
        })
        | passive_drafts
      ]

      projected =
        ProactiveOwnerContext.project_desktop_focus(entries, drafts, owner, profile, conv, @now)

      assert length(projected) <= 8
      assert byte_size(Jason.encode!(projected)) <= 1_200

      explicit_statuses =
        projected
        |> Enum.map(& &1["status"])
        |> Enum.filter(&(&1 in ~w(accepted_task draft_steered dismissed)))

      assert explicit_statuses == ["draft_steered", "dismissed", "accepted_task"]
      assert Enum.any?(projected, &(&1["status"] == "draft_ready"))
      assert hd(projected)["title"] == "Passive 12"

      updated_at_list = Enum.map(projected, & &1["updatedAt"])
      assert updated_at_list == Enum.sort(updated_at_list, :desc)
    end

    test "6 heavy explicit items and 5 passive items share byte budget without starving either side" do
      owner = "u_focus_heavy_mix"
      profile = base_profile(owner)
      heavy_url = "https://github.com/acme/payments/pull/" <> String.duplicate("8", 220)

      conv =
        Enum.reduce(1..6, %{"metadata" => %{}}, fn i, c ->
          root = "hexp_#{i}"
          ts = @now_ms - 50_000 + i * 1_000

          c
          |> tr!(owner, "tr_observe", root, ts, %{
            "anchor" => "github:acme/payments/pull/#{3000 + i}",
            "source_url" => heavy_url,
            "title" => "Heavy explicit #{i} " <> String.duplicate("x", 40),
            "source_refs" => [ref_github()]
          })
          |> accept_and_link!(owner, root, ts, "task_hexp_#{i}")
        end)

      {conv, passive_drafts} =
        Enum.reduce(1..5, {conv, []}, fn i, {c, rows} ->
          root = "hpas_#{i}"
          draft_id = "pdr_#{root}"
          ts = @now_ms - 10_000 + i * 1_000

          c =
            c
            |> tr!(owner, "tr_observe", root, ts - 100, %{
              "anchor" => "github:acme/payments/pull/#{3100 + i}",
              "source_url" => "https://g.co/hp/#{i}",
              "title" => "Short passive #{i}",
              "source_refs" => [ref_github()]
            })
            |> tr!(owner, "tr_draft", root, ts, %{
              "draft_id" => draft_id,
              "draft_rev" => 1,
              "source_refs" => [ref_github()]
            })

          epoch = MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["message_id"]

          row =
            draft_row(%{
              id: draft_id,
              root_key: root,
              title: "Short passive #{i}",
              intent_epoch: epoch
            })

          {c, [row | rows]}
        end)

      projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(conv),
          passive_drafts,
          owner,
          profile,
          conv,
          @now
        )

      assert byte_size(Jason.encode!(projected)) <= 1_200
      assert length(projected) <= 8
      assert Enum.any?(projected, &(&1["status"] == "accepted_task"))
      assert Enum.any?(projected, &(&1["status"] == "draft_ready"))

      updated_at_list = Enum.map(projected, & &1["updatedAt"])
      assert updated_at_list == Enum.sort(updated_at_list, :desc)
    end

    test "5 short explicit items and 1 passive item backfill all 6 items in recency order" do
      owner = "u_focus_backfill"
      profile = base_profile(owner)

      conv =
        Enum.reduce(1..5, %{"metadata" => %{}}, fn i, c ->
          root = "bfexp_#{i}"
          ts = @now_ms - 20_000 + i * 1_000

          c
          |> tr!(owner, "tr_observe", root, ts, %{
            "anchor" => "github:acme/payments/pull/#{4000 + i}",
            "source_url" => "https://g.co/be/#{i}",
            "title" => "E#{i}",
            "source_refs" => [ref_github()]
          })
          |> accept_and_link!(owner, root, ts, "task_bfexp_#{i}")
        end)
        |> tr!(owner, "tr_observe", "bfpas_1", @now_ms - 5_100, %{
          "anchor" => "github:acme/payments/pull/4101",
          "source_url" => "https://g.co/bp/1",
          "title" => "P1",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "bfpas_1", @now_ms - 5_000, %{
          "draft_id" => "pdr_bfpas_1",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })

      entries = MailInteraction.tr_entries(conv)
      epoch = entries[MailInteraction.tr_key("bfpas_1")]["message_id"]

      drafts = [
        draft_row(%{
          id: "pdr_bfpas_1",
          root_key: "bfpas_1",
          title: "P1",
          intent_epoch: epoch
        })
      ]

      projected =
        ProactiveOwnerContext.project_desktop_focus(entries, drafts, owner, profile, conv, @now)

      assert length(projected) == 6
      assert byte_size(Jason.encode!(projected)) <= 1_200
      assert Enum.map(projected, & &1["title"]) == ["P1", "E5", "E4", "E3", "E2", "E1"]
    end

    test "single explicit item larger than 2/3 byte reserve (and unable to coexist with passive) is preserved over passive" do
      owner = "u_focus_long_single"
      profile = base_profile(owner)
      long_url = "https://github.com/acme/payments/pull/" <> String.duplicate("7", 470)
      long_title = String.duplicate("A", 120)

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "big_exp", @now_ms - 10_000, %{
          "anchor" => "github:acme/payments/pull/5001",
          "source_url" => long_url,
          "title" => long_title,
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "big_exp", @now_ms - 10_000, "task_big_exp")
        |> tr!(owner, "tr_observe", "small_pas", @now_ms - 5_100, %{
          "anchor" => "github:acme/payments/pull/5002",
          "source_url" => "https://g.co/sp/1",
          "title" => "SP1",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "small_pas", @now_ms - 5_000, %{
          "draft_id" => "pdr_small_pas",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })

      entries = MailInteraction.tr_entries(conv)
      epoch = entries[MailInteraction.tr_key("small_pas")]["message_id"]

      drafts = [
        draft_row(%{
          id: "pdr_small_pas",
          root_key: "small_pas",
          title: "SP1",
          intent_epoch: epoch
        })
      ]

      # At max_bytes = 800, explicit_byte_reserve = 533; the single explicit item (~734B)
      # exceeds 533B and cannot coexist with the passive item (~135B), so explicit wins alone.
      projected =
        ProactiveOwnerContext.project_desktop_focus(
          entries,
          drafts,
          owner,
          profile,
          conv,
          @now,
          max_bytes: 800
        )

      assert length(projected) == 1
      assert hd(projected)["status"] == "accepted_task"
      assert byte_size(Jason.encode!(projected)) > div(800 * 2, 3)
      assert byte_size(Jason.encode!(projected)) <= 800
    end

    test "oversized newest explicit item does not block smaller explicit feedback under tight byte budget" do
      owner = "u_focus_oversized_explicit"
      profile = base_profile(owner)
      oversized_url = "https://github.com/acme/payments/pull/" <> String.duplicate("9", 220)

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "e3", @now_ms - 40_000, %{
          "anchor" => "github:acme/payments/pull/7003",
          "source_url" => "https://g.co/3",
          "title" => "E3",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "e3", @now_ms - 40_000, "task_e3")
        |> tr!(owner, "tr_observe", "e2", @now_ms - 30_000, %{
          "anchor" => "github:acme/payments/pull/7002",
          "source_url" => oversized_url,
          "title" => "E2 oversized",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "e2", @now_ms - 30_000, "task_e2")
        |> tr!(owner, "tr_observe", "p2", @now_ms - 20_100, %{
          "anchor" => "github:acme/payments/pull/7012",
          "source_url" => "https://g.co/2",
          "title" => "P2",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "p2", @now_ms - 20_000, %{
          "draft_id" => "pdr_p2",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_observe", "p3", @now_ms - 10_100, %{
          "anchor" => "github:acme/payments/pull/7013",
          "source_url" => "https://g.co/p3",
          "title" => "P3",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "p3", @now_ms - 10_000, %{
          "draft_id" => "pdr_p3",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })

      entries = MailInteraction.tr_entries(conv)

      drafts = [
        draft_row(%{
          id: "pdr_p2",
          root_key: "p2",
          title: "P2",
          intent_epoch: entries[MailInteraction.tr_key("p2")]["message_id"]
        }),
        draft_row(%{
          id: "pdr_p3",
          root_key: "p3",
          title: "P3",
          intent_epoch: entries[MailInteraction.tr_key("p3")]["message_id"]
        })
      ]

      # max_items: 2, max_bytes: 300 -> E2 (>300B) is skipped, P3 and E3 coexist.
      two_slots =
        ProactiveOwnerContext.project_desktop_focus(
          entries,
          drafts,
          owner,
          profile,
          conv,
          @now,
          max_items: 2,
          max_bytes: 300
        )

      assert Enum.map(two_slots, & &1["title"]) == ["P3", "E3"]
      assert byte_size(Jason.encode!(two_slots)) <= 300

      # max_items: 1, max_bytes: 300 -> explicit feedback E3 wins the sole slot.
      one_slot =
        ProactiveOwnerContext.project_desktop_focus(
          entries,
          drafts,
          owner,
          profile,
          conv,
          @now,
          max_items: 1,
          max_bytes: 300
        )

      assert Enum.map(one_slot, & &1["title"]) == ["E3"]
      assert byte_size(Jason.encode!(one_slot)) <= 300
    end

    test "two medium explicit items do not starve a larger newest passive draft under default 1,200B budget" do
      owner = "u_focus_no_passive_starve"
      profile = base_profile(owner)
      medium_exp_url = "https://github.com/acme/payments/pull/" <> String.duplicate("6", 200)
      large_pas_url = "https://github.com/acme/payments/pull/" <> String.duplicate("5", 330)

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "e1", @now_ms - 30_000, %{
          "anchor" => "github:acme/payments/pull/8001",
          "source_url" => medium_exp_url,
          "title" => "E1 " <> String.duplicate("x", 20),
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "e1", @now_ms - 30_000, "task_e1")
        |> tr!(owner, "tr_observe", "e2", @now_ms - 20_000, %{
          "anchor" => "github:acme/payments/pull/8002",
          "source_url" => medium_exp_url,
          "title" => "E2 " <> String.duplicate("x", 20),
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "e2", @now_ms - 20_000, "task_e2")
        |> tr!(owner, "tr_observe", "p1", @now_ms - 10_100, %{
          "anchor" => "github:acme/payments/pull/8003",
          "source_url" => large_pas_url,
          "title" => "P1 " <> String.duplicate("y", 20),
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "p1", @now_ms - 10_000, %{
          "draft_id" => "pdr_p1",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })

      entries = MailInteraction.tr_entries(conv)

      drafts = [
        draft_row(%{
          id: "pdr_p1",
          root_key: "p1",
          title: "P1 " <> String.duplicate("y", 20),
          intent_epoch: entries[MailInteraction.tr_key("p1")]["message_id"]
        })
      ]

      projected =
        ProactiveOwnerContext.project_desktop_focus(entries, drafts, owner, profile, conv, @now)

      assert Enum.map(projected, & &1["status"]) == ["draft_ready", "accepted_task"]
      assert Enum.map(projected, &String.slice(&1["title"], 0, 2)) == ["P1", "E2"]
      assert byte_size(Jason.encode!(projected)) <= 1_200
    end

    test "passive-only, explicit-only, and explicit :statuses filter keep original behavior" do
      owner = "u_focus_pure_and_filtered"
      profile = base_profile(owner)

      {pas_conv, pas_drafts} =
        Enum.reduce(1..10, {%{"metadata" => %{}}, []}, fn i, {c, rows} ->
          root = "only_pas_#{i}"
          draft_id = "pdr_#{root}"
          ts = @now_ms - 20_000 + i * 1_000

          c =
            c
            |> tr!(owner, "tr_observe", root, ts - 100, %{
              "anchor" => "github:acme/payments/pull/#{6000 + i}",
              "source_url" => "https://g.co/op/#{i}",
              "title" => "OP#{i}",
              "source_refs" => [ref_github()]
            })
            |> tr!(owner, "tr_draft", root, ts, %{
              "draft_id" => draft_id,
              "draft_rev" => 1,
              "source_refs" => [ref_github()]
            })

          epoch = MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["message_id"]
          row = draft_row(%{id: draft_id, root_key: root, title: "OP#{i}", intent_epoch: epoch})
          {c, [row | rows]}
        end)

      pas_projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(pas_conv),
          pas_drafts,
          owner,
          profile,
          pas_conv,
          @now
        )

      assert length(pas_projected) == 8
      assert Enum.map(pas_projected, & &1["title"]) == Enum.map(10..3//-1, &"OP#{&1}")

      # Explicit :statuses filter only returns matching statuses and ignores cross-category reserve.
      mixed_conv =
        pas_conv
        |> tr!(owner, "tr_observe", "filt_exp", @now_ms - 30_000, %{
          "anchor" => "github:acme/payments/pull/6999",
          "source_url" => "https://g.co/fe/1",
          "title" => "FE1",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "filt_exp", @now_ms - 30_000, "task_filt_exp")

      filtered_passive =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(mixed_conv),
          pas_drafts,
          owner,
          profile,
          mixed_conv,
          @now,
          statuses: ["draft_ready"]
        )

      assert length(filtered_passive) == 8
      assert Enum.all?(filtered_passive, &(&1["status"] == "draft_ready"))

      filtered_explicit =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(mixed_conv),
          pas_drafts,
          owner,
          profile,
          mixed_conv,
          @now,
          statuses: ["accepted_task"]
        )

      assert Enum.map(filtered_explicit, & &1["title"]) == ["FE1"]
    end
  end

  describe "privacy, revocation, scope mute, and state isolation negative cases" do
    test "strictly excludes desktop_note, notion, drive, non-https URLs, revoked toolkits/sources, muted scopes, and non-whitelisted states" do
      owner = "u_focus_priv"

      profile =
        base_profile(owner, [
          %{
            "id" => "ca_slack",
            "connectionId" => "ca_slack",
            "toolkit" => "slack",
            "subject" => "sl:T1:U1",
            "enabled" => true
          },
          %{
            "id" => "ca_github",
            "connectionId" => "ca_github",
            "toolkit" => "github",
            "subject" => "gh:101",
            "enabled" => true
          },
          %{
            "id" => "ca_github_disabled",
            "connectionId" => "ca_github_disabled",
            "toolkit" => "github",
            "subject" => "gh:999",
            "enabled" => false
          },
          %{
            "id" => "ca_linear_revoked",
            "connectionId" => "ca_linear_revoked",
            "toolkit" => "linear",
            "subject" => "lin:org1:u1",
            "enabled" => false
          }
        ])

      # Muted Slack channel C0MUTED01.
      conv = %{
        "metadata" => %{
          "proactive" => %{
            owner => %{
              "scope_rules" => %{
                "slack_channel:C0MUTED01" => %{
                  "mode" => "muted",
                  "label" => "#muted",
                  "updated_at" => @now_ms - 10_000
                }
              }
            }
          }
        }
      }

      # Positive control: complete valid accepted_task baseline -> must be projected.
      conv =
        conv
        |> tr!(owner, "tr_observe", "rk_positive_control", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/1",
          "source_url" => @github_url,
          "title" => "Positive control PR",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_positive_control", @now_ms - 1_000, "task_pos_ctrl")
        # 1. desktop_note anchor (only anchor mutated from baseline) -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_local_note", @now_ms - 1_000, %{
          "anchor" => "desktop_note:local/1",
          "source_url" => @github_url,
          "title" => "Private journal",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_local_note", @now_ms - 1_000, "task_local_note")
        # 2. notion anchor -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_notion", @now_ms - 1_000, %{
          "anchor" => "notion:page-1",
          "source_url" => "https://www.notion.so/acme/page-1",
          "title" => "Notion page",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_notion", @now_ms - 1_000, "task_notion")
        # 3. drive anchor -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_drive", @now_ms - 1_000, %{
          "anchor" => "drive:file-1",
          "source_url" => "https://docs.google.com/document/d/1",
          "title" => "Drive doc",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_drive", @now_ms - 1_000, "task_drive")
        # 4. file:// and http:// URLs -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_file_url", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/10",
          "source_url" => "file:///Users/lin/secret.md",
          "title" => "File URL",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_file_url", @now_ms - 1_000, "task_file_url")
        |> tr!(owner, "tr_observe", "rk_http_url", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/11",
          "source_url" => "http://github.com/acme/payments/pull/11",
          "title" => "HTTP URL",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_http_url", @now_ms - 1_000, "task_http_url")
        # 5. Revoked toolkit (linear disabled) -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_revoked_tk", @now_ms - 1_000, %{
          "anchor" => "linear:acme/PAY-99",
          "source_url" => @linear_url,
          "title" => "Revoked Linear",
          "source_refs" => [
            %{"id" => "ca_linear_revoked", "toolkit" => "linear", "subject" => "lin:org1:u1"}
          ]
        })
        |> accept_and_link!(owner, "rk_revoked_tk", @now_ms - 1_000, "task_revoked_tk")
        # 6. Muted Slack scope -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_muted", @now_ms - 1_000, %{
          "anchor" => "slack:acme/C0MUTED01/1797760000.000100",
          "source_url" => "https://acme.slack.com/archives/C0MUTED01/p1797760000000100",
          "title" => "Muted Slack thread",
          "source_refs" => [ref_slack()]
        })
        |> accept_and_link!(owner, "rk_muted", @now_ms - 1_000, "task_muted")
        # 7. Passive tr_observe only -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_observe_only", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/12",
          "source_url" => @github_url,
          "title" => "Passive window switch",
          "source_refs" => [ref_github()]
        })
        # 8. Saved entry -> saved is NOT dismissed, must be excluded.
        |> tr!(owner, "tr_observe", "rk_saved", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/13",
          "source_url" => @github_url,
          "title" => "Saved draft",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_saved", @now_ms - 1_000, %{
          "draft_id" => "pdr_saved",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_save_ack", "rk_saved", @now_ms - 1_000, %{
          "draft_id" => "pdr_saved",
          "draft_rev" => 1
        })
        # 9. Accepted > 72h -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_old_accepted", @now_ms - 73 * 3_600_000, %{
          "anchor" => "github:acme/payments/pull/14",
          "source_url" => @github_url,
          "title" => "Old accepted",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_old_accepted", @now_ms - 73 * 3_600_000, "task_old_acc")
        # 10. Dismissed > 24h -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_old_dismissed", @now_ms - 25 * 3_600_000, %{
          "anchor" => "github:acme/payments/pull/15",
          "source_url" => @github_url,
          "title" => "Old dismissed",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_dismiss", "rk_old_dismissed", @now_ms - 25 * 3_600_000)
        # 11. Draft with desktop_note contributing source -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_draft_note_src", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/16",
          "source_url" => @github_url,
          "title" => "Draft tainted by desktop_note",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_draft_note_src", @now_ms - 1_000, %{
          "draft_id" => "pdr_note_src",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        # 12. Draft with disabled contributing source -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_draft_disabled_src", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/17",
          "source_url" => @github_url,
          "title" => "Draft with revoked source_id",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_draft_disabled_src", @now_ms - 1_000, %{
          "draft_id" => "pdr_disabled_src",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        # 13. Draft with mismatched intent_epoch (stale cross-epoch) -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_draft_stale_epoch", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/18",
          "source_url" => @github_url,
          "title" => "Draft with old epoch",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_draft_stale_epoch", @now_ms - 1_000, %{
          "draft_id" => "pdr_stale_epoch",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        # 14. Draft missing from readable_drafts (expired / burned) -> must be excluded.
        |> tr!(owner, "tr_observe", "rk_draft_expired", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/19",
          "source_url" => @github_url,
          "title" => "Expired or burned draft",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_draft_expired", @now_ms - 1_000, %{
          "draft_id" => "pdr_expired",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })
        # 15. Another owner's entry -> must be excluded.
        |> tr!("u_other_person", "tr_observe", "rk_other_owner", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/20",
          "source_url" => @github_url,
          "title" => "Other owner item",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!("u_other_person", "rk_other_owner", @now_ms - 1_000, "task_other")

      entries = MailInteraction.tr_entries(conv)

      drafts = [
        draft_row(%{
          id: "pdr_note_src",
          root_key: "rk_draft_note_src",
          intent_epoch: entries[MailInteraction.tr_key("rk_draft_note_src")]["message_id"],
          contributing_sources: [
            %{"source_id" => "ca_github", "toolkit" => "github", "account_subject" => "gh:101"},
            %{
              "source_id" => "desktop_note",
              "toolkit" => "desktop_note",
              "account_subject" => "desktop_note"
            }
          ]
        }),
        draft_row(%{
          id: "pdr_disabled_src",
          root_key: "rk_draft_disabled_src",
          intent_epoch: entries[MailInteraction.tr_key("rk_draft_disabled_src")]["message_id"],
          contributing_sources: [
            %{
              "source_id" => "ca_github_disabled",
              "toolkit" => "github",
              "account_subject" => "gh:999"
            }
          ]
        }),
        draft_row(%{
          id: "pdr_stale_epoch",
          root_key: "rk_draft_stale_epoch",
          intent_epoch: "stale_epoch_mismatch",
          contributing_sources: [
            %{"source_id" => "ca_github", "toolkit" => "github", "account_subject" => "gh:101"}
          ]
        })
      ]

      # Only the single positive control item survives; all 15 single-condition mutations are excluded.
      projected =
        ProactiveOwnerContext.project_desktop_focus(
          entries,
          drafts,
          owner,
          profile,
          conv,
          @now
        )

      assert Enum.map(projected, & &1["title"]) == ["Positive control PR"]
    end

    test "multi-member workspace and nil profile fail closed to empty" do
      owner = "u_owner"
      profile = base_profile(owner)

      multi_ws = %{
        "id" => "wsp_multi",
        "kind" => "team",
        "owner_user_id" => owner,
        "members" => [%{"user_id" => owner}, %{"user_id" => "u_teammate"}]
      }

      solo_ws = %{
        "id" => "wsp_solo",
        "kind" => "standard",
        "owner_user_id" => owner,
        "members" => [%{"user_id" => owner}]
      }

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_solo", @now_ms - 1_000, %{
          "anchor" => "github:acme/payments/pull/42",
          "source_url" => @github_url,
          "title" => "Solo PR"
        })
        |> tr!(owner, "tr_accept", "rk_solo", @now_ms - 1_000, %{"lane" => "T"})

      assert ProactiveOwnerContext.desktop_focus(multi_ws, owner, conv, profile, @now) == []
      assert ProactiveOwnerContext.desktop_focus(solo_ws, owner, conv, nil, @now) == []
    end
  end

  describe "ProactiveOwnerContext.load/6 DB integration, graceful degradation, and zero echo" do
    test "loads desktop_focus once, forwards to notebook and pipeline_ctx, degrades on DB error, and never echoes into tr_owner_background" do
      %{
        user: user,
        workspace: workspace,
        ws_map: ws_map,
        home_ctx: home_ctx,
        home: home,
        profile: profile,
        gh_bid: gh_bid,
        gh_subj: gh_subj,
        gh_ref: gh_ref
      } =
        db_fixture!()

      owner = user["id"]

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_db_draft", @now_ms - 2_000, %{
          "anchor" => "github:acme/payments/pull/42",
          "source_url" => @github_url,
          "title" => "PR #42 fallback",
          "source_refs" => [gh_ref]
        })

      epoch =
        MailInteraction.tr_entries(conv)[MailInteraction.tr_key("rk_db_draft")]["message_id"]

      {:ok, row} =
        ProactiveDrafts.put(
          %{
            profile_id: profile.id,
            owner_user_id: owner,
            workspace_id: workspace.id,
            root_key: "rk_db_draft",
            mail_key: MailInteraction.tr_key("rk_db_draft"),
            intent_epoch: epoch,
            evidence_rev: "ev1:rk_db_draft",
            title: "Payments retry architecture",
            contributing_sources: [
              %{"source_id" => gh_bid, "toolkit" => "github", "account_subject" => gh_subj}
            ],
            body_markdown: "TOP_SECRET_BODY_TEXT"
          },
          @now,
          fn _handle -> :ok end
        )

      conv =
        tr!(conv, owner, "tr_draft", "rk_db_draft", @now_ms - 1_000, %{
          "draft_id" => row.id,
          "draft_rev" => row.draft_rev,
          "source_refs" => [gh_ref]
        })

      # list_readable/4 keeps its original select shape; list_readable_by_ids/4 includes intent_epoch & contributing_sources
      # and never body_markdown/artifact_bytes.
      [listed_legacy] = ProactiveDrafts.list_readable(owner, workspace.id, @now, 32)
      refute Map.has_key?(listed_legacy, :intent_epoch)
      refute Map.has_key?(listed_legacy, :contributing_sources)

      [listed] = ProactiveDrafts.list_readable_by_ids(owner, workspace.id, [row.id], @now)
      assert listed.intent_epoch == epoch

      assert listed.contributing_sources == [
               %{"source_id" => gh_bid, "toolkit" => "github", "account_subject" => gh_subj}
             ]

      refute Map.has_key?(listed, :body_markdown)
      refute Map.has_key?(listed, :artifact_bytes)

      loaded = ProactiveOwnerContext.load(ws_map, home_ctx, home, profile, conv, @now)

      assert loaded.status.desktop_focus == {:ok, 1}
      assert [focus] = loaded.desktop_focus
      assert focus["status"] == "draft_ready"
      assert focus["title"] == "Payments retry architecture"
      assert focus["kind"] == "prd"
      assert focus["url"] == @github_url
      refute Jason.encode!(loaded.desktop_focus) =~ "TOP_SECRET_BODY_TEXT"

      # Screening context notebook (ProactiveNotebook.context/4) omits desktop focus to avoid duplicate tokens
      # and verified_urls pollution, while user-facing render_for/3 retains it.
      assert is_binary(loaded.notebook)
      refute loaded.notebook =~ "Payments retry architecture"

      {:ok, user_notebook} =
        ProactiveNotebook.render_for(ws_map, owner, %{
          ctx: home_ctx,
          home: home,
          conversation: conv,
          profile: profile,
          desktop_focus: loaded.desktop_focus
        })

      assert user_notebook =~ "Payments retry architecture"

      assert ProactiveOwnerContext.to_pipeline_ctx(loaded, []).desktop_focus ==
               loaded.desktop_focus

      # T6: MailInteraction.entries/1 and ProactiveNotebook.matters/2 stay empty.
      assert MailInteraction.entries(conv) == %{}
      assert ProactiveNotebook.matters(conv, owner) == []

      # Zero echo loop: tr_owner_background/4 never contains desktop_focus.
      bg = ProactiveOwnerContext.tr_owner_background(ws_map, home_ctx, profile, @now)
      refute Map.has_key?(bg, "desktop_focus")
      refute Map.has_key?(bg, "desktopFocus")
      refute Jason.encode!(bg) =~ "Payments retry architecture"

      # Graceful degradation when ProactiveDrafts.list_readable_by_ids raises a DB error.
      degraded =
        ProactiveOwnerContext.load(ws_map, home_ctx, home, profile, conv, @now,
          list_readable_by_ids_fn: fn _, _, _, _ ->
            raise DBConnection.ConnectionError, "db down"
          end
        )

      assert degraded.desktop_focus == []
      assert degraded.status.desktop_focus == {:error, :desktop_focus_unavailable}
    end
  end

  describe "Notebook rendering and Prompt KV-cache prefix" do
    test "Notebook renders active desktop focus items (max 5) in zh-CN and en, omits dismissed, and stays byte-identical when empty" do
      base_facts = %{
        now: @now_ms,
        locale: "en",
        timezone: "UTC",
        automatic: true,
        matters: [],
        monitors: [],
        sources: [],
        judged: [],
        briefing: nil,
        portrait: [],
        open_threads: []
      }

      baseline_en = ProactiveNotebook.render(base_facts)
      assert ProactiveNotebook.render(Map.put(base_facts, :desktop_focus, [])) == baseline_en

      dismissed_only = [
        %{
          "status" => "dismissed",
          "title" => "Ignored alert",
          "url" => @github_url,
          "toolkit" => "github",
          "updatedAt" => "2026-12-20T11:00:00Z"
        }
      ]

      assert ProactiveNotebook.render(Map.put(base_facts, :desktop_focus, dismissed_only)) ==
               baseline_en

      items = [
        %{
          "status" => "draft_ready",
          "title" => "Item 1",
          "url" => @github_url,
          "toolkit" => "github",
          "kind" => "prd",
          "updatedAt" => "2026-12-20T11:59:00Z"
        },
        %{
          "status" => "draft_steered",
          "title" => "Item 2",
          "url" => @slack_url,
          "toolkit" => "slack",
          "kind" => "demo",
          "updatedAt" => "2026-12-20T11:58:00Z"
        },
        %{
          "status" => "accepted_task",
          "title" => "Item 3",
          "url" => @linear_url,
          "toolkit" => "linear",
          "updatedAt" => "2026-12-20T11:57:00Z"
        },
        %{
          "status" => "dismissed",
          "title" => "Hidden dismissed item",
          "url" => @gmail_url,
          "toolkit" => "gmail",
          "updatedAt" => "2026-12-20T11:56:00Z"
        },
        %{
          "status" => "accepted_task",
          "title" => "Item 4",
          "url" => @github_url,
          "toolkit" => "github",
          "updatedAt" => "2026-12-20T11:55:00Z"
        },
        %{
          "status" => "accepted_task",
          "title" => "Item 5",
          "url" => @github_url,
          "toolkit" => "github",
          "updatedAt" => "2026-12-20T11:54:00Z"
        },
        %{
          "status" => "accepted_task",
          "title" => "Item 6 overflow",
          "url" => @github_url,
          "toolkit" => "github",
          "updatedAt" => "2026-12-20T11:53:00Z"
        }
      ]

      rendered_en = ProactiveNotebook.render(Map.put(base_facts, :desktop_focus, items))
      assert rendered_en =~ "## Active on desktop"
      assert rendered_en =~ "[Item 1](#{@github_url}) — draft ready (PRD)"
      assert rendered_en =~ "[Item 2](#{@slack_url}) — draft updated (demo)"
      assert rendered_en =~ "[Item 3](#{@linear_url}) — started as desktop task"
      assert rendered_en =~ "Item 5"
      refute rendered_en =~ "Hidden dismissed item"
      refute rendered_en =~ "Item 6 overflow"

      rendered_zh =
        ProactiveNotebook.render(
          base_facts
          |> Map.put(:locale, "zh-CN")
          |> Map.put(:desktop_focus, items)
        )

      assert rendered_zh =~ "## 桌面近期在忙"
      assert rendered_zh =~ "[Item 1](#{@github_url}) — 草稿就绪（PRD）"
      assert rendered_zh =~ "[Item 2](#{@slack_url}) — 草稿已按要求调整（Demo）"
      assert rendered_zh =~ "[Item 3](#{@linear_url}) — 已转为桌面任务"
      refute rendered_zh =~ "Hidden dismissed item"
      refute rendered_zh =~ "Item 6 overflow"
    end

    test "attention omits empty desktopFocus and puts it before sorted extras and candidates when present" do
      item_a = %{
        "id" => "cand_a",
        "title" => "Candidate A",
        "toolkit" => "github",
        "url" => @github_url,
        "excerpt" => "Review requested"
      }

      item_b = %{
        "id" => "cand_b",
        "title" => "Candidate B",
        "toolkit" => "slack",
        "url" => @slack_url,
        "excerpt" => "Status update"
      }

      matters = [
        %{
          "id" => "m1",
          "subject" => "Existing Home matter",
          "state" => "active",
          "changedAt" => "2026-12-20T10:00:00Z"
        }
      ]

      notebook = "# Comma notebook"

      focus = [
        %{
          "status" => "draft_ready",
          "title" => "PR #42",
          "url" => @github_url,
          "toolkit" => "github",
          "kind" => "prd",
          "updatedAt" => "2026-12-20T11:50:00Z"
        }
      ]

      # Empty desktop_focus is omitted from attention_input.
      empty_input =
        ProactiveCheck.attention_input([item_a], [], [], @now, matters, notebook, nil, [], [])

      refute Map.has_key?(empty_input, "desktopFocus")

      input_a =
        ProactiveCheck.attention_input([item_a], [], [], @now, matters, notebook, nil, [], focus)

      input_b =
        ProactiveCheck.attention_input([item_b], [], [], @now, matters, notebook, nil, [], focus)

      assert input_a["desktopFocus"] == focus
      extras = %{"zExtra" => 1, "aExtra" => 2}

      [
        _,
        %{role: "user", content: prefix_a},
        %{role: "user", runtime_trailing: true, content: suffix_a}
      ] =
        RecommendationRenderer.attention_messages(
          Map.merge(input_a, extras),
          "en",
          "UTC",
          @now
        )

      [
        _,
        %{role: "user", content: prefix_b},
        %{role: "user", runtime_trailing: true, content: suffix_b}
      ] =
        RecommendationRenderer.attention_messages(
          Map.merge(input_b, extras),
          "en",
          "UTC",
          @now
        )

      assert %{"notebook" => ^notebook, "matters" => ^matters, "conversation" => []} =
               Jason.decode!(prefix_a)

      assert prefix_a == prefix_b

      for {input, now} <- [{empty_input, @now}, {input_a, DateTime.add(@now, 60, :second)}] do
        [_, %{content: ^prefix_a}, %{runtime_trailing: true, content: tail}] =
          RecommendationRenderer.attention_messages(Map.merge(input, extras), "en", "UTC", now)

        refute tail == suffix_a
        assert Jason.decode!(tail)["desktopFocus"] == input["desktopFocus"]
        assert Jason.decode!(tail)["currentTime"] == DateTime.to_iso8601(now)
      end

      for tail <- [suffix_a, suffix_b] do
        keys = Jason.decode!(tail, objects: :ordered_objects) |> Enum.map(&elem(&1, 0))

        assert keys ==
                 ~w(desktopFocus aExtra zExtra contentSchema canInvestigate currentTime candidates)

        assert Jason.decode!(tail)["desktopFocus"] == focus
      end

      refute Map.has_key?(Jason.decode!(prefix_a), "candidates")
    end
  end

  describe "R2 P1 regressions" do
    test "P1-1: account swap, multi-source revocation, and legacy entries fail closed" do
      owner = "u_r2_p1_1"

      # Profile now has Gmail B enabled and Gmail A disabled.
      profile_b =
        base_profile(owner, [
          %{
            "id" => "ca_gmail_a",
            "connectionId" => "ca_gmail_a",
            "toolkit" => "gmail",
            "subject" => "a@example.com",
            "enabled" => false
          },
          %{
            "id" => "ca_gmail_b",
            "connectionId" => "ca_gmail_b",
            "toolkit" => "gmail",
            "subject" => "b@example.com",
            "enabled" => true
          },
          %{
            "id" => "ca_slack",
            "connectionId" => "ca_slack",
            "toolkit" => "slack",
            "subject" => "sl:T1:U1",
            "enabled" => true
          },
          %{
            "id" => "ca_github",
            "connectionId" => "ca_github",
            "toolkit" => "github",
            "subject" => "gh:101",
            "enabled" => false
          }
        ])

      gmail_a_ref = %{"id" => "ca_gmail_a", "toolkit" => "gmail", "subject" => "a@example.com"}

      conv =
        %{"metadata" => %{}}
        # Gmail A accepted task
        |> tr!(owner, "tr_observe", "rk_gmail_a_acc", @now_ms - 5_000, %{
          "anchor" => "gmail:msg-a1",
          "source_url" => @gmail_url,
          "title" => "Gmail A accepted",
          "source_refs" => [gmail_a_ref]
        })
        |> accept_and_link!(owner, "rk_gmail_a_acc", @now_ms - 4_000, "task_gmail_a")
        # Gmail A dismissed
        |> tr!(owner, "tr_observe", "rk_gmail_a_dis", @now_ms - 5_000, %{
          "anchor" => "gmail:msg-a2",
          "source_url" => @gmail_url,
          "title" => "Gmail A dismissed",
          "source_refs" => [gmail_a_ref]
        })
        |> tr!(owner, "tr_dismiss", "rk_gmail_a_dis", @now_ms - 4_000)
        # Multi-source (slack + github) R-lane accepted task where github is now disabled
        |> tr!(owner, "tr_observe", "rk_multi_acc", @now_ms - 5_000, %{
          "anchor" => "slack:acme/C0FOCUS01/1797760000.000100",
          "source_url" => @slack_url,
          "title" => "Multi-source accepted",
          "source_refs" => [ref_slack()]
        })
        |> tr!(owner, "tr_draft", "rk_multi_acc", @now_ms - 4_500, %{
          "draft_id" => "pdr_multi",
          "draft_rev" => 1,
          "source_refs" => [ref_slack(), ref_github()]
        })
        |> tr!(owner, "tr_accept", "rk_multi_acc", @now_ms - 4_000, %{
          "lane" => "R",
          "draft_id" => "pdr_multi",
          "draft_rev" => 1,
          "target" => %{"kind" => "sandbox"}
        })
        |> then(fn c ->
          rec =
            MailInteraction.tr_entries(c)[MailInteraction.tr_key("rk_multi_acc")][
              "acceptance_receipt"
            ]

          tr!(c, owner, "tr_link_task", "rk_multi_acc", @now_ms - 3_000, %{
            "task_id" => "task_multi",
            "delegate_request_id" => rec["delegate_request_id"]
          })
        end)
        # Legacy entry with NO source_refs
        |> tr!(owner, "tr_observe", "rk_legacy", @now_ms - 5_000, %{
          "anchor" => "slack:acme/C0FOCUS01/1797760000.000200",
          "source_url" => @slack_url,
          "title" => "Legacy without source_refs"
        })
        |> tr!(owner, "tr_accept", "rk_legacy", @now_ms - 4_000, %{
          "lane" => "T",
          "target" => %{"kind" => "sandbox"}
        })
        |> then(fn c ->
          rec =
            MailInteraction.tr_entries(c)[MailInteraction.tr_key("rk_legacy")][
              "acceptance_receipt"
            ]

          tr!(c, owner, "tr_link_task", "rk_legacy", @now_ms - 3_000, %{
            "task_id" => "task_legacy",
            "delegate_request_id" => rec["delegate_request_id"]
          })
        end)

      assert ProactiveOwnerContext.project_desktop_focus(
               MailInteraction.tr_entries(conv),
               [],
               owner,
               profile_b,
               conv,
               @now
             ) == []
    end

    test "P1-2: blocks local paths and non-https schemes in titles" do
      owner = "u_r2_p1_2"
      profile = base_profile(owner)

      unsafe_titles = [
        "Check /Users/alice/secret.txt",
        "Notes in ~/notes.md",
        "Open C:\\secret\\a.txt",
        "See file:///tmp/a",
        "Internal http://internal.local/admin"
      ]

      safe_titles = [
        "PR #123: fix auth 10:30",
        "API v2/v3 rollout",
        "Review https://github.com/org/repo/pull/9"
      ]

      conv =
        (unsafe_titles ++ safe_titles)
        |> Enum.with_index(1)
        |> Enum.reduce(%{"metadata" => %{}}, fn {title, i}, acc ->
          root = "rk_t_#{i}"
          ts = @now_ms - i * 1_000

          acc
          |> tr!(owner, "tr_observe", root, ts, %{
            "anchor" => "github:acme/payments/pull/#{i}",
            "source_url" => "https://github.com/acme/payments/pull/#{i}",
            "title" => title,
            "source_refs" => [ref_github()]
          })
          |> tr!(owner, "tr_accept", root, ts, %{
            "lane" => "T",
            "target" => %{"kind" => "sandbox"}
          })
          |> then(fn c ->
            rec =
              MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["acceptance_receipt"]

            tr!(c, owner, "tr_link_task", root, ts, %{
              "task_id" => "task_t_#{i}",
              "delegate_request_id" => rec["delegate_request_id"]
            })
          end)
        end)

      projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(conv),
          [],
          owner,
          profile,
          conv,
          @now
        )

      assert Enum.map(projected, & &1["title"]) == safe_titles
    end

    test "P1-3: enforces task_id, immutable windows, and rejects future timestamps" do
      owner = "u_r2_p1_3"
      profile = base_profile(owner)

      conv =
        %{"metadata" => %{}}
        # 1. Accepted 73h ago, but tr_link_task retried at now-1s (refreshes changed_at) -> excluded.
        |> tr!(owner, "tr_observe", "rk_73h", @now_ms - 73 * 3_600_000, %{
          "anchor" => "github:acme/payments/pull/73",
          "source_url" => @github_url,
          "title" => "Old 73h task",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_accept", "rk_73h", @now_ms - 73 * 3_600_000, %{
          "lane" => "T",
          "target" => %{"kind" => "sandbox"}
        })
        |> then(fn c ->
          rec =
            MailInteraction.tr_entries(c)[MailInteraction.tr_key("rk_73h")]["acceptance_receipt"]

          tr!(c, owner, "tr_link_task", "rk_73h", @now_ms - 1_000, %{
            "task_id" => "task_73h",
            "delegate_request_id" => rec["delegate_request_id"]
          })
        end)
        # 2. Only acceptance_receipt, task_id == nil -> excluded.
        |> tr!(owner, "tr_observe", "rk_no_task", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/74",
          "source_url" => @github_url,
          "title" => "Unlinked receipt",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_accept", "rk_no_task", @now_ms - 4_000, %{
          "lane" => "T",
          "target" => %{"kind" => "sandbox"}
        })
        # 3. Dismissed 25h ago, repeated tr_dismiss at now-1s -> dismissed_at stays 25h ago -> excluded.
        |> tr!(owner, "tr_observe", "rk_25h_dis", @now_ms - 25 * 3_600_000, %{
          "anchor" => "github:acme/payments/pull/75",
          "source_url" => @github_url,
          "title" => "Old 25h dismissed",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_dismiss", "rk_25h_dis", @now_ms - 25 * 3_600_000)
        |> tr!(owner, "tr_dismiss", "rk_25h_dis", @now_ms - 1_000)
        # 4. Future timestamp (> now_ms) -> excluded.
        |> tr!(owner, "tr_observe", "rk_future", @now_ms + 60_000, %{
          "anchor" => "github:acme/payments/pull/76",
          "source_url" => @github_url,
          "title" => "Future task",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_accept", "rk_future", @now_ms + 60_000, %{
          "lane" => "T",
          "target" => %{"kind" => "sandbox"}
        })
        |> then(fn c ->
          rec =
            MailInteraction.tr_entries(c)[MailInteraction.tr_key("rk_future")][
              "acceptance_receipt"
            ]

          tr!(c, owner, "tr_link_task", "rk_future", @now_ms + 60_000, %{
            "task_id" => "task_future",
            "delegate_request_id" => rec["delegate_request_id"]
          })
        end)

      assert ProactiveOwnerContext.project_desktop_focus(
               MailInteraction.tr_entries(conv),
               [],
               owner,
               profile,
               conv,
               @now
             ) == []
    end
  end

  describe "R2 P2 and hardening regressions" do
    test "unsafe draft row.title fails closed without falling back to subject" do
      owner = "u_r2_title_fallback"
      profile = base_profile(owner)

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_unsafe_draft_title", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/88",
          "source_url" => @github_url,
          "title" => "Safe PR subject",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_unsafe_draft_title", @now_ms - 4_000, %{
          "draft_id" => "pdr_unsafe_title",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })

      entries = MailInteraction.tr_entries(conv)
      epoch = entries[MailInteraction.tr_key("rk_unsafe_draft_title")]["message_id"]

      drafts = [
        draft_row(%{
          id: "pdr_unsafe_title",
          root_key: "rk_unsafe_draft_title",
          title: "Fix /Users/alice/secret.txt",
          intent_epoch: epoch,
          contributing_sources: [
            %{"source_id" => "ca_github", "toolkit" => "github", "account_subject" => "gh:101"}
          ]
        })
      ]

      assert ProactiveOwnerContext.project_desktop_focus(
               entries,
               drafts,
               owner,
               profile,
               conv,
               @now
             ) == []
    end

    test "P2-1: ProactiveNotebook.context/4 omits desktop focus so Screening.verified_urls never absorbs desktop-only URLs" do
      %{
        user: user,
        ws_map: ws_map,
        home_ctx: home_ctx,
        home: home,
        profile: profile,
        gh_ref: gh_ref
      } = db_fixture!()

      owner = user["id"]
      desktop_only_url = "https://github.com/acme/secret-desktop-only/pull/777"

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_nb_only", @now_ms - 5_000, %{
          "anchor" => "github:acme/secret-desktop-only/pull/777",
          "source_url" => desktop_only_url,
          "title" => "Desktop only PR",
          "source_refs" => [gh_ref]
        })
        |> tr!(owner, "tr_accept", "rk_nb_only", @now_ms - 4_000, %{
          "lane" => "T",
          "target" => %{"kind" => "sandbox"}
        })
        |> then(fn c ->
          rec =
            MailInteraction.tr_entries(c)[MailInteraction.tr_key("rk_nb_only")][
              "acceptance_receipt"
            ]

          tr!(c, owner, "tr_link_task", "rk_nb_only", @now_ms - 3_000, %{
            "task_id" => "task_nb_only",
            "delegate_request_id" => rec["delegate_request_id"]
          })
        end)

      focus = ProactiveOwnerContext.desktop_focus(ws_map, owner, conv, profile, @now)
      assert length(focus) == 1

      preloaded = %{
        ctx: home_ctx,
        home: home,
        conversation: conv,
        profile: profile,
        desktop_focus: focus
      }

      {:ok, user_nb} = ProactiveNotebook.render_for(ws_map, owner, preloaded)
      assert user_nb =~ "## Active on desktop"
      assert user_nb =~ desktop_only_url

      ctx_nb = ProactiveNotebook.context(ws_map, owner, nil, preloaded)
      assert is_binary(ctx_nb)
      refute ctx_nb =~ "## Active on desktop"
      refute ctx_nb =~ desktop_only_url

      matter = %{
        "id" => "m_cand",
        "title" => "Unrelated candidate",
        "url" => @slack_url,
        "excerpt" => "Please check"
      }

      sanitized =
        ProactiveCheck.Screening.sanitize_message_links(
          "See [desktop PR](#{desktop_only_url}) and [slack](#{@slack_url})",
          matter,
          [],
          notebook: ctx_nb
        )

      assert sanitized =~ @slack_url
      refute sanitized =~ desktop_only_url
    end

    test "P2-2: rejects >512B URLs, whitespace/newline URLs, and userinfo URLs without truncating" do
      owner = "u_r2_p2_2"
      profile = base_profile(owner)

      bad_urls = [
        "https://github.com/acme/payments/pull/" <> String.duplicate("9", 500),
        "https://github.com/acme/payments/pull/1 with space",
        "https://github.com/acme/payments/pull/2\ninjected",
        "https://user:pass@github.com/acme/payments/pull/3"
      ]

      conv =
        bad_urls
        |> Enum.with_index(1)
        |> Enum.reduce(%{"metadata" => %{}}, fn {url, i}, acc ->
          root = "rk_url_#{i}"
          ts = @now_ms - i * 1_000

          acc
          |> tr!(owner, "tr_observe", root, ts, %{
            "anchor" => "github:acme/payments/pull/#{i}",
            "source_url" => url,
            "title" => "URL test #{i}",
            "source_refs" => [ref_github()]
          })
          |> tr!(owner, "tr_accept", root, ts, %{
            "lane" => "T",
            "target" => %{"kind" => "sandbox"}
          })
          |> then(fn c ->
            rec =
              MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["acceptance_receipt"]

            tr!(c, owner, "tr_link_task", root, ts, %{
              "task_id" => "task_url_#{i}",
              "delegate_request_id" => rec["delegate_request_id"]
            })
          end)
        end)

      assert ProactiveOwnerContext.project_desktop_focus(
               MailInteraction.tr_entries(conv),
               [],
               owner,
               profile,
               conv,
               @now
             ) == []
    end

    test "P2-3: list_readable_by_ids_fn is called 0 times without candidate drafts and once per tick with drafts" do
      %{
        user: user,
        ws_map: ws_map,
        home_ctx: home_ctx,
        home: home,
        profile: profile,
        gh_bid: gh_bid,
        gh_subj: gh_subj,
        gh_ref: gh_ref
      } = db_fixture!()

      owner = user["id"]
      calls = :counters.new(1, [])

      counting_fn = fn _owner, _ws_id, ids, _at ->
        :counters.add(calls, 1, 1)

        Enum.map(ids, fn id ->
          draft_row(%{
            id: id,
            root_key: "rk_counted_draft",
            intent_epoch: "epoch_match",
            contributing_sources: [
              %{"source_id" => gh_bid, "toolkit" => "github", "account_subject" => gh_subj}
            ]
          })
        end)
      end

      # Conversation with only accepted task (no candidate drafts) -> 0 DB calls.
      conv_no_draft =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_no_draft", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/50",
          "source_url" => @github_url,
          "title" => "Accepted without draft",
          "source_refs" => [gh_ref]
        })
        |> accept_and_link!(owner, "rk_no_draft", @now_ms - 4_000, "task_no_draft")

      loaded_no_draft =
        ProactiveOwnerContext.load(ws_map, home_ctx, home, profile, conv_no_draft, @now,
          list_readable_by_ids_fn: counting_fn
        )

      assert length(loaded_no_draft.desktop_focus) == 1
      assert :counters.get(calls, 1) == 0

      # Conversation with a candidate draft -> exactly 1 DB call per tick.
      conv_with_draft =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_counted_draft", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/51",
          "source_url" => @github_url,
          "title" => "With draft",
          "source_refs" => [gh_ref]
        })
        |> tr!(owner, "tr_draft", "rk_counted_draft", @now_ms - 4_000, %{
          "draft_id" => "pdr_counted",
          "draft_rev" => 1,
          "source_refs" => [gh_ref]
        })

      epoch =
        MailInteraction.tr_entries(conv_with_draft)[MailInteraction.tr_key("rk_counted_draft")][
          "message_id"
        ]

      counting_fn_2 = fn _owner, _ws_id, ids, _at ->
        :counters.add(calls, 1, 1)
        assert ids == ["pdr_counted"]

        [
          draft_row(%{
            id: "pdr_counted",
            root_key: "rk_counted_draft",
            intent_epoch: epoch,
            contributing_sources: [
              %{"source_id" => gh_bid, "toolkit" => "github", "account_subject" => gh_subj}
            ]
          })
        ]
      end

      loaded_with_draft =
        ProactiveOwnerContext.load(ws_map, home_ctx, home, profile, conv_with_draft, @now,
          list_readable_by_ids_fn: counting_fn_2
        )

      assert length(loaded_with_draft.desktop_focus) == 1
      assert :counters.get(calls, 1) == 1
    end

    test "P2-4a: tr_withdraw then fresh non-steer draft stays draft_ready; steer marks draft_steered only when rev >= steered_rev" do
      owner = "u_r2_p2_4a"
      profile = base_profile(owner)

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_steer_cycle", @now_ms - 10_000, %{
          "anchor" => "github:acme/payments/pull/60",
          "source_url" => @github_url,
          "title" => "Steer cycle",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_steer_cycle", @now_ms - 9_000, %{
          "draft_id" => "pdr_cycle_1",
          "draft_rev" => 1,
          "steer" => true,
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_withdraw", "rk_steer_cycle", @now_ms - 8_000, %{
          "draft_id" => "pdr_cycle_1"
        })
        |> tr!(owner, "tr_draft", "rk_steer_cycle", @now_ms - 7_000, %{
          "draft_id" => "pdr_cycle_2",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })

      entries = MailInteraction.tr_entries(conv)
      epoch = entries[MailInteraction.tr_key("rk_steer_cycle")]["message_id"]

      [fresh] =
        ProactiveOwnerContext.project_desktop_focus(
          entries,
          [
            draft_row(%{
              id: "pdr_cycle_2",
              draft_rev: 1,
              root_key: "rk_steer_cycle",
              intent_epoch: epoch,
              contributing_sources: [
                %{
                  "source_id" => "ca_github",
                  "toolkit" => "github",
                  "account_subject" => "gh:101"
                }
              ]
            })
          ],
          owner,
          profile,
          conv,
          @now
        )

      assert fresh["status"] == "draft_ready"

      # Now steer to rev 2: if PG row is still rev 1 (< steered_rev 2), stays draft_ready; at rev 2, draft_steered.
      conv_steered =
        tr!(conv, owner, "tr_draft", "rk_steer_cycle", @now_ms - 6_000, %{
          "draft_id" => "pdr_cycle_2",
          "draft_rev" => 2,
          "steer" => true,
          "source_refs" => [ref_github()]
        })

      entries_steered = MailInteraction.tr_entries(conv_steered)

      [lagging] =
        ProactiveOwnerContext.project_desktop_focus(
          entries_steered,
          [
            draft_row(%{
              id: "pdr_cycle_2",
              draft_rev: 1,
              root_key: "rk_steer_cycle",
              intent_epoch: epoch,
              contributing_sources: [
                %{
                  "source_id" => "ca_github",
                  "toolkit" => "github",
                  "account_subject" => "gh:101"
                }
              ]
            })
          ],
          owner,
          profile,
          conv_steered,
          @now
        )

      assert lagging["status"] == "draft_ready"

      [caught_up] =
        ProactiveOwnerContext.project_desktop_focus(
          entries_steered,
          [
            draft_row(%{
              id: "pdr_cycle_2",
              draft_rev: 2,
              root_key: "rk_steer_cycle",
              intent_epoch: epoch,
              contributing_sources: [
                %{
                  "source_id" => "ca_github",
                  "toolkit" => "github",
                  "account_subject" => "gh:101"
                }
              ]
            })
          ],
          owner,
          profile,
          conv_steered,
          @now
        )

      assert caught_up["status"] == "draft_steered"
    end

    test "P2-4b: ProactiveTr.trigger persists mail_sender scope and source_refs for Gmail and respects muted mail_sender" do
      %{
        user: user,
        workspace: workspace,
        home: home,
        profile: profile
      } = db_fixture!()

      owner = user["id"]
      {:ok, session} = Accounts.create_session(owner)

      profile =
        profile
        |> Ecto.Changeset.change(
          sources:
            profile.sources ++
              [
                %{
                  "id" => "ca_gmail_real",
                  "connectionId" => "ca_gmail_real",
                  "kind" => "composio",
                  "toolkit" => "gmail",
                  "enabled" => true
                }
              ]
        )
        |> Repo.update!()

      old_ports = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports)
      old_pe = SystemsRuntime.get_env(:comma_core, :proactivity_enabled)
      old_pu = SystemsRuntime.get_env(:comma_core, :proactivity_user_ids)
      SystemsRuntime.put_env(:comma_core, :proactivity_enabled, false)
      SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, [owner])

      on_exit(fn ->
        if is_nil(old_ports),
          do: SystemsRuntime.delete_env(:comma_web, :proactive_tr_ports),
          else: SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, old_ports)

        if is_nil(old_pe),
          do: SystemsRuntime.delete_env(:comma_core, :proactivity_enabled),
          else: SystemsRuntime.put_env(:comma_core, :proactivity_enabled, old_pe)

        if is_nil(old_pu),
          do: SystemsRuntime.delete_env(:comma_core, :proactivity_user_ids),
          else: SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, old_pu)
      end)

      gmail_source = Enum.find(profile.sources, &(&1["connectionId"] == "ca_gmail_real"))

      SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, %{
        clock: %{now: fn -> @now_ms end},
        worker_anchors: fn _owner_id -> [] end,
        enqueue: fn _job -> {:ok, :noop} end,
        sources: %{
          grants: fn _ws, _owner_id, _prof ->
            %{
              "gmail" => %{
                source: gmail_source,
                identity: %{"email" => "lin@example.com"},
                subject: "lin@example.com"
              }
            }
          end,
          read: fn _anchor, _grants, _opts ->
            {:ok,
             %{
               "title" => "Q4 budget signoff",
               "subject" => "lin@example.com",
               "complete" => true,
               "url" => @gmail_url,
               "source_url" => @gmail_url,
               "evidence_rev" => "ev_gmail_1",
               "owner_mentioned" => true,
               "provider_ids" => %{"thread_id" => "thr_q4"},
               "messages" => [
                 %{
                   "id" => "m1",
                   "author_id" => "mail:Boss@Example.com",
                   "author" => "Boss",
                   "text" => "Can you handle Q4 budget signoff?",
                   "mentions_owner" => true,
                   "ts_ms" => @now_ms - 5_000,
                   "at" => @now_ms - 5_000
                 }
               ],
               "edges" => []
             }}
          end
        },
        decide: fn _args, entrypoint, _dl ->
          case entrypoint do
            "proactive_tr_pregate" ->
              {:ok,
               %{
                 "answers" => %{
                   "gate" => %{
                     "choice" => "escalate",
                     "probabilities_bp" => %{"escalate" => 8_000}
                   }
                 }
               }}

            "proactive_tr_evaluate" ->
              {:ok,
               %{
                 "answers" => %{
                   "r" => %{"probability_bp" => 2_000},
                   "t" => %{"probability_bp" => 8_000},
                   "image" => %{"probability_bp" => 0},
                   "demo" => %{"probability_bp" => 0},
                   "reopen" => %{"probability_bp" => 0}
                 }
               }}
          end
        end
      })

      assert {:ok, %{ok: true, lane: "T"}} =
               ProactiveTr.trigger(user, session, %{
                 "workspace_id" => workspace.id,
                 "device_id" => "dev_1",
                 "auth_epoch" => 1,
                 "client_ts" => @now_ms,
                 "breakpoint_kind" => "idle_pause",
                 "anchor_type" => "gmail",
                 "anchor_key" => "gmail:ABC_1234"
               })

      {:ok, persisted} =
        Conversations.get_group_conversation_record(workspace.salix_group_id, home)

      [entry] = persisted |> MailInteraction.tr_entries() |> Map.values()

      assert get_in(entry, ["scope", "key"]) == "mail_sender:boss@example.com"

      assert get_in(entry, ["tr", "source_refs"]) == [
               %{"id" => "ca_gmail_real", "toolkit" => "gmail", "subject" => "lin@example.com"}
             ]

      # Dismiss it so it becomes projectable, then mute mail_sender:boss@example.com and verify blocked.
      root_key = entry["thread_id"]
      conv_dis = tr!(persisted, owner, "tr_dismiss", root_key, @now_ms - 1_000)

      enabled_subjects = %{"ca_gmail_real" => {"gmail", "lin@example.com"}}

      assert [projected] =
               ProactiveOwnerContext.project_desktop_focus(
                 MailInteraction.tr_entries(conv_dis),
                 [],
                 owner,
                 profile,
                 conv_dis,
                 @now,
                 enabled_source_subjects: enabled_subjects
               )

      assert projected["status"] == "dismissed"

      conv_muted =
        put_in(
          conv_dis,
          ["metadata", "proactive"],
          %{
            owner => %{
              "scope_rules" => %{
                "mail_sender:boss@example.com" => %{
                  "mode" => "muted",
                  "label" => "boss@example.com",
                  "updated_at" => @now_ms - 500
                }
              }
            }
          }
        )

      assert ProactiveOwnerContext.project_desktop_focus(
               MailInteraction.tr_entries(conv_muted),
               [],
               owner,
               profile,
               conv_muted,
               @now,
               enabled_source_subjects: enabled_subjects
             ) == []
    end
  end

  describe "R3 P1 regressions" do
    test "P1-1: in-place managed OAuth rebind under same binding_id drops old account A items" do
      %{
        user: user,
        workspace: workspace,
        ws_map: ws_map,
        home_ctx: home_ctx,
        home: home,
        profile: profile
      } = db_fixture!()

      owner = user["id"]
      tenant = workspace.salix_tenant_id
      group = workspace.salix_group_id

      # Bind GitHub account A and Slack account A under real OAuthBindings.
      base_conn = %{
        "tenant" => tenant,
        "status" => "active",
        "scopes" => ["read"],
        "comma_member" => %{"user_id" => owner, "workspace_id" => workspace.id}
      }

      :ok =
        SalixStore.OAuth.put(
          "gh-conn-a",
          Map.merge(base_conn, %{
            "connection_id" => "gh-conn-a",
            "provider" => "github",
            "access_token" => "gh-tok-a",
            "metadata" => %{"metadata" => %{"user_id" => 101, "login" => "alice"}}
          })
        )

      {:ok, gh_binding, _} =
        Salix.Control.OAuthBindings.put(tenant, group, "github", "github", "gh-conn-a")

      :ok =
        SalixStore.OAuth.put(
          "sl-conn-a",
          Map.merge(base_conn, %{
            "connection_id" => "sl-conn-a",
            "provider" => "slack",
            "access_token" => "sl-tok-a",
            "metadata" => %{
              "metadata" => %{"authed_user_id" => "UALICE", "team_id" => "T1"}
            }
          })
        )

      {:ok, sl_binding, _} =
        Salix.Control.OAuthBindings.put(tenant, group, "slack", "slack", "sl-conn-a")

      gh_bid = gh_binding["binding_id"]
      sl_bid = sl_binding["binding_id"]

      profile =
        profile
        |> Ecto.Changeset.change(
          sources: [
            %{
              "id" => gh_bid,
              "connectionId" => gh_bid,
              "kind" => "managed_oauth",
              "appId" => "github",
              "toolkit" => "github",
              "enabled" => true
            },
            %{
              "id" => sl_bid,
              "connectionId" => sl_bid,
              "kind" => "managed_oauth",
              "appId" => "slack",
              "toolkit" => "slack",
              "enabled" => true
            }
          ]
        )
        |> Repo.update!()

      gh_src = Enum.find(profile.sources, &(&1["connectionId"] == gh_bid))
      sl_src = Enum.find(profile.sources, &(&1["connectionId"] == sl_bid))

      {:ok, gh_id_a} = CommaWeb.RecommendationMemberIdentity.resolve(ws_map, owner, gh_src)
      {:ok, sl_id_a} = CommaWeb.RecommendationMemberIdentity.resolve(ws_map, owner, sl_src)
      gh_subj_a = Comma.ProactiveRootIdentity.subject("github", gh_id_a)
      sl_subj_a = Comma.ProactiveRootIdentity.subject("slack", sl_id_a)

      gh_ref_a = %{"id" => gh_bid, "toolkit" => "github", "subject" => gh_subj_a}
      sl_ref_a = %{"id" => sl_bid, "toolkit" => "slack", "subject" => sl_subj_a}

      conv =
        %{"metadata" => %{}}
        # 1. GitHub account A draft_ready
        |> tr!(owner, "tr_observe", "rk_rebind_draft", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/101",
          "source_url" => @github_url,
          "title" => "Account A draft",
          "source_refs" => [gh_ref_a]
        })
        # 2. GitHub account A accepted_task
        |> tr!(owner, "tr_observe", "rk_rebind_acc", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/102",
          "source_url" => @github_url,
          "title" => "Account A accepted",
          "source_refs" => [gh_ref_a]
        })
        |> tr!(owner, "tr_accept", "rk_rebind_acc", @now_ms - 4_000, %{
          "lane" => "T",
          "target" => %{"kind" => "sandbox"}
        })
        |> then(fn c ->
          rec =
            MailInteraction.tr_entries(c)[MailInteraction.tr_key("rk_rebind_acc")][
              "acceptance_receipt"
            ]

          tr!(c, owner, "tr_link_task", "rk_rebind_acc", @now_ms - 3_000, %{
            "task_id" => "task_rebind_acc",
            "delegate_request_id" => rec["delegate_request_id"]
          })
        end)
        # 3. GitHub account A dismissed
        |> tr!(owner, "tr_observe", "rk_rebind_dis", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/103",
          "source_url" => @github_url,
          "title" => "Account A dismissed",
          "source_refs" => [gh_ref_a]
        })
        |> tr!(owner, "tr_dismiss", "rk_rebind_dis", @now_ms - 4_000)
        # 4. Multi-source (Slack A + GitHub A edge) accepted_task
        |> tr!(owner, "tr_observe", "rk_rebind_multi", @now_ms - 5_000, %{
          "anchor" => "slack:acme/C0FOCUS01/1797760000.000100",
          "source_url" => @slack_url,
          "title" => "Slack + GitHub A multi",
          "source_refs" => [sl_ref_a, gh_ref_a]
        })
        |> accept_and_link!(owner, "rk_rebind_multi", @now_ms - 4_000, "task_rebind_multi")
        # 5. Unaffected Slack-only positive control -> must survive GitHub rebind.
        |> tr!(owner, "tr_observe", "rk_rebind_slack_only", @now_ms - 5_000, %{
          "anchor" => "slack:acme/C0FOCUS01/1797760000.000200",
          "source_url" => @slack_url,
          "title" => "Slack-only unaffected control",
          "source_refs" => [sl_ref_a]
        })
        |> accept_and_link!(owner, "rk_rebind_slack_only", @now_ms - 4_000, "task_rebind_sl_only")

      draft_epoch =
        MailInteraction.tr_entries(conv)[MailInteraction.tr_key("rk_rebind_draft")]["message_id"]

      {:ok, draft_row} =
        ProactiveDrafts.put(
          %{
            profile_id: profile.id,
            owner_user_id: owner,
            workspace_id: workspace.id,
            root_key: "rk_rebind_draft",
            mail_key: MailInteraction.tr_key("rk_rebind_draft"),
            intent_epoch: draft_epoch,
            evidence_rev: "ev1:rk_rebind_draft",
            title: "Account A draft PRD",
            contributing_sources: [
              %{
                "source_id" => gh_bid,
                "toolkit" => "github",
                "account_subject" => gh_subj_a
              }
            ],
            body_markdown: "Draft body"
          },
          @now,
          fn _ -> :ok end
        )

      conv =
        tr!(conv, owner, "tr_draft", "rk_rebind_draft", @now_ms - 4_000, %{
          "draft_id" => draft_row.id,
          "draft_rev" => draft_row.draft_rev,
          "source_refs" => [gh_ref_a]
        })

      # Before rebind: all 5 items (4 GitHub-involved + 1 Slack-only control) are visible.
      before_rebind = ProactiveOwnerContext.load(ws_map, home_ctx, home, profile, conv, @now)
      assert length(before_rebind.desktop_focus) == 5

      # In-place rebind GitHub binding_id to account B (same binding_id, different subject).
      :ok =
        SalixStore.OAuth.put(
          "gh-conn-b",
          Map.merge(base_conn, %{
            "connection_id" => "gh-conn-b",
            "provider" => "github",
            "access_token" => "gh-tok-b",
            "metadata" => %{"metadata" => %{"user_id" => 202, "login" => "bob"}}
          })
        )

      {:ok, gh_rebound, _} =
        Salix.Control.OAuthBindings.put(tenant, group, "github", "github", "gh-conn-b")

      assert gh_rebound["binding_id"] == gh_bid

      # After rebind: all 4 GitHub A items disappear, while unaffected Slack-only control survives.
      after_rebind = ProactiveOwnerContext.load(ws_map, home_ctx, home, profile, conv, @now)

      assert Enum.map(after_rebind.desktop_focus, & &1["title"]) == [
               "Slack-only unaffected control"
             ]
    end

    test "P1-2: blocks Unicode-bounded paths, arbitrary non-https schemes, and bare URIs while allowing normal titles" do
      owner = "u_r3_p1_2"
      profile = base_profile(owner)

      unsafe_titles = [
        "文件位置：/Users/lin/notes.md",
        "见~/notes.md",
        "路径：C:\\a\\b",
        "邮箱：mailto:lin@example.com",
        "custom+app://open",
        "看 https://github.com/org/repo/pull/1，/tmp/a.log"
      ]

      safe_titles = [
        "PR #123: fix auth 10:30",
        "API v2/v3 rollout",
        "错误：连接超时（10:30）",
        "Review https://github.com/org/repo/pull/9"
      ]

      conv =
        (unsafe_titles ++ safe_titles)
        |> Enum.with_index(1)
        |> Enum.reduce(%{"metadata" => %{}}, fn {title, i}, acc ->
          root = "rk_u_#{i}"
          ts = @now_ms - i * 1_000

          acc
          |> tr!(owner, "tr_observe", root, ts, %{
            "anchor" => "github:acme/payments/pull/#{i}",
            "source_url" => "https://github.com/acme/payments/pull/#{i}",
            "title" => title,
            "source_refs" => [
              %{"id" => "ca_github", "toolkit" => "github", "subject" => "gh:101"}
            ]
          })
          |> tr!(owner, "tr_accept", root, ts, %{
            "lane" => "T",
            "target" => %{"kind" => "sandbox"}
          })
          |> then(fn c ->
            rec =
              MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["acceptance_receipt"]

            tr!(c, owner, "tr_link_task", root, ts, %{
              "task_id" => "task_u_#{i}",
              "delegate_request_id" => rec["delegate_request_id"]
            })
          end)
        end)

      projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(conv),
          [],
          owner,
          profile,
          conv,
          @now
        )

      assert Enum.map(projected, & &1["title"]) == safe_titles
    end

    test "P2-1: muted feishu_chat:oc_grp1 blocks feishu:oc_grp1 while unmuted feishu:oc_dm1 stays projected" do
      owner = "u_r3_feishu"
      profile = base_profile(owner)

      conv = %{
        "metadata" => %{
          "proactive" => %{
            owner => %{
              "scope_rules" => %{
                "feishu_chat:oc_grp1" => %{
                  "mode" => "muted",
                  "label" => "Engineering",
                  "updated_at" => @now_ms - 5_000
                }
              }
            }
          }
        }
      }

      conv =
        conv
        |> tr!(owner, "tr_observe", "rk_fs_grp", @now_ms - 4_000, %{
          "anchor" => "feishu:oc_grp1",
          "source_url" => "https://applink.feishu.cn/client/chat/open?openChatId=oc_grp1",
          "title" => "Muted Feishu group",
          "source_refs" => [ref_feishu()]
        })
        |> accept_and_link!(owner, "rk_fs_grp", @now_ms - 3_000, "task_fs_grp")
        |> tr!(owner, "tr_observe", "rk_fs_dm", @now_ms - 2_000, %{
          "anchor" => "feishu:oc_dm1",
          "source_url" => "https://applink.feishu.cn/client/chat/open?openChatId=oc_dm1",
          "title" => "Unmuted Feishu DM",
          "source_refs" => [ref_feishu()]
        })
        |> accept_and_link!(owner, "rk_fs_dm", @now_ms - 1_000, "task_fs_dm")

      projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(conv),
          [],
          owner,
          profile,
          conv,
          @now
        )

      assert Enum.map(projected, & &1["title"]) == ["Unmuted Feishu DM"]
    end

    test "P2-2: source_refs_incomplete fails closed and tr_observe reopen resets incomplete flag, scope, subject, and source_url" do
      owner = "u_r3_reopen"
      profile = base_profile(owner)

      # 9 distinct source_refs (> 8 cap) triggers source_refs_incomplete: true.
      overflow_refs =
        for i <- 1..9 do
          %{"id" => "ca_github_#{i}", "toolkit" => "github", "subject" => "gh:#{i}"}
        end

      conv =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_inc", @now_ms - 10_000, %{
          "anchor" => "github:acme/payments/pull/300",
          "source_url" => "https://github.com/acme/payments/pull/300",
          "title" => "Old title before reopen",
          "scope" => %{"key" => "mail_sender:old@example.com", "label" => "old@example.com"},
          "source_refs" => [ref_github() | overflow_refs]
        })
        |> tr!(owner, "tr_dismiss", "rk_inc", @now_ms - 9_000)

      entry_before = MailInteraction.tr_entries(conv)[MailInteraction.tr_key("rk_inc")]
      assert get_in(entry_before, ["tr", "source_refs_incomplete"]) == true

      # Incomplete source_refs must fail closed.
      assert ProactiveOwnerContext.project_desktop_focus(
               MailInteraction.tr_entries(conv),
               [],
               owner,
               profile,
               conv,
               @now
             ) == []

      # Reopen with clean source_refs, refreshed title/source_url, and nil scope (drops old scope).
      conv_reopened =
        conv
        |> tr!(owner, "tr_observe", "rk_inc", @now_ms - 5_000, %{
          "reopen" => true,
          "anchor" => "github:acme/payments/pull/300",
          "source_url" => "https://github.com/acme/payments/pull/301",
          "title" => "Refreshed title after reopen",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_inc", @now_ms - 4_000, "task_reopened")

      entry_after = MailInteraction.tr_entries(conv_reopened)[MailInteraction.tr_key("rk_inc")]
      refute get_in(entry_after, ["tr", "source_refs_incomplete"])
      assert entry_after["scope"] == nil
      assert entry_after["subject"] == "Refreshed title after reopen"
      assert entry_after["source_url"] == "https://github.com/acme/payments/pull/301"

      assert [item] =
               ProactiveOwnerContext.project_desktop_focus(
                 MailInteraction.tr_entries(conv_reopened),
                 [],
                 owner,
                 profile,
                 conv_reopened,
                 @now
               )

      assert item["status"] == "accepted_task"
      assert item["title"] == "Refreshed title after reopen"
      assert item["url"] == "https://github.com/acme/payments/pull/301"
    end
  end

  describe "R4 hardening" do
    test "P1-1: draft without IM tr source_refs fails closed even with valid PG contributing_sources" do
      owner = "u_r4_draft_refs"
      profile = base_profile(owner)

      conv_with_refs =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_r4_draft", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/401",
          "source_url" => @github_url,
          "title" => "Draft subject",
          "source_refs" => [ref_github()]
        })
        |> tr!(owner, "tr_draft", "rk_r4_draft", @now_ms - 4_000, %{
          "draft_id" => "pdr_r4",
          "draft_rev" => 1,
          "source_refs" => [ref_github()]
        })

      key = MailInteraction.tr_key("rk_r4_draft")
      epoch = MailInteraction.tr_entries(conv_with_refs)[key]["message_id"]

      drafts = [
        draft_row(%{
          id: "pdr_r4",
          root_key: "rk_r4_draft",
          title: "Authorized draft PRD",
          intent_epoch: epoch,
          contributing_sources: [
            %{"source_id" => "ca_github", "toolkit" => "github", "account_subject" => "gh:101"}
          ]
        })
      ]

      # Positive control: with IM source_refs present, draft_ready is projected.
      assert [%{"status" => "draft_ready", "title" => "Authorized draft PRD"}] =
               ProactiveOwnerContext.project_desktop_focus(
                 MailInteraction.tr_entries(conv_with_refs),
                 drafts,
                 owner,
                 profile,
                 conv_with_refs,
                 @now
               )

      # Single-factor mutation: strip only IM tr["source_refs"] -> must fail closed to [].
      conv_without_refs =
        update_in(conv_with_refs, ["metadata", "proactive_tr", key, "tr"], fn tr ->
          Map.delete(tr, "source_refs")
        end)

      assert ProactiveOwnerContext.project_desktop_focus(
               MailInteraction.tr_entries(conv_without_refs),
               drafts,
               owner,
               profile,
               conv_without_refs,
               @now
             ) == []
    end

    test "P2-3: flipping source_refs_incomplete on otherwise fully authorized entry blocks projection" do
      owner = "u_r4_inc_flip"
      profile = base_profile(owner)

      conv_clean =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_r4_inc", @now_ms - 5_000, %{
          "anchor" => "github:acme/payments/pull/402",
          "source_url" => @github_url,
          "title" => "Clean authorized task",
          "source_refs" => [ref_github()]
        })
        |> accept_and_link!(owner, "rk_r4_inc", @now_ms - 4_000, "task_r4_inc")

      assert [%{"status" => "accepted_task", "title" => "Clean authorized task"}] =
               ProactiveOwnerContext.project_desktop_focus(
                 MailInteraction.tr_entries(conv_clean),
                 [],
                 owner,
                 profile,
                 conv_clean,
                 @now
               )

      key = MailInteraction.tr_key("rk_r4_inc")

      conv_incomplete =
        put_in(
          conv_clean,
          ["metadata", "proactive_tr", key, "tr", "source_refs_incomplete"],
          true
        )

      assert ProactiveOwnerContext.project_desktop_focus(
               MailInteraction.tr_entries(conv_incomplete),
               [],
               owner,
               profile,
               conv_incomplete,
               @now
             ) == []
    end

    test "P2-1 & P2-3: muted lark_chat:oc_grp1 blocks lark:oc_grp1 while unmuted lark:oc_dm1 stays projected" do
      owner = "u_r4_lark"
      profile = base_profile(owner)

      conv = %{
        "metadata" => %{
          "proactive" => %{
            owner => %{
              "scope_rules" => %{
                "lark_chat:oc_grp1" => %{
                  "mode" => "muted",
                  "label" => "Lark Ops",
                  "updated_at" => @now_ms - 5_000
                }
              }
            }
          }
        }
      }

      conv =
        conv
        |> tr!(owner, "tr_observe", "rk_lk_grp", @now_ms - 4_000, %{
          "anchor" => "lark:oc_grp1",
          "source_url" => "https://applink.larksuite.com/client/chat/open?openChatId=oc_grp1",
          "title" => "Muted Lark group",
          "source_refs" => [ref_lark()]
        })
        |> accept_and_link!(owner, "rk_lk_grp", @now_ms - 3_000, "task_lk_grp")
        |> tr!(owner, "tr_observe", "rk_lk_dm", @now_ms - 2_000, %{
          "anchor" => "lark:oc_dm1",
          "source_url" => "https://applink.larksuite.com/client/chat/open?openChatId=oc_dm1",
          "title" => "Unmuted Lark DM",
          "source_refs" => [ref_lark()]
        })
        |> accept_and_link!(owner, "rk_lk_dm", @now_ms - 1_000, "task_lk_dm")

      projected =
        ProactiveOwnerContext.project_desktop_focus(
          MailInteraction.tr_entries(conv),
          [],
          owner,
          profile,
          conv,
          @now
        )

      assert Enum.map(projected, & &1["title"]) == ["Unmuted Lark DM"]
    end

    test "P2-1: load_desktop_focus short-circuits with 0 subject resolutions and 0 draft DB calls when no remote TR entries exist" do
      %{
        user: user,
        ws_map: ws_map,
        home_ctx: home_ctx,
        home: home,
        profile: profile
      } = db_fixture!()

      owner = user["id"]
      subject_calls = :counters.new(1, [])
      draft_calls = :counters.new(1, [])

      # Empty TR entries and local desktop_note-only TR entries both short-circuit.
      conv_local_only =
        %{"metadata" => %{}}
        |> tr!(owner, "tr_observe", "rk_only_local", @now_ms - 2_000, %{
          "anchor" => "desktop_note:local/1",
          "source_url" => "https://example.com/local",
          "title" => "Local note"
        })

      for conv <- [%{"metadata" => %{}}, conv_local_only] do
        loaded =
          ProactiveOwnerContext.load(ws_map, home_ctx, home, profile, conv, @now,
            resolve_source_subject_fn: fn _, _, _ ->
              :counters.add(subject_calls, 1, 1)
              {:ok, "unused"}
            end,
            list_readable_by_ids_fn: fn _, _, _, _ ->
              :counters.add(draft_calls, 1, 1)
              []
            end
          )

        assert loaded.desktop_focus == []
        assert loaded.status.desktop_focus == {:ok, 0}
      end

      assert :counters.get(subject_calls, 1) == 0
      assert :counters.get(draft_calls, 1) == 0
    end
  end
end
