defmodule CommaWeb.OauthIdpIssuer do
  @moduledoc """
  The issuer origin of an OAuth IdP request (docs/identity-security.md,
  "Issuers").

  The IdP has one primary issuer (`comma.web.oauth_idp.issuer`, the one
  Boruta stamps into id_tokens) and an optional allowlist of additional
  issuers (`comma.web.oauth_idp.additional_issuers`). A request's issuer is
  its own origin (`CommaWeb.StationOrigin.request_origin/1`, host in lower
  case) when that origin is in the allowlist, else the primary issuer. A
  request never sets an issuer outside the configured list.

  The primary issuer keeps its configured login and brand. An additional
  issuer always serves the hosted login page on its own origin and shows
  the `comma.web.oauth_idp.brand_name` brand, `AFK` when none is set.
  """

  @doc "The primary issuer."
  @spec primary() :: String.t()
  def primary do
    case Comma.OauthIdp.primary_issuer() do
      issuer when is_binary(issuer) and issuer != "" and issuer != "boruta" ->
        issuer

      _missing_or_default ->
        raise "config :boruta, Boruta.Oauth, issuer: must be set to the public API origin"
    end
  end

  @doc "The configured additional issuers."
  @spec additional() :: [String.t()]
  def additional do
    case SystemsRuntime.get_env(:comma_web, :oauth_idp_additional_issuers, []) do
      issuers when is_list(issuers) -> issuers
      _invalid -> []
    end
  end

  @doc "The issuer of `conn`: its own origin when allowlisted, else the primary issuer."
  @spec for_conn(Plug.Conn.t()) :: String.t()
  def for_conn(%Plug.Conn{} = conn) do
    primary = primary()

    case CommaWeb.StationOrigin.request_origin(conn) do
      origin when is_binary(origin) ->
        origin = String.downcase(origin)
        if origin in additional(), do: origin, else: primary

      nil ->
        primary
    end
  end

  @doc "True when `issuer` is the primary issuer."
  @spec primary?(String.t()) :: boolean()
  def primary?(issuer), do: issuer == primary()

  @doc """
  True when `issuer` serves the hosted login page: always for an additional
  issuer, by `comma.web.oauth_idp.hosted_login` for the primary issuer.
  """
  @spec hosted_login?(String.t()) :: boolean()
  def hosted_login?(issuer) do
    if primary?(issuer),
      do: SystemsRuntime.get_env(:comma_web, :oauth_idp_hosted_login, false) == true,
      else: true
  end

  @doc "The product name the IdP pages of `issuer` show."
  @spec brand_name(String.t()) :: String.t()
  def brand_name(issuer) do
    key = if primary?(issuer), do: :oauth_idp_brand_name, else: :oauth_idp_additional_brand_name
    default = if primary?(issuer), do: "Comma", else: "AFK"

    case SystemsRuntime.get_env(:comma_web, key) do
      name when is_binary(name) and name != "" -> name
      _default -> default
    end
  end
end
