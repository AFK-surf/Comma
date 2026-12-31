defmodule CommaWeb.LocalRecommendationFlowTest do
  require SystemsRuntime.Proc

  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo
  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test
  alias Comma.Recommendations
  alias Comma.Workers.RecommendationGenerate
  alias CommaWeb.LocalRecommendationFlowSupport

  alias CommaWeb.LocalRecommendationFlowSupport.{
    DraftLLM,
    MemberGmail,
    MemberOutlook,
    MemberSlack,
    MemberGitHub,
    RouterDelivery,
    NoCredits,
    UnavailableBilling,
    AllowedCredits,
    BumpAttemptAndDeny,
    RecordOnlyZeroBalanceMeter,
    RecordSettlementDecidePlug
  }

  alias CommaWeb.{RecommendationRuntime, RecommendationSourceCollector}

  import CommaWeb.LocalRecommendationFlowSupport,
    except: [
      all_enqueued: 1,
      assert_enqueued: 1,
      perform_job: 2,
      perform_job: 3,
      refute_enqueued: 1
    ]

  defmodule CrashedSource do
    def get_connected_account(settings, id, opts \\ []),
      do: SalixWeb.LocalComposioMock.get_connected_account(settings, id, opts)

    def create_proxy_session(_settings, _group, _id, "googledrive", _opts),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)

    def create_proxy_session(settings, group, id, toolkit, opts),
      do: SalixWeb.LocalComposioMock.create_proxy_session(settings, group, id, toolkit, opts)

    def proxy_execute(settings, session_id, params, opts),
      do: SalixWeb.LocalComposioMock.proxy_execute(settings, session_id, params, opts)

    def delete_proxy_session(settings, session_id),
      do: SalixWeb.LocalComposioMock.delete_proxy_session(settings, session_id)

    def execute_tool(settings, tool, group, args, opts),
      do: SalixWeb.LocalComposioMock.execute_tool(settings, tool, group, args, opts)
  end

  defmodule AllCrashedSources do
    def get_connected_account(_settings, _id, _opts \\ []),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)

    def create_proxy_session(_settings, _group, _id, _toolkit, _opts),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)

    def execute_tool(_settings, _tool, _group, _args, _opts),
      do: SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :kill)
  end

  setup do: setup_local_recommendation_flow!()

  test "Gmail partial context publishes readable work and a source warning" do
    {user, workspace, profile, token} = generation_fixture!()
    # The local account fixture already exposes Gmail through Composio discovery.
    # Gmail is not a native PluginStore definition.
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    assert source
    account = source["connectionId"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, %{
      workspace: workspace,
      account: account
    })

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    assert {:ok, %{facts: [fact], failures: [failure]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    assert [%{"messageId" => "readable"}] = fact["data"]["messages"]
    assert failure["sourceId"] == account
    assert failure["message"] =~ "member_source_context_unavailable"
    refute inspect(fact) =~ "source_warnings"
    refute inspect(fact) =~ "member_source_context_unavailable"

    response = request(:post, workspace, token, "/refresh")
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    envelope = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert envelope["snapshot"]["cards"] != []

    assert [%{"code" => "partial_sources", "sourceIds" => [^account]}] =
             envelope["snapshot"]["warnings"]

    assert [{messages, [], _opts}] = DraftLLM.requests()
    assert [candidate] = Jason.decode!(List.last(messages).content)["candidates"]
    assert candidate["context"]["text"] =~ "Please review the release plan."
    refute inspect(messages) =~ "source_warnings"
    refute inspect(messages) =~ "member_source_context_unavailable"
  end

  test "a stalled Gmail read ends at the source deadline and keeps readable mail" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, %{
      workspace: workspace,
      account: account,
      stalled: true
    })

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    # The stalled thread outlasts the source budget; the readable one is kept.
    assert {:ok, %{facts: [fact], failures: [failure]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"],
               source_timeout_ms: 100
             )

    assert [%{"messageId" => "readable"}] = fact["data"]["messages"]
    assert failure["sourceId"] == account
    assert failure["message"] =~ "member_read_deadline"
    assert failure["transient"] == true
  end

  test "one source crash publishes healthy work with a warning through the HTTP boundary" do
    {_user, workspace, profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, CrashedSource)
    on_exit(fn -> restore_env(:salix_web, :composio_client_mod, previous) end)

    drive_source = Enum.find(profile.sources, &(&1["appId"] == "googledrive"))
    assert drive_source != nil

    response = request(:post, workspace, token, "/refresh")
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run_id)
    envelope = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert envelope["snapshot"]["cards"] != []

    assert [%{"code" => "partial_sources", "sourceIds" => warning_sources}] =
             envelope["snapshot"]["warnings"]

    assert warning_sources == [drive_source["connectionId"]]

    assert length(DraftLLM.requests()) == 1

    # Every source fails: the Composio ones through the client, the managed
    # Slack one at the Web API.
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, AllCrashedSources)
    previous_http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    Req.Test.set_req_test_to_shared()
    Req.Test.stub(AllCrashedSources, fn conn -> Plug.Conn.send_resp(conn, 500, "") end)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, AllCrashedSources}
    )

    on_exit(fn ->
      restore_env(:comma_web, :recommendation_oauth_http_options, previous_http)
    end)

    SystemsClock.advance(61_000)
    retry = request(:post, workspace, token, "/refresh")
    retry_id = Jason.decode!(retry.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => retry_id}})
    retained = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert retained["state"] == "stale"
    assert retained["lastError"] == "source_collection_failed"
    assert retained["snapshot"] == envelope["snapshot"]
    assert length(DraftLLM.requests()) == 1
  end

  test "Responses Routine generation sends the member selection schema in-prompt without tools" do
    {_user, workspace, _profile, token} = generation_fixture!("responses")
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert [{messages, [], opts}] = DraftLLM.requests()

    body =
      SalixVerifiedKernel.Provider.body(
        "responses",
        SalixLlm.ProviderConfig.resolve(opts),
        messages,
        [],
        "stream"
      )
      |> Jason.decode!()

    refute get_in(body, ["text", "format"])
    refute Map.has_key?(body, "tools")
    input = Jason.decode!(List.last(messages).content)
    assert input["contentSchema"] == Comma.RecommendationMemberSelection.schema()
  end

  test "HTTP refresh durably queues work before collection and publishes one stateless model response" do
    {user, workspace, profile, token} = generation_fixture!()
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert DraftLLM.requests() == []
    assert_enqueued(worker: RecommendationGenerate, args: %{run_id: run_id})
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})

    assert {:ok, %{run: %{status: "published", metrics: metrics}}} =
             Recommendations.run_context(run_id)

    # The settled run keeps the counts of what it read, sent, and published.
    assert %{
             "variant" => "member",
             "sources" => %{"collected" => collected},
             "model" => %{"inputBytes" => input_bytes},
             "projection" => %{"cards" => cards_count}
           } = metrics

    assert cards_count >= 1
    assert collected >= 1 and map_size(metrics["bound"]) == collected
    assert Enum.all?(Map.values(metrics["bound"]), &is_integer(&1["kept"]))
    assert input_bytes > 0
    assert [{messages, [], opts}] = DraftLLM.requests()
    assert length(messages) == 2
    assert opts["entrypoint"] == "comma_recommendation"
    assert opts["billing_context"]["product_owner_id"] == workspace["id"]
    assert is_nil(profile.agent_id)
    assert {:ok, envelope} = Recommendations.get(user, %{}, workspace["id"])
    assert Comma.RecommendationContract.validate(envelope["snapshot"]) == :ok
    assert Enum.any?(envelope["snapshot"]["cards"], &(&1["title"] == "Slack"))
    refute Enum.any?(envelope["snapshot"]["summary"], &String.contains?(&1["text"] || "", "\\n"))
    # Replaying durable work after its commit must not buy another model call.
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert length(DraftLLM.requests()) == 1
  end

  defmodule RecoveryMeter do
    def before_llm_call(%{entrypoint: "proactive_billing_recheck"}) do
      case SystemsRuntime.get_env(:comma_web, :recovery_decision) do
        :allowed -> {:ok, %{allowed?: true}}
        :query_failed -> raise "billing query failed"
        reason -> {:error, {:billing_unavailable, %{reason: reason}}}
      end
    end

    def before_llm_call(_fact), do: {:ok, %{allowed?: true}}
    def after_llm_call(_fact), do: :ok
  end

  for {decision, reason} <- [
        {"insufficient_credits", :insufficient_credits},
        {"model_not_in_plan", {:billing_unavailable, "model_not_in_plan"}},
        {"pricing_unavailable", {:billing_unavailable, "pricing_unavailable"}},
        {:query_failed, {:billing_check_unavailable, RuntimeError}}
      ] do
    test "scheduled refresh during billing cooldown persists #{inspect(decision)}" do
      {user, workspace, profile, token} = generation_fixture!()
      seed_billing_cooldown!(profile.id)
      put_recovery_decision!(unquote(decision))

      assert {:ok, %{run: %{"id" => run_id}}} =
               Recommendations.request_refresh(user, %{}, workspace["id"], "schedule")

      assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
      assert DraftLLM.requests() == []

      expected = inspect(unquote(Macro.escape(reason)))

      assert {:ok, %{run: %{status: "failed", error: ^expected}, profile: profile}} =
               Recommendations.run_context(run_id)

      assert profile.last_error == expected

      if unquote(decision) in ["model_not_in_plan", "pricing_unavailable"] do
        assert %{"status" => "stalled", "kind" => "provider", "reason" => unquote(decision)} =
                 CommaWeb.ProactiveCheck.Cooldowns.proactive_health(workspace, profile.id)
      end

      envelope = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))

      assert envelope["lastError"] ==
               if(unquote(decision) == "insufficient_credits",
                 do: "insufficient_credits",
                 else: "failed"
               )
    end
  end

  test "scheduled refresh resumes when the recovery probe allows billing" do
    {user, workspace, profile, _token} = generation_fixture!()
    seed_billing_cooldown!(profile.id)
    put_recovery_decision!(:allowed)

    assert {:ok, %{run: %{"id" => run_id}}} =
             Recommendations.request_refresh(user, %{}, workspace["id"], "schedule")

    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run_id)
    assert [_] = DraftLLM.requests()
  end

  test "manual refresh uses normal billing during an active recovery cooldown" do
    {_user, workspace, profile, token} = generation_fixture!()
    seed_billing_cooldown!(profile.id)
    put_recovery_decision!("insufficient_credits")

    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]

    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run_id)
    assert [_] = DraftLLM.requests()
  end

  defp put_recovery_decision!(decision) do
    previous_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    previous_decision = SystemsRuntime.get_env(:comma_web, :recovery_decision)

    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, RecoveryMeter)
    SystemsRuntime.put_env(:comma_web, :recovery_decision, decision)

    on_exit(fn ->
      restore_env(:salix_agent, :llm_metering_mod, previous_meter)
      restore_env(:comma_web, :recovery_decision, previous_decision)
    end)
  end

  defp seed_billing_cooldown!(profile_id) do
    Comma.Repo.insert!(%Oban.Job{
      queue: "comma_external",
      worker: "CommaWeb.ProactiveCheck",
      args: %{"profile_id" => profile_id},
      state: "cancelled",
      cancelled_at: SystemsClock.utc_now(),
      errors: [%{"attempt" => 1, "error" => "{:cancel, :insufficient_credits}"}]
    })

    assert CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id)
  end

  test "HTTP refresh exposes exhausted credits and can publish after billing recovers" do
    {_user, workspace, _profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, NoCredits)

    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert DraftLLM.requests() == []

    envelope = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert envelope["state"] == "error"
    assert envelope["snapshot"] == nil
    assert envelope["lastError"] == "insufficient_credits"

    restore_env(:salix_agent, :llm_metering_mod, previous)
    SystemsClock.advance(61_000)
    retry = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => retry["run"]["id"]}})

    recovered = request(:get, workspace, token, "") |> then(&Jason.decode!(&1.resp_body))
    assert recovered["state"] == "fresh"
    assert recovered["lastError"] == nil
    assert length(DraftLLM.requests()) == 1
  end

  test "HTTP refresh keeps billing outages within the public failure contract" do
    {_user, workspace, _profile, token} = generation_fixture!()
    previous = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    on_exit(fn -> restore_env(:salix_agent, :llm_metering_mod, previous) end)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, UnavailableBilling)

    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert DraftLLM.requests() == []

    assert {:ok, %{run: run}} = Recommendations.run_context(run_id)
    assert run.error == inspect({:billing_unavailable, "fee_control_error"})

    response = request(:get, workspace, token, "")
    assert response.status == 200
    envelope = Jason.decode!(response.resp_body)
    assert envelope["state"] == "error"
    assert envelope["lastError"] == "failed"
  end

  test "DeepSeek member refresh publishes through its supported chat response format" do
    {user, workspace, _profile, token} = generation_fixture!()
    configure_platform_llm!("deepseek-flash", "chat_completions", "https://api.deepseek.com")

    DraftLLM.mode(:deepseek_chat)
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})

    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run_id)
    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert Comma.RecommendationContract.validate(snapshot) == :ok
    assert snapshot["cards"] != []
    assert length(DraftLLM.requests()) == 1
  end

  test "HTTP reads expose expired pending and running work without executing a worker" do
    {_user, workspace, _profile, token} = generation_fixture!()
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]
    assert Jason.decode!(request(:get, workspace, token, "").resp_body)["state"] == "refreshing"

    for status <- ~w(pending running) do
      run = Comma.Repo.get!(Comma.Data.RecommendationRun, run_id)

      run
      |> Ecto.Changeset.change(
        status: status,
        inserted_at: DateTime.add(SystemsClock.utc_now(), -480, :second)
      )
      |> Comma.Repo.update!()

      response = request(:get, workspace, token, "")
      assert response.status == 200
      envelope = Jason.decode!(response.resp_body)
      assert envelope["state"] == "error"
      assert envelope["lastError"] == "timed_out"
      assert envelope["snapshot"] == nil
      # Reads derive expiry, but do not take the worker's durable settlement role.
      assert Comma.Repo.get!(Comma.Data.RecommendationRun, run_id).status == status
      assert DraftLLM.requests() == []
    end

    replacement = request(:post, workspace, token, "/refresh")
    assert replacement.status == 202
    envelope = Jason.decode!(request(:get, workspace, token, "").resp_body)
    assert envelope["state"] == "refreshing"
    assert envelope["lastError"] == nil
  end

  test "HTTP reads retain the valid snapshot as stale when a refresh expires in the queue" do
    {_user, workspace, _profile, token} = generation_fixture!()
    first = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first["run"]["id"]}})

    original = Jason.decode!(request(:get, workspace, token, "").resp_body)
    assert original["state"] == "fresh"
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]

    Comma.Repo.get!(Comma.Data.RecommendationRun, run_id)
    |> Ecto.Changeset.change(inserted_at: DateTime.add(SystemsClock.utc_now(), -3_600, :second))
    |> Comma.Repo.update!()

    response = request(:get, workspace, token, "")
    assert response.status == 200
    envelope = Jason.decode!(response.resp_body)
    assert envelope["state"] == "stale"
    assert envelope["lastError"] == "timed_out"
    assert envelope["snapshot"] == original["snapshot"]
    assert Comma.Repo.get!(Comma.Data.RecommendationRun, run_id).status == "pending"
    assert length(DraftLLM.requests()) == 1

    assert :ok =
             Comma.Workers.RecommendationRunTimeout.perform(%Oban.Job{
               args: %{"run_id" => run_id}
             })

    assert Jason.decode!(request(:get, workspace, token, "").resp_body) == envelope
  end

  test "a slow model does not block reads or another refresh and its late result cannot publish" do
    {user, workspace, _profile, token} = generation_fixture!()
    first = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))
    DraftLLM.mode(:hold)

    task =
      SystemsRuntime.Task.async(fn ->
        RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first["run"]["id"]}})
      end)

    settle_receive({:model_waiting, model})
    assert request(:get, workspace, token, "").status == 200
    second = request(:post, workspace, token, "/refresh")
    assert second.status == 202
    second_id = Jason.decode!(second.resp_body)["run"]["id"]
    SystemsRuntime.Proc.send(model, :continue)
    assert :ok = settled_await(task)

    assert {:ok, %{run: %{status: "superseded"}}} =
             Recommendations.run_context(first["run"]["id"])

    DraftLLM.mode(:normal)
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_id}})
    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert snapshot["generation"] == Jason.decode!(second.resp_body)["run"]["generation"]
    assert Enum.all?(DraftLLM.requests(), fn {messages, _, _} -> length(messages) == 2 end)
  end

  test "invalid model content ends one run and keeps the last valid snapshot" do
    {user, workspace, _profile, token} = generation_fixture!()
    first = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first["run"]["id"]}})

    DraftLLM.mode(:invalid)
    second = request(:post, workspace, token, "/refresh") |> then(&Jason.decode!(&1.resp_body))

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second["run"]["id"]}})

    assert {:ok, %{run: %{status: "failed", error: ":invalid_briefing_content"}}} =
             Recommendations.run_context(second["run"]["id"])

    assert {:ok, %{"state" => "stale", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert snapshot["generation"] == first["run"]["generation"]
    assert length(DraftLLM.requests()) == 2
  end

  test "queued work cannot read sources or call a model after workspace access is revoked" do
    {_user, workspace, _profile, token} = generation_fixture!()
    response = request(:post, workspace, token, "/refresh")
    assert response.status == 202
    run_id = Jason.decode!(response.resp_body)["run"]["id"]

    Comma.Repo.delete_all(
      from(m in Comma.Data.WorkspaceMembership, where: m.workspace_id == ^workspace["id"])
    )

    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run_id}})
    assert DraftLLM.requests() == []

    assert {:ok, %{run: %{status: "failed", error: ":workspace_unavailable"}}} =
             Recommendations.run_context(run_id)
  end

  test "member generation publishes only assigned work and hides it after account revocation" do
    {user, workspace, profile, token, connection} = member_fixture!()

    preferences = %{
      "autoEnableNewSources" => profile.auto_enable_new_sources,
      "schedule" => %{
        "enabled" => profile.schedule_enabled,
        "hour" => profile.schedule_hour,
        "minute" => profile.schedule_minute,
        "timezone" => profile.timezone
      },
      "relevanceMode" => "member"
    }

    saved = request(:patch, workspace, token, "/settings", preferences)
    assert saved.status == 200

    member_response([
      %{
        "id" => "mine",
        "title" => "My task",
        "url" => "https://linear.app/team/issue/mine",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"},
        "description" => "## Plan\n\nShip  it"
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: stored}} = Recommendations.run_context(run["id"])
    assert stored.status == "published"
    assert stored.relevance_mode == "member"
    assert stored.metrics["variant"] == "member"
    assert [{messages, [], opts}] = DraftLLM.requests()
    refute Map.has_key?(opts, "response_format")

    input = Jason.decode!(List.last(messages).content)
    assert [candidate] = input["candidates"]
    assert candidate["title"] == "My task"
    assert candidate["url"] == "https://linear.app/team/issue/mine"
    refute Map.has_key?(candidate, "excerpt")

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert snapshot != nil
    refute Map.has_key?(snapshot, "memberSubject")
    assert [card] = snapshot["cards"]
    assert [item] = card["items"]
    prompt_id = item["action"]["promptId"]
    assert [%{"link" => %{"promptId" => ^prompt_id}}] = item["parts"]
    assert snapshot["prompts"][prompt_id]["objective"] == "Review My task"
    # The hover quotes what the issue says, line by line, without markdown marks.
    assert snapshot["prompts"][prompt_id]["context"] == "My task\nPlan\nShip it"

    {:ok, %{run: newer}} = Recommendations.request_refresh(user, %{}, workspace["id"])

    {:ok, collection} =
      RecommendationSourceCollector.collect(workspace, profile.sources,
        member_user_id: user["id"]
      )

    {:ok, _} =
      Recommendations.record_source_evidence(newer["id"], collection.facts, collection.failures)

    newer_snapshot = Map.put(snapshot, "generation", newer["generation"])

    :ok =
      SalixStore.OAuth.put(connection["connection_id"], Map.put(connection, "status", "revoked"))

    assert {:ok, {:superseded, _}} = Recommendations.publish(newer["id"], newer_snapshot)
    assert {:ok, %{"snapshot" => nil}} = Recommendations.get(user, %{}, workspace["id"])
    response = request(:get, workspace, token, "")
    assert Jason.decode!(response.resp_body)["snapshot"] == nil

    assert Comma.Repo.get!(Comma.Data.RecommendationProfile, profile.id).schedule_hour ==
             profile.schedule_hour
  end

  test "the member's Router judges with its own model and identity" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()
    # A stored default Worker with another model must not judge member work.
    workspace = CommaWeb.TestWorkers.with_default_worker!(workspace)
    archive = SystemsRuntime.get_env(:salix_agent, :event_archive_mod)
    SystemsRuntime.put_env(:salix_agent, :event_archive_mod, DraftLLM)
    on_exit(fn -> restore_env(:salix_agent, :event_archive_mod, archive) end)

    # The member's own endpoint serves both models.
    assert {:ok, _profile} =
             SalixAgent.AccountPool.create(workspace["salix_tenant_id"], %{
               "credential_kind" => "provider_api_key",
               "source" => "custom",
               "api_key" => "sk-local-dev-only-0123456789",
               "base_url" => "https://models.example.test/v1",
               "protocol" => "chat_completions",
               "models" => ["router-judge", "worker-model"]
             })

    for {role, model} <- [{"router", "router-judge"}, {"worker", "worker-model"}] do
      assert {:ok, _} =
               Comma.Salix.Client.update_workspace_agent_model(workspace, role, %{
                 "kind" => "catalog",
                 "model" => model,
                 "allow_paid" => true
               })
    end

    # The local mock substitutes one deterministic model for every Agent.
    assert {:ok, %{enabled: false}} = SalixWeb.LocalOAuthMock.set_enabled(false)

    member_response([
      %{
        "id" => "release",
        "title" => "Release checks",
        "url" => "https://linear.app/team/issue/release",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [{_messages, [], opts}] = DraftLLM.requests()
    assert opts["model"] == "router-judge"
    refute Map.has_key?(opts, "response_format")

    assert [_ | _] =
             archived =
             Enum.filter(
               DraftLLM.archives(),
               &(&1.boundary == :llm_request and &1.round_id == run["id"])
             )

    for fact <- archived do
      assert fact.agent_id == workspace["router_agent_id"]
      assert fact.tenant_id == workspace["salix_tenant_id"]
    end
  end

  test "member judgment rejects unrelated prose with a legitimate reference instead of publishing it" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "pay",
        "title" => "Fix payment checkout",
        "url" => "https://linear.app/team/issue/PAY-1",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    DraftLLM.mode(:unrelated)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: stored}} = Recommendations.run_context(run["id"])
    assert stored.status == "failed"
    assert {:ok, envelope} = Recommendations.get(user, %{}, workspace["id"])
    assert envelope["snapshot"] == nil
  end

  test "the Router's order is the briefing order and malformed rows drop alone" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second Third), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end) ++
        [
          %{
            "id" => "skip",
            "title" => "No work",
            "url" => "https://linear.app/team/issue/skip",
            "assignee" => %{"id" => "viewer"},
            "state" => %{"type" => "started"}
          }
        ]
    )

    objectives = fn ->
      assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
               Recommendations.get(user, %{}, workspace["id"])

      Enum.map(hd(snapshot["cards"])["items"], fn item ->
        snapshot["prompts"][item["action"]["promptId"]]["objective"]
      end)
    end

    DraftLLM.mode(:reordered)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [{messages, [], _}] = DraftLLM.requests()
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    assert Enum.map(candidates, & &1["title"]) == ["First", "Second", "Third", "No work"]
    assert objectives.() == ["Review Third", "Review Second", "Review First"]

    # An unknown ID, a repeated ID and a URL title each remove only their row.
    DraftLLM.mode(:malformed_rows)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert objectives.() == ["Review First", "Review Third"]
  end

  test "a Router answer after inline reasoning or in a code block publishes" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "release",
        "title" => "Release checks",
        "url" => "https://linear.app/team/issue/release",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    for mode <- [:thinking, :fenced] do
      DraftLLM.mode(mode)
      {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
      assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
      assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    end
  end

  test "a dismissed item leaves the briefing at once and is not offered to the Router again" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end)
    )

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    [card] = snapshot["cards"]

    links =
      for item <- card["items"], %{"kind" => "inline-link", "link" => l} <- item["parts"], do: l

    second = Enum.find(links, &(&1["href"] == "https://linear.app/team/issue/Second"))

    assert {:error, :invalid_recommendation_dismissal} =
             Recommendations.dismiss(user, %{}, workspace["id"], second["sourceId"], "")

    assert {:ok, %{"state" => "fresh", "snapshot" => dismissed}} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               second["sourceId"],
               second["href"]
             )

    # The row, its prompt and its attention item leave. The summary keeps its
    # lead-in and the other item's clause, now its last.
    assert [%{"items" => [only]}] = dismissed["cards"]

    assert [
             %{
               "kind" => "inline-link",
               "link" => %{"href" => "https://linear.app/team/issue/First"}
             }
           ] =
             only["parts"]

    assert [
             %{"kind" => "markdown", "text" => lead},
             %{
               "kind" => "inline-link",
               "link" => %{"href" => "https://linear.app/team/issue/First"}
             },
             %{"kind" => "markdown", "text" => "."}
           ] = dismissed["summary"]

    [title, _] = String.split(hd(snapshot["summary"])["text"], "\n\n", parts: 2)
    assert String.starts_with?(lead, title <> "\n\n")
    assert String.ends_with?(lead, "Review First ")
    refute lead =~ "Second"
    assert Map.keys(dismissed["prompts"]) == [only["action"]["promptId"]]

    assert Enum.map(dismissed["attentionItems"], & &1["sourceUrl"]) == [
             "https://linear.app/team/issue/First"
           ]

    assert {:ok, %{"snapshot" => ^dismissed}} = Recommendations.get(user, %{}, workspace["id"])

    # The next run offers the Router only the other item.
    DraftLLM.mode(:normal)
    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    {messages, [], _} = List.last(DraftLLM.requests())
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    assert Enum.map(candidates, & &1["title"]) == ["First"]

    # Marking an item as handled hides it across reads without marking it as negative feedback.
    first = Enum.find(links, &(&1["href"] == "https://linear.app/team/issue/First"))

    assert {:ok, %{"state" => "fresh", "snapshot" => handled_snapshot}} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               first["sourceId"],
               first["href"],
               reason: "handled"
             )

    assert handled_snapshot["cards"] == []

    assert {:ok, %{"snapshot" => ^handled_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert Recommendations.dismissed?(profile, second["sourceId"], second["href"])
    assert Recommendations.dismissed_as_negative?(profile, second["sourceId"], second["href"])
    assert Recommendations.dismissed?(profile, first["sourceId"], first["href"])
    refute Recommendations.dismissed_as_negative?(profile, first["sourceId"], first["href"])

    # A handled container URL (e.g. a Linear issue or Lark chat) stays hidden while
    # unchanged, then re-surfaces when a newer version arrives after handled_at.
    # An explicitly dismissed item stays hidden even after updates.
    SystemsClock.advance(:timer.minutes(2))

    member_response([
      %{
        "id" => "First",
        "title" => "First — new blocker comment",
        "url" => "https://linear.app/team/issue/First",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      },
      %{
        "id" => "Second",
        "title" => "Second — updated too",
        "url" => "https://linear.app/team/issue/Second",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    DraftLLM.mode(:normal)
    {:ok, %{run: resurface_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])

    assert :ok =
             RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => resurface_run["id"]}})

    assert {:ok, %{run: %{status: "published"}}} =
             Recommendations.run_context(resurface_run["id"])

    {resurface_messages, [], _} = List.last(DraftLLM.requests())
    resurface_candidates = Jason.decode!(List.last(resurface_messages).content)["candidates"]
    assert Enum.map(resurface_candidates, & &1["title"]) == ["First — new blocker comment"]

    assert {:ok, %{"state" => "fresh", "snapshot" => resurfaced_snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert Enum.map(resurfaced_snapshot["attentionItems"], & &1["sourceUrl"]) == [
             "https://linear.app/team/issue/First"
           ]

    # Over 200 handled items must not evict an explicit dismissal.
    # Keep Handled-1 and the boundary-crossing Handled-200..205 on `Recommendations.dismiss/6`
    # and bulk-seed Handled-2..199 from Handled-1's persisted entry shape.
    assert {:ok, _} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               first["sourceId"],
               "https://linear.app/team/issue/Handled-1",
               reason: "handled"
             )

    dismissal_key = fn source_id, url ->
      :crypto.hash(:sha256, [source_id, 0, url]) |> Base.url_encode64(padding: false)
    end

    profile_row =
      Comma.Repo.get_by!(Comma.Data.RecommendationProfile,
        workspace_id: workspace["id"],
        user_id: user["id"]
      )

    handled_entry =
      Map.fetch!(
        profile_row.dismissed_items,
        dismissal_key.(first["sourceId"], "https://linear.app/team/issue/Handled-1")
      )

    seeded_dismissals =
      Enum.reduce(2..199, profile_row.dismissed_items, fn idx, acc ->
        key = dismissal_key.(first["sourceId"], "https://linear.app/team/issue/Handled-#{idx}")
        Map.put(acc, key, handled_entry)
      end)

    profile_row
    |> Ecto.Changeset.change(dismissed_items: seeded_dismissals)
    |> Comma.Repo.update!()

    for idx <- 200..205 do
      assert {:ok, _} =
               Recommendations.dismiss(
                 user,
                 %{},
                 workspace["id"],
                 first["sourceId"],
                 "https://linear.app/team/issue/Handled-#{idx}",
                 reason: "handled"
               )
    end

    {:ok, profile_after_burst} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert Recommendations.dismissed?(profile_after_burst, second["sourceId"], second["href"])

    assert Recommendations.dismissed_as_negative?(
             profile_after_burst,
             second["sourceId"],
             second["href"]
           )
  end

  test "an in-flight run started before handled cannot resurrect the handled card on publish" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "First",
        "title" => "First",
        "url" => "https://linear.app/team/issue/First",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      },
      %{
        "id" => "Second",
        "title" => "Second",
        "url" => "https://linear.app/team/issue/Second",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: first_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run["id"]}})

    assert {:ok, %{"snapshot" => initial}} = Recommendations.get(user, %{}, workspace["id"])
    source_id = hd(initial["attentionItems"])["sourceId"]

    # Start a new run, record its evidence while First is still unhandled, then
    # mark First handled BEFORE publish/3 commits the already-built snapshot.
    SystemsClock.advance(:timer.minutes(2))
    {:ok, %{run: inflight_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    {:ok, %{profile: profile, run: run_struct}} = Recommendations.run_context(inflight_run["id"])

    assert {:ok, _} =
             Recommendations.record_evidence(
               inflight_run["id"],
               %{
                 source_id => [
                   "https://linear.app/team/issue/First",
                   "https://linear.app/team/issue/Second"
                 ]
               },
               profile.published_member_subjects,
               []
             )

    SystemsClock.advance(500)

    assert {:ok, _} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               source_id,
               "https://linear.app/team/issue/First",
               reason: "handled"
             )

    SystemsClock.advance(500)

    inflight_snapshot =
      initial
      |> Map.put("generation", run_struct.generation)
      |> Map.put("generatedAt", SystemsClock.system_time(:millisecond))

    assert {:ok, {:published, after_publish}} =
             Recommendations.publish(inflight_run["id"], inflight_snapshot, %{})

    assert Enum.map(after_publish["snapshot"]["attentionItems"], & &1["sourceUrl"]) == [
             "https://linear.app/team/issue/Second"
           ]
  end

  test "a handled Slack message stays hidden even when later neighbor messages change its context" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]
    handled_url = "https://team.slack.com/archives/C123/p100"
    open_url = "https://team.slack.com/archives/C123/p300"

    slack_state = fn text, next_text ->
      %{
        workspace: workspace,
        account: account,
        mentions: [
          %{
            "text" => text,
            "next" => %{"text" => next_text, "ts" => "101"},
            "user" => "U999",
            "ts" => "100.000100",
            "channel" => %{"id" => "C123", "name" => "general"},
            "permalink" => handled_url
          },
          %{
            "text" => "<@UCOMMALOCAL> review deployment checklist",
            "user" => "U998",
            "ts" => "300.000100",
            "channel" => %{"id" => "C123", "name" => "general"},
            "permalink" => open_url
          }
        ]
      }
    end

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      slack_state.("<@UCOMMALOCAL> confirm PR merge", "Initial context")
    )

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    {:ok, %{run: first_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => first_run["id"]}})

    handled_at_ms = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             Recommendations.dismiss(
               user,
               %{},
               workspace["id"],
               account,
               handled_url,
               reason: "handled"
             )

    # A later bot reply or neighbor message refreshes stored Slack context in place
    # without bumping MemberSourceItem.changed_at, and the handled card stays hidden.
    SystemsClock.advance(:timer.minutes(2))

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      slack_state.("<@UCOMMALOCAL> confirm PR merge", "Comma bot posted reply in #general")
    )

    DraftLLM.mode(:normal)
    {:ok, %{run: second_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => second_run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(second_run["id"])

    [updated_item] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.url == ^handled_url
        )
      )

    assert updated_item.context["text"] =~ "Comma bot posted reply"
    assert DateTime.to_unix(updated_item.changed_at, :millisecond) <= handled_at_ms

    {messages, [], _} = List.last(DraftLLM.requests())
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    refute Enum.any?(candidates, &(&1["url"] == handled_url))
    assert Enum.any?(candidates, &(&1["url"] == open_url))

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    refute Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == handled_url))
    assert Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == open_url))

    # Even when a later message edit bumps MemberSourceItem.changed_at past handled_at,
    # the handled Slack permalink must still stay hidden.
    SystemsClock.advance(:timer.minutes(2))

    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      slack_state.(
        "<@UCOMMALOCAL> confirm PR merge (edited)",
        "Comma bot posted reply in #general"
      )
    )

    {:ok, %{run: third_run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => third_run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(third_run["id"])

    [edited_item] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.url == ^handled_url
        )
      )

    assert DateTime.to_unix(edited_item.changed_at, :millisecond) > handled_at_ms

    {messages, [], _} = List.last(DraftLLM.requests())
    candidates = Jason.decode!(List.last(messages).content)["candidates"]
    refute Enum.any?(candidates, &(&1["url"] == handled_url))
    assert Enum.any?(candidates, &(&1["url"] == open_url))

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    refute Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == handled_url))
    assert Enum.any?(snapshot["attentionItems"] || [], &(&1["sourceUrl"] == open_url))
  end

  test "matters the member adds lead the briefing until they remove them" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end)
    )

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})

    assert {:error, :invalid_routine_item_title} =
             Recommendations.add_item(user, %{}, workspace["id"], %{"title" => "  "})

    assert {:error, :invalid_routine_item_url} =
             Recommendations.add_item(user, %{}, workspace["id"], %{
               "title" => "Call Wei",
               "url" => "not a link"
             })

    assert {:ok, %{"item" => linked}} =
             Recommendations.add_item(user, %{}, workspace["id"], %{
               "title" => "Review the PLM library\nwith Wei",
               "detail" => "Today 16:00, private chat",
               "url" => "https://example.feishu.cn/messenger/1"
             })

    assert linked["title"] == "Review the PLM library with Wei"

    for title <- ["Open Kingdee for Xiao", "Send the quote", "Book the room"] do
      assert {:ok, _} = Recommendations.add_item(user, %{}, workspace["id"], %{"title" => title})
    end

    assert {:error, :routine_added_items_full} =
             Recommendations.add_item(user, %{}, workspace["id"], %{"title" => "One more"})

    assert {:ok, %{"state" => "fresh", "snapshot" => snapshot}} =
             Recommendations.get(user, %{}, workspace["id"])

    assert :ok = Comma.RecommendationContract.validate(snapshot)
    [added, generated] = snapshot["cards"]
    assert added["id"] == "routine-added"
    assert length(generated["items"]) == 2

    assert [
             %{"parts" => [%{"kind" => "markdown", "text" => "Book the room"}]},
             _,
             _,
             %{
               "parts" => [
                 %{
                   "kind" => "inline-link",
                   "link" => %{
                     "label" => "Review the PLM library with Wei",
                     "sourceId" => "comma-added",
                     "href" => href
                   }
                 },
                 %{"kind" => "markdown", "text" => " · Today 16:00, private chat"}
               ],
               "action" => %{"type" => "send_to_comma", "requiresConfirmation" => true}
             }
           ] = added["items"]

    # "Don't remind me" on the linked row removes the matter itself.
    assert {:ok, %{"snapshot" => after_dismissal}} =
             Recommendations.dismiss(user, %{}, workspace["id"], "comma-added", href)

    assert length(hd(after_dismissal["cards"])["items"]) == 3
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert profile.dismissed_items == %{}

    for item <- Recommendations.added_items(profile) do
      assert {:ok, _} = Recommendations.remove_added(user, %{}, workspace["id"], item["id"])
    end

    assert {:ok, %{"snapshot" => %{"cards" => [^generated]}}} =
             Recommendations.get(user, %{}, workspace["id"])
  end

  test "an added card keeps a full briefing within the bounds clients read" do
    {user, workspace, profile, _token, _connection} = member_fixture!()

    member_response(
      Enum.map(~w(First Second), fn title ->
        %{
          "id" => title,
          "title" => title,
          "url" => "https://linear.app/team/issue/#{title}",
          "assignee" => %{"id" => "viewer"},
          "state" => %{"type" => "started"}
        }
      end)
    )

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    {:ok, %{"snapshot" => published}} = Recommendations.get(user, %{}, workspace["id"])
    [card] = published["cards"]

    # Six full cards: the most a briefing holds.
    full =
      Map.put(
        published,
        "cards",
        for(
          n <- 1..6,
          do: %{card | "id" => "card-#{n}", "items" => List.duplicate(hd(card["items"]), 3)}
        )
      )

    Repo.update_all(from(p in Comma.Data.RecommendationProfile, where: p.id == ^profile.id),
      set: [snapshot: full]
    )

    for title <- ["Call Wei", "Open Kingdee for Xiao", "Send the quote", "Book the room"] do
      assert {:ok, _} = Recommendations.add_item(user, %{}, workspace["id"], %{"title" => title})
    end

    assert {:ok, %{"snapshot" => snapshot}} = Recommendations.get(user, %{}, workspace["id"])
    assert :ok = Comma.RecommendationContract.validate(snapshot)
    assert ["routine-added" | rest] = Enum.map(snapshot["cards"], & &1["id"])
    assert length(rest) == 5
    # All four added matters stay; the briefing's own rows give way.
    [added | generated] = snapshot["cards"]
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert Enum.map(added["items"], & &1["id"]) ==
             Enum.map(Recommendations.added_items(profile), &("added-" <> &1["id"]))

    assert length(added["items"]) == 4
    assert Enum.sum(Enum.map(generated, &length(&1["items"]))) == 14
  end

  test "an unusable Router answer fails the run and keeps the last briefing" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "release",
        "title" => "Release checks",
        "url" => "https://linear.app/team/issue/release",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    {:ok, %{"snapshot" => previous}} = Recommendations.get(user, %{}, workspace["id"])

    # Returned rows that all fail validation, then a failed provider call.
    for mode <- [:unknown_rows, :failed] do
      DraftLLM.mode(mode)
      {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
      assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
      assert {:ok, %{run: %{status: "failed"}}} = Recommendations.run_context(run["id"])

      assert {:ok, %{"state" => "stale", "snapshot" => ^previous}} =
               Recommendations.get(user, %{}, workspace["id"])
    end
  end

  test "the Router can decide that no candidate is work" do
    {user, workspace, _profile, _token, _connection} = member_fixture!()

    member_response([
      %{
        "id" => "none",
        "title" => "No work",
        "url" => "https://linear.app/team/issue/none",
        "assignee" => %{"id" => "viewer"},
        "state" => %{"type" => "started"}
      }
    ])

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [_request] = DraftLLM.requests()

    assert {:ok, %{"state" => "fresh", "snapshot" => %{"cards" => []}}} =
             Recommendations.get(user, %{}, workspace["id"])
  end

  test "a lost source collection resumes and schedules its successor without replacing live work" do
    {user, workspace, _profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    args = %{"group_id" => workspace["default_group_id"], "user_id" => user["id"]}
    worker = "CommaWeb.MemberSourceIngest"
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(user, %{}, args["group_id"])

    query = from(j in Oban.Job, where: j.worker == ^worker and j.args == ^args)
    job = Comma.Repo.one!(query)

    Comma.Repo.update_all(query,
      set: [
        queue: "proactive_recovery",
        state: "executing",
        attempt: 3,
        max_attempts: 3,
        attempted_at: DateTime.add(SystemsClock.utc_now(), -481, :second)
      ]
    )

    # Home entry joins the orphan until the recovery owner releases it.
    assert :ok = CommaWeb.MemberSourceIngest.enqueue(user, %{}, args["group_id"])
    assert Comma.Repo.one!(query).id == job.id

    live =
      %Oban.Job{
        worker: "CommaWeb.ProactiveCheck",
        queue: "comma_external",
        args: %{"profile_id" => SystemsRuntime.Proc.uuid()},
        state: "executing",
        attempted_at: SystemsClock.utc_now(),
        attempt: 1,
        max_attempts: 3
      }
      |> Comma.Repo.insert!()

    assert {1, [%{id: id, max_attempts: 4}]} =
             Comma.ObanPlugins.OperationLifeline.rescue_recommendation_jobs(
               Oban.config(Comma.Oban),
               1
             )

    assert id == job.id
    assert Comma.Repo.get!(Oban.Job, live.id).state == "executing"
    # Oban computes schedule_in from the real wall clock.
    before_drain = DateTime.utc_now()
    assert %{success: 1, failure: 0} = Oban.drain_queue(Comma.Oban, queue: :proactive_recovery)
    after_drain = DateTime.utc_now()
    assert Comma.Repo.get!(Oban.Job, job.id).state == "completed"

    assert [successor] =
             all_enqueued(worker: CommaWeb.MemberSourceIngest, args: args)

    assert successor.state == "scheduled"
    # Scheduled 900 s after the moment the drain completed the job.
    assert DateTime.diff(successor.scheduled_at, before_drain, :microsecond) >= 900_000_000
    assert DateTime.diff(successor.scheduled_at, after_drain, :microsecond) <= 900_000_000
  end
end
