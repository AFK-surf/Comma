defmodule Salix.Control.Store do
  @moduledoc false

  alias SalixStore.S3

  @list_read_concurrency 8

  def list_records(prefix) do
    prefix
    |> list_keyed_records()
    |> Enum.map(&elem(&1, 1))
  end

  @doc """
  Honest status variant of `list_records/1` that surfaces storage list and
  per-record read errors instead of collapsing them into an empty list.
  """
  def list_records_with_status(prefix, opts \\ []) do
    SalixStore.ReadScope.fetch({:list_records_with_status, prefix, opts}, fn ->
      case S3.list_all(prefix, opts) do
        {:error, reason} ->
          {:error, {:list_failed, reason}}

        {:ok, objects} ->
          context = SystemsObservability.Context.capture()

          {records, errors} =
            objects
            |> SystemsClock.async_stream(
              fn %{key: key} ->
                SystemsObservability.Context.run(context, fn ->
                  case get_record(key) do
                    {:ok, rec} -> {:ok, rec}
                    {:error, :not_found} -> :skip
                    {:error, reason} -> {:error, {:record_read_failed, key, reason}}
                  end
                end)
              end,
              max_concurrency: @list_read_concurrency,
              ordered: true,
              timeout: :infinity
            )
            |> Enum.reduce({[], []}, fn
              {:ok, {:ok, rec}}, {recs, errs} -> {[rec | recs], errs}
              {:ok, :skip}, acc -> acc
              {:ok, {:error, err}}, {recs, errs} -> {recs, [err | errs]}
              {:exit, reason}, {recs, errs} -> {recs, [{:task_exit, reason} | errs]}
            end)

          records = Enum.reverse(records)

          case errors do
            [] -> {:ok, records}
            _ -> {:partial, records, Enum.reverse(errors)}
          end
      end
    end)
  end

  def list_keyed_records(prefix, opts \\ []) do
    case S3.list_all(prefix, opts) do
      {:ok, objects} ->
        context = SystemsObservability.Context.capture()

        objects
        |> SystemsClock.async_stream(
          fn %{key: key} ->
            SystemsObservability.Context.run(context, fn ->
              case get_record(key) do
                {:ok, rec} -> [{key, rec}]
                _ -> []
              end
            end)
          end,
          max_concurrency: @list_read_concurrency,
          ordered: true,
          timeout: :infinity
        )
        |> Enum.flat_map(fn {:ok, records} -> records end)

      {:error, _} ->
        []
    end
  end

  # Inside a `SalixStore.ReadScope` (one delivery, one activation, one
  # provider callback) a control record is read once; every write below
  # forgets it first.
  def get_record(key) do
    SalixStore.ReadScope.fetch({:record, key}, fn ->
      case S3.get(key) do
        {:ok, %{body: body}} -> Jason.decode(body)
        {:error, :not_found} -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp put_record_bytes(key, record, opts) do
    SalixStore.ReadScope.invalidate({:record, key})
    S3.put(key, Jason.encode!(record), opts)
  end

  def put_new(key, rec) do
    case put_record_bytes(key, rec, if_none_match: "*") do
      {:ok, _} -> {:ok, rec}
      {:error, :precondition_failed} -> {:error, :exists}
      {:error, reason} -> {:error, reason}
    end
  end

  def upsert_record(key, new_rec, update_fun), do: upsert_record(key, new_rec, update_fun, 5)

  def upsert_record(_key, _new_rec, _update_fun, 0), do: {:error, :precondition_failed}

  def upsert_record(key, new_rec, update_fun, attempts) do
    case S3.get(key) do
      {:ok, %{body: body, etag: etag}} ->
        with {:ok, rec} <- Jason.decode(body),
             updated <- update_fun.(rec),
             {:ok, _} <- put_record_bytes(key, updated, if_match: etag) do
          {:ok, updated}
        else
          {:error, :precondition_failed} -> upsert_record(key, new_rec, update_fun, attempts - 1)
          {:error, reason} -> {:error, reason}
        end

      {:error, :not_found} ->
        case put_new(key, new_rec) do
          {:error, :exists} -> upsert_record(key, new_rec, update_fun, attempts - 1)
          other -> other
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def update_record(key, fun, attempts \\ 5),
    do: update_record_checked(key, fn record -> {:ok, fun.(record)} end, attempts)

  # The callback checks its expected field again after an ETag conflict.
  # This keeps unrelated Group writes while rejecting stale routing editors.
  def update_record_checked(key, fun, attempts \\ 5)
  def update_record_checked(_key, _fun, 0), do: {:error, :precondition_failed}

  def update_record_checked(key, fun, attempts) do
    with {:ok, %{body: body, etag: etag}} <- S3.get(key),
         {:ok, rec} <- Jason.decode(body),
         {:ok, updated} <- fun.(rec),
         {:ok, _} <- put_record_bytes(key, updated, if_match: etag) do
      {:ok, updated}
    else
      {:error, :precondition_failed} -> update_record_checked(key, fun, attempts - 1)
      {:error, _} = error -> error
    end
  end

  def delete_record(key) do
    case S3.head(key) do
      {:ok, %{etag: etag}} ->
        SalixStore.ReadScope.invalidate({:record, key})
        S3.delete(key, if_match: etag)

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def trim(nil), do: ""
  def trim(value) when is_binary(value), do: String.trim(value)
  def trim(value), do: value |> to_string() |> String.trim()

  def put_optional(map, _key, nil), do: map
  def put_optional(map, key, value), do: Map.put(map, key, value)

  def blank?(nil), do: true
  def blank?(""), do: true
  def blank?(_), do: false

  def present?(value) when is_binary(value), do: String.trim(value) != ""
  def present?(value), do: not is_nil(value)

  def random_id, do: SystemsRuntime.Proc.random_bytes(16) |> Base.encode16(case: :lower)
  def now, do: SystemsClock.system_time(:second)
end
