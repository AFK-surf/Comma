defmodule CommaWeb.TrustedPrincipal do
  @moduledoc """
  The person a Comma tool call acts for, read from the activation's
  server-sealed `trusted_origin`.

  Delegates to `SalixAgent.Principal` as the single authority for decoding
  principals and evaluating `human_authored?/1`.
  """

  alias SalixAgent.Principal

  @type t :: Principal.t()

  @doc "The principal a sealed `trusted_origin` names, or `nil`."
  @spec from_origin(term()) :: t() | nil
  defdelegate from_origin(trusted_origin), to: Principal

  @doc """
  True when the delivery itself says a person authored it: the sealed
  integrity class is `command`, or, with no sealed block, the actor type it
  came in with is a user. Anything else is not a person.
  """
  @spec human_authored?(term()) :: boolean()
  defdelegate human_authored?(trusted_origin), to: Principal

  @doc "Decodes the wire form of a principal."
  @spec decode(term()) :: {:ok, t()} | :error
  defdelegate decode(value), to: Principal
end
