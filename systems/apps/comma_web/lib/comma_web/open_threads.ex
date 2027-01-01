defmodule CommaWeb.OpenThreads do
  @moduledoc """
  Finds what the owner left open in their own Slack messages: something they
  promised, a question nobody answered yet, or a problem they raised. The
  notebook lists the open ones; nothing here interrupts the owner, spends the
  automatic message budget or reaches the proactive check.

  At most once an hour, beside member source ingestion, it does two things:

  - Discovery, best effort: of the newest 300 own Slack messages, the
    Router model reads those sent since the source's cursor (the first
    refresh starts a day back), each with the start of the thread it
    answered and the thread's later messages, and the open threads already
    followed, without tools, in chronological oldest-first batches that
    each fit (`batches/1`) and carry open state forward across batches. The
    cursor then moves to the newest message sent. More than 300 messages
    since the last refresh leave the older ones unread. The server keeps a
    thread only when it cites a permalink of those messages, and keys it by
    the Slack thread, so a later message in the same thread updates it
    (`Comma.OpenThreads`).
  - Tracking: at most once every 12 hours per thread, for up to 10 open
    threads read longest ago first, it reads each thread's messages since
    its last check, one thread at a time, and asks the model once which
    threads they close. A thread without news costs no model call; a thread
    the model did not judge is read again.

  It runs only while the owner has automatic messages on and is the
  Workspace's only member; otherwise it deletes the owner's threads.
  Recording checks again, under the profile lock that source purges take,
  that the read's account is still the source's current account and that
  both conditions still hold, so a read that a rebind, a revocation or a
  setting change overtook writes nothing.
  """
  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 3,
    unique: [
      period: 3_600,
      fields: [:worker, :args],
      states: [
        :available,
        :scheduled,
        :executing,
        :retryable,
        :suspended,
        :completed,
        :cancelled,
        :discarded
      ]
    ]

  require Logger
  import Ecto.Query, only: [from: 2]
  alias Comma.Data.{OpenThread, RecommendationProfile}
  alias Comma.Repo

  alias CommaWeb.{
    Proactive,
    ProactiveCheck,
    ProactivePeriodicRetry,
    ProactiveSourceError,
    RecommendationOAuthSource,
    RecommendationRenderer
  }

  alias CommaWeb.{RecommendationMemberIdentity, RecommendationMemberRead, RecommendationRuntime}

  @own_limit 60
  @own_bytes 24_000
  @own_max_fetched 300
  @previous_limit 40
  @quote_chars 300
  @timeout_ms 60_000
  @discover_budget_ms 150_000
  @track_interval_s 12 * 3_600
  @billing_cooldown_s 2 * 3_600
  @cancel_cooldown_s 24 * 3_600
  @github_issue_url ~r<https://github\.com/[\w.-]+/[\w.-]+/(?:pull|issues)/\d+>

  @doc """
  Queues the hour's open thread refresh; later calls the same hour join it.
  Profiles that recently cancelled for billing denials cool down for 2 hours,
  and those that cancelled for permanent provider or Slack source errors cool
  down for 24 hours.
  """
  def enqueue(%RecommendationProfile{id: profile_id}, opts \\ [])
      when is_binary(profile_id) and is_list(opts) do
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true

    cond do
      (not bypass_billing? and ProactiveCheck.billing_cooldown_active?(profile_id)) or
          cancel_cooldown_active?(profile_id) ->
        {:ok, :cooldown}

      true ->
        %{"profile_id" => profile_id} |> new() |> then(&Oban.insert(Comma.Oban, &1))
    end
  end

  @doc false
  def cancel_cooldown_active?(profile_id, now \\ SystemsClock.utc_now())
      when is_binary(profile_id) do
    permanent_cutoff = DateTime.add(now, -@cancel_cooldown_s, :second)
    billing_cutoff = DateTime.add(now, -@billing_cooldown_s, :second)

    from(j in Oban.Job,
      where:
        j.state == "cancelled" and
          j.cancelled_at >= ^permanent_cutoff and
          j.worker == "CommaWeb.OpenThreads" and
          fragment("? @> ?", j.args, ^%{"profile_id" => profile_id}),
      select: {j.cancelled_at, j.errors}
    )
    |> Repo.all()
    |> Enum.any?(fn {cancelled_at, errors} ->
      cond do
        ProactiveSourceError.billing_cancel_errors?(errors) ->
          is_struct(cancelled_at, DateTime) and
            DateTime.compare(cancelled_at, billing_cutoff) != :lt

        ProactiveSourceError.provider_cancel_errors?(errors) or
            ProactiveSourceError.source_cancel_errors?(errors) ->
          true

        true ->
          false
      end
    end)
  end

  @impl Oban.Worker
  def timeout(_job), do: 300_000

  @impl Oban.Worker
  def backoff(job), do: ProactivePeriodicRetry.backoff(job)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"profile_id" => profile_id}} = job) do
    Logger.metadata(profile_id: profile_id)

    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         {:ok, workspace} <- owned(profile) do
      if eligible?(workspace, profile),
        do: run(workspace, profile, job),
        else: Comma.OpenThreads.purge(profile.id)
    else
      _ -> :ok
    end
  end

  defp owned(profile) do
    with {:ok, %{"status" => "active"} = user} <- Comma.Accounts.get_user(profile.user_id),
         {:ok, workspace} <-
           Comma.Workspaces.authorize_capability(
             user,
             %{},
             profile.workspace_id,
             :personal_recommendations
           ),
         true <- workspace["owner_user_id"] == profile.user_id,
         do: {:ok, workspace},
         else: (_ -> :error)
  end

  defp eligible?(workspace, profile),
    do:
      personal?(workspace, profile.user_id) and
        Proactive.automatic?(workspace["default_group_id"], profile.user_id) == {:ok, true}

  defp run(workspace, profile, job) do
    case refresh(workspace, profile) do
      {:ok, counts} ->
        Logger.info("open_threads refreshed open=#{counts.open}")
        :ok

      {:error, reason} ->
        Logger.warning("open_threads failed reason=#{inspect(reason, limit: 3)}")
        ProactivePeriodicRetry.disposition(reason, job, cancel_source_errors: true)
    end
  end

  defp personal?(workspace, owner),
    do: Enum.map(workspace["members"] || [], & &1["user_id"]) in [[], [owner]]

  # The first enabled Slack source the owner reads as themselves, as the
  # portrait reads it.
  defp refresh(workspace, profile) do
    case for(%{"enabled" => true, "appId" => "slack"} = s <- profile.sources || [], do: s) do
      [%{"connectionId" => source_id} = source | _] when is_binary(source_id) ->
        with {:ok, identity} <-
               RecommendationMemberIdentity.resolve(workspace, profile.user_id, source),
             cursor = Comma.OpenThreads.cursor(profile.id, source_id),
             {:ok, own, subject} <-
               RecommendationOAuthSource.own_slack_messages(
                 workspace,
                 profile.user_id,
                 source,
                 RecommendationMemberRead.deadline(),
                 replies: true,
                 since_ts: cursor
               ),
             true <- subject["provider_user_id"] == identity["provider_user_id"],
             now = SystemsClock.utc_now(),
             fresh = fresh(own, cursor, now),
             open =
               Enum.filter(
                 Comma.OpenThreads.list(profile.id, now),
                 &(&1.source_id == source_id and &1.status == "open")
               ),
             discover_deadline = SystemsClock.monotonic_time(:millisecond) + @discover_budget_ms,
             {:ok, entries, discover_closed, processed_until, paused?} <-
               discover(workspace, profile, fresh, open, subject["handle"], discover_deadline) do
          {tracked, checked, track_closed} =
            track(workspace, profile, source, source_id,
              now: now,
              skip_ids: Enum.map(discover_closed, & &1.id)
            )

          gap?(own, cursor) && Logger.info("open_threads skipped messages older than the read")

          if paused?,
            do: Logger.info("open_threads discover paused at time budget; advancing cursor")

          Comma.OpenThreads.record(profile.id, source_id, source["toolkit"] || "slack", entries,
            now: now,
            current?: &current?(&1, source_id, identity),
            read_until: newest_ts([cursor, processed_until]),
            tracked: tracked,
            checked: checked,
            closed: discover_closed ++ track_closed
          )
        else
          false -> {:error, :member_source_changed}
          error -> error
        end

      _ ->
        {:ok, %{open: 0}}
    end
  end

  # The read's account is still the source's account, and the owner still
  # holds a single-member Workspace with automatic messages on.
  defp current?(profile, source_id, identity) do
    RecommendationRuntime.member_subjects_valid?(profile, %{source_id => identity}) and
      case owned(profile) do
        {:ok, workspace} -> eligible?(workspace, profile)
        :error -> false
      end
  end

  # The own messages after the cursor, each judged once. The first refresh
  # starts a day back, so earlier history is not read as news.
  defp fresh(own, nil, now) do
    since = DateTime.to_unix(now) - 86_400
    Enum.filter(own, &(ts_seconds(&1["ts"]) > since))
  end

  defp fresh(own, cursor, _now),
    do: Enum.filter(own, &(ts_seconds(&1["ts"]) > ts_seconds(cursor)))

  defp newest_ts(timestamps) do
    timestamps
    |> Enum.filter(&is_binary/1)
    |> Enum.max_by(&ts_seconds/1, fn -> nil end)
  end

  defp ts_seconds(ts) when is_binary(ts) do
    case Float.parse(ts) do
      {value, _} -> value
      :error -> 0.0
    end
  end

  defp ts_seconds(_ts), do: 0.0

  # New messages in chronological oldest-first bounded batches, with the open
  # threads followed. Stops cleanly before exhausting the worker timeout so
  # completed batches advance the cursor instead of losing progress.
  defp discover(_workspace, _profile, [], _open, _handle, _deadline),
    do: {:ok, [], [], nil, false}

  defp discover(workspace, profile, fresh, open, handle, deadline) do
    fresh
    |> Enum.sort_by(&ts_seconds(&1["ts"]), :asc)
    |> batches()
    |> discover_batches_with_state(open, deadline, fn batch, current_open ->
      extract(workspace, profile, input(batch, current_open, handle))
    end)
  end

  @doc false
  def discover_batches(
        batches,
        deadline_ms,
        extract_fun,
        now_fun \\ fn -> SystemsClock.monotonic_time(:millisecond) end
      )
      when is_list(batches) and is_integer(deadline_ms) and is_function(extract_fun, 1) and
             is_function(now_fun, 0) do
    case discover_batches_with_state(
           batches,
           [],
           deadline_ms,
           fn batch, _open ->
             case extract_fun.(batch) do
               {:ok, entries} -> {:ok, entries, []}
               other -> other
             end
           end,
           now_fun
         ) do
      {:ok, found, _closed, until_ts, paused?} -> {:ok, found, until_ts, paused?}
      error -> error
    end
  end

  @doc false
  def discover_batches_with_state(
        batches,
        open,
        deadline_ms,
        extract_fun,
        now_fun \\ fn -> SystemsClock.monotonic_time(:millisecond) end
      )
      when is_list(batches) and is_list(open) and is_integer(deadline_ms) and
             is_function(extract_fun, 2) and is_function(now_fun, 0) do
    initial = %{
      open: Enum.filter(open, &match?(%OpenThread{status: "open"}, &1)),
      entries: [],
      pending: %{},
      closed: %{},
      until_ts: nil
    }

    case batches
         |> Enum.with_index()
         |> Enum.reduce_while({:ok, initial, false}, fn {batch, idx}, {:ok, state, _paused?} ->
           if idx > 0 and now_fun.() >= deadline_ms do
             {:halt, {:ok, state, true}}
           else
             case extract_fun.(batch, state.open) do
               {:ok, batch_entries, batch_closures} ->
                 next_state =
                   state
                   |> apply_batch_closures(batch_closures)
                   |> apply_batch_entries(batch_entries)
                   |> Map.put(
                     :until_ts,
                     newest_ts([state.until_ts | Enum.map(batch, & &1["ts"])])
                   )

                 {:cont, {:ok, next_state, false}}

               error ->
                 {:halt, error}
             end
           end
         end) do
      {:ok, state, paused?} ->
        {:ok, state.entries, Map.values(state.closed), state.until_ts, paused?}

      error ->
        error
    end
  end

  defp apply_batch_closures(state, closures) do
    Enum.reduce(closures, state, fn
      %{id: id} = closure, acc ->
        case Map.pop(acc.pending, id) do
          {nil, _pending} ->
            %{
              acc
              | open: Enum.reject(acc.open, &(&1.id == id)),
                closed: Map.update(acc.closed, id, closure, &newer_closure(&1, closure))
            }

          {key, pending} ->
            updated_entries =
              Enum.map(acc.entries, fn entry ->
                if {entry["thread_key"], entry["kind"]} == key do
                  Map.merge(entry, %{
                    "status" => "resolved",
                    "url" => closure.url || entry["url"],
                    "quote" =>
                      if(is_binary(closure.quote) and closure.quote != "",
                        do: closure.quote,
                        else: entry["quote"]
                      ),
                    "evidence_at" => later_datetime(entry["evidence_at"], closure.evidence_at),
                    "checked_ts" => later_ts(entry["checked_ts"], closure.checked_ts)
                  })
                else
                  entry
                end
              end)

            %{
              acc
              | open: Enum.reject(acc.open, &(&1.id == id)),
                pending: pending,
                entries: updated_entries
            }
        end

      _other, acc ->
        acc
    end)
  end

  defp apply_batch_entries(state, batch_entries) do
    Enum.reduce(batch_entries, state, fn entry, acc ->
      key = {entry["thread_key"], entry["kind"]}
      entries = upsert_batch_entry(acc.entries, entry)

      case entry["status"] do
        "open" ->
          case Enum.find(acc.open, &({&1.thread_key, &1.kind} == key)) do
            %OpenThread{id: existing_id} = existing ->
              updated = %OpenThread{
                existing
                | summary: entry["summary"],
                  url: entry["url"],
                  evidence_at: later_datetime(existing.evidence_at, entry["evidence_at"])
              }

              open = Enum.map(acc.open, &if(&1.id == existing_id, do: updated, else: &1))
              %{acc | entries: entries, open: open}

            nil ->
              id = pending_id(key)

              synthetic = %OpenThread{
                id: id,
                thread_key: entry["thread_key"],
                kind: entry["kind"],
                status: "open",
                summary: entry["summary"],
                url: entry["url"],
                evidence_at: entry["evidence_at"]
              }

              %{
                acc
                | entries: entries,
                  open: [synthetic | acc.open],
                  pending: Map.put(acc.pending, id, key)
              }
          end

        "resolved" ->
          open = Enum.reject(acc.open, &({&1.thread_key, &1.kind} == key))
          pending = Map.reject(acc.pending, fn {_id, pending_key} -> pending_key == key end)
          %{acc | entries: entries, open: open, pending: pending}

        _ ->
          %{acc | entries: entries}
      end
    end)
  end

  defp upsert_batch_entry(entries, %{"thread_key" => thread_key, "kind" => kind} = entry)
       when is_binary(thread_key) and is_binary(kind) do
    key = {thread_key, kind}

    case Enum.find_index(entries, &({&1["thread_key"], &1["kind"]} == key)) do
      nil ->
        entries ++ [entry]

      idx ->
        List.update_at(entries, idx, fn prev ->
          status =
            SalixStore.ProactiveKernel.merge_thread_status(
              prev["status"],
              prev["evidence_at"],
              false,
              entry["status"],
              entry["evidence_at"]
            )

          checked_ts = later_ts(prev["checked_ts"], entry["checked_ts"])

          if prev["status"] == "resolved" and status == "resolved" and
               DateTime.compare(entry["evidence_at"], prev["evidence_at"]) != :gt do
            Map.put(prev, "checked_ts", checked_ts)
          else
            entry
            |> Map.put("status", status)
            |> Map.put("evidence_at", later_datetime(prev["evidence_at"], entry["evidence_at"]))
            |> Map.put("checked_ts", checked_ts)
          end
        end)
    end
  end

  defp upsert_batch_entry(entries, entry), do: entries ++ [entry]

  defp pending_id({thread_key, kind}) do
    hash =
      :crypto.hash(:sha256, "#{thread_key}:#{kind}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "pending:" <> hash
  end

  defp newer_closure(a, b) do
    if DateTime.compare(b.evidence_at, a.evidence_at) != :lt, do: b, else: a
  end

  defp later_datetime(%DateTime{} = a, %DateTime{} = b),
    do: if(DateTime.compare(b, a) == :gt, do: b, else: a)

  defp later_datetime(%DateTime{} = a, _), do: a
  defp later_datetime(_, %DateTime{} = b), do: b
  defp later_datetime(_, _), do: nil

  defp later_ts(a, b) when is_binary(a) and is_binary(b),
    do: if(ts_seconds(b) > ts_seconds(a), do: b, else: a)

  defp later_ts(a, b), do: a || b

  @doc """
  Splits new messages into model inputs that each fit #{@own_limit} messages
  and #{@own_bytes} bytes, so every message reaches the model. A message too
  large alone loses its replies and is cut to fit.
  """
  def batches(messages) do
    messages
    |> Enum.map(&fit/1)
    |> Enum.chunk_while(
      {[], 0},
      fn message, {batch, bytes} ->
        size = byte_size(Jason.encode!(message))

        if batch != [] and (length(batch) >= @own_limit or bytes + size > @own_bytes),
          do: {:cont, Enum.reverse(batch), {[message], size}},
          else: {:cont, {[message | batch], bytes + size}}
      end,
      fn
        {[], _} -> {:cont, {[], 0}}
        {batch, _} -> {:cont, Enum.reverse(batch), {[], 0}}
      end
    )
  end

  # A message too large alone loses its replies, and its thread start and
  # text are cut by encoded bytes, never inside a character, until it fits.
  defp fit(message) do
    if byte_size(Jason.encode!(message)) <= @own_bytes,
      do: message,
      else: shrink(Map.delete(message, "replies"), div(@own_bytes, 2))
  end

  defp shrink(message, limit) do
    cut =
      message
      |> Map.update("text", "", &cut_bytes(&1 || "", limit))
      |> Map.update("thread", nil, &(&1 && cut_bytes(&1, div(limit, 4))))
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    if byte_size(Jason.encode!(cut)) <= @own_bytes or limit == 0,
      do: cut,
      else: shrink(message, div(limit, 2))
  end

  defp cut_bytes(text, limit) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn grapheme, {kept, bytes} ->
      size = byte_size(Jason.encode!(grapheme)) - 2

      if bytes + size > limit,
        do: {:halt, {kept, bytes}},
        else: {:cont, {[grapheme | kept], bytes + size}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join()
  end

  # The newest #{@own_max_fetched} own messages reach back past the cursor, or
  # some sent since the last read were never returned.
  defp gap?(_own, nil), do: false
  defp gap?([], _cursor), do: false

  defp gap?(own, cursor),
    do:
      Enum.all?(own, &(ts_seconds(&1["ts"]) > ts_seconds(cursor))) and
        length(own) >= @own_max_fetched

  @doc """
  Reads the news of the source's tracked open threads and asks the model
  which are closed. A tracked thread whose cited GitHub pull requests or
  issues are all merged or closed settles without a model call. Returns the
  IDs whose thread was read, the newest ts read per thread the model judged,
  and the closed thread IDs.
  """
  def track(workspace, profile, source, source_id, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    skip_ids = MapSet.new(Keyword.get(opts, :skip_ids, []))

    target_threads =
      Comma.OpenThreads.tracked(profile.id, source_id)
      |> Enum.reject(&MapSet.member?(skip_ids, &1.id))
      |> Enum.filter(&due_for_tracking?(&1, now))

    result = verify_threads(workspace, profile, source, target_threads, timeout_ms: @timeout_ms)
    {result.read_ids, result.checked, result.closures}
  end

  @doc false
  def due_for_tracking?(%OpenThread{tracked_at: nil}, _now), do: true

  def due_for_tracking?(%OpenThread{tracked_at: %DateTime{} = tracked_at}, %DateTime{} = now),
    do: DateTime.diff(now, tracked_at, :second) >= @track_interval_s

  def due_for_tracking?(_thread, _now), do: true

  @doc false
  def partition_verification(target_threads, github_evidence, read_result, judge_fun)
      when is_list(target_threads) and is_function(judge_fun, 2) do
    tracked = Map.new(target_threads, &{&1.id, &1})

    github_map =
      cond do
        is_map(github_evidence) -> github_evidence
        true -> %{}
      end

    {read_ids, checked, slack_closed, slack_closures} =
      case read_result do
        {:ok, read} when is_map(read) ->
          github_trigger_ids =
            for thread <- target_threads,
                linked = Map.get(github_map, thread.id, []),
                github_has_closed?(linked),
                Map.has_key?(read, thread.id) or match?({nil, _}, split_key(thread.thread_key)),
                into: MapSet.new(),
                do: thread.id

          news =
            read
            |> Enum.filter(fn {id, messages} ->
              messages != [] or MapSet.member?(github_trigger_ids, id)
            end)
            |> Map.new()
            |> then(fn map ->
              Enum.reduce(github_trigger_ids, map, fn id, acc -> Map.put_new(acc, id, []) end)
            end)

          {judged, closed} =
            if map_size(news) == 0, do: {[], []}, else: judge_fun.(news, tracked)

          checked =
            for {id, [_ | _] = messages} <- news,
                id in judged,
                into: %{},
                do: {id, List.last(messages)["ts"]}

          closures =
            for id <- closed do
              case Map.get(news, id) do
                [_ | _] = messages ->
                  last = List.last(messages)

                  %{
                    id: id,
                    evidence_at: ts_time(last["ts"]),
                    checked_ts: last["ts"],
                    quote: clean(last["text"], @quote_chars)
                  }

                _ ->
                  id
              end
            end

          # Only advance tracked_at for threads with no new messages/GitHub closure OR threads
          # the verification model actually judged; unjudged threads (LLM timeout/error)
          # stay due so the next refresh retries them instead of waiting 12h.
          quiet_ids =
            for {id, []} <- read,
                not MapSet.member?(github_trigger_ids, id),
                do: id

          verified_ids = Enum.uniq(quiet_ids ++ judged)

          {verified_ids, checked, closed, closures}

        _ ->
          {[], %{}, [], []}
      end

    %{
      read_ids: read_ids,
      checked: checked,
      closed_ids: slack_closed,
      closures: slack_closures
    }
  end

  defp verify_threads(_workspace, _profile, _source, [], _opts),
    do: %{read_ids: [], checked: %{}, closed_ids: [], closures: []}

  defp verify_threads(workspace, profile, source, target_threads, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)

    github_evidence =
      target_threads
      |> RecommendationMemberRead.map(
        fn thread -> {thread.id, github_linked_evidence(workspace, profile, thread)} end,
        4
      )
      |> Enum.reject(fn {_id, linked} -> linked == [] end)
      |> Map.new()

    threads =
      Map.new(
        Enum.flat_map(target_threads, fn thread ->
          case split_key(thread.thread_key) do
            {channel, ts} when is_binary(channel) ->
              [{thread.id, {channel, ts, thread.checked_ts || url_ts(thread.url) || ts}}]

            _ ->
              []
          end
        end)
      )

    read_result =
      if threads == %{} do
        {:ok, %{}}
      else
        RecommendationOAuthSource.slack_thread_news(
          workspace,
          profile.user_id,
          source,
          threads
        )
      end

    partition_verification(target_threads, github_evidence, read_result, fn news, tracked ->
      closed(workspace, news, tracked, github_evidence, timeout_ms)
    end)
  end

  defp github_has_closed?(linked) when is_list(linked) do
    Enum.any?(linked, fn item ->
      is_map(item) and (item["merged"] == true or item["state"] == "closed")
    end)
  end

  defp github_has_closed?(_other), do: false

  defp github_linked_evidence(workspace, profile, thread) do
    text = Enum.join([thread.summary || "", thread.quote || ""], "\n")

    urls =
      @github_issue_url
      |> Regex.scan(text)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.take(3)

    if urls == [] do
      []
    else
      workspace
      |> CommaWeb.ProactiveEvidence.linked(
        profile.user_id,
        profile.sources,
        %{"url" => nil, "excerpt" => text}
      )
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn item ->
        item
        |> Map.take(~w(url title state merged))
        |> Map.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      end)
      |> Enum.reject(&(&1 == %{}))
    end
  end

  @doc false
  def build_verification_input(news, tracked, github_evidence \\ %{})
      when is_map(news) and is_map(tracked) and is_map(github_evidence) do
    %{
      "items" =>
        Enum.map(news, fn {id, messages} ->
          thread = tracked[id]

          base = %{
            "id" => id,
            "kind" => thread.kind,
            "summary" => thread.summary,
            "quote" => thread.quote,
            "messages" => Enum.map(messages, &Map.take(&1, ~w(from text)))
          }

          case Map.get(github_evidence, id, []) do
            [] -> base
            linked -> Map.put(base, "linked", linked)
          end
        end)
    }
  end

  defp closed(_workspace, news, _tracked, _github_evidence, _timeout_ms) when news == %{},
    do: {[], []}

  defp closed(workspace, news, tracked, github_evidence, timeout_ms) do
    input = build_verification_input(news, tracked, github_evidence)

    with {:ok, %{"items" => items}} when is_list(items) <-
           CommaWeb.ProactiveModel.run_with_fallback(
             workspace,
             timeout_ms,
             fn model, remaining_ms ->
               RecommendationRenderer.open_threads_check(workspace, model, input, remaining_ms)
             end,
             caller: "open_threads_check"
           ) do
      judged =
        for %{"id" => id, "open" => open} <- items,
            is_boolean(open) and Map.has_key?(news, id),
            do: {id, open}

      {Enum.map(judged, &elem(&1, 0)), for({id, false} <- judged, do: id)}
    else
      _ -> {[], []}
    end
  end

  defp split_key("slack:" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [channel, ts] -> {channel, ts}
      _ -> {nil, nil}
    end
  end

  defp split_key(_key), do: {nil, nil}

  defp url_ts(url) do
    case Regex.run(~r</p(\d{7,})>, url || "") do
      [_, digits] -> String.slice(digits, 0..-7//1) <> "." <> String.slice(digits, -6, 6)
      _ -> nil
    end
  end

  defp extract(workspace, profile, input) do
    with {:ok, answer} <-
           CommaWeb.ProactiveModel.run_with_fallback(
             workspace,
             @timeout_ms,
             fn model, remaining_ms ->
               RecommendationRenderer.open_threads(workspace, model, profile, input, remaining_ms)
             end,
             caller: "open_threads"
           ),
         {:ok, entries} <- build(answer, input) do
      {:ok, entries, closed_previous(answer, input)}
    end
  end

  @doc """
  The model input: the owner's new own messages (bounded, in the order Slack
  returned them), the open threads already followed, and the owner's handle.
  """
  def input(own_messages, previous, handle) do
    own =
      own_messages
      |> Enum.take(@own_limit)
      |> Enum.reduce_while({[], @own_bytes}, fn message, {kept, budget} ->
        size = byte_size(Jason.encode!(message))

        if size > budget,
          do: {:halt, {kept, budget}},
          else: {:cont, {[message | kept], budget - size}}
      end)
      |> elem(0)
      |> Enum.reverse()

    %{
      "member" => handle,
      "ownMessages" => own,
      "previous" =>
        previous
        |> Enum.filter(&match?(%OpenThread{status: "open"}, &1))
        |> Enum.take(@previous_limit)
        |> Enum.map(fn thread ->
          %{
            "id" => thread.id,
            "kind" => thread.kind,
            "status" => thread.status,
            "summary" => thread.summary,
            "evidence" => [thread.url]
          }
          |> Map.reject(fn {_k, v} -> is_nil(v) end)
        end)
    }
  end

  @doc """
  Returns verified closing evidence maps for `previous` open threads that the
  discovery answer marked closed with a strictly-newer own message in the same
  Slack channel.
  """
  def closed_previous(%{"closed" => closed}, input) when is_list(closed) do
    messages = Map.new(input["ownMessages"] || [], &{&1["permalink"], &1})

    previous =
      for %{"id" => id, "evidence" => [url | _]} <- input["previous"] || [],
          is_binary(id) and id != "",
          {channel, prev_ts} <- [permalink_channel_ts(url)],
          into: %{} do
        {id, {channel, prev_ts}}
      end

    closed
    |> Enum.reduce(%{}, fn
      %{"id" => id, "evidence" => link}, acc when is_binary(id) and is_binary(link) ->
        with {prev_channel, prev_ts} <- Map.get(previous, id),
             %{} = msg <- Map.get(messages, link),
             {msg_channel, _} <- permalink_channel_ts(link),
             true <- msg_channel == prev_channel,
             true <- ts_seconds(msg["ts"]) > ts_seconds(prev_ts),
             %DateTime{} = at <- ts_time(msg["ts"]) do
          closure = %{
            id: id,
            url: link,
            quote: clean(msg["text"], @quote_chars) || "",
            evidence_at: at,
            checked_ts: msg["ts"]
          }

          Map.update(acc, id, closure, &newer_closure(&1, closure))
        else
          _ -> acc
        end

      _other, acc ->
        acc
    end)
    |> Map.values()
  end

  def closed_previous(_answer, _input), do: []

  defp permalink_channel_ts(permalink) when is_binary(permalink) do
    case Regex.run(~r<slack\.com/archives/([A-Z0-9]+)/p(\d{7,})>, permalink) do
      [_, channel, digits] ->
        {channel, String.slice(digits, 0..-7//1) <> "." <> String.slice(digits, -6, 6)}

      _ ->
        nil
    end
  end

  defp permalink_channel_ts(_permalink), do: nil

  @doc """
  The threads of a model answer that cite at least one permalink of the
  owner's messages in the input, as `Comma.OpenThreads.record/5` entries.
  The first cited message's Slack thread keys the thread; the newest cited
  message of that thread gives its link, quote and evidence time. A due date that is not a date is
  dropped. Returns `{:error, :invalid_open_threads}` for an answer that is not
  a list of threads.
  """
  def build(%{"threads" => threads}, input) when is_list(threads) do
    messages = Map.new(input["ownMessages"] || [], &{&1["permalink"], &1})

    {:ok,
     Enum.flat_map(threads, fn
       %{"kind" => kind, "status" => status, "summary" => summary, "evidence" => evidence} =
           thread
       when is_binary(summary) and summary != "" and is_list(evidence) ->
         cited =
           Enum.flat_map(evidence, fn link ->
             with %{} = message <- messages[link],
                  %DateTime{} = at <- ts_time(message["ts"]),
                  do: [{link, message, at}],
                  else: (_ -> [])
           end)

         with [{first, _, _} | _] <- cited,
              key when is_binary(key) <- thread_key(first) do
           # One thread: evidence from another thread is not this one's.
           cited = Enum.filter(cited, &(thread_key(elem(&1, 0)) == key))
           {url, newest, at} = Enum.max_by(cited, &elem(&1, 2), DateTime)

           [
             %{
               "thread_key" => key,
               "kind" => kind,
               "status" => status,
               "summary" => clean(summary, 200),
               "quote" => clean(newest["text"], @quote_chars) || "",
               "counterpart" => clean(thread["counterpart"], 80),
               "url" => url,
               "due_on" => due(thread["due"]),
               "evidence_at" => at,
               "checked_ts" => newest["ts"]
             }
           ]
         else
           _ -> []
         end

       _ ->
         []
     end)}
  end

  def build(_answer, _input), do: {:error, :invalid_open_threads}

  @doc """
  The Slack thread a permalink belongs to, as `slack:<channel>/<thread ts>`:
  a reply's `thread_ts`, or the message's own ts for a thread start.
  """
  def thread_key(permalink) when is_binary(permalink) do
    with [_, channel, digits] <-
           Regex.run(~r<slack\.com/archives/([A-Z0-9]+)/p(\d{7,})>, permalink),
         uri = URI.parse(permalink),
         query = URI.decode_query(uri.query || "") do
      thread =
        case query["thread_ts"] do
          ts when is_binary(ts) and ts != "" -> ts
          _ -> String.slice(digits, 0..-7//1) <> "." <> String.slice(digits, -6, 6)
        end

      "slack:" <> channel <> "/" <> thread
    else
      _ -> nil
    end
  end

  def thread_key(_permalink), do: nil

  defp ts_time(ts) when is_binary(ts) do
    case Integer.parse(ts) do
      {seconds, _rest} when seconds > 0 -> DateTime.from_unix!(seconds * 1_000_000, :microsecond)
      _ -> nil
    end
  end

  defp ts_time(_ts), do: nil

  defp due(text) when is_binary(text) do
    case Date.from_iso8601(text) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp due(_text), do: nil

  defp clean(text, limit) when is_binary(text) do
    case text |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, limit) do
      "" -> nil
      cleaned -> cleaned
    end
  end

  defp clean(_text, _limit), do: nil
end
