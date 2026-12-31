defmodule CommaWeb.ComputeRecoveryHTTPTest do
  use SystemsClock.Case, async: false
  import Plug.Conn
  import Plug.Test

  @retired_routes [
    {:post, "/install-commands"},
    {:post, "/registrations"},
    {:post, "/local-mappings"},
    {:post, "/local-workloads"},
    {:post, "/recovery/candidates"},
    {:post, "/registrations/reg-1/recovery/challenge"},
    {:post, "/registrations/requests/req-1/cancel"},
    {:get, "/registrations/requests/req-1"},
    {:get, "/registrations/reg-1"},
    {:post, "/registrations/reg-1/retry"},
    {:post, "/registrations/reg-1/revoke"},
    {:post, "/registrations/reg-1/enable"},
    {:post, "/registrations/reg-1/initialize-workload"},
    {:post, "/registrations/reg-1/disable"},
    {:post, "/registrations/reg-1/recovery"}
  ]

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:multi_connection)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "retired-vmm-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      })

    {:ok, session} = Comma.Accounts.create_session(user["id"])
    {:ok, token: session["token"]}
  end

  test "retired legacy agent-vmm workspace HTTP routes return stateless 410 Gone", %{token: token} do
    base = "/v1/comma/workspaces/ws-retired/compute-nodes/agent-vmm"

    unauth =
      conn(:post, base <> "/registrations", "{}")
      |> put_req_header("content-type", "application/json")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert unauth.status == 401

    for {method, suffix} <- @retired_routes do
      response =
        conn(method, base <> suffix, if(method == :post, do: "{}", else: ""))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> token)
        |> CommaWeb.Router.call(CommaWeb.Router.init([]))

      assert response.status == 410,
             "expected 410 for #{method} #{suffix}, got #{response.status}: #{response.resp_body}"

      assert get_resp_header(response, "cache-control") == ["no-store"]

      assert Jason.decode!(response.resp_body) == %{
               "error" => %{"code" => "client_upgrade_required"}
             }
    end
  end
end
