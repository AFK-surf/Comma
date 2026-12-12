defmodule CommaWeb.MiniAppBackend.SigningTest do
  use ExUnit.Case, async: true

  alias CommaWeb.MiniAppBackend.Signing

  test "matches the Worker canonical request format byte-for-byte" do
    assert Signing.signature("secret", :post, "/internal/v1/sandboxes", "123", "nonce", "{}") ==
             "sha256=3df2bb52d5944d88507b72a5542b58d6bb3dc4e8c568a43b46708c5493a2c254"

    assert Signing.signature("secret", "post", "/internal/v1/sandboxes", "123", "nonce", "{}") ==
             "sha256=3df2bb52d5944d88507b72a5542b58d6bb3dc4e8c568a43b46708c5493a2c254"
  end

  test "treats nil body identically to empty binary" do
    sig_nil =
      Signing.signature("secret", "POST", "/internal/v1/apps/a/b?k=1", "1700000000", "n1", nil)

    sig_empty =
      Signing.signature("secret", "POST", "/internal/v1/apps/a/b?k=1", "1700000000", "n1", "")

    assert sig_nil == sig_empty
    assert String.starts_with?(sig_nil, "sha256=")
    assert byte_size(sig_nil) == 7 + 64
  end

  test "changes signature when any input component changes" do
    base =
      Signing.signature("secret", "POST", "/internal/v1/apps/a/b", "1700000000", "n1", "hello")

    refute base ==
             Signing.signature(
               "other",
               "POST",
               "/internal/v1/apps/a/b",
               "1700000000",
               "n1",
               "hello"
             )

    refute base ==
             Signing.signature(
               "secret",
               "GET",
               "/internal/v1/apps/a/b",
               "1700000000",
               "n1",
               "hello"
             )

    refute base ==
             Signing.signature(
               "secret",
               "POST",
               "/internal/v1/apps/a/c",
               "1700000000",
               "n1",
               "hello"
             )

    refute base ==
             Signing.signature(
               "secret",
               "POST",
               "/internal/v1/apps/a/b",
               "1700000001",
               "n1",
               "hello"
             )

    refute base ==
             Signing.signature(
               "secret",
               "POST",
               "/internal/v1/apps/a/b",
               "1700000000",
               "n2",
               "hello"
             )

    refute base ==
             Signing.signature(
               "secret",
               "POST",
               "/internal/v1/apps/a/b",
               "1700000000",
               "n1",
               "world"
             )
  end
end
