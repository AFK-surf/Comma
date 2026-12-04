defmodule CommaWeb.MemberSourceIngest do
  @moduledoc """
  Collects one owner's member sources into the member source item pool, then
  queues the pool's consumers when items arrived, changed or still wait.

  Collection reuses the Routine member collector and its official-API reads.
  It runs every 15 minutes, when Routine needs newer items, and when a provider
  trigger signals that one source changed (`CommaWeb.MemberSourceTriggers`).
  """
  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 3,
    unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]

  require Logger
  import Ecto.Query, only: [from: 2]
  alias Comma.{MemberSourceItems, RecommendationDraft, RecommendationMemberSelection}
  alias Comma.Recommendations
  alias Comma.Data.RecommendationProfile
  alias CommaWeb.{HomeMail, MemberSourceTriggers, Proactive, ProactiveCheck, ProactiveWatch}
  alias CommaWeb.{RecommendationRuntime, RecommendationSourceCollector}

  # One collection per owner every 15 minutes: at most 96 bounded member
  # collections a day. Consumers call a model only for new or changed items.
  @interval_s 15 * 60

  def interval_s, do: @interval_s

  # Home entry starts the chain and never a second one: it joins any waiting or
  # running collection. The chain continues while the owner holds the
  # workspace; a later entry restarts a chain that stopped.
  def enqueue(user, session, group) do
    with {:ok, workspace} <- Comma.Workspaces.authorize_group(user, session, group),
         true <- workspace["owner_user_id"] == user["id"],
         {:ok, _job} <- insert(%{"group_id" => group, "user_id" => user["id"]}) do
      :ok
    else
      false -> {:error, :comma_owner_authority_required}
      error -> error
    end
  end

  @doc """
  Schedules one read of a single source at `at`, after its provider signaled
  a change. A read that already waits for the source absorbs the signal.
  """
  def enqueue_source(profile_id, source_id, at) do
    insert(%{"profile_id" => profile_id, "source_id" => source_id},
      scheduled_at: at,
      unique: [period: :infinity, fields: [:worker, :args], states: [:available, :scheduled]]
    )
  end

  @impl Oban.Worker
  def timeout(_job), do: 120_000

  @impl Oban.Worker
  def backoff(_job), do: 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id, "source_id" => source_id}}) do
    # Every line of this job names whose source it reads.
    Logger.metadata(profile_id: profile_id, source_id: source_id)

    with %RecommendationProfile{} = profile <- Comma.Repo.get(RecommendationProfile, profile_id),
         Logger.metadata(user_id: profile.user_id, workspace_id: profile.workspace_id),
         {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id),
         {:ok, workspace} <- Comma.Workspaces.authorize(user, %{}, profile.workspace_id),
         true <- workspace["owner_user_id"] == profile.user_id,
         {:ok, true} <- Proactive.automatic?(workspace["default_group_id"], profile.user_id) do
      case ingest(workspace, profile.user_id, source_ids: [source_id], proactive: true) do
        {:ok, outcome} ->
          Logger.info("member_source_ingest signal outcome=#{inspect(outcome)}")

        {:error, reason} ->
          Logger.warning("member_source_ingest signal failed reason=#{inspect(reason, limit: 3)}")
      end

      :ok
    else
      # The profile or the owner's access is gone, or the owner turned
      # automatic messages off. Nothing is read.
      _ -> :ok
    end
  end

  def perform(%Oban.Job{args: %{"group_id" => group, "user_id" => owner}}) do
    # Every line of this job names whose collection it is.
    Logger.metadata(user_id: owner, group_id: group)

    with {:ok, workspace, ctx, home} <- HomeMail.context(%{"id" => owner}, %{}, group),
         Logger.metadata(workspace_id: workspace["id"]),
         true <- workspace["owner_user_id"] == owner,
         # This chain replaced the default proactive Loops; they converge here.
         :ok <- ProactiveWatch.retire_defaults(ctx, owner),
         # The chain collects for the owner's automatic messages. While they are
         # off it stops; turning them on starts it again.
         {:ok, true} <- Proactive.automatic?(group, owner) do
      # Task matters the owner already answered in the Task close here.
      CommaWeb.ProactiveTask.reconcile(ctx, home, owner)

      case ingest(workspace, owner, proactive: true) do
        {:ok, outcome} ->
          Logger.info("member_source_ingest outcome=#{inspect(outcome)}")

        {:error, reason} ->
          Logger.warning("member_source_ingest failed reason=#{inspect(reason, limit: 3)}")
          # The notebook shows the failed read.
          CommaWeb.ProactiveNotebook.enqueue(group, owner)
      end

      # The running collection is incomplete itself, so its successor is unique
      # only among scheduled collections. Two chains that meet there merge.
      with {:ok, _job} <-
             insert(%{"group_id" => group, "user_id" => owner},
               schedule_in: @interval_s,
               unique: [period: :infinity, fields: [:worker, :args], states: [:scheduled]]
             ),
           do: :ok
    else
      # The owner no longer holds this workspace or turned automatic messages
      # off. The chain stops.
      false -> :ok
      {:ok, false} -> :ok
      {:error, reason} when reason in [:forbidden, :not_found] -> :ok
      error -> error
    end
  end

  defp insert(args, opts \\ []), do: args |> new(opts) |> then(&Oban.insert(Comma.Oban, &1))

  @doc """
  Collects the member's enabled sources once and records them in the pool.
  This is the only member source read path; Routine and every consumer read
  the pool. Options: `:source_ids` reads only those enabled sources,
  `proactive: true` (the owner has automatic messages on) keeps the source
  triggers and queues the proactive consumer, and the collector's
  `:collection_timeout_ms`.
  """
  def ingest(workspace, owner, opts \\ []) do
    with {:ok, profile} <- Recommendations.get_runtime_profile(workspace["id"], owner),
         "member" <- Recommendations.relevance_mode(profile),
         enabled = MemberSourceItems.enabled_source_ids(profile),
         read = Enum.filter(enabled, &(is_nil(opts[:source_ids]) or &1 in opts[:source_ids])) do
      if enabled == [] and not MemberSourceItems.has_pooled_data?(profile.id) do
        if opts[:proactive] == true do
          # The portrait, glossary, and web radar can still learn from Home
          # messages, memory notes, and Tasks even without external sources.
          CommaWeb.MemberPortrait.enqueue(profile)
          CommaWeb.ProactiveWebRadar.enqueue(profile)
          CommaWeb.MemberGlossary.enqueue(workspace["id"])
        end

        {:ok, %{new: 0, changed: 0}}
      else
        states_before =
          if opts[:proactive] == true, do: MemberSourceItems.states(profile.id), else: []

        with {:ok, collection} <- read(workspace, profile, owner, read, opts),
             {:ok, counts} <- record(profile.id, pool(collection), enabled) do
          # Triggers and the proactive consumer serve the owner's automatic
          # messages. Arrivals that Routine records wait for the next chain run.
          if opts[:proactive] == true do
            if enabled != [], do: MemberSourceTriggers.ensure(workspace, profile.id)
            # The portrait tells the consumer which arrivals are the owner's.
            CommaWeb.MemberPortrait.enqueue(profile)
            # Low-frequency public web mention radar for watched portrait terms.
            CommaWeb.ProactiveWebRadar.enqueue(profile)
            # The same day's glossary refresh reads the same Home conversation.
            CommaWeb.MemberGlossary.enqueue(workspace["id"])
            # What the owner left open in their own Slack messages, for the notebook.
            if has_enabled_slack?(profile), do: CommaWeb.OpenThreads.enqueue(profile)

            # The notebook shows source status and hourly read timestamps; skip
            # re-enqueueing when an unchanged same-hour poll cannot alter it.
            if notebook_dirty?(
                 states_before,
                 enabled,
                 collection,
                 counts,
                 profile.timezone,
                 SystemsClock.utc_now()
               ) do
              CommaWeb.ProactiveNotebook.enqueue(workspace["default_group_id"], owner)
            end

            if enabled != [] and
                 (MemberSourceItems.pending?(profile.id) or
                    CommaWeb.ProactiveMeetingPrep.due?(profile.id)),
               do: with({:ok, _job} <- ProactiveCheck.enqueue(profile.id), do: {:ok, counts}),
               else: {:ok, counts}
          else
            {:ok, counts}
          end
        end
      end
    else
      "generic" -> {:ok, :idle}
      {:error, :not_found} -> {:ok, :idle}
    end
  end

  @doc false
  def notebook_dirty?(states_before, enabled, collection, counts, timezone, now) do
    cond do
      enabled == [] ->
        true

      counts.new > 0 or counts.changed > 0 ->
        true

      List.wrap(collection[:failures]) != [] ->
        true

      states_before == [] ->
        true

      MapSet.new(states_before, & &1.source_id) != MapSet.new(enabled) ->
        true

      Enum.any?(states_before, fn state ->
        not is_nil(state.failure) or is_nil(state.collected_at) or
            hour_bucket(state.collected_at, timezone) != hour_bucket(now, timezone)
      end) ->
        true

      true ->
        false
    end
  end

  defp has_enabled_slack?(%RecommendationProfile{sources: sources}) do
    Enum.any?(sources || [], fn source ->
      source["enabled"] == true and
        (source["appId"] == "slack" or source["toolkit"] == "slack")
    end)
  end

  defp hour_bucket(%DateTime{} = at, timezone) do
    tz = if is_binary(timezone) and timezone != "", do: timezone, else: "Etc/UTC"

    shifted =
      case DateTime.shift_zone(at, tz) do
        {:ok, dt} -> dt
        _ -> at
      end

    {shifted.year, shifted.month, shifted.day, shifted.hour}
  end

  # Binding checks and recording share the lock used by settings and source
  # purges. A read that completed before a rebind cannot restore old evidence.
  defp record(profile_id, collection, enabled) do
    Comma.Repo.transaction(fn ->
      profile =
        Comma.Repo.one!(
          from(p in RecommendationProfile, where: p.id == ^profile_id, lock: "FOR UPDATE")
        )

      collected =
        Map.filter(collection.collected, fn {id, source} ->
          RecommendationRuntime.member_subjects_valid?(profile, %{id => source["subject"]})
        end)

      withdrawn = Map.keys(collection.collected) -- Map.keys(collected)

      :ok =
        MemberSourceItems.retain_sources(
          profile.id,
          MemberSourceItems.enabled_source_ids(profile) -- withdrawn
        )

      {:ok, counts} =
        MemberSourceItems.record(profile_id, %{collection | collected: collected}, enabled)

      counts
    end)
  end

  defp read(_workspace, _profile, _owner, [], _opts), do: {:ok, %{facts: [], failures: []}}

  defp read(workspace, profile, owner, source_ids, opts),
    do:
      RecommendationSourceCollector.collect(
        workspace,
        with_targets(
          workspace,
          Enum.filter(profile.sources, &(&1["connectionId"] in source_ids))
        ),
        opts |> Keyword.take([:collection_timeout_ms]) |> Keyword.put(:member_user_id, owner)
      )

  @doc """
  The pool's current items in the collection shape Routine consumes. Options:
  `:max_age_s` and the collector's `:collection_timeout_ms`.
  """
  def collection(workspace, profile, opts) do
    started = SystemsClock.monotonic_time(:millisecond)

    with {:ok, sources} <-
           pooled(workspace, profile, MemberSourceItems.enabled_source_ids(profile), opts) do
      {:ok,
       %{
         facts: for(%{collected: true} = source <- sources, do: fact(source)),
         failures:
           for(
             %{state: %{failure: %{} = failure} = state} <- sources,
             do: Map.put(failure, "sourceId", state.source_id)
           ),
         duration_ms: SystemsClock.monotonic_time(:millisecond) - started
       }}
    end
  end

  # The owner's portrait names where their work is reported; the Slack and
  # GitHub reads add those places hourly (`CommaWeb.MemberPortrait.targets/1`).
  defp with_targets(workspace, sources) do
    targets =
      workspace |> CommaWeb.MemberPortrait.statements() |> CommaWeb.MemberPortrait.targets()

    now = SystemsClock.utc_now()
    Enum.map(sources, &CommaWeb.MemberPortrait.with_targets(&1, targets, now))
  end

  # The pool is collected again first when an enabled source was not attempted
  # within `:max_age_s` or its latest attempt failed, as every run retried
  # failed sources. Items read under an account binding the member has since
  # changed are also read again: publication would reject them.
  defp pooled(workspace, profile, enabled, opts) do
    sources = current(profile.id, enabled)

    if enabled == [] or
         (MemberSourceItems.fresh?(profile.id, enabled, opts[:max_age_s]) and
            Enum.all?(sources, & &1.collected) and
            RecommendationRuntime.member_subjects_valid?(profile, subjects(sources))) do
      {:ok, sources}
    else
      with {:ok, _} <-
             ingest(workspace, profile.user_id, Keyword.take(opts, [:collection_timeout_ms])),
           do: {:ok, current(profile.id, enabled)}
    end
  end

  defp current(profile_id, enabled),
    do: Enum.filter(MemberSourceItems.current(profile_id), &(&1.state.source_id in enabled))

  defp subjects(sources),
    do:
      for(
        %{collected: true, state: %{subject: %{} = subject} = state} <- sources,
        into: %{},
        do: {state.source_id, subject}
      )

  # One pooled source as a collected fact. Consented mail keeps identities the
  # mail Task projection and Routine attention items read. Items already settled
  # as resolved, dismissed, duplicate or unowned at this version are left out so
  # Routine never re-recommends closed work.
  defp fact(%{state: state, items: items}) do
    eligible = Enum.filter(items, &SalixStore.ProactiveKernel.routine_candidate?(&1.attention))

    %{
      "sourceId" => state.source_id,
      "appId" => state.toolkit,
      "toolkit" => state.toolkit,
      "appName" => state.app,
      "memberSubject" => state.subject,
      "bound" => state.bound,
      "items" => Enum.map(eligible, &candidate/1),
      "data" =>
        if(state.toolkit in ~w(gmail outlook),
          do: %{
            "messages" =>
              Enum.map(eligible, fn item ->
                %{
                  "webUrl" => item.url,
                  "threadId" => item.provider_ids["threadId"],
                  "messageId" => item.provider_ids["messageId"]
                }
              end)
          },
          else: %{}
        )
    }
  end

  defp candidate(item),
    do: %{
      "title" => item.title,
      "url" => item.url,
      "excerpt" => item.excerpt,
      "relationship" => item.relationship,
      "recipient" => item.recipient,
      "context" => item.context,
      "facts" => item.facts,
      "quote" => item.quote,
      "sourceVersion" => item.fingerprint
    }

  @doc """
  After the mail Task projection removed handled or finished mail, the pooled
  mail candidates follow the mail that remains.
  """
  def keep_mail(collection) do
    facts =
      Enum.map(collection.facts, fn
        %{"toolkit" => toolkit, "items" => items, "data" => data} = fact
        when toolkit in ~w(gmail outlook) ->
          urls = MapSet.new(data["messages"] || [], & &1["webUrl"])
          Map.put(fact, "items", Enum.filter(items, &MapSet.member?(urls, &1["url"])))

        fact ->
          fact
      end)

    %{collection | facts: facts}
  end

  @doc """
  The member context of a pooled collection. As in collection, an item is a
  candidate only when the run admitted its URL as evidence of its source.
  """
  def context(collection, evidence),
    do:
      RecommendationDraft.prepare_pool(
        Enum.map(collection.facts, fn fact ->
          admitted = MapSet.new(evidence[fact["sourceId"]] || [])

          %{
            source: Map.take(fact, ~w(sourceId toolkit appName)),
            items: Enum.filter(fact["items"] || [], &MapSet.member?(admitted, &1["url"]))
          }
        end)
      )

  # The pool's view of one collection: each collected source with its
  # normalized candidates and any partial-read warning, and each failed source.
  defp pool(collection) do
    failures =
      Map.new(collection.failures, &{&1["sourceId"], Map.take(&1, ~w(appId class message))})

    items = items(collection.facts)

    collected =
      Map.new(collection.facts, fn fact ->
        {fact["sourceId"],
         %{
           "toolkit" => fact["toolkit"],
           "app" => fact["appName"],
           "subject" => fact["memberSubject"],
           "bound" => fact["bound"],
           "warning" => failures[fact["sourceId"]],
           "items" => items[fact["sourceId"]] || []
         }}
      end)

    %{collected: collected, failed: Map.drop(failures, Map.keys(collected))}
  end

  @doc """
  Every admitted member candidate of each collected source, normalized once,
  as pool item attributes grouped by source ID.
  """
  def items(facts) do
    context = RecommendationDraft.prepare(facts, Recommendations.source_evidence(facts), "member")

    context
    |> RecommendationMemberSelection.candidates()
    |> Enum.flat_map(fn candidate ->
      fact = context.sources[candidate["source"]]

      if is_binary(fact["sourceId"]) and is_binary(candidate["url"]),
        do: [{fact["sourceId"], item(candidate, fact)}],
        else: []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp item(candidate, fact) do
    prompt_context = RecommendationDraft.prompt_context(candidate)

    provider_ids = provider_ids(fact, candidate["url"])

    %{
      "item_key" => digest(candidate["url"]),
      "toolkit" => fact["toolkit"],
      "app" => fact["appName"],
      "url" => candidate["url"],
      "title" => candidate["title"],
      "excerpt" => candidate["excerpt"],
      "context" => candidate["context"],
      "prompt_context" => prompt_context,
      "quote" => candidate["quote"],
      "relationship" => candidate["relationship"],
      "recipient" => candidate["recipient"],
      "facts" => candidate["facts"] || %{},
      "provider_ids" => provider_ids
    }
  end

  @doc false
  # Preserve a Graph id only when the original, collected resource's webUrl
  # exactly matches the admitted candidate. Never decode an id from the URL.
  def provider_ids(fact, url) do
    data = mail_data(fact["data"])

    mail =
      if fact["toolkit"] in ~w(gmail outlook),
        do: Enum.find(data["messages"] || [], &(is_map(&1) and &1["webUrl"] == url)) || %{},
        else: %{}

    event =
      if fact["toolkit"] == "outlook",
        do: Enum.find(data["items"] || [], &(is_map(&1) and &1["webUrl"] == url)) || %{},
        else: %{}

    Map.take(mail, ~w(threadId messageId))
    |> Map.merge(if(is_binary(event["id"]), do: %{"eventId" => event["id"]}, else: %{}))
  end

  # A bounded collection wraps large source data; the mail list is inside.
  defp mail_data(%{"_comma" => %{}, "value" => %{} = value}), do: value
  defp mail_data(%{} = data), do: data
  defp mail_data(_data), do: %{}

  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
end
