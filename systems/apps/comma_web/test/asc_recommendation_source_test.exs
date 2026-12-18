defmodule CommaWeb.AscRecommendationSourceTest do
  use Comma.DataCase, async: false

  alias CommaWeb.ProactiveSourceError
  alias CommaWeb.RecommendationAscSource
  alias SalixAgent.AppStoreConnect.Account
  alias SalixStore.{Ids, Repo}

  @key_id "2X9R4HXF34"

  defmodule FakeEnabledPluginStore do
    def plugin_enabled?(_t, _g, "app-store-connect"), do: true
    def plugin_enabled?(_, _, _), do: false
  end

  setup do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    prev_client = SystemsRuntime.get_env(:salix_agent, :asc_http_client)
    prev_store = SystemsRuntime.get_env(:salix_agent, :plugin_store_mod)
    SystemsRuntime.put_env(:salix_agent, :plugin_store_mod, FakeEnabledPluginStore)
    parent = self()
    {:ok, mode_agent} = Agent.start_link(fn -> :ok end)

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn %{url: url, headers: headers} ->
      auth =
        Enum.find_value(headers, fn
          {k, v} -> if String.downcase(to_string(k)) == "authorization", do: v
          _ -> nil
        end)

      send(parent, {:asc_req, URI.parse(url).path, auth})

      case Agent.get(mode_agent, & &1) do
        :unauthorized ->
          {:ok,
           %{
             status: 401,
             headers: [],
             body: Jason.encode!(%{"errors" => [%{"detail" => "Key revoked"}]})
           }}

        _ ->
          path = URI.parse(url).path

          payload =
            cond do
              String.ends_with?(path, "/apps") ->
                %{
                  "data" => [
                    %{
                      "id" => "app1",
                      "attributes" => %{
                        "name" => "Focus Timer",
                        "bundleId" => "com.example.focus",
                        "sku" => "FOCUS01",
                        "primaryLocale" => "en-US"
                      }
                    }
                  ]
                }

              String.ends_with?(path, "/customerReviews") ->
                %{
                  "data" => [
                    %{
                      "id" => "rev_low",
                      "attributes" => %{
                        "rating" => 2,
                        "title" => "Crash on launch",
                        "body" => "Crashes after iOS update",
                        "reviewerNickname" => "Alex",
                        "territory" => "USA",
                        "createdDate" => "2026-12-16T10:00:00Z"
                      }
                    }
                  ]
                }

              String.ends_with?(path, "/reviewSubmissions") ->
                %{
                  "data" => [
                    %{
                      "id" => "sub1",
                      "attributes" => %{
                        "state" => "WAITING_FOR_REVIEW",
                        "submittedDate" => "2026-12-16T08:00:00Z"
                      }
                    }
                  ]
                }

              true ->
                %{"data" => []}
            end

          {:ok, %{status: 200, headers: [], body: Jason.encode!(payload)}}
      end
    end)

    key = :public_key.generate_key({:namedCurve, :secp256r1})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])

    on_exit(fn ->
      restore_env(:asc_http_client, prev_client)
      restore_env(:plugin_store_mod, prev_store)
      _ = Repo.query("DELETE FROM asc_plugin_accounts WHERE tenant_id = $1", [tenant])
    end)

    %{
      tenant: tenant,
      group: group,
      workspace: %{
        "salix_tenant_id" => tenant,
        "default_group_id" => group
      },
      pem: pem,
      mode_agent: mode_agent
    }
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)

  test "collects ASC reviews and submissions while preserving Individual Key JWT shape (sub: user, no iss)",
       %{tenant: tenant, group: group, workspace: workspace, pem: pem} do
    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "key_type" => "individual",
               "key_id" => @key_id,
               "private_key" => pem
             })

    assert_received {:asc_req, "/v1/apps", "Bearer " <> _}

    source = %{
      "source_id" => "app_store_connect:default",
      "toolkit" => "app_store_connect",
      "connection_id" => "asc_acc_1",
      "app_name" => "App Store Connect"
    }

    deadline = SystemsClock.monotonic_time(:millisecond) + 30_000
    assert {:ok, bundle} = RecommendationAscSource.collect(workspace, source, deadline)

    # Verify the JWT signed during recommendation collection has Individual Key claims (`sub: "user"`, no `iss`).
    assert_received {:asc_req, _path, "Bearer " <> jwt}
    [_hdr, payload_b64, _sig] = String.split(jwt, ".")
    claims = payload_b64 |> Base.url_decode64!(padding: false) |> Jason.decode!()
    assert claims["sub"] == "user"
    refute Map.has_key?(claims, "iss")

    assert bundle["appCount"] == 1
    assert length(bundle["negativeReviews"]) == 1
  end

  test "classifies 401 reauthorization_required via ProactiveSourceError for reconnect UI", %{
    tenant: tenant,
    group: group,
    workspace: workspace,
    pem: pem,
    mode_agent: mode_agent
  } do
    assert {:ok, _} =
             Account.connect(tenant, group, %{
               "key_type" => "individual",
               "key_id" => @key_id,
               "private_key" => pem
             })

    Agent.update(mode_agent, fn _ -> :unauthorized end)

    source = %{
      "source_id" => "app_store_connect:default",
      "toolkit" => "app_store_connect",
      "connection_id" => "asc_acc_1",
      "app_name" => "App Store Connect"
    }

    deadline = SystemsClock.monotonic_time(:millisecond) + 30_000
    assert {:error, reason} = RecommendationAscSource.collect(workspace, source, deadline)
    assert ProactiveSourceError.reconnect_error?(reason)
  end
end
