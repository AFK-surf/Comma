defmodule CommaWeb.AppStoreConnectStudioTest do
  use Comma.DataCase, async: false

  alias Comma.Accounts
  alias CommaWeb.AppStoreConnectStudio.SummaryCache
  alias SalixAgent.AppStoreConnect.Account
  alias SalixStore.Repo

  @issuer_id "69a6de7e-1234-47e3-e053-5b8c7c11a4d1"
  @key_id "2X9R4HXF34"

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      start_supervised!(BillingCore.Repo)
    end

    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    SummaryCache.clear()
    prev_client = SystemsRuntime.get_env(:salix_agent, :asc_http_client)
    prev_inv = SystemsRuntime.get_env(:salix_agent, :asc_cache_invalidator)
    SystemsRuntime.put_env(:salix_agent, :asc_cache_invalidator, SummaryCache)
    {:ok, mode_agent} = Agent.start_link(fn -> :ok end)

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn %{url: url} ->
      case Agent.get(mode_agent, & &1) do
        :reauth ->
          {:ok,
           %{
             status: 401,
             headers: [],
             body: Jason.encode!(%{"errors" => [%{"detail" => "API key revoked"}]})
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

              true ->
                %{"data" => []}
            end

          {:ok, %{status: 200, headers: [], body: Jason.encode!(payload)}}
      end
    end)

    email = "asc-studio-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
    {:ok, user} = Accounts.create_user(%{"email" => email})
    {:ok, session} = Accounts.create_session(user["id"])
    workspace = create_ready_workspace!(user)

    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    # Install app-store-connect plugin in the workspace
    assert call(
             :post,
             "/v1/comma/workspaces/#{workspace["id"]}/plugins/app-store-connect/install",
             %{"contract" => "unified_v1"},
             session["token"]
           ).status == 200

    key = :public_key.generate_key({:namedCurve, :secp256r1})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])

    on_exit(fn ->
      SummaryCache.clear()
      restore_env(:asc_http_client, prev_client)
      restore_env(:asc_cache_invalidator, prev_inv)
      _ = Repo.query("DELETE FROM asc_plugin_accounts WHERE tenant_id = $1", [tenant_id])
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    %{
      user: user,
      token: session["token"],
      workspace: workspace,
      wid: workspace["id"],
      tenant_id: tenant_id,
      group_id: group_id,
      pem: pem,
      mode_agent: mode_agent
    }
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)

  defp call(method, path, attrs, token) do
    Plug.Test.conn(method, path, if(attrs, do: Jason.encode!(attrs), else: nil))
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  test "returns HTTP 409 (never 401) for reauthorization_required so Comma session is not logged out",
       %{
         wid: wid,
         token: token,
         tenant_id: tenant_id,
         group_id: group_id,
         pem: pem,
         mode_agent: mode_agent
       } do
    assert {:ok, _} =
             Account.connect(tenant_id, group_id, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    Agent.update(mode_agent, fn _ -> :reauth end)

    resp =
      call(
        :get,
        "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/aso?app_id=app1",
        nil,
        token
      )

    assert resp.status == 409
    assert Jason.decode!(resp.resp_body)["error"] == "reauthorization_required"
  end

  test "account disconnect and default_app updates invalidate SummaryCache for that scope",
       %{tenant_id: tenant_id, group_id: group_id, pem: pem} do
    assert {:ok, _} =
             Account.connect(tenant_id, group_id, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    key = {tenant_id, group_id, "app1"}
    other_key = {"other_tenant", "other_group", "app1"}
    SummaryCache.put(key, %{"cached" => true}, 60_000)
    SummaryCache.put(other_key, %{"cached" => true}, 60_000)

    assert {:ok, %{"cached" => true}} = SummaryCache.get(key)

    assert {:ok, _} = Account.set_default_app(tenant_id, group_id, "app1")
    assert :miss = SummaryCache.get(key)
    assert {:ok, %{"cached" => true}} = SummaryCache.get(other_key)

    SummaryCache.put(key, %{"cached" => true}, 60_000)
    assert :ok = Account.disconnect(tenant_id, group_id)
    assert :miss = SummaryCache.get(key)
    assert {:ok, %{"cached" => true}} = SummaryCache.get(other_key)
  end

  test "SummaryCache performs bounded eviction (evicts oldest 10%, not full wipe) at max capacity" do
    max = SummaryCache.max_entries()

    for i <- 1..max do
      SummaryCache.put({"t", "g", "app_#{i}"}, %{"i" => i}, 10_000 + i * 100)
    end

    assert SummaryCache.size() == max

    SummaryCache.put({"t", "g", "app_new"}, %{"i" => :new}, 999_999)

    size_after = SummaryCache.size()
    assert size_after >= div(max * 8, 10)
    assert size_after < max
    assert {:ok, %{"i" => :new}} = SummaryCache.get({"t", "g", "app_new"})
    assert {:ok, %{"i" => ^max}} = SummaryCache.get({"t", "g", "app_#{max}"})
    assert :miss = SummaryCache.get({"t", "g", "app_1"})
  end

  test "studio routes serve summary and reviews when connected", %{
    wid: wid,
    token: token,
    tenant_id: tenant_id,
    group_id: group_id,
    pem: pem
  } do
    assert {:ok, _} =
             Account.connect(tenant_id, group_id, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    summary_resp =
      call(:get, "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/summary", nil, token)

    assert summary_resp.status == 200
    summary_body = Jason.decode!(summary_resp.resp_body)
    assert summary_body["app_id"] == "app1"
    assert is_list(summary_body["items"])

    aso_resp =
      call(
        :get,
        "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/aso?app_id=app1",
        nil,
        token
      )

    assert aso_resp.status == 200
    assert Jason.decode!(aso_resp.resp_body)["reviews"]["reviews"] == []
  end

  describe "Studio category rankings" do
    setup %{tenant_id: tenant, group_id: group, pem: pem} do
      assert {:ok, _} =
               Account.connect(tenant, group, %{
                 "issuer_id" => @issuer_id,
                 "key_id" => @key_id,
                 "private_key" => pem
               })

      :ok
    end

    test "hides unavailable rankings even when the iPad app ranks first", ctx do
      assert is_nil(studio_rankings(ctx, {:error, :timeout}, chart(["42"])))
      assert is_nil(studio_rankings(ctx, {:ok, %{status: 503, body: ""}}, chart(["42"])))
    end

    test "uses the verified depth of misses and preserves the other rank", ctx do
      short = chart(Enum.map(101..200, &to_string/1))
      results = studio_rankings(ctx, short, chart(["7", "42"]))
      assert results["limit"] == 100
      assert results["iphone"]["in_top_limit"] == false
      assert results["ipad"]["rank"] == 2

      longer = chart(Enum.map(101..250, &to_string/1))
      assert studio_rankings(ctx, longer, short)["limit"] == 100
    end
  end

  defp chart(ids) do
    entries = Enum.map(ids, &%{"id" => %{"attributes" => %{"im:id" => &1}}})
    {:ok, %{status: 200, headers: [], body: %{"feed" => %{"entry" => entries}}}}
  end

  defp studio_rankings(%{wid: wid, token: token}, phone, tablet) do
    caller = self()

    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fn %{url: url} ->
      case URI.parse(url).path do
        "/lookup" ->
          listing = %{"trackId" => 42, "primaryGenreId" => 6007}
          {:ok, %{status: 200, headers: [], body: %{"results" => [listing]}}}

        "/jp/rss/topfreeapplications/limit=200/genre=6007/json" ->
          phone

        "/jp/rss/topfreeipadapplications/limit=200/genre=6007/json" ->
          send(caller, :tablet_requested)
          tablet

        _ ->
          {:ok, %{status: 200, headers: [], body: %{"data" => []}}}
      end
    end)

    path = "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/aso?app_id=42&country=jp"
    resp = call(:get, path, nil, token)
    assert resp.status == 200
    assert_received :tablet_requested
    Map.fetch!(Jason.decode!(resp.resp_body), "category_rankings")
  end

  test "rejects cross-workspace access and non-owner members on Studio routes", %{
    wid: wid,
    tenant_id: tenant_id,
    group_id: group_id,
    pem: pem
  } do
    assert {:ok, _} =
             Account.connect(tenant_id, group_id, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    # Another user (not in workspace) must be rejected with 403 or 404.
    other_email = "asc-other-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
    {:ok, other_user} = Accounts.create_user(%{"email" => other_email})
    {:ok, other_session} = Accounts.create_session(other_user["id"])

    cross_resp =
      call(
        :get,
        "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/summary",
        nil,
        other_session["token"]
      )

    assert cross_resp.status in [403, 404]

    # Unauthenticated caller must be rejected with 401.
    unauth_resp =
      Plug.Test.conn(:get, "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/summary")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

    assert unauth_resp.status == 401

    # Non-owner member of the workspace must be rejected on Studio mutations (owner-only).
    Comma.Repo.insert!(
      Comma.Data.WorkspaceMembership.changeset(%Comma.Data.WorkspaceMembership{}, %{
        workspace_id: wid,
        user_id: other_user["id"],
        role: "member",
        status: "active"
      })
    )

    member_resp =
      call(
        :post,
        "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/default-app",
        %{"app_id" => "app1"},
        other_session["token"]
      )

    assert member_resp.status == 403
  end

  test "uninstall disables plugin before disconnecting so in-flight Account.connect returns :plugin_disabled",
       %{wid: wid, token: token, tenant_id: tenant_id, group_id: group_id, pem: pem} do
    assert {:ok, _} =
             Account.connect(tenant_id, group_id, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    uninstall_resp =
      call(:delete, "/v1/comma/workspaces/#{wid}/plugins/app-store-connect", nil, token)

    assert uninstall_resp.status == 200
    refute Account.has_active_account?(tenant_id, group_id)

    # Any in-flight connect arriving after uninstall must fail closed with :plugin_disabled.
    assert {:error, :plugin_disabled} =
             Account.connect(tenant_id, group_id, %{
               "issuer_id" => @issuer_id,
               "key_id" => @key_id,
               "private_key" => pem
             })

    refute Account.has_active_account?(tenant_id, group_id)
  end

  describe "store screenshots" do
    setup %{tenant_id: tenant_id, group_id: group_id, pem: pem} do
      assert {:ok, _} =
               Account.connect(tenant_id, group_id, %{
                 "issuer_id" => @issuer_id,
                 "key_id" => @key_id,
                 "private_key" => pem
               })

      {:ok, writes} = Agent.start_link(fn -> [] end)
      SystemsRuntime.put_env(:salix_agent, :asc_http_client, &screenshot_asc(&1, writes))
      %{writes: writes}
    end

    test "lists the version being prepared, uploads a PNG and deletes a screenshot of it", %{
      wid: wid,
      token: token,
      writes: writes
    } do
      base = "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/aso/screenshots"

      listed = call(:get, base <> "?app_id=app1&locale=en-US", nil, token)
      assert listed.status == 200
      body = Jason.decode!(listed.resp_body)
      assert body["version_id"] == "ver_draft"
      assert body["editable"] == true
      assert body["version_localization_id"] == "loc_draft"
      assert [%{"display_type" => "APP_IPHONE_67", "screenshots" => [shot]}] = body["sets"]
      assert shot["id"] == "shot_draft"
      assert shot["width"] == 1290
      assert shot["image_url"] == "https://is1-ssl.mzstatic.com/image/shot/600x1300bb.png"

      png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13>>

      uploaded =
        upload(base, token, %{
          "app_id" => "app1",
          "locale" => "en-US",
          "display_type" => "APP_IPHONE_67",
          "file" => upload_file("Home screen.png", png)
        })

      assert uploaded.status == 200
      assert Jason.decode!(uploaded.resp_body)["screenshot_id"] == "shot_new"
      assert {:put, "/upload/shot_new"} in Agent.get(writes, & &1)

      deleted = call(:delete, base <> "/shot_draft?app_id=app1", nil, token)
      assert deleted.status == 200

      assert Jason.decode!(deleted.resp_body) == %{
               "deleted" => true,
               "screenshot_id" => "shot_draft"
             }

      assert {:delete, "/v1/appScreenshots/shot_draft"} in Agent.get(writes, & &1)
    end

    test "refuses a file over 10 MB or that is not an image, before anything reaches Apple", %{
      wid: wid,
      token: token,
      writes: writes
    } do
      base = "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/aso/screenshots"
      fields = %{"app_id" => "app1", "locale" => "en-US", "display_type" => "APP_IPHONE_67"}

      too_large =
        upload(
          base,
          token,
          Map.put(
            fields,
            "file",
            upload_file(
              "big.png",
              <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <> :binary.copy(<<0>>, 10 * 1024 * 1024)
            )
          )
        )

      assert too_large.status == 422
      assert Jason.decode!(too_large.resp_body)["code"] == "file_too_large"

      not_image = upload(base, token, Map.put(fields, "file", upload_file("notes.png", "hello")))
      assert not_image.status == 422
      assert Jason.decode!(not_image.resp_body)["code"] == "invalid_screenshot"

      assert Agent.get(writes, & &1) == []
    end

    test "refuses to delete a screenshot of another app or of a version Apple has accepted", %{
      wid: wid,
      token: token,
      writes: writes
    } do
      base = "/v1/comma/workspaces/#{wid}/plugins/app-store-connect/aso/screenshots"

      other_app = call(:delete, base <> "/shot_other?app_id=app1", nil, token)
      assert other_app.status == 403

      live = call(:delete, base <> "/shot_live?app_id=app1", nil, token)
      assert live.status == 422
      assert Jason.decode!(live.resp_body)["code"] == "version_not_editable"

      assert Agent.get(writes, & &1) == []
    end
  end

  defp upload(path, token, params) do
    Plug.Test.conn(:post, path, params)
    |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp upload_file(name, bytes) do
    dir =
      Path.join(System.tmp_dir!(), "asc-shot-#{SystemsRuntime.Proc.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    path = Path.join(dir, "upload")
    File.write!(path, bytes)
    on_exit(fn -> File.rm_rf(dir) end)
    %Plug.Upload{path: path, filename: name, content_type: "image/png"}
  end

  # App Store Connect as one app sees it: a version being prepared (`ver_draft`) and a live one
  # (`ver_live`) of `app1`, and a version of another app (`ver_other`). Writes are recorded.
  defp screenshot_asc(%{method: method, url: url}, writes) do
    path = URI.parse(url).path

    if method in [:post, :patch, :put, :delete],
      do: Agent.update(writes, &[{method, path} | &1])

    json = fn payload -> {:ok, %{status: 200, headers: [], body: Jason.encode!(payload)}} end

    version = fn id, app, state ->
      json.(%{
        "data" => %{
          "id" => id,
          "attributes" => %{
            "platform" => "IOS",
            "appStoreState" => state,
            "versionString" => "1.1"
          },
          "relationships" => %{"app" => %{"data" => %{"type" => "apps", "id" => app}}}
        }
      })
    end

    related = fn rel, id ->
      json.(%{"data" => %{"relationships" => %{rel => %{"data" => %{"id" => id}}}}})
    end

    case {method, path} do
      {:get, "/v1/apps"} ->
        json.(%{"data" => [%{"id" => "app1", "attributes" => %{"name" => "Focus Timer"}}]})

      {:get, "/v1/apps/app1/appStoreVersions"} ->
        json.(%{
          "data" => [
            %{
              "id" => "ver_draft",
              "attributes" => %{
                "platform" => "IOS",
                "appStoreState" => "PREPARE_FOR_SUBMISSION",
                "versionString" => "1.1"
              }
            },
            %{
              "id" => "ver_live",
              "attributes" => %{
                "platform" => "IOS",
                "appStoreState" => "READY_FOR_SALE",
                "versionString" => "1.0"
              }
            }
          ]
        })

      {:get, "/v1/appStoreVersions/ver_draft"} ->
        version.("ver_draft", "app1", "PREPARE_FOR_SUBMISSION")

      {:get, "/v1/appStoreVersions/ver_live"} ->
        version.("ver_live", "app1", "READY_FOR_SALE")

      {:get, "/v1/appStoreVersions/ver_other"} ->
        version.("ver_other", "app2", "PREPARE_FOR_SUBMISSION")

      {:get, "/v1/appStoreVersions/ver_draft/appStoreVersionLocalizations"} ->
        json.(%{"data" => [%{"id" => "loc_draft", "attributes" => %{"locale" => "en-US"}}]})

      {:get, "/v1/appStoreVersionLocalizations/loc_draft/appScreenshotSets"} ->
        json.(%{
          "data" => [
            %{
              "id" => "set_draft",
              "attributes" => %{"screenshotDisplayType" => "APP_IPHONE_67"},
              "relationships" => %{
                "appScreenshots" => %{
                  "data" => [%{"type" => "appScreenshots", "id" => "shot_draft"}]
                }
              }
            }
          ],
          "included" => [
            %{
              "type" => "appScreenshots",
              "id" => "shot_draft",
              "attributes" => %{
                "fileName" => "home.png",
                "fileSize" => 1_204_000,
                "imageAsset" => %{
                  "templateUrl" => "https://is1-ssl.mzstatic.com/image/shot/{w}x{h}bb.{f}",
                  "width" => 1290,
                  "height" => 2796
                },
                "assetDeliveryState" => %{"state" => "COMPLETE"}
              }
            }
          ]
        })

      {:get, "/v1/appScreenshots/" <> shot} ->
        related.("appScreenshotSet", "set_" <> String.trim_leading(shot, "shot_"))

      {:get, "/v1/appScreenshotSets/" <> set} ->
        related.("appStoreVersionLocalization", "loc_" <> String.trim_leading(set, "set_"))

      {:get, "/v1/appStoreVersionLocalizations/" <> loc} ->
        related.("appStoreVersion", "ver_" <> String.trim_leading(loc, "loc_"))

      {:post, "/v1/appScreenshots"} ->
        json.(%{
          "data" => %{
            "id" => "shot_new",
            "attributes" => %{
              "uploadOperations" => [
                %{
                  "method" => "PUT",
                  "url" => "https://store-001.blobstore.apple.com/upload/shot_new",
                  "offset" => 0,
                  "length" => 12,
                  "requestHeaders" => []
                }
              ]
            }
          }
        })

      {:put, "/upload/shot_new"} ->
        {:ok, %{status: 200, headers: [], body: ""}}

      {:patch, "/v1/appScreenshots/shot_new"} ->
        json.(%{
          "data" => %{
            "id" => "shot_new",
            "attributes" => %{"assetDeliveryState" => %{"state" => "UPLOAD_COMPLETE"}}
          }
        })

      {:delete, "/v1/appScreenshots/" <> _} ->
        {:ok, %{status: 204, headers: [], body: ""}}

      _ ->
        json.(%{"data" => []})
    end
  end
end
