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

      body =
        SystemsRuntime.fetch_env!(:salix_im, :slack_loop_read_test_handler).(
          conn.request_path,
          conn.body_params
        )

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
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
    def history(scope, opts), do: page(:history, scope, nil, opts)
    def replies(scope, root_ts, opts), do: page(:replies, scope, root_ts, opts)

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
      ~w(slack_message_mirror_mod slack_message_mirror_reader_mod slack_api_base_url slack_loop_read_test_owner slack_loop_read_test_handler slack_loop_read_test_messages)a

    previous = Map.new(keys, &{&1, SystemsRuntime.get_env(:salix_im, &1)})
    previous_context = Process.get(@tool_context_key)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_im, key)
        {key, value} -> SystemsRuntime.put_env(:salix_im, key, value)
      end)
    end)

    {:ok, _} = Application.ensure_all_started(:req)
    SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_owner, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, Mirror)
    SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, Reader)
    SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, [message(1)])
    serve_slack(channel_info(%{}))
    Repo.query!("DELETE FROM slack_mirror_outbox")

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
      full = channel_info(%{})["channel"]

      without = fn key ->
        %{"ok" => true, "channel" => Map.delete(full, key)}
      end

      refused =
        [
          channel_info(%{"is_member" => false}),
          channel_info(%{"is_archived" => true}),
          channel_info(%{"is_im" => true}),
          channel_info(%{"is_mpim" => true}),
          channel_info(%{"id" => "C_OTHER"}),
          channel_info(%{"is_channel" => false, "is_group" => false}),
          %{"ok" => true, "channel" => Map.drop(full, ["is_channel", "is_group"])},
          %{"ok" => true, "channel" => %{"is_member" => true}},
          %{"ok" => false, "error" => "channel_not_found"},
          %{"ok" => true}
        ] ++
          Enum.map(~w(id is_member is_archived is_im is_mpim), without) ++
          for(
            key <- ~w(is_member is_channel),
            value <- ["true", 1],
            do: channel_info(%{key => value})
          ) ++
          for(
            key <- ~w(is_archived is_im is_mpim),
            value <- ["false", 0, nil],
            do: channel_info(%{key => value})
          )

      for mirror <- [Mirror, nil],
          context <- [loop_context(:creator), loop_context(:no_creator)],
          info <- refused do
        if mirror,
          do: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, mirror),
          else: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

        Process.put(@tool_context_key, context)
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

    test "a replies page before a timestamp with more rows than the limit is refused, not cut" do
      SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

      serve_slack(fn "/api/conversations.replies", _params ->
        %{
          "ok" => true,
          "messages" => Enum.map(1..31, &message/1),
          "has_more" => true,
          "response_metadata" => %{"next_cursor" => "http-cursor"}
        }
      end)

      assert {:error, "compact page has more than 30 messages"} =
               Slack.call(%{}, connect(), "slack.get_thread_replies", %{
                 "channel" => "C1",
                 "ts" => ts(1),
                 "before_ts" => ts(40),
                 "compact" => true
               })
    end

    test "a small page with more rows than its limit is refused" do
      SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

      serve_slack(fn "/api/conversations.history", _params ->
        %{"ok" => true, "messages" => Enum.map(1..6, &message/1), "has_more" => true}
      end)

      assert {:error, "compact page has more than 5 messages"} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "limit" => 5,
                 "compact" => true
               })
    end

    test "a page under 14,000 bytes that passes it once encoded as the Loop reply string is refused" do
      quoted = String.duplicate(~s("\\), 60)

      rows =
        Enum.map(1..30, &%{"type" => "message", "ts" => ts(&1), "user" => quoted})

      SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, rows)

      page = %{
        "messages" =>
          Enum.map(rows, &%{"ts" => &1["ts"], "user" => quoted, "has_files" => false}),
        "has_more" => false,
        "incomplete" => %{"reason" => "not_synced"}
      }

      assert byte_size(Jason.encode!(page)) < 14_000
      assert byte_size(Jason.encode!(Jason.encode!(page))) > 14_000

      assert {:error, "compact page too large; retry with a smaller limit"} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "compact" => true
               })
    end

    test "is a boolean" do
      for value <- ["true", 1, %{}] do
        assert {:error, "compact must be a boolean"} =
                 Slack.call(%{}, connect(), "slack.get_channel_history", %{
                   "channel" => "C1",
                   "compact" => value
                 })
      end

      refute_received {:mirror_read, _, _}
    end

    test "a page too large for a Loop reply is refused, and a full real page fits one whole" do
      long_id = String.duplicate("U", 600)

      SystemsRuntime.put_env(
        :salix_im,
        :slack_loop_read_test_messages,
        Enum.map(1..30, &Map.put(message(&1), "user", long_id))
      )

      assert {:error, "compact page too large; retry with a smaller limit"} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "compact" => true
               })

      full =
        Enum.map(1..40, fn n ->
          n
          |> message()
          |> Map.merge(%{
            "subtype" => "bot_message",
            "bot_id" => "B0123456789",
            "user" => "U0123456789AB"
          })
        end)

      SystemsRuntime.put_env(:salix_im, :slack_loop_read_test_messages, full)

      for n <- 1..30 do
        :ok =
          SlackMirrorOutbox.append(%{
            "tenant_id" => "ten1_loop",
            "workspace_id" => "T_LOOP",
            "channel_id" => "C1",
            "message_ts" => ts(n),
            "message_ts_us" => 1_795_400_000_000_100 + n * 1_000_000
          })
      end

      assert {:ok, page} =
               Slack.call(%{}, connect(), "slack.get_channel_history", %{
                 "channel" => "C1",
                 "compact" => true
               })

      assert length(page["messages"]) == 30
      assert Enum.all?(page["messages"], &(&1["stale"] == true and &1["bot_id"] == "B0123456789"))

      reply =
        SalixAgent.ScriptRun.bounded_envelope(
          %{"tool" => "im_api.slack.get_channel_history", "error" => false},
          "content",
          Jason.encode!(page),
          16 * 1024
        )

      refute Map.has_key?(reply, "truncated")
      assert Jason.decode!(reply["content"]) == page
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
