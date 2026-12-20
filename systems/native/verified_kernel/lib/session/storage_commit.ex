defmodule SalixVerifiedKernel.Session.StorageCommit do
  @moduledoc false

  alias SalixVerifiedKernel.Session.{Effect, Lifecycle, StorageAddress}

  def prepare(state, {key, base}) do
    if not StorageAddress.agrees?(state, key) do
      Effect.fail(:session_key_mismatch)
    else
      snapshot = Lifecycle.persistable(state)
      bytes = :erlang.term_to_binary({:comma_internal_session, 3, snapshot}, minor_version: 2)
      {:cas, key, bytes, base}
    end
  end

  def prepare(_state, _args), do: Effect.fail(:invalid_term)

  def finish(_state, {:ok, etag, _outcome}), do: {:ok, etag}
  def finish(_state, {:error, :settlement_indeterminate}), do: {:error, :commit_indeterminate}
  def finish(_state, {:error, reason}), do: {:error, reason}
  def finish(_state, _result), do: Effect.fail(:invalid_observation)

  def resident(current, operation, args) do
    case {operation, current} do
      {:start, state} when not is_nil(state) ->
        case Effect.run([], fn -> prepare(state, args) end) do
          {:ok, request} -> {{:storage_commit_pending, state}, request}
          {:raised, reason} -> {nil, {:error, reason}}
          _ -> {nil, {:error, :invalid_term}}
        end

      {:resume, {:storage_commit_pending, state}} ->
        case Effect.run([], fn -> finish(state, args) end) do
          {:ok, result} -> {state, result}
          _ -> {nil, {:error, :invalid_observation}}
        end

      _ ->
        {nil, {:error, :invalid_term}}
    end
  end
end
