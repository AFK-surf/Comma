defmodule SalixStore.DriveBindings do
  @moduledoc """
  Postgres data access for Drive bindings: one row per agent group naming
  the Synchronicity org, network and space its agents reach as `/drive`, and
  the org API key they reach it with.

  `source` says who wrote the row: `"comma"` for a binding Comma's Workspace
  convergence minted, `"manual"` for one an operator entered in the Salix
  dashboard. `base_url` is optional: a blank one means the deployment's
  Drive setting (`SalixStore.DriveSettings`) applies. `retired_key_ids` are
  earlier Comma-minted keys whose revocation is not confirmed yet.

  The api_key is stored as the other provider credentials in this store are
  (`SalixStore.ComposioSettings`, `SalixStore.OAuthProviderApps`): in the
  row, never logged (`log: false`), never returned by a redacted view.
  """

  import Ecto.Query

  alias SalixStore.Repo

  @sources ~w(comma manual)

  @doc "The values `source` may take."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  defmodule Row do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:group_id, :string, autogenerate: false}
    schema "drive_bindings" do
      field(:base_url, :string)
      field(:org_slug, :string)
      field(:sync_org_id, :string)
      field(:network, :string)
      field(:space, :string)
      field(:api_key, :string, redact: true)
      field(:api_key_id, :string)
      field(:retired_key_ids, {:array, :string})
      field(:source, :string)
      field(:enabled, :boolean)
      field(:updated_at, :utc_datetime_usec)
    end
  end

  @spec get(String.t()) :: {:ok, map()} | {:error, :not_found}
  def get(group_id) when is_binary(group_id) do
    case Repo.get(Row, group_id) do
      nil -> {:error, :not_found}
      %Row{} = row -> {:ok, to_record(row)}
    end
  end

  @doc "Create or replace the binding of `group_id`."
  @spec put(String.t(), map()) :: {:ok, map()}
  def put(group_id, %{} = record) when is_binary(group_id) do
    row = from_record(group_id, record)

    {:ok, _} =
      Repo.insert(row,
        on_conflict:
          {:replace,
           [
             :base_url,
             :org_slug,
             :sync_org_id,
             :network,
             :space,
             :api_key,
             :api_key_id,
             :retired_key_ids,
             :source,
             :enabled,
             :updated_at
           ]},
        conflict_target: :group_id,
        # The row carries the org API key; keep it out of the Ecto query log
        # (which prints bind parameters at debug level).
        log: false
      )

    {:ok, to_record(row)}
  end

  @doc """
  Atomically creates or updates the binding of `group_id` under a row lock
  without overwriting operator-owned or disabled rows.

    * `:comma_enabled` requires any existing row to have `source == "comma"`
      and `enabled != false`.
    * `:comma_source` requires any existing row to have `source == "comma"`
      (preserving `enabled` as stored).

  When no row exists yet, inserts with `on_conflict: :nothing` and re-checks
  under `FOR UPDATE` if a concurrent writer inserted first.
  """
  @spec transact_comma_put(
          String.t(),
          :comma_enabled | :comma_source,
          (map() -> {:ok, map()} | {:error, term()})
        ) :: {:ok, map()} | {:error, :operator_owned | :unavailable | {:validation, term()}}
  def transact_comma_put(group_id, mode, build_fn)
      when is_binary(group_id) and mode in [:comma_enabled, :comma_source] and
             is_function(build_fn, 1) do
    Repo.transaction(fn ->
      case Repo.one(from(r in Row, where: r.group_id == ^group_id, lock: "FOR UPDATE")) do
        %Row{} = current_row ->
          update_existing_comma_row(group_id, current_row, mode, build_fn)

        nil ->
          insert_new_comma_row(group_id, mode, build_fn, 0)
      end
    end)
  end

  defp allowed_comma_row?(%Row{source: "comma", enabled: enabled}, :comma_enabled),
    do: enabled != false

  defp allowed_comma_row?(%Row{source: "comma"}, :comma_source), do: true
  defp allowed_comma_row?(_row, _mode), do: false

  defp update_existing_comma_row(group_id, current_row, mode, build_fn) do
    unless allowed_comma_row?(current_row, mode) do
      Repo.rollback(:operator_owned)
    end

    case build_fn.(to_record(current_row)) do
      {:ok, rec} ->
        row = from_record(group_id, rec)

        {1, _} =
          Repo.update_all(
            from(r in Row, where: r.group_id == ^group_id),
            [
              set: [
                base_url: row.base_url,
                org_slug: row.org_slug,
                sync_org_id: row.sync_org_id,
                network: row.network,
                space: row.space,
                api_key: row.api_key,
                api_key_id: row.api_key_id,
                retired_key_ids: row.retired_key_ids,
                source: row.source,
                enabled: row.enabled,
                updated_at: row.updated_at
              ]
            ],
            log: false
          )

        to_record(row)

      {:error, :unavailable} ->
        Repo.rollback(:unavailable)

      {:error, err} ->
        Repo.rollback({:validation, err})
    end
  end

  defp insert_new_comma_row(group_id, mode, build_fn, attempt) when attempt < 2 do
    case build_fn.(%{}) do
      {:ok, rec} ->
        row = from_record(group_id, rec)

        entry = %{
          group_id: row.group_id,
          base_url: row.base_url,
          org_slug: row.org_slug,
          sync_org_id: row.sync_org_id,
          network: row.network,
          space: row.space,
          api_key: row.api_key,
          api_key_id: row.api_key_id,
          retired_key_ids: row.retired_key_ids,
          source: row.source,
          enabled: row.enabled,
          updated_at: row.updated_at
        }

        case Repo.insert_all(Row, [entry],
               on_conflict: :nothing,
               conflict_target: [:group_id],
               log: false
             ) do
          {1, _} ->
            to_record(row)

          {0, _} ->
            case Repo.one(from(r in Row, where: r.group_id == ^group_id, lock: "FOR UPDATE")) do
              %Row{} = winner ->
                update_existing_comma_row(group_id, winner, mode, build_fn)

              nil ->
                insert_new_comma_row(group_id, mode, build_fn, attempt + 1)
            end
        end

      {:error, :unavailable} ->
        Repo.rollback(:unavailable)

      {:error, err} ->
        Repo.rollback({:validation, err})
    end
  end

  defp insert_new_comma_row(_group_id, _mode, _build_fn, _attempt),
    do: Repo.rollback(:operator_owned)

  @spec delete(String.t()) :: :ok
  def delete(group_id) when is_binary(group_id) do
    Row |> where([r], r.group_id == ^group_id) |> Repo.delete_all()
    :ok
  end

  @doc false
  def to_record(%Row{} = row) do
    %{
      "group_id" => row.group_id,
      "base_url" => row.base_url || "",
      "org_slug" => row.org_slug,
      "sync_org_id" => row.sync_org_id || "",
      "network" => row.network,
      "space" => row.space,
      "api_key" => row.api_key,
      "api_key_id" => row.api_key_id || "",
      "retired_key_ids" => row.retired_key_ids || [],
      "source" => row.source,
      "enabled" => row.enabled,
      "updated_at" => DateTime.to_unix(row.updated_at, :second)
    }
  end

  @doc false
  def from_record(group_id, record) do
    %Row{
      group_id: group_id,
      base_url: record["base_url"] || "",
      org_slug: record["org_slug"],
      sync_org_id: record["sync_org_id"] || "",
      network: record["network"],
      space: record["space"],
      api_key: record["api_key"],
      api_key_id: record["api_key_id"] || "",
      retired_key_ids: record["retired_key_ids"] || [],
      source: record["source"],
      enabled: record["enabled"] != false,
      updated_at: DateTime.from_unix!((record["updated_at"] || 0) * 1_000_000, :microsecond)
    }
  end
end
