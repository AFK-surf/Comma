defmodule Comma.Data.IMGuestEntryToken do
  @moduledoc false

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "comma_im_guest_entry_tokens" do
    field(:token_hash, :binary, primary_key: true)
    field(:provider, :string)
    field(:expires_at, :utc_datetime_usec)
    field(:claimed_peer_id, :string)
    field(:claimed_at, :utc_datetime_usec)
    field(:inserted_at, :utc_datetime_usec)
  end

  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [
      :token_hash,
      :provider,
      :expires_at,
      :claimed_peer_id,
      :claimed_at,
      :inserted_at
    ])
    |> validate_required([:token_hash, :provider, :expires_at, :inserted_at])
    |> validate_inclusion(:provider, ~w(telegram))
  end
end
