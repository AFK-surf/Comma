defmodule CommaWeb.RecommendationLarkMemberSourceTest do
  use ExUnit.Case, async: true

  alias CommaWeb.RecommendationLarkMemberSource

  test "formats search time_range as whole-second RFC3339 with explicit timezone offset" do
    now = ~U[2026-11-27 04:30:15.654321Z]
    {:ok, seen} = Agent.start_link(fn -> [] end)

    request = fn
      :get, "/authen/v1/user_info", _opts ->
        {:ok, %{"open_id" => "ou_me"}}

      :post, "/im/v1/messages/search", opts ->
        body = Keyword.fetch!(opts, :json)
        Agent.update(seen, &[body | &1])
        {:ok, %{"items" => []}}

      :get, "/calendar/v4/calendars/primary/events/instance_view", _opts ->
        {:ok, %{"items" => []}}
    end

    assert {:ok, %{"messages" => %{"matches" => []}}} =
             RecommendationLarkMemberSource.read(
               "feishu",
               request,
               now,
               %{"provider_user_id" => "ou_me"}
             )

    bodies = Agent.get(seen, & &1)
    assert length(bodies) == 2

    for body <- bodies do
      time_range = get_in(body, ["filter", "time_range"])
      assert time_range["start_time"] == "2026-11-20T04:30:15+00:00"
      assert time_range["end_time"] == "2026-11-27T04:30:15+00:00"

      for value <- [time_range["start_time"], time_range["end_time"]] do
        assert Regex.match?(~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}$/, value)
      end
    end
  end

  test "own_messages searches 30-day messages sent by the member and resolves chat names" do
    RecommendationLarkMemberSource.clear_cache()
    now = ~U[2026-12-02 12:00:00Z]

    request = fn
      :get, "/authen/v1/user_info", _opts ->
        {:ok, %{"open_id" => "ou_me", "name" => "Ada Lin"}}

      :post, "/im/v1/messages/search", opts ->
        body = Keyword.fetch!(opts, :json)
        assert get_in(body, ["filter", "from_ids"]) == ["ou_me"]
        assert get_in(body, ["filter", "time_range", "start_time"]) == "2026-11-02T12:00:00+00:00"
        assert get_in(body, ["filter", "time_range", "end_time"]) == "2026-12-02T12:00:00+00:00"

        {:ok,
         %{
           "items" => [
             %{"meta_data" => %{"message_id" => "om_1"}},
             %{"meta_data" => %{"message_id" => "om_other"}},
             %{"meta_data" => %{"message_id" => "om_del"}}
           ]
         }}

      :get, "/im/v1/messages/mget", _opts ->
        {:ok,
         %{
           "items" => [
             %{
               "message_id" => "om_1",
               "chat_id" => "oc_release",
               "msg_type" => "text",
               "create_time" => "1796212000000",
               "sender" => %{"id" => "ou_me"},
               "body" => %{"content" => Jason.encode!(%{"text" => "今晚我来发 Desktop v2.1"})}
             },
             %{
               "message_id" => "om_other",
               "chat_id" => "oc_release",
               "msg_type" => "text",
               "create_time" => "1796213000000",
               "sender" => %{"id" => "ou_someone_else"},
               "body" => %{"content" => Jason.encode!(%{"text" => "Not mine"})}
             },
             %{
               "message_id" => "om_del",
               "chat_id" => "oc_release",
               "msg_type" => "text",
               "deleted" => true,
               "create_time" => "1796214000000",
               "sender" => %{"id" => "ou_me"},
               "body" => %{"content" => Jason.encode!(%{"text" => "Deleted"})}
             }
           ]
         }}

      :post, "/im/v1/chats/batch_query", opts ->
        assert Keyword.fetch!(opts, :json) == %{"chat_ids" => ["oc_release"]}
        {:ok, %{"items" => [%{"chat_id" => "oc_release", "name" => "桌面端发版群"}]}}
    end

    assert {:ok, [msg], %{"provider_user_id" => "ou_me", "handle" => "Ada Lin"}} =
             RecommendationLarkMemberSource.own_messages(
               "feishu",
               request,
               now,
               %{"provider_user_id" => "ou_me"}
             )

    assert msg["source"] == "feishu"
    assert msg["text"] == "今晚我来发 Desktop v2.1"
    assert msg["channel"] == "桌面端发版群"
    assert msg["permalink"] == "https://applink.feishu.cn/client/chat/open?openChatId=oc_release"
  end

  test "read drops p2p chats where the member sent the newest message while keeping unanswered chats" do
    RecommendationLarkMemberSource.clear_cache()
    now = ~U[2026-12-04 12:00:00Z]

    request = fn
      :get, "/authen/v1/user_info", _opts ->
        {:ok, %{"open_id" => "ou_me"}}

      :post, "/im/v1/messages/search", opts ->
        case get_in(Keyword.fetch!(opts, :json), ["filter"]) do
          %{"chat_type" => "p2p"} ->
            {:ok,
             %{
               "items" => [
                 %{"meta_data" => %{"message_id" => "om_done_me"}},
                 %{"meta_data" => %{"message_id" => "om_done_peer"}},
                 %{"meta_data" => %{"message_id" => "om_open_peer"}}
               ]
             }}

          _ ->
            {:ok, %{"items" => []}}
        end

      :get, "/im/v1/messages/mget", _opts ->
        {:ok,
         %{
           "items" => [
             %{
               "message_id" => "om_done_peer",
               "chat_id" => "oc_done",
               "msg_type" => "text",
               "create_time" => "1796212000000",
               "sender" => %{"id" => "ou_peer"},
               "body" => %{"content" => Jason.encode!(%{"text" => "Can you confirm?"})}
             },
             %{
               "message_id" => "om_done_me",
               "chat_id" => "oc_done",
               "msg_type" => "text",
               "create_time" => "1796213000000",
               "sender" => %{"id" => "ou_me"},
               "body" => %{"content" => Jason.encode!(%{"text" => "Confirmed!"})}
             },
             %{
               "message_id" => "om_open_peer",
               "chat_id" => "oc_open",
               "msg_type" => "text",
               "create_time" => "1796214000000",
               "sender" => %{"id" => "ou_peer_2"},
               "body" => %{"content" => Jason.encode!(%{"text" => "Need your review"})}
             }
           ]
         }}

      :post, "/im/v1/chats/batch_query", _opts ->
        {:ok, %{"items" => [%{"chat_id" => "oc_open", "name" => "Alex"}]}}

      :get, "/calendar/v4/calendars/primary/events/instance_view", _opts ->
        {:ok, %{"items" => []}}
    end

    assert {:ok, %{"messages" => %{"matches" => [match]}}} =
             RecommendationLarkMemberSource.read(
               "feishu",
               request,
               now,
               %{"provider_user_id" => "ou_me"}
             )

    assert match["text"] == "Need your review"
    assert match["permalink"] =~ "openChatId=oc_open"
  end

  test "read extracts text from interactive approval cards and non-text attachment messages" do
    RecommendationLarkMemberSource.clear_cache()
    now = ~U[2026-12-10 12:00:00Z]

    card_content =
      Jason.encode!(%{
        "title" => "Vanta Security Approval",
        "elements" => [
          [
            %{"tag" => "text", "text" => "Please approve production access before Dec 24."}
          ]
        ]
      })

    request = fn
      :get, "/authen/v1/user_info", _opts ->
        {:ok, %{"open_id" => "ou_me"}}

      :post, "/im/v1/messages/search", opts ->
        case get_in(Keyword.fetch!(opts, :json), ["filter"]) do
          %{"chat_type" => "p2p"} ->
            {:ok,
             %{
               "items" => [
                 %{"meta_data" => %{"message_id" => "om_card"}},
                 %{"meta_data" => %{"message_id" => "om_file"}}
               ]
             }}

          _ ->
            {:ok, %{"items" => []}}
        end

      :get, "/im/v1/messages/mget", _opts ->
        {:ok,
         %{
           "items" => [
             %{
               "message_id" => "om_card",
               "chat_id" => "oc_approval",
               "msg_type" => "interactive",
               "create_time" => "1796900000000",
               "sender" => %{"id" => "ou_bot"},
               "body" => %{"content" => card_content}
             },
             %{
               "message_id" => "om_file",
               "chat_id" => "oc_files",
               "msg_type" => "file",
               "create_time" => "1796900010000",
               "sender" => %{"id" => "ou_peer"},
               "body" => %{"content" => Jason.encode!(%{"file_name" => "soc2-checklist.pdf"})}
             }
           ]
         }}

      :post, "/im/v1/chats/batch_query", _opts ->
        {:ok,
         %{
           "items" => [
             %{"chat_id" => "oc_approval", "name" => "Approvals"},
             %{"chat_id" => "oc_files", "name" => "Compliance"}
           ]
         }}

      :get, "/calendar/v4/calendars/primary/events/instance_view", _opts ->
        {:ok, %{"items" => []}}
    end

    assert {:ok, %{"messages" => %{"matches" => matches}}} =
             RecommendationLarkMemberSource.read(
               "feishu",
               request,
               now,
               %{"provider_user_id" => "ou_me"}
             )

    texts = Enum.map(matches, & &1["text"])
    assert Enum.any?(texts, &(&1 =~ "Vanta Security Approval" and &1 =~ "Dec 24"))
    assert Enum.any?(texts, &(&1 =~ "soc2-checklist.pdf"))
  end

  test "read preserves group @mentions even when the member sent a newer message in the same group" do
    RecommendationLarkMemberSource.clear_cache()
    now = ~U[2026-12-10 12:00:00Z]

    request = fn
      :get, "/authen/v1/user_info", _opts ->
        {:ok, %{"open_id" => "ou_me"}}

      :post, "/im/v1/messages/search", opts ->
        case get_in(Keyword.fetch!(opts, :json), ["filter"]) do
          %{"is_at_me" => true} ->
            {:ok,
             %{
               "items" => [
                 %{"meta_data" => %{"message_id" => "om_self_newer"}},
                 %{"meta_data" => %{"message_id" => "om_mention_peer"}}
               ]
             }}

          _ ->
            {:ok, %{"items" => []}}
        end

      :get, "/im/v1/messages/mget", _opts ->
        {:ok,
         %{
           "items" => [
             %{
               "message_id" => "om_mention_peer",
               "chat_id" => "oc_group",
               "msg_type" => "text",
               "create_time" => "1796900000000",
               "sender" => %{"id" => "ou_peer"},
               "body" => %{"content" => Jason.encode!(%{"text" => "@me please review PR"})}
             },
             %{
               "message_id" => "om_self_newer",
               "chat_id" => "oc_group",
               "msg_type" => "text",
               "create_time" => "1796900050000",
               "sender" => %{"id" => "ou_me"},
               "body" => %{"content" => Jason.encode!(%{"text" => "unrelated note"})}
             }
           ]
         }}

      :post, "/im/v1/chats/batch_query", _opts ->
        {:ok, %{"items" => [%{"chat_id" => "oc_group", "name" => "Eng"}]}}

      :get, "/calendar/v4/calendars/primary/events/instance_view", _opts ->
        {:ok, %{"items" => []}}
    end

    assert {:ok, %{"messages" => %{"matches" => [match]}}} =
             RecommendationLarkMemberSource.read(
               "feishu",
               request,
               now,
               %{"provider_user_id" => "ou_me"}
             )

    assert match["text"] == "@me please review PR"
    assert match["memberRelation"] == "mentioned_you"
  end
end
