defmodule Comma.OauthIdp do
  @moduledoc """
  Shared primitives for the Comma OAuth/OIDC identity provider
  (docs/identity-security.md).

  Owns the two provider-level facts the adapters share:

    * the global id_token signing-key set (decision D3, revised
      2026-08-25): key pairs live in the shared
      `comma_oauth_signing_keys` table — exactly one `signing` row, at
      most one `pending` row (pre-published, not yet signing), and
      `verify_only` rows inside their verification window — with the
      private half encrypted at rest under the deployment KEK. See
      `Comma.OauthIdp.SigningKeys` for the timed two-step rotation
      protocol and why its waits are enforced by data;
    * the at-rest hashing scheme for opaque credentials (decision D4);
    * the issuer an in-flight request and its code are bound to.
  """

  alias Comma.OauthIdp.SigningKeys

  @hash_prefix "sha256:"

  @doc """
  Returns the active signer as `{pem, kid}`. Raises when no signing key
  is provisioned or the KEK is missing — a misconfigured deployment
  fails closed rather than degrading into "client not found" errors
  downstream. The key is provider infrastructure, not client data: it
  is injected into every `Boruta.Oauth.Client` by `Comma.OauthIdp.Clients`
  at read time.
  """
  @spec signing_key!() :: {pem :: String.t(), kid :: String.t()}
  defdelegate signing_key!, to: SigningKeys

  @doc """
  Returns the JWKS entries for the provider: every key's public half,
  the signing key first. All pods read the same table, so every pod
  publishes an identical set at every instant.
  """
  @spec public_jwks!() :: [%JOSE.JWK{}]
  defdelegate public_jwks!, to: SigningKeys

  @doc """
  Hashes an opaque credential (access token or authorization code) for
  storage. The prefix makes hashed values self-describing in the
  database and impossible to confuse with a plaintext credential.
  """
  @spec hash_token(String.t()) :: String.t()
  def hash_token(value) when is_binary(value) do
    @hash_prefix <> Base.encode16(:crypto.hash(:sha256, value), case: :lower)
  end

  @doc """
  The primary issuer: the one Boruta stamps into every id_token
  (`config :boruta, Boruta.Oauth, issuer:`). Stored request and code rows
  whose `issuer` is `NULL` predate issuer binding and belong to it.
  """
  @spec primary_issuer() :: String.t()
  def primary_issuer, do: Boruta.Config.issuer()

  @request_issuer_key {__MODULE__, :request_issuer}

  @doc """
  Runs `fun` with `issuer` as the issuer of the current HTTP request, for
  the Boruta adapters this process calls synchronously
  (`Comma.OauthIdp.HashedCodes`): a code is bound to the issuer that
  issued it and is redeemable only there. The binding is local to this
  process and is removed when `fun` returns or raises.
  """
  @spec with_request_issuer(String.t(), (-> result)) :: result when result: term()
  def with_request_issuer(issuer, fun) when is_binary(issuer) and is_function(fun, 0) do
    previous = Process.put(@request_issuer_key, issuer)

    try do
      fun.()
    after
      if previous == nil,
        do: Process.delete(@request_issuer_key),
        else: Process.put(@request_issuer_key, previous)
    end
  end

  @doc """
  The issuer of the current request (`with_request_issuer/2`), else the
  primary issuer.
  """
  @spec request_issuer() :: String.t()
  def request_issuer, do: Process.get(@request_issuer_key) || primary_issuer()

  @doc "The issuer a stored row belongs to: `NULL` is the primary issuer."
  @spec stored_issuer(String.t() | nil) :: String.t()
  def stored_issuer(issuer) when is_binary(issuer), do: issuer
  def stored_issuer(nil), do: primary_issuer()

  @doc "True when a stored value is already in the hashed-at-rest form."
  @spec hashed?(String.t()) :: boolean()
  def hashed?(@hash_prefix <> _rest), do: true
  def hashed?(_value), do: false
end
