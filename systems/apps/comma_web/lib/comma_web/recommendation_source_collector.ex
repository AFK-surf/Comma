defmodule CommaWeb.RecommendationSourceCollector do
  @moduledoc false

  alias SalixAgent.DependencyJob
  alias Comma.RecommendationBudgets
  alias CommaWeb.RecommendationMemberRead

  @max_member_data_bytes 20_000
  @message_preview_bytes 80
  @max_message_chars 1_200

  def collect(workspace, sources, opts \\ []) when is_map(workspace) and is_list(sources) do
    started = SystemsClock.monotonic_time(:millisecond)

    selected =
      sources
      |> Enum.filter(&(&1["enabled"] == true))
      |> Enum.take(RecommendationBudgets.max_sources())

    now = Keyword.get(opts, :now, SystemsClock.utc_now())

    with {:ok, collection} <- collect_selected(selected, workspace, now, opts) do
      {:ok,
       Map.put(collection, :duration_ms, SystemsClock.monotonic_time(:millisecond) - started)}
    end
  end

  defp collect_selected([], _workspace, _now, _opts),
    do: {:ok, %{facts: [], failures: []}}

  defp collect_selected(sources, workspace, now, opts) do
    max_concurrency =
      opts
      |> Keyword.get(:max_concurrency, RecommendationBudgets.max_source_concurrency())
      |> positive_integer(RecommendationBudgets.max_source_concurrency())
      |> min(RecommendationBudgets.max_source_concurrency())

    source_timeout_ms =
      opts
      |> Keyword.get(:source_timeout_ms, RecommendationBudgets.source_read_timeout_ms())
      |> positive_integer(RecommendationBudgets.source_read_timeout_ms())

    collection_timeout_ms =
      opts
      |> Keyword.get(
        :collection_timeout_ms,
        RecommendationBudgets.source_collection_timeout_ms()
      )
      |> positive_integer(RecommendationBudgets.source_collection_timeout_ms())

    waves = ceil_div(length(sources), max_concurrency)
    wave_timeout_ms = max(div(collection_timeout_ms, waves), 1)
    effective_timeout_ms = min(source_timeout_ms, wave_timeout_ms)
    collection_limited? = effective_timeout_ms < source_timeout_ms

    # Bounded fan-out: the product limits the number of selected sources and
    # concurrent reads. Dividing the collection deadline across the required
    # waves keeps the complete fan-out finite even when every provider stalls.
    # Linked wrappers own tool DependencyJobs. A provider crash returns a result;
    # wrapper cancellation makes admission stop the provider and release its slot.
    results =
      sources
      |> SystemsClock.async_stream(
        fn source ->
          # Member reads return what they read before the job is stopped.
          deadline = RecommendationMemberRead.deadline(effective_timeout_ms)

          with {:ok, job} <-
                 DependencyJob.start(
                   :tool,
                   workspace["salix_tenant_id"],
                   fn ->
                     collect_selected_source(
                       source,
                       workspace,
                       now,
                       opts[:member_user_id],
                       deadline
                     )
                   end,
                   timeout_ms: effective_timeout_ms
                 ) do
            case DependencyJob.yield(job, :infinity) do
              {:ok, result} ->
                result

              {:exit, {:dependency_timeout, :tool}} when collection_limited? ->
                {:error, :collection_deadline_exceeded}

              {:exit, reason} ->
                {:error, {:collector_exit, reason}}
            end
          end
        end,
        max_concurrency: max_concurrency,
        ordered: true,
        on_timeout: :kill_task,
        # The job's own timer, on the clock, ends each read at the same span;
        # this bound is the BEAM's backstop, and a test's clock lifts it.
        timeout: SystemsClock.timeout(effective_timeout_ms)
      )
      |> Enum.to_list()

    {facts, failures} =
      sources
      |> Enum.zip(results)
      |> Enum.reduce({[], []}, fn
        {source, {:ok, {:ok, fact, warnings}}}, {facts, failures} ->
          {[fact | facts], Enum.map(warnings, &failure(source, &1)) ++ failures}

        {_source, {:ok, {:ok, fact}}}, {facts, failures} ->
          {[fact | facts], failures}

        {source, {:ok, {:error, reason}}}, {facts, failures} ->
          {facts, [failure(source, reason) | failures]}

        {source, {:exit, :timeout}}, {facts, failures} when collection_limited? ->
          {facts, [failure(source, :collection_deadline_exceeded) | failures]}

        {source, {:exit, reason}}, {facts, failures} ->
          {facts, [failure(source, {:collector_exit, reason}) | failures]}
      end)

    {:ok,
     %{
       facts: Enum.sort_by(facts, & &1["sourceId"]),
       failures: Enum.sort_by(failures, & &1["sourceId"])
     }}
  end

  defp collect_selected_source(_source, _workspace, _now, nil, _deadline),
    do: {:error, :member_identity_required}

  defp collect_selected_source(source, workspace, now, user_id, deadline) do
    with {:ok, data, subject} <-
           read_member(workspace, user_id, source, now, deadline) do
      member_fact(source, data, subject, now)
    end
  end

  @doc """
  The collected fact of one member read: its data bounded, its contexts kept
  apart, and its partial-read warnings. The proactive replay builds facts the
  same way.
  """
  def member_fact(source, data, subject, now) do
    {warnings, data} = Map.pop(data, :source_warnings, [])
    {source_truncated?, data} = Map.pop(data, :source_truncated, false)
    {data, contexts} = CommaWeb.RecommendationSourceContext.separate(data)
    {data, quotes} = CommaWeb.RecommendationSourceQuote.separate(data)
    {data, bodies} = separate_message_bodies(data)
    {data, identities} = separate_identities(data)
    {bounded, bound} = bound_data_with_counts(data, @max_member_data_bytes, drop_partial: true)
    bounded = bounded |> restore_identities(identities) |> restore_message_bodies(bodies)
    bound = if source_truncated?, do: Map.put(bound, "truncated", true), else: bound

    # A record the bound cuts is not read; the run reports the source as partial.
    warnings =
      if bound["dropped"] > 0, do: warnings ++ [:member_source_truncated], else: warnings

    {:ok,
     %{
       "appId" => source["appId"],
       "appName" => source["appName"],
       "collectedAt" => DateTime.to_unix(now, :millisecond),
       "data" => bounded,
       "bound" => bound,
       "sourceId" => source["connectionId"],
       "toolkit" => source["appId"],
       "toolSlug" => "member." <> source["appId"],
       "contexts" => CommaWeb.RecommendationSourceContext.retain(contexts, bounded),
       "quotes" => CommaWeb.RecommendationSourceQuote.retain(quotes, bounded),
       "memberSubject" => subject
     }, warnings}
  end

  defp read_member(workspace, user_id, %{"kind" => "composio"} = source, now, deadline),
    do:
      CommaWeb.RecommendationComposioMemberSource.read(workspace, user_id, source, now, deadline)

  defp read_member(workspace, user_id, source, _now, deadline),
    do: CommaWeb.RecommendationOAuthSource.read_member(workspace, user_id, source, deadline)

  # The byte bound keeps list order and cuts from the tail. The counts tell how
  # many provider records the model reads whole: a record cut down to its link
  # or to an empty object counts as dropped.
  defp bound_data_with_counts(data, max_bytes, opts) do
    encoded = Jason.encode!(data)
    normalized = Jason.decode!(encoded)
    original_bytes = byte_size(encoded)

    if original_bytes <= max_bytes do
      kept = record_count(normalized)
      {normalized, bound_counts(original_bytes, false, kept, kept)}
    else
      metadata = %{"originalBytes" => original_bytes, "truncated" => true}
      wrapper_with_nil = %{"_comma" => metadata, "value" => nil}
      wrapper_overhead = byte_size(Jason.encode!(wrapper_with_nil)) - byte_size("null")
      value_budget = max_bytes - wrapper_overhead
      {bounded, _encoded_bytes, _truncated?} = bound_json(normalized, value_budget)
      kept = intact_record_count(normalized, bounded)

      bounded =
        if Keyword.get(opts, :drop_partial, false),
          do: drop_partial_records(normalized, bounded),
          else: bounded

      {%{"_comma" => metadata, "value" => bounded},
       bound_counts(
         original_bytes,
         true,
         record_count(normalized),
         kept
       )}
    end
  end

  # A record cut mid-object at the byte boundary can keep its URL while losing
  # timestamps or relation fields, drifting its pooled fingerprint. Drop partial
  # tail records from record lists (as `intact_record_count/2` counts them) so
  # list items in member facts stay intact.
  defp drop_partial_records(original, bounded) when is_map(original) and is_map(bounded) do
    Map.new(bounded, fn {key, value} ->
      {key, drop_partial_records(Map.get(original, key), value)}
    end)
  end

  defp drop_partial_records(original, bounded) when is_list(original) and is_list(bounded) do
    original
    |> Enum.zip(bounded)
    |> Enum.flat_map(fn
      {record, bounded_record} when is_map(record) ->
        if record == bounded_record, do: [bounded_record], else: []

      {_item, bounded_item} ->
        [bounded_item]
    end)
  end

  defp drop_partial_records(_original, bounded), do: bounded

  defp bound_counts(original_bytes, truncated?, records, kept) do
    %{
      "originalBytes" => original_bytes,
      "truncated" => truncated?,
      "kept" => kept,
      "dropped" => records - kept
    }
  end

  # A record is a map in a provider list. A list inside a record is one of its
  # fields, not more records.
  defp record_count(value) when is_map(value),
    do: value |> Map.values() |> Enum.map(&record_count/1) |> Enum.sum()

  defp record_count(value) when is_list(value), do: Enum.count(value, &is_map/1)
  defp record_count(_value), do: 0

  defp intact_record_count(original, bounded) when is_map(original) and is_map(bounded) do
    original
    |> Enum.map(fn {key, value} -> intact_record_count(value, Map.get(bounded, key)) end)
    |> Enum.sum()
  end

  defp intact_record_count(original, bounded) when is_list(original) and is_list(bounded) do
    original
    |> Enum.zip(bounded)
    |> Enum.count(fn {record, bounded_record} -> is_map(record) and record == bounded_record end)
  end

  defp intact_record_count(_original, _bounded), do: 0

  # When an object exceeds its budget, later-sorted keys are dropped first.
  # Admit the known record-link keys ahead of everything else so truncation
  # eats prose and metadata before it can eat a record's citable URL — an
  # inline-link is only publishable while its URL literally appears in the
  # fact data.
  @link_keys ~w(htmlLink html_url permalink url webUrl webViewLink)

  defp bound_json(value, budget) when is_map(value) do
    value
    |> Enum.sort_by(fn {key, _value} ->
      key = to_string(key)
      {if(key in @link_keys, do: 0, else: 1), key}
    end)
    |> Enum.reduce_while({%{}, 2, false, 0}, fn {key, child}, {result, used, truncated, count} ->
      encoded_key = Jason.encode!(to_string(key))
      separator_bytes = if count == 0, do: 1, else: 2
      child_budget = budget - used - byte_size(encoded_key) - separator_bytes

      if child_budget < 2 do
        {:halt, {result, used, true, count}}
      else
        case bound_json(child, child_budget) do
          :omit ->
            {:halt, {result, used, true, count}}

          {bounded_child, child_bytes, child_truncated?} ->
            {:cont,
             {
               Map.put(result, to_string(key), bounded_child),
               used + byte_size(encoded_key) + separator_bytes + child_bytes,
               truncated or child_truncated?,
               count + 1
             }}
        end
      end
    end)
    |> then(fn {bounded, used, truncated, count} ->
      {bounded, used, truncated or count < map_size(value)}
    end)
  end

  defp bound_json(value, budget) when is_list(value) do
    value
    |> Enum.reduce_while({[], 2, false, 0}, fn child, {result, used, truncated, count} ->
      separator_bytes = if count == 0, do: 0, else: 1
      child_budget = budget - used - separator_bytes

      if child_budget < 2 do
        {:halt, {result, used, true, count}}
      else
        case bound_json(child, child_budget) do
          :omit ->
            {:halt, {result, used, true, count}}

          {bounded_child, child_bytes, child_truncated?} ->
            {:cont,
             {
               [bounded_child | result],
               used + separator_bytes + child_bytes,
               truncated or child_truncated?,
               count + 1
             }}
        end
      end
    end)
    |> then(fn {bounded, used, truncated, count} ->
      {Enum.reverse(bounded), used, truncated or count < length(value)}
    end)
  end

  defp bound_json(value, budget) when is_binary(value) do
    encoded_bytes = byte_size(Jason.encode!(value))

    cond do
      encoded_bytes <= budget -> {value, encoded_bytes, false}
      byte_size(Jason.encode!("[truncated]")) <= budget -> {"[truncated]", 13, true}
      budget >= 2 -> {"", 2, true}
      true -> :omit
    end
  end

  defp bound_json(value, budget) when is_number(value) or is_boolean(value) or is_nil(value) do
    encoded_bytes = byte_size(Jason.encode!(value))
    if encoded_bytes <= budget, do: {value, encoded_bytes, false}, else: :omit
  end

  # A member record's link and provider IDs name it; the Router reads only its
  # facts. They wait outside the byte bound under a short token, so long Graph
  # IDs and links cannot displace records. The source's record limit bounds them.
  @identity_keys ~w(id messageId threadId)

  defp separate_identities(data) do
    {data, {identities, _count}} = separate_identities(data, {%{}, 0})
    {data, identities}
  end

  defp separate_identities(%{} = record, acc) do
    {record, {identities, count}} =
      Enum.reduce(record, {%{}, acc}, fn {key, value}, {record, acc} ->
        {value, acc} = separate_identities(value, acc)
        {Map.put(record, key, value), acc}
      end)

    case Enum.find(@link_keys, &is_binary(record[&1])) do
      nil ->
        {record, {identities, count}}

      link ->
        token = "~#{count + 1}"
        identity = Map.take(record, [link | @identity_keys])

        {record |> Map.drop(@identity_keys) |> Map.put(link, token),
         {Map.put(identities, token, identity), count + 1}}
    end
  end

  defp separate_identities(list, acc) when is_list(list),
    do: Enum.map_reduce(list, acc, &separate_identities/2)

  defp separate_identities(value, acc), do: {value, acc}

  defp restore_identities(%{} = record, identities) do
    record = Map.new(record, fn {key, value} -> {key, restore_identities(value, identities)} end)

    case Enum.find_value(@link_keys, &Map.get(identities, record[&1])) do
      nil -> record
      identity -> Map.merge(record, identity)
    end
  end

  defp restore_identities(list, identities) when is_list(list),
    do: Enum.map(list, &restore_identities(&1, identities))

  defp restore_identities(value, _identities), do: value

  # Message sources (Slack, Feishu, Lark) carry no separate subject field:
  # `text` holds both the candidate headline and the bounded excerpt, whereas
  # mail and issues separate their body into `context`. Keep only a short
  # headline inside the structural byte bound so verbose bot posts cannot starve
  # later direct messages or thread replies, then restore each surviving
  # record's independently bounded excerpt without cross-item truncation so
  # unrelated messages cannot drift a pooled item's fingerprint.
  defp separate_message_bodies(%{"messages" => %{"matches" => matches} = messages} = data)
       when is_list(matches) do
    {slimmed, bodies} =
      Enum.map_reduce(matches, %{}, fn
        %{"permalink" => permalink, "text" => text} = match, acc
        when is_binary(permalink) and permalink != "" and is_binary(text) ->
          bounded_text = String.slice(text, 0, @max_message_chars)

          preview =
            Comma.JsonText.fit(
              bounded_text,
              @message_preview_bytes
            )

          if preview == text do
            {match, acc}
          else
            {Map.put(match, "text", preview),
             Map.put(acc, permalink, %{preview: preview, text: bounded_text})}
          end

        match, acc ->
          {match, acc}
      end)

    {Map.put(data, "messages", Map.put(messages, "matches", slimmed)), bodies}
  end

  defp separate_message_bodies(data), do: {data, %{}}

  defp restore_message_bodies(bounded, bodies) when bodies == %{}, do: bounded

  defp restore_message_bodies(%{"_comma" => meta, "value" => inner} = bounded, bodies)
       when is_map(inner) do
    %{bounded | "_comma" => meta, "value" => restore_message_bodies(inner, bodies)}
  end

  defp restore_message_bodies(%{"messages" => %{"matches" => matches} = messages} = data, bodies)
       when is_list(matches) do
    restored =
      Enum.map(matches, fn
        %{"permalink" => permalink, "text" => text} = match when is_binary(permalink) ->
          case bodies[permalink] do
            %{preview: ^text, text: full} -> Map.put(match, "text", full)
            _ -> match
          end

        match ->
          match
      end)

    Map.put(data, "messages", Map.put(messages, "matches", restored))
  end

  defp restore_message_bodies(bounded, _bodies), do: bounded

  defp failure(source, reason) do
    %{
      "appId" => source["appId"],
      "class" => CommaWeb.ProactiveSourceError.failure_class(reason),
      "message" => reason |> inspect() |> String.slice(0, 240),
      "sourceId" => source["connectionId"]
    }
  end

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value, default), do: default
  defp ceil_div(value, divisor), do: div(value + divisor - 1, divisor)
end
