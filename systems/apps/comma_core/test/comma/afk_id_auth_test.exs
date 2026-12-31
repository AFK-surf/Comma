defmodule Comma.AfkIdAuthTest do
  use Comma.DataCase, async: false

  @moduletag database_isolation: "SERIALIZABLE"

  alias Comma.{Accounts, AfkIdAuth, AfkIdTestKeys}
  alias Comma.Accounts.{AuthSession, Identity, User}
  alias Comma.AfkIdAuth.JWKS

  @issuer "https://auth.afk.surf"
  @client_id "monoid-link-web"
  @redirect_uri "https://monoid.link/auth/callback"
  @verifier "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"

  setup_all do
    key1 = AfkIdTestKeys.generate_key("afk-k1")
    key2 = AfkIdTestKeys.generate_key("afk-k2")
    attacker = AfkIdTestKeys.generate_key("afk-k1")

    %{
      key1: key1,
      key2: key2,
      attacker: attacker
    }
  end

  setup %{key1: key1} do
    previous_afk = SystemsRuntime.get_env(:comma_core, :afk_id_auth)
    previous_auth = SystemsRuntime.get_env(:comma_core, :auth)

    {:ok, _pid} =
      start_supervised({JWKS, name: JWKS})

    jwks_calls = start_supervised!({Agent, fn -> 0 end}, id: :jwks_calls)
    jwks_keys = start_supervised!({Agent, fn -> [jwk(key1)] end}, id: :jwks_keys)
    jwks_status = start_supervised!({Agent, fn -> 200 end}, id: :jwks_status)
    token_reply = start_supervised!({Agent, fn -> %{} end}, id: :token_reply)
    last_form = start_supervised!({Agent, fn -> nil end}, id: :last_form)

    http_client = fn
      :get, "https://auth.afk.surf/.well-known/jwks.json", _opts ->
        Agent.update(jwks_calls, &(&1 + 1))

        case Agent.get(jwks_status, & &1) do
          200 ->
            keys = Agent.get(jwks_keys, & &1)
            {:ok, %{status: 200, body: Jason.encode!(%{"keys" => keys})}}

          status ->
            {:ok, %{status: status, body: ""}}
        end

      :post, "https://auth.afk.surf/oauth2/token", opts ->
        Agent.update(last_form, fn _ -> Keyword.fetch!(opts, :form) end)
        reply = Agent.get(token_reply, & &1)
        reply

      method, url, _opts ->
        {:error, {:unexpected_request, method, url}}
    end

    SystemsRuntime.put_env(
      :comma_core,
      :afk_id_auth,
      Keyword.merge(
        [
          issuer: @issuer <> "/",
          client_ids: [@client_id, "comma-web"],
          http_client: http_client
        ],
        AfkIdTestKeys.verifier_opts()
      )
    )

    on_exit(fn ->
      if previous_afk,
        do: SystemsRuntime.put_env(:comma_core, :afk_id_auth, previous_afk),
        else: SystemsRuntime.delete_env(:comma_core, :afk_id_auth)

      if previous_auth,
        do: SystemsRuntime.put_env(:comma_core, :auth, previous_auth),
        else: SystemsRuntime.delete_env(:comma_core, :auth)
    end)

    %{
      jwks_calls: jwks_calls,
      jwks_keys: jwks_keys,
      jwks_status: jwks_status,
      token_reply: token_reply,
      last_form: last_form
    }
  end

  test "valid id_token creates new user with signup credit eligibility, workspace bootstrap, and afk_id session",
       ctx do
    email = unique_email("new-id")
    nonce = "nonce-12345"
    id_token = sign_jwt(ctx.key1, id_claims(email, %{"nonce" => nonce, "name" => "Ada"}))
    set_token_response(ctx.token_reply, %{"id_token" => id_token})

    assert {:ok, result} =
             AfkIdAuth.complete(%{
               "code" => "auth-code-1",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id,
               "nonce" => nonce,
               "client_kind" => "web",
               "client_platform" => "macos"
             })

    assert is_binary(result["token"])
    assert result["user"]["email"] == email
    assert result["user"]["name"] == "Ada"
    assert %{"status" => status, "workspace" => workspace} = result["workspace_bootstrap"]
    assert status in ["ready", "provisioning"]
    assert workspace["owner_user_id"] == result["user"]["id"]

    user = Repo.get!(User, result["user"]["id"])
    assert user.signup_credit_eligible

    stored_session = Repo.get!(AuthSession, result["session_id"])
    assert stored_session.auth_method == "afk_id"
    assert stored_session.client_kind == "web"
    identity = Repo.get!(Identity, stored_session.login_identity_id)
    assert identity.provider == "afk_id"
    assert identity.issuer == @issuer
    assert identity.email_verified == true

    form = Map.new(Agent.get(ctx.last_form, & &1))
    assert form["grant_type"] == "authorization_code"
    assert form["client_id"] == @client_id
    assert form["code_verifier"] == @verifier
    refute Map.has_key?(form, "resource")

    assert {:ok, _user, _session} = Accounts.validate_session(result["token"])
  end

  test "existing same-email Comma user auto-links afk_id without duplication and repeat login is idempotent",
       ctx do
    email = unique_email("existing")
    {:ok, existing_user} = Accounts.create_user(%{"email" => email, "name" => "Original"})

    id_token = sign_jwt(ctx.key1, id_claims(email, %{"sub" => "afk-sub-link-1"}))
    set_token_response(ctx.token_reply, %{"id_token" => id_token})

    assert {:ok, first} =
             AfkIdAuth.complete(%{
               "code" => "code-1",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })

    assert first["user"]["id"] == existing_user["id"]

    assert Repo.aggregate(from(u in User, where: u.email == ^email), :count, :id) == 1

    first_identity =
      Repo.get_by!(Identity, provider: "afk_id", issuer: @issuer, subject: "afk-sub-link-1")

    assert first_identity.user_id == existing_user["id"]

    # Repeat sign-in reuses the exact same user and identity
    updated_email = unique_email("renamed")
    id_token2 = sign_jwt(ctx.key1, id_claims(updated_email, %{"sub" => "afk-sub-link-1"}))
    set_token_response(ctx.token_reply, %{"id_token" => id_token2})

    assert {:ok, second} =
             AfkIdAuth.complete(%{
               "code" => "code-2",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })

    assert second["user"]["id"] == existing_user["id"]
    refreshed = Repo.get!(Identity, first_identity.id)
    assert refreshed.email_snapshot == updated_email

    assert Repo.aggregate(
             from(i in Identity, where: i.user_id == ^existing_user["id"]),
             :count,
             :id
           ) == 1

    # Different AFK ID subject for the same user email is rejected with provider_already_linked
    other_sub_token = sign_jwt(ctx.key1, id_claims(email, %{"sub" => "afk-sub-other"}))
    set_token_response(ctx.token_reply, %{"id_token" => other_sub_token})

    assert {:error, :provider_already_linked} =
             AfkIdAuth.complete(%{
               "code" => "code-3",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })
  end

  test "disabled user and disabled identity return :disabled", ctx do
    email = unique_email("disabled")
    {:ok, user} = Accounts.create_user(%{"email" => email})
    Repo.get!(User, user["id"]) |> Ecto.Changeset.change(status: "disabled") |> Repo.update!()

    set_token_response(ctx.token_reply, %{"id_token" => sign_jwt(ctx.key1, id_claims(email))})

    assert {:error, :disabled} =
             AfkIdAuth.complete(%{
               "code" => "code-disabled",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })

    # Re-enable user, link identity, then disable identity
    Repo.get!(User, user["id"]) |> Ecto.Changeset.change(status: "active") |> Repo.update!()

    assert {:ok, _} =
             AfkIdAuth.complete(%{
               "code" => "code-re-enable",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })

    Repo.get_by!(Identity, user_id: user["id"], provider: "afk_id")
    |> Ecto.Changeset.change(disabled_at: SystemsClock.utc_now())
    |> Repo.update!()

    assert {:error, :disabled} =
             AfkIdAuth.complete(%{
               "code" => "code-disabled-identity",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })
  end

  test "respects auto_create_users: false", ctx do
    SystemsRuntime.put_env(:comma_core, :auth, auto_create_users: false)
    email = unique_email("signup-blocked")
    set_token_response(ctx.token_reply, %{"id_token" => sign_jwt(ctx.key1, id_claims(email))})

    assert {:error, :signup_disabled} =
             AfkIdAuth.complete(%{
               "code" => "code-no-signup",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })
  end

  test "surfaces provisioning workspace_bootstrap without failing sign-in", ctx do
    email = unique_email("provisioning-ws")
    {:ok, user} = Accounts.create_user(%{"email" => email})
    assert {:ok, %{"status" => "provisioning"}} = Comma.Workspaces.create_for_user(user["id"])

    set_token_response(ctx.token_reply, %{"id_token" => sign_jwt(ctx.key1, id_claims(email))})

    assert {:ok, result} =
             AfkIdAuth.complete(%{
               "code" => "code-prov",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })

    assert is_binary(result["token"])
    assert result["workspace_bootstrap"]["status"] == "provisioning"
  end

  test "returns :workspace_unavailable without issuing a session on hard bootstrap failure",
       ctx do
    email = unique_email("failed-ws")
    {:ok, user} = Accounts.create_user(%{"email" => email})
    assert {:ok, ws} = Comma.Workspaces.create_for_user(user["id"])

    Repo.get!(Comma.Data.Workspace, ws["id"])
    |> Ecto.Changeset.change(status: "provisioning_failed")
    |> Repo.update!()

    set_token_response(ctx.token_reply, %{"id_token" => sign_jwt(ctx.key1, id_claims(email))})

    assert {:error, :workspace_unavailable} =
             AfkIdAuth.complete(%{
               "code" => "code-ws-fail",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => @client_id
             })

    assert Repo.aggregate(
             from(s in AuthSession, where: s.user_id == ^user["id"]),
             :count,
             :id
           ) == 0
  end

  test "fresh cache unknown kid refresh failure keeps returning :afk_id_provider_unavailable during cooldown",
       ctx do
    email = unique_email("jwks-fail-cooldown")
    config = verify_config(ctx)

    # Warm fresh cache with key1
    tok1 = sign_jwt(ctx.key1, id_claims(email))
    assert {:ok, _claims} = AfkIdAuth.verify_token(tok1, config)
    assert Agent.get(ctx.jwks_calls, & &1) == 1

    # JWKS fails on unknown kid refresh
    Agent.update(ctx.jwks_status, fn _ -> 500 end)
    tok2 = sign_jwt(ctx.key2, id_claims(email))
    assert {:error, :afk_id_provider_unavailable} = AfkIdAuth.verify_token(tok2, config)
    assert Agent.get(ctx.jwks_calls, & &1) == 2

    # Repeat miss within cooldown still returns :afk_id_provider_unavailable without refetching
    assert {:error, :afk_id_provider_unavailable} = AfkIdAuth.verify_token(tok2, config)
    assert Agent.get(ctx.jwks_calls, & &1) == 2

    # Known key in fresh cache still succeeds
    assert {:ok, _claims} = AfkIdAuth.verify_token(tok1, config)
  end

  test "unknown kid triggers exactly one JWKS refresh and succeeds on key rotation", ctx do
    email = unique_email("rotate")
    config = verify_config(ctx)

    # First token warms cache with key1
    tok1 = sign_jwt(ctx.key1, id_claims(email))
    assert {:ok, _claims} = AfkIdAuth.verify_token(tok1, config)
    assert Agent.get(ctx.jwks_calls, & &1) == 1

    # Rotate JWKS to include key2; first token with kid2 triggers 1 refresh and passes
    Agent.update(ctx.jwks_keys, fn keys -> [jwk(ctx.key2) | keys] end)
    tok2 = sign_jwt(ctx.key2, id_claims(email))
    assert {:ok, _claims} = AfkIdAuth.verify_token(tok2, config)
    assert Agent.get(ctx.jwks_calls, & &1) == 2

    # Subsequent unknown kid within cooldown does NOT trigger another refresh
    bogus = sign_jwt(%{ctx.key2 | kid: "missing-kid"}, id_claims(email))
    assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(bogus, config)
    assert Agent.get(ctx.jwks_calls, & &1) == 2
  end

  test "rejects invalid alg, forbidden headers, duplicate JSON keys, bad base64url, bad signature, and wrong key",
       ctx do
    email = unique_email("bad-jws")
    config = verify_config(ctx)

    # Wrong algorithms
    for alg <- ["RS256", "ES256", "none", "HS256", "EdDSA"] do
      tok = sign_jwt(ctx.key1, id_claims(email), %{"alg" => alg})
      assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(tok, config), alg
    end

    # Forbidden headers
    for forbidden <- ["crit", "jwk", "jku", "x5c", "x5u"] do
      tok = sign_jwt(ctx.key1, id_claims(email), %{forbidden => "evil"})
      assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(tok, config), forbidden
    end

    # Reject non-OIDC/unknown typ values including afk-identity+jwt
    for bad_typ <- ["afk-identity+jwt", "at+jwt", "JWS", "", nil] do
      tok_wrong_typ = sign_jwt(ctx.key1, id_claims(email), %{"typ" => bad_typ})

      assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(tok_wrong_typ, config),
             inspect(bad_typ)
    end

    # Wrong key (same kid)
    tok_attacker = sign_jwt(ctx.attacker, id_claims(email))
    assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(tok_attacker, config)

    # Tampered signature
    [h, p, s] = String.split(sign_jwt(ctx.key1, id_claims(email)), ".")

    tampered_sig =
      Base.url_encode64(flip_first_byte(Base.url_decode64!(s, padding: false)), padding: false)

    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token("#{h}.#{p}.#{tampered_sig}", config)

    # Padded base64url
    assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token("#{h}.#{p}.#{s}=", config)

    # Duplicate JSON key in payload
    dup_payload =
      Base.url_encode64(
        ~s({"iss":"#{@issuer}","sub":"s1","sub":"s2","aud":"#{@client_id}","exp":#{now() + 60},"iat":#{now()},"email":"#{email}","email_verified":true}),
        padding: false
      )

    dup_sig = AfkIdTestKeys.sign(ctx.key1, "#{h}.#{dup_payload}")
    dup_tok = "#{h}.#{dup_payload}.#{Base.url_encode64(dup_sig, padding: false)}"
    assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(dup_tok, config)

    # Invalid part count
    assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token("#{h}.#{p}", config)

    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token("#{h}.#{p}.#{s}.extra", config)
  end

  test "fails closed without raising when native ML-DSA-87 is unsupported or verifier hook is invalid",
       ctx do
    email = unique_email("fail-closed")
    config = verify_config(ctx)
    tok = sign_jwt(ctx.key1, id_claims(email))
    [h, p, s] = String.split(tok, ".")
    sig = Base.url_decode64!(s, padding: false)

    assert byte_size(ctx.key1.pub) == 2_592
    assert byte_size(sig) == 4_627
    assert AfkIdAuth.verify_mldsa87_with_support("#{h}.#{p}", sig, ctx.key1.pub, false) == false

    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token(tok, Keyword.put(config, :test_verifier, :invalid))

    if not AfkIdTestKeys.native_supported?() do
      assert {:error, :invalid_afk_id_token} =
               AfkIdAuth.verify_token(tok, Keyword.delete(config, :test_verifier))
    end
  end

  test "rejects invalid claims including unverified email, iss, aud, azp, nonce, exp, iat, nbf, sub",
       ctx do
    email = unique_email("bad-claims")
    config = verify_config(ctx)

    # email_verified must be strictly boolean true (blocks review_code)
    for bad_ev <- [false, "true", 1, nil] do
      tok = sign_jwt(ctx.key1, id_claims(email, %{"email_verified" => bad_ev}))
      assert {:error, :email_not_verified} = AfkIdAuth.verify_token(tok, config)
    end

    missing_ev = sign_jwt(ctx.key1, Map.delete(id_claims(email), "email_verified"))
    assert {:error, :email_not_verified} = AfkIdAuth.verify_token(missing_ev, config)

    # Wrong iss
    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token(
               sign_jwt(ctx.key1, id_claims(email, %{"iss" => "https://other.example"})),
               config
             )

    # Wrong aud
    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token(
               sign_jwt(ctx.key1, id_claims(email, %{"aud" => "other-client"})),
               config
             )

    # Multi-aud without azp rejected, with matching azp accepted
    multi_no_azp = sign_jwt(ctx.key1, id_claims(email, %{"aud" => [@client_id, "other"]}))
    assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(multi_no_azp, config)

    multi_bad_azp =
      sign_jwt(ctx.key1, id_claims(email, %{"aud" => [@client_id, "other"], "azp" => "other"}))

    assert {:error, :invalid_afk_id_token} = AfkIdAuth.verify_token(multi_bad_azp, config)

    multi_ok =
      sign_jwt(ctx.key1, id_claims(email, %{"aud" => [@client_id, "other"], "azp" => @client_id}))

    assert {:ok, _} = AfkIdAuth.verify_token(multi_ok, config)

    # Wrong nonce
    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token(
               sign_jwt(ctx.key1, id_claims(email, %{"nonce" => "wrong"})),
               Keyword.put(config, :nonce, "expected")
             )

    # Expired, future iat, excessive ttl, future nbf
    t = now()

    for bad_time <- [
          %{"exp" => t - 1, "iat" => t - 100},
          %{"exp" => t + 120, "iat" => t + 61},
          %{"exp" => t + 86_401, "iat" => t},
          %{"exp" => t + 3600, "iat" => t, "nbf" => t + 61},
          %{"exp" => "not-an-int", "iat" => t}
        ] do
      assert {:error, :invalid_afk_id_token} =
               AfkIdAuth.verify_token(sign_jwt(ctx.key1, id_claims(email, bad_time)), config)
    end

    # Control char / oversized sub
    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token(
               sign_jwt(ctx.key1, id_claims(email, %{"sub" => "bad\nsub"})),
               config
             )

    assert {:error, :invalid_afk_id_token} =
             AfkIdAuth.verify_token(
               sign_jwt(ctx.key1, id_claims(email, %{"sub" => String.duplicate("a", 257)})),
               config
             )
  end

  test "rejects disallowed client_id and invalid redirect_uri", _ctx do
    assert {:error, :invalid_afk_id_request} =
             AfkIdAuth.complete(%{
               "code" => "c",
               "code_verifier" => @verifier,
               "redirect_uri" => @redirect_uri,
               "client_id" => "unknown-client"
             })

    assert {:error, :invalid_afk_id_request} =
             AfkIdAuth.complete(%{
               "code" => "c",
               "code_verifier" => @verifier,
               "redirect_uri" => "http://evil.example/cb",
               "client_id" => @client_id
             })
  end

  defp verify_config(_ctx) do
    Keyword.merge(
      SystemsRuntime.get_env(:comma_core, :afk_id_auth, []),
      client_id: @client_id,
      now: now()
    )
  end

  defp id_claims(email, overrides \\ %{}) do
    t = now()

    Map.merge(
      %{
        "iss" => @issuer,
        "sub" => "afk-sub-#{SystemsRuntime.Proc.unique_integer([:positive])}",
        "aud" => @client_id,
        "exp" => t + 3600,
        "iat" => t,
        "email" => email,
        "email_verified" => true
      },
      overrides
    )
  end

  defp sign_jwt(key, claims, header_overrides \\ %{}) do
    header =
      Map.merge(
        %{"alg" => "ML-DSA-87", "kid" => key.kid, "typ" => "JWT"},
        header_overrides
      )

    h = Base.url_encode64(Jason.encode!(header), padding: false)
    p = Base.url_encode64(Jason.encode!(claims), padding: false)
    sig = AfkIdTestKeys.sign(key, "#{h}.#{p}")
    s = Base.url_encode64(sig, padding: false)
    "#{h}.#{p}.#{s}"
  end

  defp jwk(key) do
    %{
      "kty" => "AKP",
      "alg" => "ML-DSA-87",
      "use" => "sig",
      "kid" => key.kid,
      "pub" => Base.url_encode64(key.pub, padding: false)
    }
  end

  defp set_token_response(agent, body) when is_map(body) do
    Agent.update(agent, fn _ -> {:ok, %{status: 200, body: Jason.encode!(body)}} end)
  end

  defp flip_first_byte(<<byte, rest::binary>>), do: <<Bitwise.bxor(byte, 0xFF), rest::binary>>

  defp now, do: SystemsClock.system_time(:second)

  defp unique_email(prefix),
    do: "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
end
