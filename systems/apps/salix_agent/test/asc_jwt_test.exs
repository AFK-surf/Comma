defmodule SalixAgent.AppStoreConnect.JWTTest do
  use SystemsClock.Case, async: true

  alias SalixAgent.AppStoreConnect.JWT

  @valid_issuer "69a6de7e-1234-47e3-e053-5b8c7c11a4d1"
  @valid_key_id "2X9R4HXF34"

  defp generate_p256_p8_pem do
    key = :public_key.generate_key({:namedCurve, :secp256r1})
    :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])
  end

  defp generate_p256_sec1_pem do
    key = :public_key.generate_key({:namedCurve, :secp256r1})
    :public_key.pem_encode([:public_key.pem_entry_encode(:ECPrivateKey, key)])
  end

  defp generate_ed25519_pem do
    key = :public_key.generate_key({:namedCurve, :ed25519})
    :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])
  end

  defp generate_p384_pem do
    key = :public_key.generate_key({:namedCurve, :secp384r1})
    :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])
  end

  test "signs and verifies ES256 JWT with PKCS#8 .p8 key and SystemsClock timestamp" do
    pem = generate_p256_p8_pem()
    now = SystemsClock.system_time(:second)

    assert {:ok, token} =
             JWT.sign(%{
               issuer_id: @valid_issuer,
               key_id: @valid_key_id,
               private_key: pem
             })

    assert {:ok, header, claims} = JWT.verify(token, pem)
    assert header == %{"alg" => "ES256", "kid" => @valid_key_id, "typ" => "JWT"}
    assert claims["iss"] == @valid_issuer
    assert claims["aud"] == "appstoreconnect-v1"
    assert claims["iat"] == now
    assert claims["exp"] == now + 900
    refute Map.has_key?(claims, "bid")
  end

  test "accepts SEC1 EC PRIVATE KEY PEM and uppercase ASC_* keys" do
    pem = generate_p256_sec1_pem()

    assert {:ok, token} =
             JWT.sign(%{
               "ASC_ISSUER_ID" => @valid_issuer,
               "ASC_KEY_ID" => @valid_key_id,
               "ASC_PRIVATE_KEY" => String.replace(pem, "\n", "\r\n")
             })

    assert {:ok, header, claims} = JWT.verify(token, pem)
    assert header["alg"] == "ES256"
    assert claims["iss"] == @valid_issuer
  end

  test "rejects tampered token signature" do
    pem = generate_p256_p8_pem()
    other_pem = generate_p256_p8_pem()

    assert {:ok, token} =
             JWT.sign(%{issuer_id: @valid_issuer, key_id: @valid_key_id, private_key: pem})

    assert {:error, :invalid_signature} = JWT.verify(token, other_pem)
  end

  test "rejects invalid issuer_id, key_id, and non-P256 or malformed private keys without leaking key" do
    p256_pem = generate_p256_p8_pem()
    ed25519_pem = generate_ed25519_pem()
    p384_pem = generate_p384_pem()

    assert {:error, :invalid_issuer_id} =
             JWT.sign(%{issuer_id: "not-a-uuid", key_id: @valid_key_id, private_key: p256_pem})

    assert {:error, :invalid_key_id} =
             JWT.sign(%{issuer_id: @valid_issuer, key_id: "SHORT", private_key: p256_pem})

    assert {:error, :invalid_key_id} =
             JWT.sign(%{issuer_id: @valid_issuer, key_id: "BAD_KEY!12", private_key: p256_pem})

    for bad_pem <- [
          "not a pem",
          "",
          ed25519_pem,
          p384_pem,
          "-----BEGIN PRIVATE KEY-----\ngarbage\n-----END PRIVATE KEY-----"
        ] do
      result = JWT.sign(%{issuer_id: @valid_issuer, key_id: @valid_key_id, private_key: bad_pem})
      assert result == {:error, :invalid_private_key}
      refute inspect(result) =~ "BEGIN PRIVATE KEY"
    end
  end

  test "normalizes UTF-8 BOM, single-line flattened PEM, and optional EC PARAMETERS block" do
    p8_pem = generate_p256_p8_pem()

    # 1. UTF-8 BOM prefix + surrounding whitespace
    bom_pem = <<0xEF, 0xBB, 0xBF>> <> "  \n" <> p8_pem <> "\n  "

    assert {:ok, bom_token} =
             JWT.sign(%{issuer_id: @valid_issuer, key_id: @valid_key_id, private_key: bom_pem})

    assert {:ok, %{"alg" => "ES256"}, %{"iss" => @valid_issuer}} = JWT.verify(bom_token, p8_pem)

    # 2. Single-line flattened PEM (newlines replaced by spaces)
    flattened_pem = p8_pem |> String.trim() |> String.replace("\n", " ")

    assert {:ok, flat_token} =
             JWT.sign(%{
               issuer_id: @valid_issuer,
               key_id: @valid_key_id,
               private_key: flattened_pem
             })

    assert {:ok, %{"alg" => "ES256"}, %{"iss" => @valid_issuer}} = JWT.verify(flat_token, p8_pem)

    # 3. SEC1 EC PRIVATE KEY preceded by an EC PARAMETERS block
    ec_key = :public_key.generate_key({:namedCurve, :secp256r1})
    p256_oid = {1, 2, 840, 10045, 3, 1, 7}

    pem_with_params =
      :public_key.pem_encode([
        :public_key.pem_entry_encode(:EcpkParameters, {:namedCurve, p256_oid}),
        :public_key.pem_entry_encode(:ECPrivateKey, ec_key)
      ])

    assert pem_with_params =~ "BEGIN EC PARAMETERS"
    assert pem_with_params =~ "BEGIN EC PRIVATE KEY"

    assert {:ok, params_token} =
             JWT.sign(%{
               issuer_id: @valid_issuer,
               key_id: @valid_key_id,
               private_key: pem_with_params
             })

    assert {:ok, %{"alg" => "ES256"}, %{"iss" => @valid_issuer}} =
             JWT.verify(params_token, pem_with_params)
  end

  test "supports Individual API Keys (sub: user, no iss) and rejects invalid key_type" do
    p8_pem = generate_p256_p8_pem()

    assert {:ok, validated} =
             JWT.validate_credentials(%{
               "key_type" => "individual",
               "key_id" => @valid_key_id,
               "private_key" => p8_pem
             })

    assert validated.key_type == "individual"
    assert validated.issuer_id == nil
    assert validated.key_id == @valid_key_id

    assert {:ok, token} = JWT.sign(validated)
    assert {:ok, header, claims} = JWT.verify(token, p8_pem)
    assert header == %{"alg" => "ES256", "kid" => @valid_key_id, "typ" => "JWT"}
    assert claims["sub"] == "user"
    assert claims["aud"] == "appstoreconnect-v1"
    refute Map.has_key?(claims, "iss")

    assert {:error, :invalid_key_type} =
             JWT.validate_credentials(%{
               "key_type" => "enterprise",
               "key_id" => @valid_key_id,
               "private_key" => p8_pem
             })
  end
end
