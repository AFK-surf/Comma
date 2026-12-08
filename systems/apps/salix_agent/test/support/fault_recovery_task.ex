defmodule SalixAgent.FaultRecoveryTask do
  @moduledoc """
  The short task of the fault recovery tests: a worker writes one file, then a
  second file. `SalixAgent.ProviderFaultProxy` makes its fault after the first
  write, so the worker has done part of the task and must do the rest.

  The tests judge the result of the task (the two files) and that the fault
  happened. They do not judge the path the worker took.
  """

  alias SalixAgent.ProviderFaultProxy, as: Proxy
  alias SalixAgent.LiveLlmTestSupport, as: Live

  @doc "A task for `agent`: the two files to write, as `{path, content}`."
  def new(agent) do
    writes =
      for step <- ["first", "second"] do
        {"/fault-recovery/#{step}-#{Live.unique_suffix()}.txt",
         "#{String.upcase(step)}-#{Live.unique_suffix()}"}
      end

    %{agent: agent, writes: writes}
  end

  @doc "The task as the worker's instructions."
  def instructions(%{writes: [{first_path, first_content}, {second_path, second_content}]}) do
    """
    Do these two steps in order. Make one tool call per tool round and wait for its result
    before the next call:
    1. Call fs.write_file with path #{first_path} and content exactly #{first_content}.
    2. After that write succeeds, call fs.write_file with path #{second_path} and content
       exactly #{second_content}.
    After the second write succeeds, stop calling tools. Do not use any other tool.
    """
  end

  @doc "Gives the task to the worker's `session`."
  def deliver!(%{agent: agent} = task, session) do
    {:ok, _} =
      SalixAgent.deliver(agent, %{content: instructions(task), session_id: session},
        source_message_id: "fault-recovery:#{agent}"
      )

    :ok
  end

  @doc "Whether both files hold their content."
  def done?(task), do: Enum.all?(written(task), fn {_path, state} -> state == :written end)

  @doc "Each file's state, for a failure message: `:written`, or what is there instead."
  def written(%{agent: agent, writes: writes}) do
    for {path, content} <- writes do
      case SalixAgent.AgentWorkspace.read(agent, path) do
        {:ok, body} ->
          {path, if(String.trim(body) == content, do: :written, else: {:holds, body})}

        {:error, reason} ->
          {path, reason}
      end
    end
  end

  @doc """
  Whether `fault` happened once, after the first step, and the provider
  answered a later request. `calls` is `SalixAgent.ProviderFaultProxy.calls/1`.
  """
  def recovered?(calls, fault) do
    case for({%{fault: ^fault}, index} <- Enum.with_index(calls), do: index) do
      [at] ->
        Enum.at(calls, at).progressed and
          Enum.any?(Enum.drop(calls, at + 1), &(is_nil(&1.fault) and &1.status == 200))

      _none_or_several ->
        false
    end
  end

  @doc "A failure message for a task that did not finish."
  def unfinished(task, proxy) do
    """
    the worker did not write both files.
    files:    #{inspect(written(task))}
    requests: #{inspect(Proxy.calls(proxy))}
    """
  end
end
