defmodule SalixWeb.ExternalAPI.Calls do
  @moduledoc """
  The external model API calls that run on this node
  (docs/architecture/external-api.md).

  A call holds a provider connection for minutes, so a node runs a bounded
  number of them, each for a bounded time. A stream that reaches its deadline,
  or whose node stops, gets `stop_message/0`: it stops reading, is charged for
  the usage reported so far, and ends with an error. It cannot be resumed
  elsewhere, unlike the streams of `SalixWeb.EventStream`.

  An answer that is not a stream reports its usage only at its end. A stopping
  node waits for it, and its deadline ends it with nothing to charge.
  """

  require SystemsRuntime.Proc

  alias SalixWeb.{EventStream, LLMProxy}
  alias SystemsRuntime.Registry

  @drain_budget_ms 5_000

  # Agents on the node share the provider connections (50 for each host).
  @max_in_flight 32
  @deadline_ms 1_800_000

  def child_spec(_opts),
    do: Supervisor.child_spec(EventStream.registry_child(__MODULE__), id: __MODULE__)

  @doc "The message that ends a stream early."
  def stop_message, do: EventStream.drain_message()

  @doc "Runs `fun` as one of the node's calls, unless the node is full or stops."
  @spec admit((-> result)) :: {:ok, result} | {:error, :overloaded} when result: term()
  def admit(fun) do
    # An HTTP/2 request process is linked to its connection and would die with
    # it, before the charge. HTTP/1 connection processes trap exits already.
    trapped? = SystemsRuntime.Proc.trap_exit(true)

    try do
      admit_registered(fun)
    after
      SystemsRuntime.Proc.trap_exit(trapped?)
    end
  end

  defp admit_registered(fun) do
    # Register before the checks: a racing call or drain then sees this one.
    {:ok, _} = Registry.register(__MODULE__, :streams, nil)

    try do
      if Registry.meta(__MODULE__, :draining) == {:ok, false} and
           Registry.count(__MODULE__) <= config(:external_api_max_in_flight, @max_in_flight),
         do: {:ok, fun.()},
         else: {:error, :overloaded}
    after
      Registry.unregister(__MODULE__, :streams)
      # An HTTP/1 connection process serves the next request too.
      flush()
    end
  end

  @doc "Runs a stream in the caller, which gets `stop_message/0` at the deadline."
  def stream(fun) do
    timer = SystemsClock.send_after(SystemsRuntime.Proc.self(), stop_message(), deadline_ms())

    try do
      fun.()
    after
      SystemsClock.cancel_timer(timer)
    end
  end

  @doc "Runs a call that is not a stream, and gives up at the deadline."
  def complete(fun) do
    context = SystemsObservability.Context.capture()
    fun = fn -> SystemsObservability.Context.run(context, fun) end

    case LLMProxy.run_provider_call(fun, deadline_ms()) do
      {:error, reason} when not is_map(reason) ->
        SalixAgent.LLM.Error.transport("external_api", reason)

      result ->
        result
    end
  end

  @doc "Refuses new calls, ends the streams, and waits a short time for every charge."
  def drain, do: EventStream.drain(__MODULE__, @drain_budget_ms)

  defp deadline_ms, do: config(:external_api_deadline_ms, @deadline_ms)
  defp config(key, default), do: SystemsRuntime.get_env(:salix_web, key, default)

  defp flush do
    message = stop_message()

    SystemsRuntime.Proc.receive do
      ^message -> flush()
    after
      0 -> :ok
    end
  end
end
