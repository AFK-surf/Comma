defmodule SalixVerifiedKernel.Session.Ops do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Data, Effect}

  @type op :: (term(), term() -> term())
  @type op_table :: [{binary(), op()}]

  @spec metadata_seconds(term()) :: term()
  def metadata_seconds(value) do
    if is_integer(value) and value >= 1_000_000_000_000 do
      div(value, 1000)
    else
      value
    end
  end

  @spec lookup_op(op_table(), term()) :: {:ok, op()} | :error
  def lookup_op(table, name) when is_atom(name) do
    find_op(table, Atom.to_string(name))
  end

  def lookup_op(table, name) when is_binary(name) do
    if String.valid?(name), do: find_op(table, name), else: :error
  end

  def lookup_op(_table, _name), do: :error

  defp find_op(table, name) do
    case List.keyfind(table, name, 0) do
      {^name, op} -> {:ok, op}
      nil -> :error
    end
  end

  @spec run_op(atom(), term(), term(), op(), term(), list()) :: term()
  def run_op(kind, name, args, op, state, observations) do
    case Effect.run(observations, fn -> op.(state, args) end) do
      {:ok, result} ->
        if kind === :lifecycle, do: {:done, result}, else: {:value, result}

      {:observe, request, _remaining} ->
        {:observe, request, {:op, kind, state, name, args, observations}}

      {:raised, reason} ->
        {:raised, reason}
    end
  end

  @spec or_else(term(), term()) :: term()
  def or_else(value, fallback), do: Data.default(value, fallback)

  @spec int_or(term(), integer()) :: integer()
  def int_or(value, fallback), do: if(is_integer(value), do: value, else: fallback)

  @spec is_true(term()) :: boolean()
  def is_true(value), do: value === true

  @spec optional(term()) :: term()
  def optional(value), do: value
end
