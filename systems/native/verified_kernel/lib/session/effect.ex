defmodule SalixVerifiedKernel.Session.Effect do
  @moduledoc false

  @obs_key {__MODULE__, :observations}

  @spec fail(atom(), list()) :: no_return()
  def fail(kind, args \\ []), do: throw({:raised, {kind, args}})

  @spec observe(term()) :: term()
  def observe(request) do
    observations = Process.get(@obs_key, [])

    case take_observation(request, observations) do
      {:hit, value, rest} ->
        Process.put(@obs_key, rest)
        value

      {:raised, reason, rest} ->
        Process.put(@obs_key, rest)
        throw({:raised, reason})

      {:miss, remaining} ->
        throw({:observe, request, remaining})
    end
  end

  @spec settled?(list()) :: boolean()
  def settled?(remaining) when is_list(remaining) do
    Enum.all?(remaining, fn
      {:ok_for, _, _} -> true
      _ -> false
    end)
  end

  @spec run(list(), (-> result)) ::
          {:ok, result} | {:observe, term(), list()} | {:raised, {atom(), list()}}
        when result: term()
  def run(observations, fun) when is_list(observations) and is_function(fun, 0) do
    case run_raw(observations, fun) do
      {:ok, value, remaining} ->
        if settled?(remaining), do: {:ok, value}, else: {:raised, {:invalid_observation, []}}

      other ->
        other
    end
  end

  @spec run_raw(list(), (-> result)) ::
          {:ok, result, list()} | {:observe, term(), list()} | {:raised, {atom(), list()}}
        when result: term()
  def run_raw(observations, fun) when is_list(observations) and is_function(fun, 0) do
    previous = Process.get(@obs_key, :__absent__)
    Process.put(@obs_key, observations)

    try do
      value = fun.()
      remaining = Process.get(@obs_key, [])
      {:ok, value, remaining}
    catch
      {:observe, request, remaining} ->
        {:observe, request, remaining}

      {:raised, reason} ->
        {:raised, reason}
    after
      restore_observations(previous)
    end
  end

  @doc """
  Runs a sub-computation with its own isolated observation list (used by
  `Attachments.sources/2` and `Request.prefetch/1` to collect pending
  `{:request_result, seq}` observations without consuming the caller's list).
  """
  @spec probe(list(), (-> result)) ::
          {:ok, result} | {:observe, term(), list()} | {:raised, {atom(), list()}}
        when result: term()
  def probe(observations, fun), do: run(observations, fun)

  defp restore_observations(:__absent__), do: Process.delete(@obs_key)
  defp restore_observations(previous), do: Process.put(@obs_key, previous)

  defp take_observation(request, observations) do
    case find_keyed(request, observations) do
      {:ok, value} ->
        {:hit, value, observations}

      :none ->
        take_positional(observations, [])
    end
  end

  defp find_keyed(_request, []), do: :none

  defp find_keyed(request, [{:ok_for, key, value} | rest]) do
    if keyed_match?(key, request), do: {:ok, value}, else: find_keyed(request, rest)
  end

  defp find_keyed(request, [_other | rest]), do: find_keyed(request, rest)

  defp keyed_match?(key, request) do
    key === request or
      match?({{:config, app, name}, {:config, app, name, _fallback}}, {key, request})
  end

  defp take_positional([], acc), do: {:miss, Enum.reverse(acc)}

  defp take_positional([{:ok_for, _, _} = entry | rest], acc),
    do: take_positional(rest, [entry | acc])

  defp take_positional([{:ok, value} | rest], acc),
    do: {:hit, value, Enum.reverse(acc, rest)}

  defp take_positional([{:raised, reason} | rest], acc),
    do: {:raised, reason, Enum.reverse(acc, rest)}

  defp take_positional(_other, _acc),
    do: {:raised, {:invalid_observation, []}}
end
