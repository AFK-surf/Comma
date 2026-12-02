defmodule Comma.Repo.Migrations.HardenProviderUserLinks do
  use Ecto.Migration

  # A Provider User Link is confirmed only through a link sent to the chat
  # user privately. Such a link waits as `pending_private`, a state a release
  # from before neither reads nor accepts, and says how and when it was sent
  # (`delivery_mode`, `delivered_at`). `confirmed_privately_at` says when such
  # a link was confirmed; a link without it is not used for Comma for Teams
  # identity. `subject_group_id` is the Group whose connect the chat user
  # wrote through and `subject_type` the kind of id the server sealed for
  # them, for the identity check at confirmation.
  #
  # A `pending` link from before was posted in the chat it was asked in,
  # where anyone there could open it: its token stops working. Active links
  # stay.
  def change do
    alter table(:comma_provider_user_links) do
      add(:confirmed_privately_at, :utc_datetime_usec)
      add(:delivery_mode, :text)
      add(:delivered_at, :utc_datetime_usec)
      add(:subject_group_id, :text)
      add(:subject_type, :text)
    end

    execute(
      "ALTER TABLE comma_provider_user_links DROP CONSTRAINT comma_provider_user_links_status_check",
      "ALTER TABLE comma_provider_user_links ADD CONSTRAINT comma_provider_user_links_status_check " <>
        "CHECK (status IN ('pending', 'active'))"
    )

    # Going back, the old check holds only once private links are gone.
    execute(
      "SELECT 1",
      "DELETE FROM comma_provider_user_links WHERE status = 'pending_private'"
    )

    create(
      constraint(:comma_provider_user_links, :comma_provider_user_links_status_check,
        check: "status IN ('pending', 'pending_private', 'active')"
      )
    )

    execute(
      "UPDATE comma_provider_user_links SET link_token = NULL WHERE status = 'pending'",
      "SELECT 1"
    )
  end
end
