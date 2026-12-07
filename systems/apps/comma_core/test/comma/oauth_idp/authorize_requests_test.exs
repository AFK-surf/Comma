defmodule Comma.OauthIdp.AuthorizeRequestsTest do
  use SystemsClock.Case, async: false

  import Ecto.Query

  alias Comma.OauthIdp.AuthorizeRequests
  alias Comma.OauthIdp.AuthorizeRequests.Request
  alias Comma.Repo

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, SystemsRuntime.Proc.self()})

    {:ok, user} = Comma.Accounts.get_or_create_user_by_email("idp-ar@example.com")
    %{user: user}
  end

  defp attrs(user) do
    %{
      user_id: user["id"],
      client_id: SystemsRuntime.Proc.uuid(),
      redirect_uri: "https://vibe.example.com/callback",
      scope: "openid email profile",
      state: "s",
      nonce: "n",
      code_challenge: "challenge",
      code_challenge_method: "S256"
    }
  end

  test "consume is single-use and user-bound", %{user: user} do
    request = AuthorizeRequests.create!(attrs(user))

    assert :error == AuthorizeRequests.consume(request.id, "usr_someone_else")
    assert {:ok, _consumed} = AuthorizeRequests.consume(request.id, user["id"])
    assert :error == AuthorizeRequests.consume(request.id, user["id"])
  end

  test "delete_for_user removes only that user's authorize requests", %{user: user} do
    {:ok, other} = Comma.Accounts.get_or_create_user_by_email("idp-ar-other@example.com")
    mine = AuthorizeRequests.create!(attrs(user))
    theirs = AuthorizeRequests.create!(attrs(other))

    assert :ok = AuthorizeRequests.delete_for_user(user["id"], repo: Repo)
    refute Repo.get(Request, mine.id)
    assert Repo.get(Request, theirs.id)
  end
end
