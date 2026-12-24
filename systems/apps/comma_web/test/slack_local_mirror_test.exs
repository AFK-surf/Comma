defmodule CommaWeb.SlackLocalMirrorTest do
  use Comma.DataCase, async: false

  alias CommaWeb.{RecommendationSlackMemberSource, SlackLocalMirror, SlackWebAPI}
  alias SalixStore.SlackMirrorBackfillLedger

  defmodule FakeReader do
    def replies(scope, root_ts, opts) do
      send(
        SystemsRuntime.fetch_env!(:comma_web, :slack_local_mirror_test_pid),
        {:reader_replies, scope, root_ts, opts}
      )

      {:ok,
       %{
         messages: [
           %{
             "message_ts" => root_ts,
             "thread_ts" => root_ts,
             "actor_kind" => "user",
             "actor_id" => "UOWNER",
             "text" => "I will send the report today"
           },
           %{
             "message_ts" => "1795020500.000100",
             "thread_ts" => root_ts,
             "actor_kind" => "user",
             "actor_id" => "UALICE",
             "text" => "Got it, thanks!"
           }
         ],
         next_cursor: nil,
         has_more?: false
       }}
    end

    def history(scope, opts) do
      send(
        SystemsRuntime.fetch_env!(:comma_web, :slack_local_mirror_test_pid),
        {:reader_history, scope, opts}
      )

      {:ok,
       %{
         messages: [
           %{
             "message_ts" => "1795020900.000100",
             "actor_kind" => "user",
             "actor_id" => "UOWNER",
             "text" => "Handled in channel"
           }
         ],
         next_cursor: nil,
         has_more?: false
       }}
    end

    def search(scope, opts) do
      send(
        SystemsRuntime.fetch_env!(:comma_web, :slack_local_mirror_test_pid),
        {:reader_search, scope, opts}
      )

      {:ok,
       %{
         messages: [
           %{
             "ts" => "1795021500.000200",
             "thread_ts" => "1795020900.000100",
             "user" => "UALICE",
             "text" => "Can you check this prod alert?"
           },
           %{
             "ts" => "1795020900.000100",
             "user" => "UBOT1",
             "bot_id" => "B_ALERT",
             "subtype" => "bot_message",
             "username" => "AlertBot",
             "text" => "Handled in channel"
           }
         ],
         next_cursor: nil,
         has_more?: false
       }}
    end
  end

  setup do
    prev_mirror = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_mod)
    prev_reader = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_reader_mod)
    prev_pid = SystemsRuntime.get_env(:comma_web, :slack_local_mirror_test_pid)

    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, FakeReader)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, FakeReader)
    SystemsRuntime.put_env(:comma_web, :slack_local_mirror_test_pid, SystemsRuntime.Proc.self())
    SlackLocalMirror.clear_cache()

    on_exit(fn ->
      SlackLocalMirror.clear_cache()

      if is_nil(prev_mirror),
        do: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod),
        else: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, prev_mirror)

      if is_nil(prev_reader),
        do: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_reader_mod),
        else: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, prev_reader)

      if is_nil(prev_pid),
        do: SystemsRuntime.delete_env(:comma_web, :slack_local_mirror_test_pid),
        else: SystemsRuntime.put_env(:comma_web, :slack_local_mirror_test_pid, prev_pid)
    end)

    :ok
  end

  defp register_public_channel(channel_id) do
    SlackLocalMirror.register_directory_channels("T123", "UOWNER", [
      %{"id" => channel_id, "name" => "release", "is_channel" => true, "is_private" => false}
    ])
  end

  test "serves covered public channel replies and history locally without hitting Slack API" do
    scope = %{
      "tenant_id" => "tnt_mirror",
      "workspace_id" => "T123",
      "channel_id" => "C_PUBLIC"
    }

    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(scope)
    register_public_channel(scope["channel_id"])

    replies_url =
      SlackWebAPI.url("conversations.replies", %{
        "channel" => "C_PUBLIC",
        "ts" => "1795020000.000100",
        "limit" => 15
      })

    assert {:ok, %{"ok" => true, "messages" => [first, second]}} =
             SlackLocalMirror.fetch_url("tnt_mirror", "T123", replies_url)

    assert_received {:reader_replies, ^scope, "1795020000.000100", _opts}
    assert first["user"] == "UOWNER"
    assert second["user"] == "UALICE"
    assert second["text"] == "Got it, thanks!"

    history_url =
      SlackWebAPI.url("conversations.history", %{
        "channel" => "C_PUBLIC",
        "oldest" => "1795020000.000100",
        "latest" => "1795023600",
        "limit" => 15
      })

    assert {:ok,
            %{"ok" => true, "messages" => [%{"user" => "UOWNER", "text" => "Handled in channel"}]}} =
             SlackLocalMirror.fetch_url("tnt_mirror", "T123", history_url)

    assert_received {:reader_history, ^scope, _opts}

    # Private channels, DMs, and uncovered public channels miss and fall back to Slack HTTP.
    dm_url =
      SlackWebAPI.url("conversations.replies", %{"channel" => "D_DM", "ts" => "1795020000.000100"})

    assert :miss = SlackLocalMirror.fetch_url("tnt_mirror", "T123", dm_url)

    uncovered_url =
      SlackWebAPI.url("conversations.replies", %{
        "channel" => "C_UNCOVERED",
        "ts" => "1795020000.000100"
      })

    assert :miss = SlackLocalMirror.fetch_url("tnt_mirror", "T123", uncovered_url)
  end

  test "thread_news reads covered public threads from local ClickHouse without calling conversations.replies" do
    scope = %{
      "tenant_id" => "tnt_mirror2",
      "workspace_id" => "T123",
      "channel_id" => "C_PUBLIC2"
    }

    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(scope)
    register_public_channel(scope["channel_id"])

    request = fn "GET", url, _opts ->
      cond do
        String.contains?(url, "auth.test") ->
          {:ok, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T123"}}

        String.contains?(url, "conversations.replies") ->
          flunk("expected covered public thread to read locally, not hit Slack HTTP: #{url}")

        true ->
          {:error, :unexpected_url}
      end
    end

    assert {:ok, %{"th1" => [%{"from" => "other", "text" => "Got it, thanks!"}]}} =
             RecommendationSlackMemberSource.thread_news(
               request,
               %{"th1" => {"C_PUBLIC2", "1795020000.000100", "1795020000.000100"}},
               tenant_id: "tnt_mirror2",
               workspace_id: "T123",
               user_id: "UOWNER",
               token_fingerprint: "fp_owner_1"
             )
  end

  test "user_name caches resolved display names per workspace and does not cache nil" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    bump = fn result ->
      fn ->
        Agent.update(counter, &(&1 + 1))
        result
      end
    end

    assert "Alice" == SlackLocalMirror.user_name("T123", "UALICE", bump.("Alice"))
    assert "Alice" == SlackLocalMirror.user_name("T123", "UALICE", bump.("ShouldNotRun"))
    assert Agent.get(counter, & &1) == 1

    assert nil == SlackLocalMirror.user_name("T123", "UMISS", bump.(nil))
    assert "Recovered" == SlackLocalMirror.user_name("T123", "UMISS", bump.("Recovered"))
    assert Agent.get(counter, & &1) == 3
  end

  test "refuses private C-prefixed channels, missing is_private, and bare C... bypasses even when exhausted" do
    priv_scope = %{
      "tenant_id" => "tnt_priv",
      "workspace_id" => "T123",
      "channel_id" => "C_PRIV"
    }

    missing_flag_scope = %{
      "tenant_id" => "tnt_priv",
      "workspace_id" => "T123",
      "channel_id" => "C_MISSING_FLAG"
    }

    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(priv_scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(priv_scope)
    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(missing_flag_scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(missing_flag_scope)

    SlackLocalMirror.register_channels("T123", "UOWNER", [
      %{
        "channel" => %{
          "id" => "C_PRIV",
          "name" => "secret-ops",
          "is_channel" => true,
          "is_private" => true
        },
        "permalink" => "https://acme.slack.com/archives/C_PRIV/p1795020900000100"
      },
      %{
        "channel" => %{
          "id" => "C_MISSING_FLAG",
          "name" => "ambiguous-ops",
          "is_channel" => true
        },
        "permalink" => "https://acme.slack.com/archives/C_MISSING_FLAG/p1795020900000100"
      }
    ])

    assert :miss =
             SlackLocalMirror.fetch_target_search(
               "tnt_priv",
               "T123",
               "UOWNER",
               "secret-ops",
               ~D[2026-11-18]
             )

    assert :miss =
             SlackLocalMirror.fetch_target_search(
               "tnt_priv",
               "T123",
               "UOWNER",
               "ambiguous-ops",
               ~D[2026-11-18]
             )

    for channel <- ["C_PRIV", "C_MISSING_FLAG"], cursor <- ["", "1795020000.000200"] do
      url =
        SlackWebAPI.url("conversations.replies", %{
          "channel" => channel,
          "ts" => "1795020000.000100",
          "cursor" => cursor
        })

      assert :miss = SlackLocalMirror.fetch_url("tnt_priv", "T123", url)
    end

    refute_received {:reader_replies, _, _, _}

    # Direct C... channel ID bypass must also miss.
    assert :miss =
             SlackLocalMirror.fetch_target_search(
               "tnt_priv",
               "T123",
               "UOWNER",
               "C_PRIV",
               ~D[2026-11-18]
             )
  end

  test "a public channel must still be verified on the next page" do
    scope = %{"tenant_id" => "tnt_change", "workspace_id" => "T123", "channel_id" => "C_CHANGE"}
    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(scope)
    params = %{"channel" => "C_CHANGE", "ts" => "1795020000.000100"}
    url = SlackWebAPI.url("conversations.replies", params)
    assert :miss = SlackLocalMirror.fetch_url("tnt_change", "T123", url)
    register_public_channel("C_CHANGE")
    assert {:ok, _} = SlackLocalMirror.fetch_url("tnt_change", "T123", url)

    SlackLocalMirror.register_directory_channels("T123", "UOWNER", [
      %{"id" => "C_CHANGE", "is_channel" => true, "is_private" => true}
    ])

    next =
      SlackWebAPI.url("conversations.replies", Map.put(params, "cursor", "1795020000.000200"))

    assert :miss = SlackLocalMirror.fetch_url("tnt_change", "T123", next)

    history =
      SlackWebAPI.url("conversations.history", %{
        "channel" => "C_CHANGE",
        "oldest" => params["ts"]
      })

    assert :miss = SlackLocalMirror.fetch_url("tnt_change", "T123", history)
  end

  test "isolates registered public channels per user and serves thread replies with SlackMessageMirror.Reader.search/2" do
    scope = %{
      "tenant_id" => "tnt_target",
      "workspace_id" => "T123",
      "channel_id" => "C_PUB"
    }

    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(scope)

    # Pre-populate cached display name for UALICE so format_target_match fills username without HTTP.
    assert "Alice" == SlackLocalMirror.user_name("T123", "UALICE", fn -> "Alice" end)

    SlackLocalMirror.register_channels("T123", "UUSERA", [
      %{
        "channel" => %{
          "id" => "C_PUB",
          "name" => "prod-alerts",
          "is_channel" => true,
          "is_private" => false,
          "is_group" => false,
          "is_im" => false,
          "is_mpim" => false
        },
        "permalink" => "https://acme.slack.com/archives/C_PUB/p1795020900000100"
      }
    ])

    # User B must not see User A's registered channel.
    assert :miss =
             SlackLocalMirror.fetch_target_search(
               "tnt_target",
               "T123",
               "UUSERB",
               "prod-alerts",
               ~D[2026-11-18],
               limit: 20
             )

    # User A hits local SlackMessageMirror.Reader.search/2 with next-day UTC boundary (after:2026-11-18 -> 2026-11-19).
    assert {:ok, [reply_match, top_match]} =
             SlackLocalMirror.fetch_target_search(
               "tnt_target",
               "T123",
               "UUSERA",
               "prod-alerts",
               ~D[2026-11-18],
               limit: 20
             )

    {:ok, next_day_dt} = DateTime.new(~D[2026-11-19], ~T[00:00:00], "Etc/UTC")
    expected_after_us = DateTime.to_unix(next_day_dt, :second) * 1_000_000

    assert_received {:reader_search, %{"tenant_id" => "tnt_target", "workspace_id" => "T123"},
                     search_opts}

    assert Keyword.get(search_opts, :channel_id) == "C_PUB"
    assert Keyword.get(search_opts, :after_date) == "2026-11-19"
    assert Keyword.get(search_opts, :after_us) == expected_after_us
    assert Keyword.get(search_opts, :sort_dir) == :desc
    assert Keyword.get(search_opts, :limit) == 20

    assert reply_match["channel"] == %{"id" => "C_PUB", "name" => "prod-alerts"}
    assert reply_match["username"] == "Alice"

    assert reply_match["permalink"] ==
             "https://acme.slack.com/archives/C_PUB/p1795021500000200?thread_ts=1795020900.000100&cid=C_PUB"

    assert top_match["channel"] == %{"id" => "C_PUB", "name" => "prod-alerts"}
    assert top_match["username"] == "AlertBot"
    assert top_match["permalink"] == "https://acme.slack.com/archives/C_PUB/p1795020900000100"
  end

  test "auth_test caches by token_fingerprint, misses on new fingerprint, and never caches bot responses" do
    {:ok, auth_calls} = Agent.start_link(fn -> 0 end)
    subject = %{"provider_user_id" => "UOWNER", "provider_workspace_id" => "T123"}

    fetcher = fn ->
      Agent.update(auth_calls, &(&1 + 1))
      {:ok, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T123"}}
    end

    assert {:ok, %{"user_id" => "UOWNER"}} =
             SlackLocalMirror.auth_test("tnt_auth", subject, "fp_1", fetcher)

    assert {:ok, %{"user_id" => "UOWNER"}} =
             SlackLocalMirror.auth_test("tnt_auth", subject, "fp_1", fetcher)

    assert Agent.get(auth_calls, & &1) == 1

    # Different token_fingerprint immediately bypasses the old cache entry.
    assert {:ok, %{"user_id" => "UOWNER"}} =
             SlackLocalMirror.auth_test("tnt_auth", subject, "fp_2", fetcher)

    assert Agent.get(auth_calls, & &1) == 2

    # Missing fingerprint never caches.
    assert {:ok, %{"user_id" => "UOWNER"}} =
             SlackLocalMirror.auth_test("tnt_auth", subject, nil, fetcher)

    assert {:ok, %{"user_id" => "UOWNER"}} =
             SlackLocalMirror.auth_test("tnt_auth", subject, "", fetcher)

    assert Agent.get(auth_calls, & &1) == 4

    # Bot responses are never cached.
    bot_fetcher = fn ->
      Agent.update(auth_calls, &(&1 + 1))
      {:ok, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T123", "bot_id" => "B123"}}
    end

    assert {:ok, %{"bot_id" => "B123"}} =
             SlackLocalMirror.auth_test("tnt_auth", subject, "fp_bot", bot_fetcher)

    assert {:ok, %{"bot_id" => "B123"}} =
             SlackLocalMirror.auth_test("tnt_auth", subject, "fp_bot", bot_fetcher)

    assert Agent.get(auth_calls, & &1) == 6
  end

  test "RecommendationSlackMemberSource.read/4 serves registered public target channels locally and falls back to Slack HTTP for private channels" do
    pub_scope = %{
      "tenant_id" => "tnt_e2e",
      "workspace_id" => "T123",
      "channel_id" => "C_PUB_E2E"
    }

    priv_scope = %{
      "tenant_id" => "tnt_e2e",
      "workspace_id" => "T123",
      "channel_id" => "C_PRIV_E2E"
    }

    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(pub_scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(pub_scope)
    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(priv_scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(priv_scope)

    test_pid = SystemsRuntime.Proc.self()

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      method = Path.basename(uri.path || "")
      params = URI.decode_query(uri.query || "")

      case method do
        "auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T123"}}

        "search.messages" ->
          query = params["query"] || ""
          send(test_pid, {:slack_search, query})

          cond do
            String.starts_with?(query, "<@UOWNER>") ->
              {:ok,
               %{
                 "ok" => true,
                 "messages" => %{
                   "matches" => [
                     %{
                       "text" => "<@UOWNER> heads up in pub",
                       "ts" => "1795020100.000100",
                       "user" => "UALICE",
                       "username" => "alice",
                       "permalink" =>
                         "https://acme.slack.com/archives/C_PUB_E2E/p1795020100000100",
                       "channel" => %{
                         "id" => "C_PUB_E2E",
                         "name" => "pub",
                         "is_channel" => true,
                         "is_private" => false
                       }
                     },
                     %{
                       "text" => "<@UOWNER> heads up in priv",
                       "ts" => "1795020101.000100",
                       "user" => "UALICE",
                       "username" => "alice",
                       "permalink" =>
                         "https://acme.slack.com/archives/C_PRIV_E2E/p1795020101000100",
                       "channel" => %{
                         "id" => "C_PRIV_E2E",
                         "name" => "priv",
                         "is_channel" => true,
                         "is_private" => true
                       }
                     }
                   ]
                 }
               }}

            String.starts_with?(query, "in:#pub ") ->
              flunk("expected verified public channel #pub to be served locally, not via HTTP")

            String.starts_with?(query, "in:#priv ") ->
              {:ok,
               %{
                 "ok" => true,
                 "messages" => %{
                   "matches" => [
                     %{
                       "text" => "Can you review the private release?",
                       "ts" => "1795021900.000100",
                       "user" => "UBOB",
                       "username" => "bob",
                       "permalink" =>
                         "https://acme.slack.com/archives/C_PRIV_E2E/p1795021900000100",
                       "channel" => %{
                         "id" => "C_PRIV_E2E",
                         "name" => "priv",
                         "is_channel" => true,
                         "is_private" => true
                       }
                     }
                   ]
                 }
               }}

            true ->
              {:ok, %{"ok" => true, "messages" => %{"matches" => []}}}
          end

        "users.info" ->
          {:ok, %{"ok" => true, "user" => %{"name" => "owner"}}}

        _ ->
          {:error, :unexpected_url}
      end
    end

    assert {:ok, %{"messages" => %{"matches" => matches}}, _subject} =
             RecommendationSlackMemberSource.read(
               request,
               ~U[2026-11-19 10:00:00Z],
               %{"provider_user_id" => "UOWNER", "provider_workspace_id" => "T123"},
               tenant_id: "tnt_e2e",
               token_fingerprint: "fp_e2e_1",
               targets: %{"channels" => ["pub", "priv"]}
             )

    # ClickHouse search was used for #pub, Slack HTTP was used for #priv.
    assert_received {:reader_search, %{"tenant_id" => "tnt_e2e", "workspace_id" => "T123"},
                     search_opts}

    assert Keyword.get(search_opts, :channel_id) == "C_PUB_E2E"
    assert_received {:slack_search, "in:#priv after:2026-11-17"}

    permalinks = Enum.map(matches, & &1["permalink"])

    assert "https://acme.slack.com/archives/C_PUB_E2E/p1795021500000200?thread_ts=1795020900.000100&cid=C_PUB_E2E" in permalinks
    assert "https://acme.slack.com/archives/C_PRIV_E2E/p1795021900000100" in permalinks
  end

  test "channel_name caches public channels workspace-wide, isolates private channels per member, negative-caches permanent errors, and works without ClickHouse mirror" do
    SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    bump = fn result ->
      fn ->
        Agent.update(calls, &(&1 + 1))
        result
      end
    end

    # Public channel is shared across members in the same workspace.
    assert "comma-ios" ==
             SlackLocalMirror.channel_name(
               "T123",
               "UUSERA",
               "C0BEVT4QPC7",
               bump.({:ok, "comma-ios", :public})
             )

    assert "comma-ios" ==
             SlackLocalMirror.channel_name(
               "T123",
               "UUSERB",
               "C0BEVT4QPC7",
               bump.({:ok, "should-not-run", :public})
             )

    assert Agent.get(calls, & &1) == 1

    # Private channel is isolated to the member who resolved it.
    assert "exec-sync" ==
             SlackLocalMirror.channel_name(
               "T123",
               "UUSERA",
               "C0PRIV00001",
               bump.({:ok, "exec-sync", :private})
             )

    assert "exec-sync" ==
             SlackLocalMirror.channel_name(
               "T123",
               "UUSERA",
               "C0PRIV00001",
               bump.({:ok, "should-not-run", :private})
             )

    assert Agent.get(calls, & &1) == 2

    assert nil ==
             SlackLocalMirror.channel_name(
               "T123",
               "UUSERB",
               "C0PRIV00001",
               bump.(:not_found)
             )

    # Permanent miss is negative-cached for User B, so repeated lookups do not hit Slack.
    assert nil ==
             SlackLocalMirror.channel_name(
               "T123",
               "UUSERB",
               "C0PRIV00001",
               bump.({:ok, "should-not-run", :private})
             )

    assert Agent.get(calls, & &1) == 3

    # Transient errors are never cached.
    assert nil == SlackLocalMirror.channel_name("T123", "UUSERA", "C0TEMP00001", bump.(:error))

    assert "recovered-chan" ==
             SlackLocalMirror.channel_name(
               "T123",
               "UUSERA",
               "C0TEMP00001",
               bump.({:ok, "recovered-chan", :public})
             )

    assert Agent.get(calls, & &1) == 5

    # Raw Slack IDs are rejected as channel names.
    refute SlackLocalMirror.valid_channel_name?("C0BEVT4QPC7", "C0BEVT4QPC7")
    refute SlackLocalMirror.valid_channel_name?("C0OTHER0001", "C0BEVT4QPC7")
    assert SlackLocalMirror.valid_channel_name?("C0BEVT4QPC7", "comma-ios")

    # register_channels and register_directory_channels warm channel_id -> name even without mirror.
    SlackLocalMirror.register_channels("T123", "UUSERA", [
      %{
        "channel" => %{
          "id" => "C0WARM00001",
          "name" => "eng-release",
          "is_channel" => true,
          "is_private" => false
        }
      },
      %{
        "channel" => %{
          "id" => "C0PRIV00002",
          "name" => "founders-only",
          "is_channel" => true,
          "is_private" => true
        }
      },
      %{
        "channel" => %{
          "id" => "D0DM0000001",
          "name" => "UOTHER123",
          "is_im" => true
        }
      }
    ])

    assert {:ok, "eng-release"} ==
             SlackLocalMirror.cached_channel_name("T123", "UUSERB", "C0WARM00001")

    assert {:ok, "founders-only"} ==
             SlackLocalMirror.cached_channel_name("T123", "UUSERA", "C0PRIV00002")

    assert :miss == SlackLocalMirror.cached_channel_name("T123", "UUSERB", "C0PRIV00002")
    assert :miss == SlackLocalMirror.cached_channel_name("T123", "UUSERA", "D0DM0000001")

    SlackLocalMirror.register_directory_channels("T123", "UUSERA", [
      %{
        "id" => "C0DIR000001",
        "name" => "design-crit",
        "is_channel" => true,
        "is_private" => false
      }
    ])

    assert {:ok, "design-crit"} ==
             SlackLocalMirror.cached_channel_name("T123", "UUSERB", "C0DIR000001")
  end

  test "RecommendationSlackMemberSource.read/4 preserves channelName, resolves ID-like names and <#C...> mentions via cached conversations.info, and skips DMs" do
    {:ok, info_calls} = Agent.start_link(fn -> [] end)

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      method = Path.basename(uri.path || "")
      params = URI.decode_query(uri.query || "")

      case method do
        "auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T123"}}

        "search.messages" ->
          query = params["query"] || ""

          cond do
            String.starts_with?(query, "<@UOWNER>") ->
              {:ok,
               %{
                 "ok" => true,
                 "messages" => %{
                   "matches" => [
                     %{
                       "text" => "<@UOWNER> check <#C0BEVT4QPC7> please",
                       "ts" => "1795020100.000100",
                       "user" => "UCATS",
                       "username" => "catsjuice",
                       "permalink" =>
                         "https://afk-ai.slack.com/archives/C0KNOWN0001/p1795020100000100",
                       "channel" => %{
                         "id" => "C0KNOWN0001",
                         "name" => "general",
                         "is_channel" => true,
                         "is_private" => false
                       }
                     },
                     %{
                       "text" => "<@UOWNER> comma 新的 tf 更新了",
                       "ts" => "1795020200.000100",
                       "user" => "UCATS",
                       "username" => "catsjuice",
                       "permalink" =>
                         "https://afk-ai.slack.com/archives/C0BEVT4QPC7/p1795020200000100",
                       "channel" => %{
                         "id" => "C0BEVT4QPC7",
                         "name" => "C0BEVT4QPC7",
                         "is_channel" => true,
                         "is_private" => false
                       }
                     }
                   ]
                 }
               }}

            String.starts_with?(query, "to:me") ->
              {:ok,
               %{
                 "ok" => true,
                 "messages" => %{
                   "matches" => [
                     %{
                       "text" => "hey ping me",
                       "ts" => "1795020300.000100",
                       "user" => "UCATS",
                       "username" => "catsjuice",
                       "permalink" =>
                         "https://afk-ai.slack.com/archives/D0DM0000001/p1795020300000100",
                       "channel" => %{
                         "id" => "D0DM0000001",
                         "name" => "UCATS",
                         "is_im" => true
                       }
                     }
                   ]
                 }
               }}

            true ->
              {:ok, %{"ok" => true, "messages" => %{"matches" => []}}}
          end

        "users.info" ->
          {:ok, %{"ok" => true, "user" => %{"name" => "peng"}}}

        "conversations.info" ->
          Agent.update(info_calls, &[params["channel"] | &1])

          {:ok,
           %{
             "ok" => true,
             "channel" => %{
               "id" => params["channel"],
               "name" => "comma-ios",
               "is_channel" => true,
               "is_private" => false
             }
           }}
      end
    end

    assert {:ok, %{"messages" => %{"matches" => matches}}, _subject} =
             RecommendationSlackMemberSource.read(request, ~U[2026-11-28 13:00:00Z])

    by_url = Map.new(matches, &{&1["permalink"], &1})

    known = by_url["https://afk-ai.slack.com/archives/C0KNOWN0001/p1795020100000100"]
    assert known["channelName"] == "general"
    assert known["userNames"] == %{"UOWNER" => "peng"}
    assert known["channelNames"] == %{"C0BEVT4QPC7" => "comma-ios"}
    assert known["quote"]["lines"] == ["<@UOWNER|peng> check <#C0BEVT4QPC7|comma-ios> please"]

    resolved = by_url["https://afk-ai.slack.com/archives/C0BEVT4QPC7/p1795020200000100"]
    assert resolved["channelName"] == "comma-ios"

    dm = by_url["https://afk-ai.slack.com/archives/D0DM0000001/p1795020300000100"]
    refute Map.has_key?(dm, "channelName")

    # Only C0BEVT4QPC7 needed conversations.info (not C0KNOWN0001 or D0DM0000001).
    assert Agent.get(info_calls, & &1) == ["C0BEVT4QPC7"]

    # A second read hits ETS cache and makes zero additional conversations.info calls.
    assert {:ok, %{"messages" => %{"matches" => _}}, _subject} =
             RecommendationSlackMemberSource.read(request, ~U[2026-11-28 13:05:00Z])

    assert Agent.get(info_calls, & &1) == ["C0BEVT4QPC7"]
  end

  test "does not negative-cache missing_scope user lookups across tokens in the same workspace" do
    assert :error ==
             SlackLocalMirror.classify_user_info(
               {:ok, %{"ok" => false, "error" => "missing_scope"}}
             )

    assert nil ==
             SlackLocalMirror.user_profile("T123", "U0SCOPE1", fn ->
               SlackLocalMirror.classify_user_info(
                 {:ok, %{"ok" => false, "error" => "missing_scope"}}
               )
             end)

    assert :miss == SlackLocalMirror.cached_user_profile("T123", "U0SCOPE1")

    assert %{"name" => "zanwei.guo", "is_bot" => false} =
             SlackLocalMirror.user_profile("T123", "U0SCOPE1", fn ->
               SlackLocalMirror.classify_user_info(
                 {:ok,
                  %{
                    "ok" => true,
                    "user" => %{"profile" => %{"display_name" => "zanwei.guo"}}
                  }}
               )
             end)

    assert {:ok, %{"name" => "zanwei.guo", "is_bot" => false}} =
             SlackLocalMirror.cached_user_profile("T123", "U0SCOPE1")

    assert {:ok, %{"name" => "Claude-Monoid", "is_bot" => true}} =
             SlackLocalMirror.classify_user_info(
               {:ok,
                %{
                  "ok" => true,
                  "user" => %{"is_bot" => true, "profile" => %{"display_name" => "Claude-Monoid"}}
                }}
             )

    # Genuine permanent misses (`user_not_found`) still negative-cache.
    assert nil ==
             SlackLocalMirror.user_profile("T123", "U0GONE1", fn ->
               SlackLocalMirror.classify_user_info(
                 {:ok, %{"ok" => false, "error" => "user_not_found"}}
               )
             end)

    assert :not_found == SlackLocalMirror.cached_user_profile("T123", "U0GONE1")
  end

  test "collects unanswered group DMs (is_mpim) and records botUserIds from users.info" do
    # Pre-cache bot profile so targeted watched-channel ask mentioning only the bot passes through.
    SlackLocalMirror.user_profile("T123", "U0BOT0001", fn ->
      {:ok, %{"name" => "Claude-Monoid", "avatar_url" => nil, "is_bot" => true}}
    end)

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      method = Path.basename(uri.path)
      params = URI.decode_query(uri.query || "")

      case method do
        "auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "UOWNER", "team_id" => "T123"}}

        "search.messages" ->
          query = params["query"] || ""

          cond do
            String.starts_with?(query, "<@UOWNER>") ->
              {:ok,
               %{
                 "ok" => true,
                 "messages" => %{
                   "matches" => [
                     %{
                       "text" => "<@UOWNER> 赶紧开整",
                       "ts" => "1795020150.000100",
                       "user" => "UCATS",
                       "username" => "catsjuice",
                       "permalink" => "https://afk-ai.slack.com/archives/G1/p1795020150000100",
                       "channel" => %{"id" => "G1", "is_mpim" => true}
                     }
                   ]
                 }
               }}

            String.starts_with?(query, "to:me") ->
              {:ok,
               %{
                 "ok" => true,
                 "messages" => %{
                   "matches" => [
                     %{
                       "text" => "1:1 ping",
                       "ts" => "1795020100.000100",
                       "user" => "UCATS",
                       "username" => "catsjuice",
                       "permalink" => "https://afk-ai.slack.com/archives/D1/p1795020100000100",
                       "channel" => %{"id" => "D1", "is_im" => true}
                     },
                     %{
                       "text" => "wireless mic stuck on stop",
                       "ts" => "1795020200.000100",
                       "user" => "UCATS",
                       "username" => "catsjuice",
                       "permalink" => "https://afk-ai.slack.com/archives/G1/p1795020200000100",
                       "channel" => %{"id" => "G1", "is_mpim" => true}
                     },
                     %{
                       "text" => "Already replied",
                       "ts" => "1795020300.000100",
                       "user" => "UOWNER",
                       "username" => "peng",
                       "permalink" => "https://afk-ai.slack.com/archives/G2/p1795020300000100",
                       "channel" => %{"id" => "G2", "is_mpim" => true}
                     },
                     %{
                       "text" => "Earlier unanswered msg in G2",
                       "ts" => "1795020250.000100",
                       "user" => "UCATS",
                       "username" => "catsjuice",
                       "permalink" => "https://afk-ai.slack.com/archives/G2/p1795020250000100",
                       "channel" => %{"id" => "G2", "is_mpim" => true}
                     }
                   ]
                 }
               }}

            String.starts_with?(query, "in:#comma-app") ->
              {:ok,
               %{
                 "ok" => true,
                 "messages" => %{
                   "matches" => [
                     %{
                       "text" => "<@U0BOT0001> why does iMessage have no avatar?",
                       "ts" => "1795020400.000100",
                       "user" => "UOTHER1",
                       "username" => "teammate",
                       "permalink" => "https://afk-ai.slack.com/archives/C1/p1795020400000100",
                       "channel" => %{"id" => "C1", "name" => "comma-app", "is_channel" => true}
                     }
                   ]
                 }
               }}

            true ->
              {:ok, %{"ok" => true, "messages" => %{"matches" => []}}}
          end

        "users.info" ->
          {:ok, %{"ok" => true, "user" => %{"name" => "teammate", "is_bot" => false}}}
      end
    end

    assert {:ok, %{"messages" => %{"matches" => matches}}, _subject} =
             RecommendationSlackMemberSource.read(request, ~U[2026-11-28 13:00:00Z], nil,
               targets: %{"channels" => ["comma-app"], "terms" => []}
             )

    by_url = Map.new(matches, &{&1["permalink"], &1})

    assert by_url["https://afk-ai.slack.com/archives/D1/p1795020100000100"]["memberRelation"] ==
             "direct_message_to_you"

    refute Map.has_key?(
             by_url["https://afk-ai.slack.com/archives/D1/p1795020100000100"],
             "groupDm"
           )

    mpim = by_url["https://afk-ai.slack.com/archives/G1/p1795020200000100"]
    assert mpim["memberRelation"] == "direct_message_to_you"
    assert mpim["groupDm"] == true

    mpim_mention = by_url["https://afk-ai.slack.com/archives/G1/p1795020150000100"]
    assert mpim_mention["memberRelation"] == "mentioned_you"
    refute Map.has_key?(mpim_mention, "groupDm")

    # G2 where UOWNER spoke last is excluded.
    refute Map.has_key?(by_url, "https://afk-ai.slack.com/archives/G2/p1795020250000100")
    refute Map.has_key?(by_url, "https://afk-ai.slack.com/archives/G2/p1795020300000100")

    bot_post = by_url["https://afk-ai.slack.com/archives/C1/p1795020400000100"]
    assert bot_post["memberRelation"] == "posted_where_your_work_is"
    assert bot_post["botUserIds"] == ["U0BOT0001"]
    assert bot_post["userNames"] == %{"U0BOT0001" => "Claude-Monoid"}
  end

  test "ProactiveEvidence.linked/5 with allow_mirror: false bypasses the local Slack mirror" do
    Req.Test.set_req_test_to_shared()
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
      plug: {Req.Test, __MODULE__}
    )

    unless SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      start_supervised!(SalixStore.S3.Fake)
    end

    on_exit(fn ->
      for {app, key, val} <- [
            {:salix_store, :s3_backend, prev_s3},
            {:comma_web, :recommendation_oauth_http_options, prev_http}
          ] do
        if is_nil(val),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, val)
      end
    end)

    channel_id = "CBYPASS#{SystemsRuntime.Proc.unique_integer([:positive])}"
    scope = %{"tenant_id" => "tnt_mirror", "workspace_id" => "T123", "channel_id" => channel_id}
    assert {:ok, _} = SlackMirrorBackfillLedger.claim_channel(scope, 60_000)
    assert :ok = SlackMirrorBackfillLedger.mark_exhausted(scope)
    register_public_channel(scope["channel_id"])

    group_id = "grp_m_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    workspace = %{
      "id" => "wsp_m",
      "owner_user_id" => "usr_m",
      "salix_tenant_id" => "tnt_mirror",
      "default_group_id" => group_id
    }

    conn_id = "sl-m-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(conn_id, %{
        "connection_id" => conn_id,
        "tenant" => "tnt_mirror",
        "provider" => "slack",
        "status" => "active",
        "access_token" => "xoxp-test",
        "scopes" => ["channels:history"],
        "comma_member" => %{"user_id" => "usr_m", "workspace_id" => "wsp_m"},
        "metadata" => %{"metadata" => %{"authed_user_id" => "UOWNER", "team_id" => "T123"}}
      })

    {:ok, binding, nil} =
      Salix.Control.OAuthBindings.put("tnt_mirror", group_id, "slack", "slack", conn_id)

    source = %{
      "appId" => "slack",
      "kind" => "managed_oauth",
      "connectionId" => binding["binding_id"],
      "enabled" => true
    }

    matter = %{
      "toolkit" => "slack",
      "url" =>
        "https://team.slack.com/archives/#{channel_id}/p1795020500000100?thread_ts=1795020000.000100",
      "excerpt" => "ping"
    }

    Req.Test.stub(__MODULE__, fn conn ->
      Req.Test.json(conn, %{
        "ok" => true,
        "messages" => [
          %{"ts" => "1795020000.000100", "user" => "UOWNER", "text" => "root"},
          %{"ts" => "1795020500.000100", "user" => "UALICE", "text" => "Got it, thanks!"},
          %{"ts" => "1795020600.000100", "user" => "UOWNER", "text" => "Live reply"}
        ]
      })
    end)

    assert [%{"kind" => "slack_thread", "replies" => 1, "owner_replied" => false}] =
             CommaWeb.ProactiveEvidence.linked(workspace, "usr_m", [source], matter,
               web: false,
               retry: false
             )

    assert_received {:reader_replies, ^scope, "1795020000.000100", _}

    assert [%{"kind" => "slack_thread", "replies" => 2, "owner_replied" => true}] =
             CommaWeb.ProactiveEvidence.linked(workspace, "usr_m", [source], matter,
               web: false,
               allow_mirror: false,
               retry: false
             )

    SlackLocalMirror.register_directory_channels("T123", "UOWNER", [
      %{"id" => channel_id, "name" => "release", "is_channel" => true, "is_private" => true}
    ])

    for cursor <- ["", "1795020500.000100"] do
      url =
        SlackWebAPI.url("conversations.replies", %{
          "channel" => channel_id,
          "ts" => "1795020000.000100",
          "cursor" => cursor
        })

      assert {:ok, %{"messages" => [_, _, %{"text" => "Live reply"}]}} =
               CommaWeb.RecommendationOAuthSource.member_get(workspace, "usr_m", source, url)
    end

    refute_received {:reader_replies, ^scope, _, _}
  end
end
