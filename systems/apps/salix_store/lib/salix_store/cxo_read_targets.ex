defmodule SalixStore.CxoReadTargets do
  @moduledoc """
  PostgreSQL storage of the CXO global read target projection
  (`cxo_read_targets`): per tenant, the Groups that the tenant's `"cxo"` Group
  may read while the Organization's CXO global read is on, and for each the
  time from which its content is visible (`visible_from`, never earlier than
  the time the Organization turned the switch on).

  BridgeForTeams is the authority (`BridgeForTeams.CxoGlobalRead`). The rows
  are a disposable projection: `Salix.Control.CxoGlobalRead` replaces a
  tenant's whole set in one transaction on every sync, and clears it when the
  switch is off. A reader that finds no row for a Group may read nothing of it.
  """

  alias SalixStore.Repo

  @kinds ~w(standard_swarm team_workspace)

  @type target :: %{
          group_id: String.t(),
          target_kind: String.t(),
          visible_from: DateTime.t()
        }

  @doc "The kinds a target may have: `\"standard_swarm\"` and `\"team_workspace\"`."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  Replaces the tenant's targets with `targets` in one transaction: rows not in
  `targets` are deleted, the others are inserted or updated. Concurrent
  replaces of one tenant run one after the other.
  """
  @spec replace(String.t(), [target()]) :: :ok | {:error, term()}
  def replace(tenant_id, targets) when is_binary(tenant_id) and is_list(targets) do
    now = SystemsClock.utc_now() |> DateTime.to_naive()
    group_ids = Enum.map(targets, & &1.group_id)

    Repo.transaction(fn ->
      lock!(tenant_id)

      with {:ok, _} <-
             Repo.query(
               "DELETE FROM cxo_read_targets WHERE tenant_id = $1 AND NOT (group_id = ANY($2::text[]))",
               [tenant_id, group_ids]
             ),
           {:ok, _} <- upsert(tenant_id, targets, now) do
        :ok
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "Deletes every target of the tenant."
  @spec clear(String.t()) :: :ok | {:error, term()}
  def clear(tenant_id) when is_binary(tenant_id) do
    Repo.transaction(fn ->
      lock!(tenant_id)

      case Repo.query("DELETE FROM cxo_read_targets WHERE tenant_id = $1", [tenant_id]) do
        {:ok, _} -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "The tenant's targets, by `group_id`."
  @spec list(String.t()) :: {:ok, [target()]} | {:error, term()}
  def list(tenant_id) when is_binary(tenant_id) do
    case Repo.query(
           """
           SELECT group_id, target_kind, visible_from
           FROM cxo_read_targets
           WHERE tenant_id = $1
           ORDER BY group_id
           """,
           [tenant_id]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [group_id, kind, visible_from] ->
           %{group_id: group_id, target_kind: kind, visible_from: utc(visible_from)}
         end)}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "The `group_id`s the tenant has targets for."
  @spec group_ids(String.t()) :: {:ok, MapSet.t(String.t())} | {:error, term()}
  def group_ids(tenant_id) when is_binary(tenant_id) do
    case Repo.query("SELECT group_id FROM cxo_read_targets WHERE tenant_id = $1", [tenant_id]) do
      {:ok, %{rows: rows}} -> {:ok, MapSet.new(rows, fn [group_id] -> group_id end)}
      {:error, _reason} = error -> error
    end
  end

  @doc "The targets of the tenant among `group_ids`, keyed by `group_id`."
  @spec get_many(String.t(), [String.t()]) :: {:ok, %{String.t() => target()}} | {:error, term()}
  def get_many(_tenant_id, []), do: {:ok, %{}}

  def get_many(tenant_id, group_ids) when is_binary(tenant_id) and is_list(group_ids) do
    case Repo.query(
           """
           SELECT group_id, target_kind, visible_from
           FROM cxo_read_targets
           WHERE tenant_id = $1 AND group_id = ANY($2::text[])
           """,
           [tenant_id, group_ids]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Map.new(rows, fn [group_id, kind, visible_from] ->
           {group_id, %{group_id: group_id, target_kind: kind, visible_from: utc(visible_from)}}
         end)}

      {:error, _reason} = error ->
        error
    end
  end

  defp upsert(_tenant_id, [], _now), do: {:ok, :none}

  defp upsert(tenant_id, targets, now) do
    Repo.query(
      """
      INSERT INTO cxo_read_targets AS t (tenant_id, group_id, target_kind, visible_from, updated_at)
      SELECT $1, g, k, v, $5
      FROM unnest($2::text[], $3::text[], $4::timestamp[]) AS u(g, k, v)
      ON CONFLICT (tenant_id, group_id) DO UPDATE
      SET target_kind = EXCLUDED.target_kind, visible_from = EXCLUDED.visible_from,
          updated_at = EXCLUDED.updated_at
      WHERE t.target_kind <> EXCLUDED.target_kind OR t.visible_from <> EXCLUDED.visible_from
      """,
      [
        tenant_id,
        Enum.map(targets, & &1.group_id),
        Enum.map(targets, & &1.target_kind),
        Enum.map(targets, &DateTime.to_naive(&1.visible_from)),
        now
      ]
    )
  end

  defp lock!(tenant_id) do
    {:ok, _} =
      Repo.query("SELECT pg_advisory_xact_lock(hashtext($1))", ["cxo_read_targets:" <> tenant_id])
  end

  defp utc(%NaiveDateTime{} = value), do: DateTime.from_naive!(value, "Etc/UTC")
  defp utc(%DateTime{} = value), do: value
end
