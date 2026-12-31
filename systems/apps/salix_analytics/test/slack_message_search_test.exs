defmodule SalixAnalytics.SlackMessageSearchTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:slack_mirror_outbox]
  @moduletag :clickhouse
  alias SalixAnalytics.{
    SlackMessageSearch,
    SlackMessageSearchIndex,
    SlackMessageSearchIndexer,
    SlackSemanticIndex
  }

  alias SalixIM.{Provider, SlackMessageMirror}
  alias SalixIM.SlackMessageMirror.Row

  alias SalixStore.{
    AgentPGStore,
    CasRecord,
    Ids,
    Keys,
    Repo,
    SlackMirrorOutbox,
    SlackSearchCatalog,
    SlackSearchSources,
    SlackSearchFiles
  }

  @url System.get_env("SALIX_TEST_CLICKHOUSE_URL", "http://127.0.0.1:8123/")
  @ts 1_600_000_000_000_000

  defmodule Encoder do
    import Plug.Conn
    def init(state), do: state

    def call(conn, {state, owner}) do
      {:ok, body, conn} = read_body(conn)
      Agent.update(state, &[{conn.request_path, body} | &1])
      if conn.request_path != "/embed", do: raise("search attempted a provider call")

      case Jason.decode!(body)["text"] do
        "busy-query" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            429,
            Jason.encode!(%{"detail" => "embedding_busy", "debug" => "private-provider-detail"})
          )

        text ->
          if text == "held-query" do
            owner_ref = SystemsRuntime.Proc.monitor(owner)
            SystemsRuntime.Proc.send(owner, {:embedding_request, SystemsRuntime.Proc.self()})

            SystemsRuntime.Proc.receive do
              :complete_embedding ->
                SystemsRuntime.Proc.demonitor(owner_ref, [:flush])
                :ok

              {:DOWN, ^owner_ref, :process, ^owner, _} ->
                :ok
            end
          end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"embedding" => [1.0 | List.duplicate(0.0, 255)]}))
      end
    end
  end

  defmodule LongVideo do
    def extract(_scope, _file, _consumer, _opts) do
      {:ok,
       for n <- 1..500 do
         %{
           "text" => "video segment #{n}",
           "content_kind" => "video_segment",
           "page" => 0,
           "segment_start_ms" => n * 1000,
           "segment_end_ms" => n * 1000 + 1000,
           "embedding" => [1.0 | List.duplicate(0.0, 255)]
         }
       end}
    end
  end

  defmodule ChangedVideo do
    def extract(scope, file_id, consumer, opts) do
      :ok =
        SlackSearchFiles.observe(scope, %{
          "event" => %{"type" => "file_change", "file_id" => file_id}
        })

      LongVideo.extract(scope, file_id, consumer, opts)
    end
  end

  defmodule LargeDocument do
    def extract(_scope, _file, _consumer, _opts) do
      {:ok,
       for n <- 1..1024 do
         %{
           "text" => if(n == 1, do: "", else: "page #{n} " <> String.duplicate("📄", 390)),
           "content_kind" => if(n == 1, do: "image", else: "document_text"),
           "page" => div(n - 1, 3) + 1,
           "segment_start_ms" => 0,
           "segment_end_ms" => 0,
           "embedding" => [1.0 | List.duplicate(0.0, 255)]
         }
       end}
    end
  end

  defmodule VersionedAttachmentSource do
    def extract(_scope, file, _consumer, _opts) do
      file_id = if is_map(file), do: file["id"], else: file

      text =
        case file_id do
          "F_NEW" -> "new attachment manual alpha_v4_doc"
          "F_OLD" -> "stale attachment manual beta_v2_doc"
          other -> "other attachment #{inspect(other)}"
        end

      {:ok,
       [
         %{
           "text" => text,
           "content_kind" => "document",
           "page" => 1,
           "segment_start_ms" => 0,
           "segment_end_ms" => 0,
           "embedding" => List.duplicate(0.0, 256) |> List.replace_at(0, 1.0)
         }
       ]}
    end
  end

  defmodule ShortFile do
    def extract(scope, file, consumer, opts) do
      {:ok, units} = LongVideo.extract(scope, file, consumer, opts)
      {:ok, Enum.take(units, 1)}
    end
  end

  defmodule ReplacementVideo do
    def extract(scope, file, consumer, opts) do
      {:ok, [unit]} = ShortFile.extract(scope, file, consumer, opts)

      {:ok,
       [
         %{
           unit
           | "text" => "replacement clip",
             "embedding" => [0.0, 1.0 | List.duplicate(0.0, 254)]
         }
       ]}
    end
  end

  defmodule SlowReader do
    def active?, do: true

    def candidates(_, _, _) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.Proc.whereis(__MODULE__),
        {:search_waiting, SystemsRuntime.Proc.self()}
      )

      SystemsRuntime.Proc.sleep(:infinity)
    end
  end

  setup_all do
    level = Logger.level()
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: level) end)
    {:ok, _} = Application.ensure_all_started(:req)
    SalixStore.RepoTestSetup.ensure!()
    :ok
  end

  setup do
    Repo.query!("""
    DO $$
    BEGIN
      DELETE FROM slack_semantic.search_windows;
      DELETE FROM slack_semantic.search_components;
      DELETE FROM slack_semantic.search_sources;
      DELETE FROM slack_semantic.search_files;
      DELETE FROM slack_semantic.search_connects;
      DELETE FROM slack_semantic.search_channels;
      DELETE FROM slack_semantic.search_cursors;
    END $$;
    """)

    if is_nil(SystemsRuntime.Proc.whereis(SalixStore.S3.Fake)),
      do: start_supervised!(SalixStore.S3.Fake)

    database = "slack_message_search_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    sql!("CREATE DATABASE #{database}")

    Application.app_dir(:salix_analytics, "priv/clickhouse/migrations/*.sql")
    |> Path.wildcard()
    |> Enum.filter(&String.contains?(&1, "slack_"))
    |> Enum.sort()
    |> Enum.each(fn path ->
      path
      |> File.read!()
      |> String.replace("{{database}}", database)
      |> String.replace(~r/^\s*--.*$/m, "")
      |> String.split(";", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.each(&sql!/1)
    end)

    calls = start_supervised!({Agent, fn -> [] end})

    server =
      start_supervised!(
        {Bandit,
         plug: {Encoder, {calls, SystemsRuntime.Proc.self()}},
         ip: {127, 0, 0, 1},
         port: 0,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    settings = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_analytics, :clickhouse, [base_url: @url, database: database]},
      {:salix_analytics, :slack_semantic_search,
       [
         environment: "test",
         url: "http://127.0.0.1:#{port}/embed",
         client_id: "test",
         client_secret: "test"
       ]},
      {:salix_analytics, :slack_semantic_file_source, LongVideo},
      {:salix_im, :slack_message_search_reader, SlackMessageSearch},
      {:salix_im, :slack_message_mirror_mod, SalixAnalytics.SlackMirror},
      {:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api"},
      {:salix_agent, :im_provider_mod, Provider}
    ]

    previous =
      Enum.map(settings, fn {app, key, _} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    Enum.each(settings, fn {app, key, value} -> SystemsRuntime.put_env(app, key, value) end)

    # Use the production pool selection at the real HTTP boundary.
    {Finch, _} = http = Enum.find(SlackSemanticIndex.children(), &match?({Finch, _}, &1))
    start_supervised!(http)

    on_exit(fn ->
      sql!("DROP DATABASE IF EXISTS #{database}")

      Enum.each(previous, fn {app, key, value} ->
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end)
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    {:ok, _} =
      CasRecord.create(Keys.ctl_group(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "router_conversation_id" => Ids.new_conversation_id()
      })

    a = agent!(tenant, group)
    b = agent!(tenant, group)

    connect = %{
      "provider" => "slack",
      "tenant_id" => tenant,
      "group_id" => group,
      "connect_id" => Ids.new_connect_id(),
      "connect_generation" => "generation-1",
      "workspace_id" => "T123",
      "bot_token" => "test-token",
      "oauth_completed_at" => 1
    }

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group, connect["connect_id"]), connect)
    :ok = SlackSearchCatalog.remember_connects([connect])

    %{
      database: database,
      calls: calls,
      tenant: tenant,
      group: group,
      a: a,
      b: b,
      connect: connect
    }
  end

  test "four query requests can reach the GPU alongside two background transfers", _ctx do
    requests =
      SystemsRuntime.Task.async(fn ->
        1..6
        |> Task.async_stream(
          fn n -> SlackSemanticIndex.embed("held-query", background: n > 4) end,
          max_concurrency: 6,
          timeout: 4000
        )
        |> Enum.to_list()
      end)

    owners =
      for _ <- 1..6 do
        SystemsRuntime.Proc.receive do
          {:embedding_request, owner} -> owner
        end
      end

    Enum.each(owners, &send(&1, :complete_embedding))

    assert Enum.all?(
             SystemsRuntime.Task.await(requests, :infinity),
             &match?({:ok, {:ok, [_ | _]}}, &1)
           )
  end

  test "embedding busy remains actionable after tool result sanitization", ctx do
    call = %{
      id: "busy-query",
      name: "im_api.slack.semantic_search",
      args: %{"query" => "busy-query", "kind" => "image", "mode" => "semantic"}
    }

    [result] =
      SalixAgent.Tools.execute([call], %{agent_id: ctx.a, role: "worker", calls_prepared: true})

    assert result.error
    assert result.error_class == "search_busy"
    assert result.diagnostic_visibility == "user_reportable"
    assert result.public_summary == "Message search is busy; retry shortly."

    [visible] =
      SalixAgent.VisibleReplyPolicy.sanitize_context([Map.put(result, :role, "tool")])

    assert Jason.decode!(visible.content) == %{
             "status" => "error",
             "public_summary" => result.public_summary
           }

    refute visible.content =~ "private-provider-detail"

    assert {:error, :semantic_unavailable} =
             SlackSemanticIndex.embed("busy-query", background: true)
  end

  test "the actual tool searches retained history across channels for both group agents", ctx do
    for {channel, text, n} <- [{"C101", "部署 rollback 原因", 1}, {"C202", "旧频道部署记录", 2}] do
      write!(ctx, channel, @ts + n, text)
      assert :ok = SlackMessageSearchIndexer.text(scope(ctx, channel), @ts + n, 0)
    end

    for agent <- [ctx.a, ctx.b] do
      result =
        SalixAgent.Tools.ImRouter.call_dynamic_operation(
          "im_api.slack.semantic_search",
          %{"query" => "部署", "count" => 20},
          %{agent_id: agent, role: "worker"}
        )
        |> Jason.decode!()

      assert MapSet.new(result["messages"], & &1["channel"]) == MapSet.new(["C101", "C202"])
      assert result["coverage"]["oldest"] == "0.000000"
    end

    assert Enum.all?(Agent.get(ctx.calls, & &1), fn {path, _} -> path == "/embed" end)

    assert String.contains?(
             sql!("SHOW CREATE TABLE #{ctx.database}.slack_message_search_components"),
             "index_granularity = 2048"
           )
  end

  test "accepted edits and same-version late payloads hide stale excerpts", ctx do
    original = write!(ctx, "C101", @ts, "old deploy")
    :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, 0)
    assert {:ok, %{"messages" => [_]}} = search(ctx, %{"query" => "deploy", "mode" => "keyword"})

    edited = %{
      original
      | "text" => "new deploy",
        "payload" => Jason.encode!(%{"text" => "new deploy"})
    }

    assert :ok = SlackMirrorOutbox.append(edited, "message", ctx.connect)
    assert {:ok, %{"messages" => []}} = search(ctx, %{"query" => "deploy", "mode" => "keyword"})
    {:ok, entries} = SlackMirrorOutbox.claim(200, 60_000)
    entry = Enum.find(entries, &(&1.row["tenant_id"] == ctx.tenant))

    assert :ok =
             SlackMessageMirror.write_batch([Map.put(entry.row, "_mirror_outbox_id", entry.id)])

    assert :ok = SlackMirrorOutbox.delete([entry.id])
    :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, 0)

    assert {:ok, %{"messages" => [%{"text" => text}]}} =
             search(ctx, %{"query" => "deploy", "mode" => "keyword"})

    assert text =~ "new deploy"

    # A settled old request may still arrive. PG's epoch stays unchanged;
    # the actual payload-row identity must invalidate the new index.
    payload =
      Map.take(
        original,
        ~w(event_date tenant_id workspace_id channel_id message_ts_us version payload text body_text source_write_id)
      )

    sql!(
      "INSERT INTO #{ctx.database}.slack_message_payloads FORMAT JSONEachRow\n" <>
        Jason.encode!(payload)
    )

    assert {:ok, %{"messages" => []}} = search(ctx, %{"query" => "deploy", "mode" => "keyword"})
  end

  test "long text continues beyond 8000 characters and keyword reads do not call the encoder",
       ctx do
    body = String.duplicate("ordinary text ", 700) <> "TAIL_NEEDLE"
    write!(ctx, "C101", @ts, body)
    assert {:continue, next} = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, 0)
    assert :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, next)
    Agent.update(ctx.calls, fn _ -> [] end)

    assert {:ok, %{"messages" => [%{"text" => text}]}} =
             search(ctx, %{"query" => "tail_needle", "mode" => "keyword"})

    assert text =~ "TAIL_NEEDLE"
    assert Agent.get(ctx.calls, & &1) == []
  end

  test "one 500-unit video cannot occupy a message page and revocation applies to later pages",
       ctx do
    for n <- 1..41 do
      write!(ctx, "C101", @ts + n, "deploy #{n}")
      assert :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts + n, 0)
    end

    write!(ctx, "C101", @ts + 42, "video", [%{"id" => "F123"}])
    assert :ok = SlackMessageSearchIndexer.file(scope(ctx, "C101"), @ts + 42, "F123")

    assert {:ok, first} = search(ctx, %{"query" => "deploy", "mode" => "semantic", "count" => 20})
    assert length(first["messages"]) == 20
    assert Enum.count(first["messages"], &(&1["file_id"] == "F123")) == 1
    assert {:ok, second} = search(ctx, %{"cursor" => first["next_cursor"]})
    assert length(second["messages"]) == 20
    assert Enum.uniq_by(first["messages"] ++ second["messages"], & &1["ts"]) |> length() == 40

    {:ok, _} =
      CasRecord.update(
        Keys.ctl_im_connect(ctx.group, ctx.connect["connect_id"]),
        &Map.put(&1, "disabled_at", 1)
      )

    assert {:ok, %{"messages" => [], "next_cursor" => nil}} =
             search(ctx, %{"cursor" => second["next_cursor"]})
  end

  @tag :excerpt_memory
  test "an image page from large documents fits the existing search memory budget", ctx do
    SystemsRuntime.put_env(:salix_analytics, :slack_semantic_file_source, LargeDocument)

    for n <- 1..20 do
      file = "FLARGE#{n}"
      write!(ctx, "C101", @ts + n, "studio document", [%{"id" => file}])
      assert :ok = SlackMessageSearchIndexer.file(scope(ctx, "C101"), @ts + n, file)
    end

    assert {:ok, %{"messages" => hits}} =
             search(ctx, %{
               "query" => "studio",
               "kind" => "image",
               "mode" => "semantic",
               "count" => 20
             })

    assert length(hits) == 20
    assert MapSet.new(hits, & &1["file_id"]) == MapSet.new(1..20, &"FLARGE#{&1}")

    assert Enum.all?(
             hits,
             &(&1["content_kind"] == "image" and &1["page"] == 1 and &1["text"] == "")
           )
  end

  @tag :excerpt_selection
  test "component excerpts preserve requested unit sets and reject superseded builds", ctx do
    write!(ctx, "C101", @ts, "video", [%{"id" => "F123"}])
    s = scope(ctx, "C101")
    assert :ok = SlackMessageSearchIndexer.file(s, @ts, "F123")
    reader_scope = %{tenant_id: ctx.tenant, group_id: ctx.group}

    request = %{
      "query" => "video",
      "mode" => "semantic",
      "kind" => "video_segment",
      "oldest" => 0,
      "latest" => @ts + 1,
      "workspace" => "",
      "channel" => ""
    }

    assert {:ok, [candidate]} =
             SlackMessageSearch.candidates(reader_scope, [ctx.connect], request)

    requested = [
      Map.put(candidate, "unit", 500),
      candidate,
      candidate,
      Map.put(candidate, "unit", 0),
      Map.put(candidate, "unit", 501),
      Map.put(candidate, "build_id", SystemsRuntime.Proc.uuid())
    ]

    assert {:ok, excerpts} = SlackMessageSearchIndex.excerpts(reader_scope, requested)
    assert Enum.sort(Enum.map(excerpts, & &1["unit"])) == [1, 500]

    for row <- excerpts do
      assert row["text"] == "video segment #{row["unit"]}"
      assert row["segment_start_ms"] == row["unit"] * 1000
      assert row["segment_end_ms"] == (row["unit"] + 1) * 1000
      assert row["content_kind"] == "video_segment"
    end

    :ok =
      SlackSearchFiles.observe(s, %{"event" => %{"type" => "file_change", "file_id" => "F123"}})

    SystemsRuntime.put_env(:salix_analytics, :slack_semantic_file_source, ReplacementVideo)
    assert :ok = SlackMessageSearchIndexer.file(s, @ts, "F123")
    assert {:ok, []} = SlackMessageSearchIndex.excerpts(reader_scope, requested)
  end

  test "literal phrases span text slices, honor sender, and keep all source text searchable",
       ctx do
    phrase = String.duplicate("跨边界检索", 90)
    body = String.duplicate("前", 350) <> phrase <> String.duplicate("后", 1100)
    write!(ctx, "C101", @ts, body)
    assert :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, 0)

    assert {:ok, %{"messages" => [hit]}} =
             search(ctx, %{"query" => phrase, "mode" => "keyword", "sender" => "U123"})

    assert hit["text"] =~ phrase
    assert hit["match_start"] == 350
    assert hit["match_end"] == 800

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => phrase, "mode" => "hybrid", "sender" => "U999"})
  end

  test "credential and Triage generation changes preserve retained data; workspace and channel ownership do not",
       ctx do
    write!(ctx, "C101", @ts, "retained archive")
    :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, 0)
    key = Keys.ctl_im_connect(ctx.group, ctx.connect["connect_id"])

    {:ok, _} =
      CasRecord.update(key, fn c ->
        c |> Map.put("connect_generation", "generation-2") |> Map.delete("bot_token")
      end)

    assert {:ok, %{"messages" => [_]}} = search(ctx, %{"query" => "archive", "mode" => "keyword"})
    {:ok, _} = CasRecord.update(key, &Map.put(&1, "workspace_id", "TOTHER"))
    assert {:ok, %{"messages" => []}} = search(ctx, %{"query" => "archive", "mode" => "keyword"})
    {:ok, _} = CasRecord.update(key, &Map.put(&1, "workspace_id", "T123"))

    Repo.query!("DELETE FROM slack_semantic.search_channels WHERE tenant_id=$1 AND group_id=$2", [
      ctx.tenant,
      ctx.group
    ])

    assert {:ok, %{"messages" => []}} = search(ctx, %{"query" => "archive", "mode" => "keyword"})
  end

  test "group and tenant scope cannot be supplied by a caller or reused through another group's cursor",
       ctx do
    for n <- 1..3 do
      write!(ctx, "C101", @ts + n, "scope evidence #{n}")
      :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts + n, 0)
    end

    assert {:ok, first} = search(ctx, %{"query" => "evidence", "mode" => "keyword", "count" => 1})
    group = Ids.new_group_id(ctx.tenant)

    {:ok, _} =
      CasRecord.create(Keys.ctl_group(group), %{
        "tenant_id" => ctx.tenant,
        "group_id" => group,
        "router_conversation_id" => Ids.new_conversation_id()
      })

    other = %{ctx | a: agent!(ctx.tenant, group), group: group}

    assert {:ok, %{"messages" => []}} =
             search(other, %{"query" => "evidence", "mode" => "keyword"})

    assert {:error, _} = search(other, %{"cursor" => first["next_cursor"]})
    assert {:error, _} = search(other, %{"query" => "evidence", "group_id" => ctx.group})
  end

  test "known file changes fence in-flight extraction and deletion removes all stale media",
       ctx do
    write!(ctx, "C101", @ts, "attachment", [%{"id" => "F123"}])
    s = scope(ctx, "C101")
    :ok = SlackMessageSearchIndexer.file(s, @ts, "F123")

    assert {:ok, %{"messages" => [_]}} =
             search(ctx, %{"query" => "video segment", "mode" => "keyword"})

    :ok =
      SlackMessageMirror.observe(ctx.connect, %{
        "event" => %{"type" => "file_change", "file_id" => "F123"}
      })

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "video segment", "mode" => "keyword"})

    SystemsRuntime.put_env(:salix_analytics, :slack_semantic_file_source, ChangedVideo)
    assert {:error, :file_changed} = SlackMessageSearchIndexer.file(s, @ts, "F123")

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "video segment", "mode" => "keyword"})

    SystemsRuntime.put_env(:salix_analytics, :slack_semantic_file_source, LongVideo)
    assert :ok = SlackMessageSearchIndexer.file(s, @ts, "F123")

    assert {:ok, %{"messages" => [_]}} =
             search(ctx, %{"query" => "video segment", "mode" => "keyword"})

    :ok =
      SlackSearchFiles.observe(ctx.connect, %{
        "event" => %{"type" => "file_change", "file_id" => "F123"}
      })

    SystemsRuntime.put_env(:salix_analytics, :slack_semantic_file_source, ReplacementVideo)
    assert :ok = SlackMessageSearchIndexer.file(s, @ts, "F123")
    # The old packet has better vector similarity; it must be removed before
    # source ranking so that final publication filtering cannot hide this hit.
    assert {:ok, %{"messages" => [%{"text" => "replacement clip"}]}} =
             search(ctx, %{
               "query" => "video segment",
               "mode" => "semantic",
               "kind" => "video_segment"
             })

    :ok =
      SlackMessageMirror.observe(ctx.connect, %{
        "event" => %{"type" => "file_deleted", "file_id" => "F123"}
      })

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "video segment", "mode" => "keyword"})

    assert :ok = SlackMessageSearchIndexer.file(s, @ts, "F123")

    assert sql!(
             "SELECT sum(length(embeddings)) FROM #{ctx.database}.slack_message_search_components FINAL WHERE file_id='F123'"
           ) == "0\n"
  end

  test "legacy row initialization changes only zero identities and keeps history content intact",
       ctx do
    {:ok, row} =
      Row.from_history(
        ctx.connect,
        "C101",
        %{"ts" => ts(@ts), "text" => "legacy body", "user" => "U123"},
        @ts + 1
      )

    # Simulate an old binary, which never knows the new source ID column.
    assert :ok = SalixAnalytics.SlackMirror.record_batch([row])
    existing = write!(ctx, "C101", @ts + 1, "new writer body")
    assert {:ok, [source]} = SlackMessageSearchIndex.source(scope(ctx, "C101"), @ts)
    assert source["message_identity"] != "00000000-0000-0000-0000-000000000000"
    assert source["payload_identity"] != "00000000-0000-0000-0000-000000000000"
    assert source["source_text"] =~ "legacy body"
    assert source["source_version"] == row["version"]
    assert {:ok, [again]} = SlackMessageSearchIndex.source(scope(ctx, "C101"), @ts)
    assert again["message_identity"] == source["message_identity"]
    assert {:ok, [unchanged]} = SlackMessageSearchIndex.source(scope(ctx, "C101"), @ts + 1)
    assert unchanged["message_identity"] == existing["source_write_id"]
    :ok = SlackSearchCatalog.remember_channels(ctx.connect, ["C101"])
    assert :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, 0)

    assert {:ok, %{"messages" => [_]}} =
             search(ctx, %{"query" => "legacy body", "mode" => "keyword"})
  end

  test "history replay survives a writer crash without entering the live Triage stream", ctx do
    {:ok, row} =
      Row.from_history(
        ctx.connect,
        "C101",
        %{"ts" => ts(@ts), "text" => "durable history", "user" => "U123"},
        @ts + 1
      )

    {:ok, [frozen]} =
      SlackMirrorOutbox.admit_messages([Map.put(row, "_semantic_context", ctx.connect)])

    assert {:error, :source_pending} = SlackSearchSources.capture(scope(ctx, "C101"), @ts)
    assert {:ok, []} = SlackMirrorOutbox.claim(200, 60_000)
    assert :idle = SalixIM.SlackMessageMirror.OutboxDrainer.drain_once()
    assert {:ok, _} = SlackSearchSources.capture(scope(ctx, "C101"), @ts)
    assert sql!("SELECT count() FROM #{ctx.database}.slack_message_event_triggers") == "0\n"
    assert :ok = SlackMessageMirror.write_batch([frozen])
    assert {:ok, [source]} = SlackMessageSearchIndex.source(scope(ctx, "C101"), @ts)
    assert source["message_identity"] == frozen["source_write_id"]
    assert source["source_text"] =~ "durable history"
    assert :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts, 0)

    assert {:ok, %{"messages" => [_]}} =
             search(ctx, %{"query" => "durable history", "mode" => "keyword"})

    assert sql!("SELECT count() FROM #{ctx.database}.slack_message_event_triggers") == "0\n"

    assert String.contains?(
             sql!("SHOW CREATE TABLE #{ctx.database}.slack_messages"),
             "index_granularity = 8192"
           )
  end

  test "shared occurrences across two connects still produce one hit per source", ctx do
    other = Map.put(ctx.connect, "connect_id", Ids.new_connect_id())
    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(ctx.group, other["connect_id"]), other)
    :ok = SlackSearchCatalog.remember_connects([other])
    :ok = SlackSearchCatalog.remember_channels(other, ["C101"])

    for n <- 1..5 do
      write!(ctx, "C101", @ts + n, "shared occurrence #{n}")
      :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), @ts + n, 0)
      :ok = SlackMessageSearchIndexer.text(Map.put(other, "channel_id", "C101"), @ts + n, 0)
    end

    for mode <- ~w(keyword semantic hybrid) do
      assert {:ok, %{"messages" => hits}} =
               search(ctx, %{"query" => "shared", "mode" => mode, "count" => 20})

      assert length(hits) == 5
      assert length(Enum.uniq_by(hits, & &1["ts"])) == 5

      assert {:ok, %{"messages" => narrowed}} =
               Provider.call_api(ctx.a, "slack", "slack.message_search", %{
                 "connect_id" => other["connect_id"],
                 "params" => %{"query" => "shared", "mode" => mode, "count" => 20}
               })

      assert length(narrowed) == 5
      assert Enum.all?(narrowed, &(&1["connect_id"] == other["connect_id"]))
    end
  end

  test "a stalled dependency is cancelled within the whole search budget", ctx do
    # The 10 s search budget runs on a clock this test drives; it expires
    # once the search waits only for the stalled reader.
    SystemsClock.manual(drive: true, scope: ["Elixir.Salix"])
    on_exit(&SystemsClock.reset/0)
    Process.register(SystemsRuntime.Proc.self(), SlowReader)
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, SlowReader)
    started = SystemsClock.monotonic_time(:millisecond)
    assert {:error, message} = search(ctx, %{"query" => "timeout", "mode" => "keyword"})
    assert message =~ "timed out"
    assert SystemsClock.monotonic_time(:millisecond) - started == 10_000
    assert_received {:search_waiting, worker}
    refute SystemsRuntime.Proc.alive?(worker)
  end

  test "file refresh pages commit with jobs and a failed page cannot skip a reference", ctx do
    SystemsRuntime.put_env(:salix_analytics, :slack_semantic_file_source, ShortFile)

    for n <- 1..21 do
      write!(ctx, "C101", @ts + n, "file reference #{n}", [%{"id" => "FREFRESH"}])
      :ok = SlackMessageSearchIndexer.file(scope(ctx, "C101"), @ts + n, "FREFRESH")
    end

    :ok =
      SlackMessageMirror.observe(ctx.connect, %{
        "event" => %{"type" => "file_change", "file_id" => "FREFRESH"}
      })

    Repo.query!("DELETE FROM slack_semantic.oban_jobs")

    opts =
      SalixAnalytics.SlackSemanticQueue.oban_options()
      |> Keyword.put(:queues, [])
      |> Keyword.put(:plugins, [])

    start_supervised!({Oban, opts})
    enqueue = &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "file", true, &3)

    assert {:error, :page_interrupted} =
             SlackSearchFiles.reconcile_page(fn s, ts, f ->
               if ts == @ts + 2, do: {:error, :page_interrupted}, else: enqueue.(s, ts, f)
             end)

    assert [[0]] = Repo.query!("SELECT count(*) FROM slack_semantic.oban_jobs").rows
    assert {:ok, :advanced} = SlackSearchFiles.reconcile_page(enqueue)
    assert [[20]] = Repo.query!("SELECT count(*) FROM slack_semantic.oban_jobs").rows
    assert {:ok, :advanced} = SlackSearchFiles.reconcile_page(enqueue)

    assert [[21, 21]] =
             Repo.query!(
               "SELECT count(*), count(DISTINCT args->>'timestamp') FROM slack_semantic.oban_jobs"
             ).rows

    assert {:ok, :idle} = SlackSearchFiles.reconcile_page(enqueue)
  end

  test "editable file publication installs one durable refresh before its next publication",
       ctx do
    SystemsRuntime.put_env(:salix_analytics, :slack_semantic_file_source, ShortFile)
    write!(ctx, "C101", @ts, "editable attachment", [%{"id" => "FDUE", "editable" => true}])
    assert :ok = SlackMessageSearchIndexer.file(scope(ctx, "C101"), @ts, "FDUE")

    assert [[false, true]] =
             Repo.query!(
               "SELECT refresh_pending,refresh_due_at IS NOT NULL FROM slack_semantic.search_files WHERE file_id='FDUE'"
             ).rows

    Repo.query!(
      "UPDATE slack_semantic.search_files SET refresh_due_at=timezone('UTC',clock_timestamp())-interval '1 second' WHERE file_id='FDUE'"
    )

    start_supervised!(
      {Oban,
       SalixAnalytics.SlackSemanticQueue.oban_options()
       |> Keyword.merge(queues: [], plugins: [], testing: :manual)}
    )

    assert {:ok, :advanced} =
             SlackSearchFiles.reconcile_page(
               &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "file", true, &3)
             )

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM slack_semantic.oban_jobs WHERE args->>'file_id'='FDUE'"
             ).rows

    assert {:ok, :idle} =
             SlackSearchFiles.reconcile_page(
               &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "file", true, &3)
             )

    assert :ok = SlackMessageSearchIndexer.file(scope(ctx, "C101"), @ts, "FDUE")

    assert [[true]] =
             Repo.query!(
               "SELECT refresh_due_at IS NOT NULL FROM slack_semantic.search_files WHERE file_id='FDUE'"
             ).rows
  end

  test "stale attachment at pos 1 does not shadow edited message body at pos 8", ctx do
    write!(ctx, "C101", @ts, "old body", [%{"id" => "FSHADOW"}])
    s = scope(ctx, "C101")
    assert :ok = SlackMessageSearchIndexer.text(s, @ts, 0)
    assert :ok = SlackMessageSearchIndexer.file(s, @ts, "FSHADOW")

    # Edit message so its new body matches "video" at pos 8 while the old
    # attachment component row (at pos 1) still sits in components with the
    # previous message_identity / change_epoch.
    edited = %{
      "ts" => ts(@ts),
      "text" => "prefix video updated",
      "user" => "U123",
      "edited" => %{"ts" => ts(@ts + 50)},
      "files" => []
    }

    {:ok, row} = Row.from_history(ctx.connect, "C101", edited, @ts + 100)
    assert :ok = SlackMessageMirror.write_batch([Map.put(row, "_semantic_context", ctx.connect)])
    assert :ok = SlackMessageSearchIndexer.text(s, @ts, 0)

    assert {:ok, %{"messages" => [hit]}} =
             search(ctx, %{"query" => "video", "mode" => "keyword"})

    assert hit["ts"] == ts(@ts)
    assert hit["text"] =~ "prefix video updated"
    assert hit["content_kind"] == "message_text"
  end

  test "200+ deleted messages with matching attachments do not crowd out a valid message", ctx do
    s = scope(ctx, "C101")
    write!(ctx, "C101", @ts + 999, "valid video message")
    assert :ok = SlackMessageSearchIndexer.text(s, @ts + 999, 0)

    {stale_components, deleted_docs} =
      for n <- 1..220 do
        m_id = SystemsRuntime.Proc.uuid()
        p_id = SystemsRuntime.Proc.uuid()

        component = %{
          "event_date" => "2020-09-13",
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group,
          "connect_id" => ctx.connect["connect_id"],
          "connect_generation" => ctx.connect["connect_generation"],
          "workspace_id" => "T123",
          "channel_id" => "C101",
          "message_ts_us" => @ts + n,
          "message_ts" => ts(@ts + n),
          "thread_ts" => "",
          "actor_id" => "U123",
          "actor_kind" => "user",
          "component" => "file:FDEL#{n}",
          "change_epoch" => 1,
          "message_identity" => m_id,
          "payload_identity" => p_id,
          "source_version" => (@ts + n) * 2,
          "payload_version" => (@ts + n) * 2,
          "build_id" => SystemsRuntime.Proc.uuid(),
          "build_sequence" => 1,
          "file_id" => "FDEL#{n}",
          "file_epoch" => 1,
          "chunks" => ["video stale deleted #{n}"],
          "kinds" => ["video_segment"],
          "pages" => [0],
          "starts" => [0],
          "ends" => [1000],
          "embeddings" => [[1.0 | List.duplicate(0.0, 255)]]
        }

        doc = %{
          "event_date" => "2020-09-13",
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group,
          "connect_id" => ctx.connect["connect_id"],
          "connect_generation" => ctx.connect["connect_generation"],
          "workspace_id" => "T123",
          "channel_id" => "C101",
          "message_ts_us" => @ts + n,
          "message_ts" => ts(@ts + n),
          "thread_ts" => "",
          "actor_id" => "U123",
          "actor_kind" => "user",
          "change_epoch" => 1,
          "message_identity" => m_id,
          "payload_identity" => p_id,
          "source_version" => (@ts + n) * 2,
          "payload_version" => (@ts + n) * 2,
          "build_id" => SystemsRuntime.Proc.uuid(),
          "build_sequence" => 1,
          "deleted" => true,
          "search_text" => ""
        }

        {component, doc}
      end
      |> Enum.unzip()

    sql!(
      "INSERT INTO #{ctx.database}.slack_message_search_components FORMAT JSONEachRow\n" <>
        Enum.map_join(stale_components, "\n", &Jason.encode!/1)
    )

    sql!(
      "INSERT INTO #{ctx.database}.slack_message_search_documents FORMAT JSONEachRow\n" <>
        Enum.map_join(deleted_docs, "\n", &Jason.encode!/1)
    )

    assert {:ok, %{"messages" => [hit]}} =
             search(ctx, %{"query" => "video", "mode" => "keyword", "count" => 20})

    assert hit["ts"] == ts(@ts + 999)
    assert hit["text"] =~ "valid video message"
  end

  test "Unicode case-folding (Über) and Chinese keywords hit and idx_search_text_lower prunes granules",
       ctx do
    s = scope(ctx, "C101")
    write!(ctx, "C101", @ts + 1, "Deployment für überwachung und 中文索引验证")
    assert :ok = SlackMessageSearchIndexer.text(s, @ts + 1, 0)

    assert {:ok, %{"messages" => [uni_hit]}} =
             search(ctx, %{"query" => "Überwachung", "mode" => "keyword"})

    assert uni_hit["ts"] == ts(@ts + 1)

    assert {:ok, %{"messages" => [zh_hit]}} =
             search(ctx, %{"query" => "中文索引验证", "mode" => "keyword"})

    assert zh_hit["ts"] == ts(@ts + 1)

    sql!("SYSTEM STOP MERGES #{ctx.database}.slack_message_search_documents")

    for {event_date, idx, text} <- [
          {"2026-07-01", 1, "filler july document"},
          {"2026-08-01", 2, "UniqueDocNeedle Überwachung 中文文档针"},
          {"2026-09-01", 3, "filler september document"}
        ] do
      row = %{
        "event_date" => event_date,
        "tenant_id" => ctx.tenant,
        "group_id" => ctx.group,
        "connect_id" => ctx.connect["connect_id"],
        "connect_generation" => "generation-1",
        "workspace_id" => "T123",
        "channel_id" => "C101",
        "message_ts_us" => 1_700_000_000_000_000 + idx,
        "message_ts" => "1700000000.00000#{idx}",
        "thread_ts" => "",
        "actor_id" => "U123",
        "actor_kind" => "user",
        "change_epoch" => 1,
        "message_identity" => "m-id",
        "payload_identity" => "p-id",
        "source_version" => 1,
        "payload_version" => 1,
        "build_id" => SystemsRuntime.Proc.uuid(),
        "build_sequence" => 1,
        "deleted" => false,
        "search_text" => text
      }

      sql!(
        "INSERT INTO #{ctx.database}.slack_message_search_documents FORMAT JSONEachRow\n" <>
          Jason.encode!(row)
      )
    end

    for needle <- ["%uniquedocneedle%", "%überwachung%", "%中文文档针%"] do
      explain =
        sql!("""
        EXPLAIN indexes = 1
        SELECT message_ts_us
        FROM #{ctx.database}.slack_message_search_documents FINAL
        PREWHERE tenant_id = '#{ctx.tenant}' AND group_id = '#{ctx.group}'
        WHERE NOT deleted AND lowerUTF8(search_text) LIKE '#{needle}'
        SETTINGS do_not_merge_across_partitions_select_final = 1, use_skip_indexes_if_final = 1
        """)

      assert explain =~ "idx_search_text_lower"

      assert [_, kept, total] =
               Regex.run(~r/Name: idx_search_text_lower[\s\S]*?Granules: (\d+)\/(\d+)/, explain)

      assert String.to_integer(kept) < String.to_integer(total)
    end
  end

  test "migration 20261231000001 invalidates directly pre-seeded stale lexical/semantic slices, rebuilds via V2 pipeline, and reaches fixed point on higher-version same payload",
       ctx do
    legacy_ts = @ts + 700
    higher_ts = @ts + 701
    source_version = legacy_ts * 2

    m_uuid = SystemsRuntime.Proc.uuid()
    p_uuid = SystemsRuntime.Proc.uuid()

    rich_payload =
      Jason.encode!(%{
        "type" => "message",
        "text" => "Deploy",
        "blocks" => [
          %{
            "type" => "rich_text",
            "elements" => [
              %{
                "type" => "rich_text_section",
                "elements" => [%{"type" => "text", "text" => "发布清单"}]
              }
            ]
          }
        ]
      })

    # Pre-migration row: main has "old writer text" while same-version side table
    # has "Deploy" and rich_text("发布清单").
    main_row = %{
      "event_date" => "2020-09-13",
      "tenant_id" => ctx.tenant,
      "workspace_id" => "T123",
      "channel_id" => "C101",
      "message_ts_us" => legacy_ts,
      "message_ts" => ts(legacy_ts),
      "thread_ts" => "",
      "version" => source_version,
      "deleted" => false,
      "actor_kind" => "user",
      "actor_id" => "U123",
      "actor_label" => "Alice",
      "subtype" => "",
      "text" => "old writer text",
      "body_text" => "",
      "blocks" => "",
      "payload" => "",
      "observed_ts_us" => legacy_ts,
      "files" => "[]",
      "file_count" => 0,
      "reply_count" => 0,
      "edited_ts" => "",
      "ingest_source" => "history",
      "source_write_id" => m_uuid
    }

    side_row = %{
      "event_date" => "2020-09-13",
      "tenant_id" => ctx.tenant,
      "workspace_id" => "T123",
      "channel_id" => "C101",
      "message_ts_us" => legacy_ts,
      "version" => source_version,
      "text" => "Deploy",
      "body_text" => "",
      "blocks" => "",
      "payload" => rich_payload,
      "files" => "[]",
      "source_write_id" => p_uuid
    }

    # P2-1: higher-version side table (v4) with identical payload to main (v2).
    hv_m_uuid = SystemsRuntime.Proc.uuid()
    hv_p_uuid = SystemsRuntime.Proc.uuid()

    hv_main =
      Map.merge(main_row, %{
        "message_ts_us" => higher_ts,
        "message_ts" => ts(higher_ts),
        "version" => 2,
        "text" => "Deploy",
        "payload" => rich_payload,
        "observed_ts_us" => higher_ts,
        "source_write_id" => hv_m_uuid
      })

    hv_side =
      Map.merge(side_row, %{
        "message_ts_us" => higher_ts,
        "version" => 4,
        "source_write_id" => hv_p_uuid
      })

    sql!(
      "INSERT INTO #{ctx.database}.slack_messages FORMAT JSONEachRow\n" <>
        Enum.map_join([main_row, hv_main], "\n", &Jason.encode!/1)
    )

    sql!(
      "INSERT INTO #{ctx.database}.slack_message_payloads FORMAT JSONEachRow\n" <>
        Enum.map_join([side_row, hv_side], "\n", &Jason.encode!/1)
    )

    # Directly seed pre-migration ClickHouse documents/components and PG published
    # components (without calling the new indexer).
    seed_published_slice!(
      ctx,
      ctx.connect,
      "C101",
      legacy_ts,
      source_version,
      source_version,
      m_uuid,
      p_uuid,
      "Deploy\n"
    )

    seed_published_slice!(
      ctx,
      ctx.connect,
      "C101",
      higher_ts,
      2,
      4,
      hv_m_uuid,
      hv_p_uuid,
      "Deploy\n"
    )

    assert {:ok, %{"messages" => pre_kw}} =
             search(ctx, %{"query" => "Deploy", "mode" => "keyword"})

    assert Enum.map(pre_kw, & &1["ts"]) |> Enum.sort() ==
             Enum.sort([ts(legacy_ts), ts(higher_ts)])

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "发布清单", "mode" => "keyword"})

    Agent.update(ctx.calls, fn _ -> [] end)

    run_backfill = fn ->
      :salix_analytics
      |> Application.app_dir("priv/clickhouse/migrations")
      |> Path.join("20261231000001_slack_search_indexes_and_backfill.sql")
      |> File.read!()
      |> String.replace("{{database}}", ctx.database)
      |> String.split("\n")
      |> Enum.reject(&(&1 |> String.trim_leading() |> String.starts_with?("--")))
      |> Enum.join("\n")
      |> String.split(";")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.each(&sql!/1)
    end

    # 1. Run 20261231000001 verbatim: rotating source_write_id immediately
    # invalidates stale lexical & text:0 publications before reconciliation runs.
    run_backfill.()

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "Deploy", "mode" => "semantic"})

    Agent.update(ctx.calls, fn _ -> [] end)

    # 2. Drive the real V2 reconciliation -> dispatch_page -> Oban SlackSemanticJob pipeline.
    Repo.query!("DELETE FROM slack_semantic.oban_jobs")

    start_supervised!(
      {Oban,
       SalixAnalytics.SlackSemanticQueue.oban_options()
       |> Keyword.merge(queues: [], plugins: [], testing: :manual)}
    )

    assert :ok = SlackMessageSearchIndex.reconcile_stale_sources()

    assert {:ok, :advanced} =
             SlackSearchSources.dispatch_page(
               &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "text", &3)
             )

    assert {:ok, :advanced} =
             SlackSearchSources.dispatch_page(
               &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "text", &3)
             )

    queue_pid = start_supervised!(SalixAnalytics.SlackSemanticQueue)
    _ = :sys.get_state(queue_pid)

    assert %{success: 2, failure: 0} =
             Oban.drain_queue(SalixAnalytics.SlackSemanticQueue.Oban, queue: :semantic_text)

    # 3. Verify encoder received full "Deploy\n发布清单", text:0 component chunks
    # updated, and all 3 search modes return full content while old text is gone.
    embed_texts =
      ctx.calls
      |> Agent.get(& &1)
      |> Enum.filter(fn {path, _} -> path == "/embed" end)
      |> Enum.map(fn {_, body} -> Jason.decode!(body)["text"] end)

    assert "Deploy\n发布清单" in embed_texts

    %{"chunks" => chunks} =
      sql!(
        "SELECT chunks FROM #{ctx.database}.slack_message_search_components FINAL WHERE tenant_id = '#{ctx.tenant}' AND message_ts_us = #{legacy_ts} AND component = 'text:0' FORMAT JSONEachRow"
      )
      |> String.trim()
      |> Jason.decode!()

    assert chunks == ["Deploy\n发布清单"]

    for mode <- ~w(keyword semantic hybrid), query <- ["Deploy", "发布清单"] do
      assert {:ok, %{"messages" => hits}} =
               search(ctx, %{"query" => query, "mode" => mode})

      assert Enum.map(hits, & &1["ts"]) |> Enum.sort() ==
               Enum.sort([ts(legacy_ts), ts(higher_ts)])

      if mode == "semantic" do
        assert Enum.all?(hits, &(&1["text"] =~ "Deploy" and &1["text"] =~ "发布清单"))
      end
    end

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "old writer text", "mode" => "keyword"})

    # Record (version, source_write_id) for higher_ts on both tables after run 1.
    hv_m_after1 =
      sql!(
        "SELECT version, toString(source_write_id) AS swid FROM #{ctx.database}.slack_messages FINAL WHERE tenant_id = '#{ctx.tenant}' AND message_ts_us = #{higher_ts} FORMAT JSONEachRow"
      )
      |> String.trim()
      |> Jason.decode!()

    hv_p_after1 =
      sql!(
        "SELECT version, toString(source_write_id) AS swid FROM #{ctx.database}.slack_message_payloads FINAL WHERE tenant_id = '#{ctx.tenant}' AND message_ts_us = #{higher_ts} FORMAT JSONEachRow"
      )
      |> String.trim()
      |> Jason.decode!()

    assert hv_m_after1["version"] == 4
    assert hv_p_after1["version"] == 4

    # 4. Run 2 (P2-1 fixed point): re-running migration + reconcile produces
    # zero version/UUID drift, zero new Oban jobs, and zero encoder calls.
    Agent.update(ctx.calls, fn _ -> [] end)
    run_backfill.()
    assert :ok = SlackMessageSearchIndex.reconcile_stale_sources()

    assert {:ok, :idle} =
             SlackSearchSources.dispatch_page(
               &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "text", &3)
             )

    assert Agent.get(ctx.calls, & &1) == []

    hv_m_after2 =
      sql!(
        "SELECT version, toString(source_write_id) AS swid FROM #{ctx.database}.slack_messages FINAL WHERE tenant_id = '#{ctx.tenant}' AND message_ts_us = #{higher_ts} FORMAT JSONEachRow"
      )
      |> String.trim()
      |> Jason.decode!()

    hv_p_after2 =
      sql!(
        "SELECT version, toString(source_write_id) AS swid FROM #{ctx.database}.slack_message_payloads FINAL WHERE tenant_id = '#{ctx.tenant}' AND message_ts_us = #{higher_ts} FORMAT JSONEachRow"
      )
      |> String.trim()
      |> Jason.decode!()

    assert hv_m_after2 == hv_m_after1
    assert hv_p_after2 == hv_p_after1
  end

  test "stale lower-version side-table payload_identity invalidates old slices immediately and rebuilds via both manual indexer and automatic V2 pipeline",
       ctx do
    ts_manual = @ts + 720
    ts_auto = @ts + 721

    for {msg_ts, m_uuid, p_uuid} <- [
          {ts_manual, SystemsRuntime.Proc.uuid(), SystemsRuntime.Proc.uuid()},
          {ts_auto, SystemsRuntime.Proc.uuid(), SystemsRuntime.Proc.uuid()}
        ] do
      main_row = %{
        "event_date" => "2020-09-13",
        "tenant_id" => ctx.tenant,
        "workspace_id" => "T123",
        "channel_id" => "C101",
        "message_ts_us" => msg_ts,
        "message_ts" => ts(msg_ts),
        "thread_ts" => "",
        "version" => 4,
        "deleted" => false,
        "actor_kind" => "user",
        "actor_id" => "U123",
        "actor_label" => "Alice",
        "subtype" => "",
        "text" => "New",
        "body_text" => "",
        "blocks" => "",
        "payload" => Jason.encode!(%{"type" => "message", "text" => "New"}),
        "observed_ts_us" => msg_ts,
        "files" => "[]",
        "file_count" => 0,
        "reply_count" => 0,
        "edited_ts" => "",
        "ingest_source" => "history",
        "source_write_id" => m_uuid
      }

      stale_side = %{
        "event_date" => "2020-09-13",
        "tenant_id" => ctx.tenant,
        "workspace_id" => "T123",
        "channel_id" => "C101",
        "message_ts_us" => msg_ts,
        "version" => 2,
        "text" => "Old",
        "body_text" => "",
        "blocks" => "",
        "payload" => Jason.encode!(%{"type" => "message", "text" => "Old"}),
        "files" => "[]",
        "source_write_id" => p_uuid
      }

      sql!(
        "INSERT INTO #{ctx.database}.slack_messages FORMAT JSONEachRow\n" <>
          Jason.encode!(main_row)
      )

      sql!(
        "INSERT INTO #{ctx.database}.slack_message_payloads FORMAT JSONEachRow\n" <>
          Jason.encode!(stale_side)
      )

      # Pre-seed stale legacy publication bound to (m_uuid, p_uuid) with "Old\n".
      seed_published_slice!(ctx, ctx.connect, "C101", msg_ts, 4, 2, m_uuid, p_uuid, "Old\n")
    end

    # 1. Before rebuild, all 3 modes immediately hide "Old" because p(v2) < m(v4) -> payload_identity="absent".
    for mode <- ~w(keyword semantic hybrid) do
      assert {:ok, %{"messages" => []}} =
               search(ctx, %{"query" => "Old", "mode" => mode})
    end

    # 2. Manual indexer call on ts_manual must NOT reuse "Old" slice; it rebuilds and publishes "New".
    assert :ok = SlackMessageSearchIndexer.text(scope(ctx, "C101"), ts_manual, 0)

    for mode <- ~w(keyword semantic hybrid) do
      assert {:ok, %{"messages" => [hit]}} =
               search(ctx, %{"query" => "New", "mode" => mode})

      assert hit["ts"] == ts(ts_manual)
      assert hit["text"] =~ "New"
    end

    # 3. Automatic V2 pipeline (SlackSemanticIndexer + SlackSemanticQueue + Oban) discovers
    # and rebuilds ts_auto without manual indexer invocation.
    Repo.query!("DELETE FROM slack_semantic.oban_jobs")

    start_supervised!(
      {Oban,
       SalixAnalytics.SlackSemanticQueue.oban_options()
       |> Keyword.merge(queues: [], plugins: [], testing: :manual)}
    )

    indexer_pid =
      start_supervised!(
        {SalixAnalytics.SlackSemanticIndexer,
         name: :"p11_auto_indexer_#{SystemsRuntime.Proc.unique_integer([:positive])}",
         start_delay_ms: 60_000,
         reconcile_delay_ms: 60_000,
         reconcile_step_ms: 10,
         reconcile_rescan_ms: 60_000}
      )

    send(indexer_pid, :reconcile_sources)
    _ = :sys.get_state(indexer_pid)

    assert {:ok, :advanced} =
             SlackSearchSources.dispatch_page(
               &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "text", &3)
             )

    queue_pid = start_supervised!(SalixAnalytics.SlackSemanticQueue)
    send(queue_pid, :refresh)
    _ = :sys.get_state(queue_pid)

    assert %{success: 1, failure: 0} =
             Oban.drain_queue(SalixAnalytics.SlackSemanticQueue.Oban, queue: :semantic_text)

    for mode <- ~w(keyword semantic hybrid) do
      assert {:ok, %{"messages" => hits}} =
               search(ctx, %{"query" => "New", "mode" => mode})

      assert Enum.map(hits, & &1["ts"]) |> Enum.sort() ==
               Enum.sort([ts(ts_manual), ts(ts_auto)])

      assert Enum.all?(hits, &(&1["text"] =~ "New" and not (&1["text"] =~ "Old")))
    end

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "Old", "mode" => "keyword"})
  end

  test "SlackSemanticIndexer scans multi-tenant multi-page drift without blocking queue and catches late publishes on rescan",
       ctx do
    SystemsClock.manual(scope: ["Elixir.Salix"])
    on_exit(&SystemsClock.reset/0)

    # Create a second tenant + group + connect so 5 drifted sources span 2 tenants (> page_size 2).
    tenant2 = Ids.new_tenant_id()
    group2 = Ids.new_group_id(tenant2)

    {:ok, _} =
      CasRecord.create(Keys.ctl_group(group2), %{
        "tenant_id" => tenant2,
        "group_id" => group2,
        "router_conversation_id" => Ids.new_conversation_id()
      })

    connect2 = %{
      "provider" => "slack",
      "tenant_id" => tenant2,
      "group_id" => group2,
      "connect_id" => Ids.new_connect_id(),
      "connect_generation" => "generation-1",
      "workspace_id" => "T456",
      "bot_token" => "test-token",
      "oauth_completed_at" => 1
    }

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group2, connect2["connect_id"]), connect2)
    :ok = SlackSearchCatalog.remember_connects([connect2])

    specs = [
      {ctx.tenant, ctx.connect, "T123", @ts + 740, "fresh-t1-a"},
      {ctx.tenant, ctx.connect, "T123", @ts + 741, "fresh-t1-b"},
      {tenant2, connect2, "T456", @ts + 742, "fresh-t2-a"},
      {tenant2, connect2, "T456", @ts + 743, "fresh-t2-b"},
      {tenant2, connect2, "T456", @ts + 744, "fresh-t2-c"}
    ]

    for {tenant_id, conn_map, ws_id, msg_ts, fresh_text} <- specs do
      fresh_uuid = SystemsRuntime.Proc.uuid()
      stale_uuid = SystemsRuntime.Proc.uuid()

      row = %{
        "event_date" => "2020-09-13",
        "tenant_id" => tenant_id,
        "workspace_id" => ws_id,
        "channel_id" => "C101",
        "message_ts_us" => msg_ts,
        "message_ts" => ts(msg_ts),
        "thread_ts" => "",
        "version" => 10,
        "deleted" => false,
        "actor_kind" => "user",
        "actor_id" => "U123",
        "actor_label" => "Alice",
        "subtype" => "",
        "text" => fresh_text,
        "body_text" => "",
        "blocks" => "",
        "payload" => Jason.encode!(%{"type" => "message", "text" => fresh_text}),
        "observed_ts_us" => msg_ts,
        "files" => "[]",
        "file_count" => 0,
        "reply_count" => 0,
        "edited_ts" => "",
        "ingest_source" => "history",
        "source_write_id" => fresh_uuid
      }

      sql!(
        "INSERT INTO #{ctx.database}.slack_messages FORMAT JSONEachRow\n" <>
          Jason.encode!(row)
      )

      seed_published_slice!(
        ctx,
        conn_map,
        "C101",
        msg_ts,
        10,
        0,
        stale_uuid,
        "absent",
        "stale-before-scan\n"
      )
    end

    Repo.query!("DELETE FROM slack_semantic.oban_jobs")

    start_supervised!(
      {Oban,
       SalixAnalytics.SlackSemanticQueue.oban_options()
       |> Keyword.merge(queues: [], plugins: [], testing: :manual)}
    )

    queue_pid = start_supervised!(SalixAnalytics.SlackSemanticQueue)
    _ = :sys.get_state(queue_pid)

    indexer_pid =
      start_supervised!(
        {SalixAnalytics.SlackSemanticIndexer,
         name: :"p22_indexer_#{SystemsRuntime.Proc.unique_integer([:positive])}",
         start_delay_ms: 60_000,
         reconcile_delay_ms: 10,
         reconcile_step_ms: 10,
         reconcile_rescan_ms: 200,
         reconcile_page_size: 2}
      )

    # Advance SystemsClock through multiple single-tenant pages (page_size: 2)
    # until all 5 drifted messages across 2 tenants are admitted & dispatched.
    for _ <- 1..6 do
      SystemsClock.advance(15)
      _ = :sys.get_state(indexer_pid)
      _ = :sys.get_state(queue_pid)
    end

    # Queue's live status remains healthy and responsive (not blocked by ClickHouse scan).
    refute SalixAnalytics.SlackSemanticQueue.pending_live?(:semantic_files)

    # Drain any remaining dispatch pages and execute all 5 Oban jobs.
    for _ <- 1..5 do
      _ =
        SlackSearchSources.dispatch_page(
          &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "text", &3)
        )
    end

    send(queue_pid, :refresh)
    _ = :sys.get_state(queue_pid)

    assert %{success: 5, failure: 0} =
             Oban.drain_queue(SalixAnalytics.SlackSemanticQueue.Oban, queue: :semantic_text)

    for {_tenant_id, _conn_map, _ws_id, msg_ts, fresh_text} <- specs do
      %{"search_text" => indexed_text} =
        sql!(
          "SELECT search_text FROM #{ctx.database}.slack_message_search_documents FINAL WHERE message_ts_us = #{msg_ts} FORMAT JSONEachRow"
        )
        |> String.trim()
        |> Jason.decode!()

      assert indexed_text =~ fresh_text
    end

    # Cursor has reached :done and reset; now simulate a late old worker publishing
    # a stale identity for an extra message, then advance past reconcile_rescan_ms (200ms).
    late_ts = @ts + 745
    late_fresh_uuid = SystemsRuntime.Proc.uuid()
    late_stale_uuid = SystemsRuntime.Proc.uuid()

    late_row = %{
      "event_date" => "2020-09-13",
      "tenant_id" => ctx.tenant,
      "workspace_id" => "T123",
      "channel_id" => "C101",
      "message_ts_us" => late_ts,
      "message_ts" => ts(late_ts),
      "thread_ts" => "",
      "version" => 10,
      "deleted" => false,
      "actor_kind" => "user",
      "actor_id" => "U123",
      "actor_label" => "Alice",
      "subtype" => "",
      "text" => "late-rescan-fresh",
      "body_text" => "",
      "blocks" => "",
      "payload" => Jason.encode!(%{"type" => "message", "text" => "late-rescan-fresh"}),
      "observed_ts_us" => late_ts,
      "files" => "[]",
      "file_count" => 0,
      "reply_count" => 0,
      "edited_ts" => "",
      "ingest_source" => "history",
      "source_write_id" => late_fresh_uuid
    }

    sql!(
      "INSERT INTO #{ctx.database}.slack_messages FORMAT JSONEachRow\n" <>
        Jason.encode!(late_row)
    )

    seed_published_slice!(
      ctx,
      ctx.connect,
      "C101",
      late_ts,
      10,
      0,
      late_stale_uuid,
      "absent",
      "late-stale-worker\n"
    )

    # Advance past reconcile_rescan_ms (200ms) + a few steps: automatic rescan catches it.
    SystemsClock.advance(250)
    _ = :sys.get_state(indexer_pid)

    for _ <- 1..4 do
      SystemsClock.advance(15)
      _ = :sys.get_state(indexer_pid)
      _ = :sys.get_state(queue_pid)
    end

    _ =
      SlackSearchSources.dispatch_page(
        &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "text", &3)
      )

    send(queue_pid, :refresh)
    _ = :sys.get_state(queue_pid)

    assert %{success: 1, failure: 0} =
             Oban.drain_queue(SalixAnalytics.SlackSemanticQueue.Oban, queue: :semantic_text)

    assert {:ok, %{"messages" => [late_hit]}} =
             search(ctx, %{"query" => "late-rescan-fresh", "mode" => "keyword"})

    assert late_hit["ts"] == ts(late_ts)
  end

  defp seed_published_slice!(
         ctx,
         connect,
         channel_id,
         msg_ts_us,
         source_version,
         payload_version,
         message_identity,
         payload_identity,
         text
       ) do
    tenant_id = connect["tenant_id"]
    group_id = connect["group_id"]
    connect_id = connect["connect_id"]
    connect_gen = connect["connect_generation"]
    workspace_id = connect["workspace_id"]
    lex_build_id = SystemsRuntime.Proc.uuid()
    vec_build_id = SystemsRuntime.Proc.uuid()

    doc = %{
      "event_date" => "2020-09-13",
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "connect_generation" => connect_gen,
      "workspace_id" => workspace_id,
      "channel_id" => channel_id,
      "message_ts_us" => msg_ts_us,
      "message_ts" => ts(msg_ts_us),
      "thread_ts" => "",
      "actor_id" => "U123",
      "actor_kind" => "user",
      "change_epoch" => 1,
      "message_identity" => message_identity,
      "payload_identity" => payload_identity,
      "source_version" => source_version,
      "payload_version" => payload_version,
      "build_id" => lex_build_id,
      "build_sequence" => 1,
      "deleted" => false,
      "search_text" => text
    }

    comp = %{
      "event_date" => "2020-09-13",
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "connect_generation" => connect_gen,
      "workspace_id" => workspace_id,
      "channel_id" => channel_id,
      "message_ts_us" => msg_ts_us,
      "message_ts" => ts(msg_ts_us),
      "thread_ts" => "",
      "actor_id" => "U123",
      "actor_kind" => "user",
      "component" => "text:0",
      "change_epoch" => 1,
      "message_identity" => message_identity,
      "payload_identity" => payload_identity,
      "source_version" => source_version,
      "payload_version" => payload_version,
      "build_id" => vec_build_id,
      "build_sequence" => 1,
      "file_id" => "",
      "file_epoch" => 0,
      "chunks" => [text],
      "kinds" => ["message_text"],
      "pages" => [0],
      "starts" => [0],
      "ends" => [0],
      "embeddings" => [[1.0 | List.duplicate(0.0, 255)]]
    }

    sql!(
      "INSERT INTO #{ctx.database}.slack_message_search_documents FORMAT JSONEachRow\n" <>
        Jason.encode!(doc)
    )

    sql!(
      "INSERT INTO #{ctx.database}.slack_message_search_components FORMAT JSONEachRow\n" <>
        Jason.encode!(comp)
    )

    Repo.query!(
      """
      INSERT INTO slack_semantic.search_sources
        (tenant_id, workspace_id, channel_id, message_ts_us, change_epoch, dispatched_epoch, dispatch_epoch, dispatch_live)
      VALUES ($1, $2, $3, $4, 1, 1, 1, false)
      ON CONFLICT (tenant_id, workspace_id, channel_id, message_ts_us)
      DO UPDATE SET change_epoch = 1, dispatched_epoch = 1, dispatch_epoch = 1, dispatch_live = false
      """,
      [tenant_id, workspace_id, channel_id, msg_ts_us]
    )

    Repo.query!(
      """
      INSERT INTO slack_semantic.search_channels
        (tenant_id, group_id, connect_id, workspace_id, channel_id)
      VALUES ($1, $2, $3, $4, $5)
      ON CONFLICT DO NOTHING
      """,
      [tenant_id, group_id, connect_id, workspace_id, channel_id]
    )

    for {component, build_id} <- [{"lexical", lex_build_id}, {"text:0", vec_build_id}] do
      Repo.query!(
        """
        INSERT INTO slack_semantic.search_components
          (tenant_id, group_id, connect_id, connect_generation, workspace_id, channel_id,
           message_ts_us, component, change_epoch, build_id, build_sequence,
           message_identity, payload_identity, unit_count, file_id, file_epoch, published_at)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8,1,$9::text::uuid,1,$10,$11,1,'',0,timezone('UTC', clock_timestamp()))
        ON CONFLICT (tenant_id, group_id, connect_id, workspace_id, channel_id, message_ts_us, component)
        DO UPDATE SET change_epoch=1, build_id=EXCLUDED.build_id, build_sequence=1,
          message_identity=EXCLUDED.message_identity, payload_identity=EXCLUDED.payload_identity,
          unit_count=1
        """,
        [
          tenant_id,
          group_id,
          connect_id,
          connect_gen,
          workspace_id,
          channel_id,
          msg_ts_us,
          component,
          build_id,
          message_identity,
          payload_identity
        ]
      )
    end
  end

  test "near-4KiB Chinese query succeeds via multipart/form-data in both keyword and hybrid modes",
       ctx do
    long_zh = String.duplicate("中", 1350)
    assert byte_size(long_zh) == 4050

    s = scope(ctx, "C101")
    write!(ctx, "C101", @ts + 800, "前缀 " <> long_zh <> " 后缀")
    assert :ok = SlackMessageSearchIndexer.text(s, @ts + 800, 0)

    assert {:ok, %{"messages" => [kw_hit]}} =
             search(ctx, %{"query" => long_zh, "mode" => "keyword"})

    assert kw_hit["ts"] == ts(@ts + 800)

    assert {:ok, %{"messages" => [hyb_hit]}} =
             search(ctx, %{"query" => long_zh, "mode" => "hybrid"})

    assert hyb_hit["ts"] == ts(@ts + 800)
  end

  test "stale lower-version side-table payload does not block V2 attachment enumeration and file indexing",
       ctx do
    SystemsRuntime.put_env(
      :salix_analytics,
      :slack_semantic_file_source,
      VersionedAttachmentSource
    )

    msg_ts = @ts + 810
    m_uuid = SystemsRuntime.Proc.uuid()
    p_uuid = SystemsRuntime.Proc.uuid()

    new_file = %{
      "id" => "F_NEW",
      "name" => "new_manual.pdf",
      "mimetype" => "application/pdf",
      "size" => 128
    }

    old_file = %{
      "id" => "F_OLD",
      "name" => "old_manual.pdf",
      "mimetype" => "application/pdf",
      "size" => 64
    }

    main_row = %{
      "event_date" => "2020-09-13",
      "tenant_id" => ctx.tenant,
      "workspace_id" => "T123",
      "channel_id" => "C101",
      "message_ts_us" => msg_ts,
      "message_ts" => ts(msg_ts),
      "thread_ts" => "",
      "version" => 4,
      "deleted" => false,
      "actor_kind" => "user",
      "actor_id" => "U123",
      "actor_label" => "Alice",
      "subtype" => "",
      "text" => "release attachment v4",
      "body_text" => "",
      "blocks" => "",
      "payload" =>
        Jason.encode!(%{
          "type" => "message",
          "text" => "release attachment v4",
          "files" => [new_file]
        }),
      "observed_ts_us" => msg_ts,
      "files" => Jason.encode!([new_file]),
      "file_count" => 1,
      "reply_count" => 0,
      "edited_ts" => "",
      "ingest_source" => "history",
      "source_write_id" => m_uuid
    }

    stale_side = %{
      "event_date" => "2020-09-13",
      "tenant_id" => ctx.tenant,
      "workspace_id" => "T123",
      "channel_id" => "C101",
      "message_ts_us" => msg_ts,
      "version" => 2,
      "text" => "old attachment v2",
      "body_text" => "",
      "blocks" => "",
      "payload" =>
        Jason.encode!(%{
          "type" => "message",
          "text" => "old attachment v2",
          "files" => [old_file]
        }),
      "files" => Jason.encode!([old_file]),
      "source_write_id" => p_uuid
    }

    sql!(
      "INSERT INTO #{ctx.database}.slack_messages FORMAT JSONEachRow\n" <>
        Jason.encode!(main_row)
    )

    sql!(
      "INSERT INTO #{ctx.database}.slack_message_payloads FORMAT JSONEachRow\n" <>
        Jason.encode!(stale_side)
    )

    # Pre-seed stale published text slice bound to (m_uuid, p_uuid) so background reconcile marks it drifted.
    seed_published_slice!(
      ctx,
      ctx.connect,
      "C101",
      msg_ts,
      4,
      2,
      m_uuid,
      p_uuid,
      "old attachment v2\n"
    )

    Repo.query!("DELETE FROM slack_semantic.oban_jobs")

    start_supervised!(
      {Oban,
       SalixAnalytics.SlackSemanticQueue.oban_options()
       |> Keyword.merge(queues: [], plugins: [], testing: :manual)}
    )

    indexer_pid =
      start_supervised!(
        {SalixAnalytics.SlackSemanticIndexer,
         name: :"v7_file_enum_indexer_#{SystemsRuntime.Proc.unique_integer([:positive])}",
         start_delay_ms: 60_000,
         reconcile_delay_ms: 60_000,
         reconcile_step_ms: 10,
         reconcile_rescan_ms: 60_000}
      )

    send(indexer_pid, :reconcile_sources)
    _ = :sys.get_state(indexer_pid)

    assert {:ok, :advanced} =
             SlackSearchSources.dispatch_page(
               &SalixAnalytics.SlackSemanticQueue.enqueue(&1, &2, "text", &3)
             )

    queue_pid = start_supervised!(SalixAnalytics.SlackSemanticQueue)
    send(queue_pid, :refresh)
    _ = :sys.get_state(queue_pid)

    # 1. Drain text job (enqueues enumerate job).
    assert %{success: 1, failure: 0} =
             Oban.drain_queue(SalixAnalytics.SlackSemanticQueue.Oban, queue: :semantic_text)

    # 2. Drain enumerate job (uses version-aware V2 source -> enqueues F_NEW, NOT F_OLD) and file job.
    assert %{success: 1, failure: 0} =
             Oban.drain_queue(SalixAnalytics.SlackSemanticQueue.Oban, queue: :semantic_files)

    assert %{success: 1, failure: 0} =
             Oban.drain_queue(SalixAnalytics.SlackSemanticQueue.Oban, queue: :semantic_files)

    assert {:ok, %{"messages" => [hit]}} =
             search(ctx, %{"query" => "alpha_v4_doc", "mode" => "keyword"})

    assert hit["ts"] == ts(msg_ts)
    assert inspect(hit) =~ "F_NEW"

    assert {:ok, %{"messages" => []}} =
             search(ctx, %{"query" => "beta_v2_doc", "mode" => "keyword"})
  end

  defp search(ctx, params),
    do: Provider.call_api(ctx.a, "slack", "slack.message_search", %{"params" => params})

  defp scope(ctx, channel), do: Map.put(ctx.connect, "channel_id", channel)

  defp write!(ctx, channel, timestamp, text, files \\ []) do
    message = %{"ts" => ts(timestamp), "text" => text, "user" => "U123", "files" => files}
    {:ok, row} = Row.from_history(ctx.connect, channel, message, timestamp + 1)
    assert :ok = SlackMessageMirror.write_batch([Map.put(row, "_semantic_context", ctx.connect)])

    %{"source_write_id" => id} =
      sql!(
        "SELECT toString(source_write_id) AS source_write_id FROM #{ctx.database}.slack_messages FINAL WHERE tenant_id='#{ctx.tenant}' AND channel_id='#{channel}' AND message_ts_us=#{timestamp} FORMAT JSONEachRow"
      )
      |> Jason.decode!()

    Map.put(row, "source_write_id", id)
  end

  defp agent!(tenant, group) do
    id = Ids.new_agent_id(group)

    {:ok, _} =
      AgentPGStore.create(id, "search-fixture", SalixAgent.State, %{
        "agent_id" => id,
        "tenant_id" => tenant,
        "group_id" => group,
        "role" => "worker",
        "heartbeat_schedule_id" => Ids.new_schedule_id()
      })

    id
  end

  defp ts(us),
    do:
      "#{div(us, 1_000_000)}.#{us |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")}"

  defp sql!(sql) do
    {:ok, %{status: 200, body: body}} =
      Req.post(@url,
        params: [output_format_json_quote_64bit_integers: 0],
        body: sql,
        headers: [{"connection", "close"}],
        decode_body: false,
        retry: false,
        receive_timeout: 30_000
      )

    body
  end
end
