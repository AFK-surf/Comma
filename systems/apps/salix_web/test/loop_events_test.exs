defmodule SalixWeb.LoopEventsTest do
  @moduledoc """
  Loop ingress over HTTP: group keys, Loop secret URLs, and Composio project
  secret URLs. Real compiled guests process events and call provider tools.
  Tests cover ownership, retry identity, lifecycle, and bounded admission.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.LLM.Mock

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_api_token = SystemsRuntime.get_env(:salix_web, :api_token)
    # Comma registers its member source item pool as a Composio signal reader at
    # boot. These tests cover Salix Loop delivery only.
    prev_signal = SystemsRuntime.get_env(:salix_web, :composio_signal_mod)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_web, :api_token, "test-token")
    SystemsRuntime.delete_env(:salix_web, :composio_signal_mod)

    Comma.PodLifecycle.reset_for_test()
    SalixCluster.NodeLifecycle.reset()

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    case start_supervised(Mock) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    Mock.script([])
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)
    SalixStore.Repo.query!("DELETE FROM agent_group_api_keys")
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM agent_loop_acks) DELETE FROM agent_loops")

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev)
      SystemsRuntime.put_env(:salix_agent, :llm, prev_llm)
      restore_env(:salix_web, :api_token, prev_api_token)
      restore_env(:salix_web, :composio_signal_mod, prev_signal)
      Comma.PodLifecycle.reset_for_test()
      SalixCluster.NodeLifecycle.reset()
    end)

    tenant_id = req(:post, "/v1/admin/tenants", json: %{name: "Loop Tenant"}).body["tenant_id"]

    tenant_key =
      req(:post, "/v1/admin/tenants/#{tenant_id}/api-keys", json: %{name: "test"}).body["key"]

    group = req_as(tenant_key, :post, "/v1/runtime/agent-groups", json: %{name: "Loops"}).body
    group_id = group["group_id"]

    worker =
      req_as(tenant_key, :post, "/v1/runtime/agents",
        json: %{group_id: group_id, name: "Worker", role: "worker"}
      ).body

    minted =
      req_as(tenant_key, :post, "/v1/runtime/agent-groups/#{group_id}/router/api-keys",
        json: %{name: "CI"}
      )

    assert minted.status == 201

    # A Loop row without a running object: the ingress path is exercised up
    # to the owner-node delivery, which answers "not running" here.
    now = SystemsClock.system_time(:millisecond)

    {:ok, loop} =
      SalixStore.Loops.create(%{
        "id" => SalixStore.Ids.new_loop_id(),
        "tenant_id" => tenant_id,
        "group_id" => group_id,
        "agent_id" => worker["agent_id"],
        "session_id" => SalixStore.Ids.new_session_id(),
        "elf_sha256" => "abc",
        "elf_path" => "/loops/main.elf",
        "created_at" => now
      })

    {:ok,
     tenant_id: tenant_id,
     group_id: group_id,
     key: minted.body["key"],
     tenant_key: tenant_key,
     loop_id: loop["id"],
     agent_id: worker["agent_id"],
     session_id: loop["session_id"]}
  end

  defp path(group_id, loop_id), do: "/v1/agent-groups/#{group_id}/loops/#{loop_id}/events"

  test "a group key posts an event to its group's loop", ctx do
    response =
      req_as(ctx.key, :post, path(ctx.group_id, ctx.loop_id),
        json: %{topic: "deploy", payload: %{kind: "deploy"}, event_id: "d1"}
      )

    assert response.status == 202
    assert {:ok, row} = SalixStore.Loops.get(ctx.loop_id)
    assert row["pending_events"]["d1"]["payload"] == %{"kind" => "deploy"}
  end

  test "a malformed event is refused before routing", ctx do
    response = req_as(ctx.key, :post, path(ctx.group_id, ctx.loop_id), json: %{payload: %{}})
    assert response.status == 422
    assert response.body["field"] == "topic"
  end

  test "another group's loop, a foreign group path and a tenant key are refused", ctx do
    assert req_as(ctx.key, :post, path(ctx.group_id, "lop1_0000000000000000009"),
             json: %{topic: "t"}
           ).status == 404

    assert req_as(
             ctx.key,
             :post,
             path("grp1_0000000000000000001_0000000000000000002", ctx.loop_id),
             json: %{topic: "t"}
           ).status == 404

    assert req_as(ctx.tenant_key, :post, path(ctx.group_id, ctx.loop_id), json: %{topic: "t"}).status ==
             401

    assert req_as("salix_gk_nope", :post, path(ctx.group_id, ctx.loop_id), json: %{topic: "t"}).status ==
             401
  end

  test "a paused loop answers 409", ctx do
    {:ok, _} =
      SalixStore.Loops.update(ctx.loop_id, fn r ->
        {:ok, Map.merge(r, %{"status" => "paused", "paused_by" => "user"})}
      end)

    response = req_as(ctx.key, :post, path(ctx.group_id, ctx.loop_id), json: %{topic: "t"})
    assert response.status == 409
    assert response.body["status"] == "paused"
  end

  test "secret URLs are recoverable, owner-scoped, rotatable and revocable", ctx do
    alias SalixAgent.Tools.Loops, as: Tools
    owner = %{agent_id: ctx.agent_id}
    args = %{"loop_id" => ctx.loop_id, "action" => "enable"}
    url = Jason.decode!(Tools.webhook(args, owner))["webhook_url"]
    assert is_binary(url)
    assert Jason.decode!(Tools.get(args, owner))["webhook_url"] == url
    assert Enum.any?(Jason.decode!(Tools.list(%{}, owner)), &(&1["webhook_url"] == url))
    assert Jason.decode!(Tools.webhook(args, owner))["webhook_url"] == url

    assert_raise RuntimeError, "loop not found", fn ->
      Tools.webhook(args, %{agent_id: "foreign"})
    end

    assert Jason.decode!(Tools.list(%{}, %{agent_id: "foreign"})) == []
    assert webhook(url, %{"action" => "done"}).status == 202
    rotated = Jason.decode!(Tools.webhook(%{args | "action" => "rotate"}, owner))["webhook_url"]
    refute rotated == url
    assert webhook(url, %{}).status == 404
    assert webhook(rotated, %{}).status == 202
    Tools.webhook(%{args | "action" => "revoke"}, owner)
    refute Map.has_key?(Jason.decode!(Tools.get(args, owner)), "webhook_url")
    assert webhook(rotated, %{}).status == 404
    replacement = Jason.decode!(Tools.webhook(args, owner))["webhook_url"]
    Tools.delete(args, owner)
    assert webhook(replacement, %{}).status == 404
  end

  test "loop.subscribe changes only the caller's own Loop and knows its events", ctx do
    alias SalixAgent.Tools.Loops, as: Tools
    owner = %{agent_id: ctx.agent_id}
    args = %{"loop_id" => ctx.loop_id, "event" => "meeting.completed"}

    assert Jason.decode!(Tools.subscribe(args, owner))["product_event"] == "meeting.completed"
    assert Jason.decode!(Tools.get(args, owner))["product_event"] == "meeting.completed"

    assert_raise RuntimeError, "loop not found", fn ->
      Tools.subscribe(%{"loop_id" => ctx.loop_id}, %{agent_id: "foreign"})
    end

    assert_raise RuntimeError, ~r/unknown product event/, fn ->
      Tools.subscribe(%{args | "event" => "meeting.started"}, owner)
    end

    assert {:ok, %{"product_event" => "meeting.completed"}} = SalixStore.Loops.get(ctx.loop_id)

    refute Map.has_key?(
             Jason.decode!(Tools.subscribe(%{"loop_id" => ctx.loop_id}, owner)),
             "product_event"
           )

    assert {:ok, %{"product_event" => nil}} = SalixStore.Loops.get(ctx.loop_id)
  end

  test "a finished meeting reaches its own Group's subscribed Loops once, with no meeting text",
       ctx do
    previous = SystemsRuntime.get_env(:salix_meet, :events_mod)
    SystemsRuntime.put_env(:salix_meet, :events_mod, Salix.Bindings.ProductEvents)
    on_exit(fn -> restore_env(:salix_meet, :events_mod, previous) end)

    {:ok, _} =
      SalixAgent.Loops.subscribe_product_event(ctx.agent_id, ctx.loop_id, "meeting.completed")

    other_group = SalixStore.Ids.new_group_id(ctx.tenant_id)

    loop = fn group_id, agent_id, product_event ->
      {:ok, row} =
        SalixStore.Loops.create(%{
          "id" => SalixStore.Ids.new_loop_id(),
          "tenant_id" => ctx.tenant_id,
          "group_id" => group_id,
          "agent_id" => agent_id,
          "session_id" => SalixStore.Ids.new_session_id(),
          "product_event" => product_event,
          "elf_sha256" => "abc",
          "elf_path" => "/loops/main.elf",
          "created_at" => SystemsClock.system_time(:millisecond)
        })

      row["id"]
    end

    unsubscribed = loop.(ctx.group_id, ctx.agent_id, nil)
    foreign = loop.(other_group, SalixStore.Ids.new_agent_id(other_group), "meeting.completed")

    meeting = %{
      "meeting_id" => "mtg-loop-event",
      "group_id" => ctx.group_id,
      "status" => "done",
      "provider" => "slack",
      "title" => "Board strategy",
      "summary" => %{"key_points" => ["Confidential plan"]},
      "participants" => ["Alice", "Bob", "Comma Notetaker"],
      "bot_name" => "Comma Notetaker",
      "joined_at" => 1_000,
      "left_at" => 1_600
    }

    assert :ok = SalixMeet.Ports.Events.meeting_completed(meeting)
    assert :ok = SalixMeet.Ports.Events.meeting_completed(meeting)

    assert {:ok, %{"pending_events" => pending}} = SalixStore.Loops.get(ctx.loop_id)

    assert %{
             "meeting.completed:mtg-loop-event" => %{
               "topic" => "meeting.completed",
               "payload" => %{
                 "meeting_id" => "mtg-loop-event",
                 "provider" => "slack",
                 "started_at" => 1_000,
                 "ended_at" => 1_600,
                 "duration_seconds" => 600,
                 "participant_count" => 2
               }
             }
           } = pending

    assert map_size(pending) == 1
    payload = pending["meeting.completed:mtg-loop-event"]["payload"]
    assert map_size(payload) == 6

    for id <- [unsubscribed, foreign] do
      assert {:ok, %{"pending_events" => empty}} = SalixStore.Loops.get(id)
      assert empty == %{}
    end

    # A full mailbox is a failed delivery the publisher retries.
    full = Map.new(1..32, &{"filler-#{&1}", %{"event_id" => "filler-#{&1}"}})

    {:ok, _} =
      SalixStore.Loops.update(ctx.loop_id, fn r -> {:ok, Map.put(r, "pending_events", full)} end)

    assert {:error, :mailbox_full} =
             SalixMeet.Ports.Events.meeting_completed(%{meeting | "meeting_id" => "mtg-full"})
  end

  test "webhooks enforce input bounds, backpressure and the Loop lifecycle", ctx do
    # The clock stands still while the requests are made: the limit's window
    # holds all of them, however long they take.
    SystemsClock.manual()
    on_exit(&SystemsClock.reset/0)
    {:ok, loop} = SalixAgent.Loops.configure_webhook(ctx.agent_id, ctx.loop_id, "enable")
    url = loop["webhook_url"]
    assert webhook(url, %{"large" => String.duplicate("x", 2 * 1024 * 1024 + 1024)}).status == 413
    assert webhook(url, [1, 2]).status == 400
    assert webhook(url, %{}, [{"idempotency-key", String.duplicate("x", 129)}]).status == 422

    assert SalixWeb.TestSupport.EndpointClient.request!(:post, request_path(url),
             body: "a=b",
             headers: [{"content-type", "application/x-www-form-urlencoded"}]
           ).status == 415

    {:ok, _} =
      SalixStore.Loops.update(ctx.loop_id, fn r -> {:ok, Map.put(r, "status", "paused")} end)

    assert webhook(url, %{}).status == 409
    for _ <- 1..60, do: webhook(url, %{})
    limited = webhook(url, %{})
    assert limited.status == 429
    assert limited.headers["retry-after"] != nil
    assert limited.headers["cache-control"] == ["no-store"]
  end

  @tag :spinfoam
  @tag skip:
         if(SalixAgent.SpinfoamFixture.available?(),
           do: false,
           else: "spinfoam binary unavailable"
         )
  test "header-free HTTP delivery reaches the guest and preserves explicit retry identity", ctx do
    alias SalixAgent.{AgentWorkspace, Fleet, InternalSessionStore, Loops, SpinfoamFixture}
    alias SalixAgent.Loops.Host
    {:ok, _} = Fleet.ensure_started(ctx.agent_id, create: false)
    :ok = Fleet.await_ownership_installed(ctx.agent_id)
    {:ok, _} = InternalSessionStore.prepare_commit(ctx.agent_id, ctx.session_id, [])
    elf = SpinfoamFixture.compile!(webhook_program())
    path = "/loops/webhook.elf"
    {:ok, write} = AgentWorkspace.prepare_write(ctx.agent_id, path, elf)
    {:ok, _} = AgentWorkspace.seed_operation(ctx.agent_id, "webhook-fixture", %{}, [write])

    {:ok, loop} =
      Loops.create(%{agent_id: ctx.agent_id, session_id: ctx.session_id, role: "worker"}, %{
        "path" => path
      })

    id = loop["loop_id"]
    await(fn -> is_binary(Host.object_for_loop(id)) end)
    {:ok, loop} = Loops.configure_webhook(ctx.agent_id, id, "enable")
    url = loop["webhook_url"]
    first = webhook(url, %{"action" => "completed"}, [{"idempotency-key", "delivery-1"}])
    assert first.status == 202
    assert first.body["event_id"] == "delivery-1"
    await(fn -> SalixStore.Loops.acked?(id, "delivery-1") end)
    {:ok, record} = SalixStore.Loops.get(id)

    assert record["checkpoint"] == %{
             "event_id" => "delivery-1",
             "topic" => "webhook",
             "payload" => %{"action" => "completed"}
           }

    retry = webhook(url, %{"action" => "completed"}, [{"idempotency-key", "delivery-1"}])
    assert retry.status == 202
    assert retry.body["duplicate"] == true
    a = webhook(url, %{"action" => "completed"})
    b = webhook(url, %{"action" => "completed"})
    assert a.status == 202 and b.status == 202
    refute a.body["event_id"] == b.body["event_id"]
    await(fn -> SalixStore.Loops.acked?(id, b.body["event_id"]) end)
  end

  test "80 KiB GitHub pull_request webhook compacts under 12 KiB and deduplicates via X-GitHub-Delivery",
       ctx do
    alias SalixAgent.Loops.WebhookCompactor
    {:ok, loop} = SalixAgent.Loops.configure_webhook(ctx.agent_id, ctx.loop_id, "enable")
    url = loop["webhook_url"]
    payload = github_pr_webhook_payload(85_000)
    raw_bytes = byte_size(Jason.encode!(payload))
    assert raw_bytes >= 80_000

    headers = [
      {"x-github-event", "pull_request"},
      {"x-github-delivery", "gh-delivery-pr-5432"},
      {"user-agent", "GitHub-Hookshot/test"},
      {"x-secret-ignored", "must-not-appear"}
    ]

    first = webhook(url, payload, headers)
    assert first.status == 202
    assert first.body["event_id"] == "gh-delivery-pr-5432"
    assert first.body["duplicate"] == false

    assert {:ok, row} = SalixStore.Loops.get(ctx.loop_id)
    stored = row["pending_events"]["gh-delivery-pr-5432"]["payload"]
    assert byte_size(Jason.encode!(stored)) <= 12 * 1024
    assert WebhookCompactor.node_count(stored) <= 1_024
    assert stored["action"] == "opened"
    assert stored["number"] == 5432
    assert get_in(stored, ["repository", "full_name"]) == "AFK-surf/Cue"

    assert get_in(stored, ["pull_request", "head", "sha"]) ==
             "0123456789abcdef0123456789abcdef01234567"

    assert get_in(stored, ["pull_request", "draft"]) == false
    assert get_in(stored, ["_webhook", "truncated"]) == true
    assert get_in(stored, ["_webhook", "headers", "x-github-event"]) == "pull_request"
    assert get_in(stored, ["_webhook", "headers", "x-github-delivery"]) == "gh-delivery-pr-5432"
    refute Map.has_key?(get_in(stored, ["_webhook", "headers"]), "x-secret-ignored")

    # Redelivery with same X-GitHub-Delivery is deduplicated.
    retry = webhook(url, payload, headers)
    assert retry.status == 202
    assert retry.body["event_id"] == "gh-delivery-pr-5432"
    assert retry.body["duplicate"] == true

    # Idempotency-Key takes precedence over X-GitHub-Delivery.
    explicit =
      webhook(url, %{"action" => "ping"}, [
        {"idempotency-key", "explicit-idem-1"},
        {"x-github-delivery", "gh-delivery-pr-5432"}
      ])

    assert explicit.status == 202
    assert explicit.body["event_id"] == "explicit-idem-1"
    assert explicit.body["duplicate"] == false

    # X-Delivery-Id is used when Idempotency-Key and X-GitHub-Delivery are absent.
    fallback = webhook(url, %{"action" => "ping"}, [{"x-delivery-id", "generic-deliv-1"}])
    assert fallback.status == 202
    assert fallback.body["event_id"] == "generic-deliv-1"
  end

  test "webhook headers tolerate invalid UTF-8 user-agent, allow spaced Idempotency-Key, and reject invalid delivery tokens",
       ctx do
    {:ok, loop} = SalixAgent.Loops.configure_webhook(ctx.agent_id, ctx.loop_id, "enable")
    url = loop["webhook_url"]

    # Invalid Latin-1 UTF-8 header (e.g. User-Agent) never causes HTTP 500 or drops payload.
    latin1_res =
      plug_webhook(url, %{"action" => "latin1_ok"}, [
        {"x-github-event", "push"},
        {"x-github-delivery", "gh-latin1-1"},
        {"user-agent", <<"Caf", 0xE9>>}
      ])

    assert latin1_res.status == 202
    assert {:ok, row2} = SalixStore.Loops.get(ctx.loop_id)
    latin1_stored = row2["pending_events"]["gh-latin1-1"]["payload"]
    assert latin1_stored["action"] == "latin1_ok"
    assert get_in(latin1_stored, ["_webhook", "headers", "x-github-event"]) == "push"
    refute Map.has_key?(get_in(latin1_stored, ["_webhook", "headers"]), "user-agent")

    # Idempotency-Key keeps main compatibility: internal spaces are accepted (202).
    spaced = webhook(url, %{"a" => 1}, [{"idempotency-key", "order 123"}])
    assert spaced.status == 202
    assert spaced.body["event_id"] == "order 123"

    # Delivery headers trim HTTP OWS (SP/HTAB) only and accept valid tokens.
    ows_gh = plug_webhook(url, %{"a" => 1}, [{"x-github-delivery", " \t gh-ows-1 \t "}])
    assert ows_gh.status == 202
    assert Jason.decode!(ows_gh.resp_body)["event_id"] == "gh-ows-1"

    ows_deliv = plug_webhook(url, %{"a" => 1}, [{"x-delivery-id", "\t deliv-ows-1 \t"}])
    assert ows_deliv.status == 202
    assert Jason.decode!(ows_deliv.resp_body)["event_id"] == "deliv-ows-1"

    # Present but invalid/duplicate/whitespace/Unicode-whitespace/comma/overlong/non-UTF-8 delivery headers fail closed with 422.
    assert webhook(url, %{"a" => 1}, [
             {"x-github-delivery", "dup-1"},
             {"x-github-delivery", "dup-2"}
           ]).status == 422

    assert webhook(url, %{"a" => 1}, [{"x-github-delivery", "   "}]).status == 422
    assert webhook(url, %{"a" => 1}, [{"x-github-delivery", "bad id"}]).status == 422

    assert webhook(url, %{"a" => 1}, [{"x-github-delivery", String.duplicate("x", 129)}]).status ==
             422

    assert plug_webhook(url, %{"a" => 1}, [{"x-github-delivery", <<"bad", 0xE9>>}]).status == 422
    assert plug_webhook(url, %{"a" => 1}, [{"x-delivery-id", "bad\nid"}]).status == 422
    assert plug_webhook(url, %{"a" => 1}, [{"x-github-delivery", "\u00A0gh-nbsp"}]).status == 422
    assert plug_webhook(url, %{"a" => 1}, [{"x-delivery-id", "deliv-nbsp\u00A0"}]).status == 422
    assert webhook(url, %{"a" => 1}, [{"x-github-delivery", "id1,id2"}]).status == 422
    assert webhook(url, %{"a" => 1}, [{"x-delivery-id", "id1,id2"}]).status == 422
  end

  test "webhook body of exactly 2 MiB is accepted (202) and 2 MiB + 1 is rejected (413)", ctx do
    {:ok, loop} = SalixAgent.Loops.configure_webhook(ctx.agent_id, ctx.loop_id, "enable")
    url = loop["webhook_url"]
    prefix = ~s({"action":"exact","blob":")
    suffix = ~s("})
    pad_len = 2 * 1024 * 1024 - byte_size(prefix) - byte_size(suffix)
    exact_body = prefix <> String.duplicate("a", pad_len) <> suffix
    assert byte_size(exact_body) == 2 * 1024 * 1024

    exact_res =
      Req.post!(SalixWeb.Application.base_url() <> request_path(url),
        body: exact_body,
        headers: [{"content-type", "application/json"}, {"idempotency-key", "exact-2mib"}],
        retry: false
      )

    assert exact_res.status == 202

    over_body = prefix <> String.duplicate("a", pad_len + 1) <> suffix
    assert byte_size(over_body) == 2 * 1024 * 1024 + 1

    over_res =
      Req.post!(SalixWeb.Application.base_url() <> request_path(url),
        body: over_body,
        headers: [{"content-type", "application/json"}, {"idempotency-key", "over-2mib"}],
        retry: false
      )

    assert over_res.status == 413
  end

  @tag :spinfoam
  @tag skip:
         if(SalixAgent.SpinfoamFixture.available?(),
           do: false,
           else: "spinfoam binary unavailable"
         )
  test "compiled spinfoam guest reads compacted 80 KiB GitHub PR webhook fields and acks", ctx do
    alias SalixAgent.{AgentWorkspace, Fleet, InternalSessionStore, Loops, SpinfoamFixture}
    alias SalixAgent.Loops.Host
    {:ok, _} = Fleet.ensure_started(ctx.agent_id, create: false)
    :ok = Fleet.await_ownership_installed(ctx.agent_id)
    {:ok, _} = InternalSessionStore.prepare_commit(ctx.agent_id, ctx.session_id, [])

    elf = SpinfoamFixture.compile!(github_pr_guest_program())
    path = "/loops/github_pr.elf"
    {:ok, write} = AgentWorkspace.prepare_write(ctx.agent_id, path, elf)
    {:ok, _} = AgentWorkspace.seed_operation(ctx.agent_id, "github-pr-fixture", %{}, [write])

    {:ok, loop} =
      Loops.create(%{agent_id: ctx.agent_id, session_id: ctx.session_id, role: "worker"}, %{
        "path" => path
      })

    id = loop["loop_id"]
    await(fn -> is_binary(Host.object_for_loop(id)) end)
    {:ok, loop} = Loops.configure_webhook(ctx.agent_id, id, "enable")
    url = loop["webhook_url"]

    response =
      webhook(url, github_pr_webhook_payload(85_000), [
        {"x-github-event", "pull_request"},
        {"x-github-delivery", "gh-pr-spinfoam-1"}
      ])

    assert response.status == 202
    assert response.body["event_id"] == "gh-pr-spinfoam-1"
    await(fn -> SalixStore.Loops.acked?(id, "gh-pr-spinfoam-1") end)

    {:ok, record} = SalixStore.Loops.get(id)

    assert record["checkpoint"] == %{
             "action" => "opened",
             "number" => 5432,
             "repo" => "AFK-surf/Cue",
             "sha" => "0123456789abcdef0123456789abcdef01234567",
             "gh_event" => "pull_request"
           }

    # 1. Near-16 KiB boundary WITHOUT routing headers (only 120B Idempotency-Key):
    # raw payload < 16 KiB, but full envelope > 16 KiB. Must compact so spinfoam
    # accepts and ACKs it without wedging the following event.
    long_id = "idem-near-16k-" <> String.duplicate("d", 106)

    near_cap_payload = %{
      "action" => "synchronize",
      "number" => 5433,
      "repository" => %{"full_name" => "AFK-surf/Cue"},
      "pull_request" => %{"head" => %{"sha" => "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
      "blob" => String.duplicate("z", 16_150)
    }

    assert byte_size(Jason.encode!(near_cap_payload)) < 16 * 1024

    {:ok, raw_env_bytes} =
      SalixAgent.Loops.WebhookCompactor.envelope_encoded_bytes(
        long_id,
        "webhook",
        near_cap_payload
      )

    assert raw_env_bytes > 16 * 1024

    near_res = webhook(url, near_cap_payload, [{"idempotency-key", long_id}])
    assert near_res.status == 202
    await(fn -> SalixStore.Loops.acked?(id, long_id) end)

    follow_up =
      webhook(url, github_pr_webhook_payload(85_000), [
        {"x-github-event", "pull_request"},
        {"x-github-delivery", "gh-pr-after-near-cap"}
      ])

    assert follow_up.status == 202
    await(fn -> SalixStore.Loops.acked?(id, "gh-pr-after-near-cap") end)

    # 2. Float-expansion boundary: Jason encodes 1.2e-5 in 6 bytes while serde_json
    # encodes 0.000012 in 8 bytes. Jason envelope <= 16 KiB, serde_json > 16 KiB.
    # Conservative float margin triggers compaction so real spinfoam guest ACKs it.
    float_payload = %{
      "action" => "metrics",
      "vals" => List.duplicate(1.2e-5, 2_250)
    }

    {:ok, jason_float_env} =
      SalixAgent.Loops.WebhookCompactor.envelope_encoded_bytes(
        "float-boundary-1",
        "webhook",
        float_payload
      )

    assert jason_float_env <= 16 * 1024
    # In serde_json each 1.2e-5 adds +2 bytes -> +4500 bytes (> 16 KiB).
    assert jason_float_env + 2 * 2_250 > 16 * 1024

    {:ok, upper_float_env} =
      SalixAgent.Loops.WebhookCompactor.envelope_upper_bound_bytes(
        "float-boundary-1",
        "webhook",
        float_payload
      )

    assert upper_float_env > 16 * 1024

    float_res = webhook(url, float_payload, [{"idempotency-key", "float-boundary-1"}])
    assert float_res.status == 202
    await(fn -> SalixStore.Loops.acked?(id, "float-boundary-1") end)

    # 2b. 1-ULP scientific-notation float expansion: Jason encodes 1.5e-24 in 7 bytes,
    # while serde_json 1.0.151 re-encodes it to "1.4999999999999998e-24" (22 bytes).
    # Jason envelope < 16 KiB, serde_json > 16 KiB -> compacted & ACKed by real guest.
    ulp_float_payload = %{
      "action" => "ulp_metrics",
      "vals" => List.duplicate(1.5e-24, 1_500)
    }

    {:ok, jason_ulp_env} =
      SalixAgent.Loops.WebhookCompactor.envelope_encoded_bytes(
        "ulp-float-boundary-1",
        "webhook",
        ulp_float_payload
      )

    assert jason_ulp_env < 16 * 1024
    # In serde_json 1.0.151 each 1.5e-24 adds +15 bytes -> +22,500 bytes (> 16 KiB).
    assert jason_ulp_env + 15 * 1_500 > 16 * 1024

    {:ok, upper_ulp_env} =
      SalixAgent.Loops.WebhookCompactor.envelope_upper_bound_bytes(
        "ulp-float-boundary-1",
        "webhook",
        ulp_float_payload
      )

    assert upper_ulp_env > 16 * 1024

    ulp_res = webhook(url, ulp_float_payload, [{"idempotency-key", "ulp-float-boundary-1"}])
    assert ulp_res.status == 202
    await(fn -> SalixStore.Loops.acked?(id, "ulp-float-boundary-1") end)

    # 2c. Out-of-u64 integer expansion boundary: Jason encodes 18_446_744_073_709_551_616
    # in 20 bytes while serde_json turns it into f64 (21B "1.8446744073709552e19").
    # Jason envelope <= 16 KiB, serde_json > 16 KiB -> compacted & ACKed by real guest.
    bigint_payload = %{
      "action" => "bigints",
      "vals" => List.duplicate(18_446_744_073_709_551_616, 755)
    }

    {:ok, jason_bigint_env} =
      SalixAgent.Loops.WebhookCompactor.envelope_encoded_bytes(
        "bigint-boundary-1",
        "webhook",
        bigint_payload
      )

    assert jason_bigint_env <= 16 * 1024
    assert jason_bigint_env + 755 > 16 * 1024

    {:ok, upper_bigint_env} =
      SalixAgent.Loops.WebhookCompactor.envelope_upper_bound_bytes(
        "bigint-boundary-1",
        "webhook",
        bigint_payload
      )

    assert upper_bigint_env > 16 * 1024

    bigint_res = webhook(url, bigint_payload, [{"idempotency-key", "bigint-boundary-1"}])
    assert bigint_res.status == 202
    await(fn -> SalixStore.Loops.acked?(id, "bigint-boundary-1") end)

    # 3. Exact depth boundary: payload depth 31 passes through and ACKs; depth 32 compacts and ACKs.
    deep_31 = Enum.reduce(1..30, %{"leaf" => 1}, fn _, acc -> %{"d" => acc} end)
    deep_32 = %{"d" => deep_31}

    assert SalixAgent.Loops.WebhookCompactor.compact(deep_31, %{},
             event_id: "depth-31",
             topic: "webhook"
           ) == deep_31

    compacted_32 =
      SalixAgent.Loops.WebhookCompactor.compact(deep_32, %{},
        event_id: "depth-32",
        topic: "webhook"
      )

    assert get_in(compacted_32, ["_webhook", "truncated"]) == true

    assert webhook(url, deep_31, [{"idempotency-key", "depth-31"}]).status == 202
    await(fn -> SalixStore.Loops.acked?(id, "depth-31") end)

    assert webhook(url, deep_32, [{"idempotency-key", "depth-32"}]).status == 202
    await(fn -> SalixStore.Loops.acked?(id, "depth-32") end)
  end

  @tag :spinfoam
  @tag skip:
         if(SalixAgent.SpinfoamFixture.available?(),
           do: false,
           else: "spinfoam binary unavailable"
         )
  test "1000 x 0.5 array passes group-key, loop.send, historical pending replay, and webhook intact",
       ctx do
    alias SalixAgent.{AgentWorkspace, Fleet, InternalSessionStore, Loops, SpinfoamFixture}
    alias SalixAgent.Loops.Host
    {:ok, _} = Fleet.ensure_started(ctx.agent_id, create: false)
    :ok = Fleet.await_ownership_installed(ctx.agent_id)
    {:ok, _} = InternalSessionStore.prepare_commit(ctx.agent_id, ctx.session_id, [])

    elf = SpinfoamFixture.compile!(webhook_program())
    path = "/loops/measurements.elf"
    {:ok, write} = AgentWorkspace.prepare_write(ctx.agent_id, path, elf)
    {:ok, _} = AgentWorkspace.seed_operation(ctx.agent_id, "measurements-fixture", %{}, [write])

    {:ok, loop} =
      Loops.create(%{agent_id: ctx.agent_id, session_id: ctx.session_id, role: "worker"}, %{
        "path" => path
      })

    id = loop["loop_id"]
    await(fn -> is_binary(Host.object_for_loop(id)) end)
    {:ok, loop} = Loops.configure_webhook(ctx.agent_id, id, "enable")
    url = loop["webhook_url"]

    measurements = %{"series" => List.duplicate(0.5, 1_000)}

    # 1. Group-key HTTP ingress accepts intact.
    gk_res =
      req_as(ctx.key, :post, path(ctx.group_id, id),
        json: %{topic: "metrics", payload: measurements, event_id: "gk-1000-floats"}
      )

    assert gk_res.status == 202
    await(fn -> SalixStore.Loops.acked?(id, "gk-1000-floats") end)
    assert {:ok, rec1} = SalixStore.Loops.get(id)
    assert length(rec1["checkpoint"]["payload"]["series"]) == 1_000
    refute Map.has_key?(rec1["checkpoint"]["payload"], "_webhook")

    # 2. loop.send accepts intact.
    assert {:ok, %{"accepted" => true}} =
             Loops.send_event(ctx.agent_id, id, %{
               "event_id" => "send-1000-floats",
               "topic" => "metrics",
               "payload" => measurements
             })

    await(fn -> SalixStore.Loops.acked?(id, "send-1000-floats") end)
    assert {:ok, rec2} = SalixStore.Loops.get(id)
    assert length(rec2["checkpoint"]["payload"]["series"]) == 1_000

    # 3. Historical pending event replay delivers intact 1000 items to real guest without truncation.
    :ok = SalixAgent.Loops.Reconciler.release_loop(ctx.agent_id, id)
    {:ok, row} = SalixStore.Loops.get(id)

    assert {:ok, %{"accepted" => true}} =
             SalixStore.Loops.admit_event(
               row,
               %{
                 "event_id" => "hist-1000-floats",
                 "topic" => "metrics",
                 "payload" => measurements
               },
               SystemsClock.system_time(:millisecond),
               32,
               900_000
             )

    SalixAgent.Loops.Reconciler.adopt(ctx.agent_id)
    await(fn -> SalixStore.Loops.acked?(id, "hist-1000-floats") end)
    assert {:ok, rec3} = SalixStore.Loops.get(id)
    assert length(rec3["checkpoint"]["payload"]["series"]) == 1_000
    refute Map.has_key?(rec3["checkpoint"]["payload"], "_webhook")

    # 4. Webhook ingress also passes through intact without truncation.
    wh_res = webhook(url, measurements, [{"idempotency-key", "wh-1000-floats"}])
    assert wh_res.status == 202
    await(fn -> SalixStore.Loops.acked?(id, "wh-1000-floats") end)
    assert {:ok, rec4} = SalixStore.Loops.get(id)
    assert length(rec4["checkpoint"]["payload"]["series"]) == 1_000
    refute Map.has_key?(rec4["checkpoint"]["payload"], "_webhook")
  end

  defmodule FlakyPlacement do
    @behaviour SalixAgent.Placement

    def failed_calls, do: SystemsRuntime.PersistentTerm.get({__MODULE__, :failed_calls}, 0)

    @impl true
    def ensure_started(agent_id, opts) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :fail}, false) do
        true ->
          SystemsRuntime.PersistentTerm.put({__MODULE__, :failed_calls}, failed_calls() + 1)
          {:error, :unavailable}

        false ->
          SalixAgent.Fleet.ensure_started(agent_id, opts)
      end
    end

    @impl true
    def stop_existing(agent_id, opts), do: SalixAgent.Fleet.stop_existing(agent_id, opts)

    @impl true
    def run_on_owner(_agent_id, {module, function, args}, _timeout),
      do: apply(module, function, args)
  end

  @tag :spinfoam
  @tag skip:
         if(SalixAgent.SpinfoamFixture.available?(),
           do: false,
           else: "spinfoam binary unavailable"
         )
  test "same-key retry after failed remote wake starts the passivated owner and reaches guest ACK",
       ctx do
    alias SalixAgent.{AgentWorkspace, Fleet, InternalSessionStore, Loops, SpinfoamFixture}
    prev_placement = SystemsRuntime.get_env(:salix_agent, :placement)

    on_exit(fn ->
      restore_env(:salix_agent, :placement, prev_placement)
      SystemsRuntime.PersistentTerm.erase({FlakyPlacement, :fail})
      SystemsRuntime.PersistentTerm.erase({FlakyPlacement, :failed_calls})
    end)

    {:ok, _} = Fleet.ensure_started(ctx.agent_id, create: false)
    :ok = Fleet.await_ownership_installed(ctx.agent_id)
    {:ok, _} = InternalSessionStore.prepare_commit(ctx.agent_id, ctx.session_id, [])
    elf = SpinfoamFixture.compile!(webhook_program())
    path = "/loops/retry_wake.elf"
    {:ok, write} = AgentWorkspace.prepare_write(ctx.agent_id, path, elf)
    {:ok, _} = AgentWorkspace.seed_operation(ctx.agent_id, "retry-wake-fixture", %{}, [write])

    {:ok, loop} =
      Loops.create(%{agent_id: ctx.agent_id, session_id: ctx.session_id, role: "worker"}, %{
        "path" => path
      })

    id = loop["loop_id"]
    {:ok, loop} = Loops.configure_webhook(ctx.agent_id, id, "enable")
    url = loop["webhook_url"]

    # Passivate the owner and install a transiently failing placement.
    SalixAgent.TestSupport.stop_all_agents()
    assert SystemsRuntime.Registry.lookup(SalixAgent.Registry, ctx.agent_id) == []

    SystemsRuntime.PersistentTerm.put({FlakyPlacement, :failed_calls}, 0)
    SystemsRuntime.PersistentTerm.put({FlakyPlacement, :fail}, true)
    SystemsRuntime.put_env(:salix_agent, :placement, FlakyPlacement)

    # Passivated owner + placement transiently fails: event is admitted (202) and stays pending.
    first = webhook(url, %{"action" => "opened"}, [{"x-github-delivery", "gh-retry-wake-1"}])
    assert first.status == 202
    assert first.body["duplicate"] == false

    # Wait until the first wake task has actually failed and exited before recovering placement.
    await(fn ->
      FlakyPlacement.failed_calls() >= 1 and
        SystemsRuntime.TaskSupervisor.children(SalixAgent.Loops.OwnerWakeTaskSup) == []
    end)

    refute SalixStore.Loops.acked?(id, "gh-retry-wake-1")

    # Placement recovers: same-key retry is duplicate+pending, wakes owner and guest ACKs it.
    SystemsRuntime.PersistentTerm.put({FlakyPlacement, :fail}, false)
    retry = webhook(url, %{"action" => "opened"}, [{"x-github-delivery", "gh-retry-wake-1"}])
    assert retry.status == 202
    assert retry.body["duplicate"] == true
    await(fn -> SalixStore.Loops.acked?(id, "gh-retry-wake-1") end)
  end

  defmodule ComposioAPI do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, state) do
      {:ok, body, conn} = read_body(conn)
      conn = fetch_query_params(conn)
      args = if body == "", do: %{}, else: Jason.decode!(body)
      request = {conn.method, conn.request_path, conn.query_params, args}

      {status, response} =
        Agent.get_and_update(state, fn st ->
          st = Map.update!(st, :requests, &[request | &1])

          case {conn.method, conn.request_path} do
            {"GET", "/api/v3.1/webhook_subscriptions"} ->
              {{200, %{items: st.subscriptions}}, st}

            {method, "/api/v3.1/webhook_subscriptions" <> _} when method in ["POST", "PATCH"] ->
              sub = Map.put(args, "id", "wh_test")
              {{200, sub}, %{st | subscriptions: [sub]}}

            {"GET", "/api/v3/connected_accounts/" <> id} ->
              case Map.fetch(st.accounts, id) do
                {:ok, a} -> {{200, a}, st}
                :error -> {{404, %{}}, st}
              end

            {"POST", "/api/v3.1/trigger_instances/GMAIL_NEW_GMAIL_MESSAGE/upsert"} ->
              {{200, %{trigger_id: "ti_gmail"}}, st}

            {"GET", "/api/v3.1/trigger_instances/active"} ->
              {{200, %{items: st.triggers}}, st}

            {method, "/api/v3.1/trigger_instances/manage/" <> _}
            when method in ["PATCH", "DELETE"] ->
              {{200, %{status: "success"}}, st}

            {"POST", "/api/v3/tools/execute/GMAIL_FETCH_EMAILS"} ->
              {{200, %{successful: true, data: %{messages: [%{id: "mail-1"}]}}}, st}

            _ ->
              {{404, %{}}, st}
          end
        end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(response))
    end
  end

  defp composio_setup(ctx) do
    {:ok, state} =
      start_supervised(
        {Agent,
         fn ->
           %{
             subscriptions: [],
             requests: [],
             accounts: %{
               "ca_gmail" => %{
                 "id" => "ca_gmail",
                 "user_id" => ctx.group_id,
                 "status" => "ACTIVE"
               }
             },
             triggers: [
               %{
                 "id" => "ti_gmail",
                 "connected_account_id" => "ca_gmail",
                 "user_id" => ctx.group_id,
                 "trigger_name" => "GMAIL_NEW_GMAIL_MESSAGE"
               }
             ]
           }
         end}
      )

    base = SalixIM.TestSupport.BanditServer.serve_plug!(ComposioAPI, state)

    overrides = [
      {:salix_agent, :composio_store_mod, Salix.Bindings.AgentComposioStore},
      {:salix_agent, :oauth_store_mod, Salix.Bindings.AgentOAuthStore},
      {:salix_agent, :composio_client_mod, SalixStore.Composio},
      {:salix_web, :composio_client_mod, SalixStore.Composio},
      {:salix_store, :composio_base_url_override, base}
    ]

    for {app, key, value} <- overrides do
      old = SystemsRuntime.get_env(app, key)
      SystemsRuntime.put_env(app, key, value)
      on_exit(fn -> restore_env(app, key, old) end)
    end

    SalixStore.Repo.query!("DELETE FROM composio_settings")
    # Settings are not sandboxed. A default record left behind would send later
    # suites to the real provider with this fake key.
    on_exit(fn -> SalixStore.Repo.query!("DELETE FROM composio_settings") end)

    response =
      req_as(ctx.tenant_key, :put, "/v1/runtime/composio/settings", json: %{api_key: "ck_test"})

    assert response.status == 200
    response = req_as(ctx.tenant_key, :post, "/v1/runtime/composio/webhook", json: %{})
    assert response.status == 200, inspect(response.body)
    {state, response.body["webhook_url"]}
  end

  test "Composio account trigger reaches a compiled Loop and the Loop executes Gmail without a model",
       ctx do
    alias SalixAgent.{AgentWorkspace, Fleet, InternalSessionStore, Loops, SpinfoamFixture}
    alias SalixAgent.Loops.Host
    alias SalixAgent.Tools.ComposioTriggers
    {state, url} = composio_setup(ctx)
    {:ok, _} = Fleet.ensure_started(ctx.agent_id, create: false)
    :ok = Fleet.await_ownership_installed(ctx.agent_id)
    {:ok, _} = InternalSessionStore.prepare_commit(ctx.agent_id, ctx.session_id, [])

    program =
      String.replace(
        webhook_program(),
        "sf_handle args = sf_json_object();",
        ~S"""
        sf_handle request = sf_json_parse("{\"tool_slug\":\"GMAIL_FETCH_EMAILS\",\"connected_account_id\":\"ca_gmail\",\"arguments\":{\"max_results\":1}}", 112);
        if (request < 0) return 9;
        sf_handle result = sf_host_call("composio.execute", request, 10000);
        if (result < 0) return 10;
        sf_drop(result);
        sf_drop(request);
        sf_handle args = sf_json_object();
        """
      )

    # Use the exact JSON length in the C fixture.
    request_json =
      ~s({"tool_slug":"GMAIL_FETCH_EMAILS","connected_account_id":"ca_gmail","arguments":{"max_results":1}})

    program = String.replace(program, ", 112);", ", #{byte_size(request_json)});")
    elf = SpinfoamFixture.compile!(program)
    {:ok, write} = AgentWorkspace.prepare_write(ctx.agent_id, "/loops/gmail.elf", elf)
    {:ok, _} = AgentWorkspace.seed_operation(ctx.agent_id, "gmail-fixture", %{}, [write])
    tool_ctx = %{agent_id: ctx.agent_id, session_id: ctx.session_id, role: "worker"}
    {:ok, loop} = Loops.create(tool_ctx, %{"path" => "/loops/gmail.elf"})
    id = loop["loop_id"]
    await(fn -> is_binary(Host.object_for_loop(id)) end)

    ComposioTriggers.create(
      %{
        "loop_id" => id,
        "connected_account_id" => "ca_gmail",
        "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
        "trigger_config" => %{}
      },
      tool_ctx
    )

    payload = %{
      "id" => "evt_gmail_1",
      "type" => "composio.trigger.message",
      "metadata" => %{
        "trigger_id" => "ti_gmail",
        "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
        "user_id" => ctx.group_id,
        "connected_account_id" => "ca_gmail"
      },
      "data" => %{"message_id" => "mail-1", "subject" => "Incoming Gmail"}
    }

    assert webhook(url, payload).status == 202
    await(fn -> SalixStore.Loops.acked?(id, "evt_gmail_1") end)
    {:ok, row} = SalixStore.Loops.get(id)

    assert row["checkpoint"] == %{
             "event_id" => "evt_gmail_1",
             "topic" => "GMAIL_NEW_GMAIL_MESSAGE",
             "payload" => payload["data"]
           }

    assert webhook(url, payload).status == 202
    SystemsRuntime.Proc.sleep(100)
    calls = Agent.get(state, & &1.requests)

    assert Enum.count(
             calls,
             &match?({"POST", "/api/v3/tools/execute/GMAIL_FETCH_EMAILS", _, _}, &1)
           ) == 1

    assert Enum.any?(calls, fn
             {"POST", "/api/v3.1/trigger_instances/GMAIL_NEW_GMAIL_MESSAGE/upsert", _, body} ->
               body["user_id"] == ctx.group_id and body["connected_account_id"] == "ca_gmail"

             _ ->
               false
           end)

    ComposioTriggers.bind(%{"loop_id" => ctx.loop_id, "trigger_id" => "ti_gmail"}, tool_ctx)
    assert webhook(url, payload).status == 202
    ComposioTriggers.bind(%{"loop_id" => ctx.loop_id}, tool_ctx)
    {:ok, _} = Loops.pause(ctx.agent_id, id)
    assert webhook(url, Map.put(payload, "id", "paused")).body["subscribers"] == 0
    {:ok, _} = Loops.resume(ctx.agent_id, id)
    await(fn -> is_binary(Host.object_for_loop(id)) end)
    assert webhook(url, Map.put(payload, "id", "resumed")).status == 202
    await(fn -> SalixStore.Loops.acked?(id, "resumed") end)
    ComposioTriggers.bind(%{"loop_id" => id}, tool_ctx)
    assert webhook(url, Map.put(payload, "id", "unbound")).body["subscribers"] == 0
    {:ok, _} = Loops.pause(ctx.agent_id, id)
  end

  test "Composio registration preserves URLs, protects an existing destination and scopes administration",
       ctx do
    {state, url} = composio_setup(ctx)

    assert req_as(ctx.tenant_key, :post, "/v1/admin/composio/default-webhook", json: %{}).status ==
             401

    again = req_as(ctx.tenant_key, :post, "/v1/runtime/composio/webhook", json: %{})
    assert again.body["webhook_url"] == url
    view = req_as(ctx.tenant_key, :get, "/v1/runtime/composio/settings").body
    assert view["webhook_configured"]
    refute Map.has_key?(view, "webhook_secret")
    refute Map.has_key?(view, "webhook_url")

    Agent.update(
      state,
      &%{
        &1
        | subscriptions: [%{"id" => "wh_other", "webhook_url" => "https://other.example/events"}]
      }
    )

    denied = req_as(ctx.tenant_key, :post, "/v1/runtime/composio/webhook", json: %{})
    assert denied.status == 409

    assert Agent.get(state, &hd(&1.subscriptions)["webhook_url"]) ==
             "https://other.example/events"

    replaced =
      req_as(ctx.tenant_key, :post, "/v1/runtime/composio/webhook",
        json: %{replace_existing: true}
      )

    assert replaced.status == 200
    assert replaced.body["webhook_url"] == url
  end

  test "a default webhook cannot deliver into a tenant with its own Composio settings", ctx do
    composio_setup(ctx)

    assert req(:put, "/v1/admin/composio/default-settings", json: %{api_key: "ck_default"}).status ==
             200

    configured = req(:post, "/v1/admin/composio/default-webhook", json: %{replace_existing: true})
    assert configured.status == 200
    url = configured.body["webhook_url"]

    event = %{
      "id" => "default-event",
      "type" => "composio.trigger.message",
      "metadata" => %{
        "user_id" => ctx.group_id,
        "trigger_id" => "ti_gmail",
        "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
        "connected_account_id" => "ca_gmail"
      },
      "data" => %{}
    }

    assert webhook(url, event).status == 422
    assert req_as(ctx.tenant_key, :delete, "/v1/runtime/composio/settings").status == 200
    assert webhook(url, event).status == 202
  end

  test "a tenant sharing the deployment default Composio project gets 409 on tenant webhook configuration",
       ctx do
    composio_setup(ctx)

    assert req(:put, "/v1/admin/composio/default-settings", json: %{api_key: "ck_shared_default"}).status ==
             200

    assert req(:post, "/v1/admin/composio/default-webhook", json: %{replace_existing: true}).status ==
             200

    assert req_as(ctx.tenant_key, :put, "/v1/runtime/composio/settings",
             json: %{api_key: "ck_shared_default", base_url: ""}
           ).status == 200

    blocked =
      req_as(ctx.tenant_key, :post, "/v1/runtime/composio/webhook",
        json: %{replace_existing: true}
      )

    assert blocked.status == 409
    assert blocked.body["error"] == "shared_default_webhook"
  end

  test "Composio ingress rejects foreign accounts and revoked URLs, and bounds input", ctx do
    {state, url} = composio_setup(ctx)
    tool_ctx = %{agent_id: ctx.agent_id, session_id: ctx.session_id}
    alias SalixAgent.Tools.ComposioTriggers

    args = %{
      "loop_id" => ctx.loop_id,
      "connected_account_id" => "ca_gmail",
      "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE"
    }

    other =
      req_as(ctx.tenant_key, :post, "/v1/runtime/agents",
        json: %{group_id: ctx.group_id, name: "Other", role: "worker"}
      ).body

    assert_raise RuntimeError, ~r/not_found/, fn ->
      ComposioTriggers.create(args, %{tool_ctx | agent_id: other["agent_id"]})
    end

    Agent.update(state, &put_in(&1, [:accounts, "ca_gmail", "user_id"], "foreign"))
    assert_raise RuntimeError, ~r/not_found/, fn -> ComposioTriggers.create(args, tool_ctx) end

    assert_raise RuntimeError, ~r/not_found/, fn ->
      ComposioTriggers.manage(%{"trigger_id" => "ti_gmail", "action" => "delete"}, tool_ctx)
    end

    payload = %{
      "id" => "event",
      "type" => "composio.trigger.message",
      "metadata" => %{
        "user_id" => ctx.group_id,
        "trigger_id" => "ti_gmail",
        "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
        "connected_account_id" => "ca_gmail"
      },
      "data" => %{}
    }

    assert webhook(url, payload).status == 422
    Agent.update(state, &%{&1 | accounts: %{}})

    assert %{"status" => "delete"} =
             ComposioTriggers.manage(
               %{"trigger_id" => "ti_gmail", "action" => "delete"},
               tool_ctx
             )
             |> Jason.decode!()

    assert webhook(url, %{"data" => String.duplicate("x", 512 * 1024 + 1024)}).status == 413

    response =
      req_as(ctx.tenant_key, :post, "/v1/runtime/composio/webhook", json: %{rotate: true})

    assert response.status == 200
    assert webhook(url, payload).status == 404
    new_url = response.body["webhook_url"]
    req_as(ctx.tenant_key, :put, "/v1/runtime/composio/settings", json: %{api_key: "ck_replaced"})
    assert webhook(new_url, payload).status == 404
  end

  test "Composio > 16 KiB trigger payload returns 202 and compacts deterministically", ctx do
    alias SalixAgent.Loops.WebhookCompactor
    alias SalixAgent.Tools.ComposioTriggers
    {_state, url} = composio_setup(ctx)
    tool_ctx = %{agent_id: ctx.agent_id, session_id: ctx.session_id}

    ComposioTriggers.create(
      %{
        "loop_id" => ctx.loop_id,
        "connected_account_id" => "ca_gmail",
        "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
        "trigger_config" => %{}
      },
      tool_ctx
    )

    large_data = github_pr_webhook_payload(64_000)

    composio_event = %{
      "id" => "evt_composio_large_1",
      "type" => "composio.trigger.message",
      "metadata" => %{
        "trigger_id" => "ti_gmail",
        "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
        "user_id" => ctx.group_id,
        "connected_account_id" => "ca_gmail"
      },
      "data" => large_data
    }

    assert byte_size(Jason.encode!(composio_event)) > 64_000
    res = webhook(url, composio_event)
    assert res.status == 202
    assert res.body["subscribers"] == 1

    assert {:ok, row} = SalixStore.Loops.get(ctx.loop_id)
    stored = row["pending_events"]["evt_composio_large_1"]["payload"]
    assert byte_size(Jason.encode!(stored)) <= 12 * 1024
    assert WebhookCompactor.node_count(stored) <= 1_024
    assert stored["action"] == "opened"
    assert stored["number"] == 5432
    assert get_in(stored, ["repository", "full_name"]) == "AFK-surf/Cue"
    assert get_in(stored, ["_webhook", "truncated"]) == true
  end

  defp github_pr_webhook_payload(target_bytes) do
    noise_urls =
      for i <- 1..40, into: %{} do
        {"extra_#{i}_url", "https://api.github.com/repos/AFK-surf/Cue/resource/#{i}"}
      end

    repo =
      Map.merge(
        %{
          "id" => 123_456,
          "node_id" => "R_kgDOExample",
          "name" => "Cue",
          "full_name" => "AFK-surf/Cue",
          "html_url" => "https://github.com/AFK-surf/Cue",
          "permissions" => %{"admin" => true, "push" => true},
          "topics" => ["elixir", "salix"]
        },
        noise_urls
      )

    base_payload = %{
      "action" => "opened",
      "number" => 5432,
      "pull_request" => %{
        "id" => 998_877,
        "number" => 5432,
        "state" => "open",
        "title" => "feat(loops): compact large webhook payloads",
        "body" => "PR description",
        "draft" => false,
        "html_url" => "https://github.com/AFK-surf/Cue/pull/5432",
        "diff_url" => "https://github.com/AFK-surf/Cue/pull/5432.diff",
        "patch_url" => "https://github.com/AFK-surf/Cue/pull/5432.patch",
        "head" => %{
          "ref" => "feat/loops",
          "sha" => "0123456789abcdef0123456789abcdef01234567",
          "repo" => repo
        },
        "base" => %{
          "ref" => "main",
          "sha" => "fedcba9876543210fedcba9876543210fedcba98",
          "repo" => repo
        }
      },
      "repository" => repo,
      "sender" => %{
        "login" => "lin",
        "id" => 42,
        "avatar_url" => "https://avatars.githubusercontent.com/u/42"
      }
    }

    current = byte_size(Jason.encode!(base_payload))
    pad = max(target_bytes - current, 0)

    put_in(
      base_payload,
      ["pull_request", "body"],
      "PR description " <> String.duplicate("x", pad)
    )
  end

  defp github_pr_guest_program do
    """
    #include "spinfoam.h"
    SF_MAIN sf_i64 main(void) {
      for (;;) {
        sf_handle event = sf_event_next(60000);
        if (event == SF_TIMEOUT) continue;
        if (event < 0) return 1;

        sf_handle payload = sf_json_get(event, "payload");
        if (payload < 0) return 2;

        sf_handle action = sf_json_get(payload, "action");
        sf_handle number = sf_json_get(payload, "number");
        sf_handle repo = sf_json_get(payload, "repository");
        sf_handle full_name = sf_json_get(repo, "full_name");
        sf_handle pr = sf_json_get(payload, "pull_request");
        sf_handle head = sf_json_get(pr, "head");
        sf_handle sha = sf_json_get(head, "sha");
        sf_handle wh = sf_json_get(payload, "_webhook");
        sf_handle hdrs = sf_json_get(wh, "headers");
        sf_handle gh_event = sf_json_get(hdrs, "x-github-event");

        sf_handle summary = sf_json_object();
        sf_json_set(summary, "action", action);
        sf_json_set(summary, "number", number);
        sf_json_set(summary, "repo", full_name);
        sf_json_set(summary, "sha", sha);
        sf_json_set(summary, "gh_event", gh_event);

        sf_handle args = sf_json_object();
        sf_json_set(args, "state", summary);
        sf_handle saved = sf_host_call("loop.state.put", args, 10000);
        if (saved < 0) return 3;

        sf_drop(saved);
        sf_drop(args);
        sf_drop(summary);
        sf_drop(gh_event);
        sf_drop(hdrs);
        sf_drop(wh);
        sf_drop(sha);
        sf_drop(head);
        sf_drop(pr);
        sf_drop(full_name);
        sf_drop(repo);
        sf_drop(number);
        sf_drop(action);
        sf_drop(payload);

        sf_handle ack = sf_host_call("loop.ack", event, 10000);
        if (ack < 0) return 4;
        sf_drop(ack);
        sf_drop(event);
      }
    }
    """
  end

  defp webhook_program do
    """
    #include "spinfoam.h"
    SF_MAIN sf_i64 main(void) {
      for (;;) {
        sf_handle event = sf_event_next(60000);
        if (event == SF_TIMEOUT) continue;
        if (event < 0) return 1;
        sf_handle args = sf_json_object();
        sf_json_set(args, "state", event);
        sf_handle saved = sf_host_call("loop.state.put", args, 10000);
        if (saved < 0) return 2;
        sf_drop(saved);
        sf_drop(args);
        sf_handle ack = sf_host_call("loop.ack", event, 10000);
        if (ack < 0) return 3;
        sf_drop(ack);
        sf_drop(event);
      }
    }
    """
  end

  defp request_path(url) do
    uri = URI.parse(url)
    if uri.query, do: uri.path <> "?" <> uri.query, else: uri.path
  end

  defp webhook(url, body, headers \\ []),
    do:
      SalixWeb.TestSupport.EndpointClient.request!(:post, request_path(url),
        json: body,
        headers: headers
      )

  defp plug_webhook(url, body, headers) do
    conn =
      Plug.Test.conn(:post, URI.parse(url).path, Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    conn =
      Enum.reduce(headers, conn, fn {k, v}, acc ->
        %{acc | req_headers: acc.req_headers ++ [{String.downcase(k), v}]}
      end)

    SalixWeb.Router.call(conn, SalixWeb.Router.init([]))
  end

  defp await(check, attempts \\ 600) do
    budget_ms = attempts * 50
    do_await(check, budget_ms, budget_ms, 8, 1)
  end

  defp do_await(check, remaining_ms, budget_ms, yields_left, sleep_ms) do
    cond do
      check.() ->
        :ok

      remaining_ms <= 0 ->
        flunk("Loop did not converge within #{budget_ms}ms")

      yields_left > 0 ->
        :erlang.yield()
        do_await(check, remaining_ms, budget_ms, yields_left - 1, sleep_ms)

      true ->
        step = min(sleep_ms, remaining_ms)
        SystemsRuntime.Proc.sleep(step)
        do_await(check, remaining_ms - step, budget_ms, 0, min(sleep_ms * 2, 25))
    end
  end

  defp req(method, path, opts), do: req_as("test-token", method, path, opts)

  defp req_as(token, method, path, opts \\ []) do
    headers = [{"authorization", "Bearer " <> token}]
    SalixWeb.TestSupport.EndpointClient.request!(method, path, [headers: headers] ++ opts)
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
