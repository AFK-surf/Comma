defmodule Comma.OauthIdp.AuthorizeRequestsTest do
  use SystemsClock.Case, async: false

  import Ecto.Query

  alias Comma.OauthIdp.AuthorizeRequests
  alias Comma.OauthIdp.AuthorizeRequests.Request
  alias Comma.Repo

  @issuer "https://comma.test"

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
      code_challenge_method: "S256",
      issuer: @issuer
    }
  end

  test "consume is single-use and user-bound", %{user: user} do
    request = AuthorizeRequests.create!(attrs(user))

    assert :error == AuthorizeRequests.consume(request.id, "usr_someone_else", @issuer)
    assert {:ok, _consumed} = AuthorizeRequests.consume(request.id, user["id"], @issuer)
    assert :error == AuthorizeRequests.consume(request.id, user["id"], @issuer)
  end

  test "delete_for_user removes only that user's authorize requests", %{user: user} do
    {:ok, other} = Comma.Accounts.get_or_create_user_by_email("idp-ar-other@example.com")
    mine = AuthorizeRequests.create!(attrs(user))
    theirs = AuthorizeRequests.create!(attrs(other))

    assert :ok = AuthorizeRequests.delete_for_user(user["id"], repo: Repo)
    refute Repo.get(Request, mine.id)
    assert Repo.get(Request, theirs.id)
  end

  describe "interactive prompts" do
    defp stash!(user, prompt) do
      AuthorizeRequests.create!(%{attrs(user) | user_id: nil} |> Map.put(:prompt, prompt))
    end

    test "only login, select_account and consent are kept, in a fixed order", %{user: user} do
      assert stash!(user, "consent none login foo").prompt == "login consent"
      assert stash!(user, "select_account").prompt == "select_account"
      assert stash!(user, "none").prompt == nil
      assert stash!(user, nil).prompt == nil
    end

    test "a login prompt resumes only for the session that signed in", %{user: user} do
      request = stash!(user, "login")
      assert :error == AuthorizeRequests.consume_for_resume(request.id, "ses_old", @issuer)

      # An account choice does not satisfy a login prompt.
      assert :ok ==
               AuthorizeRequests.mark_authenticated(
                 request.id,
                 "ses_old",
                 "select_account",
                 @issuer
               )

      assert :error == AuthorizeRequests.consume_for_resume(request.id, "ses_old", @issuer)

      assert :ok == AuthorizeRequests.mark_authenticated(request.id, "ses_new", "login", @issuer)
      assert :error == AuthorizeRequests.consume_for_resume(request.id, "ses_old", @issuer)

      assert {:ok, _consumed} =
               AuthorizeRequests.consume_for_resume(request.id, "ses_new", @issuer)

      assert :error == AuthorizeRequests.consume_for_resume(request.id, "ses_new", @issuer)

      # A consumed request records no later login, so a late session is revoked.
      assert :error ==
               AuthorizeRequests.mark_authenticated(request.id, "ses_late", "login", @issuer)
    end

    test "select_account accepts the chosen or a newly signed-in session", %{user: user} do
      chosen = stash!(user, "select_account")

      assert :ok ==
               AuthorizeRequests.mark_authenticated(chosen.id, "ses_a", "select_account", @issuer)

      assert :error == AuthorizeRequests.consume_for_resume(chosen.id, "ses_b", @issuer)
      assert {:ok, _consumed} = AuthorizeRequests.consume_for_resume(chosen.id, "ses_a", @issuer)

      relogged = stash!(user, "select_account consent")
      assert :ok == AuthorizeRequests.mark_authenticated(relogged.id, "ses_c", "login", @issuer)
      assert {:ok, consumed} = AuthorizeRequests.consume_for_resume(relogged.id, "ses_c", @issuer)
      assert consumed.prompt == "select_account consent"
    end

    test "a recorded session binds the handle even without an interactive prompt", %{user: user} do
      request = stash!(user, nil)
      assert :ok == AuthorizeRequests.mark_authenticated(request.id, "ses_a", "login", @issuer)
      assert :error == AuthorizeRequests.consume_for_resume(request.id, "ses_b", @issuer)
      assert {:ok, _consumed} = AuthorizeRequests.consume_for_resume(request.id, "ses_a", @issuer)
    end

    test "other logged-out requests resume for any session, user-bound ones never", %{user: user} do
      plain = stash!(user, nil)
      assert {:ok, _consumed} = AuthorizeRequests.consume_for_resume(plain.id, "ses_any", @issuer)

      bound = AuthorizeRequests.create!(attrs(user))
      assert :error == AuthorizeRequests.mark_authenticated(bound.id, "ses_any", "login", @issuer)
      assert :error == AuthorizeRequests.consume_for_resume(bound.id, "ses_any", @issuer)
    end
  end

  describe "issuer binding" do
    test "a handle is used only at the issuer it was stored at; NULL is the primary issuer",
         %{user: user} do
      afk = "https://auth.afk.test"
      at_afk = AuthorizeRequests.create!(%{attrs(user) | user_id: nil, issuer: afk})

      assert :error == AuthorizeRequests.fetch_anonymous(at_afk.id, @issuer)
      assert :error == AuthorizeRequests.mark_authenticated(at_afk.id, "ses_a", "login", @issuer)
      assert :error == AuthorizeRequests.consume_for_resume(at_afk.id, "ses_a", @issuer)
      assert {:ok, _request} = AuthorizeRequests.fetch_anonymous(at_afk.id, afk)
      assert {:ok, _consumed} = AuthorizeRequests.consume_for_resume(at_afk.id, "ses_a", afk)

      legacy = AuthorizeRequests.create!(%{attrs(user) | issuer: nil})
      assert :error == AuthorizeRequests.consume(legacy.id, user["id"], afk)
      assert {:ok, _consumed} = AuthorizeRequests.consume(legacy.id, user["id"], @issuer)
    end
  end
end
