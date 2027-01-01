defmodule CommaWeb.RecommendationRuntime do
  @moduledoc "Coordinates durable Routine work without running a conversational Agent."

  require Logger
  alias Comma.{Recommendations, RecommendationDraft, Repo}
  alias Comma.Data.RecommendationProfile
  alias Comma.Workers.{RecommendationGenerate, RecommendationReconcile}

  alias CommaWeb.{
    MemberSourceIngest,
    RecommendationCardAuthor,
    RecommendationRenderer
  }

  alias SalixAgent.AgentControl

  def read(ctx), do: read(%{}, ctx)
  def read(args, ctx), do: CommaWeb.ProactiveRoutine.read(args, ctx)
  def dismiss(args, ctx), do: CommaWeb.ProactiveRoutine.dismiss(args, ctx)
  def add(args, ctx), do: CommaWeb.ProactiveRoutine.add(args, ctx)
  def remove_added(args, ctx), do: CommaWeb.ProactiveRoutine.remove_added(args, ctx)

  def ensure(user, session, workspace, timezone \\ nil, opts \\ []) do
    with {:ok, envelope} <-
           Recommendations.get(user, session, workspace["id"], timezone, opts),
         {:ok, profile} <- Recommendations.get_runtime_profile(workspace["id"], user["id"]),
         {:ok, _} <- Recommendations.enqueue_source_sync(profile.id),
         {:ok, _} <- enqueue_reconcile(profile.id) do
      {:ok, CommaWeb.ProactiveRoutine.project(envelope, workspace)}
    end
  end

  def reconcile(user, _session, workspace) do
    with {:ok, profile} <- Recommendations.get_runtime_profile(workspace["id"], user["id"]),
         :ok <- CommaWeb.RecommendationSchedule.reconcile(profile.id) do
      if Comma.MemberSourceItems.enabled_source_ids(profile) != [] do
        MemberSourceIngest.wake(workspace["default_group_id"], profile.user_id)
      end

      {:ok, profile}
    end
  end

  defp enqueue_reconcile(profile_id) do
    %{profile_id: profile_id}
    |> RecommendationReconcile.new(unique: [period: 300, fields: [:worker, :args]])
    |> then(&Oban.insert(Comma.Oban, &1))
  end

  def reconcile_profile(profile_id, opts \\ []) do
    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         :ok <- CommaWeb.RecommendationSchedule.reconcile(profile.id) do
      if opts[:retire_renderer],
        do: CommaWeb.RecommendationSchedule.retire_renderer(profile.id),
        else: :ok
    else
      nil -> :ok
      {:error, _} = error -> error
    end
  end

  def sync_sources(profile_id, opts \\ []) do
    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         {:ok, workspace} <- authorized_workspace(profile),
         {:ok, sources} <-
           CommaWeb.RecommendationSources.discover(
             workspace,
             profile.user_id,
             Recommendations.relevance_mode(profile),
             profile.sources
           ),
         {:ok, updated} <- Recommendations.reconcile_discovered_sources(profile.id, sources) do
      if updated.source_revision != profile.source_revision and
           Comma.MemberSourceItems.enabled_source_ids(updated) != [] do
        MemberSourceIngest.wake(workspace["default_group_id"], profile.user_id)
      end

      case {opts[:refresh_token], updated.source_revision == profile.source_revision} do
        {token, true} when is_binary(token) ->
          Recommendations.begin_confirmation_refresh(profile.id, token)

        _ ->
          :ok
      end
    else
      nil -> :ok
      {:error, _} = error -> error
    end
  end

  defdelegate begin_schedule_occurrence(profile_id, schedule_id, scheduled_for),
    to: Recommendations

  def refresh_sources(profile_id, revision) do
    case Recommendations.begin_source_refresh(profile_id, revision) do
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, _} = error -> error
    end
  end

  def prepare_refresh(user, session, workspace, timezone \\ nil) do
    case ensure(user, session, workspace, timezone) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def reset_for_mode_change(user, session, workspace) do
    with {:ok, _} <- ensure(user, session, workspace),
         {:ok, profile} <-
           Recommendations.reset_sources_for_mode_change(user, session, workspace["id"]) do
      case sync_sources(profile.id) do
        {:error, {:composio_source_discovery_failed, :not_configured}} -> :ok
        other -> other
      end
    end
  end

  def generate(run_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    result =
      with {:ok, %{run: run, profile: profile}} <- Recommendations.run_context(run_id),
           true <- run.status in ~w(pending running),
           {:ok, workspace} <-
             stage(authorized_workspace(profile), :workspace_unavailable),
           remaining = RecommendationGenerate.remaining_ms(run),
           true <- remaining > 0,
           :ok <- scheduled_billing_ready(run, workspace, profile),
           {:ok, collection} <-
             stage(
               collect(
                 workspace,
                 profile,
                 run,
                 min(remaining, Comma.RecommendationBudgets.source_collection_timeout_ms())
               ),
               :source_collection_failed
             ),
           collection =
             collection
             |> CommaWeb.RecommendationMailTasks.prepare(workspace)
             |> MemberSourceIngest.keep_mail(),
           collection = alert_identity_failures(collection, run),
           :ok <- usable_sources(collection),
           {:ok, run} <-
             Recommendations.record_source_evidence(run_id, collection.facts, collection.failures),
           # A dismissed item is no reference, so the model cannot select it.
           evidence = undismissed(profile, run.source_evidence, collection.facts),
           locale = routine_locale(workspace, profile.user_id, run),
           context =
             collection
             |> MemberSourceIngest.context(evidence)
             |> CommaWeb.ProactiveRoutine.prioritize_candidates(workspace)
             |> Map.put(:locale, locale),
           remaining = RecommendationGenerate.remaining_ms(run),
           true <- remaining > 0,
           {:ok, draft, metadata} <-
             render(
               workspace,
               profile,
               run,
               collection,
               context,
               remaining
             ),
           {draft, briefs, metadata} =
             author_cards(workspace, profile, run, context, draft, evidence, metadata),
           {:ok, snapshot} <-
             RecommendationDraft.compile(
               draft,
               context,
               run,
               collection.failures,
               locale: locale,
               briefs: briefs
             ),
           snapshot = CommaWeb.ProactiveRoutine.attach(snapshot, collection.facts),
           snapshot = CommaWeb.RecommendationMailTasks.project(snapshot, collection.facts),
           :ok <- Comma.RecommendationContract.validate(snapshot),
           {:ok, _workspace} <- stage(authorized_workspace(profile), :workspace_unavailable),
           {:ok, {outcome, _}} <-
             Recommendations.publish(
               run_id,
               snapshot,
               generation_metrics(run, collection, context, metadata)
             ) do
        Logger.info(
          "routine_generation " <>
            Jason.encode!(
              Map.merge(metadata, %{
                "runId" => run_id,
                "locale" => locale,
                "outcome" => to_string(outcome),
                "durationMs" => SystemsClock.monotonic_time(:millisecond) - started,
                "sourceCount" => length(collection.facts),
                "sourceCollectionMs" => collection.duration_ms,
                "sourceFailureCount" => length(collection.failures)
              })
            )
        )

        if outcome == :published and run.trigger == "schedule" do
          _ =
            CommaWeb.ProactiveMorningBrief.maybe_enqueue(
              profile,
              run,
              locale
            )
        end

        :ok
      else
        false -> {:error, :recommendation_run_timed_out}
        {:error, :run_already_finished} -> :ok
        {:error, _} = error -> error
      end

    # The same bounded reason `Recommendations.fail/2` stores; never source content.
    case result do
      {:error, reason} ->
        Logger.warning(
          "routine_generation " <>
            Jason.encode!(%{
              "runId" => run_id,
              "outcome" => "failed",
              "reason" => reason |> inspect(limit: 3) |> String.slice(0, 240),
              "durationMs" => SystemsClock.monotonic_time(:millisecond) - started
            })
        )

      :ok ->
        :ok
    end

    result
  end

  # Routine runs read the member source item pool, the only member read path. A
  # scheduled run accepts items the collection chain read within its interval;
  # a run the member asked for, or one after a source change, reads again when
  # the pool is older than a minute.
  defp collect(workspace, profile, run, timeout_ms),
    do:
      MemberSourceIngest.collection(workspace, profile,
        max_age_s: if(run.trigger == "schedule", do: MemberSourceIngest.interval_s(), else: 60),
        collection_timeout_ms: timeout_ms
      )

  defp scheduled_billing_ready(
         %{trigger: "schedule"},
         workspace,
         %RecommendationProfile{id: profile_id}
       ) do
    if CommaWeb.ProactiveCheck.billing_cooldown_active?(profile_id) do
      CommaWeb.ProactiveCheck.Cooldowns.billing_recovery(workspace)
    else
      :ok
    end
  end

  defp scheduled_billing_ready(_run, _workspace, _profile), do: :ok

  defp author_cards(
         workspace,
         profile,
         run,
         context,
         %{"selected" => [_ | _] = selected} = draft,
         evidence,
         metadata
       ) do
    remaining = RecommendationGenerate.remaining_ms(run)

    with true <- remaining >= RecommendationCardAuthor.min_budget_ms(),
         {:ok, model} <- model(RecommendationRenderer.agent_id(workspace, run)),
         delivery_modes = RecommendationCardAuthor.delivery_modes(workspace, profile),
         {:ok, %{briefs: briefs, suppressed_ids: suppressed}, brief_meta} <-
           RecommendationCardAuthor.author(
             workspace,
             model,
             profile,
             run,
             context,
             draft,
             delivery_modes,
             evidence,
             remaining,
             fallback: run.trigger == "schedule"
           ) do
      kept = Enum.reject(selected, &MapSet.member?(suppressed, &1["id"]))
      {Map.put(draft, "selected", kept), briefs, Map.merge(metadata, brief_meta)}
    else
      false ->
        {draft, %{}, metadata}

      {:error, reason} ->
        Logger.warning(
          "routine_card_authoring_fallback " <>
            Jason.encode!(%{
              "runId" => run.id,
              "reason" => reason |> inspect(limit: 2) |> String.slice(0, 160)
            })
        )

        {draft, %{}, metadata}
    end
  end

  defp author_cards(_workspace, _profile, _run, _context, draft, _evidence, metadata),
    do: {draft, %{}, metadata}

  @doc false
  def undismissed(profile, evidence, facts) do
    updated_at_by_source =
      Map.new(facts || [], fn fact ->
        {fact["sourceId"], fact["itemUpdatedAtMs"] || %{}}
      end)

    prior_urls_by_source =
      Map.new(facts || [], fn fact ->
        {fact["sourceId"], fact["priorUrls"] || %{}}
      end)

    Map.new(evidence || %{}, fn {source_id, urls} ->
      item_timestamps = Map.get(updated_at_by_source, source_id, %{})
      prior_by_url = Map.get(prior_urls_by_source, source_id, %{})

      {source_id,
       Enum.reject(urls, fn url ->
         ts = Map.get(item_timestamps, url)

         Recommendations.dismissed_any?(
           profile,
           source_id,
           [url | Map.get(prior_by_url, url, [])],
           ts
         )
       end)}
    end)
  end

  # All public envelope paths call this through the existing runtime boundary.
  # No provider request runs here: the live consent/binding records fence reads.
  def member_subjects_valid?(profile, subjects) when is_map(subjects) do
    with {:ok, workspace} <- authorized_workspace(profile) do
      Enum.all?(subjects, fn {source_id, subject} ->
        source =
          Enum.find(profile.sources, &(&1["connectionId"] == source_id and &1["enabled"] == true))

        is_map(subject) and is_map(source) and
          current_subject?(workspace, profile.user_id, source, subject)
      end)
    else
      _ -> false
    end
  end

  def member_subjects_valid?(_profile, _subjects), do: false

  defp current_subject?(workspace, user_id, %{"kind" => "composio"} = source, subject),
    do:
      CommaWeb.RecommendationComposioMemberSource.current_subject?(
        workspace,
        user_id,
        source,
        subject
      )

  defp current_subject?(workspace, user_id, source, subject),
    do:
      CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source) == {:ok, subject}

  defp routine_locale(workspace, user_id, run) do
    locale = Comma.Accounts.locale(user_id)

    case run do
      %{trigger: "agent_tool", source_message_id: "locale:" <> _} -> locale
      _ -> home_locale(workspace, user_id, locale)
    end
  end

  defp home_locale(workspace, user_id, fallback) do
    group_id = workspace["default_group_id"]

    with true <- CommaWeb.ProactiveOwner.personal_workspace_owner?(workspace, user_id),
         {:ok, group} <- SalixIM.GroupDirectory.get_group(group_id, workspace["salix_tenant_id"]),
         {:ok, home} <- SalixIM.ConversationIds.group_router(group) do
      CommaWeb.ProactiveOwnerContext.resolve_home_locale(group_id, home, [], fallback)
    else
      _ -> fallback
    end
  rescue
    _ -> fallback
  catch
    :exit, _ -> fallback
  end

  defp render(workspace, profile, run, collection, context, remaining) do
    if Comma.RecommendationMemberSelection.candidates(context) == [] do
      {:ok, %{"selected" => []}, %{"inputBytes" => 0, "modelDurationMs" => 0}}
    else
      if run.trigger == "schedule" do
        remaining = min(remaining, RecommendationGenerate.remaining_ms(run))

        if remaining > 0 do
          case CommaWeb.ProactiveModel.run_with_fallback(
                 workspace,
                 remaining,
                 fn model, remaining_ms ->
                   RecommendationRenderer.render(
                     workspace,
                     model,
                     profile,
                     run,
                     collection,
                     context,
                     remaining_ms
                   )
                 end,
                 caller: "recommendation_runtime",
                 agent_id: RecommendationRenderer.agent_id(workspace, run)
               ) do
            {:error, :recommendation_model_unavailable} ->
              {:error, :model_configuration_unavailable}

            other ->
              other
          end
        else
          {:error, :recommendation_run_timed_out}
        end
      else
        with {:ok, model} <-
               stage(
                 model(RecommendationRenderer.agent_id(workspace, run)),
                 :model_configuration_unavailable
               ),
             remaining = min(remaining, RecommendationGenerate.remaining_ms(run)),
             true <- remaining > 0 do
          RecommendationRenderer.render(
            workspace,
            model,
            profile,
            run,
            collection,
            context,
            remaining
          )
        else
          false -> {:error, :recommendation_run_timed_out}
          error -> error
        end
      end
    end
  end

  # The relevance baseline: counts and sizes of what one run read, offered the
  # model, and paid for. It holds no source content. The run freezes its mode.
  defp generation_metrics(run, collection, context, metadata) do
    %{
      "variant" => run.relevance_mode,
      "collectionDurationMs" => collection.duration_ms,
      "sources" => %{
        "collected" => length(collection.facts),
        "failed" => length(collection.failures)
      },
      "bound" => Map.new(collection.facts, &{&1["sourceId"], &1["bound"]}),
      "references" => map_size(context.references),
      "model" =>
        Map.take(
          metadata,
          ~w(inputBytes modelDurationMs usage)
        )
    }
  end

  # A durable request may outlive its account or workspace access. Existing
  # account/membership records remain the authority at execution and publication.
  defp authorized_workspace(profile) do
    with {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id) do
      Comma.Workspaces.authorize(user, %{}, profile.workspace_id)
    else
      _ -> {:error, :forbidden}
    end
  end

  # A missing member stamp is a system fault, not something the member can fix.
  # The source is skipped and this line is the alert.
  defp alert_identity_failures(%{failures: failures} = collection, run) do
    for %{"class" => "identity"} = failure <- failures do
      Logger.warning(
        "routine_source_identity_missing " <>
          Jason.encode!(%{
            "runId" => run.id,
            "appId" => failure["appId"],
            "sourceId" => failure["sourceId"]
          })
      )
    end

    collection
  end

  defp usable_sources(%{facts: [], failures: [_ | _] = failures}) do
    if Enum.any?(failures, &(&1["class"] == "identity")),
      do: {:error, :member_identity_required},
      else: {:error, :source_collection_failed}
  end

  defp usable_sources(_), do: :ok
  defp stage({:ok, _} = ok, _reason), do: ok
  defp stage({:error, _}, reason), do: {:error, reason}

  # Legacy hidden `comma_recommendation` agents remain fail-closed.
  def authorize_tool(_ctx, _name, _args), do: {:error, :forbidden}
  def authorize_disclosure(_ctx, _name), do: {:error, :forbidden}

  @doc """
  The model of a Routine or proactive judgment: the model choice of the Agent
  it runs as (`SalixAgent.AgentModel`).
  """
  def model(agent_id) do
    with {:ok, record} <- AgentControl.get_record(agent_id),
         {:ok, choice, _source} <- SalixAgent.AgentModel.execution_choice(record) do
      {:ok, choice}
    else
      _ -> {:error, :recommendation_model_unavailable}
    end
  end
end
