defmodule SalixAgent.AppStoreConnect.ClientTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.AppStoreConnect.{BrowserScript, Client, HTTP}

  @issuer_id "69a6de7e-1234-47e3-e053-5b8c7c11a4d1"
  @key_id "2X9R4HXF34"
  @base_url "https://api.appstoreconnect.apple.com"

  setup do
    prev_client = SystemsRuntime.get_env(:salix_agent, :asc_http_client)
    on_exit(fn -> restore_env(:asc_http_client, prev_client) end)

    key = :public_key.generate_key({:namedCurve, :secp256r1})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, key)])

    creds = %{
      key_type: "team",
      issuer_id: @issuer_id,
      key_id: @key_id,
      private_key: pem
    }

    %{creds: creds}
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_agent, key, val)

  defp with_http(fun) do
    SystemsRuntime.put_env(:salix_agent, :asc_http_client, fun)
  end

  defp json_ok(status, payload, headers \\ []) do
    {:ok, %{status: status, headers: headers, body: Jason.encode!(payload)}}
  end

  defp rankings(extra \\ %{}) do
    params = %{
      "action" => "category_rankings",
      "country" => "jp",
      "genre_id" => "6007",
      "app_id" => "42"
    }

    Client.public_market(Map.merge(params, extra))
  end

  defp feed(ids) do
    entries =
      for id <- ids do
        %{"id" => %{"attributes" => %{"im:id" => id}}, "im:name" => %{"label" => "Same name"}}
      end

    %{"feed" => %{"entry" => entries, "updated" => %{"label" => "2025-01-02T03:00:00Z"}}}
  end

  describe "public market endpoints" do
    test "an in-flight GET stops at the deadline even without a transport timeout" do
      SystemsClock.manual()
      on_exit(&SystemsClock.reset/0)

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      deadline = SystemsClock.monotonic_time(:millisecond) + 5_000

      request =
        SystemsRuntime.Task.async(fn ->
          url = "http://127.0.0.1:#{port}/chart"
          HTTP.http_raw(:get, url, [], nil, deadline_ms: deadline)
        end)

      {:ok, socket} = :gen_tcp.accept(listener)
      assert {:ok, "GET /chart " <> _} = :gen_tcp.recv(socket, 0)
      SystemsClock.advance(5_000)

      assert {:ok, {:error, {:transport_error, :deadline_exceeded}}} =
               SystemsClock.yield(request, 1_000)

      :gen_tcp.close(socket)
      :gen_tcp.close(listener)
    end

    test "category ranks use storefront, device and ID, preserving feed order and time" do
      with_http(fn %{url: url} ->
        case URI.parse(url).path do
          "/jp/rss/topfreeapplications/limit=200/genre=6007/json" ->
            json_ok(200, feed(["9", "50", "42"]))

          "/jp/rss/topfreeipadapplications/limit=200/genre=6007/json" ->
            json_ok(200, feed(["42", "50", "9"]))
        end
      end)

      assert {:ok, result} = rankings()
      assert %{"rank" => 3, "display_rank" => "#3", "status" => "ok"} = result["iphone"]
      assert %{"rank" => 1, "in_top_limit" => true} = result["ipad"]
      assert result["ipad"]["feed_updated_at"] == "2025-01-02T03:00:00Z"
      assert {:ok, _, 0} = DateTime.from_iso8601(result["checked_at"])
    end

    test "overall charts use both device feeds without a genre or an app lookup" do
      caller = self()

      with_http(fn %{url: url} ->
        send(caller, {:path, URI.parse(url).path})
        json_ok(200, feed(Enum.map(18..47, &to_string/1)))
      end)

      assert {:ok, result} = rankings(%{"genre_id" => "ALL"})
      assert result["genre_id"] == "all"
      assert result["iphone"]["rank"] == 25
      assert result["ipad"]["rank"] == 25
      assert_received {:path, "/jp/rss/topfreeapplications/limit=200/json"}
      assert_received {:path, "/jp/rss/topfreeipadapplications/limit=200/json"}
      refute_received {:path, _}
    end

    test "a bundle lookup resolves the app ID and preserves the requested chart" do
      with_http(fn %{url: url} ->
        case URI.parse(url) do
          %URI{path: "/lookup", query: query} ->
            assert URI.decode_query(query)["bundleId"] == "com.example.focus"
            json_ok(200, %{"results" => [%{"trackId" => 42, "primaryGenreId" => 6007}]})

          %URI{path: path} ->
            ids = if String.ends_with?(path, "/genre=6007/json"), do: ["42"], else: ["9", "42"]
            json_ok(200, feed(ids))
        end
      end)

      params = %{"app_id" => nil, "bundle_id" => "com.example.focus"}
      assert {:ok, result} = rankings(Map.put(params, "genre_id", "all"))
      assert %{"genre_id" => "all", "app_id" => "42", "iphone" => %{"rank" => 2}} = result
      assert {:ok, result} = rankings(Map.put(params, "genre_id", " "))
      assert %{"genre_id" => "6007", "iphone" => %{"rank" => 1}} = result
    end

    test "charts show up to two competitors on each side only below the top ten" do
      with_http(fn _ -> json_ok(200, feed(Enum.map(101..130, &to_string/1))) end)

      for {id, ranks} <- [{"125", [23, 24, 26, 27]}, {"130", [28, 29]}, {"110", []}, {"99", []}] do
        assert {:ok, result} = rankings(%{"app_id" => id})
        chart = result["iphone"]
        assert length(chart["top_entries"]) == 10

        assert Enum.map(chart["neighbors"], &{&1["rank"], &1["app_id"]}) ==
                 Enum.map(ranks, &{&1, to_string(100 + &1)})
      end
    end

    test "a short chart bounds a miss by its actual depth and requires a target" do
      with_http(fn _ -> json_ok(200, feed(Enum.map(101..200, &to_string/1))) end)

      assert {:ok, result} = rankings()
      assert result["limit"] == 200

      assert %{"chart_size" => 100, "display_rank" => ">100", "in_top_limit" => false} =
               result["ipad"]

      assert length(result["ipad"]["top_entries"]) == 10
      assert {:ok, chart} = rankings(%{"app_id" => nil})
      assert %{"status" => "ok", "display_rank" => nil, "in_top_limit" => nil} = chart["iphone"]
    end

    test "an unavailable phone chart does not hide the tablet rank or imply a miss" do
      for {response, reason} <- [
            {json_ok(404, %{}), "not_found"},
            {json_ok(200, feed([])), "empty_feed"},
            {json_ok(200, feed(Enum.map(1..201, &to_string/1))), "invalid_feed"},
            {{:ok, %{status: 200, headers: [], body: "{bad JSON"}}, "request_failed"},
            {json_ok(200, %{"feed" => "bad"}), "invalid_feed"},
            {json_ok(200, feed([nil, "42"])), "invalid_feed"},
            {json_ok(200, feed(["42", "42"])), "invalid_feed"},
            {json_ok(200, %{"feed" => %{"entry" => ["bad"]}}), "invalid_feed"},
            {{:error, :timeout}, "request_failed"}
          ] do
        with_http(fn %{url: url} ->
          if String.contains?(url, "ipad"), do: json_ok(200, feed(["42"])), else: response
        end)

        assert {:ok, result} = rankings()

        assert %{
                 "status" => "unavailable",
                 "reason" => ^reason,
                 "display_rank" => nil,
                 "in_top_limit" => nil
               } = result["iphone"]

        assert result["ipad"]["rank"] == 1
      end
    end

    test "tablet errors preserve phone results even for a single entry object" do
      with_http(fn %{url: url} ->
        if String.contains?(url, "ipad") do
          json_ok(503, %{})
        else
          json_ok(200, update_in(feed(["42"]), ["feed", "entry"], &hd/1))
        end
      end)

      assert {:ok, result} = rankings()
      assert %{"status" => "unavailable", "rank" => nil} = result["ipad"]
      assert %{"rank" => 1, "chart_size" => 1} = result["iphone"]
    end

    test "public_market handles search, lookup, and search_hints via Apple public APIs" do
      with_http(fn %{url: url} ->
        uri = URI.parse(url)

        case uri.path do
          "/search" ->
            json_ok(200, %{
              "resultCount" => 1,
              "results" => [
                %{
                  "trackId" => 123_456,
                  "trackName" => "Focus Timer",
                  "bundleId" => "com.example.focus",
                  "averageUserRating" => 4.8,
                  "userRatingCount" => 420,
                  "languageCodesISO2A" => ["JA", "", nil, " ", "EN"]
                }
              ]
            })

          "/lookup" ->
            json_ok(200, %{
              "resultCount" => 1,
              "results" => [
                %{
                  "trackId" => 123_456,
                  "trackName" => "Focus Timer",
                  "bundleId" => "com.example.focus"
                }
              ]
            })

          "/WebObjects/MZSearchHints.woa/wa/hints" ->
            xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0">
              <dict>
                <key>hints</key>
                <array>
                  <dict><key>term</key><string>focus timer</string><key>priority</key><integer>9000</integer></dict>
                  <dict><key>term</key><string>focus app</string><key>priority</key><integer>7500</integer></dict>
                </array>
              </dict>
            </plist>
            """

            {:ok, %{status: 200, headers: [], body: xml}}
        end
      end)

      assert {:ok, search} =
               Client.public_market(%{
                 "action" => "search",
                 "term" => "focus",
                 "country" => "us",
                 "limit" => 5
               })

      assert length(search["results"]) == 1
      assert hd(search["results"])["name"] == "Focus Timer"
      assert hd(search["results"])["language_codes"] == ["JA", "EN"]

      assert {:ok, lookup} =
               Client.public_market(%{"action" => "lookup", "id" => "123456", "country" => "us"})

      assert hd(lookup["results"])["bundle_id"] == "com.example.focus"
      assert hd(lookup["results"])["language_codes"] == []

      assert {:ok, hints} =
               Client.public_market(%{
                 "action" => "suggest",
                 "term" => "focus",
                 "country" => "us"
               })

      assert hints["suggestions"] == ["focus timer", "focus app"]
    end
  end

  describe "HTTP security and stability guards" do
    test "bounded streaming gunzip inflates normal gzip and rejects >32 MiB gzip bombs" do
      normal_gz = :zlib.gzip("col1\tcol2\nval1\tval2\n")
      assert {:ok, "col1\tcol2\nval1\tval2\n"} = HTTP.maybe_gunzip(normal_gz)

      # 34 MiB of zeros compresses to ~34 KiB (gzip bomb) — must fail closed with :response_too_large.
      bomb_gz = :zlib.gzip(:binary.copy(<<0>>, 34 * 1024 * 1024))
      assert byte_size(bomb_gz) < 256 * 1024
      assert {:error, :response_too_large} = HTTP.maybe_gunzip(bomb_gz)

      # Compressed payload > 64 KiB (multi-chunk streaming inflate) round-trips identically.
      # Deterministic incompressible data built from chained SHA-256 blocks (~100 KiB).
      incompressible =
        1..3200
        |> Enum.map(fn i -> :crypto.hash(:sha256, <<"asc-gzip-block-", i::32>>) end)
        |> IO.iodata_to_binary()

      large_gz = :zlib.gzip(incompressible)
      assert byte_size(large_gz) > 64 * 1024
      assert {:ok, ^incompressible} = HTTP.maybe_gunzip(large_gz)

      # Truncated gzip stream fails closed via :zlib.inflateEnd/1 with :invalid_gzip.
      truncated_gz = binary_part(large_gz, 0, byte_size(large_gz) - 10)
      assert {:error, :invalid_gzip} = HTTP.maybe_gunzip(truncated_gz)
    end

    test "public_market category_rankings rejects invalid genre IDs" do
      for bad_genre <- ["6007/../evil", "all/6007", "abc", "1234567890123"] do
        assert {:error, :invalid_genre_id} =
                 Client.public_market(%{
                   "action" => "category_rankings",
                   "genre_id" => bad_genre,
                   "country" => "us"
                 })
      end
    end

    test "same-origin pagination follows valid next links, rejects cross-origin links, and caps max pages",
         %{creds: creds} do
      opts = [asc_api_base_url: "#{@base_url}/v1"]

      # 1. Valid same-origin pagination
      with_http(fn %{url: url} ->
        if String.contains?(url, "cursor=p2") do
          json_ok(200, %{
            "data" => [
              %{"id" => "2", "attributes" => %{"name" => "App Two", "bundleId" => "com.two"}}
            ]
          })
        else
          json_ok(200, %{
            "data" => [
              %{"id" => "1", "attributes" => %{"name" => "App One", "bundleId" => "com.one"}}
            ],
            "links" => %{"next" => "#{@base_url}/v1/apps?cursor=p2"}
          })
        end
      end)

      assert {:ok, %{"data" => [app1, app2]}} =
               HTTP.asc_get_paginated(creds, "/v1/apps", [], opts)

      assert {app1["id"], app2["id"]} == {"1", "2"}

      # 2. Cross-origin next link is rejected (SSRF / Bearer token exfiltration guard)
      with_http(fn _ ->
        json_ok(200, %{
          "data" => [%{"id" => "1", "attributes" => %{"name" => "App One"}}],
          "links" => %{"next" => "https://evil.example.com/v1/apps?cursor=steal"}
        })
      end)

      assert {:error, :invalid_pagination_url} =
               HTTP.asc_get_paginated(creds, "/v1/apps", [], [max_pages: 5] ++ opts)

      # 3. Non-HTTPS next link is rejected
      with_http(fn _ ->
        json_ok(200, %{
          "data" => [%{"id" => "1"}],
          "links" => %{"next" => "http://api.appstoreconnect.apple.com/v1/apps?cursor=downgrade"}
        })
      end)

      assert {:error, :invalid_pagination_url} =
               HTTP.asc_get_paginated(creds, "/v1/apps", [], [max_pages: 5] ++ opts)

      # 4. Max pages cap terminates cleanly
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      with_http(fn _ ->
        n = Agent.get_and_update(counter, fn c -> {c + 1, c + 1} end)

        json_ok(200, %{
          "data" => [%{"id" => Integer.to_string(n)}],
          "links" => %{"next" => "#{@base_url}/v1/apps?p=#{n + 1}"}
        })
      end)

      assert {:ok, %{"data" => items}} =
               HTTP.asc_get_paginated(creds, "/v1/apps", [], [max_pages: 3] ++ opts)

      assert length(items) == 3
      assert Agent.get(counter, & &1) == 3
    end

    test "validate_upload_url rejects non-HTTPS and private/loopback presigned URLs" do
      for bad_url <- [
            "http://uploads.apple.com/chunk",
            "https://127.0.0.1/chunk",
            "https://169.254.169.254/latest/meta-data",
            "https://10.0.0.1/chunk",
            "https://192.168.1.5/chunk",
            "https://localhost/chunk",
            "file:///etc/passwd"
          ] do
        assert {:error, :invalid_upload_url} = HTTP.validate_upload_url(bad_url)
      end

      assert {:ok, "https://store-01.blobstore.apple.com/upload"} =
               HTTP.validate_upload_url("https://store-01.blobstore.apple.com/upload")
    end

    test "429 Retry-After retries cleanly and succeeds on retry", %{creds: creds} do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      with_http(fn _ ->
        attempt = Agent.get_and_update(counter, fn c -> {c + 1, c + 1} end)

        if attempt == 1 do
          json_ok(
            429,
            %{"errors" => [%{"status" => "429", "code" => "RATE_LIMIT_EXCEEDED"}]},
            [{"retry-after", "1"}]
          )
        else
          json_ok(200, %{
            "data" => [
              %{"id" => "app1", "attributes" => %{"name" => "OK App", "bundleId" => "com.ok"}}
            ]
          })
        end
      end)

      assert {:ok, [%{"id" => "app1"}]} = Client.list_apps(creds)
      assert Agent.get(counter, & &1) == 2
    end
  end

  describe "metadata, screenshots, and orphan cleanup" do
    test "update_draft_metadata enforces character limits and refuses live versions", %{
      creds: creds
    } do
      assert {:error, {:field_too_long, "name", 30, 31}} =
               Client.update_draft_metadata(creds, "app1", %{
                 "locale" => "en-US",
                 "name" => String.duplicate("a", 31)
               })

      with_http(fn _ ->
        json_ok(200, %{
          "data" => [
            %{
              "id" => "ver1",
              "attributes" => %{
                "versionString" => "1.0",
                "appStoreState" => "READY_FOR_SALE"
              }
            }
          ]
        })
      end)

      assert {:error, :version_not_editable} =
               Client.update_draft_metadata(creds, "app1", %{
                 "locale" => "en-US",
                 "description" => "Updated copy"
               })
    end

    test "upload_screenshot rejects >10 MiB files and cleans up orphan reservations on upload failure",
         %{creds: creds} do
      assert {:error, :file_too_large} =
               Client.upload_screenshot(creds, "app1", %{
                 "locale" => "en-US",
                 "display_type" => "APP_IPHONE_67",
                 "file_name" => "huge.png",
                 "file_bytes" => :binary.copy(<<0>>, 10 * 1024 * 1024 + 1)
               })

      png_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>
      {:ok, deleted} = Agent.start_link(fn -> [] end)

      with_http(fn %{method: method, url: url} ->
        path = URI.parse(url).path

        case {method, path} do
          {:get, "/v1/apps/app1/appStoreVersions"} ->
            json_ok(200, %{
              "data" => [
                %{
                  "id" => "ver1",
                  "attributes" => %{
                    "versionString" => "1.1",
                    "appStoreState" => "PREPARE_FOR_SUBMISSION"
                  }
                }
              ]
            })

          {:get, "/v1/appStoreVersions/ver1/appStoreVersionLocalizations"} ->
            json_ok(200, %{
              "data" => [%{"id" => "loc1", "attributes" => %{"locale" => "en-US"}}]
            })

          {:get, "/v1/appStoreVersionLocalizations/loc1/appScreenshotSets"} ->
            json_ok(200, %{
              "data" => [
                %{"id" => "set1", "attributes" => %{"screenshotDisplayType" => "APP_IPHONE_67"}}
              ]
            })

          {:post, "/v1/appScreenshots"} ->
            json_ok(201, %{
              "data" => %{
                "id" => "ss_orphan_1",
                "attributes" => %{
                  "uploadOperations" => [
                    %{
                      "method" => "PUT",
                      "url" => "https://127.0.0.1/invalid-upload",
                      "offset" => 0,
                      "length" => byte_size(png_bytes),
                      "requestHeaders" => []
                    }
                  ]
                }
              }
            })

          {:delete, "/v1/appScreenshots/ss_orphan_1"} ->
            Agent.update(deleted, &["ss_orphan_1" | &1])
            {:ok, %{status: 204, headers: [], body: ""}}
        end
      end)

      assert {:error,
              {:screenshot_upload_failed,
               %{reason: :invalid_upload_url, screenshot_id: "ss_orphan_1"}}} =
               Client.upload_screenshot(creds, "app1", %{
                 "locale" => "en-US",
                 "display_type" => "APP_IPHONE_67",
                 "file_name" => "shot.png",
                 "file_bytes" => png_bytes
               })

      assert Agent.get(deleted, & &1) == ["ss_orphan_1"]
    end
  end

  describe "store screenshots" do
    test "list_screenshots reads the newest version when none can change, with https thumbnails only",
         %{creds: creds} do
      with_http(fn %{method: :get, url: url} ->
        case URI.parse(url).path do
          "/v1/apps/app1/appStoreVersions" ->
            json_ok(200, %{
              "data" => [
                %{"id" => "ver2", "attributes" => %{"appStoreState" => "READY_FOR_SALE"}},
                %{
                  "id" => "ver1",
                  "attributes" => %{"appStoreState" => "REPLACED_WITH_NEW_VERSION"}
                }
              ]
            })

          "/v1/appStoreVersions/ver2/appStoreVersionLocalizations" ->
            json_ok(200, %{"data" => [%{"id" => "loc2", "attributes" => %{"locale" => "en-US"}}]})

          "/v1/appStoreVersionLocalizations/loc2/appScreenshotSets" ->
            json_ok(200, %{
              "data" => [
                %{
                  "id" => "set2",
                  "attributes" => %{"screenshotDisplayType" => "APP_IPAD_PRO_3GEN_129"},
                  "relationships" => %{
                    "appScreenshots" => %{"data" => [%{"id" => "s1"}, %{"id" => "s2"}]}
                  }
                }
              ],
              "included" => [
                %{
                  "type" => "appScreenshots",
                  "id" => "s1",
                  "attributes" => %{
                    "imageAsset" => %{
                      "templateUrl" => "https://is1-ssl.mzstatic.com/a/{w}x{h}bb.{f}",
                      "width" => 300,
                      "height" => 400
                    }
                  }
                },
                %{
                  "type" => "appScreenshots",
                  "id" => "s2",
                  "attributes" => %{
                    "imageAsset" => %{
                      "templateUrl" => "http://example.com/{w}x{h}.{f}",
                      "width" => 300,
                      "height" => 400
                    }
                  }
                }
              ]
            })
        end
      end)

      assert {:ok, listed} = Client.list_screenshots(creds, "app1", locale: "en-US")
      assert listed["version_id"] == "ver2"
      assert listed["editable"] == false

      assert [%{"display_type" => "APP_IPAD_PRO_3GEN_129", "screenshots" => [s1, s2]}] =
               listed["sets"]

      assert s1["image_url"] == "https://is1-ssl.mzstatic.com/a/300x400bb.png"
      assert s2["image_url"] == nil
    end

    test "delete_screenshot walks the screenshot up to its app and deletes nothing of another app",
         %{creds: creds} do
      {:ok, deletes} = Agent.start_link(fn -> [] end)

      with_http(fn %{method: method, url: url} ->
        path = URI.parse(url).path

        rel = fn name, id ->
          json_ok(200, %{"data" => %{"relationships" => %{name => %{"data" => %{"id" => id}}}}})
        end

        case {method, path} do
          {:get, "/v1/appScreenshots/s9"} ->
            rel.("appScreenshotSet", "set9")

          {:get, "/v1/appScreenshotSets/set9"} ->
            rel.("appStoreVersionLocalization", "loc9")

          {:get, "/v1/appStoreVersionLocalizations/loc9"} ->
            rel.("appStoreVersion", "ver9")

          {:get, "/v1/appStoreVersions/ver9"} ->
            json_ok(200, %{
              "data" => %{
                "id" => "ver9",
                "attributes" => %{
                  "platform" => "IOS",
                  "appStoreState" => "PREPARE_FOR_SUBMISSION"
                },
                "relationships" => %{"app" => %{"data" => %{"id" => "app2"}}}
              }
            })

          {:delete, _} ->
            Agent.update(deletes, &[path | &1])
            {:ok, %{status: 204, headers: [], body: ""}}
        end
      end)

      assert {:error, :version_app_mismatch} = Client.delete_screenshot(creds, "app1", "s9")
      assert Agent.get(deletes, & &1) == []
    end
  end

  describe "domain modules (reviews, testflight, sales, xcode cloud, catalog)" do
    test "reviews, testflight, sales gzipped TSV, xcode cloud, and IAP round-trip cleanly", %{
      creds: creds
    } do
      sales_tsv =
        "Provider\tSKU\tUnits\tDeveloper Proceeds\tCustomer Currency\nAPPLE\tSKU1\t12\t9.99\tUSD\n"

      with_http(fn %{method: method, url: url} ->
        path = URI.parse(url).path

        case {method, path} do
          {:get, "/v1/apps/app1/customerReviews"} ->
            json_ok(200, %{
              "data" => [
                %{
                  "id" => "rev1",
                  "attributes" => %{
                    "rating" => 5,
                    "title" => "Great",
                    "body" => "Love it",
                    "reviewerNickname" => "Sam",
                    "territory" => "USA",
                    "createdDate" => "2026-12-10T00:00:00Z"
                  }
                }
              ]
            })

          {:get, "/v1/betaGroups"} ->
            json_ok(200, %{
              "data" => [
                %{
                  "id" => "bg1",
                  "attributes" => %{"name" => "External", "isInternalGroup" => false}
                }
              ]
            })

          {:get, "/v1/salesReports"} ->
            {:ok, %{status: 200, headers: [], body: :zlib.gzip(sales_tsv)}}

          {:get, "/v1/apps/app1/ciProduct"} ->
            json_ok(200, %{
              "data" => %{"id" => "prod1", "attributes" => %{"name" => "iOS CI"}}
            })

          {:get, "/v1/ciProducts/prod1/workflows"} ->
            json_ok(200, %{
              "data" => [
                %{
                  "id" => "wf1",
                  "attributes" => %{"name" => "Release Build", "isEnabled" => true}
                }
              ]
            })

          {:get, "/v1/ciProducts/prod1/buildRuns"} ->
            json_ok(200, %{"data" => []})

          {:get, "/v1/apps/app1/inAppPurchasesV2"} ->
            json_ok(200, %{
              "data" => [
                %{
                  "id" => "iap1",
                  "attributes" => %{
                    "name" => "Pro Unlock",
                    "productId" => "com.example.pro",
                    "inAppPurchaseType" => "NON_CONSUMABLE",
                    "state" => "APPROVED"
                  }
                }
              ]
            })

          {:get, "/v1/apps/app1/subscriptionGroups"} ->
            json_ok(200, %{"data" => []})
        end
      end)

      assert {:ok, %{"reviews" => [rev]}} = Client.list_reviews(creds, "app1")
      assert rev["id"] == "rev1"

      assert {:ok, %{"beta_groups" => [bg]}} = Client.list_beta_groups(creds, "app1")
      assert bg["id"] == "bg1"

      assert {:ok, sales} =
               Client.get_sales_report(creds, %{
                 "vendor_number" => "88001234",
                 "report_date" => "2026-12-10"
               })

      assert sales["total_units"] == 12

      assert {:ok, %{"workflows" => [wf]}} = Client.list_ci_workflows(creds, "app1")
      assert wf["id"] == "wf1"

      assert {:ok, %{"in_app_purchases" => [iap]}} = Client.list_iap(creds, "app1")
      assert iap["product_id"] == "com.example.pro"
    end
  end

  describe "BrowserScript safety invariants" do
    test "generated JS includes 24s total budget, independent 3s orphan key DELETE cleanup, and bounded vendor recursion" do
      js = BrowserScript.provision_js("Comma ASO")
      assert js =~ "Date.now() + 24000"
      assert js =~ "Math.min(FETCH_TIMEOUT_MS, remaining)"
      assert js =~ "budget_exceeded"
      assert js =~ "AbortController"
      assert js =~ "MAX_VENDOR_DEPTH = 8"
      assert js =~ "depth > MAX_VENDOR_DEPTH"
      assert js =~ "clearTimeout(timer)"
      assert js =~ "ORPHAN_DELETE_TIMEOUT_MS = 3000"
      assert js =~ "deleteOrphanKey"
      assert js =~ "method: 'DELETE'"

      revoke_js = BrowserScript.revoke_key_js("2X9R4HXF34")
      assert revoke_js =~ "2X9R4HXF34"
      assert revoke_js =~ "method: 'DELETE'"
      assert revoke_js =~ "3000"
    end
  end
end
