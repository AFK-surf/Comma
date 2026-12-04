defmodule SalixAgent.MemoryReport do
  @moduledoc """
  One log line that says where a node's memory is when its container crosses
  the session residency high mark (`SalixAgent.SessionResidency`): the BEAM
  allocation by type and the processes that hold the most memory or the
  longest mailboxes.

  A container killed by the OOM killer leaves no crash dump, and a container
  metric cannot name a process. This line is a snapshot of candidates, not a
  measure of growth: a process is ranked by its own memory and mailbox, so one
  that only references large binaries can be missing from both lists while the
  `binary` total shows them. It names code (registered name, initial and
  current function), never process state, dictionaries, or message content.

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
        case Process.info(pid, [:memory, :message_queue_len]) do
          [memory: memory, message_queue_len: queued] -> [{pid, memory, queued}]
          nil -> []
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
        by_queue |> Enum.filter(&(elem(&1, 2) > 0)) |> Enum.flat_map(&describe/1)
    }
  end

  defp describe({pid, _memory, _queued}) do
    case Process.info(pid, [
           :registered_name,
           :current_function,
           :initial_call,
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
            initial_call: mfa(initial_call(pid, info[:initial_call])),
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

  # proc_lib processes (GenServer, Task, ...) start in proc_lib; the call they
  # were started for is kept for exactly this kind of report.
  defp initial_call(pid, {:proc_lib, :init_p, _} = raw) do
    case :proc_lib.translate_initial_call(pid) do
      {_m, _f, _a} = call -> call
      _ -> raw
    end
  end

  defp initial_call(_pid, raw), do: raw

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
