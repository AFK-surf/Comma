defmodule CommaWeb.ProactiveLocalDocsTest do
  use ExUnit.Case, async: false

  alias CommaWeb.ProactiveLocalDocs

  @doc_input %{"name" => "README.md", "excerpt" => "TODO"}
  @draft %{title: "Next steps", markdown: "Update README.md before release"}

  defp redis_key(kind, root_key, evidence_rev, token) do
    binding = Jason.encode!([Atom.to_string(kind), root_key, evidence_rev, token])
    "comma:proactive:local_docs:v1:" <> SalixStore.Crypto.hex(binding)
  end

  defp manual_clock! do
    SystemsClock.manual(epoch: ~U[2026-12-19 10:00:00Z])
    on_exit(&SystemsClock.reset/0)
  end

  test "short excerpts do not discard a draft" do
    for excerpt <- ["TODO", " private words from the document "] do
      read = %{"local_docs" => [%{@doc_input | "excerpt" => excerpt}]}

      assert :ok =
               ProactiveLocalDocs.check_output(%{@draft | markdown: "Notes: " <> excerpt}, read)
    end
  end

  test "a file name in the title, root messages or edge messages can recur in the draft" do
    messages = [%{"text" => "Please update README.md."}]

    for discussion <- [
          %{"title" => "Changes to README.md"},
          %{"messages" => messages},
          %{"edges" => [%{}, %{"messages" => messages}]}
        ] do
      read = Map.put(discussion, "local_docs", [@doc_input])
      assert :ok = ProactiveLocalDocs.check_output(@draft, read)
    end
  end

  test "a file name in metadata alone still blocks the draft" do
    read = %{"local_docs" => [@doc_input], "messages" => [%{"id" => "README.md"}]}
    assert {:error, :local_document_echo} = ProactiveLocalDocs.check_output(@draft, read)
  end

  test "a trimmed 32-byte excerpt still blocks demo HTML even when the name is known" do
    excerpt = String.duplicate("字", 10) <> "ab"
    doc = %{@doc_input | "excerpt" => "  " <> excerpt <> "\n"}
    read = %{"local_docs" => [doc], "title" => "Update README.md"}

    draft = %{
      title: "Demo",
      markdown: "",
      artifact_kind: "demo",
      artifact_bytes: "<p>#{excerpt}</p>"
    }

    assert {:error, :local_document_echo} = ProactiveLocalDocs.check_output(draft, read)
  end

  test "stateless round-trip for stage/take and stage_writing/take_writing without any local server" do
    docs_base = %{"root_key" => "rk1:docs_roundtrip", "evidence_rev" => "rev_docs_1"}

    docs_read =
      Map.put(docs_base, "local_docs", [
        %{"name" => "spec.md", "excerpt" => "stateless handoff excerpt"}
      ])

    docs_args = ProactiveLocalDocs.stage(docs_base, docs_read)
    assert is_binary(docs_args["context_token"])
    refute Map.has_key?(docs_args, "local_docs")
    assert ProactiveLocalDocs.take(docs_base, docs_args) == docs_read

    writing_base = %{"root_key" => "rk1:writing_roundtrip", "evidence_rev" => "rev_writing_1"}

    writing_read = %{
      "anchor_type" => "desktop_note",
      "title" => "Launch Plan",
      "messages" => [%{"text" => "Drafting checkout redesign notes"}]
    }

    writing_args = ProactiveLocalDocs.stage_writing(writing_base, writing_read)
    assert is_binary(writing_args["context_token"])
    refute Map.has_key?(writing_args, "local_writing")
    assert {:ok, ^writing_read} = ProactiveLocalDocs.take_writing(writing_args)
  end

  test "stores only AEAD ciphertext in Redis with zero plaintext leakage" do
    title = "Confidential Launch Note"
    body = "top-secret-local-note-body-987654"
    filename = "internal-budget-2027.md"

    writing_base = %{"root_key" => "rk1:zero_plain_w", "evidence_rev" => "rev_zp_w"}

    writing_read = %{
      "anchor_type" => "desktop_note",
      "title" => title,
      "messages" => [%{"text" => body}]
    }

    writing_args = ProactiveLocalDocs.stage_writing(writing_base, writing_read)
    token = writing_args["context_token"]
    assert is_binary(token)

    key = redis_key(:writing, writing_base["root_key"], writing_base["evidence_rev"], token)
    assert {:ok, raw} = Redix.command(Comma.MiniApps.RateLimit.Redis, ["GET", key])
    assert is_binary(raw)
    assert String.starts_with?(raw, "v1.")
    refute String.contains?(raw, title)
    refute String.contains?(raw, body)
    refute String.contains?(key, writing_base["root_key"])
    refute String.contains?(key, writing_base["evidence_rev"])
    assert {:ok, ^writing_read} = ProactiveLocalDocs.take_writing(writing_args)

    docs_base = %{"root_key" => "rk1:zero_plain_d", "evidence_rev" => "rev_zp_d"}

    docs_read =
      Map.put(docs_base, "local_docs", [%{"name" => filename, "excerpt" => body}])

    docs_args = ProactiveLocalDocs.stage(docs_base, docs_read)

    dkey =
      redis_key(
        :docs,
        docs_base["root_key"],
        docs_base["evidence_rev"],
        docs_args["context_token"]
      )

    assert {:ok, draw} = Redix.command(Comma.MiniApps.RateLimit.Redis, ["GET", dkey])
    assert String.starts_with?(draw, "v1.")
    refute String.contains?(draw, filename)
    refute String.contains?(draw, body)
    assert ProactiveLocalDocs.take(docs_base, docs_args) == docs_read
  end

  test "single-use atomicity: second take returns error or original read" do
    writing_base = %{"root_key" => "rk1:one_use_w", "evidence_rev" => "rev_ou_w"}
    writing_read = %{"anchor_type" => "desktop_note", "title" => "One use"}
    writing_args = ProactiveLocalDocs.stage_writing(writing_base, writing_read)

    assert {:ok, ^writing_read} = ProactiveLocalDocs.take_writing(writing_args)
    assert :error = ProactiveLocalDocs.take_writing(writing_args)

    docs_base = %{"root_key" => "rk1:one_use_d", "evidence_rev" => "rev_ou_d"}
    docs_read = Map.put(docs_base, "local_docs", [@doc_input])
    docs_args = ProactiveLocalDocs.stage(docs_base, docs_read)

    assert ProactiveLocalDocs.take(docs_base, docs_args) == docs_read
    assert ProactiveLocalDocs.take(docs_base, docs_args) == docs_base
  end

  test "AAD binding and tamper resistance reject wrong root_key, evidence_rev, token, or modified ciphertext" do
    base = %{"root_key" => "rk1:aad_root", "evidence_rev" => "rev_aad_1"}
    writing = %{"anchor_type" => "desktop_note", "title" => "Bound note"}
    args = ProactiveLocalDocs.stage_writing(base, writing)

    assert :error = ProactiveLocalDocs.take_writing(%{args | "root_key" => "rk1:other_root"})
    assert :error = ProactiveLocalDocs.take_writing(%{args | "evidence_rev" => "rev_other"})
    assert :error = ProactiveLocalDocs.take_writing(%{args | "context_token" => "wrong-token"})

    # Original entry is still intact after mismatched lookups
    assert {:ok, ^writing} = ProactiveLocalDocs.take_writing(args)

    # Tampering any byte of ciphertext in Redis fails AEAD authentication
    args2 = ProactiveLocalDocs.stage_writing(base, writing)
    key = redis_key(:writing, base["root_key"], base["evidence_rev"], args2["context_token"])
    assert {:ok, "v1." <> encoded} = Redix.command(Comma.MiniApps.RateLimit.Redis, ["GET", key])
    {:ok, raw_bytes} = Base.url_decode64(encoded, padding: false)
    last_idx = byte_size(raw_bytes) - 1
    <<prefix::binary-size(^last_idx), last_byte>> = raw_bytes

    tampered =
      "v1." <> Base.url_encode64(prefix <> <<Bitwise.bxor(last_byte, 0xFF)>>, padding: false)

    assert {:ok, "OK"} =
             Redix.command(Comma.MiniApps.RateLimit.Redis, ["SET", key, tampered, "PX", "60000"])

    assert :error = ProactiveLocalDocs.take_writing(args2)
  end

  test "virtual clock TTL expiry invalidates staged docs and writing after 60s" do
    manual_clock!()

    docs_base = %{"root_key" => "rk1:ttl_docs", "evidence_rev" => "rev_ttl_1"}
    docs_read = Map.put(docs_base, "local_docs", [@doc_input])
    docs_args = ProactiveLocalDocs.stage(docs_base, docs_read)

    writing_base = %{"root_key" => "rk1:ttl_writing", "evidence_rev" => "rev_ttl_2"}
    writing_read = %{"anchor_type" => "desktop_note", "title" => "Expiring note"}
    writing_args = ProactiveLocalDocs.stage_writing(writing_base, writing_read)

    SystemsClock.advance(60_000)

    assert ProactiveLocalDocs.take(docs_base, docs_args) == docs_base
    assert :error = ProactiveLocalDocs.take_writing(writing_args)
  end

  test "fail-closed when Redis is unavailable or credential secret is missing" do
    base = %{"root_key" => "rk1:fail_closed", "evidence_rev" => "rev_fc_1"}
    writing = %{"anchor_type" => "desktop_note", "title" => "Secret note", "body" => "private"}

    prev_redis = SystemsRuntime.get_env(:comma_web, :proactive_local_docs_redis)

    on_exit(fn ->
      if is_nil(prev_redis) do
        SystemsRuntime.delete_env(:comma_web, :proactive_local_docs_redis)
      else
        SystemsRuntime.put_env(:comma_web, :proactive_local_docs_redis, prev_redis)
      end
    end)

    SystemsRuntime.put_env(:comma_web, :proactive_local_docs_redis, :nonexistent_redis)
    staged_no_redis = ProactiveLocalDocs.stage_writing(base, writing)
    assert staged_no_redis == base
    refute Map.has_key?(staged_no_redis, "context_token")
    assert :error = ProactiveLocalDocs.take_writing(Map.put(base, "context_token", "tok"))

    if is_nil(prev_redis) do
      SystemsRuntime.delete_env(:comma_web, :proactive_local_docs_redis)
    else
      SystemsRuntime.put_env(:comma_web, :proactive_local_docs_redis, prev_redis)
    end

    prev_secret = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)
    prev_auth = SystemsRuntime.get_env(:comma_core, :auth)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, prev_secret)
      SystemsRuntime.put_env(:comma_core, :auth, prev_auth)
    end)

    # Fallback: when only :comma_core :auth :secret is configured, AEAD round-trip still succeeds
    SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, nil)
    fallback_args = ProactiveLocalDocs.stage_writing(base, writing)
    assert is_binary(fallback_args["context_token"])
    assert {:ok, ^writing} = ProactiveLocalDocs.take_writing(fallback_args)

    # When both secrets are absent, stage/take fail closed
    SystemsRuntime.put_env(:comma_core, :auth, Keyword.delete(prev_auth || [], :secret))
    staged_no_secret = ProactiveLocalDocs.stage_writing(base, writing)
    assert staged_no_secret == base
    refute Map.has_key?(staged_no_secret, "context_token")
    assert :error = ProactiveLocalDocs.take_writing(Map.put(base, "context_token", "tok"))
  end

  test "stage_writing/3 supports 15-minute TTL and atomic pop_writing/1" do
    manual_clock!()
    base = %{"root_key" => "rk1:ondemand_ttl", "evidence_rev" => "rev_od_1"}

    read = %{
      "anchor_type" => "desktop_note",
      "title" => "On-demand Note",
      "messages" => [%{"text" => "Compare option A and option B for Q2 rollout."}]
    }

    args = ProactiveLocalDocs.stage_writing(base, read, ttl_ms: 900_000)
    assert is_binary(args["context_token"])

    # Still valid after 10 minutes (beyond default 60s TTL)
    SystemsClock.advance(600_000)
    assert {:ok, ^read} = ProactiveLocalDocs.pop_writing(args)
    # One-use atomic pop: second pop returns :error
    assert :error = ProactiveLocalDocs.pop_writing(args)

    # Expired after 15 minutes
    args2 = ProactiveLocalDocs.stage_writing(base, read, ttl_ms: 900_000)
    SystemsClock.advance(900_001)
    assert :error = ProactiveLocalDocs.pop_writing(args2)
  end

  test "stateless AEAD intent metadata and Redis NX flight lock work across pods without local state" do
    manual_clock!()
    owner = "usr_intent_1"
    ws = "wsp_intent_1"
    draft_id = "pdr_intent_test_1"
    meta = %{"id" => draft_id, "deliverable_format" => "comparison", "context_token" => "tok_1"}

    assert :ok = ProactiveLocalDocs.stage_intent(owner, ws, draft_id, meta, ttl_ms: 900_000)
    assert {:ok, ^meta} = ProactiveLocalDocs.get_intent(owner, ws, draft_id)
    # Cross-owner/cross-workspace lookup fails closed (:not_found)
    assert :not_found = ProactiveLocalDocs.get_intent("other_owner", ws, draft_id)

    # Single-flight Redis NX lock: second acquire gets :busy until release
    assert {:ok, token} = ProactiveLocalDocs.acquire_intent_flight(draft_id, owner, ws)
    assert :busy = ProactiveLocalDocs.acquire_intent_flight(draft_id, owner, ws)
    # Wrong token cannot release the lock
    assert :ok = ProactiveLocalDocs.release_intent_flight(draft_id, owner, ws, "wrong_token")
    assert :busy = ProactiveLocalDocs.acquire_intent_flight(draft_id, owner, ws)
    # Matching token releases the lock
    assert :ok = ProactiveLocalDocs.release_intent_flight(draft_id, owner, ws, token)
    assert {:ok, token2} = ProactiveLocalDocs.acquire_intent_flight(draft_id, owner, ws)
    assert :ok = ProactiveLocalDocs.release_intent_flight(draft_id, owner, ws, token2)

    # Expiry returns {:error, :draft_expired}
    SystemsClock.advance(900_001)
    assert {:error, :draft_expired} = ProactiveLocalDocs.get_intent(owner, ws, draft_id)
    assert :ok = ProactiveLocalDocs.delete_intent(owner, ws, draft_id)
    assert :not_found = ProactiveLocalDocs.get_intent(owner, ws, draft_id)
  end

  test "R2-E5: stage_writing and pop_writing honor explicit now_ms under clock skew" do
    manual_clock!()
    base = %{"root_key" => "rk1:clock_skew", "evidence_rev" => "rev_skew_1"}
    read = %{"anchor_type" => "desktop_note", "title" => "Skew Note", "messages" => []}
    port_now = SystemsClock.system_time(:millisecond) + 300_000

    # Stage with port_now (300s ahead of SystemsClock) and 60s TTL
    args = ProactiveLocalDocs.stage_writing(base, read, ttl_ms: 60_000, now_ms: port_now)
    assert is_binary(args["context_token"])

    # Reading at port_now + 30s succeeds; reading at port_now + 60_001 fails as expired
    assert {:ok, ^read} = ProactiveLocalDocs.pop_writing(args, now_ms: port_now + 30_000)

    args2 = ProactiveLocalDocs.stage_writing(base, read, ttl_ms: 60_000, now_ms: port_now)
    assert :error = ProactiveLocalDocs.pop_writing(args2, now_ms: port_now + 60_001)
  end
end
