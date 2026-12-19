defmodule BridgeForTeams.Auth.OIDC.HTTPTest do
  @moduledoc """
  Exercises the real OIDC HTTP impl's pure surfaces: PKCE/state generation in
  `authorize_url/2` and JWKS-based `verify_id_token/2`. Discovery/JWKS are served
  from `BridgeForTeams.Cache` (seeded directly) so no network is hit; the id_token
  is minted locally with a generated RSA key whose public half is the JWKS.
  """
  use SystemsClock.Case, async: false

  alias BridgeForTeams.Auth.OIDC.{HTTP, URLPolicy}
  alias BridgeForTeams.Cache

  @issuer "https://idp.example.test"
  @client_id "client-abc"

  setup_all do
    {jwk, pub} = rsa_keypair()
    {attacker, _} = rsa_keypair()
    {:ok, jwk: jwk, pub: pub, attacker: attacker}
  end

  setup do
    # The Cache GenServer is started by BridgeForTeams.Application; ensure it's up.
    case SystemsRuntime.Proc.whereis(Cache) do
      nil -> start_supervised!(Cache)
      _ -> :ok
    end

    Cache.delete({:oidc_discovery, @issuer})
    Cache.delete({:oidc_jwks, @issuer})
    :ok
  end

  defp seed_discovery do
    Cache.put({:oidc_discovery, @issuer}, %{
      "issuer" => @issuer,
      "authorization_endpoint" => @issuer <> "/authorize",
      "token_endpoint" => @issuer <> "/token",
      "jwks_uri" => @issuer <> "/jwks"
    })
  end

  defp rsa_keypair do
    jwk = JOSE.JWK.generate_key({:rsa, 2048})
    {_, pub_map} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    {jwk, Map.put(pub_map, "kid", "test-kid")}
  end

  defp sign(jwk, claims) do
    jws = %{"alg" => "RS256", "kid" => "test-kid"}
    {_, compact} = JOSE.JWT.sign(jwk, jws, claims) |> JOSE.JWS.compact()
    compact
  end

  test "authorize_url builds an auth-code + PKCE request with state and verifier" do
    seed_discovery()

    sso = %{issuer: @issuer, client_id: @client_id, redirect_uri: "https://app.test/cb"}
    assert {:ok, %{url: url, state: state, code_verifier: verifier}} = HTTP.authorize_url(sso, [])

    assert String.starts_with?(url, @issuer <> "/authorize?")
    assert String.contains?(url, "response_type=code")
    assert String.contains?(url, "code_challenge_method=S256")
    assert String.contains?(url, "client_id=" <> @client_id)
    assert String.contains?(url, "state=" <> state)
    # Verifier is high-entropy and not embedded in the URL (only the challenge is).
    assert byte_size(verifier) >= 43
    refute String.contains?(url, verifier)
  end

  test "verify_id_token accepts a correctly-signed token and returns claims", %{
    jwk: jwk,
    pub: pub
  } do
    seed_discovery()
    Cache.put({:oidc_jwks, @issuer}, [pub])

    now = SystemsClock.system_time(:second)

    id_token =
      sign(jwk, %{
        "iss" => @issuer,
        "aud" => @client_id,
        "sub" => "user-1",
        "email" => "a@example.test",
        "exp" => now + 3600
      })

    sso = %{issuer: @issuer, client_id: @client_id}
    assert {:ok, claims} = HTTP.verify_id_token(sso, id_token)
    assert claims["email"] == "a@example.test"
    assert claims["sub"] == "user-1"
  end

  test "verify_id_token rejects a token signed by a different key", %{
    pub: pub,
    attacker: attacker
  } do
    seed_discovery()
    Cache.put({:oidc_jwks, @issuer}, [pub])

    now = SystemsClock.system_time(:second)
    forged = sign(attacker, %{"iss" => @issuer, "aud" => @client_id, "exp" => now + 3600})

    sso = %{issuer: @issuer, client_id: @client_id}
    assert {:error, :signature_verification_failed} = HTTP.verify_id_token(sso, forged)
  end

  test "verify_id_token rejects issuer / audience / expiry mismatches", %{jwk: jwk, pub: pub} do
    seed_discovery()
    Cache.put({:oidc_jwks, @issuer}, [pub])
    now = SystemsClock.system_time(:second)
    sso = %{issuer: @issuer, client_id: @client_id}

    wrong_iss = sign(jwk, %{"iss" => "https://evil.test", "aud" => @client_id, "exp" => now + 60})
    assert {:error, :issuer_mismatch} = HTTP.verify_id_token(sso, wrong_iss)

    wrong_aud = sign(jwk, %{"iss" => @issuer, "aud" => "someone-else", "exp" => now + 60})
    assert {:error, :audience_mismatch} = HTTP.verify_id_token(sso, wrong_aud)

    expired = sign(jwk, %{"iss" => @issuer, "aud" => @client_id, "exp" => now - 3600})
    assert {:error, :token_expired} = HTTP.verify_id_token(sso, expired)
  end

  test "verify_id_token rejects missing iss, sub, exp, or blank client_id", %{jwk: jwk, pub: pub} do
    seed_discovery()
    Cache.put({:oidc_jwks, @issuer}, [pub])
    now = SystemsClock.system_time(:second)
    sso = %{issuer: @issuer, client_id: @client_id}

    no_iss = sign(jwk, %{"aud" => @client_id, "sub" => "u1", "exp" => now + 60})
    assert {:error, :issuer_mismatch} = HTTP.verify_id_token(sso, no_iss)

    no_sub = sign(jwk, %{"iss" => @issuer, "aud" => @client_id, "exp" => now + 60})
    assert {:error, :missing_subject} = HTTP.verify_id_token(sso, no_sub)

    no_exp = sign(jwk, %{"iss" => @issuer, "aud" => @client_id, "sub" => "u1"})
    assert {:error, :missing_exp} = HTTP.verify_id_token(sso, no_exp)

    valid_token =
      sign(jwk, %{"iss" => @issuer, "aud" => @client_id, "sub" => "u1", "exp" => now + 60})

    assert {:error, :audience_mismatch} =
             HTTP.verify_id_token(%{issuer: @issuer, client_id: ""}, valid_token)
  end

  describe "URLPolicy and SSRF defense" do
    defmodule FakeResolver do
      def getaddrs(host, family) do
        map = SystemsRuntime.get_env(:bridge_for_teams_core, :test_dns_map, %{})
        Map.get(map, {to_string(host), family}, {:error, :nxdomain})
      end
    end

    setup do
      prev_resolver = SystemsRuntime.get_env(:bridge_for_teams_core, :oidc_dns_resolver)
      prev_req = SystemsRuntime.get_env(:bridge_for_teams_core, :oidc_req_options)
      SystemsRuntime.put_env(:bridge_for_teams_core, :oidc_dns_resolver, FakeResolver)

      on_exit(fn ->
        if prev_resolver,
          do: SystemsRuntime.put_env(:bridge_for_teams_core, :oidc_dns_resolver, prev_resolver),
          else: SystemsRuntime.delete_env(:bridge_for_teams_core, :oidc_dns_resolver)

        if prev_req,
          do: SystemsRuntime.put_env(:bridge_for_teams_core, :oidc_req_options, prev_req),
          else: SystemsRuntime.delete_env(:bridge_for_teams_core, :oidc_req_options)

        SystemsRuntime.delete_env(:bridge_for_teams_core, :test_dns_map)
      end)

      :ok
    end

    test "resolve_public_https blocks DNS answers hitting private/metadata/IPv4-mapped ranges and pins public IP" do
      SystemsRuntime.put_env(:bridge_for_teams_core, :test_dns_map, %{
        {"metadata.attacker.test", :inet} => {:ok, [{169, 254, 169, 254}]},
        {"v6mapped.attacker.test", :inet6} => {:ok, [{0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}]},
        {"nat64.attacker.test", :inet6} => {:ok, [{0x0064, 0xFF9B, 0, 0, 0, 0, 0xA9FE, 0xA9FE}]},
        {"nat64local.attacker.test", :inet6} => {:ok, [{0x0064, 0xFF9B, 1, 0, 0, 0, 0, 1}]},
        {"sixtofour.attacker.test", :inet6} => {:ok, [{0x2002, 0x7F00, 1, 0, 0, 0, 0, 1}]},
        {"v4compat.attacker.test", :inet6} => {:ok, [{0, 0, 0, 0, 0, 0, 0x7F00, 1}]},
        {"discard.attacker.test", :inet6} => {:ok, [{0x0100, 0, 0, 0, 0, 0, 0, 1}]},
        {"mixed.attacker.test", :inet} => {:ok, [{93, 184, 216, 34}, {10, 0, 0, 5}]},
        {"public.idp.test", :inet} => {:ok, [{93, 184, 216, 34}]}
      })

      for host <- [
            "metadata.attacker.test",
            "v6mapped.attacker.test",
            "nat64.attacker.test",
            "nat64local.attacker.test",
            "sixtofour.attacker.test",
            "v4compat.attacker.test",
            "discard.attacker.test",
            "mixed.attacker.test"
          ] do
        assert {:error, :disallowed_host} =
                 URLPolicy.resolve_public_https("https://#{host}/token"),
               "expected #{host} to be blocked"
      end

      assert {:ok, target} =
               URLPolicy.resolve_public_https("https://public.idp.test:8443/token?x=1")

      assert target.url == "https://93.184.216.34:8443/token?x=1"
      assert target.host_header == "public.idp.test:8443"
      assert target.connect_options == [hostname: "public.idp.test"]
      assert target.inet6 == false
    end

    test "discover rejects private issuer, mismatched issuer doc, or private endpoints; pins IP and disables redirects" do
      assert {:error, :https_required} = HTTP.discover("http://public.idp.test")
      assert {:error, :disallowed_host} = HTTP.discover("https://169.254.169.254")

      SystemsRuntime.put_env(:bridge_for_teams_core, :test_dns_map, %{
        {"good.idp.test", :inet} => {:ok, [{93, 184, 216, 34}]}
      })

      Cache.delete({:oidc_discovery, "https://good.idp.test"})

      # Discovery doc pointing token_endpoint at metadata IP must be rejected
      SystemsRuntime.put_env(:bridge_for_teams_core, :oidc_req_options,
        plug: fn conn ->
          Req.Test.json(conn, %{
            "issuer" => "https://good.idp.test",
            "authorization_endpoint" => "https://good.idp.test/auth",
            "token_endpoint" => "https://169.254.169.254/latest/meta-data",
            "jwks_uri" => "https://good.idp.test/jwks"
          })
        end
      )

      assert {:error, :invalid_discovery_document} = HTTP.discover("https://good.idp.test")

      # Valid discovery doc succeeds and sends pinned Host header
      parent = SystemsRuntime.Proc.self()

      SystemsRuntime.put_env(:bridge_for_teams_core, :oidc_req_options,
        plug: fn conn ->
          SystemsRuntime.Proc.send(
            parent,
            {:req_seen, conn.host, Plug.Conn.get_req_header(conn, "host")}
          )

          Req.Test.json(conn, %{
            "issuer" => "https://good.idp.test",
            "authorization_endpoint" => "https://good.idp.test/auth",
            "token_endpoint" => "https://good.idp.test/token",
            "jwks_uri" => "https://good.idp.test/jwks"
          })
        end
      )

      assert {:ok, doc} = HTTP.discover("https://good.idp.test")
      assert doc["token_endpoint"] == "https://good.idp.test/token"
      assert_received {:req_seen, "93.184.216.34", ["good.idp.test"]}
    end
  end
end
