defmodule SalixIM.GroupTriageDbErrorTest do
  @moduledoc """
  Group triage while `SalixStore.Repo` cannot give a connection: a failed
  read or write never reads as "not watched", "rate limited", "source
  disabled" or "lease lost". The failure is the real one: a second pool of
  the same Repo that has no connection, so a query returns the pool's
  `queue_timeout` and a transaction raises it. The shared database stays up.
  """

  use SystemsClock.Case, async: false
  import ExUnit.CaptureLog

  alias SalixIM.GroupTriage
  alias SalixIM.GroupTriage.Worker
  alias SalixIM.Provider.LarkSuite.Message
  alias SalixStore.{CasRecord, Keys, Repo}

  @moduletag :capture_log
  @chat "oc_rd"
  @ingest_error [:salix_im, :group_triage, :ingest_error]

  # Who speaks, read once before the source check and again right before the
  # send authority: the second read may lose the database.
  defmodule Voice do
    @moduledoc false
    def triage_voice(_group_id),
      do: {:ok, SystemsRuntime.fetch_env!(:salix_im, :db_error_test_voice).()}
  end

  # The model: wakes an AI colleague's Router, and replies for a Swarm.
  defmodule Evaluator do
    @moduledoc false
    def evaluate(%{"mode" => "operator_wake"}, _identity), do: {:ok, %{"kind" => "wake"}}

    def evaluate(_request, _identity),
      do: {:ok, %{"kind" => "reply", "text" => "Retry the pull."}}
  end

  setup do
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    for family <- ~w(lark_suite_triage slack_group_triage),
        table <- ~w(batches chats sources),
        do: Repo.query!("DELETE FROM #{family}_#{table}")

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)
    router = "agt_router_#{suffix}"

    {:ok, _group} =
      CasRecord.create(Keys.ctl_group(group), %{
        "group_id" => group,
        "tenant_id" => tenant,
        "name" => "Triage Swarm",
        "router_conversation_id" => "cnv1_router_#{group}",
        "router_agent_id" => router
      })

    connects =
      Map.new(~w(slack lark), fn provider ->
        connect = %{
          "provider" => provider,
          "tenant_id" => tenant,
          "group_id" => group,
          "connect_id" => "con_#{provider}_#{suffix}",
          "app_id" => "cli_#{provider}_#{suffix}",
          "bot_open_id" => "ou_bot",
          "status" => "connected"
        }

        {:ok, _created} =
          CasRecord.create(Keys.ctl_im_connect(group, connect["connect_id"]), connect)

        source = %{
          tenant_id: tenant,
          provider: provider,
          connect_id: connect["connect_id"],
          group_id: group,
          router_agent_id: router,
          enabled: true
        }

        store = GroupTriage.store(provider)
        {:ok, _source} = store.upsert_source(source)

        {:ok, _chat} =
          store.add_or_enable_chat(Map.merge(source, %{chat_id: @chat, chat_name: "RD"}))

        {provider, connect}
      end)

    live = Repo.get_dynamic_repo()

    down =
      start_supervised!(
        {Repo, name: nil, port: 1, pool_size: 1, queue_target: 1, queue_interval: 1, log: false},
        id: :unreachable_repo
      )

    test = SystemsRuntime.Proc.self()

    :telemetry.attach(
      {__MODULE__, test},
      @ingest_error,
      fn _event, measurements, metadata, _config ->
        SystemsRuntime.Proc.send(test, {:ingest_error, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach({__MODULE__, test})
      SystemsRuntime.delete_env(:salix_im, :db_error_test_voice)
    end)

    {:ok, connects: connects, live: live, down: down}
  end

  # Runs `fun` with the database state `first`, then with the next of `rest`
  # after each query the process made; the last state stays.
  defp with_repos([first | rest], live, fun) do
    left = :atomics.new(1, [])
    test = SystemsRuntime.Proc.self()

    :telemetry.attach(
      {__MODULE__, :repos, test},
      [:salix_store, :repo, :query],
      fn _event, _measurements, _metadata, _config ->
        if SystemsRuntime.Proc.self() == test do
          repo = Enum.at(rest, :atomics.add_get(left, 1, 1) - 1)
          if repo, do: Repo.put_dynamic_repo(repo)
        end
      end,
      nil
    )

    Repo.put_dynamic_repo(first)

    try do
      fun.()
    after
      :telemetry.detach({__MODULE__, :repos, test})
      Repo.put_dynamic_repo(live)
    end
  end

  defp store_ambient(connect, id, attrs \\ %{}) do
    GroupTriage.store_ambient(
      connect["provider"],
      connect["tenant_id"],
      connect["connect_id"],
      @chat,
      "omt_" <> id,
      Map.merge(
        %{
          message_id: "om_" <> id,
          sender_id: "ou_alice",
          sender_name: "",
          text: "secret deploy text",
          sent_at_ms: SystemsClock.system_time(:millisecond)
        },
        attrs
      )
    )
  end

  defp table("slack"), do: "slack_group_triage_batches"
  defp table(_provider), do: "lark_suite_triage_batches"

  defp messages(provider),
    do: Repo.query!("SELECT message_ids FROM #{table(provider)}").rows |> List.flatten()

  for provider <- ~w(slack lark) do
    @provider provider

    test "#{provider}: a message survives one failed read or one failed write", ctx do
      connect = ctx.connects[@provider]

      for {id, repos} <- [
            {"read", [ctx.down, ctx.live]},
            {"write", [ctx.live, ctx.down, ctx.live]}
          ] do
        log =
          capture_log(fn ->
            assert :ok = with_repos(repos, ctx.live, fn -> store_ambient(connect, id) end)
          end)

        assert ("om_" <> id) in messages(@provider)
        refute log =~ "group_triage_ingest_failed"
        refute_received {:ingest_error, _, _}
      end
    end

    test "#{provider}: a message the database refuses twice is logged and counted", ctx do
      connect = ctx.connects[@provider]

      for {stage, repos} <- [
            {"source_lookup", [ctx.down]},
            {"append", [ctx.live, ctx.down]}
          ] do
        log =
          capture_log(fn ->
            assert :ok = with_repos(repos, ctx.live, fn -> store_ambient(connect, stage) end)
          end)

        assert log =~
                 "group_triage_ingest_failed provider=#{@provider} stage=#{stage} reason=queue_timeout"

        refute log =~ "secret deploy text"
        assert_received {:ingest_error, %{count: 1}, metadata}
        assert metadata == %{provider: @provider, operation: stage}
        refute_received {:ingest_error, _, _}
      end

      assert messages(@provider) == []
    end
  end

  test "a chat nobody watches is no error", %{connects: connects} do
    log =
      capture_log(fn ->
        assert :ok = store_ambient(%{connects["lark"] | "connect_id" => "con_other"}, "quiet")
      end)

    refute log =~ "group_triage"
    refute_received {:ingest_error, _, _}
  end

  defp claim do
    now = DateTime.add(SystemsClock.utc_now(), 60, :second)
    {:ok, [batch]} = GroupTriage.store("lark").claim_due_batches("node-a", 8, now: now)
    {batch, now}
  end

  # Voice `voice`; its read number `at` loses the database until the test
  # restores it.
  defp lose_db_at_voice(voice, at, down) do
    reads = :atomics.new(1, [])

    SystemsRuntime.put_env(:salix_im, :db_error_test_voice, fn ->
      if :atomics.add_get(reads, 1, 1) == at, do: Repo.put_dynamic_repo(down)
      voice
    end)
  end

  defp opts(now, extra) do
    test = SystemsRuntime.Proc.self()
    at = Integer.to_string(DateTime.to_unix(now, :millisecond) - 60_000)

    [
      now: now,
      voice_port: Voice,
      evaluator: Evaluator,
      knowledge_scope: :none,
      intake_gate: nil,
      fork_evaluator: nil,
      router_handoff: fn _group, _content, _metadata, _source_id, _opts ->
        SystemsRuntime.Proc.send(test, :handed_off)
        {:ok, :queued}
      end,
      provider_call: fn _provider, _agent, _connect, op, params ->
        case op do
          "get_thread_replies" ->
            id = "om_" <> String.replace_prefix(params["thread_id"], "omt_", "")

            {:ok,
             %{
               "messages" => [
                 Message.normalize(%{
                   "message_id" => id,
                   "chat_id" => @chat,
                   "msg_type" => "text",
                   "create_time" => at,
                   "sender" => %{
                     "id" => "ou_alice",
                     "id_type" => "open_id",
                     "sender_type" => "user"
                   },
                   "body" => %{"content" => Jason.encode!(%{"text" => "deploy failed"})}
                 })
               ]
             }}

          "get_chat" ->
            {:ok, %{"chat_id" => @chat, "external" => false}}

          "get_user" ->
            {:ok,
             %{
               "user" => %{
                 "open_id" => params["user_id"],
                 "status" => %{"is_activated" => true, "is_frozen" => false}
               }
             }}

          "list_chat_members" ->
            {:ok, %{"items" => [%{"member_id" => "ou_alice"}]}}

          op when op in ["send_message", "add_reaction"] ->
            SystemsRuntime.Proc.send(test, :wrote)
            {:ok, %{"message_id" => "om_bot"}}

          _other ->
            {:error, :unavailable}
        end
      end
    ]
    |> Keyword.merge(extra)
  end

  defp process(batch, opts, live) do
    ref = SystemsRuntime.Proc.make_ref()
    test = SystemsRuntime.Proc.self()

    log =
      capture_log(fn ->
        outcome = GroupTriage.process_batch(batch, opts)
        SystemsRuntime.Proc.send(test, {ref, outcome})
      end)

    Repo.put_dynamic_repo(live)
    assert_received {^ref, outcome}
    {outcome, log}
  end

  test "a source that cannot be read is no disabled source: the batch waits for its lease", ctx do
    :ok = store_ambient(ctx.connects["lark"], "source")
    {batch, now} = claim()
    lose_db_at_voice(:router, 1, ctx.down)

    {outcome, log} = process(batch, opts(now, []), ctx.live)
    assert outcome == %{state: "retry", reason_code: "source_check_failed"}

    assert log =~
             "group_triage_db_error provider=lark stage=source_check_failed reason=queue_timeout"

    refute_received :handed_off
  end

  for {name, voice, fork?} <- [
        {"a Swarm's reply", :triage, false},
        {"an AI colleague's wake-up", :operator, false},
        {"an AI colleague's own reply", :operator, true},
        {"a hand-off to a CMFT Router", :router, false}
      ] do
    @voice voice
    @fork fork?

    test "#{name}: an unreadable send authority is no lost lease and writes nothing", ctx do
      :ok = store_ambient(ctx.connects["lark"], "grant")
      {batch, now} = claim()
      lose_db_at_voice(@voice, 2, ctx.down)

      fork =
        if @fork,
          do: [
            fork_evaluator: fn request, identity, _opts ->
              Evaluator.evaluate(request |> Map.delete("mode"), identity)
            end,
            fork_providers: ["lark"],
            fork_opts: [billing_context: %{"billing_account_id" => "acct_test"}]
          ],
          else: []

      {outcome, log} = process(batch, opts(now, fork), ctx.live)
      assert %{state: "retry", reason_code: "send_authority_check_failed"} = outcome
      assert log =~ "stage=send_authority_check_failed reason=queue_timeout"
      refute_received :wrote
      refute_received :handed_off
    end
  end

  test "an uncounted wake limit silences no alert: the next claim hands it on", ctx do
    :ok =
      store_ambient(ctx.connects["lark"], "alert", %{sender_id: "cli_alert", sender_type: "app"})

    {batch, now} = claim()
    lose_db_at_voice(:router, 0, ctx.down)

    # The gate is the last step before the wakes are counted.
    gate = fn _request, _identity ->
      Repo.put_dynamic_repo(ctx.down)
      :investigate
    end

    {outcome, log} = process(batch, opts(now, intake_gate: gate), ctx.live)
    assert outcome == %{state: "retry", reason_code: "bot_rate_limit_check_failed"}
    assert log =~ "stage=bot_rate_limit_check_failed reason=queue_timeout"
    refute_received :handed_off

    after_lease = DateTime.add(now, 121, :second)

    assert [{id, "applied"}] =
             Worker.process_once(opts(after_lease, []) ++ [holder: "node-b"])

    assert id == batch.id
    assert_received :handed_off
  end
end
