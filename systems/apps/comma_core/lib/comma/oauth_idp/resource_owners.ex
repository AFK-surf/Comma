defmodule Comma.OauthIdp.ResourceOwners do
  @moduledoc """
  `Boruta.Oauth.ResourceOwners` backed by `comma_users`.

  The OIDC subject (`sub`) is the stable public `comma_users.id` (`usr_*`),
  per decision D6 of docs/identity-security.md. Only `active` users
  resolve; a disabled account fails closed on every lookup, and so does a
  restricted email (`Comma.Auth.EmailRestriction`), so its codes, tokens
  and refreshes stop working too.

  Comma is passwordless, so `check_password/2` always fails: the resource
  owner password grant stays disabled on every client, and the authorize
  flow receives an already-authenticated resource owner resolved from
  the existing Comma session.
  """

  @behaviour Boruta.Oauth.ResourceOwners

  alias Boruta.Oauth.ResourceOwner
  alias Comma.Accounts
  alias Comma.Accounts.{Repository, User}

  @impl Boruta.Oauth.ResourceOwners
  def get_by(sub: sub), do: Repository.get_user(sub) |> resolve()

  def get_by(username: email), do: Repository.get_user_by_email(email) |> resolve()

  defp resolve({:ok, %User{status: "active", deletion_scheduled_at: nil} = user}) do
    if Comma.Auth.EmailRestriction.restricted?(user.email),
      do: {:error, "User not found."},
      else: {:ok, to_resource_owner(Accounts.public_user(user))}
  end

  defp resolve(_lookup), do: {:error, "User not found."}

  @impl Boruta.Oauth.ResourceOwners
  def check_password(_resource_owner, _password) do
    {:error, "Comma is passwordless; the password grant is not supported."}
  end

  @impl Boruta.Oauth.ResourceOwners
  def authorized_scopes(%ResourceOwner{}), do: []

  @impl Boruta.Oauth.ResourceOwners
  def claims(%ResourceOwner{sub: sub}, scope) do
    # The claim set follows the token's granted scope, so a token can
    # never unlock more identity data than its scope admits — even if
    # the authorize endpoint's fixed-scope rule changes later.
    case Repository.get_user(sub) do
      {:ok, %User{} = user} ->
        granted = String.split(scope || "", " ", trim: true)

        %{}
        |> put_scope_claims("email" in granted, %{
          "email" => user.email,
          "email_verified" => email_verified?(user)
        })
        |> put_scope_claims("profile" in granted, %{"name" => user.name})

      _ ->
        %{}
    end
  end

  # Only a registered account proves its mailbox at sign-in. An account
  # with a review login code signs in with a fixed operator-set code
  # instead, so its address is not proven to belong to the person.
  defp email_verified?(%User{kind: "registered", review_login_code_hash: nil}), do: true
  defp email_verified?(%User{}), do: false

  defp put_scope_claims(claims, true, additions), do: Map.merge(claims, additions)
  defp put_scope_claims(claims, false, _additions), do: claims

  @doc "Builds the Boruta resource owner for an already-authenticated Comma user."
  @spec to_resource_owner(map()) :: ResourceOwner.t()
  def to_resource_owner(user) do
    %ResourceOwner{sub: user["id"], username: user["email"]}
  end
end
