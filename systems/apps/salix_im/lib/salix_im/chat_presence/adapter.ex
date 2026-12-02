defmodule SalixIM.ChatPresence.Adapter do
  @moduledoc """
  One page of a provider's current, routable group memberships.

  Return a nil cursor only after a complete enumeration. Each row uses
  string keys: `chat_id`, `dedupe_key`, `dedupe_scope`, `observed_boundary`,
  `boundary_basis` and optional `name`.

  Use `provider:bot_id:chat_id` for bot-scoped keys. Coverage uses the
  provider and bot ID to bound overlap.
  """

  @type chat :: %{
          required(String.t()) => String.t() | nil
        }

  @callback fetch_page(connect :: map(), cursor :: String.t() | nil) ::
              {:ok, [chat()], String.t() | nil} | {:error, atom()}

  @callback prepare(connect :: map()) :: {:ok, term()} | {:error, atom()}
  @callback fetch_page(connect :: map(), cursor :: String.t() | nil, state :: term()) ::
              {:ok, [chat()], String.t() | nil, term()} | {:error, atom()}
  @optional_callbacks prepare: 1, fetch_page: 3
end
