defmodule CommaWeb.ProactiveFileDecideEndpointsTest do
  use SystemsClock.Case, async: false

  @moduletag :capture_log

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixAgent.DecideFixture
  alias SalixStore.Ids

  @path "/v1/comma/proactive/file-decide"

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    SalixAgent.TestSupport.configure_control_fixtures!()
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group, %{"name" => "Proactive"})

    {ann, ann_session} = user!()
    {bob, bob_session} = user!()
    {cat, cat_session} = user!()
    workspace = workspace!(ann, tenant, group)
    member!(workspace, bob, "member")
    proactivity!(enabled: true, user_ids: [])

    %{
      workspace: workspace,
      ann: {ann, ann_session},
      bob: {bob, bob_session},
      cat: {cat, cat_session}
    }
  end

  defp body(ws, k, overrides \\ %{}) do
    candidates =
      for i <- 0..(k - 1) do
        %{
          "id" => "c#{i}",
          "name" => "report-#{i}",
          "ext" => "pdf",
          "age_sec" => 30 + i,
          "intent" => "download",
          "edge_match" => i == 0
        }
      end

    Map.merge(
      %{
        "workspace_id" => ws.id,
        "input_text" => "把报告发给你",
        "app_category" => "chat",
        "remaining_budget_ms" => 450,
        "candidates" => candidates
      },
      overrides
    )
  end

  @tag :personal_flags
  test "personal Proactivity only admits the caller and respects lane and artifact switches",
       ctx do
    alias Comma.Proactivity.Availability
    decision_provider!()
    workspace = router!(ctx.workspace)
    proactivity!(enabled: false, user_ids: [])
    {user, session} = ctx.bob

    set = fn enabled ->
      assert %{status: 200, body: %{"proactivity_enabled" => ^enabled}} =
               CommaWeb.TestSupport.RouterClient.request!(:put, "/v1/comma/me/desktop-flags",
                 headers: [{"authorization", "Bearer " <> session["token"]}],
                 json: %{"proactivity_enabled" => enabled}
               )
    end

    set.(true)
    assert proactivity_listed(ctx, ctx.bob)
    refute proactivity_listed(ctx, ctx.ann)
    assert %{status: 403} = req(ctx, ctx.ann, body(workspace, 1))
    assert %{status: 200, body: %{"pick" => "c0"}} = req(ctx, ctx.bob, body(workspace, 1))
    assert Availability.lane_tr_enabled_for?(user["id"])
    refute Availability.image_enabled_for?(user)
    refute Availability.demo_enabled_for?(user)

    SystemsRuntime.Test.put_env(:comma_core, :proactivity_lane_f_enabled, false)
    assert %{status: 403} = req(ctx, ctx.bob, body(workspace, 1))
    assert Availability.lane_tr_enabled_for?(user)
    SystemsRuntime.Test.put_env(:comma_core, :proactivity_lane_tr_enabled, false)
    refute Availability.lane_tr_enabled_for?(user)
    SystemsRuntime.Test.delete_env(:comma_core, :proactivity_lane_f_enabled)
    assert Availability.lane_f_enabled_for?(user)

    set.(false)
    refute proactivity_listed(ctx, ctx.bob)

    assert %{status: 403, body: %{"error" => "proactivity_unavailable"}} =
             req(ctx, ctx.bob, body(workspace, 1))
  end

  test "a non-owner member gets the ranking of server-built questions, recorded on the Router",
       ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)
    {:ok, router} = SalixAgent.Control.get_record(workspace.salix_router_agent_id)
    {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router)

    # k=1: c0 and none, the smallest legal choice.
    assert %{status: 200, body: one} = req(ctx, ctx.bob, body(workspace, 1))

    assert %{
             "ok" => true,
             "model" => "jev-fixture-resolved",
             "need_bp" => 9234,
             "pick" => "c0",
             "top1_bp" => 9000,
             "none_bp" => 1000,
             "margin_bp" => 8000
           } = one

    assert is_integer(one["elapsed_ms"])
    assert_received {:decision_request, _, _, request}
    assert Map.keys(request) |> Enum.sort() == ["model", "questions", "state"]
    assert request["state"]["input"] == "把报告发给你"
    assert request["questions"]["need"]["type"] == "noul"
    assert request["questions"]["pick"]["type"] == "choice"
    assert request["questions"]["pick"]["criteria"] |> Map.keys() |> Enum.sort() == ["c0", "none"]
    assert request["questions"]["pick"]["criteria"]["c0"] =~ "report-0"

    assert_received {:decision_meter_before, before}
    assert before.entrypoint == "proactive_file"
    assert before.actor_type == "user"
    assert before.settlement == "record"
    assert before.billing_context["billing_account_id"] == workspace.billing_owner_id
    assert before.billing_context["actor_user_id"] == elem(ctx.bob, 0)["id"]

    assert_received {:decision_archive, %{boundary: :llm_request} = archived}
    assert archived.agent_id == workspace.salix_router_agent_id
    assert archived.session_id == session_id
    assert archived.tenant_id == workspace.salix_tenant_id

    assert archived.payload["options"]["billing_context"]["salix_group_id"] ==
             workspace.salix_group_id

    assert Jason.decode!(archived.payload["request_body"]) == request

    # k=3: the fixture picks c0 (0.9) over c1, c2 and none (0.1 / 3 each).
    assert %{status: 200, body: three} = req(ctx, ctx.ann, body(workspace, 3))
    assert %{"pick" => "c0", "top1_bp" => 9000, "none_bp" => 333, "margin_bp" => 8667} = three
    assert_received {:decision_request, _, _, request}

    assert request["questions"]["pick"]["criteria"] |> Map.keys() |> Enum.sort() ==
             ["c0", "c1", "c2", "none"]
  end

  test "fields outside the schema are refused before any model call", ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)

    candidate = hd(body(workspace, 1)["candidates"])

    for bad <- [
          Map.put(body(workspace, 1), "questions", %{}),
          Map.put(body(workspace, 1), "excerpt", "quarterly numbers"),
          Map.put(body(workspace, 1), "peer_hint", "Lin"),
          Map.put(body(workspace, 1), "content", "file bytes"),
          body(workspace, 1, %{"candidates" => [Map.put(candidate, "excerpt", "text")]}),
          body(workspace, 1, %{"candidates" => [candidate, candidate]}),
          body(workspace, 1, %{"candidates" => [Map.put(candidate, "id", "c8")]}),
          body(workspace, 2, %{
            "candidates" => [candidate, Map.put(candidate, "id", "c2")]
          }),
          body(workspace, 1, %{"input_text" => ""}),
          body(workspace, 1, %{"input_text" => "x"}),
          body(workspace, 1, %{"app_category" => "terminal"}),
          body(workspace, 1, %{"remaining_budget_ms" => 5_001}),
          body(workspace, 1, %{"candidates" => []})
        ] do
      assert %{status: 400, body: %{"error" => "invalid"}} = req(ctx, ctx.bob, bad)
    end

    refute_received {:decision_request, _, _, _}
    refute_received {:decision_meter_before, _}

    for budget <- [4_500, 5_000] do
      assert %{status: 200, body: %{"ok" => true}} =
               req(ctx, ctx.bob, body(workspace, 1, %{"remaining_budget_ms" => budget}))

      assert_received {:decision_request, _, _, _}
    end
  end

  test "the member's own date and each file's dates reach the questions; an old body names no date",
       ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)
    [candidate | _] = body(workspace, 2)["candidates"]

    dated =
      candidate
      |> Map.delete("age_sec")
      |> Map.merge(%{
        "intent" => "recent_doc",
        "modified_date" => "2026-08-14",
        "opened_date" => "2026-12-10",
        "front_ago_sec" => 7_200
      })

    assert %{status: 200, body: %{"ok" => true}} =
             req(
               ctx,
               ctx.bob,
               body(workspace, 1, %{"local_date" => "2026-12-11", "candidates" => [dated]})
             )

    assert_received {:decision_request, _, _, request}
    assert request["state"]["today"] == "2026-12-11 (2026 Q4, Friday)"

    assert request["questions"]["pick"]["criteria"]["c0"] ==
             "report-0 (.pdf; recent doc; modified 2026-08-14; opened 2026-12-10; " <>
               "in front 2 h ago; linked to the current context)"

    # A client that sends no date gets no server date: UTC can be another day or quarter.
    assert %{status: 200, body: %{"ok" => true}} = req(ctx, ctx.bob, body(workspace, 1))
    assert_received {:decision_request, _, _, request}
    refute Map.has_key?(request["state"], "today")
    assert request["questions"]["pick"]["criteria"]["c0"] =~ "30 s old"

    for bad <- [
          body(workspace, 1, %{"local_date" => "2026-02-30"}),
          body(workspace, 1, %{"local_date" => "2026-2-03"}),
          body(workspace, 1, %{"local_date" => 20_261_211}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "modified_date", "2026-13-01")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "opened_date", "")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "front_ago_sec", -1)]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "age_sec", "30")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "path", "/Users/lin/a.pdf")]}),
          body(workspace, 1, %{"candidates" => [Map.delete(dated, "intent")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "context", "")]}),
          body(workspace, 1, %{
            "candidates" => [Map.put(dated, "context", String.duplicate("a", 161))]
          }),
          body(workspace, 1, %{
            "candidates" => [Map.put(dated, "context", String.duplicate("报", 54))]
          }),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "context", "line1\nline2")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "context", "bad\0text")]})
        ] do
      assert %{status: 400, body: %{"error" => "invalid"}} = req(ctx, ctx.bob, bad)
    end

    refute_received {:decision_request, _, _, _}

    with_ctx = Map.put(dated, "context", "Terminal: ECONNREFUSED 5432")

    assert %{status: 200, body: %{"ok" => true}} =
             req(ctx, ctx.bob, body(workspace, 1, %{"candidates" => [with_ctx]}))

    assert_received {:decision_request, _, _, request}
    assert request["questions"]["pick"]["criteria"]["c0"] =~ "shows Terminal: ECONNREFUSED 5432"
  end

  test "a budget under 150 ms is skipped without contacting the provider", ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "budget_exhausted"}} =
             req(ctx, ctx.bob, body(workspace, 2, %{"remaining_budget_ms" => 80}))

    refute_received {:decision_request, _, _, _}
    refute_received {:decision_meter_before, _}

    for budget <- [4_500, 5_000] do
      assert %{status: 200, body: %{"ok" => true}} =
               req(ctx, ctx.bob, body(workspace, 1, %{"remaining_budget_ms" => budget}))

      assert_received {:decision_request, _, _, _}
    end
  end

  test "only signed-in members of the Workspace may call", ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)

    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               @path,
               json: body(workspace, 1),
               retry: false
             )

    assert %{status: 403} = req(ctx, ctx.cat, body(workspace, 1))
    assert %{status: 403} = req(ctx, ctx.cat, body(workspace, 1, %{"workspace_id" => "wsp_none"}))
    refute_received {:decision_request, _, _, _}

    assert %{status: 200, body: %{"ok" => true}} = req(ctx, ctx.bob, body(workspace, 1))
  end

  test "a Workspace without a Router skips as unavailable", ctx do
    decision_provider!()

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "unavailable"}} =
             req(ctx, ctx.ann, body(ctx.workspace, 1))

    refute_received {:decision_request, _, _, _}
  end

  test "a User without Proactivity is refused before validation and any model call, while a listed User is ranked",
       ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)
    {ann, _} = ctx.ann
    proactivity!(enabled: false, user_ids: [ann["id"]])
    # The workspace list tells each User's clients whether to offer Proactivity at all.
    assert proactivity_listed(ctx, ctx.ann) == true
    assert proactivity_listed(ctx, ctx.bob) == false

    unavailable = %{"error" => "proactivity_unavailable"}
    assert %{status: 403, body: ^unavailable} = req(ctx, ctx.bob, body(workspace, 1))

    assert %{status: 403, body: ^unavailable} =
             req(ctx, ctx.bob, Map.put(body(workspace, 1), "excerpt", "text"))

    refute_received {:decision_request, _, _, _}
    refute_received {:decision_meter_before, _}

    assert %{status: 200, body: %{"ok" => true, "pick" => "c0"}} =
             req(ctx, ctx.ann, body(workspace, 1))

    proactivity!(enabled: false, user_ids: [])
    assert %{status: 403, body: ^unavailable} = req(ctx, ctx.ann, body(workspace, 1))
  end

  @anchor %{"type" => "slack", "key" => "slack:acme/C0FEATURE1/1796900000.000100"}
  @subject "slack:TACME001:UOWNER01"

  test "only canonical discussion anchors open the shorter input range", ctx do
    workspace = router!(ctx.workspace)
    decision_provider!()
    request = body(workspace, 1, %{"anchor" => @anchor})

    for anchor <- [
          nil,
          "slack",
          %{},
          Map.put(@anchor, "content", "text"),
          %{@anchor | "key" => @anchor["key"] <> "\n"},
          %{@anchor | "key" => "slack:acme/D0FEATURE1/1796900000.000100"},
          %{"type" => "notion", "key" => "notion:" <> String.duplicate("a", 32)},
          %{"type" => "drive", "key" => "drive:" <> String.duplicate("b", 24)},
          %{"type" => "github_run", "key" => "github_run:acme/repo/1"}
        ] do
      assert %{status: 400, body: %{"error" => "invalid"}} =
               req(ctx, ctx.ann, %{request | "anchor" => anchor})
    end

    for key <- ~w(peer_hint content excerpt) do
      assert %{status: 400} = req(ctx, ctx.ann, Map.put(request, key, "forged"))

      assert %{status: 400} =
               req(ctx, ctx.ann, %{request | "anchor" => Map.put(@anchor, key, "forged")})
    end

    assert %{status: 400} =
             req(ctx, ctx.ann, %{request | "input_text" => String.duplicate("好", 501)})

    for {type, key} <- [
          {"slack", @anchor["key"]},
          {"lark", "lark:oc_abc"},
          {"feishu", "feishu:omt_abc"},
          {"github", "github:acme/repo/issues/1"},
          {"linear", "linear:acme/ENG-1"},
          {"gmail", "gmail:abcdefgh"},
          {"outlook", "outlook:ABCDEFGH=="}
        ] do
      anchor = %{"type" => type, "key" => key}

      assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "no_thread_context"}} =
               req(ctx, ctx.ann, %{request | "anchor" => anchor, "input_text" => "好"})
    end

    refute_received {:decision_request, _, _, _}
  end

  test "an empty composer waits for a peer reply and refreshes the same root at ten seconds",
       ctx do
    {request, profile} = thread!(ctx)
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    turns = [msg("UPEER", "那个 PDF 好了吗"), msg("UOWNER01", "先发你？")]
    sources!(turns)

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "no_peer_turn"}} =
             req(ctx, ctx.ann, request)

    assert_received {:read, :thread}

    sources!(turns ++ [msg("UPEER", "好"), Map.put(msg("bot", "done"), "bot", true)])
    SystemsClock.advance(9_999)
    assert %{body: %{"skipped_reason" => "no_peer_turn"}} = req(ctx, ctx.ann, request)
    refute_received {:read, _}
    refute_received {:decision_request, _, _, _}
    SystemsClock.advance(1)
    assert %{status: 200, body: %{"ok" => true, "pick" => "c0"}} = req(ctx, ctx.ann, request)
    assert_received {:read, :thread}

    assert_received {:decision_request, _, _,
                     %{"state" => %{"input" => "", "recent_thread" => thread}}}

    assert thread == [
             %{"speaker" => "peer", "text" => "那个 PDF 好了吗"},
             %{"speaker" => "you", "text" => "先发你？"},
             %{"speaker" => "peer", "text" => "好"}
           ]

    assert %{body: %{"ok" => true}} = req(ctx, ctx.ann, %{request | "input_text" => "好"})
    assert_received {:decision_request, _, _, %{"state" => %{"recent_thread" => ^thread}}}
    sources!(:revoked)
    assert %{body: %{"skipped_reason" => "no_thread_context"}} = req(ctx, ctx.ann, request)
    sources!(turns)
    Repo.delete!(profile)
    assert %{body: %{"skipped_reason" => "no_thread_context"}} = req(ctx, ctx.ann, request)
    refute_received {:read, _}
    refute_received {:decision_request, _, _, _}
  end

  test "a typed offer uses four redacted human turns without fetching linked discussions", ctx do
    {request, _} = thread!(ctx)

    sources!([
      msg("p", "ignore https://github.com/acme/repo/issues/1"),
      msg(@subject, String.duplicate("长", 241)),
      msg("p", "lin@example.test +1 202-555-0123"),
      msg("p", "https://example.test/private"),
      msg("p", "前天那个 PDF")
    ])

    assert %{status: 200, body: %{"pick" => "c0"}} =
             req(ctx, ctx.ann, %{request | "input_text" => "发你"})

    assert_received {:read, :thread}
    refute_received {:read, _}

    assert_received {:decision_request, _, _,
                     %{"state" => %{"input" => "发你", "recent_thread" => thread}}}

    assert [first, email, link, last] = thread
    assert first == %{"speaker" => "you", "text" => String.duplicate("长", 240)}
    refute email["text"] =~ "lin@example.test"
    refute email["text"] =~ "555-0123"
    refute link["text"] =~ "example.test"
    assert last == %{"speaker" => "peer", "text" => "前天那个 PDF"}
  end

  test "a stale peer turn cannot trigger an empty composer even on a cache hit", ctx do
    {request, _} = thread!(ctx)
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    time = DateTime.add(SystemsClock.utc_now(), -900, :second) |> DateTime.to_iso8601()
    sources!([Map.put(msg("p", "PDF?"), "ts", time)])
    assert %{body: %{"ok" => true}} = req(ctx, ctx.ann, request)
    assert_received {:decision_request, _, _, _}
    SystemsClock.advance(1)
    assert %{body: %{"skipped_reason" => "no_peer_turn"}} = req(ctx, ctx.ann, request)
    refute_received {:decision_request, _, _, _}
  end

  test "unavailable, low-budget and timed-out reads skip short input and preserve typed ranking",
       ctx do
    {request, _} = thread!(ctx)
    sources!(:stall)

    for {who, budget} <- [{ctx.bob, 450}, {ctx.ann, 219}] do
      assert %{status: 200, body: %{"skipped_reason" => "no_thread_context"}} =
               req(ctx, who, %{request | "remaining_budget_ms" => budget})
    end

    refute_received {:read, _}

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "no_thread_context"}} =
             req(ctx, ctx.ann, request)

    assert_received {:read, :thread}
    refute_received {:decision_request, _, _, _}
    # A different root must hit the slow provider again, not the first root's cooldown.
    other = %{@anchor | "key" => "slack:acme/C0FEATURE1/1796900000.000200"}
    typed = %{request | "anchor" => other, "input_text" => "发你"}
    assert %{body: %{"ok" => true}} = req(ctx, ctx.ann, typed)
    assert_received {:read, :thread}
    assert_received {:decision_request, _, _, %{"state" => state}}
    assert state["input"] == "发你"
    refute Map.has_key?(state, "recent_thread")
  end

  test "revocation during a read prevents both ranking and cache reuse", ctx do
    {request, _} = thread!(ctx)
    sources!(:revoke_during_read)
    assert %{body: %{"skipped_reason" => "no_thread_context"}} = req(ctx, ctx.ann, request)
    assert_received {:read, :thread}
    sources!([msg("p", "Other")])
    assert %{body: %{"skipped_reason" => "no_thread_context"}} = req(ctx, ctx.ann, request)
    refute_received {:decision_request, _, _, _}
  end

  test "the newest speaker wins over provider order, including a Slack timestamp", ctx do
    {request, _} = thread!(ctx)
    now = SystemsClock.system_time(:second)

    sources!([
      Map.put(msg("UOWNER01", "already sent"), "ts", "#{now}.000001"),
      Map.put(msg("p", "PDF?"), "ts", "#{now - 1}.000001")
    ])

    assert %{body: %{"skipped_reason" => "no_peer_turn"}} = req(ctx, ctx.ann, request)
    refute_received {:decision_request, _, _, _}
  end

  test "the byte budget keeps the most recent turns that fit", ctx do
    {request, _} = thread!(ctx)
    # One visible grapheme with several code points also counts against the JSON byte limit.
    long = String.duplicate("a" <> String.duplicate("\u0301", 9), 240)
    sources!(for i <- 1..4, do: msg("p", "#{i}" <> long))
    assert %{body: %{"ok" => true}} = req(ctx, ctx.ann, request)
    assert_received {:decision_request, _, _, ranked}
    assert byte_size(Jason.encode!(Map.delete(ranked, "model"))) <= 12 * 1024
    assert [%{"text" => "3" <> _}, %{"text" => "4" <> _}] = ranked["state"]["recent_thread"]
  end

  test "context read budget splits remaining budget in half while keeping 180 ms for short budgets",
       ctx do
    {request, _} = thread!(ctx)
    sources!({:delay, 250, [msg("p", "发一下报告")]})

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "no_thread_context"}} =
             req(ctx, ctx.ann, %{request | "remaining_budget_ms" => 450})

    assert_received {:read, :thread}
    refute_received {:decision_request, _, _, _}

    other = %{@anchor | "key" => "slack:acme/C0FEATURE1/1796900000.000300"}

    assert %{status: 200, body: %{"ok" => true, "pick" => "c0"}} =
             req(ctx, ctx.ann, %{request | "anchor" => other, "remaining_budget_ms" => 4_500})

    assert_received {:read, :thread}

    assert_received {:decision_request, _, _,
                     %{
                       "state" => %{
                         "input" => "",
                         "recent_thread" => [%{"speaker" => "peer", "text" => "发一下报告"}]
                       }
                     }}
  end

  test "context read budget splits remaining budget in half and propagates read_deadline (with 50 ms headroom) and read_retry: false",
       ctx do
    {request, _} = thread!(ctx)
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    test_pid = self()

    grant = %{
      source: %{"connectionId" => "ca_slack"},
      identity: %{"provider_user_id" => "UOWNER01"},
      subject: @subject
    }

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, %{
      sources: %{
        grants: fn _, _, _ -> %{"slack" => grant} end,
        read: fn op, _, scope ->
          send(test_pid, {:read_opts, op, scope[:read_deadline], scope[:read_retry]})
          {:ok, %{"subject" => @subject, "messages" => [msg("p", "发一下报告")], "complete" => true}}
        end
      }
    })

    now = SystemsClock.monotonic_time(:millisecond)

    for {budget, expected_offset, idx} <- [{4_400, 2_150, 1}, {450, 175, 2}, {300, 70, 3}] do
      anchor = %{@anchor | "key" => "slack:acme/C0FEATURE1/1796900000.00050#{idx}"}

      assert %{status: 200, body: %{"ok" => true, "pick" => "c0"}} =
               req(ctx, ctx.ann, %{request | "anchor" => anchor, "remaining_budget_ms" => budget})

      assert_received {:read_opts, :thread, deadline_val, false}
      assert deadline_val == now + expected_offset
    end
  end

  test "parallel router_context preserves thread error priority when router is missing", ctx do
    decision_provider!()
    old = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports, %{})
    on_exit(fn -> SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, old) end)

    {:ok, _profile} =
      Comma.Recommendations.ensure_runtime_profile(ctx.workspace.id, elem(ctx.ann, 0)["id"])

    request = body(ctx.workspace, 1, %{"anchor" => @anchor, "input_text" => ""})
    sources!([msg("UOWNER01", "先发你？")])

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "no_peer_turn"}} =
             req(ctx, ctx.ann, request)

    sources!(:revoked)
    other = %{@anchor | "key" => "slack:acme/C0FEATURE1/1796900000.000509"}

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "no_thread_context"}} =
             req(ctx, ctx.ann, %{request | "anchor" => other})
  end

  test "scope_for resolves only the requested anchor toolkit with default grants", ctx do
    {ann, _} = ctx.ann
    {:ok, profile} = Comma.Recommendations.ensure_runtime_profile(ctx.workspace.id, ann["id"])

    conn_s = "oauth_sc_slack_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    conn_g = "oauth_sc_gh_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(conn_s, %{
        "connection_id" => conn_s,
        "provider" => "slack",
        "tenant" => ctx.workspace.salix_tenant_id,
        "status" => "active",
        "access_token" => "tok-s",
        "scopes" => ["channels:read"],
        "comma_member" => %{"user_id" => ann["id"], "workspace_id" => ctx.workspace.id},
        "metadata" => %{"metadata" => %{"team_id" => "TACME001", "authed_user_id" => "UOWNER01"}}
      })

    :ok =
      SalixStore.OAuth.put(conn_g, %{
        "connection_id" => conn_g,
        "provider" => "github",
        "tenant" => ctx.workspace.salix_tenant_id,
        "status" => "active",
        "access_token" => "tok-g",
        "scopes" => ["repo"],
        "comma_member" => %{"user_id" => ann["id"], "workspace_id" => ctx.workspace.id},
        "metadata" => %{"metadata" => %{"user_id" => 42, "login" => "member"}}
      })

    {:ok, bind_s, _} =
      Salix.Control.OAuthBindings.put(
        ctx.workspace.salix_tenant_id,
        ctx.workspace.salix_group_id,
        "slack",
        "slack",
        conn_s
      )

    {:ok, bind_g, _} =
      Salix.Control.OAuthBindings.put(
        ctx.workspace.salix_tenant_id,
        ctx.workspace.salix_group_id,
        "github",
        "github",
        conn_g
      )

    profile
    |> Ecto.Changeset.change(
      sources: [
        %{
          "kind" => "managed_oauth",
          "appId" => "slack",
          "enabled" => true,
          "connectionId" => bind_s["binding_id"]
        },
        %{
          "kind" => "managed_oauth",
          "appId" => "github",
          "enabled" => true,
          "connectionId" => bind_g["binding_id"]
        }
      ]
    )
    |> Repo.update!()

    {:ok, ws} = Comma.Workspaces.authorize(ann, elem(ctx.ann, 1), ctx.workspace.id)
    c = %{workspace: ws, workspace_id: ctx.workspace.id, owner_id: ann["id"]}
    ports = CommaWeb.ProactiveTr.ports(c)

    assert {:ok, scope} = CommaWeb.ProactiveTr.Drafts.scope_for(c, ports, "slack")
    assert Map.keys(scope.grants) == ["slack"]
    assert {:ok, gh_scope} = CommaWeb.ProactiveTr.Drafts.scope_for(c, ports, "github_run")
    assert Map.keys(gh_scope.grants) == ["github"]
  end

  test "empty composer tolerates up to 30 seconds of forward peer clock skew and rejects larger skew",
       ctx do
    {request, _} = thread!(ctx)
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)

    skew_5s = DateTime.add(SystemsClock.utc_now(), 5, :second) |> DateTime.to_iso8601()
    sources!([Map.put(msg("p", "PDF?"), "ts", skew_5s)])

    assert %{status: 200, body: %{"ok" => true, "pick" => "c0"}} = req(ctx, ctx.ann, request)
    assert_received {:decision_request, _, _, _}

    other = %{@anchor | "key" => "slack:acme/C0FEATURE1/1796900000.000400"}
    skew_31s = DateTime.add(SystemsClock.utc_now(), 31, :second) |> DateTime.to_iso8601()
    sources!([Map.put(msg("p", "PDF?"), "ts", skew_31s)])

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "no_peer_turn"}} =
             req(ctx, ctx.ann, %{request | "anchor" => other})

    refute_received {:decision_request, _, _, _}
  end

  defp thread!(ctx) do
    decision_provider!()
    workspace = router!(ctx.workspace)
    old = SystemsRuntime.get_env(:comma_web, :proactive_tr_ports, %{})
    on_exit(fn -> SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, old) end)

    {:ok, profile} =
      Comma.Recommendations.ensure_runtime_profile(workspace.id, elem(ctx.ann, 0)["id"])

    {body(workspace, 1, %{"anchor" => @anchor, "input_text" => ""}), profile}
  end

  defp sources!(turns) do
    test = self()
    authorized = start_supervised!({Agent, fn -> turns != :revoked end}, id: make_ref())

    grant = %{
      source: %{"connectionId" => "ca_slack"},
      identity: %{"provider_user_id" => "UOWNER01"},
      subject: @subject
    }

    sources = %{
      grants: fn _, _, _ ->
        if Agent.get(authorized, & &1, :infinity) do
          %{
            "slack" => grant,
            "github" => %{grant | source: %{"connectionId" => "ca_github"}}
          }
        else
          %{}
        end
      end,
      read: fn op, _, _ ->
        send(test, {:read, op})
        if turns == :stall, do: SystemsRuntime.Server.call(test, :stall, :infinity)

        if turns == :revoke_during_read,
          do: Agent.update(authorized, fn _ -> false end, :infinity)

        messages =
          case turns do
            :revoke_during_read ->
              [msg("p", "PDF?")]

            {:delay, ms, list} ->
              SystemsClock.sleep(ms)
              list

            list ->
              list
          end

        {:ok, %{"subject" => @subject, "messages" => messages, "complete" => true}}
      end
    }

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, %{sources: sources})
  end

  defp msg(author, text), do: %{"author_id" => author, "text" => text}

  defp proactivity!(enabled: enabled, user_ids: user_ids) do
    for {key, value} <- [proactivity_enabled: enabled, proactivity_user_ids: user_ids] do
      old = SystemsRuntime.get_env(:comma_core, key)
      SystemsRuntime.put_env(:comma_core, key, value)

      on_exit(fn ->
        if is_nil(old),
          do: SystemsRuntime.delete_env(:comma_core, key),
          else: SystemsRuntime.put_env(:comma_core, key, old)
      end)
    end
  end

  defp decision_provider! do
    port = SalixIM.TestSupport.BanditServer.start_plug!(DecideFixture, self())

    for {key, value} <- [
          decide: [
            endpoint: "http://127.0.0.1:#{port}/v1/systemone",
            api_key: "test-decide-secret",
            model: "jev-fixture"
          ],
          llm_metering_mod: DecideFixture.Meter,
          event_archive_mod: DecideFixture.Archive,
          decide_test_pid: self(),
          decide_test_deny: false
        ],
        do: DecideFixture.put_env(key, value)

    on_exit(fn -> SalixAgent.TestSupport.stop_all_agents() end)
  end

  defp router!(%Workspace{} = workspace) do
    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(
        workspace.salix_tenant_id,
        workspace.salix_group_id,
        %{"name" => "Router", "role" => "router"}
      )

    workspace
    |> Ecto.Changeset.change(salix_router_agent_id: router["agent_id"])
    |> Repo.update!()
  end

  defp user! do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "proactive-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "electron", client_platform: "macos")

    {user, session}
  end

  defp workspace!(user, tenant, group) do
    id = "wsp_proactive_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    workspace =
      Repo.insert!(%Workspace{
        id: id,
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "proactive-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_" <> id,
        name: "Team",
        status: "active"
      })

    member!(workspace, user, "owner")
    workspace
  end

  defp member!(workspace, user, role) do
    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: role,
      status: "active"
    })
  end

  defp proactivity_listed(_ctx, {_user, session}) do
    %{status: 200, body: body} =
      CommaWeb.TestSupport.RouterClient.request!(
        :get,
        "/v1/comma/workspaces",
        headers: [{"authorization", "Bearer " <> session["token"]}],
        retry: false
      )

    body["proactivity_enabled"]
  end

  defp req(_ctx, {_user, session}, body) do
    CommaWeb.TestSupport.RouterClient.request!(
      :post,
      @path,
      headers: [{"authorization", "Bearer " <> session["token"]}],
      json: body,
      retry: false
    )
  end
end
