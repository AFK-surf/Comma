defmodule SalixStore.CutoverEnumeration do
  @moduledoc false

  alias SalixStore.S3

  # Read and validate every record before the caller imports any of them.
  def enumerate_prefix(prefix, check) do
    with {:ok, objects} <- S3.list_all(prefix) do
      objects
      |> Enum.reduce_while({:ok, []}, fn %{key: key}, {:ok, acc} ->
        with {:ok, rec} <- read_json(key),
             {:ok, value} <- check.(key, rec) do
          {:cont, {:ok, [value | acc]}}
        else
          {:error, reason} -> {:halt, {:error, {:enumerate_failed, key, reason}}}
        end
      end)
      |> case do
        {:ok, values} -> {:ok, Enum.reverse(values)}
        {:error, _} = error -> error
      end
    end
  end

  def reduce_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  def read_json(key) do
    with {:ok, %{body: body}} <- S3.get(key),
         {:ok, record} when is_map(record) <- Jason.decode(body) do
      {:ok, record}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_record}
    end
  end
end
