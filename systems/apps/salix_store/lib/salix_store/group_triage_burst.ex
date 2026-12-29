defmodule SalixStore.GroupTriageBurst do
  @moduledoc """
  How many external group triage batches one Group may take to a model in a
  short window, whatever chat they come from. The record holds counts, times
  and batch ids: no text, no chat, no person.

  `take/3` asks a place for one batch, up to `:limit` in a window of
  `:window_ms`. A batch that finds none is `:deferred` once; it is claimed
  again after its lease (`SalixStore.GroupTriage`). Finding none again, it is
  `:shed`. Whether a batch waited is what is remembered here, never its age,
  so a backlog alone sheds nothing. At most 1,000 batches of a Group wait at
  once; one more is shed.

  What is decided for a batch holds until `forget/2`, which the caller does
  once the batch is settled, however often it is claimed before that:

  * a shed batch stays shed, with places free or not, and `:told` says whether
    its loss was already recorded for the Group's owners (`told/2`);
  * a batch gets a place twice at most, for one evaluation and one retry; then
    it is `:spent` and takes none.

  A window only moves on. Nodes read their clocks before they write, so a take
  may carry a time from before the current window: it counts in that window.
  """

  alias SalixStore.{CasRecord, Keys}

  @limit 30
  @window_ms 60_000
  @max_waiting 1_000
  @max_places 2
  # An unsettled batch is claimed again within minutes; one that never is (its
  # chat was disabled) is not remembered for ever. `SalixIM.GroupTriage` ends a
  # batch well before this age, so none outlives what was decided for it.
  @remembered_ms 3_600_000

  @type place :: %{
          verdict: :admitted | :deferred | :shed | :spent,
          waited: boolean(),
          told: boolean(),
          limit: pos_integer(),
          window_seconds: non_neg_integer()
        }

  @doc "Asks a place for `batch_id`. `:waited` tells whether it was deferred before."
  @spec take(String.t(), String.t(), keyword()) :: {:ok, place()} | {:error, term()}
  def take(group_id, batch_id, opts)
      when is_binary(group_id) and group_id != "" and is_binary(batch_id) do
    now = Keyword.fetch!(opts, :now_ms)
    limit = Keyword.get(opts, :limit, @limit)
    window_ms = Keyword.get(opts, :window_ms, @window_ms)
    max_waiting = Keyword.get(opts, :max_waiting, @max_waiting)

    with {:ok, record} <-
           CasRecord.update(Keys.ctl_group_triage_burst(group_id), fn current ->
             (current || %{})
             |> window(now, window_ms)
             |> place(batch_id, now, limit, max_waiting)
           end),
         do: {:ok, answer(record["last"], opts)}
  end

  @doc "What `take/3` answers for `batch_id` if it was shed, else `:none`. Changes nothing."
  @spec shed_state(String.t(), String.t(), keyword()) ::
          {:ok, place() | :none} | {:error, term()}
  def shed_state(group_id, batch_id, opts \\ []) do
    case CasRecord.get(Keys.ctl_group_triage_burst(group_id)) do
      {:ok, %{"batches" => %{^batch_id => %{"verdict" => "shed"} = batch}}} ->
        {:ok, answer(batch, opts)}

      {:ok, _record} ->
        {:ok, :none}

      {:error, :not_found} ->
        {:ok, :none}

      {:error, _reason} = error ->
        error
    end
  end

  defp answer(%{"verdict" => verdict, "waited" => waited, "told" => told}, opts) do
    %{
      verdict: verdict(verdict),
      waited: waited,
      told: told,
      limit: Keyword.get(opts, :limit, @limit),
      window_seconds: div(Keyword.get(opts, :window_ms, @window_ms), 1_000)
    }
  end

  @doc "Notes that the loss of the shed `batch_id` is recorded for the owners."
  @spec told(String.t(), String.t()) :: :ok | {:error, term()}
  def told(group_id, batch_id), do: note(group_id, batch_id, &Map.put(&1, "told", true))

  @doc "Takes back that `batch_id` waited, so that it is deferred again."
  @spec unwait(String.t(), String.t()) :: :ok | {:error, term()}
  def unwait(group_id, batch_id), do: note(group_id, batch_id, &Map.put(&1, "waited", false))

  @doc "Forgets the settled `batch_id`."
  @spec forget(String.t(), String.t()) :: :ok | {:error, term()}
  def forget(group_id, batch_id), do: note(group_id, batch_id, fn _batch -> nil end)

  defp note(group_id, batch_id, fun) do
    with {:ok, _record} <-
           CasRecord.update(Keys.ctl_group_triage_burst(group_id), fn current ->
             case current do
               %{"batches" => %{^batch_id => batch} = batches} ->
                 batches =
                   case fun.(batch) do
                     nil -> Map.delete(batches, batch_id)
                     noted -> Map.put(batches, batch_id, noted)
                   end

                 Map.put(current, "batches", batches)

               _none ->
                 {:unchanged, current || %{}}
             end
           end),
         do: :ok
  end

  defp window(record, now, window_ms) do
    started = record["window_started_ms"]

    if is_integer(started) and now - started < window_ms,
      do: record,
      else: Map.merge(record, %{"window_started_ms" => now, "count" => 0})
  end

  defp place(record, batch_id, now, limit, max_waiting) do
    batches =
      Map.reject(record["batches"] || %{}, fn {_id, batch} ->
        now - batch["at"] > @remembered_ms
      end)

    batch = batches[batch_id] || %{"places" => 0, "waited" => false, "told" => false}

    {verdict, count, noted} =
      cond do
        batch["verdict"] == "shed" ->
          {"shed", record["count"], batch}

        batch["places"] >= @max_places ->
          {"spent", record["count"], batch}

        record["count"] < limit ->
          {"admitted", record["count"] + 1, Map.update!(batch, "places", &(&1 + 1))}

        batch["waited"] or waiting(batches) >= max_waiting ->
          {"shed", record["count"], batch}

        true ->
          {"deferred", record["count"], Map.put(batch, "waited", true)}
      end

    %{
      "window_started_ms" => record["window_started_ms"],
      "count" => count,
      "batches" =>
        Map.put(batches, batch_id, Map.merge(noted, %{"verdict" => verdict, "at" => now})),
      "last" => %{"verdict" => verdict, "waited" => batch["waited"], "told" => batch["told"]}
    }
  end

  defp waiting(batches),
    do: Enum.count(batches, fn {_id, batch} -> batch["verdict"] == "deferred" end)

  defp verdict("admitted"), do: :admitted
  defp verdict("deferred"), do: :deferred
  defp verdict("shed"), do: :shed
  defp verdict("spent"), do: :spent
end
