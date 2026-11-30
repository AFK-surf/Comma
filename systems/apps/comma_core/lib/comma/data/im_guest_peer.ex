defmodule Comma.Data.IMGuestPeer do
  @moduledoc false

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "comma_im_guest_peers" do
    field(:provider, :string, primary_key: true)
    field(:peer_id, :string, primary_key: true)
    field(:guest_user_id, :string)
    field(:guest_workspace_id, :string)
    field(:transport, :string)
    field(:chat_guid, :string)
    field(:agent_user_id, :string)
    field(:peer_label, :string)
    field(:locale, :string, default: "en")
    field(:is_premium, :boolean, default: false)
    field(:entry_verified, :boolean, default: false)
    field(:trial_credits_granted, :integer, default: 0)
    field(:inbound_window_started_at, :utc_datetime_usec)
    field(:inbound_window_count, :integer, default: 0)
    field(:inbound_hour_started_at, :utc_datetime_usec)
    field(:inbound_hour_count, :integer, default: 0)
    field(:converted_user_id, :string)
    field(:converted_at, :utc_datetime_usec)
    field(:exhausted_notified_at, :utc_datetime_usec)

    timestamps(
      type: :utc_datetime_usec,
      autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
    )
  end

  def changeset(peer, attrs) do
    peer
    |> cast(attrs, [
      :provider,
      :peer_id,
      :guest_user_id,
      :guest_workspace_id,
      :transport,
      :chat_guid,
      :agent_user_id,
      :peer_label,
      :locale,
      :is_premium,
      :entry_verified,
      :trial_credits_granted,
      :inbound_window_started_at,
      :inbound_window_count,
      :inbound_hour_started_at,
      :inbound_hour_count,
      :converted_user_id,
      :converted_at,
      :exhausted_notified_at
    ])
    |> update_change(:peer_id, &String.trim/1)
    |> validate_required([:provider, :peer_id, :guest_user_id, :guest_workspace_id, :transport])
    |> validate_inclusion(:provider, ~w(imessage telegram))
    |> validate_inclusion(:locale, ~w(en zh))
    |> validate_number(:trial_credits_granted, greater_than_or_equal_to: 0)
    |> foreign_key_constraint(:guest_user_id)
    |> foreign_key_constraint(:guest_workspace_id)
    |> unique_constraint([:provider, :peer_id], name: :comma_im_guest_peers_pkey)
    |> unique_constraint(:guest_user_id)
    |> unique_constraint(:guest_workspace_id)
  end
end
