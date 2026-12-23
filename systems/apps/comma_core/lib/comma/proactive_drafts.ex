defmodule Comma.ProactiveDrafts do
  @moduledoc """
  Disposable silent PRD drafts (`ephemeral_proactive_drafts`, `REQ-R-02`).

  A draft has no lifecycle states. It is readable while its row exists,
  `burn_at IS NULL` and `expires_at > now`. Anything else only waits for the
  hard delete: a discard sets `burn_at` ten seconds ahead (reads and Apply from
  every device are refused at once, and the owner may undo until then); the
  24-hour `expires_at` ends an unopened draft. `row_generation` changes with
  each rewrite and discard, so a delayed delete or undo of an older generation
  does nothing.

  Revoking a contributing source deletes its drafts in the same transaction
  and under the same profile lock as its pooled items
  (`Comma.MemberSourceItems.purge_source/3`, `reset/1`, `purge_toolkits/2`).
  A write takes that lock too and needs every contributing source still
  enabled, so a read that a revocation overtook never brings a draft back.

  Each owner root has at most one row (`workspace_id`, `owner_user_id`,
  `root_key`). The Home matter of the root (`SalixIM.MailInteraction`) keeps
  only the opaque handle (`draft_id`, `draft_rev`), never the body.
  """

  import Ecto.Query

  alias Comma.Data.EphemeralProactiveDraft, as: Draft
  alias Comma.Data.RecommendationProfile
  alias Comma.Repo

  @max_body_bytes 65_536
  @max_artifact_bytes 2_097_152
  @max_demo_bytes 131_072
  @allowed_image_mimes ~w(image/png image/jpeg image/webp)
  @meta_fields Draft.__schema__(:fields) -- [:artifact_bytes]
  @ttl_ms 24 * 60 * 60 * 1000
  @burn_ms 10_000
  @claim_ms 60_000

  def max_body_bytes, do: @max_body_bytes
  def max_artifact_bytes, do: @max_artifact_bytes
  def burn_ms, do: @burn_ms
  def claim_ms, do: @claim_ms

  @doc "Whether `row` is readable at `now`."
  def readable?(%Draft{burn_at: nil, expires_at: %DateTime{} = expires}, %DateTime{} = now),
    do: DateTime.compare(expires, now) == :gt

  def readable?(_row, _now), do: false

  def get_readable(id, owner, ws, now, opts \\ [])

  def get_readable(id, owner, ws, now, opts) when is_binary(id) do
    rev = opts[:expected_rev]

    q =
      from(d in Draft, where: d.id == ^id and d.owner_user_id == ^owner and d.workspace_id == ^ws)

    q = if opts[:with_artifact], do: q, else: from(d in q, select: struct(d, ^@meta_fields))
    q = if is_integer(rev), do: from(d in q, where: d.draft_rev == ^rev), else: q

    case Repo.one(q) do
      %Draft{} = row ->
        if readable?(row, now), do: {:ok, row}, else: {:error, :draft_unavailable}

      nil when is_integer(rev) ->
        if match?({:ok, _}, get_readable(id, owner, ws, now)),
          do: {:error, :draft_rev_changed},
          else: {:error, :draft_unavailable}

      nil ->
        {:error, :draft_unavailable}
    end
  end

  def get_readable(_, _, _, _, _), do: {:error, :draft_unavailable}

  def get_readable_with_artifact(id, owner, ws, now, rev \\ nil),
    do: get_readable(id, owner, ws, now, with_artifact: true, expected_rev: rev)

  @doc "The owner's readable drafts in `workspace_id`, newest first, without bodies or artifact bytes."
  def list_readable(owner_user_id, workspace_id, %DateTime{} = now, limit \\ 20) do
    Repo.all(
      from(d in Draft,
        where:
          d.owner_user_id == ^owner_user_id and d.workspace_id == ^workspace_id and
            is_nil(d.burn_at) and d.expires_at > ^now,
        order_by: [desc: d.updated_at],
        limit: ^limit,
        select:
          map(
            d,
            ^~w(id draft_rev root_key mail_key title artifact_kind artifact_mime expires_at)a
          )
      )
    )
  end

  @doc "The owner's readable drafts in `workspace_id` matching `draft_ids` (up to 64), metadata only without bodies or artifact bytes."
  def list_readable_by_ids(owner_user_id, workspace_id, draft_ids, %DateTime{} = now)
      when is_binary(owner_user_id) and is_binary(workspace_id) and is_list(draft_ids) do
    ids =
      draft_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.take(64)

    if ids == [] do
      []
    else
      Repo.all(
        from(d in Draft,
          where:
            d.owner_user_id == ^owner_user_id and d.workspace_id == ^workspace_id and
              d.id in ^ids and is_nil(d.burn_at) and d.expires_at > ^now,
          order_by: [desc: d.updated_at, asc: d.id],
          select:
            map(
              d,
              ^~w(id draft_rev root_key mail_key title artifact_kind artifact_mime expires_at intent_epoch contributing_sources)a
            )
        )
      )
    end
  end

  def list_readable_by_ids(_owner_user_id, _workspace_id, _draft_ids, _now), do: []

  @doc "The owner's draft row of `root_key`, in any state (metadata only, no `artifact_bytes`), or nil."
  def for_root(workspace_id, owner_user_id, root_key) do
    Repo.one(
      from(d in Draft,
        where:
          d.workspace_id == ^workspace_id and d.owner_user_id == ^owner_user_id and
            d.root_key == ^root_key,
        select: struct(d, ^@meta_fields)
      )
    )
  end

  @doc """
  Writes the root's next draft revision. `attrs` holds `profile_id`,
  `owner_user_id`, `workspace_id`, `root_key`, `mail_key`, `intent_epoch`,
  `evidence_rev`, `title`, `contributing_sources` and `body_markdown`
  (at most 64 KiB; a larger body is refused, never cut), and
  `expected_rev`: the readable revision a rewrite replaces, or nil for a
  first draft. A changed revision is `:draft_rev_changed`; a draft inside
  its burn window is `:draft_unavailable`.

  Under the profile and row locks, PG DML executes first (so deterministic DB
  errors never touch Home), then `commit_handle` receives `%{draft_id, draft_rev}`
  (plus `replaced_id` when replacing an unheld orphan row) and records it on the
  Home matter (`:ok`); any error rolls the PG write back, so an accepted
  proposal can never get a new body.
  """
  def put(%{} = attrs, %DateTime{} = now, commit_handle) when is_function(commit_handle, 1) do
    {kind, mime, bytes} =
      {attrs[:artifact_kind] || "prd", attrs[:artifact_mime], attrs[:artifact_bytes]}

    cond do
      not is_binary(attrs[:body_markdown]) or byte_size(attrs.body_markdown) > @max_body_bytes ->
        {:error, :draft_too_large}

      kind == "image" and is_binary(bytes) and byte_size(bytes) > @max_artifact_bytes ->
        {:error, :artifact_too_large}

      kind == "demo" and is_binary(bytes) and byte_size(bytes) > @max_demo_bytes ->
        {:error, :artifact_too_large}

      not ((kind == "prd" and is_nil(mime) and is_nil(bytes)) or
             (kind == "image" and mime in @allowed_image_mimes and is_binary(bytes) and
                byte_size(bytes) > 0) or
               (kind == "demo" and mime == "text/html" and is_binary(bytes) and
                  byte_size(bytes) > 0)) ->
        {:error, :invalid_artifact}

      true ->
        Repo.transaction(fn ->
          # The same profile lock as source purges: a draft built from a read
          # that a revocation or reset overtook can no longer be written.
          profile =
            Repo.one(
              from(p in RecommendationProfile,
                where: p.id == ^attrs.profile_id and p.user_id == ^attrs.owner_user_id,
                lock: "FOR UPDATE"
              )
            )

          enabled = if profile, do: Comma.MemberSourceItems.enabled_source_ids(profile), else: []

          if is_nil(profile) or
               not Enum.all?(
                 attrs.contributing_sources,
                 &(&1["source_id"] in ["desktop_note" | enabled])
               ) do
            Repo.rollback(:source_revoked)
          end

          # A reset of the profile (automatic messages turned off and on) since
          # the draft's evaluation fences it out, under the same lock.
          expected_reset = Map.get(attrs, :expected_reset_generation)

          if is_integer(expected_reset) and profile.proactive_reset_generation != expected_reset do
            Repo.rollback(:profile_reset)
          end

          current =
            Repo.one(
              from(d in Draft,
                where:
                  d.workspace_id == ^attrs.workspace_id and
                    d.owner_user_id == ^attrs.owner_user_id and d.root_key == ^attrs.root_key,
                lock: "FOR UPDATE"
              )
            )

          # Revision compare-and-set: a rewrite names the readable revision it
          # replaces; a first draft expects none. A burning draft is never
          # revived or replaced before its burn is due.
          expected = Map.get(attrs, :expected_rev)
          replaces = Map.get(attrs, :replaces)

          requested_id =
            case Map.get(attrs, :draft_id) do
              "pdr_" <> _ = custom_id when byte_size(custom_id) <= 128 -> custom_id
              _ -> nil
            end

          {id, rev, generation, replaced_id} =
            cond do
              is_nil(current) ->
                if is_nil(expected),
                  do: {requested_id || new_id(), 1, 1, nil},
                  else: Repo.rollback(:draft_rev_changed)

              burning?(current, now) ->
                Repo.rollback(:draft_unavailable)

              readable?(current, now) and current.draft_rev == expected ->
                if is_binary(requested_id) and requested_id != current.id do
                  Repo.rollback(:draft_rev_changed)
                end

                {current.id, current.draft_rev + 1, current.row_generation + 1, nil}

              readable?(current, now) and is_nil(expected) and is_binary(replaces) and
                  replaces == current.id ->
                next_id = requested_id || new_id()

                if next_id == current.id do
                  Repo.rollback(:draft_rev_changed)
                end

                {next_id, 1, current.row_generation + 1, current.id}

              readable?(current, now) ->
                Repo.rollback(:draft_rev_changed)

              is_nil(expected) ->
                {requested_id || new_id(), 1, current.row_generation + 1, nil}

              true ->
                Repo.rollback(:draft_rev_changed)
            end

          if current && current.id != id, do: Repo.delete!(current)

          fields = %{
            profile_id: attrs.profile_id,
            owner_user_id: attrs.owner_user_id,
            workspace_id: attrs.workspace_id,
            root_key: attrs.root_key,
            mail_key: attrs.mail_key,
            intent_epoch: attrs.intent_epoch,
            draft_rev: rev,
            row_generation: generation,
            evidence_rev: attrs.evidence_rev,
            title: attrs.title,
            contributing_sources: attrs.contributing_sources,
            body_markdown: attrs.body_markdown,
            artifact_kind: kind,
            artifact_mime: mime,
            artifact_bytes: bytes,
            burn_at: nil,
            claimed_device_id: nil,
            claim_expires_at: nil
          }

          row =
            if current && current.id == id do
              current |> Ecto.Changeset.change(fields) |> Repo.update!()
            else
              Repo.insert!(
                struct(
                  Draft,
                  Map.merge(fields, %{
                    id: id,
                    expires_at: DateTime.add(now, @ttl_ms, :millisecond)
                  })
                )
              )
            end

          handle =
            if is_binary(replaced_id),
              do: %{draft_id: id, draft_rev: rev, replaced_id: replaced_id},
              else: %{draft_id: id, draft_rev: rev}

          case commit_handle.(handle) do
            :ok -> row
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
    end
  end

  @doc """
  Atomically claims a readable draft for one device with a 60-second lease.
  Another device holding a live lease gets `{:error, :claimed_elsewhere}`.
  """
  def claim(id, owner_user_id, workspace_id, device_id, %DateTime{} = now)
      when is_binary(device_id) do
    until = DateTime.add(now, @claim_ms, :millisecond)

    {count, rows} =
      from(d in Draft,
        where:
          d.id == ^id and d.owner_user_id == ^owner_user_id and d.workspace_id == ^workspace_id and
            is_nil(d.burn_at) and d.expires_at > ^now and
            (is_nil(d.claimed_device_id) or d.claim_expires_at <= ^now or
               d.claimed_device_id == ^device_id),
        select: struct(d, ^@meta_fields)
      )
      |> Repo.update_all(set: [claimed_device_id: device_id, claim_expires_at: until])

    case {count, rows} do
      {1, [row]} ->
        {:ok, row}

      _ ->
        case get_readable(id, owner_user_id, workspace_id, now) do
          {:ok, _row} -> {:error, :claimed_elsewhere}
          error -> error
        end
    end
  end

  @doc """
  Runs `fun` with the readable draft `id` at `draft_rev` locked (`FOR UPDATE`)
  in one transaction: a concurrent discard or rewrite waits until `fun`
  returns. `now` may be a 0-arity function read once the lock is held. `fun` returns `{:ok, value}` or `{:error, reason}` (rolled back).
  """
  def with_locked(id, owner_user_id, workspace_id, draft_rev, now, fun)
      when is_function(fun, 1) and (is_function(now, 0) or is_struct(now, DateTime)) do
    Repo.transaction(fn ->
      _ = lock_owner_profile(workspace_id, owner_user_id)

      row =
        Repo.one(
          from(d in Draft,
            where:
              d.id == ^id and d.owner_user_id == ^owner_user_id and
                d.workspace_id == ^workspace_id,
            select: struct(d, ^@meta_fields),
            lock: "FOR UPDATE"
          )
        )

      # The time is read after the lock is held: a wait or a slow probe
      # before it cannot carry an expired draft through.
      now = if is_function(now, 0), do: now.(), else: now

      cond do
        not readable?(row, now) -> Repo.rollback(:draft_unavailable)
        row.draft_rev != draft_rev -> Repo.rollback(:draft_rev_changed)
        true -> :ok
      end

      case fun.(row) do
        {:ok, value} -> value
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  Runs `fun` with the owner's profile and root draft row (or `nil`) locked
  (`FOR UPDATE`) in the same `Profile -> Draft` lock order as `put/3` and
  source purges.
  """
  def with_root_locked(owner_user_id, workspace_id, root_key, fun)
      when is_binary(owner_user_id) and is_binary(workspace_id) and is_binary(root_key) and
             is_function(fun, 1) do
    Repo.transaction(fn ->
      _ = lock_owner_profile(workspace_id, owner_user_id)

      current =
        Repo.one(
          from(d in Draft,
            where:
              d.workspace_id == ^workspace_id and d.owner_user_id == ^owner_user_id and
                d.root_key == ^root_key,
            select: struct(d, ^@meta_fields),
            lock: "FOR UPDATE"
          )
        )

      case fun.(current) do
        {:ok, value} -> value
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc "Marks an already-locked draft row as burning (`burn_at = now + 10 s`)."
  def burn_locked!(%Draft{} = row, %DateTime{} = now) do
    burn_at = DateTime.add(now, @burn_ms, :millisecond)

    row
    |> Ecto.Changeset.change(burn_at: burn_at, row_generation: row.row_generation + 1)
    |> Repo.update!()
  end

  @doc "Deletes an already-locked draft row inside the caller's transaction."
  def delete_locked!(%Draft{} = row) do
    Repo.delete!(row)
    :ok
  end

  defp lock_owner_profile(workspace_id, owner_user_id) do
    Repo.one(
      from(p in RecommendationProfile,
        where: p.workspace_id == ^workspace_id and p.user_id == ^owner_user_id,
        select: p.id,
        lock: "FOR UPDATE"
      )
    )
  end

  @doc """
  Discards a readable draft: `burn_at = now + 10 s` and a new
  `row_generation`. Reads and Apply fail at once. A repeated discard inside
  the window returns the same burn.
  """
  def discard(id, owner_user_id, workspace_id, draft_rev, %DateTime{} = now) do
    case discard_with_status(id, owner_user_id, workspace_id, draft_rev, now) do
      {:ok, row, _changed?} -> {:ok, row}
      error -> error
    end
  end

  @doc """
  Like `discard/5`, also reporting whether this call transitioned the row into
  the burn window (`true`) or replayed an existing burn inside 10 s (`false`).
  """
  def discard_with_status(id, owner_user_id, workspace_id, draft_rev, %DateTime{} = now) do
    burn_at = DateTime.add(now, @burn_ms, :millisecond)

    {count, rows} =
      from(d in Draft,
        where:
          d.id == ^id and d.owner_user_id == ^owner_user_id and d.workspace_id == ^workspace_id and
            d.draft_rev == ^draft_rev and is_nil(d.burn_at) and d.expires_at > ^now,
        select: struct(d, ^@meta_fields)
      )
      |> Repo.update_all(set: [burn_at: burn_at], inc: [row_generation: 1])

    case {count, rows} do
      {1, [row]} ->
        {:ok, row, true}

      _ ->
        case Repo.get(Draft, id) do
          %Draft{owner_user_id: ^owner_user_id, workspace_id: ^workspace_id, burn_at: %DateTime{}} =
              row ->
            if DateTime.compare(row.burn_at, now) == :gt,
              do: {:ok, row, false},
              else: {:error, :draft_unavailable}

          %Draft{owner_user_id: ^owner_user_id, workspace_id: ^workspace_id} ->
            {:error, :draft_rev_changed}

          _ ->
            {:error, :draft_unavailable}
        end
    end
  end

  @doc """
  Undoes a discard: one compare-and-set on `row_generation` while the burn is
  still ahead. Returns `{:error, :burn_window_elapsed}` otherwise.
  """
  def undo_discard(id, owner_user_id, workspace_id, row_generation, %DateTime{} = now)
      when is_integer(row_generation) do
    {count, rows} =
      from(d in Draft,
        where:
          d.id == ^id and d.owner_user_id == ^owner_user_id and d.workspace_id == ^workspace_id and
            d.row_generation == ^row_generation and not is_nil(d.burn_at) and d.burn_at > ^now,
        select: struct(d, ^@meta_fields)
      )
      |> Repo.update_all(set: [burn_at: nil])

    case {count, rows} do
      {1, [row]} -> {:ok, row}
      _ -> {:error, :burn_window_elapsed}
    end
  end

  defp burning?(%Draft{burn_at: %DateTime{} = burn_at}, now),
    do: DateTime.compare(burn_at, now) == :gt

  defp burning?(_row, _now), do: false

  @doc """
  Hard-deletes exactly one draft revision: `id` at `draft_rev` of `root_key`
  for the owner in the Workspace, and, with `evidence_rev`, only that
  evidence. A later revision, another root or another owner's draft stays.
  Returns the number of rows deleted.
  """
  def delete(
        %{owner_user_id: owner, workspace_id: ws, root_key: root, id: id, draft_rev: rev} =
          ref
      )
      when is_binary(id) and is_integer(rev) do
    query =
      from(d in Draft,
        where:
          d.id == ^id and d.owner_user_id == ^owner and d.workspace_id == ^ws and
            d.root_key == ^root and d.draft_rev == ^rev
      )

    query =
      case Map.get(ref, :evidence_rev) do
        evidence when is_binary(evidence) -> from(d in query, where: d.evidence_rev == ^evidence)
        _ -> query
      end

    {count, _} = Repo.delete_all(query)
    count
  end

  def delete(_ref), do: 0

  @doc """
  The scheduled delete of draft `id`: deletes it only when it has expired, or
  when its burn of generation `row_generation` is due. An undone or rewritten
  draft stays. Idempotent.
  """
  def reap(id, row_generation, %DateTime{} = now) when is_binary(id) do
    {count, _} =
      from(d in Draft,
        where:
          d.id == ^id and
            (d.expires_at <= ^now or
               (not is_nil(d.burn_at) and d.burn_at <= ^now and
                  d.row_generation == ^row_generation))
      )
      |> Repo.delete_all()

    count
  end

  @doc "Deletes up to `batch` expired or burned drafts; the hourly sweep."
  def sweep(%DateTime{} = now, batch \\ 1_000) do
    ids =
      from(d in Draft,
        where: d.expires_at <= ^now or (not is_nil(d.burn_at) and d.burn_at <= ^now),
        limit: ^batch,
        select: d.id
      )

    {count, _} = from(d in Draft, where: d.id in subquery(ids)) |> Repo.delete_all()
    count
  end

  @doc "Deletes the drafts of `profile_ids` that `source_id` contributed to. Call under the profile lock."
  def purge_source(profile_ids, source_id) when is_list(profile_ids) and is_binary(source_id) do
    from(d in Draft,
      where:
        d.profile_id in ^profile_ids and
          fragment(
            "EXISTS (SELECT 1 FROM jsonb_array_elements(?) s WHERE s->>'source_id' = ?)",
            d.contributing_sources,
            ^source_id
          )
    )
    |> Repo.delete_all()

    :ok
  end

  @doc "Deletes the drafts of `profile_ids` that any of `toolkits` contributed to. Call under the profile lock."
  def purge_toolkits(profile_ids, toolkits) when is_list(profile_ids) and is_list(toolkits) do
    from(d in Draft,
      where:
        d.profile_id in ^profile_ids and
          fragment(
            "EXISTS (SELECT 1 FROM jsonb_array_elements(?) s WHERE s->>'toolkit' = ANY(?))",
            d.contributing_sources,
            ^toolkits
          )
    )
    |> Repo.delete_all()

    :ok
  end

  @doc "Deletes every draft of `profile_id`. Call under the profile lock."
  def purge_profile(profile_id) when is_binary(profile_id) do
    from(d in Draft, where: d.profile_id == ^profile_id) |> Repo.delete_all()
    :ok
  end

  defp new_id,
    do: "pdr_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
end
