defmodule SalixIM.GroupTriage.Knowledge do
  @moduledoc """
  Swarm knowledge bridge for group triage (`SalixIM.GroupTriage`) over the
  shared `triage_context_entries` store (`SalixStore.TriageProductRuntime`).

  * Read side: queries active `project`-scoped `project_fact` and `decision`
    entries (SQL-filtered before `LIMIT`, excluding `person` and `follow_up`
    entries) and drops any entry whose subject, value, or concatenated
    `"subject: value"` triggers `SalixIM.CredentialRedaction` credential
    detection.
  * Write side: grounds `context_candidates` strictly against the message IDs
    actually passed to the evaluator (`batch.messages_json`), withholds
    standalone `Bearer` spans via `CredentialRedaction.withhold_bearer_credentials/1`,
    and rejects any candidate whose subject, value, or concatenated
    `"subject: value"` triggers `CredentialRedaction.redact_untrusted_text/1`
    (literal API keys, credential URLs, or known credential header/field
    assignments).
  * Persistence: called only after `SalixStore.GroupTriage.complete_batch/4`
    confirms batch lease ownership; explicit non-conflicting candidates
    activate automatically under the project's canonical `subject_key`, and
    inferred or conflicting candidates are not kept.
  """

  require Logger

  alias SalixIM.CredentialRedaction
  alias SalixIM.Ports.GroupTriageScope
  alias SalixStore.TriageProductRuntime

  @context_kinds ~w(project_fact decision)
  @context_confidences ~w(explicit inferred)
  @read_scopes ~w(project)
  @max_knowledge_entries 8
  @max_knowledge_query_bytes 2_000
  @max_knowledge_field_bytes 500
  @max_context_candidates 2
  @max_context_subject_chars 160
  @max_context_value_chars 2_000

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

  @doc "Projects active `project`-scoped `project_fact` and `decision` entries for `batch`."
  @spec read_for_batch(term(), map(), keyword()) :: [map()]
  def read_for_batch(scope, batch, opts \\ [])

  def read_for_batch({:ok, %{project_id: project_id}}, batch, opts)
      when is_binary(project_id) and is_map(batch) and is_list(opts) do
    query = knowledge_query(batch)

    if query == "" do
      []
    else
      reader = Keyword.get(opts, :context_reader, &TriageProductRuntime.list_active_context/2)

      case reader.(project_id,
             query: query,
             limit: @max_knowledge_entries,
             kinds: @context_kinds,
             knowledge_scopes: @read_scopes
           ) do
        {:ok, entries} when is_list(entries) ->
          entries
          |> Enum.filter(&shareable_entry?/1)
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
    writer =
      Keyword.get(opts, :context_writer, &TriageProductRuntime.record_group_triage_context/4)

    case writer.(project_id, agent_id, batch_id, candidates) do
      {:ok, _summary} ->
        :ok

      {:error, reason} ->
        Logger.warning("group_triage_context_write_failed reason=#{inspect(reason)}")
        :ok
    end
  rescue
    exception ->
      Logger.warning("group_triage_context_write_failed #{inspect(exception.__struct__)}")
      :ok
  catch
    _kind, _reason -> :ok
  end

  def persist(_scope, _batch, _candidates, _opts), do: :ok

  defp shareable_entry?(%{kind: kind, payload: %{"knowledge_scope" => "project"}})
       when kind in @context_kinds,
       do: true

  defp shareable_entry?(_entry), do: false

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

          case format_sent_at(msg["sent_at_ms"]) do
            nil -> base
            timestamp -> Map.put(base, "message_ts", timestamp)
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
end
