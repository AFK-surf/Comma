defmodule SalixIM.GroupTriage.Knowledge do
  @moduledoc """
  Swarm knowledge bridge for group triage (`SalixIM.GroupTriage`) over the
  shared `triage_context_entries` and dedicated `triage_channel_context_entries`
  stores (`SalixStore.TriageProductRuntime`).

  * Read side: queries active `project`-scoped and (when an authorized channel
    snapshot is provided) `channel`-scoped `project_fact` and `decision`
    entries (SQL-filtered before `LIMIT`, excluding `person` and `follow_up`
    entries, with active channel entries shadowing legacy `project` rows of the
    same `(kind, subject)`). Fails closed when `connect_resync_pending: true`
    or when channel authorization fails, and drops any entry whose subject,
    value, or concatenated `"subject: value"` triggers
    `SalixIM.CredentialRedaction` credential detection.
  * Write side: grounds `context_candidates` strictly against the message IDs
    actually passed to the evaluator (`batch.messages_json`), withholds
    standalone `Bearer` spans via `CredentialRedaction.withhold_bearer_credentials/1`,
    and rejects any candidate whose subject, value, or concatenated
    `"subject: value"` triggers `CredentialRedaction.redact_untrusted_text/1`
    (literal API keys, credential URLs, or known credential header/field
    assignments).
  * Persistence: called only after `SalixStore.GroupTriage.complete_batch/4`
    confirms batch lease ownership and `SalixIM.GroupTriage.persist_context/3`
    verifies a matching channel snapshot, live internal audience, and fresh S3
    connect epoch. Gated solely by `channel_context_writes_enabled?/0` (strict
    `channel_context_table_v1` completion evidence in PostgreSQL, checked under
    `FOR SHARE` at transaction start; when closed, channel writes are skipped
    without falling back to project writes). Under the channel's generation-scoped
    `subject_key`, `inferred`/`unattributed` candidates return `not_retained`,
    `explicit` non-conflicting candidates activate automatically, matching
    active values reinforce idempotently without bumping `updated_at`, and
    conflicting `explicit` values atomically supersede only when both the active
    entry and incoming candidate carry complete verified explicit timestamps
    with a strictly newer incoming timestamp (all other conflicts return
    `stale_ignored`).
  """

  require Logger

  alias SalixIM.CredentialRedaction
  alias SalixIM.Ports.GroupTriageScope
  alias SalixStore.TriageProductRuntime

  @context_kinds ~w(project_fact decision)
  @context_confidences ~w(explicit inferred)
  @read_scopes ~w(project)
  @channel_read_scopes ~w(project channel)
  @max_knowledge_entries 8
  @max_knowledge_query_bytes 2_000
  @max_knowledge_field_bytes 500
  @max_context_candidates 2
  @max_context_subject_chars 160
  @max_context_value_chars 2_000
  @default_knowledge_context_limit 50
  @max_knowledge_context_limit 99

  @doc """
  Returns active Triage context as a project-scoped Knowledge projection.

  `triage_context_entries` remains the lifecycle authority. This read filters
  active rows at the store boundary, does not copy them into another knowledge
  table, and reports whether the bounded result is complete. The Agent id is
  an authorization/routing input only; it does not narrow project-shared
  Knowledge to the producing Agent.
  """
  def knowledge_context(project_id, group_id, agent_id, opts \\ [])

  def knowledge_context(project_id, group_id, agent_id, opts)
      when is_binary(project_id) and project_id != "" and is_binary(group_id) and
             group_id != "" and is_binary(agent_id) and agent_id != "" and is_list(opts) do
    limit = Keyword.get(opts, :limit, @default_knowledge_context_limit)

    if Keyword.keys(opts) -- [:limit, :query, :entry_ids] == [] and is_integer(limit) and
         limit in 1..@max_knowledge_context_limit do
      case TriageProductRuntime.list_active_context(project_id,
             limit: limit + 1,
             query: Keyword.get(opts, :query),
             entry_ids: Keyword.get(opts, :entry_ids, [])
           ) do
        {:ok, context} ->
          {:ok,
           %{
             items: context |> Enum.take(limit) |> Enum.map(&product_context/1),
             complete: length(context) <= limit
           }}

        _unavailable ->
          {:error, :unavailable}
      end
    else
      {:error, :invalid_triage_knowledge_context}
    end
  end

  def knowledge_context(_project_id, _group_id, _agent_id, _opts),
    do: {:error, :invalid_triage_knowledge_context}

  @doc "Resolves the active product `{project_id, agent_id}` for a group triage batch."
  @spec resolve_scope(map(), keyword()) ::
          {:ok, %{project_id: String.t(), agent_id: String.t()}} | :none
  def resolve_scope(batch, opts \\ []) when is_map(batch) and is_list(opts) do
    case Keyword.get(opts, :knowledge_scope) do
      {:ok, %{project_id: p, agent_id: a}} = scope when is_binary(p) and is_binary(a) ->
        scope

      :none ->
        :none

      fun when is_function(fun, 3) ->
        fun.(batch.tenant_id, batch.group_id, batch.router_agent_id)

      nil ->
        GroupTriageScope.resolve(batch.tenant_id, batch.group_id, batch.router_agent_id)

      _other ->
        :none
    end
  rescue
    _exception -> :none
  catch
    _kind, _reason -> :none
  end

  @spec channel_context_writes_enabled?() :: boolean()
  def channel_context_writes_enabled?, do: TriageProductRuntime.channel_context_writes_enabled?()

  @doc "Projects active `project` (and authorized `channel`) `project_fact` and `decision` entries for `batch`."
  @spec read_for_batch(term(), map(), keyword()) :: [map()]
  def read_for_batch(scope, batch, opts \\ [])

  def read_for_batch({:ok, %{project_id: project_id}}, batch, opts)
      when is_binary(project_id) and is_map(batch) and is_list(opts) do
    query = knowledge_query(batch)
    channel = Keyword.get(opts, :channel)

    cond do
      query == "" ->
        []

      Keyword.get(opts, :connect_resync_pending, false) == true ->
        []

      true ->
        reader = Keyword.get(opts, :context_reader, &TriageProductRuntime.list_active_context/2)

        {scopes, read_opts} =
          if is_map(channel) do
            {@channel_read_scopes, [channel: channel]}
          else
            {@read_scopes, []}
          end

        case reader.(
               project_id,
               [
                 query: query,
                 limit: @max_knowledge_entries,
                 kinds: @context_kinds,
                 knowledge_scopes: scopes
               ] ++ read_opts
             ) do
          {:ok, entries} when is_list(entries) ->
            entries
            |> Enum.filter(&shareable_entry?(&1, channel))
            |> Enum.flat_map(&project_entry/1)
            |> Enum.take(@max_knowledge_entries)

          _unavailable ->
            []
        end
    end
  rescue
    _exception -> []
  catch
    _kind, _reason -> []
  end

  def read_for_batch(_scope, _batch, _opts), do: []

  @doc """
  Validates, grounds, and credential-checks optional `context_candidates`
  strictly against the messages present in `batch.messages_json`.
  """
  @spec validate_candidates(map(), map()) :: [map()]
  def validate_candidates(
        %{"context_candidates" => candidates},
        %{messages_json: messages} = batch
      )
      when is_list(candidates) and is_list(messages) and messages != [] do
    by_id =
      for message <- messages,
          is_map(message),
          id = text(message["message_id"]),
          id != "",
          into: %{} do
        {id, message}
      end

    if map_size(by_id) == 0 do
      []
    else
      candidates
      |> Enum.flat_map(&validate_candidate(&1, by_id, batch))
      |> Enum.take(@max_context_candidates)
    end
  end

  def validate_candidates(_decision, _batch), do: []

  @doc """
  Best-effort persists validated `context_candidates` into `triage_context_entries`
  (non-channel) or `triage_channel_context_entries` (when `channel:` is supplied)
  after batch lease ownership has been confirmed.
  """
  @spec persist(term(), map(), [map()], keyword()) :: :ok
  def persist(scope, batch, candidates, opts \\ [])

  def persist(
        {:ok, %{project_id: project_id, agent_id: agent_id}},
        %{id: batch_id},
        [_ | _] = candidates,
        opts
      )
      when is_binary(project_id) and is_binary(agent_id) and is_binary(batch_id) do
    channel = Keyword.get(opts, :channel)

    cond do
      is_map(channel) and not channel_context_writes_enabled?() ->
        :ok

      true ->
        writer =
          case Keyword.get(opts, :context_writer) do
            fun when is_function(fun, 5) ->
              fun

            fun when is_function(fun, 4) ->
              fn p, a, b, c, _o -> fun.(p, a, b, c) end

            nil ->
              &TriageProductRuntime.record_group_triage_context/5
          end

        write_opts = if is_map(channel), do: [channel: channel], else: []

        case writer.(project_id, agent_id, batch_id, candidates, write_opts) do
          {:ok, _summary} ->
            :ok

          {:error, reason} when reason in [:authority_stale, :channel_writes_disabled] ->
            :ok

          {:error, reason} ->
            Logger.warning("group_triage_context_write_failed reason=#{inspect(reason)}")
            :ok
        end
    end
  rescue
    exception ->
      Logger.warning("group_triage_context_write_failed #{inspect(exception.__struct__)}")
      :ok
  catch
    _kind, _reason -> :ok
  end

  def persist(_scope, _batch, _candidates, _opts), do: :ok

  defp shareable_entry?(%{kind: kind, payload: %{"knowledge_scope" => "project"}}, _channel)
       when kind in @context_kinds,
       do: true

  defp shareable_entry?(
         %{kind: kind, payload: %{"knowledge_scope" => "channel"}},
         %{} = _channel
       )
       when kind in @context_kinds,
       do: true

  defp shareable_entry?(_entry, _channel), do: false

  defp knowledge_query(batch) do
    batch.messages_json
    |> List.wrap()
    |> Enum.flat_map(&[quoted_text(&1), text(&1["text"])])
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(" ")
    |> bounded(@max_knowledge_query_bytes)
  end

  # A short "same here" names its subject only through the message it quotes.
  defp quoted_text(%{"reply_to" => %{"text" => quoted}}), do: text(quoted)
  defp quoted_text(_message), do: ""

  defp project_entry(%{kind: kind, payload: %{} = payload}) do
    subject = text(payload["subject"])
    value = text(payload["value"])

    if subject != "" and value != "" and
         byte_size(subject) <= @max_knowledge_field_bytes and
         byte_size(value) <= @max_knowledge_field_bytes and
         credential_clean?(subject, value),
       do: [%{"kind" => kind, "subject" => subject, "value" => value}],
       else: []
  end

  defp project_entry(_entry), do: []

  defp validate_candidate(
         %{
           "kind" => kind,
           "subject" => raw_subject,
           "value" => raw_value,
           "confidence" => confidence,
           "source_message_ids" => message_ids
         },
         by_id,
         batch
       )
       when kind in @context_kinds and confidence in @context_confidences and
              is_binary(raw_subject) and is_binary(raw_value) and is_list(message_ids) and
              message_ids != [] do
    normalized_ids = message_ids |> Enum.map(&text/1) |> Enum.uniq()

    with {:ok, subject} <- sanitize_field(raw_subject, @max_context_subject_chars),
         {:ok, value} <- sanitize_field(raw_value, @max_context_value_chars),
         true <- credential_clean?(subject, value),
         true <- Enum.all?(normalized_ids, &Map.has_key?(by_id, &1)) do
      source_refs =
        Enum.map(
          normalized_ids,
          &"#{batch.provider}://#{batch.connect_id}/#{batch.chat_id}/#{&1}"
        )

      source_attribution =
        Enum.map(normalized_ids, fn msg_id ->
          msg = Map.fetch!(by_id, msg_id)
          actor_id = text(msg["sender_id"])

          base = %{
            "source_ref" => "#{batch.provider}://#{batch.connect_id}/#{batch.chat_id}/#{msg_id}",
            "actor_id" =>
              if(actor_id != "",
                do: "#{batch.provider}:#{actor_id}",
                else: "#{batch.provider}:unknown"
              )
          }

          synthetic_ts? = msg["sent_at_synthetic"] == true

          verified_ts? =
            not synthetic_ts? and
              (batch.provider == "slack" or msg["sent_at_verified"] == true)

          if verified_ts? do
            case format_sent_at(msg["sent_at_ms"]) do
              nil ->
                base

              timestamp ->
                base
                |> Map.put("message_ts", timestamp)
                |> Map.put("ts_verified", true)
            end
          else
            if synthetic_ts?, do: Map.put(base, "sent_at_synthetic", true), else: base
          end
        end)

      [
        %{
          "kind" => kind,
          "subject" => subject,
          "value" => value,
          "confidence" => confidence,
          "source_refs" => source_refs,
          "source_attribution" => source_attribution
        }
      ]
    else
      _rejected -> []
    end
  end

  defp validate_candidate(_candidate, _by_id, _batch), do: []

  defp sanitize_field(raw, max_chars) when is_binary(raw) do
    sanitized =
      raw
      |> CredentialRedaction.withhold_bearer_credentials()
      |> text()

    cond do
      sanitized == "" ->
        :rejected

      String.length(sanitized) > max_chars ->
        :rejected

      CredentialRedaction.redact_untrusted_text(sanitized) != sanitized ->
        :rejected

      true ->
        {:ok, sanitized}
    end
  end

  # Also check the concatenated `"subject: value"` string produced by
  # `BridgeForTeams.TriageContext.retained_context_text/4` so a clean subject
  # and clean value cannot form a credential assignment across the colon.
  defp credential_clean?(subject, value) do
    combined = "#{subject}: #{value}"

    CredentialRedaction.redact_untrusted_text(subject) == subject and
      CredentialRedaction.redact_untrusted_text(value) == value and
      CredentialRedaction.redact_untrusted_text(combined) == combined
  end

  defp format_sent_at(ms) when is_integer(ms) and ms > 0 do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, dt} -> DateTime.to_iso8601(dt)
      _invalid -> nil
    end
  end

  defp format_sent_at(_ms), do: nil

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""

  defp bounded(value, max) when byte_size(value) <= max, do: value
  defp bounded(value, max), do: binary_part(value, 0, utf8_cut(value, max))

  defp utf8_cut(_value, 0), do: 0

  defp utf8_cut(value, pos) do
    if String.valid?(binary_part(value, 0, pos)), do: pos, else: utf8_cut(value, pos - 1)
  end

  defp product_context(%{} = entry) do
    payload = entry[:payload] || %{}

    %{
      entry_id: public_string(entry[:entry_id]),
      context_ref: public_event_ref(entry[:entry_id]),
      source_ref: "triage-context://#{entry[:entry_id]}",
      kind: public_member(entry[:kind], ["project_fact", "decision", "follow_up"]),
      state: public_member(entry[:state], [:active, :proposed, :resolved, :stopped, :superseded]),
      subject: public_string(payload["subject"]),
      value: public_string(payload["value"]),
      confidence: public_member(payload["confidence"], ["explicit", "inferred"]),
      knowledge_scope:
        public_member(payload["knowledge_scope"], ["person", "project", "channel", "unattributed"]),
      scope_owner: payload["scope_owner"],
      source_attribution: payload["source_attribution"] || [],
      follow_up_basis:
        public_member(payload["follow_up_basis"], [
          "unconfirmed",
          "reminder_confirmed",
          "agent_owned"
        ]),
      source_count: payload["source_refs"] |> List.wrap() |> length(),
      next_check_at_ms: public_datetime_ms(entry[:next_check_at]),
      resolved_at_ms: public_datetime_ms(entry[:resolved_at]),
      resolved_reason:
        public_member(payload["resolved_reason"], ["evidenced_completion", "reminder_delivered"]),
      stopped_at_ms: public_datetime_ms(entry[:stopped_at]),
      stopped_reason:
        if(entry[:state] == :stopped, do: public_string(payload["resolved_reason"])),
      inserted_at_ms: public_non_negative(entry[:inserted_at]),
      updated_at_ms: public_non_negative(entry[:updated_at])
    }
  end

  defp public_event_ref(value) when is_binary(value) and value != "" do
    digest = :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
    "triage-" <> binary_part(digest, 0, 12)
  end

  defp public_event_ref(_value), do: nil

  defp public_datetime_ms(%DateTime{} = value), do: DateTime.to_unix(value, :millisecond)
  defp public_datetime_ms(_value), do: nil

  defp public_non_negative(value) when is_integer(value) and value >= 0, do: value
  defp public_non_negative(_value), do: 0

  defp public_string(value) when is_binary(value) and value != "", do: value
  defp public_string(_value), do: nil

  defp public_member(value, allowed) when is_list(allowed) do
    if value in allowed, do: value, else: nil
  end
end
