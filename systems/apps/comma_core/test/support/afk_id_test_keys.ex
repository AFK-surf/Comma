defmodule Comma.AfkIdTestKeys do
  @moduledoc """
  Test-only key generation and signing helper for AFK ID tests.

  When OTP `:crypto` exposes native `:mldsa87` (OpenSSL 3.5+, e.g. macOS dev
  machines and the Debian Trixie production image), tests run 100% real
  ML-DSA-87 with no verifier hook (`verifier_opts/0` returns `[]`).

  On hosts lacking OpenSSL 3.5 (e.g. Ubuntu 24.04 CI runners with OpenSSL 3.0),
  this helper falls back to an Ed25519-backed test double padded to exact
  ML-DSA-87 lengths (2592-byte public key, 4627-byte signature) so JWT/JWKS/
  AKP/claims/tamper/wrong-key/CORS/router checks keep full coverage.
  Set `AFK_ID_TEST_CRYPTO_MODE=fallback` to exercise the fallback track locally.
  """

  alias Comma.AfkIdAuth

  @mldsa87_pub_bytes 2_592
  @mldsa87_sig_bytes 4_627
  @ed25519_pub_bytes 32
  @ed25519_sig_bytes 64
  @pub_pad_bytes @mldsa87_pub_bytes - @ed25519_pub_bytes
  @sig_pad_bytes @mldsa87_sig_bytes - @ed25519_sig_bytes
  @pub_pad_domain "afk-id-test-mldsa87-pub-pad-v1:"
  @sig_pad_domain "afk-id-test-mldsa87-sig-pad-v1:"

  @type mode :: :native | :fallback
  @type key :: %{kid: String.t(), pub: binary(), priv: binary(), mode: mode()}

  @spec native_supported?() :: boolean()
  def native_supported?, do: AfkIdAuth.native_mldsa87_supported?()

  @spec mode() :: mode()
  def mode do
    case System.get_env("AFK_ID_TEST_CRYPTO_MODE") do
      "native" -> :native
      "fallback" -> :fallback
      _unset -> if(native_supported?(), do: :native, else: :fallback)
    end
  end

  @spec generate_key(String.t(), mode()) :: key()
  def generate_key(kid, mode \\ mode())

  def generate_key(kid, :native) do
    {pub, priv} = SystemsRuntime.Proc.generate_key(:mldsa87, [])
    %{kid: kid, pub: pub, priv: priv, mode: :native}
  end

  def generate_key(kid, :fallback) do
    {ed_pub, ed_priv} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    pub = ed_pub <> pad(@pub_pad_domain, ed_pub, @pub_pad_bytes)
    %{kid: kid, pub: pub, priv: ed_priv, mode: :fallback}
  end

  @spec sign(key(), binary()) :: binary()
  def sign(%{mode: :native, priv: priv}, signing_input) do
    SystemsRuntime.Proc.sign(:mldsa87, :none, signing_input, priv)
  end

  def sign(%{mode: :fallback, priv: ed_priv}, signing_input) do
    ed_sig = SystemsRuntime.Proc.sign(:eddsa, :none, signing_input, [ed_priv, :ed25519])
    ed_sig <> pad(@sig_pad_domain, ed_sig <> signing_input, @sig_pad_bytes)
  end

  @spec verifier_opts(mode()) :: keyword()
  def verifier_opts(mode \\ mode())
  def verifier_opts(:native), do: []
  def verifier_opts(:fallback), do: [test_verifier: &verify_fallback/3]

  @spec verify_fallback(binary(), binary(), binary()) :: boolean()
  def verify_fallback(
        signing_input,
        <<ed_sig::binary-size(@ed25519_sig_bytes), sig_pad::binary-size(@sig_pad_bytes)>>,
        <<ed_pub::binary-size(@ed25519_pub_bytes), pub_pad::binary-size(@pub_pad_bytes)>>
      )
      when is_binary(signing_input) do
    expected_pub_pad = pad(@pub_pad_domain, ed_pub, @pub_pad_bytes)
    expected_sig_pad = pad(@sig_pad_domain, ed_sig <> signing_input, @sig_pad_bytes)

    Plug.Crypto.secure_compare(pub_pad, expected_pub_pad) and
      Plug.Crypto.secure_compare(sig_pad, expected_sig_pad) and
      :crypto.verify(:eddsa, :none, signing_input, ed_sig, [ed_pub, :ed25519]) === true
  rescue
    _exception -> false
  catch
    _kind, _reason -> false
  end

  def verify_fallback(_signing_input, _sig, _pub), do: false

  defp pad(domain, seed, target_bytes) do
    Stream.unfold(0, fn counter ->
      block = :crypto.hash(:sha256, <<domain::binary, seed::binary, counter::unsigned-big-32>>)
      {block, counter + 1}
    end)
    |> Enum.take(div(target_bytes + 31, 32))
    |> IO.iodata_to_binary()
    |> binary_part(0, target_bytes)
  end
end
