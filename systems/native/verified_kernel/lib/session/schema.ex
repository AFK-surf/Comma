defmodule SalixVerifiedKernel.Session.Schema do
  @moduledoc false

  @state_struct SalixAgent.InternalSession.State

  @spec admissible?(term(), boolean()) :: boolean()
  def admissible?(value, state_envelope? \\ false), do: check(value, state_envelope?)

  defp check(value, root?) when is_map(value) do
    allowed? =
      case Map.fetch(value, :__struct__) do
        :error ->
          true

        {:ok, @state_struct} ->
          root?

        {:ok, MapSet} ->
          map_size(value) == 2 and valid_mapset_map?(Map.get(value, :map))

        {:ok, _other} ->
          false
      end

    allowed? and check_map_entries(value)
  end

  defp check(value, _root?) when is_list(value), do: check_list(value)

  defp check(value, _root?) when is_tuple(value), do: check_tuple(value, 0, tuple_size(value))

  defp check(value, _root?)
       when is_atom(value) or is_integer(value) or is_float(value) or is_bitstring(value),
       do: true

  defp check(_other, _root?), do: false

  defp valid_mapset_map?(members) when is_map(members) do
    check_mapset_iter(:maps.next(:maps.iterator(members)))
  end

  defp valid_mapset_map?(_other), do: false

  defp check_mapset_iter(:none), do: true
  defp check_mapset_iter({_k, [], iter}), do: check_mapset_iter(:maps.next(iter))
  defp check_mapset_iter(_other), do: false

  defp check_map_entries(map) do
    check_map_iter(:maps.next(:maps.iterator(map)))
  end

  defp check_map_iter(:none), do: true

  defp check_map_iter({k, v, iter}) do
    check(k, false) and check(v, false) and check_map_iter(:maps.next(iter))
  end

  defp check_list([]), do: true
  defp check_list([head | tail]), do: check(head, false) and check_list(tail)
  defp check_list(improper_tail), do: check(improper_tail, false)

  defp check_tuple(_tuple, idx, size) when idx >= size, do: true

  defp check_tuple(tuple, idx, size) do
    check(elem(tuple, idx), false) and check_tuple(tuple, idx + 1, size)
  end
end
