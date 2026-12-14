defmodule CommaWeb.OpenThreadsTest do
  use ExUnit.Case, async: true
  alias CommaWeb.OpenThreads

  @start "https://team.slack.com/archives/C1/p1761984000000100"
  @reply "https://team.slack.com/archives/C1/p1761990000000200?thread_ts=1761984000.000100&cid=C1"
  @elsewhere "https://team.slack.com/archives/C2/p1761999000000300"

  defp input do
    OpenThreads.input(
      [
        %{
          "text" => "I'll send Lena the Q3 numbers by Friday",
          "ts" => "1761984000.000100",
          "permalink" => @start
        },
        %{
          "text" => "still on it,  numbers\ntomorrow",
          "ts" => "1761990000.000200",
          "permalink" => @reply
        },
        %{"text" => "lunch?", "ts" => "1761999000.000300", "permalink" => @elsewhere}
      ],
      [],
      "pengx"
    )
  end

  test "a thread keeps only cited evidence, keyed by its Slack thread" do
    answer = %{
      "threads" => [
        %{
          "kind" => "promised",
          "status" => "open",
          "summary" => "Send Lena the Q3 numbers",
          "counterpart" => "Lena",
          "due" => "2025-11-07",
          # A newer message of another thread is not this thread's evidence.
          "evidence" => [@reply, @start, @elsewhere]
        },
        # A made-up permalink is no evidence.
        %{
          "kind" => "asked",
          "status" => "open",
          "summary" => "Invented",
          "counterpart" => nil,
          "due" => "Friday",
          "evidence" => ["https://team.slack.com/archives/C9/p1"]
        }
      ]
    }

    assert {:ok, [thread]} = OpenThreads.build(answer, input())

    # The reply and the thread start key the same thread; the newest gives the link.
    assert thread["thread_key"] == "slack:C1/1761984000.000100"
    assert thread["url"] == @reply
    assert thread["quote"] == "still on it, numbers tomorrow"
    assert thread["due_on"] == ~D[2025-11-07]
    assert thread["evidence_at"] == ~U[2025-11-01 09:40:00.000000Z]
    assert OpenThreads.thread_key(@start) == thread["thread_key"]

    assert {:error, :invalid_open_threads} = OpenThreads.build(%{"entries" => []}, input())
  end

  test "new messages split into batches that each fit, so every message reaches the model" do
    message = fn n, text -> %{"text" => text, "ts" => "#{n}.0", "permalink" => "p#{n}"} end
    many = for n <- 1..70, do: message.(n, String.duplicate("x", 500))
    # Too large alone, in multi-byte graphemes: a family emoji is 25 bytes.
    huge =
      message.(71, String.duplicate("👨‍👩‍👧‍👦", 1_200))
      |> Map.put("thread", String.duplicate("线", 1_200))
      |> Map.put("replies", [%{"text" => "z"}])

    batches = OpenThreads.batches(many ++ [huge])

    assert Enum.map(List.flatten(batches), & &1["ts"]) == Enum.map(many ++ [huge], & &1["ts"])

    for batch <- batches do
      assert length(batch) <= 60
      # Each batch reaches the model whole: the input keeps every message.
      sent = OpenThreads.input(batch, [], "member")["ownMessages"]
      assert Enum.map(sent, & &1["ts"]) == Enum.map(batch, & &1["ts"])
    end

    # A message too large alone loses its replies and is cut to valid text.
    cut = List.last(List.last(batches))
    refute Map.has_key?(cut, "replies")
    assert String.valid?(cut["text"]) and cut["text"] != ""
    assert byte_size(Jason.encode!(cut)) <= 24_000
  end

  test "Slack member read paginates past one chatty thread and keeps more than ten distinct threads and DMs" do
    alias CommaWeb.RecommendationSlackMemberSource

    page_1_threads =
      for i <- 1..15 do
        %{
          "text" => "noisy reply #{i}",
          "user" => "UOTHER",
          "ts" => "1761990#{String.pad_leading("#{i}", 3, "0")}.000100",
          "channel" => %{"id" => "C1"},
          "permalink" =>
            "https://team.slack.com/archives/C1/p1761990#{i}?thread_ts=1761900001.000100"
        }
      end

    page_2_threads =
      for t <- 2..16 do
        %{
          "text" => "waiting on you in thread #{t}",
          "user" => "UOTHER",
          "ts" => "1761980#{String.pad_leading("#{t}", 3, "0")}.000100",
          "channel" => %{"id" => "C1"},
          "permalink" =>
            "https://team.slack.com/archives/C1/p1761980#{t}?thread_ts=1761900#{String.pad_leading("#{t}", 3, "0")}.000100"
        }
      end

    dms =
      for d <- 1..14 do
        %{
          "text" => "dm #{d}",
          "user" => "U#{d}",
          "ts" => "1761970#{String.pad_leading("#{d}", 3, "0")}.000100",
          "channel" => %{"id" => "D#{d}", "is_im" => true},
          "permalink" => "https://team.slack.com/archives/D#{d}/p1761970#{d}"
        }
      end

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case {uri.path, params["query"], params["page"]} do
        {"/api/auth.test", _, _} ->
          {:ok, %{"ok" => true, "user_id" => "UME1", "team_id" => "T1"}}

        {"/api/search.messages", "<@UME1>" <> _, _} ->
          {:ok, %{"ok" => true, "messages" => %{"matches" => [], "paging" => %{"pages" => 1}}}}

        {"/api/search.messages", "to:me" <> _, "1"} ->
          {:ok, %{"ok" => true, "messages" => %{"matches" => dms, "paging" => %{"pages" => 1}}}}

        {"/api/search.messages", "is:thread" <> _, "1"} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{"matches" => page_1_threads, "paging" => %{"pages" => 2}}
           }}

        {"/api/search.messages", "is:thread" <> _, "2"} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{"matches" => page_2_threads, "paging" => %{"pages" => 2}}
           }}

        {"/api/search.messages", "from:<@UME1>" <> _, _} ->
          {:ok, %{"ok" => true, "messages" => %{"matches" => [], "paging" => %{"pages" => 1}}}}

        {"/api/users.info", _, _} ->
          {:ok, %{"ok" => false, "error" => "user_not_found"}}

        {"/api/conversations.info", _, _} ->
          {:ok,
           %{
             "ok" => true,
             "channel" => %{
               "id" => params["channel"],
               "name" => "eng",
               "is_channel" => true,
               "is_private" => false
             }
           }}
      end
    end

    assert {:ok, %{"messages" => %{"matches" => matches}}, _subject} =
             RecommendationSlackMemberSource.read(request, ~U[2026-11-19 00:00:00Z])

    by_rel = Enum.group_by(matches, & &1["memberRelation"])
    assert length(by_rel["direct_message_to_you"]) == 14
    assert length(by_rel["replied_in_your_thread"]) == 16
  end

  test "own_messages paginates until since_ts and thread_news falls back to channel replies" do
    alias CommaWeb.RecommendationSlackMemberSource

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case {uri.path, params["page"]} do
        {"/api/auth.test", _} ->
          {:ok, %{"ok" => true, "user_id" => "UME1", "team_id" => "T1", "user" => "me"}}

        {"/api/search.messages", "1"} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "user" => "UME1",
                   "text" => "newest",
                   "ts" => "1761990300.000100",
                   "channel" => %{"id" => "C1", "name" => "eng"},
                   "permalink" => "https://team.slack.com/archives/C1/p1761990300000100"
                 }
               ],
               "paging" => %{"pages" => 3}
             }
           }}

        {"/api/search.messages", "2"} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "user" => "UME1",
                   "text" => "just after cursor",
                   "ts" => "1761990200.000100",
                   "channel" => %{"id" => "C1", "name" => "eng"},
                   "permalink" => "https://team.slack.com/archives/C1/p1761990200000100"
                 },
                 %{
                   "user" => "UME1",
                   "text" => "at cursor",
                   "ts" => "1761990100.000100",
                   "channel" => %{"id" => "C1", "name" => "eng"},
                   "permalink" => "https://team.slack.com/archives/C1/p1761990100000100"
                 }
               ],
               "paging" => %{"pages" => 3}
             }
           }}

        {"/api/conversations.replies", _} ->
          # Only the root post itself, no thread replies.
          {:ok,
           %{
             "ok" => true,
             "messages" => [%{"user" => "UME1", "ts" => "1761990200.000100", "text" => "root"}]
           }}

        {"/api/conversations.history", _} ->
          # Slack history returns newest first; a reply in another thread is ignored.
          {:ok,
           %{
             "ok" => true,
             "messages" => [
               %{
                 "user" => "UOTHER",
                 "ts" => "1761990260.000100",
                 "thread_ts" => "1761900000.000100",
                 "text" => "other thread"
               },
               %{
                 "user" => "UOTHER",
                 "ts" => "1761990250.000100",
                 "text" => "Answered directly in channel"
               }
             ]
           }}
      end
    end

    # Stops at page 2 once `since_ts` is reached (page 3 would fail CaseClauseError if called).
    assert {:ok, own, _subject} =
             RecommendationSlackMemberSource.own_messages(
               request,
               ~U[2026-11-19 00:00:00Z],
               nil,
               since_ts: "1761990100.000100"
             )

    assert Enum.map(own, & &1["text"]) == ["newest", "just after cursor", "at cursor"]

    assert {:ok, %{"t1" => [%{"from" => "other", "text" => "Answered directly in channel"}]}} =
             RecommendationSlackMemberSource.thread_news(request, %{
               "t1" => {"C1", "1761990200.000100", "1761990200.000100"}
             })
  end

  test "discover_batches pauses cleanly at the time budget, advancing cursor only through completed oldest-first batches" do
    batch_1 = [
      %{"ts" => "1761984000.000100", "text" => "oldest", "permalink" => @start},
      %{"ts" => "1761984100.000100", "text" => "second", "permalink" => @reply}
    ]

    batch_2 = [
      %{"ts" => "1761985000.000100", "text" => "third", "permalink" => @elsewhere}
    ]

    batch_3 = [
      %{"ts" => "1761986000.000100", "text" => "newest", "permalink" => "p4"}
    ]

    # Simulated monotonic clock: idx=1 checks 150 (<200), idx=2 checks 250 (>=200).
    {:ok, clock} = Agent.start_link(fn -> [150, 250] end)

    now_fun = fn ->
      Agent.get_and_update(clock, fn
        [h | t] -> {h, t}
        [] -> {999, []}
      end)
    end

    assert {:ok, entries, processed_until, true} =
             OpenThreads.discover_batches(
               [batch_1, batch_2, batch_3],
               200,
               fn batch -> {:ok, [%{"batch_first" => hd(batch)["text"]}]} end,
               now_fun
             )

    assert entries == [%{"batch_first" => "oldest"}, %{"batch_first" => "third"}]
    assert processed_until == "1761985000.000100"

    # A model failure still halts with error and moves no cursor.
    assert {:error, :model_timed_out} =
             OpenThreads.discover_batches(
               [batch_1, batch_2],
               500,
               fn
                 ^batch_1 -> {:ok, [%{"batch_first" => "oldest"}]}
                 ^batch_2 -> {:error, :model_timed_out}
               end,
               fn -> 100 end
             )
  end

  test "closed_previous closes a flat-channel open thread only with a strictly newer own message in the same channel" do
    prev_open = %Comma.Data.OpenThread{
      id: "ot-1",
      kind: "promised",
      status: "open",
      summary: "Upload Chromium base to R2 and reply with repo URL",
      url: "https://team.slack.com/archives/C0BEVT4QPC7/p1796548000000100"
    }

    prev_other_channel = %Comma.Data.OpenThread{
      id: "ot-2",
      kind: "promised",
      status: "open",
      summary: "Review billing doc",
      url: "https://team.slack.com/archives/C0OTHER9999/p1796548000000100"
    }

    same_channel_newer = "https://team.slack.com/archives/C0BEVT4QPC7/p1796556000000200"
    same_channel_older = "https://team.slack.com/archives/C0BEVT4QPC7/p1796540000000050"
    wrong_channel_newer = "https://team.slack.com/archives/C0RANDOM000/p1796557000000300"

    input =
      OpenThreads.input(
        [
          %{
            "text" => "已经上传完 R2，仓库地址在 github.com/AFK-surf/chromium-engine",
            "ts" => "1796556000.000200",
            "permalink" => same_channel_newer
          },
          %{
            "text" => "earlier message before the promise",
            "ts" => "1796540000.000050",
            "permalink" => same_channel_older
          },
          %{
            "text" => "done in another channel",
            "ts" => "1796557000.000300",
            "permalink" => wrong_channel_newer
          }
        ],
        [prev_open, prev_other_channel],
        "peng"
      )

    assert Enum.map(input["previous"], & &1["id"]) == ["ot-1", "ot-2"]

    answer = %{
      "threads" => [],
      "closed" => [
        # Valid: same channel + strictly newer own message.
        %{"id" => "ot-1", "evidence" => same_channel_newer},
        # Invalid: message in a different channel.
        %{"id" => "ot-2", "evidence" => wrong_channel_newer},
        # Invalid: older own message cannot close a newer promise.
        %{"id" => "ot-2", "evidence" => same_channel_older},
        # Invalid: hallucinated permalink not in ownMessages.
        %{
          "id" => "ot-2",
          "evidence" => "https://team.slack.com/archives/C0OTHER9999/p1796599000000999"
        },
        # Invalid: unknown previous ID.
        %{"id" => "ot-missing", "evidence" => same_channel_newer}
      ]
    }

    assert [
             %{
               id: "ot-1",
               url: ^same_channel_newer,
               quote: "已经上传完 R2，仓库地址在 github.com/AFK-surf/chromium-engine",
               evidence_at: ~U[2026-12-06 11:20:00.000000Z],
               checked_ts: "1796556000.000200"
             }
           ] = OpenThreads.closed_previous(answer, input)

    # Omitting "closed" stays backward compatible.
    assert OpenThreads.closed_previous(%{"threads" => []}, input) == []
  end

  test "discover_batches_with_state carries batch-1 promises into batch-2 previous and resolves them with closing evidence" do
    promise_url = "https://team.slack.com/archives/C0BEVT4QPC7/p1796543723000100"
    handover_url = "https://team.slack.com/archives/C0BEVT4QPC7/p1796547060000200"
    persisted_url = "https://team.slack.com/archives/C0BEVT4QPC7/p1796540000000100"
    persisted_done_url = "https://team.slack.com/archives/C0BEVT4QPC7/p1796549000000300"

    persisted_open = %Comma.Data.OpenThread{
      id: "persisted-win-tool",
      thread_key: "slack:C0BEVT4QPC7/1796540000.000100",
      kind: "promised",
      status: "open",
      summary: "Share Windows build helper",
      url: persisted_url,
      evidence_at: ~U[2026-12-06 06:53:20.000000Z]
    }

    batch_1 = [
      %{
        "ts" => "1796543723.000100",
        "text" => "今天把 Chromium 基座上传 R2",
        "permalink" => promise_url
      }
    ]

    batch_2 = [
      %{
        "ts" => "1796547060.000200",
        "text" => "R2 上传好了，仓库 https://github.com/AFK-surf/zan",
        "permalink" => handover_url
      },
      %{
        "ts" => "1796549000.000300",
        "text" => "Windows 构建脚本也发群里了",
        "permalink" => persisted_done_url
      }
    ]

    batch_3 = [
      %{
        "ts" => "1796552000.000400",
        "text" => "中午吃啥",
        "permalink" => "https://team.slack.com/archives/C0BEVT4QPC7/p1796552000000400"
      }
    ]

    seen_previous_ids = Agent.start_link(fn -> [] end) |> elem(1)

    extract_fun = fn batch, current_open ->
      inp = OpenThreads.input(batch, current_open, "peng")
      prev_ids = Enum.map(inp["previous"], & &1["id"])
      Agent.update(seen_previous_ids, &(&1 ++ [prev_ids]))

      answer =
        case hd(batch)["ts"] do
          "1796543723.000100" ->
            %{
              "threads" => [
                %{
                  "kind" => "promised",
                  "status" => "open",
                  "summary" => "上传 Chromium 基座到 R2",
                  "counterpart" => "zanwei",
                  "evidence" => [promise_url]
                }
              ],
              "closed" => []
            }

          "1796547060.000200" ->
            pending_r2 =
              Enum.find(inp["previous"], &(&1["summary"] == "上传 Chromium 基座到 R2"))

            assert is_map(pending_r2)

            %{
              "threads" => [],
              "closed" => [
                %{"id" => pending_r2["id"], "evidence" => handover_url},
                %{"id" => "persisted-win-tool", "evidence" => persisted_done_url}
              ]
            }

          _ ->
            %{"threads" => [], "closed" => []}
        end

      {:ok, entries} = OpenThreads.build(answer, inp)
      {:ok, entries, OpenThreads.closed_previous(answer, inp)}
    end

    assert {:ok, [r2_entry], [persisted_closure], "1796552000.000400", false} =
             OpenThreads.discover_batches_with_state(
               [batch_1, batch_2, batch_3],
               [persisted_open],
               10_000,
               extract_fun,
               fn -> 0 end
             )

    # Batch 1's R2 promise was carried into Batch 2 and resolved with the handover link + time.
    assert r2_entry["status"] == "resolved"
    assert r2_entry["url"] == handover_url
    assert r2_entry["quote"] =~ "github.com/AFK-surf/zan"
    assert r2_entry["evidence_at"] == ~U[2026-12-06 08:51:00.000000Z]

    # Persisted thread returned rich closing evidence.
    assert persisted_closure.id == "persisted-win-tool"
    assert persisted_closure.url == persisted_done_url
    assert persisted_closure.evidence_at == ~U[2026-12-06 09:23:20.000000Z]

    # Batch 3 no longer carries either closed thread in `previous`.
    [b1_prev, b2_prev, b3_prev] = Agent.get(seen_previous_ids, & &1)
    assert b1_prev == ["persisted-win-tool"]
    assert length(b2_prev) == 2
    assert b3_prev == []
  end

  test "own_messages skips thread and channel enrichment when no messages are newer than since_ts and due_for_tracking gates 12-hour cadence" do
    alias CommaWeb.RecommendationSlackMemberSource

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)

      case uri.path do
        "/api/auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "UME1", "team_id" => "T1", "user" => "me"}}

        "/api/search.messages" ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "user" => "UME1",
                   "text" => "already processed",
                   "ts" => "1761990100.000100",
                   "channel" => %{"id" => "C1"},
                   "permalink" => "https://team.slack.com/archives/C1/p1761990100000100"
                 }
               ],
               "paging" => %{"pages" => 1}
             }
           }}
      end
    end

    # Calling conversations.replies or conversations.info would crash with CaseClauseError.
    assert {:ok, [_], _} =
             RecommendationSlackMemberSource.own_messages(
               request,
               ~U[2026-11-19 00:00:00Z],
               nil,
               replies: true,
               since_ts: "1761990100.000100"
             )

    now = ~U[2026-12-07 06:00:00Z]
    assert OpenThreads.due_for_tracking?(%Comma.Data.OpenThread{tracked_at: nil}, now)

    refute OpenThreads.due_for_tracking?(
             %Comma.Data.OpenThread{tracked_at: DateTime.add(now, -3_600, :second)},
             now
           )

    assert OpenThreads.due_for_tracking?(
             %Comma.Data.OpenThread{tracked_at: DateTime.add(now, -12 * 3_600, :second)},
             now
           )
  end

  test "thread_news falls back to 1-hour channel history only on first check of a public channel root post" do
    alias CommaWeb.RecommendationSlackMemberSource

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case {uri.path, params["channel"]} do
        {"/api/auth.test", _} ->
          {:ok, %{"ok" => true, "user_id" => "UME1", "team_id" => "T1"}}

        {"/api/conversations.replies", "C_FIRST"} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => [
               %{"user" => "UME1", "ts" => "1796540000.000100", "text" => "will upload"}
             ]
           }}

        {"/api/conversations.history", "C_FIRST"} ->
          {oldest_s, _} = Integer.parse(params["oldest"])
          assert String.to_integer(params["latest"]) - oldest_s == 3_600
          assert params["limit"] == "15"

          {:ok,
           %{
             "ok" => true,
             "messages" => [
               %{
                 "user" => "UME1",
                 "ts" => "1796541200.000200",
                 "text" => "uploaded within the hour"
               }
             ]
           }}

        {"/api/conversations.replies", ch} when ch in ["C_RECHECK", "G_PRIV"] ->
          {:ok,
           %{
             "ok" => true,
             "messages" => [
               %{"user" => "UME1", "ts" => "1796540000.000100", "text" => "flat root"}
             ]
           }}
      end
    end

    assert {:ok, result} =
             RecommendationSlackMemberSource.thread_news(request, %{
               "first_check" => {"C_FIRST", "1796540000.000100", "1796540000.000100"},
               # Repeated check (`since > thread`) and non-C channel must not query conversations.history.
               "recheck" => {"C_RECHECK", "1796540000.000100", "1796540600.000100"},
               "private_group" => {"G_PRIV", "1796540000.000100", "1796540000.000100"}
             })

    assert result["first_check"] == [
             %{
               "ts" => "1796541200.000200",
               "from" => "you",
               "text" => "uploaded within the hour"
             }
           ]

    assert result["recheck"] == []
    assert result["private_group"] == []
  end

  test "partition_verification advances checked only for judged threads and handles Slack outages safely" do
    now = ~U[2026-12-07 02:38:00Z]

    mk = fn id ->
      %Comma.Data.OpenThread{
        id: id,
        kind: "promised",
        status: "open",
        summary: "Thread #{id}",
        url: "https://team.slack.com/archives/C1/p" <> id,
        evidence_at: DateTime.add(now, -3_600, :second)
      }
    end

    targets =
      Enum.map(
        ~w(still_quiet judged_open judged_closed unjudged_news unreadable github_post_merge github_pr_review),
        mk
      )

    read_ok =
      {:ok,
       %{
         "still_quiet" => [],
         "judged_open" => [%{"ts" => "100.1", "from" => "other", "text" => "any update?"}],
         "judged_closed" => [%{"ts" => "100.2", "from" => "you", "text" => "done and uploaded"}],
         "unjudged_news" => [%{"ts" => "100.3", "from" => "you", "text" => "maybe done"}],
         "github_post_merge" => [],
         "github_pr_review" => []
       }}

    github_evidence = %{
      "github_post_merge" => [
        %{
          "url" => "https://github.com/AFK-surf/Cue/pull/7621",
          "state" => "closed",
          "merged" => true
        }
      ],
      "github_pr_review" => [
        %{
          "url" => "https://github.com/AFK-surf/Cue/pull/7622",
          "state" => "closed",
          "merged" => true
        }
      ]
    }

    # Merged GitHub PRs are NEVER force-closed without model verification: both
    # github_post_merge and github_pr_review reach judge_fun with Slack messages intact;
    # judge keeps post-merge release obligation open and closes the PR review obligation.
    result =
      OpenThreads.partition_verification(targets, github_evidence, read_ok, fn news, _tracked ->
        assert Map.has_key?(news, "github_post_merge")
        assert Map.has_key?(news, "github_pr_review")
        refute Map.has_key?(news, "still_quiet")

        {
          ["judged_open", "judged_closed", "github_post_merge", "github_pr_review"],
          ["judged_closed", "github_pr_review"]
        }
      end)

    assert Enum.sort(result.closed_ids) == ["github_pr_review", "judged_closed"]
    refute "github_post_merge" in result.closed_ids
    assert "github_post_merge" in result.read_ids
    assert result.checked == %{"judged_open" => "100.1", "judged_closed" => "100.2"}

    # build_verification_input forwards live linked GitHub state alongside Slack messages.
    ver_input =
      OpenThreads.build_verification_input(
        %{"github_post_merge" => [%{"from" => "other", "text" => "merged! ready for release?"}]},
        Map.new(targets, &{&1.id, &1}),
        github_evidence
      )

    assert [%{"id" => "github_post_merge", "linked" => [%{"merged" => true}], "messages" => [_]}] =
             ver_input["items"]

    outage =
      OpenThreads.partition_verification(
        targets,
        github_evidence,
        {:error, :slack_unavailable},
        fn _, _ ->
          {[], []}
        end
      )

    assert outage.read_ids == []
    assert outage.closed_ids == []
  end

  test "Slack member read filters replied threads and DMs without emitting auto-handled side-channel or dropping flat mpim @mentions on small talk" do
    alias CommaWeb.{RecommendationSlackMemberSource, RecommendationSourceCollector}

    replied_thread_url =
      "https://team.slack.com/archives/C1/p1796540000000100?thread_ts=1796539000.000100&cid=C1"

    replied_dm_url = "https://team.slack.com/archives/D1/p1796540000000200"
    flat_mention_url = "https://team.slack.com/archives/C_FLAT/p1796540000000300"

    flat_mention = %{
      "user" => "UOTHER",
      "username" => "zanwei",
      "ts" => "1796540000.000300",
      "channel" => %{"id" => "C_FLAT", "is_mpim" => true},
      "text" => "<@UME1> 仓库地址发一下",
      "permalink" => flat_mention_url
    }

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case {uri.path, params["query"]} do
        {"/api/auth.test", _} ->
          {:ok, %{"ok" => true, "user_id" => "UME1", "team_id" => "T1"}}

        {"/api/search.messages", "<@UME1>" <> _} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [flat_mention],
               "paging" => %{"pages" => 1}
             }
           }}

        {"/api/search.messages", "to:me" <> _} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 # Also returned by to:me in the mpim: mentions branch must still keep it.
                 flat_mention,
                 %{
                   "user" => "UOTHER",
                   "username" => "lena",
                   "ts" => "1796540000.000200",
                   "channel" => %{"id" => "D1", "is_im" => true},
                   "text" => "can you check staging?",
                   "permalink" => replied_dm_url
                 }
               ],
               "paging" => %{"pages" => 1}
             }
           }}

        {"/api/search.messages", "is:thread" <> _} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "user" => "UOTHER",
                   "username" => "maya",
                   "ts" => "1796540000.000100",
                   "channel" => %{"id" => "C1"},
                   "text" => "still blocked on R2?",
                   "permalink" => replied_thread_url
                 }
               ],
               "paging" => %{"pages" => 1}
             }
           }}

        {"/api/search.messages", "from:<@UME1>" <> _} ->
          {:ok,
           %{
             "ok" => true,
             "messages" => %{
               "matches" => [
                 %{
                   "user" => "UME1",
                   "ts" => "1796540500.000100",
                   "channel" => %{"id" => "C1"},
                   "text" => "uploaded and unblocked",
                   "permalink" =>
                     "https://team.slack.com/archives/C1/p1796540500000100?thread_ts=1796539000.000100&cid=C1"
                 },
                 %{
                   "user" => "UME1",
                   "ts" => "1796540600.000200",
                   "channel" => %{"id" => "D1", "is_im" => true},
                   "text" => "checked, looks good",
                   "permalink" => "https://team.slack.com/archives/D1/p1796540600000200"
                 },
                 %{
                   "user" => "UME1",
                   "ts" => "1796540700.000300",
                   "channel" => %{"id" => "C_FLAT", "is_mpim" => true},
                   "text" => "哈哈",
                   "permalink" => "https://team.slack.com/archives/C_FLAT/p1796540700000300"
                 }
               ],
               "paging" => %{"pages" => 1}
             }
           }}

        {"/api/users.info", _} ->
          {:ok, %{"ok" => false, "error" => "user_not_found"}}

        {"/api/conversations.info", _} ->
          {:ok,
           %{
             "ok" => true,
             "channel" => %{
               "id" => params["channel"],
               "name" => "eng",
               "is_channel" => true,
               "is_private" => false
             }
           }}
      end
    end

    assert {:ok, data, subject} =
             RecommendationSlackMemberSource.read(request, ~U[2026-12-07 02:38:00Z])

    assert Enum.map(data["messages"]["matches"], & &1["permalink"]) == [flat_mention_url]
    refute Map.has_key?(data, :resolved_urls)

    source = %{"connectionId" => "slack-1", "appId" => "slack", "appName" => "Slack"}

    assert {:ok, fact, []} =
             RecommendationSourceCollector.member_fact(
               source,
               data,
               subject,
               ~U[2026-12-07 02:38:00Z]
             )

    evidence_urls = Comma.Recommendations.source_evidence([fact])["slack-1"]
    assert flat_mention_url in evidence_urls
    refute replied_thread_url in evidence_urls
    refute replied_dm_url in evidence_urls
  end

  test "partition_verification only marks quiet or judged threads as read so LLM failures retry instead of waiting 12h" do
    t_quiet = %Comma.Data.OpenThread{id: "t-quiet", summary: "No new replies"}
    t_judged = %Comma.Data.OpenThread{id: "t-judged", summary: "Judged still open"}
    t_unjudged = %Comma.Data.OpenThread{id: "t-unjudged", summary: "LLM timed out"}

    read_result =
      {:ok,
       %{
         "t-quiet" => [],
         "t-judged" => [%{"ts" => "1796900100.000100", "text" => "Still checking"}],
         "t-unjudged" => [%{"ts" => "1796900200.000100", "text" => "Done!"}]
       }}

    # Judge returns only t-judged (simulating t-unjudged omitted / timed out).
    result =
      OpenThreads.partition_verification(
        [t_quiet, t_judged, t_unjudged],
        [],
        read_result,
        fn _news, _tracked -> {["t-judged"], []} end
      )

    assert Enum.sort(result.read_ids) == ["t-judged", "t-quiet"]
    refute "t-unjudged" in result.read_ids
    assert result.checked == %{"t-judged" => "1796900100.000100"}
  end

  test "Comma.OpenThreads supports assigned kind while Slack own-message extraction stays scoped to outgoing kinds" do
    assert "assigned" in Comma.OpenThreads.kinds()
    refute "assigned" in Comma.OpenThreads.extraction_kinds()

    enum =
      get_in(
        CommaWeb.RecommendationRenderer.open_threads_schema(),
        ["properties", "threads", "items", "properties", "kind", "enum"]
      )

    assert enum == Comma.OpenThreads.extraction_kinds()
  end
end
