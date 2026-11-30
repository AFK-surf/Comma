defmodule SalixStore.MeetingGroupProjections do
  @moduledoc """
  PostgreSQL projection for bounded meeting lookup by product group.

  Meeting state remains authoritative in S3. A projection row is written
  before a new meeting state and is re-verified against that state on read;
  a later online release backfill seals `meeting_group_projection_v1` only
  after the projection-first writer has already reached every environment and
  every pre-existing state has a row.

  Modeled in `tla/salix/MeetingGroupIndex.tla`.
  """

  alias SalixStore.{Keys, Repo}

  @marker_name "meeting_group_projection_v1"
  @max_limit 50

  @spec ensure(String.t(), String.t()) ::
          :ok | {:error, :identity_conflict | :invalid | :unavailable}
  def ensure(group_id, meeting_id) when is_binary(group_id) and is_binary(meeting_id) do
    if valid_identity?(group_id) and valid_identity?(meeting_id) do
      case Repo.query(
             """
             INSERT INTO meeting_group_projections (meeting_id, group_id)
             VALUES ($1, $2)
             ON CONFLICT (meeting_id) DO UPDATE
             SET group_id = meeting_group_projections.group_id
             RETURNING group_id
             """,
             [meeting_id, group_id]
           ) do
        {:ok, %{rows: [[^group_id]]}} -> :ok
        {:ok, %{rows: [[_other_group]]}} -> {:error, :identity_conflict}
        {:error, _reason} -> {:error, :unavailable}
      end
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def ensure(_group_id, _meeting_id), do: {:error, :invalid}

  @spec list_group(String.t(), keyword()) ::
          {:ok, %{meeting_ids: [String.t()], truncated: boolean()}}
          | {:error, :invalid | :unavailable}
  def list_group(group_id, opts \\ [])

  def list_group(group_id, opts) when is_binary(group_id) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 25)

    if valid_identity?(group_id) and is_integer(limit) and limit in 1..@max_limit and
         Keyword.keys(opts) -- [:limit] == [] do
      case Repo.query(
             """
             SELECT meeting_id
             FROM meeting_group_projections
             WHERE group_id = $1
             ORDER BY meeting_id
             LIMIT $2
             """,
             [group_id, limit + 1]
           ) do
        {:ok, %{rows: rows}} ->
          ids = Enum.map(rows, &hd/1)
          {:ok, %{meeting_ids: Enum.take(ids, limit), truncated: length(ids) > limit}}

        {:error, _reason} ->
          {:error, :unavailable}
      end
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def list_group(_group_id, _opts), do: {:error, :invalid}

  @type recent_cursor :: %{inserted_at: DateTime.t(), meeting_id: String.t()}

  @doc "Read bounded recent meeting IDs for one group, newest projection first."
  @spec list_recent_group(String.t(), keyword()) ::
          {:ok,
           %{
             meeting_ids: [String.t()],
             truncated: boolean(),
             next_cursor: recent_cursor() | nil
           }}
          | {:error, :invalid | :unavailable}
  def list_recent_group(group_id, opts \\ [])

  def list_recent_group(group_id, opts) when is_binary(group_id) and is_list(opts) do
    limit = Keyword.get(opts, :limit, 25)
    cursor = Keyword.get(opts, :cursor)
    timeout = Keyword.get(opts, :timeout, 2_000)

    if valid_identity?(group_id) and is_integer(limit) and limit in 1..@max_limit and
         is_integer(timeout) and timeout in 1..2_000 and
         Keyword.keys(opts) -- [:limit, :cursor, :timeout] == [] and
         valid_recent_cursor?(cursor) do
      query_recent_group(group_id, limit, cursor, timeout)
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def list_recent_group(_group_id, _opts), do: {:error, :invalid}

  defp query_recent_group(group_id, limit, nil, timeout) do
    case Repo.query(
           """
           SELECT meeting_id, inserted_at
           FROM meeting_group_projections
           WHERE group_id = $1
           ORDER BY inserted_at DESC, meeting_id DESC
           LIMIT $2
           """,
           [group_id, limit + 1],
           timeout: timeout
         ) do
      {:ok, %{rows: rows}} -> {:ok, recent_page(rows, limit)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp query_recent_group(
         group_id,
         limit,
         %{inserted_at: inserted_at, meeting_id: meeting_id},
         timeout
       ) do
    case Repo.query(
           """
           SELECT meeting_id, inserted_at
           FROM meeting_group_projections
           WHERE group_id = $1
             AND (inserted_at, meeting_id) < ($2, $3)
           ORDER BY inserted_at DESC, meeting_id DESC
           LIMIT $4
           """,
           [group_id, inserted_at, meeting_id, limit + 1],
           timeout: timeout
         ) do
      {:ok, %{rows: rows}} -> {:ok, recent_page(rows, limit)}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp recent_page(rows, limit) do
    truncated = length(rows) > limit
    page = Enum.take(rows, limit)
    ids = Enum.map(page, &hd/1)

    next_cursor =
      case {truncated, List.last(page)} do
        {true, [meeting_id, inserted_at]} ->
          %{inserted_at: inserted_at, meeting_id: meeting_id}

        _ ->
          nil
      end

    %{meeting_ids: ids, truncated: truncated, next_cursor: next_cursor}
  end

  defp valid_recent_cursor?(nil), do: true

  defp valid_recent_cursor?(%{inserted_at: %DateTime{}, meeting_id: meeting_id})
       when is_binary(meeting_id),
       do: valid_identity?(meeting_id)

  defp valid_recent_cursor?(_cursor), do: false

  @doc "Read one bounded page in stable meeting-ID order, not chronological order."
  def list_group_page(group_id, after_id \\ nil) do
    if is_binary(group_id) and valid_identity?(group_id) and
         (is_nil(after_id) or (is_binary(after_id) and byte_size(after_id) in 1..128)) do
      case Repo.query(
             """
             SELECT meeting_id FROM meeting_group_projections
             WHERE group_id = $1 AND meeting_id > $2
             ORDER BY meeting_id LIMIT 21
             """,
             [group_id, after_id || ""],
             timeout: 2_000
           ) do
        {:ok, %{rows: rows}} ->
          ids = rows |> Enum.take(20) |> Enum.map(&hd/1)
          {:ok, %{meeting_ids: ids, next_cursor: if(length(rows) > 20, do: List.last(ids))}}

        {:error, _reason} ->
          {:error, :unavailable}
      end
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @spec fetch_group(String.t()) :: {:ok, String.t()} | {:error, :not_found | :unavailable}
  def fetch_group(meeting_id) when is_binary(meeting_id) and meeting_id != "" do
    case Repo.query(
           "SELECT group_id FROM meeting_group_projections WHERE meeting_id = $1",
           [meeting_id]
         ) do
      {:ok, %{rows: [[group_id]]}} -> {:ok, group_id}
      {:ok, %{rows: []}} -> {:error, :not_found}
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def fetch_group(_meeting_id), do: {:error, :not_found}

  @spec ready?() :: boolean()
  def ready?, do: marker_status() == :present

  @doc "Three-state release marker read; database failure is never treated as absence."
  @spec marker_status() :: :present | :absent | {:error, term()}
  def marker_status do
    case Repo.query("SELECT 1 FROM salix_cutover_markers WHERE name = $1", [@marker_name]) do
      {:ok, %{rows: [[1]]}} -> :present
      {:ok, %{rows: []}} -> :absent
      {:error, reason} -> {:error, reason}
    end
  rescue
    exception -> {:error, exception}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec mark_ready(map()) :: :ok | {:error, :unavailable}
  def mark_ready(evidence) when is_map(evidence) do
    case Repo.query(
           """
           INSERT INTO salix_cutover_markers (name, completed_at, evidence)
           VALUES ($1, now(), $2)
           ON CONFLICT (name) DO NOTHING
           """,
           [@marker_name, evidence]
         ) do
      {:ok, _result} -> :ok
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @spec count() :: {:ok, non_neg_integer()} | {:error, :unavailable}
  def count do
    case Repo.query("SELECT count(*) FROM meeting_group_projections") do
      {:ok, %{rows: [[count]]}} -> {:ok, count}
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc """
  Count rows whose meeting state key (`SalixStore.Keys.meet_state/1`) lies
  after the key of `after_id` and up to the key of `through_id`. `nil` leaves
  that side open. The range follows S3 LIST key order, which differs from
  meeting id order when one id is a prefix of another.
  """
  @spec count_state_key_range(String.t() | nil, String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, :invalid | :unavailable}
  def count_state_key_range(after_id, through_id) do
    if valid_range_bound?(after_id) and valid_range_bound?(through_id) do
      case Repo.query(
             """
             SELECT count(*) FROM meeting_group_projections
             WHERE ($1::text IS NULL OR ($3 || meeting_id || $4) COLLATE "C" > $1::text COLLATE "C")
               AND ($2::text IS NULL OR ($3 || meeting_id || $4) COLLATE "C" <= $2::text COLLATE "C")
             """,
             [state_key(after_id), state_key(through_id) | state_key_affixes()]
           ) do
        {:ok, %{rows: [[count]]}} -> {:ok, count}
        {:error, _reason} -> {:error, :unavailable}
      end
    else
      {:error, :invalid}
    end
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp valid_range_bound?(nil), do: true
  defp valid_range_bound?(id) when is_binary(id), do: valid_identity?(id)
  defp valid_range_bound?(_id), do: false

  defp state_key_affixes, do: String.split(Keys.meet_state("\0"), "\0")

  defp state_key(nil), do: nil
  defp state_key(id), do: Keys.meet_state(id)

  defp valid_identity?(value),
    do: value != "" and String.valid?(value) and String.trim(value) != ""
end
