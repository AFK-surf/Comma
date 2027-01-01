defmodule SalixIM.SlackLoopReadTest do
  @moduledoc """
  Slack history and replies reads as a background Loop makes them: a Loop
  reads only a non-archived channel the bot is still in, checked with Slack
  before any mirror or Slack read; and `compact: true` pages of bounded
  metadata on both the mirror and the Slack HTTP path.
  """
  use SystemsClock.Case, async: false

  import Plug.Conn

  alias SalixIM.Provider.Slack
  alias SalixIM.TestSupport.BanditServer
  alias SalixStore.{Repo, SlackMirrorOutbox}

  @tool_context_key :salix_im_provider_tool_context
  @refusal {:error, "channel not available for loop read"}

  defmodule SlackLoopback do
    use Plug.Builder

    plug(Plug.Parsers, parsers: [:urlencoded])
    plug(:dispatch)

    defp dispatch(conn, _opts) do
      owner = SystemsRuntime.fetch_env!(:salix_im, :slack_loop_read_test_owner)
      SystemsRuntime.Proc.send(owner, {:slack_http, conn.request_path, conn.body_params})

      case SystemsRuntime.fetch_env!(:salix_im, :slack_loop_read_test_handler).(
             conn.request_path,
             conn.body_params
           ) do
        {status, headers, body} when is_integer(status) and is_list(headers) and is_map(body) ->
          conn
          |> put_resp_headers(headers)
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(body))

        {status, headers, body}
        when is_integer(status) and is_list(headers) and is_binary(body) ->
          conn
          |> put_resp_headers(headers)
          |> send_resp(status, body)

        {status, body} when is_integer(status) and is_map(body) ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(body))

        {status, body} when is_integer(status) and is_binary(body) ->
          send_resp(conn, status, body)

        body ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(body))
      end
    end

    defp put_resp_headers(conn, headers) do
      Enum.reduce(headers, conn, fn {key, value}, acc -> put_resp_header(acc, key, value) end)
    end
  end

  defmodule FakeTaskLoops do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskLoops

    @impl true
    def request_task_loop(_attrs), do: {:error, :loops_unavailable}

    @impl true
    def task_loops(group_id, conversation_ids) do
      case SystemsRuntime.get_env(:salix_im, :slack_loop_read_test_task_loops_handler) do
        fun when is_function(fun, 2) -> fun.(group_id, conversation_ids)
        _other -> {:ok, %{}}
      end
    end

    @impl true
    def end_task_loops(_group_id, _conversation_id, _reason), do: :ok

    @impl true
    def delete_task_loops(_group_id, _conversation_id), do: {:ok, 0}
  end

  defmodule Mirror do
    @moduledoc false
    def record_batch(_rows), do: :ok
    def record_reaction_batch(_rows), do: :ok
    def record_pin_batch(_rows), do: :ok
    def record_metadata_batch(_rows), do: :ok
  end

  # Serves the messages the test set, at most `limit` of them.
  defmodule Reader do
    @moduledoc false
    alias SalixIM.SlackMessageMirror.Row

    def history(scope, opts), do: page(:history, scope, nil, opts)
    def replies(scope, root_ts, opts), do: page(:replies, scope, root_ts, opts)

    def search(scope, opts) do
      owner = SystemsRuntime.fetch_env!(:salix_im, :slack_loop_read_test_owner)
      SystemsRuntime.Proc.send(owner, {:mirror_read, :search, opts})
      SystemsRuntime.Proc.send(owner, {:mirror_scope, scope, nil})

      case SystemsRuntime.get_env(:salix_im, :slack_loop_read_test_search_handler) do
        fun when is_function(fun, 2) ->
          fun.(scope, opts)

        _other ->
          messages = SystemsRuntime.fetch_env!(:salix_im, :slack_loop_read_test_messages)
          limit = Keyword.fetch!(opts, :limit)
          page = Enum.take(messages, limit)
          has_more? = length(messages) > limit

          next_cursor =
            if has_more? do
              last = List.last(page)
              {:ok, ts_us} = Row.slack_ts_micros(last["ts"])
              {ts_us, last["channel"] || Keyword.get(opts, :channel_id)}
            end

          {:ok, %{messages: page, next_cursor: next_cursor, has_more?: has_more?}}
      end
    end

    defp page(kind, scope, root_ts, opts) do
      owner = SystemsRuntime.fetch_env!(:salix_im, :slack_loop_read_test_owner)
      SystemsRuntime.Proc.send(owner, {:mirror_read, kind, opts})
      SystemsRuntime.Proc.send(owner, {:mirror_scope, scope, root_ts})

      messages = SystemsRuntime.fetch_env!(:salix_im, :slack_loop_read_test_messages)
      limit = Keyword.fetch!(opts, :limit)

      {:ok,
       %{
         messages: Enum.take(messages, limit),
         next_cursor: if(length(messages) > limit, do: "mirror-cursor"),
         has_more?: length(messages) > limit
       }}
    end
  end

  setup do
    keys =
      ~w(slack_message_mirror_mod slack_message_mirror_reader_mod slack_api_base_url slack_loop_read_test_owner slack_loop_read_test_handler slack_loop_read_test_messages slack_loop_read_test_search_handler task_loops_mod slack_loop_read_test_task_loops_handler)a

    previous = Map.new(keys, &{&1, SystemsRuntime.get_env(:salix_im, &1)})
    previous_context = Process.get(@tool_context_key)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_im, key)
        {key, value} -> SystemsRuntime.put_env(:salix_im, key, value)
      end)

      Repo.query!("DELETE FROM slack_semantic.search_windows WHERE tenant_id = 'ten1_loop'")
    end)

    {:ok, _} = Application.ensure_all_started(:req)
    SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_owner, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)
    SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, [message(1)])
    SystemsRuntime.delete_env(:salix_im, :slack_loop_read_test_search_handler)
    SystemsRuntime.delete_env(:salix_im, :slack_loop_read_test_task_loops_handler)
    serve_slack(channel_info(%{}))
    Repo.query!("DELETE FROM slack_mirror_outbox")
    Repo.query!("DELETE FROM slack_semantic.search_windows WHERE tenant_id = 'ten1_loop'")

    on_exit(fn ->
      if previous_context,
        do: Process.put(@tool_context_key, previous_context),
        else: Process.delete(@tool_context_key)
    end)

    :ok
  end

  describe "a Loop's read" do
    test "reads a channel the bot is in, for a Loop with or without a creator" do
      private = channel_info(%{"is_channel" => false, "is_group" => true, "is_private" => true})

      for context <- [loop_context(:creator), loop_context(:no_creator)],
          info <- [channel_info(%{}), private] do
        Process.put(@tool_context_key, context)
        serve_slack(info)

        assert {:ok, %{"messages" => [%{"text" => "message 1"}]}} =
                 Slack.call(%{}, connect(), "slack.get_channel_history", %{"channel" => "C1"})

        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C1"}}
        assert_received {:mirror_read, :history, _opts}

        assert {:ok, %{"messages" => [_]}} =
                 Slack.call(%{}, connect(), "slack.get_thread_replies", %{
                   "channel" => "C1",
                   "ts" => "1795400001.000100"
                 })

        assert_received {:slack_http, "/api/conversations.info", _}
        assert_received {:mirror_read, :replies, _opts}
      end
    end

    test "fails closed, and reads no stale mirror copy, for a channel the bot cannot read now" do
      refused = [
        channel_info(%{"is_member" => false}),
        channel_info(%{"is_archived" => true}),
        channel_info(%{"is_im" => true}),
        channel_info(%{"is_mpim" => true}),
        channel_info(%{"id" => "C_OTHER"}),
        Map.update!(channel_info(%{}), "channel", &Map.delete(&1, "is_archived")),
        channel_info(%{"is_member" => "true"}),
        %{"ok" => false, "error" => "channel_not_found"}
      ]

      for mirror <- [Mirror, nil], info <- refused do
        if mirror,
          do: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, mirror),
          else: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

        Process.put(@tool_context_key, loop_context(:creator))
        serve_slack(info)

        assert @refusal ==
                 Slack.call(%{}, connect(), "slack.get_channel_history", %{"channel" => "C1"})

        assert @refusal ==
                 Slack.call(%{}, connect(), "slack.get_thread_replies", %{
                   "channel" => "C1",
                   "ts" => "1795400001.000100",
                   "compact" => true
                 })

        refute_received {:mirror_read, _, _}
        refute_received {:slack_http, "/api/conversations.history", _}
        refute_received {:slack_http, "/api/conversations.replies", _}
      end
    end

    test "fails closed without asking Slack for a connect that is not OAuth-complete" do
      Process.put(@tool_context_key, loop_context(:no_creator))

      for incomplete <- [
            Map.delete(connect(), "bot_token"),
            Map.put(connect(), "bot_token", " "),
            Map.delete(connect(), "workspace_id")
          ],
          {api, params} <- [
            {"slack.get_channel_history", %{"channel" => "C1"}},
            {"slack.get_thread_replies", %{"channel" => "C1", "ts" => ts(1)}}
          ] do
        assert @refusal == Slack.call(%{}, incomplete, api, params)
      end

      refute_received {:slack_http, _, _}
      refute_received {:mirror_read, _, _}
    end

    test "a read that is not a Loop's does not ask Slack about the channel" do
      Process.put(@tool_context_key, %{"agent_id" => "ag1"})
      serve_slack(channel_info(%{"is_member" => false}))

      assert {:ok, %{"messages" => [_]}} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{"channel" => "C1"})

      refute_received {:slack_http, _, _}
      assert_received {:mirror_read, :history, _}
    end
  end

  describe "a Loop's slack.search" do
    test "fails closed on in:<channel> for DMs, unjoined, archived, mpim, or incomplete OAuth without mirror reads" do
      origin_only_loop = %{
        "acting" => %{
          "kind" => "person",
          "origin" => %{"provider" => "loop", "loop_id" => "lp1"}
        }
      }

      for context <- [loop_context(:creator), loop_context(:no_creator), origin_only_loop] do
        Process.put(@tool_context_key, context)

        # DM channel: rejected without calling Slack HTTP or reading the mirror.
        assert @refusal ==
                 Slack.call(%{}, connect(), "slack.search", %{
                   "query" => "secret in:D0LOOPDM001"
                 })

        refute_received {:slack_http, _, _}
        refute_received {:mirror_read, :search, _}

        # Unjoined, archived, and group DM channels fail closed after conversations.info.
        for {channel, overrides} <- [
              {"C0UNJOINED1", %{"id" => "C0UNJOINED1", "is_member" => false}},
              {"C0ARCHIVED1", %{"id" => "C0ARCHIVED1", "is_archived" => true}},
              {"G0MPIM00001",
               %{
                 "id" => "G0MPIM00001",
                 "is_channel" => false,
                 "is_group" => true,
                 "is_mpim" => true
               }}
            ] do
          serve_slack(channel_info(overrides))

          assert @refusal ==
                   Slack.call(%{}, connect(), "slack.search", %{
                     "query" => "deploy in:#{channel}"
                   })

          assert_received {:slack_http, "/api/conversations.info", %{"channel" => ^channel}}
          refute_received {:mirror_read, :search, _}
        end

        # Incomplete OAuth fails closed before any Slack HTTP or mirror read, for both scoped and cross-channel search.
        for incomplete <- [
              Map.delete(connect(), "bot_token"),
              Map.put(connect(), "bot_token", " "),
              Map.delete(connect(), "workspace_id")
            ],
            query <- ["deploy in:C0ALLOWED01", "deploy"] do
          assert @refusal ==
                   Slack.call(%{}, incomplete, "slack.search", %{"query" => query})

          refute_received {:slack_http, _, _}
          refute_received {:mirror_read, :search, _}
        end
      end
    end

    test "allows in:<channel> when the bot is a member of a non-archived channel" do
      for context <- [loop_context(:creator), loop_context(:no_creator)],
          {channel, overrides} <- [
            {"C0ALLOWED01", %{"id" => "C0ALLOWED01"}},
            {"G0PRIVATE01",
             %{
               "id" => "G0PRIVATE01",
               "is_channel" => false,
               "is_group" => true,
               "is_private" => true
             }}
          ] do
        Process.put(@tool_context_key, context)
        serve_slack(channel_info(overrides))

        SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, [
          Map.put(message(1), "channel", channel)
        ])

        assert {:ok, %{"messages" => [%{"channel" => ^channel, "text" => "message 1"}]}} =
                 Slack.call(%{}, connect(), "slack.search", %{
                   "query" => "message in:#{channel}"
                 })

        assert_received {:slack_http, "/api/conversations.info", %{"channel" => ^channel}}
        assert_received {:mirror_read, :search, _opts}
      end

      # Scoped in:<channel> pagination in Loop mode also returns an opaque UUID cursor and enforces sort_dir.
      Process.put(@tool_context_key, loop_context(:creator))
      serve_slack(channel_info(%{"id" => "C0ALLOWED01"}))

      install_paged_search_rows([
        Map.put(message(2), "channel", "C0ALLOWED01"),
        Map.put(message(1), "channel", "C0ALLOWED01")
      ])

      assert {:ok, scoped_page1} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "message in:C0ALLOWED01",
                 "count" => 1
               })

      scoped_cursor = scoped_page1["response_metadata"]["next_cursor"]
      assert scoped_page1["has_more"] == true
      assert_opaque_loop_cursor(scoped_cursor, ["C0ALLOWED01", "1795400"])

      assert {:error, dir_err} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "message in:C0ALLOWED01",
                 "count" => 1,
                 "sort_dir" => "asc",
                 "cursor" => scoped_cursor
               })

      assert dir_err =~ "invalid cursor"

      assert {:ok, %{"messages" => [%{"text" => "message 1"}], "has_more" => false}} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "message in:C0ALLOWED01",
                 "count" => 1,
                 "cursor" => scoped_cursor
               })
    end

    test "cross-channel search filters out DMs, unjoined, and mpim across pages, memoizes checks, and preserves cursors" do
      Process.put(@tool_context_key, loop_context(:creator))

      # Page 1 (30 rows) is entirely DMs; page 2 mixes DM, unjoined, mpim, and 3 hits in C0ALLOWED01.
      dm_page_1 =
        for n <- 100..71//-1 do
          %{
            "type" => "message",
            "channel" => "D0LOOPDM001",
            "ts" => ts(n),
            "user" => "U1",
            "text" => "private dm #{n}"
          }
        end

      mixed_page_2 = [
        %{
          "type" => "message",
          "channel" => "D0LOOPDM002",
          "ts" => ts(70),
          "user" => "U1",
          "text" => "second dm leak"
        },
        %{
          "type" => "message",
          "channel" => "C0LEFT00001",
          "ts" => ts(69),
          "user" => "U1",
          "text" => "left channel leak"
        },
        %{
          "type" => "message",
          "channel" => "G0MPIM00001",
          "ts" => ts(68),
          "user" => "U1",
          "text" => "group dm leak"
        },
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(67),
          "user" => "U1",
          "text" => "allowed hit 1"
        },
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(66),
          "user" => "U2",
          "text" => "allowed hit 2"
        },
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(65),
          "user" => "U1",
          "text" => "allowed hit 3"
        }
      ]

      all_rows = dm_page_1 ++ mixed_page_2
      install_paged_search_rows(all_rows)

      serve_slack(fn "/api/conversations.info", %{"channel" => channel} ->
        case channel do
          "C0ALLOWED01" ->
            channel_info(%{"id" => "C0ALLOWED01"})

          "C0LEFT00001" ->
            channel_info(%{"id" => "C0LEFT00001", "is_member" => false})

          "G0MPIM00001" ->
            channel_info(%{
              "id" => "G0MPIM00001",
              "is_channel" => false,
              "is_group" => true,
              "is_mpim" => true
            })
        end
      end)

      assert {:ok, page1} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "hit",
                 "count" => 2
               })

      assert Enum.map(page1["messages"], &{&1["channel"], &1["text"]}) == [
               {"C0ALLOWED01", "allowed hit 1"},
               {"C0ALLOWED01", "allowed hit 2"}
             ]

      assert page1["has_more"] == true
      next_cursor = page1["response_metadata"]["next_cursor"]
      assert_opaque_loop_cursor(next_cursor, ["D0LOOPDM001", "D0LOOPDM002", "C0ALLOWED01"])

      # Verify Reader.search received exclude_dm: true for both pages.
      assert_received {:mirror_read, :search, page1_opts}
      assert Keyword.get(page1_opts, :exclude_dm) == true
      assert_received {:mirror_read, :search, page2_opts}
      assert Keyword.get(page2_opts, :exclude_dm) == true

      # Raw Base64 cursor is rejected in Loop mode.
      raw_cursor = Base.url_encode64("d:1795400066000100:C0ALLOWED01", padding: false)

      assert {:error, msg} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "hit",
                 "count" => 2,
                 "cursor" => raw_cursor
               })

      assert msg =~ "invalid cursor"

      encoded = Jason.encode!(page1)
      refute encoded =~ "private dm"
      refute encoded =~ "second dm leak"
      refute encoded =~ "left channel leak"
      refute encoded =~ "group dm leak"

      # DMs never triggered conversations.info, and C0ALLOWED01 was checked only once across 2 hits.
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0LEFT00001"}}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "G0MPIM00001"}}
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}

      # Continuing with next_cursor resumes right after allowed hit 2 without skipping allowed hit 3.
      assert {:ok, page2} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "hit",
                 "count" => 2,
                 "cursor" => next_cursor
               })

      assert Enum.map(page2["messages"], &{&1["channel"], &1["text"]}) == [
               {"C0ALLOWED01", "allowed hit 3"}
             ]

      assert page2["has_more"] == false
      assert page2["response_metadata"]["next_cursor"] == ""
    end

    test "cross-channel search bounds page scans, returns opaque UUID cursor, and resumes to C0ALLOWED01" do
      Process.put(@tool_context_key, loop_context(:no_creator))

      dm_rows =
        for n <- 151..2//-1 do
          %{
            "type" => "message",
            "channel" => "D0LOOPDM001",
            "ts" => ts(n),
            "user" => "U1",
            "text" => "dm #{n}"
          }
        end

      allowed_tail = [
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(1),
          "user" => "U1",
          "text" => "after dm storm"
        }
      ]

      install_paged_search_rows(dm_rows ++ allowed_tail)

      serve_slack(fn "/api/conversations.info", %{"channel" => "C0ALLOWED01"} ->
        channel_info(%{"id" => "C0ALLOWED01"})
      end)

      assert {:ok, page} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "dm",
                 "count" => 5
               })

      assert page["messages"] == []
      assert page["has_more"] == true
      next_cursor = page["response_metadata"]["next_cursor"]
      assert_opaque_loop_cursor(next_cursor, ["D0LOOPDM001", "C0ALLOWED01", "1795400"])

      for _ <- 1..5 do
        assert_received {:mirror_read, :search, opts}
        assert Keyword.get(opts, :exclude_dm) == true
      end

      refute_received {:mirror_read, :search, _opts}
      refute_received {:slack_http, _, _}

      # Raw Base64 cursor is refused.
      raw_cursor = Base.url_encode64("d:1795400002000100:D0LOOPDM001", padding: false)

      assert {:error, msg} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "dm",
                 "count" => 5,
                 "cursor" => raw_cursor
               })

      assert msg =~ "invalid cursor"

      # Continuing with the opaque UUID cursor picks up C0ALLOWED01 cleanly.
      assert {:ok, page2} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "dm",
                 "count" => 5,
                 "cursor" => next_cursor
               })

      assert Enum.map(page2["messages"], &{&1["channel"], &1["text"]}) == [
               {"C0ALLOWED01", "after dm storm"}
             ]

      assert page2["has_more"] == false
      assert page2["response_metadata"]["next_cursor"] == ""
    end

    test "cross-channel search bounds conversations.info probes to 15 per call with opaque cursor resume" do
      Process.put(@tool_context_key, loop_context(:no_creator))

      unjoined_rows =
        for n <- 1..15 do
          ch = "C0PROBE" <> String.pad_leading(Integer.to_string(n), 4, "0")

          %{
            "type" => "message",
            "channel" => ch,
            "ts" => ts(200 - n),
            "user" => "U1",
            "text" => "probe #{n}"
          }
        end

      allowed_row = %{
        "type" => "message",
        "channel" => "C0ALLOWED01",
        "ts" => ts(100),
        "user" => "U1",
        "text" => "allowed after probe cap"
      }

      install_paged_search_rows(unjoined_rows ++ [allowed_row])

      serve_slack(fn "/api/conversations.info", %{"channel" => ch} ->
        case ch do
          "C0ALLOWED01" -> channel_info(%{"id" => "C0ALLOWED01"})
          other -> channel_info(%{"id" => other, "is_member" => false})
        end
      end)

      assert {:ok, page1} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "probe",
                 "count" => 5
               })

      assert page1["messages"] == []
      assert page1["has_more"] == true
      cursor1 = page1["response_metadata"]["next_cursor"]
      assert_opaque_loop_cursor(cursor1, ["C0PROBE0015", "C0ALLOWED01", "1795400"])

      for n <- 1..15 do
        ch = "C0PROBE" <> String.pad_leading(Integer.to_string(n), 4, "0")
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => ^ch}}
      end

      refute_received {:slack_http, "/api/conversations.info", _}

      # Page 2 resumes right before C0ALLOWED01 without skipping it.
      assert {:ok, page2} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "probe",
                 "count" => 5,
                 "cursor" => cursor1
               })

      assert Enum.map(page2["messages"], &{&1["channel"], &1["text"]}) == [
               {"C0ALLOWED01", "allowed after probe cap"}
             ]

      assert page2["has_more"] == false
      assert page2["response_metadata"]["next_cursor"] == ""
      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}
    end

    test "transient Slack HTTP 429 and 503 abort slack.search as unavailable instead of returning empty" do
      Process.put(@tool_context_key, loop_context(:creator))

      rows = [
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(20),
          "user" => "U1",
          "text" => "allowed hit"
        },
        %{
          "type" => "message",
          "channel" => "C0OTHER0001",
          "ts" => ts(10),
          "user" => "U1",
          "text" => "other hit"
        }
      ]

      install_paged_search_rows(rows)

      for response <- [
            {429, %{"ok" => false, "error" => "ratelimited"}},
            {503, "service unavailable"}
          ] do
        serve_slack(fn "/api/conversations.info", _params -> response end)

        assert {:error, err} =
                 Slack.call(%{}, connect(), "slack.search", %{"query" => "hit", "count" => 5})

        assert err == "Slack search is temporarily unavailable; retry later"
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
        # Aborted immediately; did not probe C0OTHER0001.
        refute_received {:slack_http, "/api/conversations.info", _}

        # Explicit in:<channel> also reports unavailable on transient Slack errors.
        assert {:error, explicit_err} =
                 Slack.call(%{}, connect(), "slack.search", %{
                   "query" => "hit in:C0ALLOWED01",
                   "count" => 5
                 })

        assert explicit_err == "Slack search is temporarily unavailable; retry later"
        assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      end

      # Once Slack recovers to 200, retrying returns the joined channel hit.
      serve_slack(fn "/api/conversations.info", %{"channel" => ch} ->
        case ch do
          "C0ALLOWED01" -> channel_info(%{"id" => "C0ALLOWED01"})
          other -> channel_info(%{"id" => other, "is_member" => false})
        end
      end)

      assert {:ok, %{"messages" => [%{"channel" => "C0ALLOWED01", "text" => "allowed hit"}]}} =
               Slack.call(%{}, connect(), "slack.search", %{"query" => "hit", "count" => 5})
    end

    test "5-arg production Slack.call entry makes a single conversations.info attempt on 429 with retry-after header without sleeping" do
      Process.put(@tool_context_key, loop_context(:creator))

      install_paged_search_rows([
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(20),
          "user" => "U1",
          "text" => "deploy hit"
        }
      ])

      serve_slack(fn "/api/conversations.info", _params ->
        {429, [{"retry-after", "1"}], %{"ok" => false, "error" => "ratelimited"}}
      end)

      assert {:error, "Slack search is temporarily unavailable; retry later"} ==
               Slack.call(
                 %{agent_id: "ag1"},
                 %{"tenant_id" => "ten1_loop"},
                 connect(),
                 "slack.search",
                 %{"query" => "deploy"}
               )

      assert_received {:slack_http, "/api/conversations.info", %{"channel" => "C0ALLOWED01"}}
      refute_received {:slack_http, "/api/conversations.info", _}
    end

    test "SlackRouterThreadParticipationSweeper prunes expired search_windows without SlackSemanticIndex while preserving live Loop cursors" do
      Process.put(@tool_context_key, loop_context(:creator))

      install_paged_search_rows([
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(20),
          "user" => "U1",
          "text" => "live page 1"
        },
        %{
          "type" => "message",
          "channel" => "C0ALLOWED01",
          "ts" => ts(10),
          "user" => "U1",
          "text" => "live page 2"
        }
      ])

      serve_slack(channel_info(%{"id" => "C0ALLOWED01"}))

      expired_id = SystemsRuntime.Proc.uuid()

      Repo.query!(
        """
        INSERT INTO slack_semantic.search_windows
          (id, tenant_id, group_id, request, candidates, expires_at)
        VALUES ($1::text::uuid, 'ten1_loop', 'connect:con_loop_1', $2, $3,
          timezone('UTC', clock_timestamp()) - interval '1 minute')
        """,
        [
          expired_id,
          %{"kind" => "slack.search.loop_cursor", "connect_id" => "con_loop_1"},
          [%{"ts_us" => 1_795_400_000_000_100, "channel_id" => "C0ALLOWED01"}]
        ]
      )

      assert {:ok, page1} =
               Slack.call(%{}, connect(), "slack.search", %{"query" => "live", "count" => 1})

      live_cursor = page1["response_metadata"]["next_cursor"]
      assert_opaque_loop_cursor(live_cursor, ["C0ALLOWED01"])

      assert {:noreply, nil} =
               SalixStore.SlackRouterThreadParticipationSweeper.handle_info(:sweep, nil)

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM slack_semantic.search_windows WHERE id = $1::text::uuid",
                 [expired_id]
               )

      assert %{rows: [[1]]} =
               Repo.query!(
                 "SELECT count(*) FROM slack_semantic.search_windows WHERE id = $1::text::uuid",
                 [live_cursor]
               )

      assert {:ok, %{"messages" => [%{"text" => "live page 2"}], "has_more" => false}} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "live",
                 "count" => 1,
                 "cursor" => live_cursor
               })
    end

    test "loop_context? enforces gate for batched trusted_origins, creator-less source_message_ids, and sandbox TaskLoops, but not explicit human acting" do
      SystemsRuntime.put_env(:salix_im, :task_loops_mod, FakeTaskLoops)

      SystemsRuntime.put_env(
        :salix_im,
        :slack_loop_read_test_task_loops_handler,
        fn
          "grp_sbx_1", ["conv_loop_1"] -> {:ok, %{"conv_loop_1" => %{"loop_id" => "lp_sbx"}}}
          "grp_sbx_err", ["conv_err_1"] -> {:error, :db_unavailable}
          _gid, _cids -> {:ok, %{}}
        end
      )

      loop_contexts = [
        %{
          "acting" => %{"kind" => "none"},
          "trusted_origins" => [%{"provider" => "loop"}, %{"provider" => "internal"}]
        },
        %{
          "acting" => %{"kind" => "source", "origin" => %{"provider" => "internal"}},
          "trusted_origins" => [%{"provider" => "loop"}]
        },
        %{
          "acting" => %{"kind" => "none"},
          "source_message_ids" => ["loop:lp1:d1"]
        },
        %{
          "acting" => %{"kind" => "none"},
          "activation_source_message_ids" => ["task-loop-wake:loop:lp1:d1"]
        },
        %{
          "group_id" => "grp_sbx_1",
          "task_conversation_id" => "conv_loop_1",
          "acting" => %{"kind" => "source", "origin" => %{"provider" => "station"}}
        },
        %{
          "group_id" => "grp_sbx_1",
          "task_conversation_id" => "conv_loop_1",
          "acting" => %{
            "kind" => "person",
            "origin" => %{"provider" => "schedule", "schedule_id" => "sch1"},
            "person_id" => "usr1"
          }
        },
        %{
          "group_id" => "grp_sbx_err",
          "task_conversation_id" => "conv_err_1",
          "acting" => %{"kind" => "person", "origin" => %{"provider" => "slack"}}
        }
      ]

      for ctx <- loop_contexts do
        Process.put(@tool_context_key, ctx)

        assert @refusal ==
                 Slack.call(%{}, connect(), "slack.search", %{
                   "query" => "secret in:D0LOOPDM001"
                 })

        refute_received {:slack_http, _, _}
        refute_received {:mirror_read, :search, _}
      end

      # CMFT Router mixed batch with explicit human acting (and no TaskLoop on the conversation) must NOT be blocked.
      Process.put(@tool_context_key, %{
        "group_id" => "grp_router_1",
        "task_conversation_id" => "conv_normal_1",
        "acting" => %{
          "kind" => "person",
          "origin" => %{"provider" => "slack", "user_id" => "U_HUMAN"}
        },
        "trusted_origins" => [%{"provider" => "loop"}, %{"provider" => "slack"}],
        "source_message_ids" => ["loop:lp1:d1", "slack:m1"]
      })

      SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, [
        %{
          "type" => "message",
          "channel" => "D0LOOPDM001",
          "ts" => ts(1),
          "user" => "U_HUMAN",
          "text" => "human router dm hit"
        }
      ])

      assert {:ok,
              %{
                "messages" => [%{"channel" => "D0LOOPDM001", "text" => "human router dm hit"}]
              }} =
               Slack.call(%{}, connect(), "slack.search", %{
                 "query" => "human in:D0LOOPDM001"
               })

      refute_received {:slack_http, _, _}
      assert_received {:mirror_read, :search, opts}
      refute Keyword.has_key?(opts, :exclude_dm)
    end

    test "non-Loop slack.search does not call conversations.info and keeps existing behavior" do
      Process.put(@tool_context_key, %{"agent_id" => "ag1"})
      serve_slack(channel_info(%{"id" => "D0LOOPDM001", "is_member" => false}))

      SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, [
        %{
          "type" => "message",
          "channel" => "D0LOOPDM001",
          "ts" => ts(1),
          "user" => "U1",
          "text" => "ordinary user dm search"
        }
      ])

      assert {:ok,
              %{
                "messages" => [%{"channel" => "D0LOOPDM001", "text" => "ordinary user dm search"}]
              }} =
               Slack.call(%{}, connect(), "slack.search", %{"query" => "ordinary"})

      refute_received {:slack_http, _, _}
      assert_received {:mirror_read, :search, _}
    end
  end

  describe "compact: true" do
    test "a mirror page holds at most 30 rows of bounded metadata, with stale, incomplete and the cursor" do
      SystemsRuntime.put_env(
        :salix_im,
        :slack_loop_read_test_messages,
        Enum.map(1..40, &message/1)
      )

      assert :ok =
               SlackMirrorOutbox.append(%{
                 "tenant_id" => "ten1_loop",
                 "workspace_id" => "T_LOOP",
                 "channel_id" => "C1",
                 "message_ts" => ts(2),
                 "message_ts_us" => 1_795_400_002_000_100
               })

      assert {:ok, page} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "limit" => 100,
                 "compact" => true
               })

      assert_received {:mirror_read, :history, opts}
      assert opts[:limit] == 30
      refute Keyword.has_key?(opts, :compact)

      assert length(page["messages"]) == 30
      assert page["has_more"] == true
      assert page["next_cursor"] == "mirror-cursor"
      refute Map.has_key?(page, "incomplete")

      [first, second | _] = page["messages"]

      assert first == %{
               "ts" => ts(1),
               "thread_ts" => ts(1),
               "user" => "U1",
               "reply_count" => 3,
               "edited_ts" => "1795400099.000100",
               "has_files" => true
             }

      assert second["stale"] == true
      assert second["has_files"] == false
      refute Map.has_key?(second, "edited_ts")

      encoded = Jason.encode!(page)
      refute encoded =~ "message 1"
      refute encoded =~ "files.slack.com"
      refute encoded =~ "permalink"

      # The last page of a channel the mirror has not indexed yet says so.
      SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, [message(1)])

      assert {:ok, %{"has_more" => false, "incomplete" => %{"reason" => "not_synced"}}} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "compact" => true
               })
    end

    test "a Slack HTTP page asks Slack for at most 30 rows and keeps the cursor" do
      SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

      serve_slack(fn
        "/api/conversations.replies", _params ->
          %{
            "ok" => true,
            "messages" => Enum.map(1..30, &message/1),
            "has_more" => true,
            "response_metadata" => %{"next_cursor" => "http-cursor"}
          }
      end)

      assert {:ok, page} =
               Slack.call(%{}, connect(), "slack.get_thread_replies", %{
                 "channel" => "C1",
                 "ts" => ts(1),
                 "limit" => 500,
                 "compact" => true
               })

      assert_received {:slack_http, "/api/conversations.replies", params}
      assert params["limit"] == "30"
      assert length(page["messages"]) == 30
      assert page["has_more"] == true
      assert page["next_cursor"] == "http-cursor"
      assert hd(page["messages"])["edited_ts"] == "1795400099.000100"
      refute Jason.encode!(page) =~ "message 1"
    end

    test "a next page passes the cursor on, and a replies page after the first omits the root" do
      Process.put(@tool_context_key, loop_context(:no_creator))
      SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, [message(1), message(3)])

      assert {:ok, %{"messages" => [second]}} =
               Slack.call(%{}, connect(), "slack.get_thread_replies", %{
                 "channel" => "C1",
                 "ts" => ts(1),
                 "cursor" => "page-2",
                 "compact" => true
               })

      assert second["ts"] == ts(3)
      assert_received {:mirror_read, :replies, opts}
      assert opts[:cursor] == "page-2"
      assert_received {:mirror_scope, scope, root_ts}
      assert root_ts == ts(1)

      assert scope == %{
               "tenant_id" => "ten1_loop",
               "workspace_id" => "T_LOOP",
               "channel_id" => "C1"
             }
    end

    test "a page whose rows exceed 30 is refused whole" do
      SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

      serve_slack(fn "/api/conversations.history", _params ->
        %{"ok" => true, "messages" => Enum.map(1..31, &message/1), "has_more" => true}
      end)

      assert {:error, "compact page has more than 30 messages"} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "compact" => true
               })
    end

    test "a 30-row page exceeding 14,000 bytes once double-encoded is refused" do
      quoted = String.duplicate(~s("\\), 60)
      rows = Enum.map(1..30, &%{"type" => "message", "ts" => ts(&1), "user" => quoted})
      SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, rows)

      assert {:error, "compact page too large; retry with a smaller limit"} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "compact" => true
               })
    end
  end

  defp serve_slack(handler) when is_function(handler, 2) do
    SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_handler, handler)
    port = BanditServer.start_plug!(SlackLoopback)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")
  end

  defp serve_slack(info) when is_map(info),
    do: serve_slack(fn "/api/conversations.info", _params -> info end)

  defp channel_info(overrides) do
    %{
      "ok" => true,
      "channel" =>
        Map.merge(
          %{
            "id" => "C1",
            "is_channel" => true,
            "is_member" => true,
            "is_archived" => false,
            "is_im" => false,
            "is_mpim" => false
          },
          overrides
        )
    }
  end

  defp loop_context(:creator) do
    origin = %{"provider" => "loop", "loop_id" => "lp1", "authority" => "sealed"}

    %{
      "loop_id" => "lp1",
      "acting" => %{"kind" => "person", "origin" => origin, "source_message_id" => nil}
    }
  end

  defp loop_context(:no_creator), do: %{"loop_id" => "lp1", "acting" => %{"kind" => "none"}}

  defp message(n) do
    base = %{
      "type" => "message",
      "ts" => ts(n),
      "text" => "message #{n}",
      "blocks" => [%{"type" => "rich_text"}],
      "reactions" => [%{"name" => "eyes", "count" => 1, "users" => ["U2"]}]
    }

    if rem(n, 2) == 1 do
      Map.merge(base, %{
        "user" => "U1",
        "thread_ts" => ts(n),
        "reply_count" => 3,
        "edited" => %{"user" => "U1", "ts" => "1795400099.000100"},
        "files" => [
          %{"id" => "F1", "name" => "a.png", "url_private" => "https://files.slack.com/a.png"}
        ]
      })
    else
      Map.put(base, "user", "U2")
    end
  end

  defp ts(n), do: "#{1_795_400_000 + n}.000100"

  defp install_paged_search_rows(rows) do
    alias SalixIM.SlackMessageMirror.Row

    SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_search_handler, fn _scope, opts ->
      limit = Keyword.fetch!(opts, :limit)
      cursor_ts_us = Keyword.get(opts, :cursor_ts_us)
      cursor_channel = Keyword.get(opts, :cursor_channel_id)
      sort_dir = Keyword.get(opts, :sort_dir, :desc)

      filtered =
        Enum.filter(rows, fn row ->
          {:ok, ts_us} = Row.slack_ts_micros(row["ts"])

          case {cursor_ts_us, cursor_channel} do
            {nil, _} ->
              true

            {cts, cch} when sort_dir == :asc ->
              {ts_us, row["channel"]} > {cts, cch}

            {cts, cch} ->
              {ts_us, row["channel"]} < {cts, cch}
          end
        end)

      page = Enum.take(filtered, limit)
      has_more? = length(filtered) > limit

      next_cursor =
        if has_more? do
          last = List.last(page)
          {:ok, ts_us} = Row.slack_ts_micros(last["ts"])
          {ts_us, last["channel"]}
        end

      {:ok, %{messages: page, next_cursor: next_cursor, has_more?: has_more?}}
    end)
  end

  defp assert_opaque_loop_cursor(cursor, forbidden_substrings) do
    assert is_binary(cursor) and cursor != ""
    assert {:ok, _uuid} = Ecto.UUID.cast(cursor)

    decoded =
      case Base.url_decode64(cursor, padding: false) do
        {:ok, bytes} -> bytes
        :error -> ""
      end

    for needle <- forbidden_substrings do
      refute cursor =~ needle
      refute decoded =~ needle
    end
  end

  defp connect do
    %{
      "tenant_id" => "ten1_loop",
      "connect_id" => "con_loop_1",
      "workspace_id" => "T_LOOP",
      "workspace_url" => "https://loop.slack.com",
      "bot_token" => "xoxb-loop-test",
      "app_id" => "A_LOOP"
    }
  end
end
