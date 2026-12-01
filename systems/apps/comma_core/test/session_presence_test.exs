defmodule Comma.SessionPresenceTest do
  use SystemsClock.Case, async: false

  alias Comma.Accounts.Sessions

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "presence-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    %{user: user}
  end

  test "desktop presence stays active for three minutes and rejects non-desktop sessions", %{
    user: user
  } do
    {:ok, web_session} = Sessions.create(user["id"], client_kind: "web")
    assert {:error, :not_desktop_app} = Sessions.touch_active(web_session)
    refute Sessions.present?(user["id"])

    {:ok, desktop_session} = Sessions.create(user["id"], client_kind: "electron")
    t0 = SystemsClock.utc_now()
    assert :ok = Sessions.touch_active(desktop_session, now: t0)

    assert Sessions.present?(user["id"], now: DateTime.add(t0, 179, :second))
    refute Sessions.present?(user["id"], now: DateTime.add(t0, 180, :second))

    assert :ok = Sessions.revoke(user["id"], desktop_session["id"])
    refute Sessions.present?(user["id"], now: DateTime.add(t0, 30, :second))
  end
end
