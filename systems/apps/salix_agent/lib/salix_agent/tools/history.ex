defmodule SalixAgent.Tools.History do
  @moduledoc "Agent-only retrieval of original records in the current internal Session."
  require Logger
  alias SalixAgent.SessionHistory.{Source, Document, Episodes, Hot, Worker}
  @normal SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @max_terms 8
  @search %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "query" => %{
        "type" => "string",
        "description" =>
          "Literal terms separated by spaces, 2 to 128 Unicode code points, at most 8 terms."
      },
      "cursor" => %{"type" => "string", "description" => "Continuation from this query."},
      "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 20}
    },
    "required" => ["query"]
  }
  @list %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "cursor" => %{
        "type" => "string",
        "description" => "Continuation from history.list with the same role. Not with before_seq."
      },
      "before_seq" => %{
        "type" => "integer",
        "minimum" => 1,
        "description" => "List only records with seq strictly less than this. Not with cursor."
      },
      "role" => %{
        "type" => "string",
        "enum" => ["user"],
        "description" => "List only messages with this role, for example to reread user requests."
      },
      "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 20}
    },
    "required" => []
  }
  @get %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "seq" => %{"type" => "integer", "minimum" => 1},
      "offset" => %{
        "type" => "integer",
        "minimum" => 0,
        "description" => "Original text character offset; use next_offset."
      }
    },
    "required" => ["seq"]
  }

  def entries do
    [
      {"history.search",
       "Search original messages and tool results in this Session, including content removed from model context by compaction.\n\nNo cross-Session search. A hit contains every space-separated term as a normalized substring, in any order. Search for one or two distinctive words (a name, a path, a tool), not a sentence. Inspect complete: no matches in an incomplete answer does not establish absence; continue with next_cursor. Use history.get on a hit to read its original text.\n\nResults hold original records only. The first page may also list up to 3 episodes: summaries written at earlier compactions that a later compaction replaced in context, ranked by how many terms they contain. An episode states what was done or decided; history.get on its seq reads the whole summary.",
       @search, &__MODULE__.search/2, @normal, [safety: "read", runtimes: [:internal]]},
      {"history.list",
       "List brief original-history records in this Session, newest first. One entry per record, with seq, type, tool name and a short preview. before_seq starts the listing below a seq; role \"user\" lists only user messages. A role \"user\" entry has at: when the message was sent (else received or recorded), ISO 8601 UTC. To find messages since a time, list role \"user\" until at is earlier. Inspect complete: false means the listing stopped early, continue with next_cursor. Use history.get for details.",
       @list, &__MODULE__.list/2, @normal, [safety: "read", runtimes: [:internal]]},
      {"history.get",
       "Read a bounded page of an original record in this Session by its history.search seq. Includes pre-compaction text. Use next_offset for the rest.",
       @get, &__MODULE__.get/2, @normal, [safety: "read", runtimes: [:internal]]}
    ]
  end

  def search(args, ctx) do
    protect(ctx, fn ->
      with true <- Map.keys(args) -- ~w(query cursor limit) == [],
           query when is_binary(query) <- args["query"],
           query <- query |> String.trim() |> Document.fold(),
           terms <- query |> String.split() |> Enum.uniq(),
           true <-
             length(String.codepoints(query)) in 2..128 and not String.contains?(query, <<0>>) and
               length(terms) in 1..@max_terms do
        lookup(args, ctx, query, terms)
      else
        _ -> failure(:invalid_arguments, ctx)
      end
    end)
  end

  def list(args, ctx) do
    before = args["before_seq"]

    if Map.keys(args) -- ~w(cursor limit before_seq role) == [] and args["role"] in [nil, "user"] and
         (is_nil(before) or (is_integer(before) and before >= 1)) and
         (is_nil(before) or is_nil(args["cursor"])),
       do: lookup(args, ctx, args["role"] && ["role", args["role"]], args["role"] && :role),
       else: failure(:invalid_arguments, ctx)
  end

  # The cursor carries the query text (or the listed role); the indexes match
  # its terms. Records above the index position are read from the source, so a
  # lagging index never hides the newest records. A role listing reads only the
  # source: the index does not hold roles.
  defp lookup(args, ctx, key, terms) do
    Worker.hint(ctx.agent_id, ctx.session_id)

    protect(ctx, fn ->
      with limit <- args["limit"] || 10,
           true <- (is_integer(limit) and limit in 1..20) || {:error, :invalid_arguments},
           {:ok, state} <- Source.read(ctx.agent_id, ctx.session_id),
           {:ok, {ceiling, before_seq, before_part}} <-
             cursor(args["cursor"], key, state.last_seq, args["before_seq"]),
           position <- Hot.state(ctx.agent_id, ctx.session_id),
           floor <- if(terms == :role, do: 0, else: min(position.indexed, ceiling)),
           {:ok, tail, cut} <-
             Source.scan(
               ctx.agent_id,
               state,
               {floor, ceiling},
               {before_seq, before_part},
               &select(&1, terms),
               limit + 1,
               SystemsClock.monotonic_time(:millisecond) + Hot.scan_budget_ms()
             ),
           {:ok, {position, indexed, resume}} <-
             indexed(ctx, terms, position, floor, {before_seq, before_part}, limit, tail, cut) do
        rows = tail ++ indexed
        page = Enum.take(rows, limit)
        full = length(rows) > limit
        # A scan that stopped early continues there, not below the last hit.
        next =
          cond do
            full -> List.last(page)
            cut -> resume_row(cut)
            true -> resume_row(resume)
          end

        terms = if terms == :role, do: nil, else: terms

        response = %{
          "results" => Enum.map(page, &hit(&1, terms)),
          "scope" => "current_session",
          "source_through" => ceiling,
          "indexed_through" => position.indexed,
          # A page that is neither full nor scanned to the end stopped on its budget.
          "complete" => full or (is_nil(cut) and is_nil(resume)),
          "has_more" => next != nil,
          "next_cursor" => if(next, do: encode_cursor(key, ceiling, next))
        }

        # Episodes are summaries a later compaction replaced: the summary still
        # in model context sits above compacted_seq and is not one.
        episode_ceiling = min(ceiling, state[:compacted_seq] || 0)
        episodes = episodes(ctx, terms, args["cursor"], episode_ceiling)
        response = if episodes, do: Map.put(response, "episodes", episodes), else: response
        Jason.encode!(response)
      else
        error -> failure(error, ctx)
      end
    end)
  end

  # The source documents of one record that match, as the indexes hold them,
  # in index order: newest part first.
  defp select(record, :role) do
    if record.kind == "message" and record.data["role"] == "user",
      do: record |> Document.first_document() |> Enum.map(&put_at(&1, at(record.data))),
      else: []
  end

  defp select(record, nil), do: Document.first_document(record)

  defp select(%{kind: "fact"}, _terms), do: []

  defp select(record, terms) do
    record
    |> Document.documents()
    |> Enum.filter(fn doc -> Enum.all?(terms, &String.contains?(doc["text"], &1)) end)
    |> Enum.reverse()
  end

  # The indexes hold the records at or below floor. They are read only when
  # the source scan finished without filling the page, for the rows it lacks.
  defp indexed(_ctx, :role, position, _floor, _before, _limit, _tail, _cut),
    do: {:ok, {position, [], nil}}

  defp indexed(_ctx, _terms, position, floor, _before, limit, tail, cut)
       when floor <= 0 or length(tail) > limit or not is_nil(cut),
       do: {:ok, {position, [], nil}}

  defp indexed(ctx, terms, _position, floor, before, limit, tail, _cut) do
    {before_seq, before_part} = min(before, {floor + 1, 0})
    need = limit + 1 - length(tail)

    with {:ok, {position, hot, hot_resume}} <-
           Hot.snapshot(
             ctx.agent_id,
             ctx.session_id,
             terms,
             floor,
             before_seq,
             before_part,
             need
           )
           |> stage(:hot_index_unavailable),
         cold_need <- max(need - length(hot), 0),
         {:ok, cold, cold_resume} <-
           cold(
             ctx,
             terms,
             cold_ceiling(floor, position, hot_resume),
             before_seq,
             before_part,
             cold_need
           )
           |> stage(:cold_index_unavailable) do
      {:ok,
       {position, Enum.sort_by(hot ++ cold, &{&1["seq"], &1["part"]}, :desc),
        hot_resume || cold_resume}}
    end
  end

  # The first page of a search also lists the best matching compaction
  # summaries that a later compaction replaced. The episode lookup is
  # additive: no match or a failure leaves it out.
  defp episodes(_ctx, nil, _cursor, _ceiling), do: nil
  defp episodes(_ctx, _terms, cursor, _ceiling) when not is_nil(cursor), do: nil
  defp episodes(_ctx, _terms, nil, ceiling) when ceiling <= 0, do: nil

  defp episodes(ctx, terms, nil, ceiling) do
    kind = Episodes.kind()
    limit = Episodes.scan_limit()

    with {:ok, hot} <- Hot.summaries(ctx.agent_id, ctx.session_id, kind, terms, ceiling, limit),
         {:ok, cold} <-
           Worker.cold().summaries(ctx.agent_id, ctx.session_id, kind, terms, ceiling, limit) do
      case Episodes.rank(hot ++ cold, terms) do
        [] -> nil
        ranked -> ranked
      end
    else
      error ->
        Logger.warning(
          "history episodes skipped detail=#{inspect(error, limit: 8)} " <>
            "agent=#{ctx[:agent_id]} session=#{ctx[:session_id]}"
        )

        nil
    end
  rescue
    exception ->
      code =
        case exception do
          %{__struct__: Postgrex.Error, postgres: %{code: pg_code}} -> " code=#{pg_code}"
          _ -> ""
        end

      Logger.warning("history episodes skipped exception=#{inspect(exception.__struct__)}#{code}")

      nil
  end

  def get(args, ctx) do
    protect(ctx, fn ->
      with true <- Map.keys(args) -- ~w(seq offset) == [] || {:error, :invalid_arguments},
           seq <- args["seq"],
           true <- (is_integer(seq) and seq > 0) || {:error, :invalid_arguments},
           offset <- args["offset"] || 0,
           true <- (is_integer(offset) and offset >= 0) || {:error, :invalid_arguments},
           {:ok, state} <- Source.read(ctx.agent_id, ctx.session_id),
           {:ok, record} <- Source.record(ctx.agent_id, state, seq),
           true <- not Document.private_standing_memory?(record) || {:error, :not_found} do
        text = Document.text(record)
        length = String.length(text)
        part = String.slice(text, offset, 8000)

        result = %{
          "seq" => seq,
          "kind" => record.kind,
          "role" => record.data["role"],
          "tool_name" => record.data["tool_name"],
          "tool_call_id" => record.data["tool_call_id"],
          "created_at" => record.data["created_at"] || record.data["stored_at_ms"],
          "text" => part,
          "next_offset" => if(offset + 8000 < length, do: offset + 8000)
        }

        Jason.encode!(result)
      else
        error -> failure(error, ctx)
      end
    end)
  end

  # Cold rows sort below every hot row, so they wait until the hot scan finishes.
  defp cold_ceiling(ceiling, position, nil), do: min(ceiling, position.cold)
  defp cold_ceiling(_ceiling, _position, _resume), do: 0

  defp resume_row(nil), do: nil
  defp resume_row({seq, part}), do: %{"seq" => seq, "part" => part}

  defp cold(_, _, ceiling, _, _, limit) when ceiling <= 0 or limit <= 0, do: {:ok, [], nil}

  defp cold(ctx, q, ceiling, seq, part, limit) do
    cold_mod = Worker.cold()

    result =
      if Code.ensure_loaded?(cold_mod) and function_exported?(cold_mod, :search_page, 8) do
        cold_mod.search_page(
          ctx.agent_id,
          ctx.session_id,
          q,
          ceiling,
          seq,
          part,
          limit,
          Hot.scan_budget_ms()
        )
      else
        cold_mod.search(ctx.agent_id, ctx.session_id, q, ceiling, seq, part, limit)
      end

    case result do
      {:ok, rows, resume} -> {:ok, rows, resume}
      {:ok, rows} -> {:ok, rows, nil}
      error -> error
    end
  end

  # When a message happened, as ISO 8601 UTC: the source send time, else its
  # arrival, else when it was recorded (legacy records hold seconds or ms).
  defp at(data) do
    input = if is_map(data["input_time"]), do: data["input_time"], else: %{}

    input["source_sent_at"] || input["received_at"] ||
      iso(data["delivered_at_ms"], :millisecond) || recorded_at(data["created_at"])
  end

  defp recorded_at(value) when is_integer(value) and value > 10_000_000_000,
    do: iso(value, :millisecond)

  defp recorded_at(value), do: iso(value, :second)

  defp iso(value, unit) when is_integer(value) do
    case DateTime.from_unix(value, unit) do
      {:ok, time} -> DateTime.to_iso8601(time)
      _ -> nil
    end
  end

  defp iso(_value, _unit), do: nil

  defp put_at(doc, nil), do: doc
  defp put_at(doc, at), do: Map.put(doc, "at", at)

  defp hit(row, nil) do
    row
    |> Map.take(~w(seq kind tool_name at))
    |> Map.put("preview", String.slice(row["text"], 0, 160))
  end

  defp hit(row, [first | _]) do
    {byte, _} = :binary.match(row["text"], first)
    prefix = binary_part(row["text"], 0, byte) |> String.length()

    row
    |> Map.take(~w(seq part kind tool_name))
    |> Map.put("snippet", String.slice(row["text"], max(0, prefix - 80), 400))
  end

  defp cursor(nil, _q, last, nil), do: {:ok, {last, last + 1, 0}}
  defp cursor(nil, _q, last, before), do: {:ok, {last, min(before, last + 1), 0}}

  defp cursor(raw, q, last, nil) when is_binary(raw) and byte_size(raw) <= 1024 do
    with {:ok, json} <- Base.url_decode64(raw, padding: false),
         {:ok, [^q, ceiling, seq, part]} <- Jason.decode(json),
         true <-
           is_integer(ceiling) and ceiling >= 0 and ceiling <= last and
             is_integer(seq) and seq > 0 and seq <= ceiling and is_integer(part) and part >= 0 and
             part < 4_294_967_295 do
      {:ok, {ceiling, seq, part}}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor(_, _, _, _), do: {:error, :invalid_cursor}

  defp encode_cursor(q, c, last),
    do: Jason.encode!([q, c, last["seq"], last["part"]]) |> Base.url_encode64(padding: false)

  # Hot and cold index stores return their own errors; the stage names which one failed.
  defp stage({:error, reason}, failed), do: {:error, {failed, reason}}
  defp stage(result, _failed), do: result

  @reasons ~w(invalid_arguments invalid_cursor unsupported_storage_format source_gap not_found
              hot_index_unavailable cold_index_unavailable index_timeout index_busy)a

  defp reason({:error, {reason, _detail}}) when reason in @reasons, do: reason
  defp reason({:error, reason}) when reason in @reasons, do: reason
  defp reason(reason) when reason in @reasons, do: reason
  defp reason(_other), do: :unavailable

  defp failure(error, ctx) do
    reason = reason(error)

    Logger.warning(
      "history tool failed reason=#{reason} detail=#{inspect(error, limit: 8)} " <>
        "agent=#{ctx[:agent_id]} session=#{ctx[:session_id]}"
    )

    Jason.encode!(%{
      "error" => "history_unavailable_or_invalid_request",
      "reason" => Atom.to_string(reason),
      "complete" => false,
      "message" =>
        "History lookup failed (#{reason}). Do not interpret this as no matches. " <>
          "Correct the arguments or retry later."
    })
  end

  defp protect(ctx, fun) do
    fun.()
  rescue
    exception in Postgrex.Error ->
      case exception.postgres do
        %{code: :query_canceled} -> failure(:index_timeout, ctx)
        %{code: :lock_not_available} -> failure(:index_busy, ctx)
        _ -> failure({:exception, Postgrex.Error}, ctx)
      end

    exception ->
      failure({:exception, exception.__struct__}, ctx)
  catch
    kind, _ -> failure({:caught, kind}, ctx)
  end
end
