defmodule SalixAgent.MemoryReport do
  @moduledoc """
  One log line that says where a node's memory is when its container crosses
  the session residency high mark (`SalixAgent.SessionResidency`): the BEAM
  allocation by type, the processes that hold the most memory or the longest
  mailboxes, and the kinds of process (initial call) that hold the most memory
  together.

  A container killed by the OOM killer leaves no crash dump, and a container
  metric cannot name a process. This line is a snapshot of candidates, not a
  measure of growth: a process is ranked by its own memory and mailbox, so one
  that only references large binaries can be missing from both lists while the
  `binary` total shows them. Memory spread over thousands of small processes
  is missing from both lists too; `top_by_initial_call` sums it per kind.
  A plain `spawn/1` process has no initial call of its own (`:erlang.apply/2`),
  so those are told apart by their current function. It names code
  (registered name, initial and current function), never process state,
  dictionaries, or message content.

  The scan walks every process once, so it runs in its own unlinked process and
  never in the caller. `SessionResidency` calls it at most once per
  `min_interval_ms` while over the mark.
  """

  require Logger

  @top 10

  @doc "Starts a report in a process of its own. Returns at once."
  @spec start(map()) :: :ok
  def start(sample) when is_map(sample) do
    _ = SystemsRuntime.Proc.spawn(fn -> log(sample) end)
    :ok
  end

  @doc false
  @spec log(map()) :: :ok
  def log(sample) do
    Logger.warning("memory_pressure_report", memory_report: build(sample))
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "The report as a map of plain terms (also used by tests)."
  @spec build(map()) :: map()
  def build(sample) do
    procs =
      Process.list()
      |> Enum.flat_map(fn pid ->
        case Process.info(pid, [:memory, :message_queue_len, :initial_call, :current_function]) do
          [memory: memory, message_queue_len: queued, initial_call: call, current_function: now] ->
            [{pid, memory, queued, kind(pid, call, now)}]

          nil ->
            []
        end
      end)

    by_memory = procs |> Enum.sort_by(&elem(&1, 1), :desc) |> Enum.take(@top)
    by_queue = procs |> Enum.sort_by(&elem(&1, 2), :desc) |> Enum.take(@top)

    %{
      container_used_bytes: sample[:used],
      container_limit_bytes: sample[:limit],
      reclaimable_bytes: sample[:reclaimable],
      beam: Map.new(:erlang.memory()),
      process_count: length(procs),
      top_by_memory: Enum.flat_map(by_memory, &describe/1),
      top_by_message_queue:
        by_queue |> Enum.filter(&(elem(&1, 2) > 0)) |> Enum.flat_map(&describe/1),
      top_by_initial_call: by_initial_call(procs)
    }
  end

  # One row per kind of process, ranked by the memory its processes hold
  # together.
  defp by_initial_call(procs) do
    procs
    |> Enum.reduce(%{}, fn {_pid, memory, queued, kind}, acc ->
      Map.update(acc, kind, {1, memory, memory, queued}, fn {n, sum, max, q} ->
        {n + 1, sum + memory, Kernel.max(max, memory), q + queued}
      end)
    end)
    |> Enum.sort_by(fn {_kind, {_n, sum, _max, _q}} -> sum end, :desc)
    |> Enum.take(@top)
    |> Enum.map(fn {{call, now}, {n, sum, max, q}} ->
      %{
        initial_call: mfa(call),
        current_function: mfa(now),
        process_count: n,
        memory_bytes: sum,
        max_memory_bytes: max,
        message_queue_len: q
      }
    end)
  end

  # proc_lib processes (GenServer, Task, ...) start in proc_lib; the call they
  # were started for is kept in one dictionary key, read alone. A plain spawn
  # starts in :erlang.apply/2, so its current function tells it apart.
  defp kind(pid, {:proc_lib, :init_p, _} = raw, _now) do
    case Process.info(pid, {:dictionary, :"$initial_call"}) do
      {{:dictionary, :"$initial_call"}, {_m, _f, _a} = call} -> {call, nil}
      _ -> {raw, nil}
    end
  end

  defp kind(_pid, {:erlang, :apply, 2} = raw, now), do: {raw, now}
  defp kind(_pid, raw, _now), do: {raw, nil}

  defp describe({pid, _memory, _queued, {call, _now}}) do
    case Process.info(pid, [
           :registered_name,
           :current_function,
           :memory,
           :total_heap_size,
           :message_queue_len,
           :binary,
           :reductions
         ]) do
      nil ->
        []

      info ->
        [
          %{
            pid: inspect(pid),
            registered_name: name(info[:registered_name]),
            initial_call: mfa(call),
            current_function: mfa(info[:current_function]),
            memory_bytes: info[:memory],
            heap_bytes: info[:total_heap_size] * :erlang.system_info(:wordsize),
            message_queue_len: info[:message_queue_len],
            binary_bytes: binary_bytes(info[:binary]),
            reductions: info[:reductions]
          }
        ]
    end
  end

  defp name([]), do: nil
  defp name(name) when is_atom(name), do: Atom.to_string(name)
  defp name(_), do: nil

  defp mfa({m, f, a}) when is_atom(m) and is_atom(f) and is_integer(a),
    do: "#{inspect(m)}.#{f}/#{a}"

  defp mfa(_), do: nil

  # Each refc binary the process references, counted once per reference.
  defp binary_bytes(list) when is_list(list),
    do: Enum.reduce(list, 0, fn {_id, size, _refs}, acc -> acc + size end)

  defp binary_bytes(_), do: 0
end
