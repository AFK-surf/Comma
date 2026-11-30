defmodule SalixStore.Stations.Revocations do
  @moduledoc """
  Member credentials taken back before they expire. A credential lasts 30
  days and stations check it offline, so a revocation is
  a per-Group row `{kind, id, at}` told to that Group's stations: every
  credential of the account (`sub`) or Auth Session (`sid`) issued at or
  before `at` is refused. Rows are told for 31 days and then pruned.

  Which Groups an account's revocation reaches is the product's decision;
  the caller names them. Telling connected stations belongs to the caller
  (`SalixStore.Stations.Events.publish/1`), from the revocations `revoke/4`
  returns, once its own transaction committed.
  """

  use Ecto.Schema
  import Ecto.Query

  alias SalixStore.Repo

  @primary_key false
  schema "salix_station_revocations" do
    field(:tenant_id, :string)
    field(:group_id, :string, primary_key: true)
    field(:kind, :string, primary_key: true)
    field(:subject_id, :string, primary_key: true)
    field(:at, :integer)
  end

  @window_seconds 31 * 24 * 60 * 60
  @told_limit 2_000

  @doc "Revocations a Group's stations are told: the last 31 days, newest bounded."
  def list(tenant_id, group_id) do
    cutoff = SystemsClock.system_time(:second) - @window_seconds

    from(r in __MODULE__,
      where: r.tenant_id == ^tenant_id and r.group_id == ^group_id and r.at >= ^cutoff,
      order_by: [desc: r.at, asc: r.kind, asc: r.subject_id],
      limit: @told_limit,
      select: %{"kind" => r.kind, "id" => r.subject_id, "at" => r.at}
    )
    |> Repo.all()
  end

  @doc """
  Revokes every credential of `kind` (`"sub"` or `"sid"`) and `id` issued
  until now in each `{tenant_id, group_id}`, and prunes rows past the window
  in those Groups. Answers `[{{tenant_id, group_id}, revocation}]`.
  """
  def revoke(repo \\ Repo, groups, kind, id)

  def revoke(_repo, [], _kind, _id), do: []

  def revoke(repo, groups, kind, id) when kind in ~w(sub sid) and is_binary(id) do
    revoke_at(repo, groups, kind, id, SystemsClock.system_time(:second))
  end

  @doc """
  Revokes every credential of `kind` (`"sub"` or `"sid"`) and `id` issued at or
  before `at` (unix seconds) in each `{tenant_id, group_id}`. Watermarks advance
  monotonically (`GREATEST(existing.at, EXCLUDED.at)`) so a delayed older event
  can never overwrite a newer revocation watermark.
  """
  def revoke_at(repo \\ Repo, groups, kind, id, at)

  def revoke_at(_repo, [], _kind, _id, _at), do: []

  def revoke_at(repo, groups, kind, id, at)
      when kind in ~w(sub sid) and is_binary(id) and is_integer(at) do
    groups = Enum.uniq(groups)

    rows =
      Enum.map(groups, fn {tenant, group} ->
        %{tenant_id: tenant, group_id: group, kind: kind, subject_id: id, at: at}
      end)

    monotonic_update =
      from(r in __MODULE__,
        update: [set: [at: fragment("GREATEST(?, EXCLUDED.at)", r.at)]]
      )

    {_count, stored} =
      repo.insert_all(__MODULE__, rows,
        on_conflict: monotonic_update,
        conflict_target: [:group_id, :kind, :subject_id],
        returning: [:tenant_id, :group_id, :kind, :subject_id, :at]
      )

    group_ids = Enum.map(groups, &elem(&1, 1))
    cutoff = SystemsClock.system_time(:second) - @window_seconds

    repo.delete_all(from(r in __MODULE__, where: r.group_id in ^group_ids and r.at < ^cutoff))

    Enum.map(stored, fn row ->
      {{row.tenant_id, row.group_id},
       %{"kind" => row.kind, "id" => row.subject_id, "at" => row.at}}
    end)
  end

  @doc """
  Acquires a per-group transaction-scoped PostgreSQL advisory lock serializing
  station credential issuance (`SalixStore.Stations.issue_credential/5`) against
  member suspension revocation writes.
  """
  def lock_group_lifecycle!(repo \\ Repo, group_id) when is_binary(group_id) do
    Ecto.Adapters.SQL.query!(
      repo,
      "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
      ["station_cred_lifecycle:" <> group_id]
    )

    :ok
  end

  @doc """
  Returns the persisted maximum revocation timestamp (unix seconds) for
  `(group_id, kind, subject_id)`, or `nil` if none exists.
  """
  def max_revoked_at(repo \\ Repo, group_id, kind, subject_id)
      when is_binary(group_id) and kind in ~w(sub sid) and is_binary(subject_id) do
    from(r in __MODULE__,
      where: r.group_id == ^group_id and r.kind == ^kind and r.subject_id == ^subject_id,
      select: r.at,
      limit: 1
    )
    |> repo.one()
  end

  @doc """
  Computes the next strictly monotonic logical revocation watermark for
  `(group_id, kind, subject_id)`: returns `now` when no prior watermark exists,
  or `max(now, existing + 1)` when a prior watermark exists so a same-second
  re-suspension always advances past any credential issued at `existing + 1`.
  """
  def next_revocation_at(
        repo \\ Repo,
        group_id,
        kind,
        subject_id,
        now \\ SystemsClock.system_time(:second)
      )
      when is_binary(group_id) and kind in ~w(sub sid) and is_binary(subject_id) and
             is_integer(now) do
    case max_revoked_at(repo, group_id, kind, subject_id) do
      existing when is_integer(existing) -> max(now, existing + 1)
      nil -> now
    end
  end

  @doc """
  Atomically locks the group credential lifecycle, computes the next monotonic
  revocation watermark (`next_revocation_at/5`), and persists the revocation row
  in `SalixStore.Repo`. Returns `{suspend_at, revocations}`.
  """
  def revoke_member_monotonic!(
        tenant_id,
        group_id,
        user_id,
        now \\ SystemsClock.system_time(:second)
      )
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(user_id) and
             is_integer(now) do
    {:ok, result} =
      Repo.transaction(fn ->
        lock_group_lifecycle!(Repo, group_id)
        suspend_at = next_revocation_at(Repo, group_id, "sub", user_id, now)
        revs = revoke_at(Repo, [{tenant_id, group_id}], "sub", user_id, suspend_at)
        {suspend_at, revs}
      end)

    result
  end

  @doc """
  The revocations of `kind` and `ids` written in the Groups at or after
  `since` (unix seconds), as `revoke/4` answers them: for a caller that tells
  stations only once its own transaction has committed.
  """
  def written_since(groups, kind, ids, since)
      when is_list(groups) and is_list(ids) and is_integer(since) do
    group_ids = groups |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    from(r in __MODULE__,
      where:
        r.group_id in ^group_ids and r.kind == ^kind and r.subject_id in ^ids and r.at >= ^since
    )
    |> Repo.all()
    |> Enum.map(
      &{{&1.tenant_id, &1.group_id}, %{"kind" => &1.kind, "id" => &1.subject_id, "at" => &1.at}}
    )
  end
end
