defmodule SalixAgent.InternalSessionFormat3Legacy do
  @moduledoc """
  Pure format-1 normalization for historical backup verification.

  The verified kernel preserves records and remaps their owned seq references.
  This module does not write a Session or publish archive objects.
  """
  alias SalixAgent.InternalSession
  require SalixAgent.InternalSession

  @doc """
  Migrates a format-1 `InternalSession` handle to format 3 via the verified kernel.
  """
  @spec normalize(InternalSession.t()) :: {:ok, InternalSession.t()} | {:error, term()}
  def normalize(session) when InternalSession.is_session(session),
    do: InternalSession.prepare_write(session)
end
