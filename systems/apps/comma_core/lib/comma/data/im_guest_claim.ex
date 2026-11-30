defmodule Comma.Data.IMGuestClaim do
  @moduledoc false

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:token_hash, :binary, autogenerate: false}
  schema "comma_im_guest_claims" do
    field(:claim_nonce, :binary)
    field(:provider, :string)
    field(:peer_id, :string)
    field(:guest_user_id, :string)
    field(:expires_at, :utc_datetime_usec)
    field(:consumed_at, :utc_datetime_usec)
    field(:consumed_by_user_id, :string)
    field(:inserted_at, :utc_datetime_usec)
  end

  def changeset(claim, attrs) do
    claim
    |> cast(attrs, [
      :token_hash,
      :claim_nonce,
      :provider,
      :peer_id,
      :guest_user_id,
      :expires_at,
      :consumed_at,
      :consumed_by_user_id,
      :inserted_at
    ])
    |> validate_required([
      :token_hash,
      :provider,
      :peer_id,
      :guest_user_id,
      :expires_at,
      :inserted_at
    ])
    |> validate_inclusion(:provider, ~w(imessage telegram))
    |> foreign_key_constraint(:guest_user_id)
  end
end
