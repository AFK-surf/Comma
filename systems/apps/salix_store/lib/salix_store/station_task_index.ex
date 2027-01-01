defmodule SalixStore.StationTaskIndex do
  @moduledoc """
  The Task index a station sends over its Connector run
  (docs/architecture/DOMAIN_CONCEPTS.md, "Station Task index"): one row per
  station-hosted Task, a station's own page chat, keyed by
  `(station_id, thread)`. A row holds the Task's title, status, creator,
  times, runtime and model, never message text. The station owns these
  facts; Salix only keeps the latest copy so members and the Router can list
  Tasks of stations that are offline.

  The station numbers every row change with a revision (`rev`) that grows
  within one index generation (`epoch`). Salix keeps, on the station's
  `salix_stations` row, the epoch it holds (`index_epoch`) and the highest
  revision it holds of it (`index_through`). A page that starts after what
  Salix holds, or is of another epoch, is not applied: Salix answers what it
  holds and the station sends again from there, or all of it with `reset`.

  A still.fail station connected through its Comma connect sends its
  workspace's chats the same way; what Salix holds of them is on its
  `SalixStore.StillfailStations` record. Its rows also say what a chat asks
  of whom (`attention`, `waits_for`, `note`, `url`; `apply_page/3`) and
  whether Comma's Router wrote in the chat (`router`). Personal Comma member
  lists exclude `still.fail` stations (`list_for_members/1`), while CFT and
  Router backend tools read them through `list_group/2` and `page_group/2`.

  A single Comma station holds at most 10,000 rows here; a still.fail
  workspace station (`SalixStore.StillfailStations.Station`) holds at most
  50,000 rows. When a page would exceed that cap, Salix evicts the oldest
  terminal rows (`archived`, then `cancelled`, then `done`, ordered by
  `last_activity_at`, `rev`, `thread`) so active Tasks stay indexed and
  `index_through` keeps advancing. If non-terminal rows alone still exceed
  the cap, Salix rolls the page back with `:too_many_tasks`. Removing a
  station, or moving it to another Group, deletes its rows
  (`delete_station/1`, called inside the roster's own transaction by
  `SalixStore.Stations`).
  """

  import Ecto.Query

  alias SalixStore.Repo
  alias SalixStore.Stations.Station
  alias SalixStore.StillfailStations

  @max_rows 10_000
  @max_stillfail_rows 50_000
  @evict_status_order ~w(archived cancelled done)
  @max_page_rows 200
  @max_page_bytes 64 * 1024
  @max_title 120
  @max_text 200
  @max_labels 20
  @attentions ~w(need done failed)
  @max_waits_for 8
  @max_participants 32
  @max_email 200
  @max_note 300
  @max_url 500
  @statuses ~w(in_progress needs_review done cancelled archived)

  defmodule Row do
    @moduledoc "One station-hosted Task as its station last sent it."
    use Ecto.Schema

    @primary_key false
    @timestamps_opts [
      type: :utc_datetime_usec,
      autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
    ]

    schema "salix_station_task_index" do
      field(:station_id, :string, primary_key: true)
      field(:thread, :string, primary_key: true)
      field(:tenant_id, :string)
      field(:group_id, :string)
      field(:device_id, :string)
      field(:task, :string)
      field(:title, :string)
      field(:status, :string)
      field(:created_by, :string)
      field(:created_at, :integer)
      field(:last_activity_at, :integer)
      field(:runtime, :string)
      field(:model, :string)
      field(:labels, {:array, :string})
      field(:attention, :string)
      field(:waits_for, {:array, :string}, default: [])
      field(:participants, {:array, :string}, default: [])
      field(:note, :string)
      field(:url, :string)
      field(:router, :boolean, default: false)
      field(:rev, :integer)

      timestamps()
    end
  end

  @doc "How many rows one station holds at most."
  def max_rows, do: @max_rows

  @doc "How many rows one still.fail workspace station holds at most."
  def max_stillfail_rows, do: @max_stillfail_rows

  @doc "How many rows one page carries at most."
  def max_page_rows, do: @max_page_rows

  @doc "The statuses a row may have."
  def statuses, do: @statuses

  @doc """
  What Salix holds of a station's index: `%{"epoch" => epoch | nil,
  "through" => rev}`. The station compares it with its own to choose what to
  send.
  """
  def held(%{index_epoch: _, index_through: _} = station),
    do: %{"epoch" => station.index_epoch, "through" => station.index_through || 0}

  @max_list 500
  @list_fields ~w(station_id device_id thread task title status created_by created_at
                  last_activity_at runtime model labels attention waits_for participants note url router rev)a

  @doc """
  The Group's station-hosted Tasks as their stations last sent them, the
  latest activity first: at most `limit` (at most #{@max_list}) rows of
  active stations, each a map of the row's fields. Passing the caller's
  `owned_device_ids` also includes Tasks hosted on their own unenrolled
  personal desktop computers.
  """
  def list_group(group_id, limit \\ @max_list, owned_device_ids \\ [])
      when is_binary(group_id) and is_integer(limit) and is_list(owned_device_ids) do
    group_id
    |> group_rows(limit, owned_device_ids)
    |> select([r], map(r, ^@list_fields))
    |> Repo.all()
  end

  @doc """
  The Group's station-hosted Tasks its members' clients list, as
  `list_group/2` (at most #{@max_list}): every row of a Comma station
  (`url: nil`). Rows of a `still.fail` station (`SalixStore.StillfailStations`)
  are intentionally excluded from personal Comma client lists — Comma → Monoid
  is one-way for Task launches, while CFT and Router backend tools continue to
  read `still.fail` rows through `list_group/2` and `page_group/2`.
  """
  def list_for_members(group_id, owned_device_ids \\ [])
      when is_binary(group_id) and is_list(owned_device_ids) do
    owned =
      owned_device_ids
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()

    query =
      if owned == [] do
        group_id
        |> group_rows(@max_list)
        |> where([r, s, f], not is_nil(s.id) and is_nil(f.id))
      else
        from(r in Row,
          left_join: s in Station,
          on: s.id == r.station_id,
          left_join: f in StillfailStations.Station,
          on: f.id == r.station_id,
          where:
            r.group_id == ^group_id and is_nil(f.id) and
              ((not is_nil(s.id) and is_nil(s.removed_at)) or
                 (is_nil(s.id) and r.device_id in ^owned)),
          order_by: [desc: r.last_activity_at, asc: r.station_id, asc: r.thread],
          limit: @max_list
        )
      end

    query
    |> select([r], map(r, ^@list_fields))
    |> Repo.all()
    |> Enum.map(&%{&1 | url: nil})
  end

  @doc "Recent tasks the viewer created, joined or is asked to respond to."
  def list_for_owner(group_id, email, limit \\ 50, aliases \\ %{}, opts \\ [])

  def list_for_owner(group_id, email, limit, aliases, opts)
      when is_binary(group_id) and is_binary(email) and is_map(aliases) and is_integer(limit) and
             limit > 0 do
    owner = email |> String.trim() |> String.downcase()

    if owner == "" do
      []
    else
      # A shared station points to the source group's rows. Its device owner
      # is not an alias for the borrower.
      linked =
        from(f in StillfailStations.Station,
          where: f.group_id == ^group_id,
          select: %{
            id: fragment("'stillfail-' || ?", f.device_id),
            tenant: f.tenant_id,
            group: coalesce(f.source_group_id, f.group_id),
            shared: not is_nil(f.source_group_id)
          }
        )

      stations =
        from(s in Station,
          where: s.group_id == ^group_id and is_nil(s.removed_at),
          select: %{id: s.id, tenant: s.tenant_id, group: s.group_id, shared: fragment("FALSE")},
          union: ^linked
        )

      viewer = build_viewer_cond(owner, aliases)
      direct = build_viewer_cond(owner, %{})
      visible = dynamic([r, s], ^direct or (not s.shared and ^viewer))
      waits = build_wait_cond(owner, aliases)

      waiting =
        dynamic([r, s], coalesce(^owner in r.waits_for or (not s.shared and ^waits), false))

      since =
        case opts[:since] do
          %DateTime{} = date -> DateTime.to_unix(date, :millisecond)
          value -> value
        end

      from(r in Row,
        join: s in subquery(stations),
        on: r.station_id == s.id and r.group_id == s.group and r.tenant_id == s.tenant,
        where: r.status not in ["archived", "cancelled"],
        where: ^visible,
        order_by: ^[desc: waiting],
        order_by: [
          desc: r.status in ["needs_review", "in_progress"],
          desc: r.last_activity_at,
          asc: r.station_id,
          asc: r.thread
        ],
        limit: ^min(limit, @max_list),
        select: map(r, ^@list_fields)
      )
      |> page_filter(since: since)
      |> Repo.all()
    end
  end

  def list_for_owner(_, _, _, _, _), do: []

  @doc """
  Lists up to `limit` non-archived/non-cancelled `still.fail` session rows in
  `group_id` scoped strictly to `viewer_email` (created by, participating in,
  or waiting on `viewer_email`, or matching a bound `%{device_id => owner_email}`
  alias on that exact `device_id`). Ordered by actionability (`attention ==
  "need"` waiting on the viewer -> `status == "in_progress"` -> other recent)
  then `last_activity_at` descending. Fails closed (`[]`) when `viewer_email`
  is missing or blank.
  """
  @spec list_stillfail_for_viewer(String.t(), String.t() | nil, map(), pos_integer()) :: [map()]
  def list_stillfail_for_viewer(group_id, viewer_email, device_owner_emails \\ %{}, limit \\ 24) do
    summary_and_recent_stillfail_for_viewer(group_id, viewer_email, device_owner_emails, limit).items
  end

  @stillfail_card_fields ~w(station_id device_id thread title status attention waits_for note url last_activity_at)a

  @doc """
  Returns full viewer-scoped aggregate counts (`needs_you`, `failed`, `running`,
  `total`) and the top `limit` (default 8) recent `still.fail` rows for the
  preset Monoid Home widget.

  - Counts run over the entire viewer-visible non-archived/non-cancelled set
    (never truncated by `limit`).
  - `needs_you` and top-priority ordering require `COALESCE(r.attention = 'need'
    AND <waits_for_match>, false)` so `NULL` attention never sorts ahead of
    true matches and rows waiting on teammates are never miscounted.
  - Ordering prioritizes waiting-on-viewer (0), then `in_progress` (1), then
    all other recent rows (2) by `last_activity_at DESC`, so old failed rows
    cannot drown out active running sessions.
  - Fails closed with zero counts and `items: []` when `viewer_email` is blank.
  """
  @spec summary_and_recent_stillfail_for_viewer(
          String.t(),
          String.t() | nil,
          map(),
          pos_integer()
        ) :: %{
          needs_you: non_neg_integer(),
          failed: non_neg_integer(),
          running: non_neg_integer(),
          total: non_neg_integer(),
          items: [map()]
        }
  def summary_and_recent_stillfail_for_viewer(
        group_id,
        viewer_email,
        device_owner_emails \\ %{},
        limit \\ 8
      )

  def summary_and_recent_stillfail_for_viewer(group_id, viewer_email, device_owner_emails, limit)
      when is_binary(group_id) and group_id != "" and is_binary(viewer_email) and
             is_map(device_owner_emails) and is_integer(limit) and limit > 0 do
    norm_viewer = viewer_email |> String.trim() |> String.downcase()

    if norm_viewer == "" do
      %{needs_you: 0, failed: 0, running: 0, total: 0, items: []}
    else
      viewer_cond = build_viewer_cond(norm_viewer, device_owner_emails)
      wait_match = build_wait_cond(norm_viewer, device_owner_emails)
      is_waiting_expr = dynamic([r], coalesce(r.attention == "need" and ^wait_match, false))
      capped = min(max(limit, 1), @max_list)

      base_query =
        from(r in Row,
          join: f in StillfailStations.Station,
          on:
            r.station_id == fragment("'stillfail-' || ?", f.device_id) and
              r.group_id == coalesce(f.source_group_id, f.group_id) and
              r.tenant_id == f.tenant_id,
          where: f.group_id == ^group_id,
          where: r.status not in ["archived", "cancelled"],
          where: ^viewer_cond,
          select: map(r, ^@stillfail_card_fields),
          select_merge: ^%{is_waiting: is_waiting_expr}
        )

      rows =
        from(s in subquery(base_query),
          order_by: [
            desc: s.is_waiting,
            asc:
              fragment(
                "CASE WHEN ? = 'in_progress' THEN 0 WHEN ? = 'failed' THEN 1 ELSE 2 END",
                s.status,
                s.attention
              ),
            desc: s.last_activity_at,
            asc: s.station_id,
            asc: s.thread
          ],
          limit: ^capped,
          select: %{
            station_id: s.station_id,
            device_id: s.device_id,
            thread: s.thread,
            title: s.title,
            status: s.status,
            attention: s.attention,
            waits_for: s.waits_for,
            note: s.note,
            url: s.url,
            last_activity_at: s.last_activity_at,
            total_count: fragment("COUNT(*) OVER ()"),
            needs_you_count: fragment("COUNT(*) FILTER (WHERE ?) OVER ()", s.is_waiting),
            failed_count: fragment("COUNT(*) FILTER (WHERE ? = 'failed') OVER ()", s.attention),
            running_count: fragment("COUNT(*) FILTER (WHERE ? = 'in_progress') OVER ()", s.status)
          }
        )
        |> Repo.all()

      case rows do
        [] ->
          %{needs_you: 0, failed: 0, running: 0, total: 0, items: []}

        [first | _] ->
          %{
            needs_you: first.needs_you_count || 0,
            failed: first.failed_count || 0,
            running: first.running_count || 0,
            total: first.total_count || 0,
            items: Enum.map(rows, &Map.take(&1, @stillfail_card_fields))
          }
      end
    end
  end

  def summary_and_recent_stillfail_for_viewer(
        _group_id,
        _viewer_email,
        _device_owner_emails,
        _limit
      ),
      do: %{needs_you: 0, failed: 0, running: 0, total: 0, items: []}

  defp build_viewer_cond(norm_viewer, device_owner_emails) do
    Enum.reduce(device_owner_emails, participant_match_dynamic(norm_viewer), fn
      {dev_id, dev_email}, acc
      when is_binary(dev_id) and dev_id != "" and is_binary(dev_email) ->
        norm_dev = dev_email |> String.trim() |> String.downcase()

        if norm_dev == "" do
          acc
        else
          dev_match = participant_match_dynamic(norm_dev)
          dynamic([r], ^acc or (r.device_id == ^dev_id and ^dev_match))
        end

      _other, acc ->
        acc
    end)
  end

  defp build_wait_cond(norm_viewer, device_owner_emails) do
    Enum.reduce(device_owner_emails, dynamic([r], ^norm_viewer in r.waits_for), fn
      {dev_id, dev_email}, acc
      when is_binary(dev_id) and dev_id != "" and is_binary(dev_email) ->
        norm_dev = dev_email |> String.trim() |> String.downcase()

        if norm_dev == "" do
          acc
        else
          dynamic([r], ^acc or (r.device_id == ^dev_id and ^norm_dev in r.waits_for))
        end

      _other, acc ->
        acc
    end)
  end

  defp participant_match_dynamic(norm_email)
       when is_binary(norm_email) and norm_email != "" do
    dynamic(
      [r],
      fragment("lower(btrim(?))", r.created_by) == ^norm_email or
        ^norm_email in r.participants or
        ^norm_email in r.waits_for
    )
  end

  @doc """
  Returns `{:ok, %{device_id => unix_ms | nil}}` of the last task-index sync
  (`index_synced_at`) for each `still.fail` station registered in `group_id`
  (bounded single indexed query), or `{:error, reason}` if the lookup fails.
  Stations that have never synced a task index page map to `nil`.
  """
  @spec stillfail_sync_times(String.t()) ::
          {:ok, %{String.t() => integer() | nil}} | {:error, term()}
  def stillfail_sync_times(group_id) when is_binary(group_id) and group_id != "" do
    rows =
      from(f in StillfailStations.Station,
        left_join: owner in StillfailStations.Station,
        on:
          owner.id == fragment("'stillfail-' || ?", f.device_id) and
            owner.tenant_id == f.tenant_id,
        where: f.group_id == ^group_id,
        select: {f.device_id, coalesce(owner.index_synced_at, f.index_synced_at)}
      )
      |> Repo.all()

    map =
      Enum.reduce(rows, %{}, fn
        {device_id, %DateTime{} = synced_at}, acc when is_binary(device_id) ->
          Map.put(acc, device_id, DateTime.to_unix(synced_at, :millisecond))

        {device_id, nil}, acc when is_binary(device_id) ->
          Map.put(acc, device_id, nil)

        _, acc ->
          acc
      end)

    {:ok, map}
  rescue
    e -> {:error, e.__struct__}
  catch
    :exit, reason -> {:error, reason}
  end

  def stillfail_sync_times(_group_id), do: {:ok, %{}}

  @doc """
  Whether the Group currently holds any Task index rows from unenrolled
  personal desktop computers (not present in `salix_stations` or
  `salix_stillfail_stations`). Lets callers skip Registry scans when a Group
  has only enrolled-station Tasks.
  """
  def has_unenrolled_device_rows?(group_id) when is_binary(group_id) do
    Repo.exists?(
      from(r in Row,
        left_join: s in Station,
        on: s.id == r.station_id,
        left_join: f in StillfailStations.Station,
        on: f.id == r.station_id,
        where: r.group_id == ^group_id and is_nil(s.id) and is_nil(f.id)
      )
    )
  end

  @doc """
  The distinct device ids of the Group's Task index rows from unenrolled
  personal desktop computers (as `has_unenrolled_device_rows?/1` counts them),
  for a caller to check each against its owner instead of scanning every
  device of the Group.
  """
  def unenrolled_device_ids(group_id) when is_binary(group_id) do
    from(r in Row,
      left_join: s in Station,
      on: s.id == r.station_id,
      left_join: f in StillfailStations.Station,
      on: f.id == r.station_id,
      where:
        r.group_id == ^group_id and is_nil(s.id) and is_nil(f.id) and not is_nil(r.device_id) and
          r.device_id != "",
      distinct: true,
      select: r.device_id
    )
    |> Repo.all()
  end

  @doc """
  The device id of the unenrolled personal desktop computer whose Task index
  row is `thread` on `station_id` in `group_id`, else nil: lets a caller check
  that one device against its owner instead of every device of the Group.
  """
  def unenrolled_device_id(group_id, station_id, thread)
      when is_binary(group_id) and is_binary(station_id) and is_binary(thread) do
    Repo.one(
      from(r in Row,
        left_join: s in Station,
        on: s.id == r.station_id,
        left_join: f in StillfailStations.Station,
        on: f.id == r.station_id,
        where:
          r.group_id == ^group_id and r.station_id == ^station_id and r.thread == ^thread and
            is_nil(s.id) and is_nil(f.id) and not is_nil(r.device_id) and r.device_id != "",
        select: r.device_id
      )
    )
  end

  defp group_rows(group_id, limit, owned_device_ids \\ []) do
    from([r, s, f] in active(owned_device_ids),
      where: r.group_id == ^group_id,
      order_by: [desc: r.last_activity_at, asc: r.station_id, asc: r.thread],
      limit: ^min(max(limit, 1), @max_list)
    )
  end

  @doc """
  A page of the Group's station-hosted Tasks, the latest activity first, of
  still.fail stations only when `opts[:source]` is `"stillfail"`: those active
  since `opts[:since]` (unix ms), created by `opts[:created_by]`, with status
  `opts[:status]`, with attention `opts[:attention]`, waiting for the email
  `opts[:waits_for]` (any case), of the Device `opts[:device_id]` (one still.fail
  workspace), whose title, note, or chat link holds `opts[:query]` (any case;
  Monoid/still.fail chat URLs also match across app origins by path), at most
  `opts[:limit]` (at most #{@max_list}), after
  `opts[:after]`, the `{last_activity_at, station_id, thread}` of the previous
  page's last row. Passing `opts[:owned_device_ids]` also includes Tasks hosted
  on the caller's own unenrolled personal desktop computers. `{rows, more?}`.
  """
  def page_group(group_id, opts) when is_binary(group_id) and is_list(opts) do
    limit = min(max(Keyword.get(opts, :limit, 100), 1), @max_list)
    owned = normalize_owned_device_ids(Keyword.get(opts, :owned_device_ids, []))

    base_query =
      if Keyword.get(opts, :source) == "stillfail" do
        from(r in Row,
          join: f in StillfailStations.Station,
          on:
            r.station_id == fragment("'stillfail-' || ?", f.device_id) and
              r.group_id == coalesce(f.source_group_id, f.group_id) and
              r.tenant_id == f.tenant_id,
          where: f.group_id == ^group_id,
          order_by: [desc: r.last_activity_at, asc: r.station_id, asc: r.thread],
          limit: ^(limit + 1),
          select:
            map(r, [
              :station_id,
              :device_id,
              :thread,
              :title,
              :status,
              :created_by,
              :created_at,
              :last_activity_at,
              :runtime,
              :model,
              :labels,
              :attention,
              :waits_for,
              :participants,
              :note,
              :url,
              :router
            ])
        )
        |> page_filter(Keyword.delete(opts, :source))
      else
        from([r, s, f] in active(owned),
          where: r.group_id == ^group_id,
          order_by: [desc: r.last_activity_at, asc: r.station_id, asc: r.thread],
          limit: ^(limit + 1),
          select:
            map(r, [
              :station_id,
              :device_id,
              :thread,
              :title,
              :status,
              :created_by,
              :created_at,
              :last_activity_at,
              :runtime,
              :model,
              :labels,
              :attention,
              :waits_for,
              :participants,
              :note,
              :url,
              :router
            ])
        )
        |> page_filter(opts)
      end

    rows = Repo.all(base_query)

    {Enum.take(rows, limit), length(rows) > limit}
  end

  @doc """
  The still.fail rows of Group `group_id` still on Slack thread `root` of
  `channel_id` (`in_progress` or `needs_review`), newest first, at most
  `limit` (50). A still.fail chat names the thread `SLACK/<channel>/<root>`
  or `<channel>/<root>`, after a prefix or not, with `@<station>` when it
  runs on another station. Reads the Group's status index, not the whole
  Group.
  """
  @spec list_group_slack_thread(String.t(), String.t(), String.t(), pos_integer()) :: [map()]
  def list_group_slack_thread(group_id, channel_id, root, limit \\ 50)
      when is_binary(group_id) and is_binary(channel_id) and is_binary(root) do
    key = like_escape(channel_id <> "/" <> root)

    from([r, s, f] in active([]),
      where:
        r.group_id == ^group_id and not is_nil(f.id) and
          r.status in ["in_progress", "needs_review"] and
          (like(r.thread, ^key) or like(r.thread, ^("%/" <> key)) or
             like(r.thread, ^(key <> "@%")) or like(r.thread, ^("%/" <> key <> "@%"))),
      order_by: [desc: r.last_activity_at],
      limit: ^min(max(limit, 1), 50),
      select: map(r, [:thread, :status, :attention, :labels])
    )
    |> Repo.all()
  end

  defp page_filter(query, opts) do
    Enum.reduce(opts, query, fn
      {:source, "stillfail"}, q ->
        where(q, [r, s, f], not is_nil(f.id))

      {:since, since}, q when is_integer(since) ->
        where(q, [r], r.last_activity_at >= ^since)

      {:created_by, who}, q when is_binary(who) ->
        if String.contains?(who, "@") do
          norm = who |> String.trim() |> String.downcase()
          where(q, [r], fragment("lower(btrim(?))", r.created_by) == ^norm)
        else
          where(q, [r], r.created_by == ^who)
        end

      {:participant, who}, q when is_binary(who) ->
        norm = who |> String.trim() |> String.downcase()

        if norm == "" do
          where(q, [r], false)
        else
          where(q, ^participant_match_dynamic(norm))
        end

      {:exclude_archived, true}, q ->
        where(q, [r], r.status != "archived")

      {:status, status}, q when is_binary(status) ->
        where(q, [r], r.status == ^status)

      {:attention, attention}, q when is_binary(attention) ->
        where(q, [r], r.attention == ^attention)

      {:waits_for, who}, q when is_binary(who) ->
        norm = who |> String.trim() |> String.downcase()

        if norm == "" do
          where(q, [r], false)
        else
          where(q, [r], ^norm in r.waits_for)
        end

      {:device_id, device}, q when is_binary(device) ->
        where(q, [r], r.device_id == ^device)

      {:query, words}, q when is_binary(words) ->
        pattern = "%" <> like_escape(words) <> "%"

        base =
          dynamic(
            [r],
            ilike(r.title, ^pattern) or ilike(r.note, ^pattern) or ilike(r.url, ^pattern)
          )

        cond_expr =
          words
          |> url_query_patterns()
          |> Enum.reduce(base, fn p, acc ->
            dynamic([r], ^acc or ilike(r.url, ^p))
          end)

        where(q, ^cond_expr)

      {:after, {at, station, thread}}, q ->
        where(
          q,
          [r],
          r.last_activity_at < ^at or
            (r.last_activity_at == ^at and
               (r.station_id > ^station or (r.station_id == ^station and r.thread > ^thread)))
        )

      _other, q ->
        q
    end)
  end

  defp like_escape(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  defp url_query_patterns(words) do
    trimmed = String.trim(words)

    case monoid_chat_target(trimmed) do
      {ws, station, key} ->
        encoded = URI.encode(key, &URI.char_unreserved?/1)
        keys = Enum.uniq([encoded, key])

        for k <- keys,
            path <- ["/o/#{ws}/#{station}/#{k}", "/w/#{ws}/s/#{station}/chats/#{k}"],
            escaped = like_escape(path),
            pattern <- ["%" <> escaped, "%" <> escaped <> "?%", "%" <> escaped <> "#%"] do
          pattern
        end

      nil ->
        case URI.parse(trimmed) do
          %URI{scheme: scheme, host: host, path: path}
          when scheme in ["http", "https"] and is_binary(host) and host != "" and
                 is_binary(path) and path not in ["", "/"] ->
            clean_path = String.trim_trailing(path, "/")

            if clean_path == "" do
              []
            else
              escaped = like_escape(clean_path)
              ["%" <> escaped, "%" <> escaped <> "?%", "%" <> escaped <> "#%"]
            end

          _ ->
            if String.contains?(trimmed, ":") and not String.match?(trimmed, ~r/\s/u) do
              encoded = URI.encode(trimmed, &URI.char_unreserved?/1)
              if encoded != trimmed, do: ["%" <> like_escape(encoded) <> "%"], else: []
            else
              []
            end
        end
    end
  end

  defp monoid_chat_target(text) do
    path =
      case URI.parse(text) do
        %URI{scheme: scheme, host: host, path: p}
        when scheme in ["http", "https"] and is_binary(host) and host != "" and is_binary(p) ->
          p

        %URI{scheme: nil, path: p} when is_binary(p) ->
          p

        _ ->
          ""
      end

    path = String.trim_trailing(path, "/")

    case String.split(path, "/", trim: true) do
      ["o", ws, station, raw_key] when ws != "" and station != "" and raw_key != "" ->
        {ws, station, decode_chat_key(raw_key)}

      ["w", ws, "s", station, "chats", raw_key]
      when ws != "" and station != "" and raw_key != "" ->
        {ws, station, decode_chat_key(raw_key)}

      _ ->
        nil
    end
  end

  defp decode_chat_key(raw_key) do
    decoded = URI.decode(raw_key)
    if String.valid?(decoded), do: decoded, else: raw_key
  end

  @doc "One row of the Group's index, of an active station or an owned personal desktop device, else nil."
  def get(group_id, station_id, thread, owned_device_ids \\ [])
      when is_binary(group_id) and is_binary(station_id) and is_binary(thread) and
             is_list(owned_device_ids) do
    Repo.one(
      from(r in active(owned_device_ids),
        where: r.group_id == ^group_id and r.station_id == ^station_id and r.thread == ^thread
      )
    )
  end

  @doc """
  Applies one page the station sent, for an active station of the run's
  Group (the caller checks that). `device_id` is the Device of the run the
  page came on; Salix stamps it on every row.

  `page`: `"epoch"` (string), `"reset"` (boolean: replace every row of the
  station), `"since"` (the revision the page continues from; ignored with
  reset), `"through"` (the revision the page brings the index to) and
  `"rows"`. A row is `"thread"` and `"rev"` with either `"removed" => true`
  (a tombstone: the row is deleted) or the Task's fields `"task"`, `"title"`
  (at most #{@max_title} characters are kept), `"status"`, `"created_by"`,
  `"created_at"`, `"last_activity_at"` (unix milliseconds), `"runtime"`,
  `"model"` and `"labels"` (the Group's label ids a person gave the Task, at
  most #{@max_labels}; a station from before sends none). A still.fail
  station also sends what the chat asks of whom: `"attention"` (`need`: the
  agent waits for a person; `done`: it finished and the person has not read
  the result; `failed`: its last turn failed; absent when it asks nothing),
  `"waits_for"` (the emails of the people it concerns now, at most
  #{@max_waits_for}, kept lowercase), `"note"` (the agent's own line, at most
  #{@max_note} characters are kept), `"url"` (`https://`, the chat in
  still.fail) and `"router"` (`true` when Comma's Router wrote a message in
  the chat; anything else reads false). Stations from before send none of
  them.

  Answers `{:ok, held}` with what Salix holds afterwards (`held/1`), also
  when the page was not applied. Errors: `:invalid_page`, `:page_too_large`,
  `:too_many_tasks`, `:station_removed`.
  """
  def apply_page(%kind{id: station_id}, device_id, page)
      when kind in [Station, StillfailStations.Station] and is_map(page) do
    with {:ok, page} <- parse_page(page) do
      Repo.transaction(fn ->
        station = lock_active(kind, station_id) || Repo.rollback(:station_removed)

        if applies?(station, page) do
          if page.reset,
            do: Repo.delete_all(from(r in Row, where: r.station_id == ^station_id))

          write_rows(station, device_id, new_rows(station, page))

          enforce_row_limit!(station_id, station.group_id, max_rows_for(kind))

          through =
            if page.reset,
              do: page.through,
              else: max(page.through, station.index_through || 0)

          changes =
            if kind == StillfailStations.Station do
              [
                index_epoch: page.epoch,
                index_through: through,
                index_synced_at: SystemsClock.timestamp(:utc_datetime_usec)
              ]
            else
              [index_epoch: page.epoch, index_through: through]
            end

          station
          |> Ecto.Changeset.change(changes)
          |> Repo.update!()
          |> held()
        else
          held(station)
        end
      end)
    end
  end

  def apply_page(_station, _device_id, _page), do: {:error, :invalid_page}

  @doc """
  Applies a page from an owned desktop computer (`device-mesh`, not enrolled in
  `salix_stations`). Rows are scoped by `(station_id, group_id)` and stamped
  with `device_id`, so the computer may serve multiple personal Groups without
  resetting one Group's Tasks from another's, and only the device's owner sees
  them (`list_for_members/2`).
  """
  def apply_device_page(
        %{station_id: station_id, tenant_id: tenant_id, group_id: group_id, device_id: device_id},
        cursor,
        page
      )
      when is_binary(station_id) and is_binary(tenant_id) and is_binary(group_id) and
             is_binary(device_id) and is_map(cursor) and is_map(page) do
    held_cursor = %{
      index_epoch: cursor["epoch"],
      index_through: cursor["through"] || 0
    }

    with {:ok, page} <- parse_page(page) do
      Repo.transaction(fn ->
        Repo.query!(
          "SELECT pg_advisory_xact_lock(hashtext($1))",
          ["device_task_index:#{station_id}:#{group_id}"]
        )

        if applies?(held_cursor, page) do
          if page.reset do
            Repo.delete_all(
              from(r in Row, where: r.station_id == ^station_id and r.group_id == ^group_id)
            )
          end

          station_scope = %{id: station_id, tenant_id: tenant_id, group_id: group_id}
          write_rows(station_scope, device_id, new_rows(held_cursor, page))

          enforce_row_limit!(station_id, group_id, @max_rows)

          through =
            if page.reset,
              do: page.through,
              else: max(page.through, held_cursor.index_through)

          %{"epoch" => page.epoch, "through" => through}
        else
          held(held_cursor)
        end
      end)
    end
  end

  def apply_device_page(_scope, _cursor, _page), do: {:error, :invalid_page}

  @doc """
  Deletes every row of a station and forgets the epoch Salix held, so the
  station sends all of it again. Called by `SalixStore.Stations` when the
  station is removed or moves to another Group, inside that transaction.
  """
  def delete_station(station_id) when is_binary(station_id) do
    Repo.delete_all(from(r in Row, where: r.station_id == ^station_id))

    Repo.update_all(from(s in Station, where: s.id == ^station_id),
      set: [index_epoch: nil, index_through: nil]
    )

    :ok
  end

  # ── applying ────────────────────────────────────────────────────────────

  # A reset always applies. Otherwise the page must be of the held epoch and
  # continue from no later than what Salix holds.
  defp applies?(_station, %{reset: true}), do: true

  defp applies?(%{index_epoch: epoch} = station, %{epoch: epoch, since: since})
       when is_binary(epoch),
       do: since <= (station.index_through || 0)

  defp applies?(_station, _page), do: false

  # Salix already holds every change up to `index_through`: a row of a page
  # that overlaps it is applied or superseded (a tombstone included), so only
  # later revisions are written. A reset brings all of them.
  defp new_rows(_station, %{reset: true, rows: rows}), do: rows

  defp new_rows(%{index_through: held}, %{rows: rows}),
    do: Enum.filter(rows, &(&1.rev > (held || 0)))

  defp write_rows(station, device_id, rows) do
    {tombstones, live} = Enum.split_with(rows, & &1.removed)

    for %{thread: thread, rev: rev} <- tombstones do
      Repo.delete_all(
        from(r in Row,
          where: r.station_id == ^station.id and r.thread == ^thread and r.rev < ^rev
        )
      )
    end

    if live != [] do
      now = SystemsClock.timestamp(:utc_datetime_usec)

      entries =
        Enum.map(live, fn row ->
          row
          |> Map.drop([:removed])
          |> Map.merge(%{
            station_id: station.id,
            tenant_id: station.tenant_id,
            group_id: station.group_id,
            device_id: device_id,
            inserted_at: now,
            updated_at: now
          })
        end)

      Repo.insert_all(Row, entries,
        conflict_target: [:station_id, :thread],
        on_conflict:
          from(r in Row,
            where: r.rev < fragment("EXCLUDED.rev"),
            update: [
              set: [
                tenant_id: fragment("EXCLUDED.tenant_id"),
                group_id: fragment("EXCLUDED.group_id"),
                device_id: fragment("EXCLUDED.device_id"),
                task: fragment("EXCLUDED.task"),
                title: fragment("EXCLUDED.title"),
                status: fragment("EXCLUDED.status"),
                created_by: fragment("EXCLUDED.created_by"),
                created_at: fragment("EXCLUDED.created_at"),
                last_activity_at: fragment("EXCLUDED.last_activity_at"),
                runtime: fragment("EXCLUDED.runtime"),
                model: fragment("EXCLUDED.model"),
                labels: fragment("EXCLUDED.labels"),
                attention: fragment("EXCLUDED.attention"),
                waits_for: fragment("EXCLUDED.waits_for"),
                participants: fragment("EXCLUDED.participants"),
                note: fragment("EXCLUDED.note"),
                url: fragment("EXCLUDED.url"),
                router: fragment("EXCLUDED.router"),
                rev: fragment("EXCLUDED.rev"),
                updated_at: fragment("EXCLUDED.updated_at")
              ]
            ]
          )
      )
    end

    :ok
  end

  defp count(station_id),
    do: Repo.aggregate(from(r in Row, where: r.station_id == ^station_id), :count)

  defp max_rows_for(StillfailStations.Station), do: @max_stillfail_rows
  defp max_rows_for(Station), do: @max_rows

  defp enforce_row_limit!(station_id, group_id, limit) do
    total = count(station_id)

    if total > limit do
      deleted = evict_terminal_rows(station_id, group_id, total - limit)
      if total - deleted > limit, do: Repo.rollback(:too_many_tasks)
    end

    :ok
  end

  defp evict_terminal_rows(station_id, group_id, excess) when excess > 0 do
    Enum.reduce_while(@evict_status_order, 0, fn status, deleted ->
      remaining = excess - deleted

      if remaining <= 0 do
        {:halt, deleted}
      else
        {:cont, deleted + delete_oldest_by_status(station_id, group_id, status, remaining)}
      end
    end)
  end

  defp delete_oldest_by_status(station_id, group_id, status, limit) do
    threads =
      from(r in Row,
        where: r.group_id == ^group_id and r.status == ^status and r.station_id == ^station_id,
        order_by: [asc: r.last_activity_at, asc: r.rev, asc: r.thread],
        limit: ^limit,
        select: r.thread
      )
      |> Repo.all()

    threads
    |> Enum.chunk_every(1_000)
    |> Enum.reduce(0, fn chunk, acc ->
      {deleted, _} =
        Repo.delete_all(
          from(r in Row,
            where: r.station_id == ^station_id and r.group_id == ^group_id and r.thread in ^chunk
          )
        )

      acc + deleted
    end)
  end

  # Rows of an active Comma station, of a still.fail station still connected to
  # the Group, or (when `owned_device_ids` is non-empty) of the caller's own
  # unenrolled personal desktop computer. Note that `s` joins without filtering
  # `removed_at` so a removed enrolled station still yields a non-nil `s.id` and
  # never falls back to the unenrolled device branch.
  defp active(owned_device_ids) do
    case normalize_owned_device_ids(owned_device_ids) do
      [] ->
        from(r in Row,
          left_join: s in Station,
          on: s.id == r.station_id and is_nil(s.removed_at),
          left_join: f in StillfailStations.Station,
          on: f.id == r.station_id,
          where: not is_nil(s.id) or not is_nil(f.id)
        )

      owned ->
        from(r in Row,
          left_join: s in Station,
          on: s.id == r.station_id,
          left_join: f in StillfailStations.Station,
          on: f.id == r.station_id,
          where:
            (not is_nil(s.id) and is_nil(s.removed_at)) or
              not is_nil(f.id) or
              (is_nil(s.id) and is_nil(f.id) and r.device_id in ^owned)
        )
    end
  end

  defp normalize_owned_device_ids(ids) when is_list(ids) do
    ids
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp normalize_owned_device_ids(_ids), do: []

  defp lock_active(StillfailStations.Station, station_id), do: StillfailStations.lock(station_id)

  defp lock_active(Station, station_id) do
    Repo.one(
      from(s in Station,
        where: s.id == ^station_id and is_nil(s.removed_at),
        lock: "FOR UPDATE"
      )
    )
  end

  # ── parsing ─────────────────────────────────────────────────────────────

  defp parse_page(page) do
    rows = Map.get(page, "rows", [])

    with {:ok, epoch} <- text(page["epoch"], 64),
         true <- is_list(rows) || {:error, :invalid_page},
         :ok <- page_bounds(rows),
         {:ok, rows} <- parse_rows(rows) do
      reset = page["reset"] == true
      since = non_negative(page["since"]) || 0
      top = rows |> Enum.map(& &1.rev) |> Enum.max(fn -> 0 end)

      {:ok,
       %{
         epoch: epoch,
         reset: reset,
         since: since,
         through: max(non_negative(page["through"]) || 0, top),
         rows: rows
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_page}
    end
  end

  defp page_bounds(rows) do
    cond do
      length(rows) > @max_page_rows -> {:error, :page_too_large}
      byte_size(Jason.encode!(rows)) > @max_page_bytes -> {:error, :page_too_large}
      true -> :ok
    end
  end

  # Rows of one page are applied as one set: the latest revision of a thread wins.
  defp parse_rows(rows) do
    Enum.reduce_while(rows, {:ok, %{}}, fn row, {:ok, acc} ->
      case parse_row(row) do
        {:ok, %{thread: thread, rev: rev} = parsed} ->
          acc =
            case acc do
              %{^thread => %{rev: held}} when held >= rev -> acc
              _ -> Map.put(acc, thread, parsed)
            end

          {:cont, {:ok, acc}}

        :error ->
          {:halt, {:error, :invalid_page}}
      end
    end)
    |> case do
      {:ok, by_thread} -> {:ok, Map.values(by_thread)}
      error -> error
    end
  end

  defp parse_row(%{"thread" => thread, "rev" => rev, "removed" => true}) do
    with {:ok, thread} <- thread(thread),
         rev when is_integer(rev) and rev > 0 <- rev do
      {:ok, %{thread: thread, rev: rev, removed: true}}
    else
      _ -> :error
    end
  end

  defp parse_row(%{"thread" => thread, "rev" => rev} = row) do
    with {:ok, thread} <- thread(thread),
         true <- is_integer(rev) and rev > 0,
         {:ok, task} <- text(row["task"] || thread, @max_text),
         title when is_binary(title) <- row["title"],
         status when status in @statuses <- row["status"],
         {:ok, created_by} <- optional_text(row["created_by"], @max_text),
         created_at when is_integer(created_at) <- non_negative(row["created_at"]),
         active when is_integer(active) <- non_negative(row["last_activity_at"]),
         {:ok, runtime} <- optional_text(row["runtime"], 40),
         {:ok, model} <- optional_text(row["model"], 120),
         {:ok, labels} <- labels(row["labels"]),
         {:ok, attention} <- attention(row["attention"]),
         {:ok, waits_for} <- waits_for(row["waits_for"]),
         {:ok, participants} <- participants(row["participants"]),
         {:ok, note} <- note(row["note"]),
         {:ok, url} <- url(row["url"]) do
      {:ok,
       %{
         thread: thread,
         rev: rev,
         removed: false,
         task: task,
         title: title |> String.trim() |> String.slice(0, @max_title),
         status: status,
         created_by: created_by,
         created_at: created_at,
         last_activity_at: active,
         runtime: runtime,
         model: model,
         labels: labels,
         attention: attention,
         waits_for: waits_for,
         participants: participants,
         note: note,
         url: url,
         # Anything but `true`, a station from before included, is false.
         router: row["router"] == true
       }}
    else
      _ -> :error
    end
  end

  defp parse_row(_row), do: :error

  defp labels(nil), do: {:ok, []}

  defp labels(labels) when is_list(labels) and length(labels) <= @max_labels do
    if Enum.all?(labels, &(is_binary(&1) and &1 != "" and byte_size(&1) <= 128)),
      do: {:ok, labels |> Enum.uniq() |> Enum.sort()},
      else: :error
  end

  defp labels(_labels), do: :error

  defp attention(nil), do: {:ok, nil}
  defp attention(attention) when attention in @attentions, do: {:ok, attention}
  defp attention(_attention), do: :error

  defp waits_for(nil), do: {:ok, []}

  defp waits_for(people) when is_list(people) and length(people) <= @max_waits_for do
    if Enum.all?(
         people,
         &(is_binary(&1) and String.trim(&1) != "" and byte_size(&1) <= @max_email)
       ),
       do: {:ok, people |> Enum.map(&(&1 |> String.trim() |> String.downcase())) |> Enum.uniq()},
       else: :error
  end

  defp waits_for(_people), do: :error

  defp participants(nil), do: {:ok, []}

  defp participants(people) when is_list(people) and length(people) <= @max_participants do
    normalized =
      Enum.reduce_while(people, [], fn person, acc ->
        with true <- is_binary(person),
             email = person |> String.trim() |> String.downcase(),
             true <- byte_size(email) in 1..@max_email,
             true <- Regex.match?(~r/^[^\s@]+@[^\s@]+$/, email) do
          {:cont, [email | acc]}
        else
          _ -> {:halt, :error}
        end
      end)

    case normalized do
      :error -> :error
      list -> {:ok, list |> Enum.reverse() |> Enum.uniq()}
    end
  end

  defp participants(_people), do: :error

  # The agent's own line: kept, cut to its bound as a title is.
  defp note(nil), do: {:ok, nil}

  defp note(note) when is_binary(note) do
    case note |> String.trim() |> String.slice(0, @max_note) do
      "" -> {:ok, nil}
      note -> {:ok, note}
    end
  end

  defp note(_note), do: :error

  defp url(nil), do: {:ok, nil}

  defp url("https://" <> _ = url) when byte_size(url) <= @max_url, do: {:ok, url}
  defp url(_url), do: :error

  # A participant thread (`TASK/…`) is another station's Task and is never
  # indexed by the station that only takes part in it.
  defp thread("TASK/" <> _), do: :error

  defp thread(value) do
    case text(value, @max_text) do
      {:ok, thread} -> {:ok, thread}
      _ -> :error
    end
  end

  defp text(value, max) when is_binary(value) and value != "" do
    if byte_size(value) <= max, do: {:ok, value}, else: {:error, :invalid_page}
  end

  defp text(_value, _max), do: {:error, :invalid_page}

  defp optional_text(nil, _max), do: {:ok, nil}
  defp optional_text(value, max), do: text(value, max)

  defp non_negative(value) when is_integer(value) and value >= 0, do: value
  defp non_negative(_value), do: nil
end
