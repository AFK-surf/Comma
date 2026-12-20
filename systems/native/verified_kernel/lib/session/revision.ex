defmodule SalixVerifiedKernel.Session.Revision do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{
    Command,
    Data,
    Effect,
    History,
    Lifecycle,
    PendingRevision,
    StorageDelta
  }

  def pack({:fresh, state}), do: {:session_fresh_revision, state}
  def pack({:committed, state, etag}), do: {:session_committed_revision, state, etag}
  def pack({:pending, cursor}), do: PendingRevision.pack(cursor)

  def unpack({:session_fresh_revision, state}), do: {:fresh, state}
  def unpack({:session_committed_revision, state, etag}), do: {:committed, state, etag}

  def unpack(saved) do
    case PendingRevision.unpack(saved) do
      nil -> nil
      cursor -> {:pending, cursor}
    end
  end

  def candidate({:fresh, state}),
    do: %{baseline: state, working: state, revision: nil, events: [], hwm: nil, dedupe_added: []}

  def candidate({:committed, state, etag}),
    do: %{baseline: state, working: state, revision: etag, events: [], hwm: nil, dedupe_added: []}

  def candidate({:pending, cursor}), do: cursor

  def pending?({:fresh, _}), do: true
  def pending?({:committed, _, _}), do: false
  def pending?({:pending, _}), do: true

  def baseline({:fresh, state}), do: {:fresh, state}
  def baseline({:committed, state, etag}), do: {:committed, state, etag}

  def baseline({:pending, cursor}) do
    if is_nil(cursor.revision),
      do: {:fresh, cursor.baseline},
      else: {:committed, cursor.baseline, cursor.revision}
  end

  def committed_result({state, {:ok, etag}}) when not is_nil(state),
    do: {pack({:committed, state, etag}), {:committed}}

  def committed_result(other), do: other

  def invalid, do: {nil, {:raised, {:invalid_observation, []}}}

  def with_input_hits(context, hits) do
    augment = fn state ->
      existing = Data.default(Data.field(state, :input_dedupe), Lifecycle.empty_set())
      cache = Data.add_dedupe(existing, hits)
      Data.write!(state, [{:input_dedupe, cache}])
    end

    case context do
      {:fresh, state} ->
        {:fresh, augment.(state)}

      {:committed, state, revision} ->
        {:committed, augment.(state), revision}

      {:pending, cursor} ->
        {:pending,
         %{cursor | baseline: augment.(cursor.baseline), working: augment.(cursor.working)}}
    end
  end

  def accept_plan_batch(outcome, {saved, {:done}}) when not is_nil(saved),
    do: {saved, {:planned, {outcome, true}}}

  def accept_plan_batch(outcome, {saved, response}) when not is_nil(saved),
    do: {{:session_revision_plan_batch, outcome, saved}, response}

  def accept_plan_batch(_outcome, {nil, response}), do: {nil, response}

  def stage_plan(cursor, [], _hwm, outcome), do: {pack(cursor), {:planned, {outcome, false}}}

  def stage_plan(cursor, events, hwm, outcome),
    do: accept_plan_batch(outcome, PendingRevision.write(candidate(cursor), events, hwm))

  def accept_plan(cursor, _mode, :fallback), do: {pack(cursor), {:planned, {:fallback, false}}}
  def accept_plan(cursor, _mode, :idle), do: {pack(cursor), {:planned, {:idle, false}}}

  def accept_plan(cursor, mode, {:activate, events, hwm}) when is_list(events) do
    if mode === :fast, do: stage_plan(cursor, events, hwm, :run), else: invalid()
  end

  def accept_plan(cursor, mode, {events, hwm, outcome}) when is_list(events) do
    if mode === :fast, do: invalid(), else: stage_plan(cursor, events, hwm, outcome)
  end

  def accept_plan(_cursor, _mode, _result), do: invalid()

  def plan(cursor, mode, observations) do
    working = candidate(cursor).working

    case Effect.run_raw(observations, fn -> Command.revision_plan(working, mode) end) do
      {:ok, result, rest} ->
        if Effect.settled?(rest), do: accept_plan(cursor, mode, result), else: invalid()

      {:observe, request, _remaining} ->
        {{:session_revision_plan, pack(cursor), mode, observations}, {:observe, request}}

      {:raised, reason} ->
        {nil, {:raised, reason}}
    end
  end

  def rebase_archive_commit(
        cursor,
        etag,
        expected_through,
        new_through,
        added_catalog,
        added_refs
      ) do
    working = candidate(cursor).working

    cond do
      not is_integer(expected_through) or not is_integer(new_through) or
        not is_list(added_catalog) or not is_map(added_refs) ->
        nil

      true ->
        current_through = Data.default(Data.field(working, :archived_through), 0)
        last_seq = Data.default(Data.field(working, :last_seq), 0)
        added = Data.wrap(added_catalog)
        existing_refs = Data.default(Data.field(working, :archive_refs), %{})

        cond do
          current_through !== expected_through ->
            nil

          not Data.greater?(new_through, current_through) ->
            nil

          not Data.at_most?(new_through, last_seq) ->
            nil

          added == [] or not Enum.all?(added, &History.valid_segment?/1) ->
            nil

          not is_map(existing_refs) ->
            nil

          true ->
            existing_catalog = Data.wrap(Data.default(Data.field(working, :segment_catalog), []))
            committed_base = StorageDelta.committed_view(working)

            event = %{
              "archived_through" => new_through,
              "segments" => existing_catalog ++ added
            }

            advanced = History.archive_advance(committed_base, event)

            merged_refs =
              Enum.reduce(Data.entries(added_refs), existing_refs, fn {k, v}, acc ->
                Data.put(acc, k, v)
              end)

            final_state = Data.write!(advanced, [{:archive_refs, merged_refs}])
            {:committed, final_state, etag}
        end
    end
  end

  def resident(current, operation, args) do
    case {operation, current} do
      {:fresh, state} when not is_nil(state) ->
        {pack({:fresh, state}), {:done}}

      {:init, state} when not is_nil(state) ->
        {pack({:committed, state, args}), {:done}}

      {:resume, {:session_revision_plan, saved, mode, observations}}
      when is_list(observations) ->
        case unpack(saved) do
          nil -> invalid()
          cursor -> plan(cursor, mode, observations ++ [args])
        end

      {op, {:session_revision_plan_batch, outcome, batch}} when op in [:run, :resume] ->
        accept_plan_batch(outcome, PendingRevision.resident(batch, op, args))

      {_, {:session_delta_batch, _, _}} ->
        PendingRevision.resident(current, operation, args)

      {_, {:session_delta_observe, _, _, _, _}} ->
        PendingRevision.resident(current, operation, args)

      {_, saved} when not is_nil(saved) ->
        case unpack(saved) do
          nil -> invalid()
          cursor -> resident_cursor(saved, cursor, operation, args)
        end

      _ ->
        invalid()
    end
  end

  defp resident_cursor(saved, cursor, operation, args) do
    case {operation, args} do
      {:working, _} ->
        c = candidate(cursor)
        {c.working, {:revision, c.revision, pending?(cursor)}}

      {:is_pending, _} ->
        {saved, {:pending, pending?(cursor)}}

      {:baseline, _} ->
        {pack(baseline(cursor)), {:done}}

      {:metadata, _} ->
        c = candidate(cursor)
        {saved, {:metadata, c.events, c.hwm}}

      {:delta, _} ->
        c = candidate(cursor)

        archive_changed? =
          Enum.any?(c.events, fn event -> Data.get_in_map(event, "type") === "archive_advance" end)

        case Effect.run([], fn ->
               StorageDelta.project(
                 c.baseline,
                 c.working,
                 is_nil(c.revision),
                 c.dedupe_added,
                 archive_changed?
               )
             end) do
          {:ok, delta} -> {saved, {:value, delta}}
          {:raised, reason} -> {nil, {:raised, reason}}
          _ -> invalid()
        end

      {:commit_delta, revision} when is_integer(revision) ->
        c = candidate(cursor)

        case Effect.run([], fn ->
               state = StorageDelta.committed_view(c.working)

               if is_map(Data.get_in_map(state, :archive_refs)) do
                 state
               else
                 Data.write!(state, [{:archive_refs, %{}}])
               end
             end) do
          {:ok, state} -> {pack({:committed, state, revision}), {:done}}
          {:raised, reason} -> {nil, {:raised, reason}}
          _ -> invalid()
        end

      {:rebase_archive_commit,
       {revision, expected_through, new_through, added_catalog, added_refs}}
      when is_integer(revision) ->
        case Effect.run([], fn ->
               rebase_archive_commit(
                 cursor,
                 revision,
                 expected_through,
                 new_through,
                 added_catalog,
                 added_refs
               )
             end) do
          {:ok, nil} -> {saved, {:fallback}}
          {:ok, next} -> {pack(next), {:done}}
          {:raised, reason} -> {nil, {:raised, reason}}
          _ -> invalid()
        end

      {:input_hits, hits} when is_list(hits) ->
        case Effect.run([], fn -> with_input_hits(cursor, hits) end) do
          {:ok, next} -> {pack(next), {:done}}
          {:raised, reason} -> {nil, {:raised, reason}}
          _ -> invalid()
        end

      {:write, {events, hwm}} when is_list(events) ->
        PendingRevision.resident(PendingRevision.pack(candidate(cursor)), :write, {events, hwm})

      {:plan, {mode, observations}} when is_list(observations) ->
        plan(cursor, mode, observations)

      _ ->
        invalid()
    end
  end
end
