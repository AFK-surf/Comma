defmodule CommaWeb.ClientSessionTelemetryTest do
  use Comma.DataCase, async: false

  alias Comma.Accounts
  alias CommaWeb.TestSupport.RouterClient
  alias SystemsRuntime.Telemetry

  @event [:comma_product, :client, :session]
  @path "/v1/comma/auth/session"

  setup do
    {:ok, user} = Accounts.create_user(%{"email" => "session-metrics@example.com"})
    {:ok, session} = Accounts.create_session(user["id"], client_kind: "electron")
    :ok = Telemetry.attach(__MODULE__, @event, &__MODULE__.record/4, nil)
    on_exit(fn -> Telemetry.detach(__MODULE__) end)
    %{user: user, session: session}
  end

  def record(event, measurements, metadata, _) do
    Process.put(@event, [{event, measurements, metadata} | Process.get(@event, [])])
  end

  def fail_handler(_, _, _, _) do
    Process.put(:handler_ran, true)
    raise "test handler failed"
  end

  test "successful requests retain their JSON and emit one bounded event each", %{
    user: user,
    session: session
  } do
    response = request(:get, @path, session)
    assert response.status == 200

    assert response.body == %{
             "expires_at" => session["expires_at"],
             "session_id" => session["id"],
             "user" => Map.take(user, ~w(id email name status))
           }

    assert Process.delete(@event) == [
             {@event, %{}, %{variant: "pion", platform: "windows", kind: "session"}}
           ]

    assert %{status: 200, body: body} = request(:post, @path <> "/activity", session)
    assert body == %{"ok" => true}

    assert Process.delete(@event) == [
             {@event, %{}, %{variant: "pion", platform: "windows", kind: "activity"}}
           ]
  end

  test "a headerless session probe stays unknown and Electron activity is attributed", %{
    session: session
  } do
    assert request(:get, @path, session, nil).status == 200

    assert Process.delete(@event) == [
             {@event, %{}, %{variant: "unknown", platform: "other", kind: "session"}}
           ]

    assert request(:post, @path <> "/activity", session, "electron/windows/1.0.8").status == 200

    assert Process.delete(@event) == [
             {@event, %{}, %{variant: "electron", platform: "windows", kind: "activity"}}
           ]
  end

  test "unauthenticated and non-desktop activity requests emit nothing", %{user: user} do
    assert request(:get, @path, nil).status == 401
    assert request(:post, @path <> "/activity", nil).status == 401
    {:ok, web} = Accounts.create_session(user["id"], client_kind: "web")
    assert request(:post, @path <> "/activity", web).status == 403
    refute Process.get(@event)
  end

  @tag capture_log: true
  test "a failing handler leaves the activity response intact", %{session: session} do
    id = {__MODULE__, :failure}
    :ok = Telemetry.attach(id, @event, &__MODULE__.fail_handler/4, nil)
    on_exit(fn -> Telemetry.detach(id) end)
    response = request(:post, @path <> "/activity", session)
    assert Process.get(:handler_ran)
    assert response.status == 200
    assert response.body == %{"ok" => true}
  end

  defp request(method, path, session, client \\ "electron/windows/2.0.0-PION") do
    headers = [{"x-comma-session-transport", "bearer"}]
    headers = if client, do: [{"x-comma-client", client} | headers], else: headers

    headers =
      if session, do: [{"authorization", "Bearer " <> session["token"]} | headers], else: headers

    opts = if method == :post, do: [json: %{}], else: []
    RouterClient.request!(method, path, [headers: headers] ++ opts)
  end
end
