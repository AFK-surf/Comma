defmodule Comma.ProviderUserLinksTest do
  use Comma.DataCase, async: false

  import Ecto.Query

  alias Comma.Data.ProviderUserLink
  alias Comma.{Accounts, ProviderUserLinks, Repo}

  @ok_check &__MODULE__.ok_check/2

  def ok_check(_facts, _user_id), do: :ok

  test "a private link waits where a release from before neither reads nor accepts it" do
    {:ok, pending} = start("U_MIXED")
    :ok = ProviderUserLinks.delivered(pending["id"], "direct_message")

    # What a release from before asks: a pending link of the chat user, and
    # the link of a token as `pending`. Neither finds the private link.
    now = SystemsClock.utc_now()

    assert nil ==
             Repo.one(
               from(l in ProviderUserLink,
                 where:
                   l.connect_id == "con_t" and l.subject_id == "U_MIXED" and
                     l.status == "pending" and l.link_expires_at > ^now
               )
             )

    refute match?(
             %ProviderUserLink{status: "pending"},
             Repo.get_by(ProviderUserLink, link_token: pending["token"])
           )

    # A `pending` link from before opens nothing here.
    Repo.insert!(%ProviderUserLink{
      id: "pul_from_before",
      provider: "slack",
      connect_id: "con_t",
      subject_id: "U_BEFORE",
      status: "pending",
      link_token: token(),
      link_expires_at: DateTime.add(now, 600, :second)
    })

    {user, session} = user!("mixed")
    before = Repo.get!(ProviderUserLink, "pul_from_before")

    assert {:error, :not_found} =
             ProviderUserLinks.accept(user, session, before.link_token, @ok_check)
  end

  test "a link opens only once sent, and is given again only once sent" do
    {user, session} = user!("unsent")
    {:ok, unsent} = start("U_UNSENT")

    assert {:error, :not_found} =
             ProviderUserLinks.accept(user, session, unsent["token"], @ok_check)

    # Not sent: a new link is made rather than this one given again.
    assert {:ok, %{"new" => true, "id" => other_id}} = start("U_UNSENT")
    refute other_id == unsent["id"]

    :ok = ProviderUserLinks.delivered(other_id, "ephemeral")
    assert {:ok, %{"new" => false, "id" => ^other_id}} = start("U_UNSENT")

    # The same id string of another kind is another chat user: its own link.
    assert {:ok, %{"new" => true, "id" => typed_id, "token" => typed_token}} =
             start("U_UNSENT", "user_id")

    refute typed_id == other_id
    :ok = ProviderUserLinks.delivered(typed_id, "direct_message")
    assert {:ok, %{"new" => false, "token" => ^typed_token}} = start("U_UNSENT", "user_id")
    assert {:ok, %{"new" => true}} = start("U_UNSENT", "open_id")
  end

  test "a link discarded or expired while its check runs is not linked, and the older link stays" do
    {owner, _owner_session} = user!("older-owner")
    {user, session} = user!("checker")

    Repo.insert!(%ProviderUserLink{
      id: "pul_older_active",
      provider: "slack",
      connect_id: "con_t",
      subject_id: "U_RACE",
      user_id: owner["id"],
      status: "active",
      linked_at: SystemsClock.utc_now()
    })

    for spoil <- [
          fn id -> ProviderUserLinks.discard(id) end,
          fn id ->
            from(l in ProviderUserLink, where: l.id == ^id)
            |> Repo.update_all(set: [link_expires_at: ~U[2020-01-01 00:00:00.000000Z]])
          end
        ] do
      {:ok, pending} = start("U_RACE")
      :ok = ProviderUserLinks.delivered(pending["id"], "direct_message")

      check = fn facts, _user_id ->
        spoil.(facts["id"])
        :ok
      end

      assert {:error, :not_found} =
               ProviderUserLinks.accept(user, session, pending["token"], check)

      assert {:ok, owner_id} = ProviderUserLinks.resolve("con_t", "U_RACE")
      assert owner_id == owner["id"]
    end

    # A link that stays valid replaces the older one and names whose it was.
    {:ok, pending} = start("U_RACE")
    :ok = ProviderUserLinks.delivered(pending["id"], "direct_message")
    owner_id = owner["id"]

    assert {:ok, _view, %{"replaced_user_id" => ^owner_id}} =
             ProviderUserLinks.accept(user, session, pending["token"], @ok_check)

    assert {:ok, %{"confirmed" => true}} = ProviderUserLinks.lookup("con_t", "U_RACE")
  end

  # One Group asks throughout, as one Router would.
  defp start(subject, subject_type \\ nil) do
    group =
      case Process.get(:link_group) do
        nil ->
          group = SalixStore.Ids.new_group_id(SalixStore.Ids.new_tenant_id())
          Process.put(:link_group, group)
          group

        group ->
          group
      end

    ProviderUserLinks.start("slack", "con_t", subject, "Someone", %{},
      group_id: group,
      subject_type: subject_type
    )
  end

  defp token, do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

  defp user!(label) do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "#{label}-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "ios", client_platform: "ios")

    {user, session}
  end
end
