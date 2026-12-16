defmodule SalixStore.StandingMemoryPolicy do
  @moduledoc """
  G4 content minimization gate, schema normalization, capacity enforcement, and
  anti-starvation eviction for Agent-private Standing Memory statements.

  Hard limits:
    * Rendered body: 4,096 UTF-8 bytes
    * Single statement: 384 UTF-8 bytes
    * Reserved correction budget: 512 UTF-8 bytes (non-correction statements
      combined may not exceed 3,584 UTF-8 bytes so pinned preferences cannot
      starve new corrections)
    * Default TTL for auto/non-pinned `decision` statements: 30 days
  """

  alias SalixStore.StatementList

  @hard_limit_bytes 4 * 1024
  @correction_reserved_bytes 512
  @non_correction_limit_bytes @hard_limit_bytes - @correction_reserved_bytes
  @max_statement_bytes 384
  @max_operations 32
  @default_decision_ttl_seconds 30 * 86_400

  @valid_kinds ~w(preference decision routing_hint correction)
  @valid_origins ~w(owner agent auto)

  @credential_patterns [
    ~r/\bsk-[A-Za-z0-9_-]{8,}\b/i,
    ~r/\b(?:xox[bpeao]|xapp)-[A-Za-z0-9-]{6,}\b/i,
    ~r/\b(?:gh[pousr]_[A-Za-z0-9]{10,}|github_pat_[A-Za-z0-9_]{10,})\b/,
    ~r/\bBearer\s+[A-Za-z0-9._~+\/-]{8,}/i,
    ~r/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/i,
    ~r/\b(?:api[_-]?key|access[_-]?token|auth[_-]?token|secret|token|password)\s*[:=]\s*\S{4,}/i
  ]

  @opaque_id_patterns [
    # Slack opaque user/DM/channel/group IDs (e.g. D01LINEXMPL, U01234567, C01234567, G01234567).
    # Excludes tokens embedded inside email addresses (e.g. CHRISTINE2@example.com).
    ~r/(?<![A-Za-z0-9._%+-])[DUGC](?=[A-Z0-9]*[0-9])[A-Z0-9]{8,}(?![A-Za-z0-9._%+-]*@|[A-Za-z0-9_-])/,
    # Feishu / Lark opaque open_id, chat_id, union_id, message_id, app_id.
    ~r/\b(?:ou|oc|on|om|cli)_[A-Za-z0-9_-]{8,}\b/,
    # Explicit opaque target assignments (e.g. chat_id=123456789, user_id: 987654321).
    ~r/\b(?:chat_id|user_id|open_id|channel_id|target_id)\s*[:=]\s*["']?[A-Za-z0-9_-]{5,}["']?/i
  ]

  def hard_limit_bytes, do: @hard_limit_bytes
  def correction_reserved_bytes, do: @correction_reserved_bytes
  def non_correction_limit_bytes, do: @non_correction_limit_bytes
  def max_statement_bytes, do: @max_statement_bytes
  def max_operations, do: @max_operations
  def default_decision_ttl_seconds, do: @default_decision_ttl_seconds
  def valid_kinds, do: @valid_kinds
  def valid_origins, do: @valid_origins

  @doc """
  Validates statement text against G4 content minimization rules:
  UTF-8, single line, non-empty, <= 384 bytes, no credentials/tokens, and no
  opaque platform target IDs.
  """
  @spec validate_text(term()) ::
          {:ok, String.t()} | {:error, {:invalid | :g4_rejected, String.t()}}
  def validate_text(text) when is_binary(text) do
    if not String.valid?(text) do
      {:error, {:invalid, "text must be UTF-8"}}
    else
      normalized = text |> String.replace(~r/\s*[\r\n]+\s*/, " ") |> String.trim()

      cond do
        normalized == "" ->
          {:error, {:invalid, "text must not be empty"}}

        byte_size(normalized) > @max_statement_bytes ->
          {:error,
           {:invalid, "a standing memory statement holds at most #{@max_statement_bytes} bytes"}}

        Enum.any?(@credential_patterns, &Regex.match?(&1, normalized)) or
            StatementList.contains_credential?(normalized) ->
          {:error,
           {:g4_rejected, "standing memory statements must not contain credentials or tokens"}}

        Enum.any?(@opaque_id_patterns, &Regex.match?(&1, normalized)) ->
          {:error,
           {:g4_rejected,
            "standing memory statements must not contain opaque platform target IDs"}}

        true ->
          {:ok, normalized}
      end
    end
  end

  def validate_text(_text), do: {:error, {:invalid, "text must be a string"}}

  @doc "Normalizes and validates a batch of standing memory operations."
  @spec normalize_operations(term(), keyword()) ::
          {:ok, [map()]} | {:error, {:invalid | :g4_rejected, String.t()}}
  def normalize_operations(operations, opts \\ [])

  def normalize_operations(operations, opts) when is_list(operations) do
    allow_empty = Keyword.get(opts, :allow_empty_operations, false)
    default_origin = Keyword.get(opts, :default_origin, "auto")
    default_pinned = Keyword.get(opts, :default_pinned, default_origin == "owner")

    cond do
      operations == [] and not allow_empty ->
        {:error, {:invalid, "operations must contain at least one operation"}}

      length(operations) > @max_operations ->
        {:error, {:invalid, "operations accepts at most #{@max_operations} operations"}}

      true ->
        operations
        |> Enum.reduce_while({:ok, []}, fn op, {:ok, acc} ->
          case normalize_operation(op, default_origin, default_pinned) do
            {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
            {:error, _} = err -> {:halt, err}
          end
        end)
        |> case do
          {:ok, acc} -> {:ok, Enum.reverse(acc)}
          error -> error
        end
    end
  end

  def normalize_operations(_operations, _opts),
    do: {:error, {:invalid, "operations must be a list"}}

  @doc """
  Applies normalized operations to a standing memory partition map, enforcing:
    * owner/pinned protection against `actor_origin == "auto"` mutations;
    * owner `replace` promotion (`origin: "owner"`, `pinned: true`, clears auto TTL);
    * deterministic default 30-day TTL on auto `decision` statements;
    * 4,096 B total rendered cap and 512 B reserved correction budget;
    * deterministic auto-eviction of non-pinned `origin == "auto"` statements
      (expired first via `DateTime.compare/2`, then oldest `confirmed_at || created_at`).

  Returns `{:ok, updated_partition, evicted_ids}`, `{:conflict, missing_ids}`,
  `{:error, {:protected_statement, ids}}`, or `{:error, {:overflow, bytes, limit}}`.
  """
  @spec apply_to_partition(map(), [map()], keyword()) ::
          {:ok, map(), [String.t()]}
          | {:conflict, [String.t()]}
          | {:error, {:protected_statement, [String.t()]}}
          | {:error, {:overflow, non_neg_integer(), pos_integer()}}
  def apply_to_partition(partition, operations, opts \\ [])
      when is_map(partition) and is_list(operations) do
    actor_origin = Keyword.get(opts, :actor_origin, "auto")
    now = Keyword.get_lazy(opts, :now, fn -> SystemsClock.timestamp(:utc_datetime_usec) end)
    now_iso = DateTime.to_iso8601(now)
    session_id = Keyword.get(opts, :session_id)
    cursors = Keyword.get(opts, :cursors) || partition["cursors"] || %{}
    current_clear_seq = Keyword.get(opts, :current_clear_seq, Keyword.get(opts, :cutoff_seq, 0))

    statements = List.wrap(partition["statements"])
    next_id = partition["next_id"] || 1
    by_id = Map.new(statements, &{&1["id"], &1})

    active_id_set =
      if actor_origin == "auto" do
        statements
        |> active_statements(cursors, session_id, current_clear_seq, now)
        |> MapSet.new(& &1["id"])
      else
        nil
      end

    target_ids =
      operations
      |> Enum.filter(&(&1["op"] in ~w(replace supersede confirm remove pin unpin)))
      |> Enum.map(& &1["id"])

    missing =
      target_ids
      |> Enum.reject(fn id ->
        if actor_origin == "auto" do
          MapSet.member?(active_id_set, id)
        else
          Map.has_key?(by_id, id)
        end
      end)
      |> Enum.uniq()

    cond do
      missing != [] ->
        {:conflict, missing}

      actor_origin == "auto" and Enum.any?(operations, &(&1["op"] in ~w(pin unpin clear_all))) ->
        {:error, {:protected_statement, []}}

      actor_origin == "auto" and
          Enum.any?(target_ids, fn id ->
            stmt = Map.fetch!(by_id, id)
            protected?(stmt)
          end) ->
        protected_ids =
          target_ids
          |> Enum.filter(&protected?(Map.fetch!(by_id, &1)))
          |> Enum.uniq()

        {:error, {:protected_statement, protected_ids}}

      true ->
        existing_ids = MapSet.new(statements, & &1["id"])

        {updated, next_id} =
          Enum.reduce(operations, {statements, next_id}, fn op, acc ->
            apply_operation(op, acc, actor_origin, now, now_iso)
          end)

        batch_new_ids =
          updated
          |> Enum.map(& &1["id"])
          |> Enum.reject(&MapSet.member?(existing_ids, &1))
          |> MapSet.new()

        case enforce_capacity(updated, now, batch_new_ids) do
          {:ok, kept, evicted_ids} ->
            {:ok,
             partition
             |> Map.put("statements", kept)
             |> Map.put("next_id", next_id), evicted_ids}

          {:error, _} = err ->
            err
        end
    end
  end

  @doc "Whether a statement is protected from automatic consolidation edits/eviction."
  @spec protected?(map()) :: boolean()
  def protected?(%{"origin" => "owner"}), do: true
  def protected?(%{"pinned" => true}), do: true
  def protected?(_), do: false

  @doc "Whether a statement is expired at `now` using `DateTime.compare/2`."
  @spec expired?(map(), DateTime.t() | String.t()) :: boolean()
  def expired?(%{"expires_at" => exp}, now) when is_binary(exp) and exp != "" do
    with {:ok, exp_dt, _} <- DateTime.from_iso8601(exp),
         {:ok, now_dt} <- parse_now(now) do
      DateTime.compare(exp_dt, now_dt) != :gt
    else
      _ -> false
    end
  end

  def expired?(_stmt, _now), do: false

  @doc """
  Whether an automatic statement from `session_id` falls at or before
  `cutoff_seq` and must stay hidden/ineligible for confirmation after a clear
  or forget cutoff.
  """
  @spec cleared_auto_statement?(map(), String.t() | nil, non_neg_integer()) :: boolean()
  def cleared_auto_statement?(
        %{
          "origin" => "auto",
          "source_session_id" => src_sid,
          "source_seq_range" => [_from, to_seq]
        },
        session_id,
        cutoff_seq
      )
      when is_binary(session_id) and src_sid == session_id and is_integer(to_seq) and
             is_integer(cutoff_seq) and cutoff_seq > 0 do
    to_seq <= cutoff_seq
  end

  def cleared_auto_statement?(_stmt, _session_id, _cutoff_seq), do: false

  @doc """
  Filters statements to the currently active set across ALL sessions in
  `cursors` (P1-3): excludes expired statements and any automatic statement
  whose own `source_session_id` has a `cutoff_seq` (or `current_clear_seq`
  when matching `current_session_id`) >= the statement's `source_seq_range` end.
  """
  @spec active_statements(
          [map()],
          map(),
          String.t() | nil,
          non_neg_integer(),
          DateTime.t() | String.t()
        ) :: [map()]
  def active_statements(statements, cursors, current_session_id, current_clear_seq, now)
      when is_list(statements) do
    statements
    |> Enum.reject(&expired?(&1, now))
    |> Enum.reject(
      &cleared_auto_statement_for_cursors?(&1, cursors, current_session_id, current_clear_seq)
    )
  end

  def active_statements(_, _, _, _, _), do: []

  defp cleared_auto_statement_for_cursors?(
         %{
           "origin" => "auto",
           "source_session_id" => src_sid,
           "source_seq_range" => [_from, to_seq]
         },
         cursors,
         current_session_id,
         current_clear_seq
       )
       when is_binary(src_sid) and src_sid != "" and is_integer(to_seq) do
    cursor = (is_map(cursors) && Map.get(cursors, src_sid)) || %{}
    cursor_cutoff = max(non_neg_int(cursor["cutoff_seq"]), non_neg_int(cursor["clear_seq"]))

    effective_cutoff =
      if is_binary(current_session_id) and src_sid == current_session_id do
        max(cursor_cutoff, non_neg_int(current_clear_seq))
      else
        cursor_cutoff
      end

    effective_cutoff > 0 and to_seq <= effective_cutoff
  end

  defp cleared_auto_statement_for_cursors?(_, _, _, _), do: false

  defp non_neg_int(v) when is_integer(v) and v >= 0, do: v
  defp non_neg_int(_), do: 0

  @doc "Filters statements to those active (non-expired and not hidden by `cutoff_seq`)."
  @spec visible_statements(
          [map()],
          DateTime.t() | String.t(),
          String.t() | nil,
          non_neg_integer()
        ) ::
          [map()]
  def visible_statements(statements, now, session_id, cutoff_seq) when is_list(statements) do
    cursors =
      if is_binary(session_id) and session_id != "" do
        %{session_id => %{"cutoff_seq" => non_neg_int(cutoff_seq)}}
      else
        %{}
      end

    active_statements(statements, cursors, session_id, cutoff_seq, now)
  end

  def visible_statements(_, _, _, _), do: []

  @doc "Renders statements as `- [id] text` lines."
  def render(statements), do: StatementList.render(statements)

  @doc "Rendered byte size of statements."
  def rendered_bytes(statements), do: StatementList.rendered_bytes(statements)

  # ---- internal ----

  defp apply_operation(%{"op" => "add"} = op, {statements, next_id}, _actor_origin, now, now_iso) do
    stmt = build_statement("s#{next_id}", op, now, now_iso)
    {statements ++ [stmt], next_id + 1}
  end

  defp apply_operation(
         %{"op" => "replace", "id" => id} = op,
         {statements, next_id},
         actor_origin,
         _now,
         now_iso
       ) do
    updated =
      Enum.map(statements, fn stmt ->
        if stmt["id"] == id do
          base =
            stmt
            |> Map.put("text", op["text"])
            |> maybe_put("kind", op["kind"])
            |> maybe_put("source_session_id", op["source_session_id"])
            |> maybe_put("source_seq_range", op["source_seq_range"])
            |> Map.put("confirmed_at", now_iso)

          if actor_origin == "owner" do
            # Owner editing an auto statement promotes it to owner + pinned and
            # clears any prior auto TTL unless explicitly specified in the op.
            base
            |> Map.put("origin", op["origin"] || "owner")
            |> Map.put("pinned", if(is_boolean(op["pinned"]), do: op["pinned"], else: true))
            |> Map.put(
              "expires_at",
              if(Map.has_key?(op, "expires_at"), do: op["expires_at"], else: nil)
            )
          else
            base
            |> maybe_put("origin", op["origin"])
            |> maybe_put_bool("pinned", op["pinned"])
            |> maybe_put_expires(op)
          end
        else
          stmt
        end
      end)

    {updated, next_id}
  end

  defp apply_operation(
         %{"op" => "supersede", "id" => id} = op,
         {statements, next_id},
         _actor_origin,
         now,
         now_iso
       ) do
    kept = Enum.reject(statements, &(&1["id"] == id))
    stmt = build_statement("s#{next_id}", op, now, now_iso)
    {kept ++ [stmt], next_id + 1}
  end

  defp apply_operation(
         %{"op" => "confirm", "id" => id} = op,
         {statements, next_id},
         _actor_origin,
         _now,
         now_iso
       ) do
    updated =
      Enum.map(statements, fn stmt ->
        if stmt["id"] == id do
          stmt
          |> Map.put("confirmed_at", now_iso)
          |> maybe_put("source_session_id", op["source_session_id"])
          |> maybe_put("source_seq_range", op["source_seq_range"])
          |> maybe_put_expires(op)
        else
          stmt
        end
      end)

    {updated, next_id}
  end

  defp apply_operation(
         %{"op" => "remove", "id" => id},
         {statements, next_id},
         _actor_origin,
         _now,
         _now_iso
       ) do
    {Enum.reject(statements, &(&1["id"] == id)), next_id}
  end

  defp apply_operation(
         %{"op" => "pin", "id" => id},
         {statements, next_id},
         _actor_origin,
         _now,
         _now_iso
       ) do
    updated =
      Enum.map(statements, fn stmt ->
        if stmt["id"] == id, do: Map.put(stmt, "pinned", true), else: stmt
      end)

    {updated, next_id}
  end

  defp apply_operation(
         %{"op" => "unpin", "id" => id},
         {statements, next_id},
         _actor_origin,
         _now,
         _now_iso
       ) do
    updated =
      Enum.map(statements, fn stmt ->
        if stmt["id"] == id, do: Map.put(stmt, "pinned", false), else: stmt
      end)

    {updated, next_id}
  end

  defp apply_operation(
         %{"op" => "clear_all"},
         {_statements, next_id},
         _actor_origin,
         _now,
         _now_iso
       ) do
    {[], next_id}
  end

  defp build_statement(id, op, now, now_iso) do
    kind = op["kind"] || "preference"
    origin = op["origin"] || "auto"
    pinned = op["pinned"] == true

    expires_at =
      cond do
        not is_nil(op["expires_at"]) ->
          op["expires_at"]

        kind == "decision" and origin != "owner" and not pinned ->
          now |> DateTime.add(@default_decision_ttl_seconds, :second) |> DateTime.to_iso8601()

        true ->
          nil
      end

    %{
      "id" => id,
      "text" => op["text"],
      "kind" => kind,
      "origin" => origin,
      "source_session_id" => op["source_session_id"],
      "source_seq_range" => op["source_seq_range"],
      "pinned" => pinned,
      "created_at" => now_iso,
      "confirmed_at" => now_iso,
      "expires_at" => expires_at
    }
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp maybe_put_bool(map, _key, nil), do: map
  defp maybe_put_bool(map, key, val) when is_boolean(val), do: Map.put(map, key, val)

  defp maybe_put_expires(map, op) do
    if Map.has_key?(op, "expires_at"), do: Map.put(map, "expires_at", op["expires_at"]), else: map
  end

  defp enforce_capacity(statements, now, batch_new_ids) do
    do_enforce_capacity(statements, now, batch_new_ids, [])
  end

  defp do_enforce_capacity(statements, now, batch_new_ids, evicted_ids) do
    total = rendered_bytes(statements)
    non_corr = rendered_bytes(Enum.reject(statements, &(&1["kind"] == "correction")))

    cond do
      total <= @hard_limit_bytes and non_corr <= @non_correction_limit_bytes ->
        {:ok, statements, Enum.reverse(evicted_ids)}

      non_corr > @non_correction_limit_bytes ->
        case pick_eviction_candidate(
               Enum.reject(statements, &(&1["kind"] == "correction")),
               now,
               batch_new_ids
             ) do
          nil ->
            {:error, {:overflow, non_corr, @non_correction_limit_bytes}}

          victim ->
            remaining = Enum.reject(statements, &(&1["id"] == victim["id"]))
            do_enforce_capacity(remaining, now, batch_new_ids, [victim["id"] | evicted_ids])
        end

      true ->
        case pick_eviction_candidate(statements, now, batch_new_ids) do
          nil ->
            {:error, {:overflow, total, @hard_limit_bytes}}

          victim ->
            remaining = Enum.reject(statements, &(&1["id"] == victim["id"]))
            do_enforce_capacity(remaining, now, batch_new_ids, [victim["id"] | evicted_ids])
        end
    end
  end

  defp pick_eviction_candidate(statements, now, batch_new_ids) do
    statements
    |> Enum.filter(fn stmt ->
      not protected?(stmt) and stmt["origin"] == "auto" and
        not MapSet.member?(batch_new_ids, stmt["id"])
    end)
    |> Enum.sort_by(fn stmt ->
      expired_rank = if expired?(stmt, now), do: 0, else: 1
      ts_us = parse_unix_us(stmt["confirmed_at"] || stmt["created_at"])
      {expired_rank, ts_us, stmt["id"] || ""}
    end)
    |> List.first()
  end

  defp parse_now(%DateTime{} = dt), do: {:ok, dt}

  defp parse_now(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse_now(_), do: :error

  defp parse_unix_us(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond)
      _ -> 0
    end
  end

  defp parse_unix_us(_), do: 0

  defp normalize_operation(%{"op" => "add"} = op, default_origin, default_pinned) do
    with :ok <-
           only_keys(
             op,
             ~w(op text kind origin source_session_id source_seq_range pinned expires_at)
           ),
         {:ok, text} <- validate_text(op["text"]),
         {:ok, kind} <- validate_kind(Map.get(op, "kind", "preference")),
         {:ok, origin} <- validate_origin(Map.get(op, "origin", default_origin)),
         {:ok, pinned} <- validate_pinned(Map.get(op, "pinned", default_pinned)),
         {:ok, source_session_id} <-
           validate_optional_string(op["source_session_id"], "source_session_id"),
         {:ok, source_seq_range} <- validate_seq_range(op["source_seq_range"]),
         {:ok, expires_at} <- validate_expires_at(op["expires_at"]) do
      {:ok,
       %{
         "op" => "add",
         "text" => text,
         "kind" => kind,
         "origin" => origin,
         "pinned" => pinned,
         "source_session_id" => source_session_id,
         "source_seq_range" => source_seq_range,
         "expires_at" => expires_at
       }}
    end
  end

  defp normalize_operation(%{"op" => op_name} = op, default_origin, default_pinned)
       when op_name in ~w(replace supersede) do
    with :ok <-
           only_keys(
             op,
             ~w(op id text kind origin source_session_id source_seq_range pinned expires_at)
           ),
         {:ok, id} <- validate_id(op["id"]),
         {:ok, text} <- validate_text(op["text"]),
         {:ok, kind} <-
           if(Map.has_key?(op, "kind"), do: validate_kind(op["kind"]), else: {:ok, nil}),
         {:ok, origin} <-
           if(Map.has_key?(op, "origin"),
             do: validate_origin(op["origin"]),
             else: {:ok, if(op_name == "supersede", do: default_origin, else: nil)}
           ),
         {:ok, pinned} <-
           if(Map.has_key?(op, "pinned"),
             do: validate_pinned(op["pinned"]),
             else: {:ok, if(op_name == "supersede", do: default_pinned, else: nil)}
           ),
         {:ok, source_session_id} <-
           validate_optional_string(op["source_session_id"], "source_session_id"),
         {:ok, source_seq_range} <- validate_seq_range(op["source_seq_range"]),
         {:ok, expires_at} <- validate_expires_at(op["expires_at"]) do
      normalized =
        %{
          "op" => op_name,
          "id" => id,
          "text" => text,
          "kind" => kind,
          "origin" => origin,
          "pinned" => pinned,
          "source_session_id" => source_session_id,
          "source_seq_range" => source_seq_range
        }

      normalized =
        if Map.has_key?(op, "expires_at"),
          do: Map.put(normalized, "expires_at", expires_at),
          else: normalized

      {:ok, normalized}
    end
  end

  defp normalize_operation(%{"op" => "confirm"} = op, _default_origin, _default_pinned) do
    with :ok <- only_keys(op, ~w(op id source_session_id source_seq_range expires_at)),
         {:ok, id} <- validate_id(op["id"]),
         {:ok, source_session_id} <-
           validate_optional_string(op["source_session_id"], "source_session_id"),
         {:ok, source_seq_range} <- validate_seq_range(op["source_seq_range"]),
         {:ok, expires_at} <- validate_expires_at(op["expires_at"]) do
      normalized = %{
        "op" => "confirm",
        "id" => id,
        "source_session_id" => source_session_id,
        "source_seq_range" => source_seq_range
      }

      normalized =
        if Map.has_key?(op, "expires_at"),
          do: Map.put(normalized, "expires_at", expires_at),
          else: normalized

      {:ok, normalized}
    end
  end

  defp normalize_operation(%{"op" => op_name} = op, _default_origin, _default_pinned)
       when op_name in ~w(remove pin unpin) do
    with :ok <- only_keys(op, ~w(op id)),
         {:ok, id} <- validate_id(op["id"]) do
      {:ok, %{"op" => op_name, "id" => id}}
    end
  end

  defp normalize_operation(%{"op" => "clear_all"} = op, _default_origin, _default_pinned) do
    with :ok <- only_keys(op, ~w(op)) do
      {:ok, %{"op" => "clear_all"}}
    end
  end

  defp normalize_operation(_op, _default_origin, _default_pinned) do
    {:error,
     {:invalid,
      "each operation needs op add, replace, supersede, confirm, remove, pin, unpin, or clear_all"}}
  end

  defp only_keys(map, allowed) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      extra -> {:error, {:invalid, "unsupported operation fields: #{Enum.join(extra, ", ")}"}}
    end
  end

  defp validate_id(id) when is_binary(id) do
    if Regex.match?(~r/\As[1-9][0-9]{0,9}\z/, id),
      do: {:ok, id},
      else: {:error, {:invalid, "id must be a statement id such as s3"}}
  end

  defp validate_id(_), do: {:error, {:invalid, "id must be a statement id such as s3"}}

  defp validate_kind(kind) when kind in @valid_kinds, do: {:ok, kind}

  defp validate_kind(_),
    do: {:error, {:invalid, "kind must be one of #{Enum.join(@valid_kinds, ", ")}"}}

  defp validate_origin(origin) when origin in @valid_origins, do: {:ok, origin}

  defp validate_origin(_),
    do: {:error, {:invalid, "origin must be one of #{Enum.join(@valid_origins, ", ")}"}}

  defp validate_pinned(val) when is_boolean(val), do: {:ok, val}
  defp validate_pinned(_), do: {:error, {:invalid, "pinned must be a boolean"}}

  defp validate_optional_string(nil, _field), do: {:ok, nil}

  defp validate_optional_string(val, field) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: {:ok, nil}, else: {:ok, trimmed}
  rescue
    _ -> {:error, {:invalid, "#{field} must be a string"}}
  end

  defp validate_optional_string(_, field), do: {:error, {:invalid, "#{field} must be a string"}}

  defp validate_seq_range(nil), do: {:ok, nil}

  defp validate_seq_range([from_seq, to_seq])
       when is_integer(from_seq) and is_integer(to_seq) and from_seq > 0 and to_seq >= from_seq,
       do: {:ok, [from_seq, to_seq]}

  defp validate_seq_range(_),
    do: {:error, {:invalid, "source_seq_range must be [from_seq, to_seq] with 0 < from <= to"}}

  defp validate_expires_at(nil), do: {:ok, nil}

  defp validate_expires_at(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> {:ok, DateTime.to_iso8601(dt)}
      _ -> {:error, {:invalid, "expires_at must be an ISO 8601 timestamp or nil"}}
    end
  end

  defp validate_expires_at(_),
    do: {:error, {:invalid, "expires_at must be an ISO 8601 timestamp or nil"}}
end
