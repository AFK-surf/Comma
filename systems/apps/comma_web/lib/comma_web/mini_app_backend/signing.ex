defmodule CommaWeb.MiniAppBackend.Signing do
  @moduledoc """
  HMAC-SHA256 request signing shared with `systems/cloudflare/miniapp-dispatch`
  (`src/auth.ts`).

  Canonical string:
  `[METHOD, pathname+search, timestamp, nonce, sha256hex(body)].join("\\n")`,
  signed with HMAC-SHA256 using the shared secret and formatted as `sha256=<hex>`.
  """

  @spec signature(
          String.t(),
          String.t() | atom(),
          String.t(),
          String.t(),
          String.t(),
          binary() | nil
        ) :: String.t()
  def signature(secret, method, path, timestamp, nonce, encoded_body) do
    body_hash = :crypto.hash(:sha256, encoded_body || "") |> Base.encode16(case: :lower)

    canonical =
      [method |> to_string() |> String.upcase(), path, timestamp, nonce, body_hash]
      |> Enum.join("\n")

    "sha256=" <> (:crypto.mac(:hmac, :sha256, secret, canonical) |> Base.encode16(case: :lower))
  end
end
