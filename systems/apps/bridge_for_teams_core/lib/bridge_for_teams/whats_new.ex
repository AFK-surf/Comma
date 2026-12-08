defmodule BridgeForTeams.WhatsNew do
  @moduledoc """
  What changed in the dashboard, in plain words for the people who use it.

  The release image carries the dashboard's source next to its build
  (`systems/Dockerfile`). The first dashboard read on a version that has no
  finished row compares that source with the last finished version's and has
  the platform model write the entry (`BridgeForTeams.WhatsNew.Model`). It runs
  in the background: the read answers the entries there are.

  - The first version ever, and a version with no change people can see, get
    no entry.
  - One node writes a version: it holds the row's claim for
    10 minutes. A failed version is tried at most 3 times, on later
    reads. If it never finishes, the next version is compared with the last
    finished one, so its changes are in that entry.
  - Only code enters the model, never customer data.
  """
  import Ecto.Query

  require Logger

  alias BridgeForTeams.{Cache, Repo}
  alias BridgeForTeams.Schema.DashboardVersion
  alias BridgeForTeams.WhatsNew.Model

  @entry_limit 20
  @item_limit 6
  @line_limit 240
  @claim_seconds 600
  @attempt_limit 3
  @changes_limit 160_000
  @file_limit 60_000

  @locales ~w(en zh_Hans)

  # Words people outside the team would not know.
  @internal_terms ~r/\b(?:salix|willow|cueboard|bft|ifc|cxo|pr|pull request|genserver|ecto|liveview|phoenix|open_id)\b/i
  # Identifiers, module names, file names, issue numbers, links and code.
  @code_names ~r/\b[a-z0-9]+_[a-z0-9_]+\b|\b[A-Z][a-zA-Z]+\.[A-Z][a-zA-Z]+\b|\.tsx?\b|#\d+|https?:\/\/|`/

  @type public_entry :: %{required(String.t()) => String.t() | [String.t()]}

  @doc "The entries in `locale`, newest first, at most #{@entry_limit}."
  @spec list(String.t()) :: [public_entry()]
  def list(locale) do
    locale = if locale in @locales, do: locale, else: "en"

    from(v in DashboardVersion,
      where: not is_nil(v.entry),
      order_by: [desc: v.created_at],
      limit: @entry_limit,
      select: {v.source_digest, v.created_at, v.entry}
    )
    |> Repo.all()
    |> Enum.map(fn {digest, created_at, entry} ->
      %{
        "id" => "#{DateTime.to_date(created_at)}-#{String.slice(digest, 0, 8)}",
        "title" => entry["title"][locale],
        "items" => Enum.map(entry["items"], & &1[locale])
      }
    end)
  end

  @doc """
  Starts writing the entry of the version this node serves, unless it is
  finished or being written. Once it is finished, this is one cache read.
  """
  @spec ensure_current() :: :ok
  def ensure_current do
    with impl when not is_nil(impl) <- Model.impl(),
         :error <- Cache.get({__MODULE__, :settled}) do
      # One check a minute per node, also while another node writes.
      Cache.put({__MODULE__, :settled}, true, ttl: 60_000)

      SystemsRuntime.TaskSupervisor.start_child(BridgeForTeams.TaskSupervisor, fn ->
        case write_current(impl, source_dir()) do
          :ok ->
            Cache.put({__MODULE__, :settled}, true)

          :busy ->
            :ok

          {:error, reason} ->
            Logger.warning("What's new entry was not written: #{inspect(reason)}")
        end
      end)
    end

    :ok
  end

  @doc """
  Writes the entry of the dashboard source in `dir`. `:ok` when the version is
  finished or there is no source (development), `:busy` when another node holds
  the claim or the attempts are used up.
  """
  @spec write_current(module(), String.t()) :: :ok | :busy | {:error, term()}
  def write_current(model, dir) do
    source = read_source(dir)
    digest = digest(source)

    cond do
      source == %{} -> :ok
      finished?(digest) -> :ok
      not claim(digest) -> :busy
      true -> write(model, digest, source)
    end
  end

  defp source_dir, do: Application.app_dir(:bridge_for_teams_core, "priv/dashboard_source")

  # Styles, mock data and tests show people nothing new.
  defp read_source(dir) do
    for path <- Path.wildcard(Path.join(dir, "**/*.{ts,tsx}")),
        name = Path.relative_to(path, dir),
        name != "mockApi.ts" and not String.contains?(name, ".test."),
        into: %{},
        do: {name, File.read!(path)}
  end

  defp digest(source) do
    source
    |> Enum.sort()
    |> Enum.map(fn {name, text} -> [name, 0, text, 0] end)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp finished?(digest) do
    Repo.exists?(
      from(v in DashboardVersion,
        where: v.source_digest == ^digest and not is_nil(v.finished_at)
      )
    )
  end

  defp claim(digest) do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    expired = DateTime.add(now, -@claim_seconds, :second)

    retake =
      from(v in DashboardVersion,
        where: is_nil(v.finished_at) and v.claimed_at < ^expired and v.attempts < @attempt_limit,
        update: [set: [claimed_at: ^now], inc: [attempts: 1]]
      )

    {count, _} =
      Repo.insert_all(
        DashboardVersion,
        [%{source_digest: digest, attempts: 1, claimed_at: now, created_at: now}],
        on_conflict: retake,
        conflict_target: [:source_digest]
      )

    count == 1
  end

  defp write(model, digest, source) do
    case previous_source() do
      nil ->
        finish(digest, source, nil)

      previous ->
        with {:ok, answer} <- model.write(digest, changes(previous, source)),
             {:ok, entry} <- entry(answer),
             do: finish(digest, source, entry)
    end
  end

  defp previous_source do
    query =
      from(v in DashboardVersion,
        where: not is_nil(v.finished_at) and not is_nil(v.source),
        order_by: [desc: v.created_at],
        limit: 1,
        select: v.source
      )

    with packed when is_binary(packed) <- Repo.one(query),
         do: packed |> :zlib.gunzip() |> Jason.decode!()
  end

  defp finish(digest, source, entry) do
    packed = source |> Jason.encode!() |> :zlib.gzip()
    version = from(v in DashboardVersion, where: v.source_digest == ^digest)

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.update_all(version,
          set: [
            source: packed,
            entry: entry,
            finished_at: SystemsClock.timestamp(:utc_datetime_usec)
          ]
        )

        created_at = Repo.one!(from(v in version, select: v.created_at))

        Repo.update_all(
          from(v in DashboardVersion,
            where: v.created_at < ^created_at and not is_nil(v.source)
          ),
          set: [source: nil]
        )
      end)

    :ok
  end

  @doc """
  The lines each file lost (`-`) and gained (`+`), the interface texts first,
  within the byte limits of one model call.
  """
  @spec changes(map(), map()) :: String.t()
  def changes(previous, current) do
    (Map.keys(previous) ++ Map.keys(current))
    |> Enum.uniq()
    |> Enum.sort_by(&{&1 != "messages.ts", &1})
    |> Enum.map(&file_changes(&1, previous[&1] || "", current[&1] || ""))
    |> Enum.join()
    |> cut(@changes_limit)
  end

  defp file_changes(_name, same, same), do: ""

  defp file_changes(name, previous, current) do
    previous = String.split(previous, "\n")
    current = String.split(current, "\n")

    lines =
      Enum.map(previous -- current, &["- ", &1, "\n"]) ++
        Enum.map(current -- previous, &["+ ", &1, "\n"])

    "=== #{name}\n" <> cut(IO.iodata_to_binary(lines), @file_limit) <> "\n"
  end

  defp cut(text, limit) when byte_size(text) <= limit, do: text
  defp cut(text, limit), do: text |> binary_part(0, limit) |> String.replace_invalid("")

  # An item is shown only when both languages can be; the title must be.
  defp entry(%{"items" => items} = answer) when is_list(items) do
    items = items |> Enum.filter(&shown?/1) |> Enum.take(@item_limit)

    cond do
      answer["items"] == [] -> {:ok, nil}
      items == [] or not shown?(answer["title"]) -> {:error, :invalid_entry}
      true -> {:ok, %{"title" => texts(answer["title"]), "items" => Enum.map(items, &texts/1)}}
    end
  end

  defp entry(_answer), do: {:error, :invalid_entry}

  defp texts(text), do: Map.new(@locales, &{&1, String.trim(text[&1])})

  defp shown?(%{"en" => en, "zh_Hans" => zh}), do: Enum.all?([en, zh], &plain?/1)
  defp shown?(_text), do: false

  defp plain?(line) when is_binary(line) do
    String.trim(line) != "" and String.length(line) <= @line_limit and
      not Regex.match?(@internal_terms, line) and not Regex.match?(@code_names, line)
  end

  defp plain?(_line), do: false
end
