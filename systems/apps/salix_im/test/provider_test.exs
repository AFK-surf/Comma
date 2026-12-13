defmodule SalixIM.ProviderTest do
  require SystemsRuntime.Proc

  @moduledoc """
  SalixIM.Provider production backend for the unified IM tools. Everything
  external is mocked: Slack and WeChat ride a Bandit mock HTTP API, and the
  durable control facts use the local test database and S3.Fake.
  """
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:feishu_mirror_outbox]
  use SystemsClock.Test, scope: ["Elixir.Salix"]

  defmodule TerminalLinks do
    @moduledoc "Coding Tasks' terminal links, as the product gives them: the one Task's."
    def terminal_urls(_group, ids, _viewer) do
      task = SystemsRuntime.get_env(:salix_im, :terminal_link_task)
      if task in ids, do: %{task => "https://l4es.test/t/comma:g/t-code-g1"}, else: %{}
    end
  end

  @incident_trigger Path.join([
                      __DIR__,
                      "fixtures",
                      "slack_recipient_incident",
                      "notion_owner_table.json"
                    ])
                    |> File.read!()
                    |> Jason.decode!()
                    |> Map.fetch!("trigger")

  alias SalixStore.{Ids, Keys, Repo, ULID}
  alias SystemsRuntime.Agent
  alias SalixIM.{ConversationParticipantStore, ConversationServer, Conversations, Provider}
  alias SalixIM.ConversationSeedInput
  alias SalixIM.TestSupport.BanditServer

  import SalixIM.TestSupport.ProviderFixture,
    only: [
      seed_connect: 4,
      seed_raw_connect: 4,
      seed_legacy_slack_connect_without_inbound: 3,
      create_control_agent: 2,
      create_slack_task!: 3,
      create_slack_task!: 4,
      create_slack_task!: 5,
      call: 5,
      call: 6
    ]

  import SystemsRuntime.Test, only: [capture_log: 1]

  alias SalixIM.ProviderTest.{MockSlack, FakeTenantAppStore, EmptyPluginStore}

  defmodule FeishuMirrorFake do
    @moduledoc "Feishu mirror adapter and reader: accepts writes, serves scripted search rows."

    def setup(test_pid, rows) do
      SystemsRuntime.PersistentTerm.put({__MODULE__, :test_pid}, test_pid)
      SystemsRuntime.PersistentTerm.put({__MODULE__, :rows}, rows)
    end

    def record_batch(_rows), do: :ok

    def search(scope, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :test_pid}),
        {:feishu_mirror_search, scope, opts}
      )

      rows =
        SystemsRuntime.PersistentTerm.get({__MODULE__, :rows})
        |> Enum.filter(&(&1["app_id"] == scope["app_id"]))
        |> Enum.drop_while(
          &(opts[:cursor_message_id] && &1["message_id"] != opts[:cursor_message_id])
        )
        |> Enum.drop(if(opts[:cursor_message_id], do: 1, else: 0))

      {page, rest} = Enum.split(rows, opts[:limit])
      last = List.last(page)

      {:ok,
       %{
         messages: page,
         has_more?: rest != [],
         next_cursor: if(rest != [], do: {last["create_time_us"], last["message_id"]})
       }}
    end
  end

  defmodule FeishuMirrorFailingOutbox do
    @moduledoc false
    def append(_row, _kind), do: {:error, :database_down}
  end

  defmodule BindingBarrierS3 do
    @moduledoc false
    @behaviour SalixStore.S3
    alias SalixStore.S3.Fake

    def put(key, body, opts) do
      result = Fake.put(key, body, opts)

      with {:ok, _} <- result,
           {parent, ^key} <- Process.get(:binding_barrier),
           %{"binding_status" => "active", "binding_token" => token} = binding <-
             Jason.decode!(IO.iodata_to_binary(body)),
           false <- Ids.valid_participant_id?(binding["participant_id"]) do
        # Hold this caller before it can send a participant mutation. A trace
        # notification can arrive after that request has already been sent.
        Process.delete(:binding_barrier)

        SystemsRuntime.Proc.send(
          parent,
          {:incomplete_bind_parked, SystemsRuntime.Proc.self(), token, binding}
        )

        SystemsRuntime.Proc.receive do
          :release_incomplete_bind -> :ok
        end
      end

      result
    end

    defdelegate put_stream(key, stream, opts), to: Fake
    defdelegate multipart_create(key, opts), to: Fake
    defdelegate multipart_upload_part(key, id, part, body), to: Fake
    defdelegate multipart_complete(key, id, parts), to: Fake
    defdelegate multipart_abort(key, id), to: Fake
    defdelegate multipart_uploads(key, opts), to: Fake
    defdelegate get(key, opts), to: Fake
    defdelegate stream(key, opts), to: Fake
    defdelegate head(key), to: Fake
    defdelegate delete(key, opts), to: Fake
    defdelegate list(key, opts), to: Fake
  end

  defmodule EventArchiveRecorder do
    @moduledoc false
    @behaviour SalixAgent.EventArchive

    @impl true
    def reserve(fact) do
      reservation = %{seq: next_sequence()}

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :event_archive_test_pid),
        {:archive_reserved, fact, reservation}
      )

      reservation
    end

    @impl true
    def record(fact) do
      seq = get_in(fact, [:reservation, :seq]) || next_sequence()

      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :event_archive_test_pid),
        {:archived, Map.put(fact, :test_seq, seq)}
      )

      :ok
    end

    defp next_sequence do
      case SystemsRuntime.get_env(:salix_im, :event_archive_test_sequence) do
        sequence when SystemsRuntime.Proc.is_process(sequence) ->
          Agent.get_and_update(sequence, &{&1 + 1, &1 + 1})

        _missing ->
          SystemsRuntime.Proc.unique_integer([:positive, :monotonic])
      end
    end
  end

  defmodule CommitBarrierProvider do
    @moduledoc false
    @behaviour SalixAgent.Tools.ImRouter

    @impl true
    def list_connects(agent_id), do: SalixIM.Provider.list_connects(agent_id)

    @impl true
    def provider_manual(platform), do: SalixIM.Provider.provider_manual(platform)

    @impl true
    def call_api(agent_id, platform, api, args) do
      result = SalixIM.Provider.call_api(agent_id, platform, api, args)

      case result do
        {:ok, %{"inserted" => true} = committed} ->
          owner = SystemsRuntime.fetch_env!(:salix_im, :event_archive_test_pid)

          SystemsRuntime.Proc.send(
            owner,
            {:canonical_message_committed, SystemsRuntime.Proc.self(), committed}
          )

          SystemsRuntime.Proc.receive do
            :release_committed_provider_call -> result
          end

        _other ->
          result
      end
    end
  end

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "vfs-image-bytes">>
  @webp <<"RIFF", 16::little-32, "WEBPVP8 ", "vfs-webp-bytes">>
  # Fixed far-future expiry keeps valid capability assertions independent of
  # this module's multi-minute runtime. Expired behavior uses an explicit past
  # value in the same test.
  @valid_meeting_activation_expires_at 4_102_444_800

  defmodule TelegramMediaAPI do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, _opts) do
      case List.last(conn.path_info) do
        "getFile" ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{"ok" => true, "result" => %{"file_path" => "photos/test.jpg"}})
          )

        "test.jpg" ->
          send_resp(conn, 200, "telegram image bytes")

        _ ->
          send_resp(conn, 404, "")
      end
    end
  end

  defmodule MockProviderRuntime do
    @moduledoc "Recording mock for Telegram getUpdates and WeChat ClawBot getupdates."
    use Elixir.Agent
    import Plug.Conn

    def start_link(_ \\ []),
      do:
        Agent.start_link(
          fn ->
            %{
              telegram_updates: [],
              wechat_body: %{"ret" => 0, "msgs" => []},
              wechat_cdn_status: 200,
              feishu_reply_response:
                {200,
                 %{
                   "code" => 0,
                   "msg" => "ok",
                   "data" => %{
                     "message_id" => "om_reply_sent",
                     "chat_id" => "oc_thread",
                     "thread_id" => "omt_thread"
                   }
                 }},
              feishu_file_response:
                {200, %{"code" => 0, "msg" => "ok", "data" => %{"file_key" => "file-key-1"}}},
              feishu_messages: [],
              feishu_message_responder: nil,
              feishu_chat_members_responder: nil,
              feishu_token_responses: [],
              feishu_token_rejections: 0,
              feishu_token_rejection_code: nil,
              feishu_resource:
                {200, [{"content-type", "application/octet-stream"}], "feishu-resource-bytes"},
              feishu_reactions: [],
              feishu_reaction_responder: nil,
              feishu_reply_responder: nil,
              feishu_card_patch_responder: nil,
              feishu_directory: nil,
              requests: []
            }
          end,
          name: __MODULE__
        )

    def telegram_updates(updates),
      do: Agent.update(__MODULE__, &%{&1 | telegram_updates: updates})

    def wechat_body(body),
      do: Agent.update(__MODULE__, &%{&1 | wechat_body: body})

    def wechat_cdn_status(status),
      do: Agent.update(__MODULE__, &%{&1 | wechat_cdn_status: status})

    def feishu_reply_response(status, body),
      do: Agent.update(__MODULE__, &%{&1 | feishu_reply_response: {status, body}})

    def feishu_file_response(status, body),
      do: Agent.update(__MODULE__, &%{&1 | feishu_file_response: {status, body}})

    def feishu_messages(messages),
      do: Agent.update(__MODULE__, &%{&1 | feishu_messages: messages})

    def feishu_message_responder(fun) when is_function(fun, 1),
      do: Agent.update(__MODULE__, &%{&1 | feishu_message_responder: fun})

    def feishu_chat_members_responder(fun) when is_function(fun, 1),
      do: Agent.update(__MODULE__, &%{&1 | feishu_chat_members_responder: fun})

    def feishu_token_responses(responses) when is_list(responses),
      do: Agent.update(__MODULE__, &%{&1 | feishu_token_responses: responses})

    def feishu_token_rejections(count, code \\ nil)
        when is_integer(count) and count >= 0 and (is_nil(code) or is_integer(code)),
        do:
          Agent.update(
            __MODULE__,
            &%{&1 | feishu_token_rejections: count, feishu_token_rejection_code: code}
          )

    def feishu_resource(mime_type, body),
      do:
        Agent.update(
          __MODULE__,
          &%{&1 | feishu_resource: {200, [{"content-type", mime_type}], body}}
        )

    def feishu_resource_response(status, mime_type, body) when is_binary(mime_type),
      do:
        Agent.update(
          __MODULE__,
          &%{&1 | feishu_resource: {status, [{"content-type", mime_type}], body}}
        )

    def feishu_resource_response(status, headers, body) when is_list(headers),
      do: Agent.update(__MODULE__, &%{&1 | feishu_resource: {status, headers, body}})

    def feishu_reply_responder(fun) when is_function(fun, 1),
      do: Agent.update(__MODULE__, &%{&1 | feishu_reply_responder: fun})

    def feishu_card_patch_responder(fun) when is_function(fun, 1),
      do: Agent.update(__MODULE__, &%{&1 | feishu_card_patch_responder: fun})

    def feishu_reactions(reactions),
      do: Agent.update(__MODULE__, &%{&1 | feishu_reactions: reactions})

    def feishu_reaction_responder(fun) when is_function(fun, 1),
      do: Agent.update(__MODULE__, &%{&1 | feishu_reaction_responder: fun})

    # Contacts reads answer from this directory (`SalixIM.TestSupport.ContactDirectory`).
    def feishu_directory(directory),
      do: Agent.update(__MODULE__, &%{&1 | feishu_directory: directory})

    def all_requests, do: Agent.get(__MODULE__, & &1.requests)

    def requests(kind),
      do:
        Agent.get(__MODULE__, &Enum.reverse(&1.requests))
        |> Enum.filter(&(&1.kind == kind))

    def init(opts), do: opts

    def call(%{method: "GET", path_info: ["open-apis", "contact" | _] = path} = conn, opts) do
      conn = fetch_query_params(conn)

      with %{} = directory <- Agent.get(__MODULE__, & &1.feishu_directory),
           {status, body} <-
             SalixIM.TestSupport.ContactDirectory.answer(directory, tl(path), conn.query_params) do
        record(%{kind: :feishu_directory, path: tl(path), query: conn.query_params})
        json(conn, status, body)
      else
        _none -> route(conn, opts)
      end
    end

    def call(conn, opts), do: route(conn, opts)

    defp route(conn, _opts) do
      {:ok, raw, conn} = read_full_body(conn)

      case {conn.method, conn.path_info} do
        {"GET", ["bot" <> _token, "getMe"]} ->
          json(conn, 200, %{
            "ok" => true,
            "result" => %{
              "id" => 900,
              "is_bot" => true,
              "first_name" => "Comma",
              "username" => "comma_product_bot"
            }
          })

        {"GET", ["bot" <> token, "getUpdates"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :telegram,
            token: token,
            at_ms: SystemsClock.monotonic_time(:millisecond),
            params: conn.query_params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          body = %{"ok" => true, "result" => Agent.get(__MODULE__, & &1.telegram_updates)}
          json(conn, 200, body)

        {"POST", ["bot" <> token, method]} when method in ["sendPhoto", "sendDocument"] ->
          record(%{
            kind: :telegram_api,
            token: token,
            method: method,
            raw: raw,
            content_type: conn |> get_req_header("content-type") |> List.first()
          })

          json(conn, 200, %{
            "ok" => true,
            "result" => %{"message_id" => 77, "chat" => %{"id" => "sent"}}
          })

        {"POST", ["bot" <> token, "setMyCommands"]} ->
          record(%{
            kind: :telegram_api,
            token: token,
            method: "setMyCommands",
            params: decode_request_body(raw)
          })

          # A token of `999:` stands for a bot whose command list Telegram refuses.
          if String.starts_with?(token, "999:"),
            do: json(conn, 400, %{"ok" => false, "description" => "Bad Request"}),
            else: json(conn, 200, %{"ok" => true, "result" => true})

        {"POST", ["bot" <> token, method]} when method in ["sendMessage", "sendRichMessage"] ->
          params = decode_request_body(raw)

          record(%{
            kind: :telegram_api,
            token: token,
            method: method,
            params: params
          })

          json(conn, 200, %{
            "ok" => true,
            "result" => %{"message_id" => 78, "chat" => %{"id" => params["chat_id"]}}
          })

        {"POST", ["ilink", "bot", "getupdates"]} ->
          record(%{
            kind: :wechat,
            params: decode_request_body(raw),
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          json(conn, 200, Agent.get(__MODULE__, & &1.wechat_body))

        {"POST", ["ilink", "bot", "getuploadurl"]} ->
          params = decode_request_body(raw)

          record(%{
            kind: :wechat_upload_url,
            params: params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          json(conn, 200, %{
            "ret" => 0,
            "upload_full_url" => "http://#{conn.host}:#{conn.port}/cdn/upload"
          })

        {"POST", ["ilink", "bot", "sendmessage"]} ->
          params = decode_request_body(raw)

          record(%{
            kind: :wechat_send,
            params: params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          json(conn, 200, %{"ret" => 0})

        {"POST", ["cdn", "upload"]} ->
          record(%{
            kind: :wechat_cdn_upload,
            raw: raw,
            content_type: conn |> get_req_header("content-type") |> List.first()
          })

          conn
          |> put_resp_header("x-encrypted-param", "encrypted-download-param")
          |> send_resp(Agent.get(__MODULE__, & &1.wechat_cdn_status), "cdn response")

        {"POST", ["open-apis", "auth", "v3", "tenant_access_token", "internal"]} ->
          params = decode_request_body(raw)
          record(%{kind: :feishu_validate, params: params})

          response =
            Agent.get_and_update(__MODULE__, fn state ->
              case state.feishu_token_responses do
                [response | rest] -> {response, %{state | feishu_token_responses: rest}}
                [] -> {nil, state}
              end
            end)

          case response do
            {status, body} ->
              json(conn, status, body)

            nil ->
              json(conn, 200, %{
                "code" => 0,
                "msg" => "ok",
                "expire" => 7_200,
                "tenant_access_token" => "tenant-token-" <> to_string(params["app_id"])
              })
          end

        {"POST", ["open-apis", "im", "v1", "files"]} ->
          record(%{
            kind: :feishu_file_upload,
            raw: raw,
            auth: conn |> get_req_header("authorization") |> List.first(),
            content_type: conn |> get_req_header("content-type") |> List.first()
          })

          {status, body} = Agent.get(__MODULE__, & &1.feishu_file_response)
          json(conn, status, body)

        {"POST", ["open-apis", "im", "v1", "images"]} ->
          record(%{
            kind: :feishu_image_upload,
            raw: raw,
            auth: conn |> get_req_header("authorization") |> List.first(),
            content_type: conn |> get_req_header("content-type") |> List.first()
          })

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{"image_key" => "image-key-1"}
          })

        {"POST", ["open-apis", "im", "v1", "messages"]} ->
          conn = fetch_query_params(conn)
          params = decode_request_body(raw)

          record(%{
            kind: :feishu_message,
            params: params,
            query: conn.query_params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{"message_id" => "om_sent"}})

        {"POST", ["open-apis", "im", "v1", "messages", message_id, "forward"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_forward,
            message_id: message_id,
            params: decode_request_body(raw),
            query: conn.query_params
          })

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{"message_id" => "om_forwarded", "chat_id" => "oc_dm"}
          })

        {"POST", ["open-apis", "im", "v1", "chats"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_create_chat,
            params: decode_request_body(raw),
            query: conn.query_params
          })

          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{"chat_id" => "oc_created"}})

        {"POST", ["open-apis", "im", "v2", "chats", "search"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_search_chats,
            params: decode_request_body(raw),
            query: conn.query_params
          })

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{
              "items" => [
                %{
                  "id" => "oc_public",
                  "display_info" => "<h>Launch</h>",
                  "meta_data" => %{"chat_id" => "oc_public", "name" => "Launch"}
                }
              ],
              "total" => 1,
              "has_more" => false
            }
          })

        {"PATCH", ["open-apis", "im", "v1", "chats", "oc_verified", "members", "me_join"]} ->
          json(conn, 400, %{
            "code" => 232_075,
            "msg" => "The public group needs to apply to join"
          })

        {"PATCH", ["open-apis", "im", "v1", "chats", chat_id, "members", "me_join"]} ->
          record(%{kind: :feishu_join_chat, chat_id: chat_id})
          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{}})

        {"POST", ["open-apis", "im", "v1", "chats", chat_id, "members"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_add_members,
            chat_id: chat_id,
            params: decode_request_body(raw),
            query: conn.query_params
          })

          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{"invalid_id_list" => []}})

        {"POST", ["open-apis", "im", "v1", "messages", message_id, "reply"]} ->
          params = decode_request_body(raw)

          record(%{
            kind: :feishu_reply,
            message_id: message_id,
            params: params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          {status, body} =
            case Agent.get(__MODULE__, & &1.feishu_reply_responder) do
              nil ->
                Agent.get(__MODULE__, & &1.feishu_reply_response)

              responder ->
                responder.(%{message_id: message_id, params: params})
            end

          json(conn, status, body)

        {"GET", ["open-apis", "im", "v1", "messages"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_list_messages,
            query: conn.query_params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          reject_token? =
            Agent.get_and_update(__MODULE__, fn state ->
              if state.feishu_token_rejections > 0 do
                {true, %{state | feishu_token_rejections: state.feishu_token_rejections - 1}}
              else
                {false, state}
              end
            end)

          if reject_token? do
            code =
              Agent.get(
                __MODULE__,
                &(&1.feishu_token_rejection_code || 99_991_663)
              )

            json(conn, 401, %{"code" => code, "msg" => "tenant access token invalid"})
          else
            responder = Agent.get(__MODULE__, & &1.feishu_message_responder)

            data =
              if is_function(responder, 1) do
                responder.(conn.query_params)
              else
                %{
                  "items" => Agent.get(__MODULE__, & &1.feishu_messages),
                  "has_more" => true,
                  "page_token" => "next-feishu-page"
                }
              end

            case data do
              {:refused, code, msg} -> json(conn, 400, %{"code" => code, "msg" => msg})
              data -> json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => data})
            end
          end

        {"GET", ["open-apis", "im", "v1", "messages", message_id]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_get_message,
            message_id: message_id,
            query: conn.query_params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          message =
            Agent.get(__MODULE__, & &1.feishu_messages)
            |> Enum.find(fn item -> item["message_id"] == message_id end)

          if message do
            json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{"items" => [message]}})
          else
            json(conn, 200, %{"code" => 230_001, "msg" => "message not found"})
          end

        {"GET", ["open-apis", "im", "v1", "messages", message_id, "resources", file_key]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_message_resource,
            message_id: message_id,
            file_key: file_key,
            query: conn.query_params,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          reject_token? =
            Agent.get_and_update(__MODULE__, fn state ->
              if state.feishu_token_rejections > 0 do
                {true, %{state | feishu_token_rejections: state.feishu_token_rejections - 1}}
              else
                {false, state}
              end
            end)

          if reject_token? do
            code =
              Agent.get(
                __MODULE__,
                &(&1.feishu_token_rejection_code || 99_991_677)
              )

            json(conn, 401, %{"code" => code, "msg" => "tenant access token expired"})
          else
            {status, headers, body} = Agent.get(__MODULE__, & &1.feishu_resource)

            conn =
              Enum.reduce(headers, conn, fn {name, value}, conn ->
                put_resp_header(conn, name, value)
              end)

            send_resp(conn, status, body)
          end

        {"PUT", ["open-apis", "im", "v1", "messages", message_id]} ->
          record(%{
            kind: :feishu_update_message,
            message_id: message_id,
            params: decode_request_body(raw)
          })

          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{}})

        {"PATCH", ["open-apis", "im", "v1", "messages", message_id]} ->
          params = decode_request_body(raw)
          record(%{kind: :feishu_patch_card, message_id: message_id, params: params})

          {status, body} =
            case Agent.get(__MODULE__, & &1.feishu_card_patch_responder) do
              nil -> {200, %{"code" => 0, "msg" => "ok", "data" => %{}}}
              responder -> responder.(%{message_id: message_id, params: params})
            end

          json(conn, status, body)

        {"DELETE", ["open-apis", "im", "v1", "messages", message_id]} ->
          record(%{kind: :feishu_delete_message, message_id: message_id})
          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{}})

        {"POST", ["open-apis", "im", "v1", "messages", message_id, "reactions"]} ->
          record(%{
            kind: :feishu_add_reaction,
            message_id: message_id,
            params: decode_request_body(raw)
          })

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{"reaction_id" => "reaction-bot"}
          })

        {"GET", ["open-apis", "im", "v1", "messages", message_id, "reactions"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_list_reactions,
            message_id: message_id,
            query: conn.query_params
          })

          responder = Agent.get(__MODULE__, & &1.feishu_reaction_responder)

          data =
            if is_function(responder, 1) do
              responder.(conn.query_params)
            else
              %{
                "items" => Agent.get(__MODULE__, & &1.feishu_reactions),
                "has_more" => false,
                "page_token" => ""
              }
            end

          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => data})

        {"DELETE", ["open-apis", "im", "v1", "messages", message_id, "reactions", reaction_id]} ->
          record(%{
            kind: :feishu_remove_reaction,
            message_id: message_id,
            reaction_id: reaction_id
          })

          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{}})

        {"POST", ["open-apis", "im", "v1", "pins"]} ->
          record(%{kind: :feishu_pin, params: decode_request_body(raw)})
          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{}})

        {"DELETE", ["open-apis", "im", "v1", "pins", message_id]} ->
          record(%{kind: :feishu_unpin, message_id: message_id})
          json(conn, 200, %{"code" => 0, "msg" => "ok", "data" => %{}})

        {"GET", ["open-apis", "im", "v1", "pins"]} ->
          conn = fetch_query_params(conn)
          record(%{kind: :feishu_list_pins, query: conn.query_params})

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{"items" => [%{"message_id" => "om_pin"}], "has_more" => false}
          })

        {"GET", ["open-apis", "im", "v1", "chats", chat_id, "members"]} ->
          conn = fetch_query_params(conn)
          record(%{kind: :feishu_list_chat_members, chat_id: chat_id, query: conn.query_params})

          data =
            case Agent.get(__MODULE__, & &1.feishu_chat_members_responder) do
              responder when is_function(responder, 1) ->
                responder.(conn.query_params)

              _ ->
                %{
                  "items" => [%{"member_id" => "ou_alice", "name" => "Alice"}],
                  "has_more" => false
                }
            end

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => data
          })

        {"GET", ["open-apis", "im", "v1", "chats", chat_id]} ->
          record(%{
            kind: :feishu_get_chat,
            chat_id: chat_id,
            auth: conn |> get_req_header("authorization") |> List.first()
          })

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{
              "chat_id" => chat_id,
              "chat_mode" => if(String.starts_with?(chat_id, "oc_p2p"), do: "p2p", else: "group"),
              "chat_type" => "group",
              "member_count" => 2,
              "owner_id" => "ou_owner"
            }
          })

        {"GET", ["open-apis", "contact", "v3", "departments", department_id, "children"]} ->
          conn = fetch_query_params(conn)

          record(%{
            kind: :feishu_list_departments,
            department_id: department_id,
            query: conn.query_params
          })

          # With fetch_child the walk sees every department below.
          descendants =
            if conn.query_params["fetch_child"] == "true",
              do: [
                %{"open_department_id" => "od_design", "name" => "Design"},
                %{"open_department_id" => "od_ops", "name" => "Operations"}
              ],
              else: []

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{
              "items" => [
                %{"open_department_id" => "od_engineering", "name" => "Engineering"}
                | descendants
              ],
              "has_more" => false
            }
          })

        {"GET", ["open-apis", "contact", "v3", "departments", department_id]} ->
          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{
              "department" => %{"open_department_id" => department_id, "name" => "Engineering"}
            }
          })

        {"GET", ["open-apis", "contact", "v3", "scopes"]} ->
          conn = fetch_query_params(conn)
          record(%{kind: :feishu_list_contact_scopes, query: conn.query_params})

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{
              "department_ids" => ["od_engineering"],
              "user_ids" => ["ou_explicit"],
              "group_ids" => ["ug_oncall"],
              "has_more" => true,
              "page_token" => "contact-scope-page-2"
            }
          })

        {"GET", ["open-apis", "contact", "v3", "users", "find_by_department"]} ->
          conn = fetch_query_params(conn)

          record(%{kind: :feishu_list_department_users, query: conn.query_params})
          department_id = conn.query_params["department_id"]

          {open_id, name} =
            case department_id do
              "od_design" -> {"ou_alicia", "Alicia"}
              "od_ops" -> {"ou_alina", "Alina"}
              _engineering -> {"ou_alice", "Alice"}
            end

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{
              "items" => [
                %{"open_id" => open_id, "name" => name, "department_ids" => [department_id]}
              ],
              "has_more" => false
            }
          })

        {"GET", ["open-apis", "contact", "v3", "users", user_id]} ->
          conn = fetch_query_params(conn)
          record(%{kind: :feishu_get_user, user_id: user_id, query: conn.query_params})

          json(conn, 200, %{
            "code" => 0,
            "msg" => "ok",
            "data" => %{
              "user" => %{
                "open_id" => user_id,
                "name" => "Alice",
                "email" => "alice@example.com"
              }
            }
          })

        _ ->
          json(conn, 404, %{"error" => "not_found"})
      end
    end

    defp record(req) do
      Agent.update(__MODULE__, fn s -> %{s | requests: [req | s.requests]} end)
    end

    defp read_full_body(conn, chunks \\ []) do
      case read_body(conn, length: 32 * 1024 * 1024, read_length: 1024 * 1024) do
        {:more, chunk, conn} ->
          read_full_body(conn, [chunk | chunks])

        {:ok, chunk, conn} ->
          {:ok, chunks |> Enum.reverse([chunk]) |> IO.iodata_to_binary(), conn}
      end
    end

    defp json(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end

    defp decode_request_body(raw) do
      case Jason.decode(raw) do
        {:ok, params} when is_map(params) -> params
        _ -> URI.decode_query(raw)
      end
    end
  end

  defmodule FakeAgentDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery
    @behaviour SalixIM.Ports.SessionActivity

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    @impl true
    def conversation_progress(_, _, participant),
      do: SalixStore.CasRecord.get("test/conversation-delivery/#{participant}")

    def deliver(agent_id, payload, opts) do
      if pid = SystemsRuntime.get_env(:salix_im, :fake_agent_delivery_test_pid) do
        SystemsRuntime.Proc.send(pid, {:agent_delivery, agent_id, payload, opts})
      end

      {:ok, :created}
    end

    @impl true
    def get_session(_agent_id, "ses1_1100000000000000033", _opts) do
      {:ok,
       %{
         "runtime_kind" => "internal",
         "status" => "mystery",
         "activity_status" => "mystery",
         "messages" => [],
         "async_tool_calls" => %{},
         "created_at" => 1_780_000_000,
         "updated_at" => 1_780_000_014
       }}
    end

    def get_session(_agent_id, "ses1_1100000000000000032", _opts),
      do: {:error, :temporarily_unavailable}

    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_found}

    @impl true
    def get(agent_id, session_id) do
      case get_session(agent_id, session_id, []) do
        {:ok, session} ->
          {:ok,
           session
           |> Map.put("session_id", session_id)
           |> SalixAgent.SessionActivity.project()}

        {:error, _reason} = error ->
          error
      end
    end

    @impl true
    def subscribe(_agent_id, _session_id), do: :ok

    @impl true
    def unsubscribe(_agent_id, _session_id), do: :ok

    @impl true
    def get_session_messages(agent_id, session_id), do: get_session(agent_id, session_id, [])
  end

  defmodule HeldContextAgentDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(agent_id, payload, opts) do
      if String.contains?(opts[:source_message_id] || "", "Ev-first-context-concurrent-mention") do
        if pid = SystemsRuntime.get_env(:salix_im, :fake_agent_delivery_test_pid) do
          SystemsRuntime.Proc.send(
            pid,
            {:held_context_delivery_started, SystemsRuntime.Proc.self()}
          )
        end

        SystemsRuntime.Proc.receive do
          :release_context_delivery -> :ok
        end
      end

      FakeAgentDelivery.deliver(agent_id, payload, opts)
    end

    @impl true
    def get_session(agent_id, session_id, opts),
      do: FakeAgentDelivery.get_session(agent_id, session_id, opts)

    @impl true
    def get_session_messages(agent_id, session_id),
      do: FakeAgentDelivery.get_session_messages(agent_id, session_id)
  end

  defmodule RecordingTaskCreate do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    def set_owner(pid), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, pid)

    @impl true
    def create_task_conversation(group_id, delegator_agent_id, target_agent_id, attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:task_create, group_id, delegator_agent_id, target_agent_id, attrs}
      )

      {:ok,
       %{
         "conversation_id" => SalixStore.Ids.new_conversation_id(),
         "message_id" => SalixStore.Ids.new_message_id(),
         "delivery_status" => "queued",
         "inserted" => true,
         "conversation" => %{"status" => "active", "source_refs" => attrs["source_refs"]}
       }}
    end

    # The product's check: one model id stands for a product without a model choice.
    @impl true
    def session_model(_scope, %{"model" => "unsupported"}),
      do: {:error, :model_selection_unsupported}

    def session_model(scope, choice) do
      checked = Map.put(choice, "checked", true)

      if scope[:worker_runtime],
        do: {:ok, Map.put(checked, "worker_runtime", scope.worker_runtime)},
        else: {:ok, checked}
    end

    # The product resolves where a Task runs; one device id stands for an offline station.
    @impl true
    def runs_on(_scope, %{"kind" => "station", "device_id" => "offline"}),
      do: {:error, :device_offline}

    # Devices that cannot take Tasks: the old connector, an outdated station.
    def runs_on(_scope, %{"kind" => "station", "device_id" => "old-connector"}),
      do: {:error, {:device_needs_station, SalixStore.StationReadiness.refusal(%{})}}

    def runs_on(_scope, %{"kind" => "station", "device_id" => "outdated"}),
      do: {:error, {:station_outdated, SalixStore.StationReadiness.refusal(%{"tasks" => 1})}}

    def runs_on(scope, %{"kind" => "cloud_vm"}),
      do: {:ok, %{"kind" => "cloud_vm", "device_id" => "dev-cloudvm-" <> scope.group_id}}

    # The product's one Worker for the Group, when a test names it.
    @impl true
    def task_worker(_scope) do
      case SystemsRuntime.PersistentTerm.get({__MODULE__, :task_worker}, nil) do
        nil -> {:error, :task_worker_required}
        agent_id -> {:ok, agent_id}
      end
    end
  end

  defmodule RecordingDismissals do
    @behaviour SalixIM.Ports.TaskPanelDismissals

    @impl true
    def dismiss(user_id, dismissals) do
      send(
        SystemsRuntime.get_env(:salix_im, :dismissals_test_pid),
        {:dismissed, user_id, dismissals}
      )

      {:ok, dismissals}
    end
  end

  defmodule RecordingTaskSchedule do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskSchedule

    def set_owner(pid), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :owner}, pid)

    @impl true
    def update_task_schedule(group_id, conversation_id, schedule) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}),
        {:task_schedule_update, group_id, conversation_id, schedule}
      )

      schedule =
        case schedule do
          nil -> %{"schedule_id" => nil, "command" => "preserved command"}
          attrs -> Map.put_new(attrs, "schedule_id", "sch1_provider_test")
        end

      {:ok, %{"conversation_id" => conversation_id, "schedule" => schedule}}
    end
  end

  defmodule MockComposioStore do
    @moduledoc false
    @behaviour SalixAgent.ComposioStore

    @impl true
    def settings(_tenant), do: {:ok, %{"api_key" => "ck_provider_e2e"}}
  end

  defmodule MockComposioClient do
    @moduledoc false
    use Elixir.Agent

    def start_link(_opts \\ []) do
      Agent.start_link(
        fn -> %{accounts: [], execute_results: %{}, requests: []} end,
        name: __MODULE__
      )
    end

    def configure(accounts, execute_results) do
      Agent.update(__MODULE__, fn state ->
        %{state | accounts: accounts, execute_results: execute_results, requests: []}
      end)
    end

    def requests do
      Agent.get(__MODULE__, &Enum.reverse(&1.requests))
    end

    def list_connected_accounts_all(settings, user_id, opts) do
      record({:list_connected_accounts_all, settings, user_id, opts})
      {:ok, Agent.get(__MODULE__, & &1.accounts)}
    end

    def get_connected_account(settings, account_id) do
      record({:get_connected_account, settings, account_id})

      case Agent.get(
             __MODULE__,
             &Enum.find(&1.accounts, fn account -> account["id"] == account_id end)
           ) do
        nil -> {:error, :not_found}
        account -> {:ok, account}
      end
    end

    def list_tools(settings, opts) do
      record({:list_tools, settings, opts})
      slug = to_string(opts[:tool_slugs] || "")

      {:ok,
       [
         %{
           "slug" => slug,
           "name" => slug,
           "description" => "calendar test tool",
           "toolkit" => %{"slug" => "googlecalendar"},
           "input_parameters" => %{"type" => "object"}
         }
       ]}
    end

    def execute_tool(settings, tool_slug, user_id, arguments, opts) do
      record({:execute_tool, settings, tool_slug, user_id, arguments, opts})

      Agent.get(__MODULE__, fn state ->
        Map.fetch!(state.execute_results, tool_slug)
      end)
    end

    defp record(request) do
      Agent.update(__MODULE__, &%{&1 | requests: [request | &1.requests]})
    end
  end

  defmodule CalendarParityLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    alias SalixIM.FeishuCalendarContract

    def configure(config), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :config}, config)
    def clear, do: SystemsRuntime.PersistentTerm.erase({__MODULE__, :config})

    @impl true
    def complete(messages, _tools) do
      config = SystemsRuntime.PersistentTerm.get({__MODULE__, :config})
      prompt = Enum.map_join(messages, "\n", &message_content/1)

      case latest_turn(messages) do
        :user ->
          if prompt_has?(prompt, FeishuCalendarContract.notification_clause()) and
               not String.contains?(prompt, "meeting.get_calendar_policy") do
            call("calendar-connections", "composio.list_connections", %{})
          else
            {:final, "calendar parity prompt rejected"}
          end

        {:tool, "calendar-connections", content} ->
          case active_calendar_accounts(content) do
            [%{"connected_account_id" => connected_account_id}] ->
              if connected_account_id == config.connected_account_id do
                call("calendar-attendee", "im_api.feishu.get_user", %{
                  "connect_id" => config.connect_id,
                  "user_id" => "ou_alice"
                })
              else
                {:final, "unexpected Calendar account"}
              end

            accounts when length(accounts) > 1 ->
              ids = Enum.map_join(accounts, " 和 ", & &1["connected_account_id"])

              if prompt_has?(prompt, FeishuCalendarContract.account_selection_clause()) do
                call("calendar-choice-reply", "im_api.feishu.reply_text", %{
                  "connect_id" => config.connect_id,
                  "message_id" => config.message_id,
                  "chat_id" => config.chat_id,
                  "chat_type" => "group",
                  "reply_in_thread" => true,
                  "text" => "发现多个 ACTIVE Google Calendar 连接：#{ids}。请选择一个；确认前没有创建日程。"
                })
              else
                {:final, "Calendar account-selection prompt contract missing"}
              end

            _ ->
              {:final, "no ACTIVE Google Calendar account"}
          end

        {:tool, "calendar-attendee", content} ->
          if String.contains?(content, config.attendee_email) do
            call("calendar-create-schema", "composio.get_tool", %{
              "tool_slug" => "GOOGLECALENDAR_CREATE_EVENT"
            })
          else
            {:final, "attendee email missing"}
          end

        {:tool, "calendar-create-schema", content} ->
          if String.contains?(content, "GOOGLECALENDAR_CREATE_EVENT") and
               prompt_has?(prompt, FeishuCalendarContract.account_pinning_clause()) do
            call("calendar-create", "composio.execute", %{
              "tool_slug" => "GOOGLECALENDAR_CREATE_EVENT",
              "connected_account_id" => config.connected_account_id,
              "arguments" => config.create_arguments
            })
          else
            {:final, "Calendar create schema missing"}
          end

        {:tool, "calendar-create", content} ->
          case decoded_content(content) do
            %{"successful" => true, "data" => %{"id" => event_id}} ->
              configure(Map.put(config, :event_id, event_id))

              if prompt_has?(prompt, FeishuCalendarContract.readback_clause()) do
                call("calendar-readback-schema", "composio.get_tool", %{
                  "tool_slug" => "GOOGLECALENDAR_GET_EVENT"
                })
              else
                {:final, "Calendar exact-readback prompt contract missing"}
              end

            _ ->
              {:final, "Calendar create did not return an event"}
          end

        {:tool, "calendar-readback-schema", content} ->
          if String.contains?(content, "GOOGLECALENDAR_GET_EVENT") do
            config = SystemsRuntime.PersistentTerm.get({__MODULE__, :config})

            call("calendar-readback", "composio.execute", %{
              "tool_slug" => "GOOGLECALENDAR_GET_EVENT",
              "connected_account_id" => config.connected_account_id,
              "arguments" => %{
                "calendar_id" => config.calendar_id,
                "event_id" => config.event_id
              }
            })
          else
            {:final, "Calendar readback schema missing"}
          end

        {:tool, "calendar-readback", content} ->
          if verified_event?(decoded_content(content), config) do
            call("calendar-confirmation", "im_api.feishu.reply_text", %{
              "connect_id" => config.connect_id,
              "message_id" => config.message_id,
              "chat_id" => config.chat_id,
              "chat_type" => "group",
              "reply_in_thread" => true,
              "text" =>
                "已验证创建#{config.summary}：#{config.start_at}，日历 #{config.calendar_id}，参会人 #{config.attendee_email}，Google Meet #{config.meet_url}。"
            })
          else
            call("calendar-verification-failed", "im_api.feishu.reply_text", %{
              "connect_id" => config.connect_id,
              "message_id" => config.message_id,
              "chat_id" => config.chat_id,
              "chat_type" => "group",
              "reply_in_thread" => true,
              "text" => "日程创建后的读回结果不一致，未确认创建成功。"
            })
          end

        {:tool, id, _content}
        when id in [
               "calendar-choice-reply",
               "calendar-confirmation",
               "calendar-verification-failed"
             ] ->
          {:final, "done"}

        _ ->
          {:final, "unexpected Calendar parity turn"}
      end
    end

    defp latest_turn(messages) do
      # Context notices accompany an input; they do not replace its business turn.
      messages =
        Enum.reject(messages, fn message ->
          (message[:content_kind] || message["content_kind"]) == "model_context" or
            (message[:role] || message["role"]) in ["system", "summary"]
        end)

      case List.last(messages) do
        %{role: "tool", tool_call_id: id, content: content} ->
          {:tool, id, to_string(content)}

        %{"role" => "tool", "tool_call_id" => id, "content" => content} ->
          {:tool, id, to_string(content)}

        message when is_map(message) ->
          case runtime_tool_terminal(message) do
            {:ok, id, content} -> {:tool, id, content}
            :error -> latest_non_tool_turn(message)
          end

        _ ->
          :other
      end
    end

    defp runtime_tool_terminal(message) do
      role = Map.get(message, :role) || Map.get(message, "role")
      type = Map.get(message, :type) || Map.get(message, "type")

      source_tool_call_id =
        Map.get(message, :source_tool_call_id) || Map.get(message, "source_tool_call_id")

      content = Map.get(message, :content) || Map.get(message, "content")

      with "runtime" <- role,
           true <- type in ["tool_call_completed", "tool_call_failed"],
           true <- is_binary(source_tool_call_id) and source_tool_call_id != "",
           true <- is_binary(content),
           {:ok, payload} when is_map(payload) <-
             Jason.decode(content),
           {:ok, result_content} <- result_content(payload) do
        {:ok, source_tool_call_id, result_content}
      else
        _ -> :error
      end
    end

    defp latest_non_tool_turn(message) do
      case Map.get(message, :role) || Map.get(message, "role") do
        "user" -> :user
        _ -> :other
      end
    end

    defp result_content(%{"result" => %{"content" => content}}) when is_binary(content),
      do: {:ok, content}

    defp result_content(%{"result_page" => %{"content" => content}}) when is_binary(content),
      do: {:ok, content}

    defp result_content(_payload), do: :error

    defp active_calendar_accounts(content) do
      case decoded_content(content) do
        %{"connections" => connections} when is_list(connections) ->
          Enum.filter(connections, fn account ->
            account["toolkit"] == "googlecalendar" and account["status"] == "ACTIVE"
          end)

        _ ->
          []
      end
    end

    defp verified_event?(%{"successful" => true, "data" => data}, config) do
      data["id"] == config.event_id and
        data["calendar_id"] == config.calendar_id and
        data["summary"] == config.summary and
        get_in(data, ["start", "dateTime"]) == config.start_at and
        get_in(data, ["start", "timeZone"]) == config.timezone and
        get_in(data, ["end", "dateTime"]) == config.end_at and
        Enum.any?(data["attendees"] || [], &(&1["email"] == config.attendee_email)) and
        data["hangoutLink"] == config.meet_url
    end

    defp verified_event?(_payload, _config), do: false

    defp decoded_content(content) do
      case Jason.decode(content) do
        {:ok, %{"content" => nested}} when is_binary(nested) -> decoded_content(nested)
        {:ok, decoded} -> decoded
        _ -> %{}
      end
    end

    defp message_content(message), do: to_string(message[:content] || message["content"] || "")

    defp prompt_has?(prompt, clause), do: String.contains?(prompt, clause)

    defp call(id, tool, params) do
      {:assistant, "", [%{id: id, name: "call", args: %{"tool" => tool, "params" => params}}]}
    end
  end

  defmodule RouterTaskCardLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    def configure(config), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :config}, config)
    def clear, do: SystemsRuntime.PersistentTerm.erase({__MODULE__, :config})

    @impl true
    def complete(messages, _tools) do
      config = SystemsRuntime.PersistentTerm.get({__MODULE__, :config})

      if router_turn?(messages, config.marker) do
        case latest_tool_terminal(messages) do
          {"router-task-create", _content} when config.channel == nil ->
            {:final, "Task created."}

          {"router-task-create", content} ->
            %{"conversation_id" => conversation_id} = decode_result(content)

            call("router-task-card", "im_api.slack.post_task_card", %{
              "connect_id" => config.connect_id,
              "conversation_id" => conversation_id,
              "channel" => config.channel,
              "thread_ts" => config.thread_ts
            })

          {"router-task-card", _content} ->
            {:final, "Task card published."}

          nil ->
            call("router-task-create", "im_api.internal.task.create", %{
              "connect_id" => "internal",
              "runs_on" => %{"kind" => "default"},
              "agent_id" => config.worker_id,
              "content" => "Prepare a short repository health report.",
              "title" => "Repository health report"
            })

          {_unexpected_tool, _content} ->
            {:final, "Unexpected tool result."}
        end
      else
        {:final, "Worker acknowledged the Task."}
      end
    end

    @impl true
    def complete_stream(messages, tools, _on_delta), do: complete(messages, tools)

    @impl true
    def complete_stream(messages, tools, _on_delta, _opts), do: complete(messages, tools)

    defp router_turn?(messages, marker) do
      Enum.any?(messages, fn message ->
        message
        |> message_content()
        |> String.contains?(marker)
      end)
    end

    defp latest_tool_terminal(messages) do
      messages
      |> Enum.reverse()
      |> Enum.find_value(fn message ->
        role = Map.get(message, :role) || Map.get(message, "role")
        tool_call_id = Map.get(message, :tool_call_id) || Map.get(message, "tool_call_id")

        source_tool_call_id =
          Map.get(message, :source_tool_call_id) || Map.get(message, "source_tool_call_id")

        type = Map.get(message, :type) || Map.get(message, "type")
        content = message_content(message)

        cond do
          role == "tool" and is_binary(tool_call_id) ->
            {tool_call_id, content}

          role == "runtime" and type in ["tool_call_completed", "tool_call_failed"] and
              is_binary(source_tool_call_id) ->
            with {:ok, payload} when is_map(payload) <-
                   Jason.decode(content),
                 result when is_map(result) <- payload["result"] || payload["result_page"],
                 result_content when is_binary(result_content) <- result["content"] do
              {source_tool_call_id, result_content}
            else
              _ -> nil
            end

          true ->
            nil
        end
      end)
    end

    defp decode_result(content) do
      case Jason.decode(content) do
        {:ok, %{"content" => nested}} when is_binary(nested) -> decode_result(nested)
        {:ok, result} when is_map(result) -> result
      end
    end

    defp message_content(message),
      do: to_string(Map.get(message, :content) || Map.get(message, "content") || "")

    defp call(id, tool, params) do
      {:assistant, "", [%{id: id, name: "call", args: %{"tool" => tool, "params" => params}}]}
    end
  end

  defmodule ChannelCreatedJoinLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM

    def configure(config), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :config}, config)
    def clear, do: SystemsRuntime.PersistentTerm.erase({__MODULE__, :config})

    @impl true
    def complete(messages, _tools) do
      config = SystemsRuntime.PersistentTerm.get({__MODULE__, :config})

      cond do
        called?(messages, "auto-join-channel") ->
          {:final, "joined"}

        prompt?(messages) ->
          {:assistant, "",
           [
             %{
               id: "auto-join-channel",
               name: "call",
               args: %{
                 "tool" => "im_api.slack.join_channel",
                 "params" => %{
                   "connect_id" => config.connect_id,
                   "channel" => config.channel_id
                 }
               }
             }
           ]}

        true ->
          {:final, "ack"}
      end
    end

    defp prompt?(messages) do
      Enum.any?(messages, fn message ->
        role = to_string(Map.get(message, :role) || Map.get(message, "role") || "")
        content = to_string(Map.get(message, :content) || Map.get(message, "content") || "")
        role == "user" and String.contains?(content, "new public channel was created")
      end)
    end

    defp called?(messages, id) do
      Enum.any?(messages, fn message ->
        Enum.any?(
          Map.get(message, :tool_calls) || Map.get(message, "tool_calls") || [],
          fn call ->
            to_string(Map.get(call, :id) || Map.get(call, "id") || "") == id
          end
        )
      end)
    end
  end

  setup do
    SalixIM.TestSupport.ProviderFixture.native_setup()
  end

  # put_env(key, nil) shadows get_env defaults — delete when prev was nil.
  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  # Normal tools return immediately as async-running. Their authoritative
  # terminal value is therefore a runtime message correlated by the durable
  # envelope, while legacy/preflight terminal values can still be tool rows.
  defp tool_terminal_content(messages, tool_call_id) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(fn message ->
      role = Map.get(message, :role) || Map.get(message, "role")
      content = Map.get(message, :content) || Map.get(message, "content")

      cond do
        role == "tool" and
          (Map.get(message, :tool_call_id) || Map.get(message, "tool_call_id")) ==
            tool_call_id and is_binary(content) ->
          content

        role == "runtime" and
          (Map.get(message, :type) || Map.get(message, "type")) in [
            "tool_call_completed",
            "tool_call_failed"
          ] and
          (Map.get(message, :source_tool_call_id) ||
             Map.get(message, "source_tool_call_id")) == tool_call_id and
            is_binary(content) ->
          runtime_result_content(content)

        true ->
          nil
      end
    end)
  end

  defp runtime_result_content(content) do
    with {:ok, payload} when is_map(payload) <- Jason.decode(content) do
      case payload do
        %{"result" => %{"content" => result}} when is_binary(result) -> result
        %{"result_page" => %{"content" => result}} when is_binary(result) -> result
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp put_conversation_links_config(tenant_id, template) do
    assert {:ok, _} =
             SalixStore.TenantConfigs.put(%{
               "tenant_id" => tenant_id,
               "name" => "conversation_links",
               "value" => %{"conversation_url_template" => template},
               "updated_at" => SystemsClock.system_time(:second)
             })
  end

  defp seed_group_conversation(group_id, agent_id, attrs) do
    now = SystemsClock.system_time(:millisecond)

    participants =
      attrs["participants"] ||
        [
          %{
            "actor_type" => "user",
            "user_id" => "current",
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"},
            "created_at" => now,
            "updated_at" => now
          },
          %{
            "actor_type" => "agent",
            "agent_id" => agent_id,
            "role_label" => "agent",
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"},
            "created_at" => now,
            "updated_at" => now
          }
        ]

    participants =
      participants
      |> Enum.with_index(1)
      |> Enum.map(fn {participant, index} ->
        participant
        |> Map.drop(["participant_id", "conversation_id"])
        |> put_provider_target_key(participant["participant_id"], index)
      end)

    conversation =
      %{
        "kind" => attrs["kind"] || "user_chat",
        "title" => attrs["title"] || "Conversation",
        "status" => "active",
        "activity_status" => "idle",
        "participants" => participants,
        "created_at" => now,
        "updated_at" => now
      }

    messages =
      attrs
      |> Map.get("messages", [])
      |> Enum.with_index(1)
      |> Enum.map(fn {message, index} ->
        request_identity =
          message["client_request_id"] || message["source_message_id"] ||
            message["idempotency_key"] || message["message_id"] ||
            "provider-test-seed-#{index}"

        message
        |> Map.drop(["message_id", "participant_id"])
        |> Map.put_new("kind", "message")
        |> Map.put_new("created_at", now)
        |> Map.put_new("source_message_id", request_identity)
      end)

    create_with_owner? = conversation["kind"] not in ["user_chat", "agent_task"]

    {conversation_id, append_messages?} =
      if create_with_owner? do
        create_attrs =
          attrs
          |> Map.drop(["conversation_id", "messages"])
          |> Map.merge(conversation)
          |> Map.update!("participants", fn participants ->
            Enum.map(participants, &drop_preallocated_session_identity/1)
          end)
          |> Map.put("source_refs", attrs["source_refs"])

        assert {:ok, created} =
                 SalixIM.ConversationInput.create_group_conversation(group_id, create_attrs)

        {created["conversation_id"], messages != []}
      else
        conversation_id = attrs["conversation_id"] || Ids.new_conversation_id()

        assert {:ok, seed} =
                 ConversationSeedInput.prepare(group_id, conversation_id, %{
                   "conversation" =>
                     if(Map.has_key?(attrs, "source_refs"),
                       do: Map.put(conversation, "source_refs", attrs["source_refs"]),
                       else: conversation
                     ),
                   "messages" => messages
                 })

        assert {:ok, _seeded} =
                 ConversationServer.seed_group_conversation_transcript(
                   group_id,
                   conversation_id,
                   seed
                 )

        {conversation_id, false}
      end

    if append_messages? do
      append_seed_messages!(
        group_id,
        conversation_id,
        attrs["participants"] || participants,
        attrs["messages"] || []
      )
    end

    {:ok, conversation} = Conversations.get_group_conversation(group_id, conversation_id)
    conversation
  end

  defp append_seed_messages!(group_id, conversation_id, source_participants, messages) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(
               group_id,
               conversation_id,
               limit: 1000
             )

    aliases =
      source_participants
      |> Enum.with_index()
      |> Map.new(fn {participant, index} ->
        {participant["participant_id"] || "participant-#{index}", participant}
      end)

    messages
    |> Enum.with_index(1)
    |> Enum.each(fn {message, index} ->
      source_participant = aliases[message["participant_id"]]
      participant = seed_message_participant!(participants, message, source_participant)

      request_identity =
        message["client_request_id"] || message["source_message_id"] ||
          message["idempotency_key"] || message["message_id"] ||
          "provider-test-seed-#{index}"

      attrs =
        message
        |> Map.drop(["message_id"])
        |> Map.put("participant_id", participant["participant_id"])
        |> Map.put_new("source_message_id", request_identity)

      assert {:ok, _message} =
               ConversationServer.append_group_conversation_message(
                 group_id,
                 conversation_id,
                 attrs
               )
    end)
  end

  defp seed_message_participant!(participants, message, source_participant) do
    actor_type = message["actor_type"] || "user"

    participant =
      Enum.find(participants, fn participant ->
        cond do
          is_map(source_participant) ->
            same_seed_participant?(participant, source_participant)

          actor_type == "agent" ->
            participant["actor_type"] == "agent" and
              participant["agent_id"] == message["agent_id"]

          actor_type in ["provider_user", "provider_system"] ->
            participant["actor_type"] == "provider" and
              message["provider"] in [nil, "", participant["provider"]]

          true ->
            participant["actor_type"] == "user" and
              (message["user_id"] || "current") == (participant["user_id"] || "current")
        end
      end)

    assert participant
    participant
  end

  defp same_seed_participant?(participant, source) do
    case source["actor_type"] do
      "agent" ->
        participant["actor_type"] == "agent" and
          participant["agent_id"] == source["agent_id"] and
          get_in(participant, ["payload", "session_id"]) ==
            get_in(source, ["payload", "session_id"])

      "user" ->
        participant["actor_type"] == "user" and
          (participant["user_id"] || "current") == (source["user_id"] || "current")

      "provider" ->
        participant["actor_type"] == "provider" and
          participant["provider"] == source["provider"] and
          participant["target_key"] ==
            (source["target_key"] || source["participant_id"])
    end
  end

  defp put_provider_target_key(%{"actor_type" => "provider"} = participant, source_id, index) do
    case participant["target_key"] do
      target_key when is_binary(target_key) and target_key != "" ->
        participant

      _ ->
        Map.put(
          participant,
          "target_key",
          source_id || "provider-test-target-#{index}"
        )
    end
  end

  defp put_provider_target_key(participant, _source_id, _index), do: participant

  defp drop_preallocated_session_identity(%{"actor_type" => "agent"} = participant) do
    Map.update(participant, "payload", %{}, &Map.delete(&1, "session_id"))
  end

  defp drop_preallocated_session_identity(participant), do: participant

  defp agent_participant(conversation_id, agent_id, participant_id, session_id, attrs \\ %{}) do
    now = SystemsClock.system_time(:millisecond)

    participant =
      %{
        "participant_id" => participant_id,
        "conversation_id" => conversation_id,
        "actor_type" => "agent",
        "agent_id" => agent_id,
        "role_label" => "agent",
        "state" => "active",
        "notification_filter" => %{"messages" => "all", "statuses" => "none"},
        "created_at" => now,
        "updated_at" => now
      }

    participant =
      if session_id != "" and not Map.has_key?(attrs, "payload") do
        Map.put(participant, "payload", %{"session_id" => session_id})
      else
        participant
      end

    Map.merge(participant, attrs)
  end

  defp participant_id_for_session!(group_id, conversation_id, session_id) do
    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, conversation_id)

    participant =
      Enum.find(participants, &(get_in(&1, ["payload", "session_id"]) == session_id))

    participant["participant_id"]
  end

  defp participant_id_for_actor!(group_id, conversation_id, actor_type) do
    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, conversation_id)

    participant = Enum.find(participants, &(&1["actor_type"] == actor_type))
    participant["participant_id"]
  end

  defp participant_id_for_agent!(group_id, conversation_id, agent_id) do
    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, conversation_id)

    participant = Enum.find(participants, &(&1["agent_id"] == agent_id))
    participant["participant_id"]
  end

  defp create_test_agent!(tenant_id, group_id, _agent_id, name),
    do:
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => name,
        "role" => "worker"
      })

  defp task_card_participant!(group_id, conversation_id) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id,
               limit: 100
             )

    assert participant =
             Enum.find(participants, fn participant ->
               participant["actor_type"] == "provider" and
                 participant["provider"] == "slack" and
                 get_in(participant, ["payload", "projection"]) == "slack_task_card"
             end)

    participant
  end

  defp feishu_task_card_participant!(group_id, conversation_id) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id,
               limit: 100
             )

    assert participant =
             Enum.find(participants, fn participant ->
               participant["provider"] == "feishu" and
                 get_in(participant, ["payload", "projection"]) == "feishu_task_card"
             end)

    participant
  end

  defp feishu_card_status(card),
    do: get_in(card, ["header", "text_tag_list", Access.at(0), "text", "content"])

  defp feishu_card_text(card),
    do: Enum.map(get_in(card, ["body", "elements"]) || [], & &1["content"])

  defp active_provider_receipts(store) do
    owner = SystemsRuntime.Server.get_state(store, :infinity)

    %{rows: ids} =
      Repo.query!(
        "SELECT delivery_id FROM salix_conversation_deliveries WHERE group_id=$1 AND conversation_id=$2 AND participant_id=$3 AND status IN ('pending','delivering','retry_waiting') ORDER BY delivery_id LIMIT 1000",
        [owner.group_id, owner.conversation_id, owner.participant_id]
      )

    records =
      for [id] <- ids,
          {:ok, record, revision} = ConversationParticipantStore.read_delivery(store, id),
          record["status"] in ~w(pending delivering retry_waiting),
          do: {record["delivery_id"], record, revision}

    {:ok, records}
  end

  defp slack_task_card_from_request(request) do
    assert [card] =
             request.params["blocks"]
             |> Jason.decode!()
             |> Enum.filter(&(&1["type"] == "task_card"))

    card
  end

  defp conversation_link_card?(request, title, url) do
    case Jason.decode!(request.params["blocks"]) do
      [
        %{
          "type" => "card",
          "block_id" => block_id,
          "title" => %{"type" => "mrkdwn", "text" => ^title},
          "subtitle" => %{"type" => "mrkdwn", "text" => "Comma for Teams"},
          "body" => %{
            "type" => "mrkdwn",
            "text" => "This Slack thread is connected to the Task."
          },
          "actions" => [
            %{
              "type" => "button",
              "action_id" => "open_task",
              "text" => %{"type" => "plain_text", "text" => "Open Task"},
              "url" => ^url
            }
          ]
        }
      ] ->
        is_binary(block_id) and block_id != ""

      _blocks ->
        false
    end
  end

  defp emit_task_card_metadata!(method, message_ts, opts \\ []) do
    assert {:ok, :accepted} = task_card_metadata_result(method, message_ts, opts)
    :ok
  end

  defp task_card_metadata_result(method, message_ts, opts) do
    request = MockSlack.last_request(method)
    task_card_metadata_result_for_request(request, message_ts, opts)
  end

  defp task_card_metadata_result_for_request(request, message_ts, opts) do
    metadata = Jason.decode!(request.params["metadata"])

    metadata =
      case opts[:block_id] do
        nil -> metadata
        block_id -> put_in(metadata, ["event_payload", "block_id"], block_id)
      end

    kind = opts[:kind] || "message_metadata_posted"

    event = %{
      "type" => kind,
      "app_id" => "A1",
      "channel_id" => request.params["channel"],
      "message_ts" => message_ts,
      "event_ts" => "#{SystemsClock.system_time(:second)}.000001"
    }

    event =
      if kind == "message_metadata_deleted",
        do: Map.put(event, "previous_metadata", metadata),
        else: Map.put(event, "metadata", metadata)

    envelope = %{
      "type" => "event_callback",
      "api_app_id" => "A1",
      "team_id" => "T1",
      "event_id" => "Ev-task-card-#{SystemsRuntime.Proc.unique_integer([:positive, :monotonic])}",
      "event_time" => SystemsClock.system_time(:second),
      "event" => event
    }

    raw = Jason.encode!(envelope)

    SalixIM.ProviderHTTP.handle_slack_request(
      "A1",
      envelope,
      sign_slack_body(raw, "task-card-signing-secret"),
      raw
    )
  end

  defp slack_task_card_output(card),
    do: card |> Map.get("output") |> slack_rich_text_plain()

  defp slack_task_card_details(card),
    do: card |> Map.get("details") |> slack_rich_text_plain()

  defp slack_rich_text_plain(%{"elements" => elements}) when is_list(elements) do
    Enum.map_join(elements, "\n\n", &slack_rich_text_element_plain/1)
  end

  defp slack_rich_text_plain(_rich_text), do: nil

  defp slack_rich_text_element_plain(%{"type" => "rich_text_list", "elements" => elements}) do
    Enum.map_join(elements, "\n", &slack_rich_text_element_plain/1)
  end

  defp slack_rich_text_element_plain(%{"elements" => elements}) when is_list(elements) do
    Enum.map_join(elements, "", fn
      %{"text" => text} when is_binary(text) -> text
      element -> slack_rich_text_element_plain(element)
    end)
  end

  defp slack_rich_text_element_plain(%{"text" => text}) when is_binary(text), do: text
  defp slack_rich_text_element_plain(_element), do: ""

  defp refute_private_participant_fields(participant) do
    Enum.each(
      ~w(agent_id user_id role_label state notification_filter payload activity_status session_id env_id codex_thread_id),
      &refute(Map.has_key?(participant, &1))
    )
  end

  defp refute_status_private_fields(status) do
    Enum.each(
      ~w(agent_id session_id runtime_kind runtime_provider status messages events async_tool_calls last_accepted_message_id next_message_id env_id agent_runtime_id process_name codex_thread_id last_error payload raw_error trace runtime_environment_status),
      &refute(Map.has_key?(status, &1))
    )

    refute Map.has_key?(status["activity"] || %{}, "kind")
    refute Map.has_key?(status["activity"] || %{}, "description")
    refute Map.has_key?(status["wait"] || %{}, "wait_id")
    refute Map.has_key?(status["wait"] || %{}, "tool_call_id")
    refute Map.has_key?(status["wait"] || %{}, "tool_call_ids")
  end

  defp delivery_records(group_id, conversation_id) do
    assert {:ok, %{"deliveries" => deliveries}} =
             Conversations.group_conversation_delivery_status(
               group_id,
               conversation_id,
               limit: 1000
             )

    Map.new(deliveries, fn delivery ->
      rec =
        delivery
        |> Map.delete("delivery")
        |> Map.merge(delivery["delivery"] || %{})

      {delivery["delivery_id"], rec}
    end)
  end

  defp agent_task_conversation!(group_id) do
    assert eventually(fn ->
             case Conversations.list_group_conversations(group_id, limit: 10) do
               {:ok, %{"data" => conversations}} ->
                 Enum.any?(conversations, &(&1["kind"] == "agent_task"))

               _ ->
                 false
             end
           end)

    assert {:ok, %{"data" => conversations}} =
             Conversations.list_group_conversations(group_id, limit: 10)

    assert conversation = Enum.find(conversations, &(&1["kind"] == "agent_task"))
    conversation
  end

  defp with_receipt_store(group, conversation, participant, fun) do
    {:ok, store} =
      ConversationParticipantStore.start_link(
        owner: self(),
        group_id: group,
        conversation_id: conversation,
        participant_id: participant
      )

    try do
      fun.(store)
    after
      GenServer.stop(store, :normal)
    end
  end

  defp put_delivery!(group_id, conversation_id, participant_id, delivery) do
    participant =
      case Conversations.get_group_conversation_participant(
             group_id,
             conversation_id,
             participant_id
           ) do
        {:ok, participant} ->
          participant

        {:error, :not_found} ->
          assert {:ok, participant} =
                   ConversationServer.ensure_group_conversation_provider_participant(
                     group_id,
                     conversation_id,
                     %{
                       "actor_type" => "provider",
                       "provider" => delivery["participant_provider"],
                       "target_key" => participant_id,
                       "role_label" => delivery["participant_role_label"] || "delivery_target",
                       "payload" => delivery["participant_payload"] || %{},
                       "state" => "active",
                       "notification_filter" => %{"messages" => "all", "statuses" => "none"}
                     }
                   )

          participant
      end

    participant_id = participant["participant_id"]

    {:ok, sender} =
      ConversationServer.ensure_group_conversation_user_participant(group_id, conversation_id, %{
        "user_id" => "delivery-fixture"
      })

    [{owner, _}] =
      SystemsRuntime.Registry.lookup(
        SalixIM.ConversationRegistry,
        SalixIM.ConversationParticipantActor.key(group_id, conversation_id, participant_id)
      )

    unless Process.get({:suspended_delivery, owner}) do
      :ok = SystemsRuntime.Server.suspend(owner, :infinity)
      Process.put({:suspended_delivery, owner}, true)

      on_exit(fn ->
        if SystemsRuntime.Proc.alive?(owner), do: SystemsRuntime.Server.resume(owner, :infinity)
      end)
    end

    {:ok, message} =
      ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
        "participant_id" => sender["participant_id"],
        "actor_type" => "user",
        "user_id" => "delivery-fixture",
        "content" => delivery["message_content"] || "provider receipt fixture",
        "delivery_filter" => %{"participant_ids" => [participant_id]}
      })

    delivery =
      Map.merge(delivery, %{
        "message_id" => message["message_id"],
        "message_seq" => message["seq"]
      })

    delivery_id =
      Enum.join([group_id, conversation_id, message["message_id"], participant_id], ":")

    now =
      delivery["updated_at"] || delivery["created_at"] || SystemsClock.system_time(:millisecond)

    delivery =
      delivery
      |> Map.put("delivery_id", delivery_id)
      |> Map.put("participant_id", participant_id)
      |> Map.put("updated_at", now)
      |> Map.put_new("created_at", now)

    with_receipt_store(group_id, conversation_id, participant_id, fn store ->
      assert :inserted = ConversationParticipantStore.put_delivery(store, delivery)
    end)

    {participant_id, message["message_id"]}
  end

  defp wake_delivery_and_wait!(group, conversation, participant, message, statuses) do
    {:ok, target} =
      Conversations.get_group_conversation_participant(group, conversation, participant)

    if target["actor_type"] == "agent" do
      :ok = ConversationServer.wake_participant(group, conversation, participant)
      {:ok, source} = Conversations.get_group_conversation_message(group, conversation, message)

      assert eventually(fn ->
               case SalixIM.Ports.AgentDelivery.conversation_progress(
                      target["agent_id"],
                      target["payload"]["session_id"],
                      participant
                    ) do
                 {:ok, %{"seq" => seq}} -> seq >= source["seq"]
                 _ -> false
               end
             end)
    else
      wait_provider_delivery!(group, conversation, participant, message, statuses)
    end
  end

  defp wait_provider_delivery!(
         group_id,
         conversation_id,
         participant_id,
         message_id,
         expected_statuses
       ) do
    [{owner, _}] =
      SystemsRuntime.Registry.lookup(
        SalixIM.ConversationRegistry,
        SalixIM.ConversationParticipantActor.key(group_id, conversation_id, participant_id)
      )

    if Process.delete({:suspended_delivery, owner}),
      do: SystemsRuntime.Server.resume(owner, :infinity)

    expected_statuses = List.wrap(expected_statuses)

    assert :ok =
             ConversationServer.wake_participant(group_id, conversation_id, participant_id)

    assert eventually(fn ->
             case Conversations.group_conversation_delivery_status(
                    group_id,
                    conversation_id,
                    participant_id: participant_id,
                    message_id: message_id,
                    limit: 1
                  ) do
               {:ok, %{"deliveries" => [%{"status" => status}]}} ->
                 status in expected_statuses

               _ ->
                 false
             end
           end)

    assert {:ok, %{"deliveries" => [delivery]}} =
             Conversations.group_conversation_delivery_status(
               group_id,
               conversation_id,
               participant_id: participant_id,
               message_id: message_id,
               limit: 1
             )

    assert delivery["status"] in expected_statuses
    delivery
  end

  defp sign_slack_body(body, secret, timestamp \\ SystemsClock.system_time(:second)) do
    mac =
      :crypto.mac(:hmac, :sha256, secret, "v0:#{timestamp}:#{body}")
      |> Base.encode16(case: :lower)

    [
      {"x-slack-request-timestamp", Integer.to_string(timestamp)},
      {"x-slack-signature", "v0=" <> mac}
    ]
  end

  defp sign_feishu_body(
         body,
         secret,
         timestamp \\ SystemsClock.system_time(:second),
         nonce \\ "nonce"
       ) do
    signature =
      :crypto.hash(:sha256, Integer.to_string(timestamp) <> nonce <> secret <> body)
      |> Base.encode16(case: :lower)

    [
      {"x-lark-request-timestamp", Integer.to_string(timestamp)},
      {"x-lark-request-nonce", nonce},
      {"x-lark-signature", signature}
    ]
  end

  defp platform_messages!(group_id) do
    settle_until(fn ->
      {:ok, conversation} = SalixIM.RouterConversationInput.ensure(group_id)

      {:ok, messages} =
        Conversations.list_group_conversation_messages(group_id, conversation["conversation_id"])

      case Enum.flat_map(messages, fn message ->
             if message["platform_message"], do: [message["platform_message"]], else: []
           end) do
        [] -> nil
        messages -> messages
      end
    end)
  end

  defp configure_slack_tool_retry(opts) do
    SystemsRuntime.put_env(
      :salix_im,
      :slack_tool_rate_limit_retry_budget_ms,
      Keyword.fetch!(opts, :budget_ms)
    )

    SystemsRuntime.put_env(
      :salix_im,
      :slack_tool_rate_limit_max_retries,
      Keyword.fetch!(opts, :max_retries)
    )
  end

  @doc false
  def handle_slack_api_retry_telemetry(_event, measurements, metadata, owner) do
    if metadata[:component] == "salix_im" and metadata[:operation] == "slack_api_retry" do
      SystemsRuntime.Proc.send(owner, {:slack_api_retry, measurements, metadata})
    end
  end

  defp internal_send_context(agent_id, group_id, tool_call_id) do
    %{
      agent_id: agent_id,
      group_id: group_id,
      session_id: "archive-session",
      tool_call_id: tool_call_id,
      role: "router",
      runtime_kind: :internal
    }
  end

  defp seed_agent_vfs(agent_id, files) do
    events =
      Enum.map(files, fn {path, body} ->
        {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(agent_id, path, body)
        event
      end)

    if events != [] do
      assert {:ok, _} =
               SalixAgent.AgentWorkspace.seed_operation(
                 agent_id,
                 "im-provider-test-seed:" <>
                   Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
                 %{},
                 events
               )
    end

    :ok
  end

  defp host_file!(body) do
    path =
      Path.join(
        System.tmp_dir!(),
        "salix-host-file-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.write!(path, body)
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    path
  end

  # Five seconds: settled conditions return on the first check, and a loaded
  # CI runner can take longer than two seconds to settle an async tool result.
  # Settles until the condition holds; it fails on clock time if it never does.
  defp eventually(fun, _retries \\ nil), do: settle_until(fun)

  defp seed_feishu_thread_connect(tenant, group_id, connect_id) do
    seed_connect(group_id, connect_id, "feishu", %{
      "tenant_id" => tenant,
      "status" => "connected",
      "app_id" => "cli_" <> connect_id,
      "app_name" => "Bridge",
      "app_secret" => "fs-secret",
      "verification_token" => "verify-token",
      "bot_open_id" => "ou_bot"
    })
  end

  # One person's group message of a Feishu thread, delivered by the callback.
  defp feishu_thread_event(connect, message_id, thread_id, chat_id, opts \\ []) do
    mentions =
      if opts[:mention],
        do: [%{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Bridge"}],
        else: []

    envelope = %{
      "schema" => "2.0",
      "header" => %{
        "event_type" => "im.message.receive_v1",
        "app_id" => connect["app_id"],
        "token" => "verify-token"
      },
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_person"}, "sender_type" => "user"},
        "message" => %{
          "message_id" => message_id,
          "chat_id" => chat_id,
          "chat_type" => "group",
          "thread_id" => thread_id,
          "message_type" => "text",
          "mentions" => mentions,
          "content" => Jason.encode!(%{"text" => "the numbers are in the sheet"})
        }
      }
    }

    SalixIM.ProviderHTTP.handle_feishu_event(connect, envelope, [], Jason.encode!(envelope))
  end

  defp feishu_router_inputs(group_id, source_id) do
    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(group_id)

    {:ok, messages} =
      Conversations.list_group_conversation_messages(group_id, conversation["conversation_id"],
        limit: 50
      )

    Enum.filter(
      messages,
      &(get_in(&1, ["agent_input", :trusted_origin, "source_message_id"]) == source_id)
    )
  end

  # The Router of a second Group of the same tenant.
  defp other_group_router!(tenant) do
    group_id = SalixStore.Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(SalixStore.Ids.new_agent_id(group_id), %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "name" => "Other Router",
        "role" => "router"
      })

    {:ok, _group} =
      SalixStore.CasRecord.update(
        Keys.ctl_group(group_id),
        &Map.put(&1, "router_agent_id", router["agent_id"])
      )

    router["agent_id"]
  end

  defp deterministic_feishu_uuid(api, target, operation_ref) do
    digest =
      :crypto.hash(:sha256, Enum.join([api, target, operation_ref], "\0"))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 40)

    "bft_" <> digest
  end

  defp start_slack_status_runtime! do
    start_supervised!(
      {SystemsRuntime.Registry, keys: :unique, name: SalixIM.SlackRouterStatusRegistry},
      id: SalixIM.SlackRouterStatusRegistry
    )

    start_supervised!(
      {SystemsRuntime.DynamicSupervisor,
       name: SalixIM.SlackRouterStatusFleetSup, strategy: :one_for_one},
      id: SalixIM.SlackRouterStatusFleetSup
    )

    start_supervised!(
      {SystemsRuntime.TaskSupervisor, name: SalixIM.SlackRouterStatusTaskSupervisor},
      id: SalixIM.SlackRouterStatusTaskSupervisor
    )
  end

  defp assert_router_session_delivery(_tenant, group_id, agent_id, source_id, text) do
    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    assert eventually(fn ->
             case SalixAgent.TestSupport.SessionData.read(agent_id, session_id) do
               {:ok, session} ->
                 Enum.any?(session.messages, fn msg ->
                   to_string(
                     Map.get(msg, :source_message_id) || Map.get(msg, "source_message_id") || ""
                   ) ==
                     source_id and
                     msg.role == "user" and
                     String.contains?(to_string(msg.content || ""), text)
                 end)

               _ ->
                 false
             end
           end)
  end

  defp source_message_id(message) do
    to_string(Map.get(message, :source_message_id) || Map.get(message, "source_message_id") || "")
  end

  defp assert_router_source_context(group_id, agent_id, expected_fragments) do
    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    assert eventually(fn ->
             case SalixAgent.TestSupport.SessionData.read(agent_id, session_id) do
               {:ok, session} ->
                 Enum.any?(session.messages, fn message ->
                   message.role == "user" and
                     Enum.all?(expected_fragments, &String.contains?(message.content, &1))
                 end)

               _ ->
                 false
             end
           end)
  end

  defp router_source_context!(group_id, agent_id, expected_fragment) do
    settle_until(fn ->
      {:ok, session_id} =
        SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

      with {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id),
           {:ok, transcript} <-
             SalixAgent.InternalSessionStore.transcript(agent_id, session, :full) do
        Enum.find_value(transcript.messages, fn message ->
          content = to_string(message.content || "")

          if message.role == "user" and String.contains?(content, expected_fragment),
            do: content
        end)
      else
        _ -> nil
      end
    end)
  end

  defp recipient_im_identity_from_context!(content) when is_binary(content) do
    case Regex.run(
           ~r/recipient_im_identity(?:=|:\s*)(\{[^\n]*\})/,
           content,
           capture: :all_but_first
         ) do
      [encoded] -> Jason.decode!(encoded)
      _ -> flunk("recipient_im_identity missing from source context: #{inspect(content)}")
    end
  end

  defp router_session_message!(group_id, agent_id, source_id) do
    settle_until(fn ->
      {:ok, session_id} =
        SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

      with {:ok, session} <- SalixAgent.InternalSessionStore.read(agent_id, session_id),
           {:ok, transcript} <-
             SalixAgent.InternalSessionStore.transcript(agent_id, session, :full) do
        Enum.find(transcript.messages, fn message ->
          to_string(Map.get(message, :source_message_id) || "") == source_id and
            message.role == "user"
        end)
      else
        _ -> nil
      end
    end)
  end

  defp router_session_trusted_origin!(group_id, agent_id, source_id) do
    settle_until(fn ->
      {:ok, session_id} =
        SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

      with {:ok, session} <- SalixAgent.TestSupport.SessionData.read(agent_id, session_id) do
        pending_origin =
          Enum.find_value(session.input_queue || [], fn item ->
            item = Map.new(item, fn {key, value} -> {to_string(key), value} end)

            payload =
              Map.new(item["payload"] || %{}, fn {key, value} -> {to_string(key), value} end)

            if (payload["source_message_id"] || item["dedupe_key"]) == source_id and
                 (payload["role"] || "user") == "user",
               do: payload["trusted_origin"]
          end)

        origin =
          pending_origin ||
            Enum.find_value(session.messages || [], fn message ->
              if to_string(
                   Map.get(message, :source_message_id) ||
                     Map.get(message, "source_message_id") || ""
                 ) == source_id and
                   (Map.get(message, :role) || Map.get(message, "role")) == "user",
                 do: Map.get(message, :trusted_origin) || Map.get(message, "trusted_origin")
            end)

        if is_map(origin), do: origin
      else
        _ -> nil
      end
    end)
  end

  defp fake_records_with_prefix(prefix) do
    SalixStore.S3.Fake.dump()
    |> Enum.filter(fn {key, _value} -> String.starts_with?(key, prefix) end)
    |> Map.new()
  end

  defp delete_slack_triage_channel_cutover_marker!, do: delete_cutover_markers()

  defp delete_cutover_markers do
    SalixStore.Repo.query!("""
    DELETE FROM salix_cutover_markers
    WHERE name IN ('slack_triage_channels_v1', 'slack_triage_channels_v1_preparing')
    """)

    on_exit(fn ->
      SalixStore.Repo.query!("""
      DELETE FROM salix_cutover_markers
      WHERE name = 'slack_triage_channels_v1_preparing'
      """)

      SalixStore.Repo.query!("""
      INSERT INTO salix_cutover_markers (name, completed_at, evidence)
      VALUES ('slack_triage_channels_v1', now(), '{"mode":"test-baseline"}'::jsonb)
      ON CONFLICT (name) DO NOTHING
      """)
    end)
  end

  # ---- list_connects ----

  test "a new Slack connect keeps the requested public-channel auto-join and app name",
       %{tenant: tenant, group_id: group_id} do
    attrs = %{"client_id" => "c", "client_secret" => "s", "signing_secret" => "g"}

    assert {:ok, %{"auto_join_public_channels" => false, "app_name" => "Lin Helper"}} =
             SalixIM.ProviderConnects.create_slack_im_connect(
               tenant,
               group_id,
               Map.merge(attrs, %{
                 "app_id" => "A-off",
                 "app_name" => "Lin Helper",
                 "auto_join_public_channels" => false
               })
             )

    assert {:ok, %{"auto_join_public_channels" => true, "app_name" => "Comma"}} =
             SalixIM.ProviderConnects.create_slack_im_connect(
               tenant,
               group_id,
               Map.put(attrs, "app_id", "A-default")
             )
  end

  test "Slack and Feishu app_id identity stays unique until delete",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, slack} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-unique",
               "client_id" => "client-1",
               "client_secret" => "secret-1",
               "signing_secret" => "sign-1"
             })

    assert {:ok, current_slack} =
             SalixIM.ProviderIdentity.find_reserved_slack_connect_by_app_id("A-unique")

    assert current_slack["connect_id"] == slack["connect_id"]

    assert {:error, {:bad_request, message}} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-unique",
               "client_id" => "client-2",
               "client_secret" => "secret-2",
               "signing_secret" => "sign-2"
             })

    assert message =~ "slack app_id"
    :ok = SalixIM.ProviderConnects.disable_im_connect(tenant, group_id, slack["connect_id"])

    assert {:error, {:bad_request, _}} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-unique",
               "client_id" => "client-3",
               "client_secret" => "secret-3",
               "signing_secret" => "sign-3"
             })

    :ok = SalixIM.ProviderConnects.delete_im_connect(tenant, group_id, slack["connect_id"])

    assert {:error, :not_found} =
             SalixIM.ProviderIdentity.find_reserved_slack_connect_by_app_id("A-unique")

    assert {:ok, _replacement} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-unique",
               "client_id" => "client-4",
               "client_secret" => "secret-4",
               "signing_secret" => "sign-4"
             })

    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    prev = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, prev) end)

    FakeTenantAppStore.put(tenant, %{
      "app_id" => "cli_unique",
      "app_secret" => "secret-a",
      "verification_token" => "verify-a"
    })

    assert {:ok, feishu} =
             SalixIM.ProviderConnects.create_feishu_im_connect(tenant, group_id, %{
               "app_id" => "cli_unique"
             })

    assert {:error, {:bad_request, message}} =
             SalixIM.ProviderConnects.create_feishu_im_connect(tenant, group_id, %{
               "app_id" => "cli_unique"
             })

    assert message =~ "feishu app_id"
    :ok = SalixIM.ProviderConnects.disable_im_connect(tenant, group_id, feishu["connect_id"])

    assert {:error, {:bad_request, _}} =
             SalixIM.ProviderConnects.create_feishu_im_connect(tenant, group_id, %{
               "app_id" => "cli_unique"
             })

    :ok = SalixIM.ProviderConnects.delete_im_connect(tenant, group_id, feishu["connect_id"])

    assert {:ok, _replacement} =
             SalixIM.ProviderConnects.create_feishu_im_connect(tenant, group_id, %{
               "app_id" => "cli_unique"
             })
  end

  test "new Slack connect keeps Triage authority default-off without lazy mutation",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-default-off",
               "client_id" => "client-triage-default-off",
               "client_secret" => "secret-triage-default-off",
               "signing_secret" => "sign-triage-default-off"
             })

    assert connect["triage_enabled"] == false
    refute Map.has_key?(connect, "connect_generation")
    refute Map.has_key?(connect, "approved_channel_id")

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, stored_before} = SalixStore.CasRecord.get(key)
    assert ULID.valid?(stored_before["connect_generation"])
    assert stored_before["triage_enabled"] == false
    refute Map.has_key?(stored_before, "approved_channel_id")

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert SalixStore.CasRecord.get(key) == {:ok, stored_before}
  end

  test "Slack Triage channel picker returns one credential-free bounded page",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-picker",
               "client_id" => "client-triage-picker",
               "client_secret" => "secret-triage-picker",
               "signing_secret" => "sign-triage-picker"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-picker",
               "bot_id" => "B-triage-picker",
               "bot_user_id" => "U-triage-picker",
               "workspace_id" => "T-triage-picker",
               "workspace_name" => "Picker Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.list", %{
      "ok" => true,
      "channels" => [
        %{"id" => "C_PUBLIC", "name" => "general", "is_member" => true},
        %{
          "id" => "C_PRIVATE",
          "name" => "planning",
          "is_private" => true,
          "is_member" => true
        },
        %{"id" => "C_SHARED", "name" => "partner", "is_shared" => true},
        %{"id" => "C_ARCHIVED", "name" => "old", "is_archived" => true},
        %{"id" => "", "name" => "malformed"}
      ],
      "response_metadata" => %{"next_cursor" => "channel-page-2"}
    })

    assert {:ok,
            %{
              channels: [
                %{
                  id: "C_PUBLIC",
                  name: "general",
                  private?: false,
                  shared?: false,
                  member?: true
                },
                %{
                  id: "C_PRIVATE",
                  name: "planning",
                  private?: true,
                  shared?: false,
                  member?: true
                },
                %{
                  id: "C_SHARED",
                  name: "partner",
                  private?: false,
                  shared?: true,
                  member?: false
                }
              ],
              next_cursor: "channel-page-2"
            } = page} =
             SalixIM.ProviderConnects.list_slack_triage_channels(
               tenant,
               group_id,
               connect["connect_id"],
               "channel-page-1",
               100
             )

    request = MockSlack.last_request("conversations.list")
    assert request.auth == "Bearer xoxb-triage-picker"
    assert request.params["cursor"] == "channel-page-1"
    assert request.params["limit"] == "100"
    assert request.params["types"] == "public_channel,private_channel"
    assert request.params["exclude_archived"] == "true"

    rendered = inspect(page)
    refute rendered =~ "xoxb"
    refute rendered =~ "secret-triage-picker"

    assert {:error, :unavailable} =
             SalixIM.ProviderConnects.list_slack_triage_channels(
               SalixAgent.TestSupport.new_tenant_id(),
               group_id,
               connect["connect_id"],
               nil,
               100
             )
  end

  test "one Slack assistant owns independently fenced Triage authorities for multiple channels",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-multi-channel",
               "client_id" => "client-triage-multi-channel",
               "client_secret" => "secret-triage-multi-channel",
               "signing_secret" => "sign-triage-multi-channel"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-multi-channel",
               "bot_id" => "B-triage-multi-channel",
               "bot_user_id" => "U-triage-multi-channel",
               "workspace_id" => "T-triage-multi-channel",
               "workspace_name" => "Multi-channel Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, installed} = SalixStore.CasRecord.get(key)

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-alpha", "name" => "alpha"}
    })

    assert {:ok, _alpha} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-alpha"
             )

    assert {:ok,
            %{
              channels: [
                %{channel_id: "C-triage-alpha", channel_name: "alpha", enabled: true}
              ],
              scan_complete: true
            }} =
             SalixIM.ProviderConnects.list_configured_slack_triage_channels(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert {:ok, [legacy_posture]} = SalixIM.Triage.ReadModel.connect_posture(tenant, group_id)

    assert legacy_posture.configured_channels == [
             %{
               channel_id: "C-triage-alpha",
               channel_name: "alpha",
               enabled: true,
               expression_mode: "project"
             }
           ]

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    assert {:ok, legacy_alpha_authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-alpha"
             )

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-beta", "name" => "beta"}
    })

    assert {:ok, _beta} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-beta"
             )

    assert :ok =
             SalixIM.ProviderConnects.verify_slack_triage_authority(legacy_alpha_authority)

    assert {:ok,
            %{
              channels: [
                %{channel_id: "C-triage-alpha", channel_name: "alpha", enabled: true},
                %{channel_id: "C-triage-beta", channel_name: "beta", enabled: true}
              ],
              scan_complete: true
            }} =
             SalixIM.ProviderConnects.list_configured_slack_triage_channels(
               tenant,
               group_id,
               connect["connect_id"]
             )

    # Adding a sibling channel must not rotate the Slack installation identity.
    assert {:ok, provisioned_connect} = SalixStore.CasRecord.get(key)
    assert provisioned_connect["connect_generation"] == installed["connect_generation"]

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    assert {:ok, alpha_authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-alpha"
             )

    assert {:ok, beta_authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-beta"
             )

    assert alpha_authority["approved_channel_id"] == "C-triage-alpha"
    assert beta_authority["approved_channel_id"] == "C-triage-beta"
    refute alpha_authority["connect_generation"] == beta_authority["connect_generation"]

    refs = [
      {connect["connect_id"], "C-triage-alpha"},
      {connect["connect_id"], "C-triage-beta"}
    ]

    assert {:ok, recovery_page} =
             SalixIM.ProviderConnects.resolve_slack_triage_recovery_authority_refs(refs)

    assert recovery_page.scan_complete

    assert recovery_page.authorities == %{
             {connect["connect_id"], "C-triage-alpha"} => alpha_authority,
             {connect["connect_id"], "C-triage-beta"} => beta_authority
           }

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_channel_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-alpha",
               false
             )

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-alpha"
             )

    # Pausing alpha neither mutates nor fences beta.
    assert {:ok, ^beta_authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-beta"
             )

    assert {:ok, paused_recovery_page} =
             SalixIM.ProviderConnects.resolve_slack_triage_recovery_authority_refs(refs)

    assert paused_recovery_page.authorities == %{
             {connect["connect_id"], "C-triage-beta"} => beta_authority
           }

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               false
             )

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-beta"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    assert {:ok, reenabled_beta_authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-beta"
             )

    # A global off/on cycle keeps channel configuration but fences old work.
    refute reenabled_beta_authority["connect_generation"] ==
             beta_authority["connect_generation"]
  end

  test "Slack Triage authority enable returns an exact credential-free projection",
       %{tenant: tenant, group_id: group_id, agent_id: router_agent_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-enable",
               "client_id" => "client-triage-enable",
               "client_secret" => "secret-triage-enable",
               "signing_secret" => "sign-triage-enable"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-enable",
               "bot_id" => "B-triage-enable",
               "bot_user_id" => "U-triage-enable",
               "workspace_id" => "T-triage-enable",
               "workspace_name" => "Triage Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-enable", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-enable"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    assert {:ok, authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert Map.keys(authority) |> Enum.sort() ==
             Enum.sort([
               "provider",
               "triage_enabled",
               "tenant_id",
               "group_id",
               "connect_id",
               "connect_generation",
               "workspace_id",
               "approved_channel_id",
               "inbound_agent_id",
               "app_id",
               "bot_user_id",
               "bot_id",
               "oauth_completed_at"
             ])

    # The record carries the channel's display name, but the pin is written
    # against the id: a presentation label must never be able to move the
    # authority, so it is absent from the projection above.
    assert {:ok, stored} =
             SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, connect["connect_id"]))

    assert stored["approved_channel_name"] == "triage"
    refute Map.has_key?(authority, "approved_channel_name")

    assert authority["provider"] == "slack"
    assert authority["triage_enabled"] == true
    assert authority["tenant_id"] == tenant
    assert authority["group_id"] == group_id
    assert authority["connect_id"] == connect["connect_id"]
    assert ULID.valid?(authority["connect_generation"])
    assert authority["workspace_id"] == "T-triage-enable"
    assert authority["approved_channel_id"] == "C-triage-enable"
    assert authority["inbound_agent_id"] == router_agent_id
    assert authority["app_id"] == "A-triage-enable"
    assert authority["bot_user_id"] == "U-triage-enable"
    assert authority["bot_id"] == "B-triage-enable"
    assert authority["oauth_completed_at"] > 0

    encoded = Jason.encode!(authority)
    refute encoded =~ "xoxb-triage-enable"
    refute encoded =~ "secret-triage-enable"
    refute encoded =~ "sign-triage-enable"
    refute encoded =~ "oauth_state"
    refute encoded =~ "configured"
  end

  test "Slack OAuth reset rotates and revokes Triage authority while completion stays disabled",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-reset",
               "client_id" => "client-triage-reset",
               "client_secret" => "secret-triage-reset",
               "signing_secret" => "sign-triage-reset"
             })

    oauth = %{
      "bot_token" => "xoxb-triage-reset",
      "bot_id" => "B-triage-reset",
      "bot_user_id" => "U-triage-reset",
      "workspace_id" => "T-triage-reset",
      "workspace_name" => "Triage Workspace",
      "enterprise_id" => nil,
      "owner_user_id" => "U-owner",
      "granted_bot_scopes" => ["chat:write", "canvases:write"]
    }

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, oauth)

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-reset", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-reset"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, enabled} = SalixStore.CasRecord.get(key)

    assert {:ok, reset} =
             SalixIM.ProviderConnects.update_slack_im_connect(
               tenant,
               group_id,
               connect["connect_id"],
               %{"reset_oauth" => true}
             )

    assert reset["triage_enabled"] == false
    refute Map.has_key?(reset, "approved_channel_id")

    assert {:ok, reset_stored} = SalixStore.CasRecord.get(key)
    assert ULID.valid?(reset_stored["connect_generation"])
    refute reset_stored["connect_generation"] == enabled["connect_generation"]
    assert reset_stored["triage_enabled"] == false
    refute Map.has_key?(reset_stored, "approved_channel_id")
    refute Map.has_key?(reset_stored, "bot_token")
    refute Map.has_key?(reset_stored, "workspace_id")
    refute Map.has_key?(reset_stored, "bot_id")
    refute Map.has_key?(reset_stored, "bot_user_id")
    refute Map.has_key?(reset_stored, "granted_bot_scopes")
    refute Map.has_key?(reset_stored, "granted_bot_scopes_generation")

    assert {:ok, completed_again} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(reset_stored, oauth)

    assert completed_again["triage_enabled"] == false
    refute Map.has_key?(completed_again, "approved_channel_id")

    assert {:ok, completed_stored} = SalixStore.CasRecord.get(key)
    # The completion rewrites authority members the reset had cleared
    # (`oauth_completed_at`, `workspace_id`, `bot_id`, `bot_user_id`), so it
    # rotates again: every connect-owned change that can retire a pinnable
    # authority is generation-fenced, which is the premise the reply-settlement
    # model reasons on.
    assert ULID.valid?(completed_stored["connect_generation"])
    refute completed_stored["connect_generation"] == reset_stored["connect_generation"]
    assert completed_stored["triage_enabled"] == false
    refute Map.has_key?(completed_stored, "approved_channel_id")

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )
  end

  test "Slack OAuth reset keeps the connect out of ambient legacy ingress",
       %{tenant: tenant, group_id: group_id} do
    secret = "sign-triage-reset-inert"

    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-reset-inert",
               "client_id" => "client-triage-reset-inert",
               "client_secret" => "secret-triage-reset-inert",
               "signing_secret" => secret
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-reset-inert",
               "bot_id" => "B-triage-reset-inert",
               "bot_user_id" => "U-triage-reset-inert",
               "workspace_id" => "T-triage-reset-inert",
               "workspace_name" => "Reset Inert Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-reset-inert", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-reset-inert"
             )

    assert {:ok, _reset} =
             SalixIM.ProviderConnects.update_slack_im_connect(
               tenant,
               group_id,
               connect["connect_id"],
               %{"reset_oauth" => true}
             )

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, reset_stored} = SalixStore.CasRecord.get(key)
    refute Map.has_key?(reset_stored, "approved_channel_id")

    # A mention that legacy relevance would accept (and durably receipt) must
    # stay fully inert on a once-provisioned connect after OAuth reset.
    envelope =
      slack_envelope("Ev-reset-inert-mention", %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@U-triage-reset-inert> hello",
        "channel" => "C-triage-reset-inert",
        "channel_type" => "channel",
        "ts" => "1787021764.000900"
      })

    raw = Jason.encode!(envelope)

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               reset_stored,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert SalixStore.CasRecord.get(
             Keys.ctl_im_slack_event_receipt(connect["connect_id"], envelope["event_id"])
           ) == {:error, :not_found}
  end

  # Every Slack connect provisioned before the Triage slice predates
  # connect_generation, so the snapshot identity fence can never fence them.
  # Authentication therefore runs against the CANONICAL signing secret:
  # rotating the credential revokes callbacks signed with the retired one
  # immediately, for generation-less records too, with no migration.
  test "a rotated signing secret revokes a generation-less snapshot's callbacks",
       %{tenant: tenant, group_id: group_id} do
    connect_id = Ids.new_connect_id()

    stale_snapshot =
      seed_connect(group_id, connect_id, "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-generationless-rotation",
        "signing_secret" => "S1",
        "workspace_id" => "T-generationless-rotation",
        "bot_token" => "xoxb-generationless-rotation",
        "bot_user_id" => "U-generationless-bot",
        "oauth_completed_at" => 1
      })

    refute Map.has_key?(stale_snapshot, "connect_generation")
    refute Map.has_key?(stale_snapshot, "triage_enabled")

    key = Keys.ctl_im_connect(group_id, connect_id)

    assert {:ok, rotated} =
             SalixStore.CasRecord.update(key, &Map.put(&1, "signing_secret", "S2"))

    assert rotated["signing_secret"] == "S2"

    envelope =
      slack_envelope("Ev-generationless-rotation", %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@U-generationless-bot> hello",
        "channel" => "C-generationless-rotation",
        "channel_type" => "channel",
        "ts" => "1787021764.000970"
      })
      |> Map.merge(%{
        "api_app_id" => "A-generationless-rotation",
        "team_id" => "T-generationless-rotation"
      })

    raw = Jason.encode!(envelope)

    # The caller still holds the pre-rotation snapshot. Verification reads the
    # stored record, so the retired credential is refused with zero effect.
    assert {:error, :invalid_signature} =
             SalixIM.ProviderHTTP.handle_slack_event(
               stale_snapshot,
               envelope,
               sign_slack_body(raw, "S1"),
               raw
             )

    assert SalixStore.CasRecord.get(
             Keys.ctl_im_slack_event_receipt(connect_id, envelope["event_id"])
           ) == {:error, :not_found}

    # The current credential is admitted through that exact same snapshot.
    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               stale_snapshot,
               envelope,
               sign_slack_body(raw, "S2"),
               raw
             )

    assert {:ok, _receipt} =
             SalixStore.CasRecord.get(
               Keys.ctl_im_slack_event_receipt(connect_id, envelope["event_id"])
             )
  end

  # A signing secret is not an app address. An operator who repoints a connect
  # at a NEW Slack app while keeping the secret would otherwise keep admitting
  # the retired app's callbacks with a perfectly valid signature.
  test "a callback addressed to a rotated-away Slack app is inert",
       %{tenant: tenant, group_id: group_id} do
    connect_id = Ids.new_connect_id()
    secret = "sign-app-address"

    stale_snapshot =
      seed_connect(group_id, connect_id, "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-address-old",
        "signing_secret" => secret,
        "workspace_id" => "T-address",
        "bot_token" => "xoxb-address",
        "bot_user_id" => "U-address-bot",
        "oauth_completed_at" => 1
      })

    key = Keys.ctl_im_connect(group_id, connect_id)

    assert {:ok, rotated} =
             SalixStore.CasRecord.update(key, &Map.put(&1, "app_id", "A-address-new"))

    assert rotated["signing_secret"] == secret

    envelope =
      slack_envelope("Ev-address-old-app", %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@U-address-bot> hello",
        "channel" => "C-address",
        "channel_type" => "channel",
        "ts" => "1787021764.000982"
      })
      |> Map.merge(%{"api_app_id" => "A-address-old", "team_id" => "T-address"})

    raw = Jason.encode!(envelope)

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               stale_snapshot,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert SalixStore.CasRecord.get(
             Keys.ctl_im_slack_event_receipt(connect_id, envelope["event_id"])
           ) == {:error, :not_found}

    # The same callback readdressed to the connect's current app is admitted.
    assert {:ok, current_snapshot} = SalixStore.CasRecord.get(key)
    current = Map.put(envelope, "api_app_id", "A-address-new")
    current_raw = Jason.encode!(current)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               current_snapshot,
               current,
               sign_slack_body(current_raw, secret),
               current_raw
             )
  end

  test "a stale legacy snapshot cannot wake the Router after disable",
       %{tenant: tenant, group_id: group_id, agent_id: _agent_id} do
    secret = "sign-stale-identity"

    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-stale-identity",
               "client_id" => "client-stale-identity",
               "client_secret" => "secret-stale-identity",
               "signing_secret" => secret
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-stale-identity",
               "bot_id" => "B-stale-identity",
               "bot_user_id" => "U-stale-bot",
               "workspace_id" => "T-stale-identity",
               "workspace_name" => "Stale Identity Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, active_snapshot} = SalixStore.CasRecord.get(key)

    # The callback below is authenticated against this captured snapshot.
    envelope = %{
      "type" => "event_callback",
      "api_app_id" => "A-stale-identity",
      "team_id" => "T-stale-identity",
      "event_id" => "Ev-stale-identity-mention",
      "event" => %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@U-stale-bot> hello",
        "channel" => "C-stale-identity",
        "channel_type" => "channel",
        "ts" => "1787021764.000950"
      }
    }

    raw = Jason.encode!(envelope)

    # Commit a disable after the snapshot was captured. The canonical record
    # is authoritative: the queued delivery must be inert, not accepted.
    assert :ok =
             SalixIM.ProviderConnects.disable_im_connect(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               active_snapshot,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert SalixStore.CasRecord.get(
             Keys.ctl_im_slack_event_receipt(connect["connect_id"], envelope["event_id"])
           ) == {:error, :not_found}
  end

  test "Slack OAuth completion cannot replace an enabled Triage installation",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-completion-fence",
               "client_id" => "client-triage-completion-fence",
               "client_secret" => "secret-triage-completion-fence",
               "signing_secret" => "sign-triage-completion-fence"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-completion-original",
               "bot_id" => "B-triage-completion-original",
               "bot_user_id" => "U-triage-completion-original",
               "workspace_id" => "T-triage-completion-original",
               "workspace_name" => "Original Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner-original"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-completion-fence", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-completion-fence"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, enabled} = SalixStore.CasRecord.get(key)

    assert {:error, :slack_triage_authority_conflict} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(enabled, %{
               "bot_token" => "xoxb-triage-completion-replacement",
               "bot_id" => "B-triage-completion-replacement",
               "bot_user_id" => "U-triage-completion-replacement",
               "workspace_id" => "T-triage-completion-replacement",
               "workspace_name" => "Replacement Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner-replacement"
             })

    assert SalixStore.CasRecord.get(key) == {:ok, enabled}
  end

  test "Slack Triage authority fails closed on Router drift until dedicated reprovision",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-router-drift",
               "client_id" => "client-triage-router-drift",
               "client_secret" => "secret-triage-router-drift",
               "signing_secret" => "sign-triage-router-drift"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-router-drift",
               "bot_id" => "B-triage-router-drift",
               "bot_user_id" => "U-triage-router-drift",
               "workspace_id" => "T-triage-router-drift",
               "workspace_name" => "Triage Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-router-drift", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-router-drift"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, enabled} = SalixStore.CasRecord.get(key)

    {:ok, next_router} =
      create_control_agent(
        %{"name" => "Next Router", "group_id" => group_id, "role" => "router"},
        tenant
      )

    assert {:ok, _group} =
             SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
               Map.put(group, "router_agent_id", next_router["agent_id"])
             end)

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert SalixStore.CasRecord.get(key) == {:ok, enabled}

    assert {:ok, reprovisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-router-drift"
             )

    assert reprovisioned["inbound_agent_id"] == next_router["agent_id"]
    assert reprovisioned["triage_enabled"] == false

    assert {:ok, reprovisioned_stored} = SalixStore.CasRecord.get(key)
    assert reprovisioned_stored["inbound_agent_id"] == next_router["agent_id"]
    assert reprovisioned_stored["triage_enabled"] == false
    assert reprovisioned_stored["connect_generation"] == enabled["connect_generation"]

    refute reprovisioned_stored["triage_activation_generation"] ==
             enabled["triage_activation_generation"]
  end

  test "generic Slack update fences Triage identity drift and cannot write authority attrs",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-generic-update",
               "client_id" => "client-triage-generic-update",
               "client_secret" => "secret-triage-generic-update",
               "signing_secret" => "sign-triage-generic-update"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-generic-update",
               "bot_id" => "B-triage-generic-update",
               "bot_user_id" => "U-triage-generic-update",
               "workspace_id" => "T-triage-generic-update",
               "workspace_name" => "Triage Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-generic-update", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-generic-update"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, enabled} = SalixStore.CasRecord.get(key)

    {:ok, worker} =
      create_control_agent(
        %{"name" => "Worker", "group_id" => group_id, "role" => "worker"},
        tenant
      )

    assert {:ok, updated} =
             SalixIM.ProviderConnects.update_slack_im_connect(
               tenant,
               group_id,
               connect["connect_id"],
               %{
                 "client_secret" => "secret-triage-generic-update-next",
                 "inbound_agent_id" => worker["agent_id"],
                 "triage_enabled" => true,
                 "connect_generation" => "forged-generation",
                 "approved_channel_id" => "C-forged"
               }
             )

    assert updated["triage_enabled"] == false
    assert updated["approved_channel_id"] == "C-triage-generic-update"
    assert updated["inbound_agent_id"] == worker["agent_id"]

    assert {:ok, updated_stored} = SalixStore.CasRecord.get(key)
    assert ULID.valid?(updated_stored["connect_generation"])
    refute updated_stored["connect_generation"] == enabled["connect_generation"]
    refute updated_stored["connect_generation"] == "forged-generation"
    assert updated_stored["triage_enabled"] == false
    assert updated_stored["approved_channel_id"] == "C-triage-generic-update"
    assert updated_stored["client_secret"] == "secret-triage-generic-update-next"

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )
  end

  test "ordinary Slack disable revokes Triage and ordinary enable cannot restore it",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-disable",
               "client_id" => "client-triage-disable",
               "client_secret" => "secret-triage-disable",
               "signing_secret" => "sign-triage-disable"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-disable",
               "bot_id" => "B-triage-disable",
               "bot_user_id" => "U-triage-disable",
               "workspace_id" => "T-triage-disable",
               "workspace_name" => "Triage Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-disable", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-disable"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, enabled} = SalixStore.CasRecord.get(key)

    assert {:ok, enabled_authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-disable"
             )

    assert :ok =
             SalixIM.ProviderConnects.disable_im_connect(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert {:ok, disabled} = SalixStore.CasRecord.get(key)
    assert disabled["triage_enabled"] == false
    # Revoking the global Triage switch rotates the activation fence while the
    # Slack installation identity remains stable for every configured channel.
    assert ULID.valid?(disabled["connect_generation"])
    assert disabled["connect_generation"] == enabled["connect_generation"]

    refute disabled["triage_activation_generation"] ==
             enabled["triage_activation_generation"]

    assert {:error, :slack_triage_authority_stale} =
             SalixIM.ProviderConnects.verify_slack_triage_authority(enabled_authority)

    assert :ok =
             SalixIM.ProviderConnects.enable_im_connect(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    assert :ok =
             SalixIM.ProviderConnects.delete_im_connect(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               false
             )
  end

  test "Slack Triage enable racing OAuth reset cannot revive stale authority",
       %{tenant: tenant, group_id: group_id} do
    on_exit(fn ->
      if SalixStore.S3.Fake.paused?(), do: SalixStore.S3.Fake.release_pause()
    end)

    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-enable-reset-race",
               "client_id" => "client-triage-enable-reset-race",
               "client_secret" => "secret-triage-enable-reset-race",
               "signing_secret" => "sign-triage-enable-reset-race"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-enable-reset-race",
               "bot_id" => "B-triage-enable-reset-race",
               "bot_user_id" => "U-triage-enable-reset-race",
               "workspace_id" => "T-triage-enable-reset-race",
               "workspace_name" => "Triage Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-enable-reset-race", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-enable-reset-race"
             )

    key = Keys.ctl_im_connect(group_id, connect["connect_id"])
    assert {:ok, before_race} = SalixStore.CasRecord.get(key)

    :ok = SalixStore.S3.Fake.set_fault({:pause, :put, key})

    enable_task =
      SystemsRuntime.Task.async(fn ->
        SalixIM.ProviderConnects.set_slack_triage_enabled(
          tenant,
          group_id,
          connect["connect_id"],
          true
        )
      end)

    assert eventually(fn -> SalixStore.S3.Fake.paused?() end, 1200)

    # The reset is a later write than the enable's read.
    SystemsClock.sleep(1)

    assert {:ok, reset} =
             SalixIM.ProviderConnects.update_slack_im_connect(
               tenant,
               group_id,
               connect["connect_id"],
               %{"reset_oauth" => true}
             )

    assert reset["triage_enabled"] == false
    :ok = SalixStore.S3.Fake.release_pause()

    assert settled_await(enable_task) == {:error, :slack_triage_authority_conflict}

    assert {:ok, after_race} = SalixStore.CasRecord.get(key)
    assert after_race["triage_enabled"] == false
    refute after_race["connect_generation"] == before_race["connect_generation"]
    refute Map.has_key?(after_race, "approved_channel_id")
    refute Map.has_key?(after_race, "bot_token")
    refute Map.has_key?(after_race, "workspace_id")

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )
  end

  # Deletion retires the authority without touching any authority member, so an
  # unfenced tombstone left the generation intact while readiness (which demands
  # `deleted_at == nil`) went false — a captured pin that fails its final re-read
  # with no epoch to explain it, a state the reply-settlement model has no room
  # for. Delete rotates in the same CAS so it lands as a plain epoch bump.
  test "Slack connect delete rotates the Triage generation and retires captured pins",
       %{tenant: tenant, group_id: group_id} do
    assert {:ok, connect} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant, group_id, %{
               "app_id" => "A-triage-delete-fence",
               "client_id" => "client-triage-delete-fence",
               "client_secret" => "secret-triage-delete-fence",
               "signing_secret" => "sign-triage-delete-fence"
             })

    assert {:ok, _completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
               "bot_token" => "xoxb-triage-delete-fence",
               "bot_id" => "B-triage-delete-fence",
               "bot_user_id" => "U-triage-delete-fence",
               "workspace_id" => "T-triage-delete-fence",
               "workspace_name" => "Triage Workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "U-owner"
             })

    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => "C-triage-delete-fence", "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"],
               "C-triage-delete-fence"
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               tenant,
               group_id,
               connect["connect_id"],
               true
             )

    assert {:ok, authority} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert :ok = SalixIM.ProviderConnects.verify_slack_triage_authority(authority)

    # The snapshot a redelivered callback carries, captured while the connect
    # was still live. The public entry re-reads the canonical record from it,
    # so it must be the PRE-delete one for the aftermath assertion to mean
    # anything.
    assert {:ok, live_snapshot} =
             SalixIM.ProviderConnects.get_active_connect_by_id(
               group_id,
               connect["connect_id"],
               "slack"
             )

    assert :ok =
             SalixIM.ProviderConnects.delete_im_connect(
               tenant,
               group_id,
               connect["connect_id"]
             )

    assert {:ok, deleted} =
             SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, connect["connect_id"]))

    refute is_nil(deleted["deleted_at"])
    assert ULID.valid?(deleted["connect_generation"])
    refute deleted["connect_generation"] == authority["connect_generation"]

    # The in-flight attempt's final pin re-read fails exactly like every other
    # fenced drift.
    assert {:error, :slack_triage_authority_stale} =
             SalixIM.ProviderConnects.verify_slack_triage_authority(authority)

    assert {:error, :slack_triage_authority_ineligible} =
             SalixIM.ProviderConnects.get_slack_triage_authority(
               tenant,
               group_id,
               connect["connect_id"]
             )

    # The PUBLIC-entry aftermath, asserted rather than asserted-about: the
    # redelivered thread reply is `{:error, :not_found}` at the ingress
    # re-read (`current_slack_ingress_connect/1`, which the web router
    # surfaces as HTTP 404). A deleted connect is NOT an outer-gate 2xx
    # settlement — nothing routes, and no reply matrix is consulted.
    redelivery = %{
      "type" => "event_callback",
      "api_app_id" => "A-triage-delete-fence",
      "team_id" => "T-triage-delete-fence",
      "event_id" => "Ev-triage-delete-fence-redelivery",
      "event" => %{
        "type" => "message",
        "user" => "U-human",
        "text" => "still talking in the thread",
        "channel" => "C-triage-delete-fence",
        "channel_type" => "channel",
        "ts" => "91.200",
        "thread_ts" => "91.100"
      }
    }

    raw = Jason.encode!(redelivery)

    assert {:error, :not_found} =
             SalixIM.ProviderHTTP.handle_slack_event(
               live_snapshot,
               redelivery,
               sign_slack_body(raw, "sign-triage-delete-fence"),
               raw
             )
  end

  # A record the scan read as bare can be DELETED before the backfill's CAS
  # lands. The re-check inside the CAS refuses to establish, and that refusal
  # has to be a true no-op: no same-body PUT over the tombstone the deleter just
  # wrote, and a summary that buckets the record as skipped_deleted — not as
  # established off the generation `delete_im_connect/3` put on the tombstone.
  test "a delete racing the generation backfill skips the record and writes nothing",
       %{tenant: tenant, group_id: group_id} do
    on_exit(fn ->
      if SalixStore.S3.Fake.paused?(), do: SalixStore.S3.Fake.release_pause()
    end)

    connect_id = Ids.new_connect_id()

    bare =
      seed_connect(group_id, connect_id, "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-bf-delete-race",
        "workspace_id" => "T-bf-delete-race",
        "bot_token" => "xoxb-bf-delete-race",
        "oauth_completed_at" => 1
      })

    refute Map.has_key?(bare, "connect_generation")

    key = Keys.ctl_im_connect(group_id, connect_id)

    # Park the backfill's establishing PUT so the delete lands strictly between
    # the scan's read and the CAS commit.
    :ok = SalixStore.S3.Fake.set_fault({:pause, :put, key})

    backfill_task =
      SystemsRuntime.Task.async(fn ->
        SalixIM.ProviderConnects.backfill_slack_connect_generations(dry_run: false)
      end)

    assert eventually(fn -> SalixStore.S3.Fake.paused?() end, 1200)

    assert :ok = SalixIM.ProviderConnects.delete_im_connect(tenant, group_id, connect_id)

    assert {:ok, tombstone} = SalixStore.CasRecord.get(key)
    refute is_nil(tombstone["deleted_at"])
    assert ULID.valid?(tombstone["connect_generation"])

    # From here on the log holds only writes issued AFTER the delete: the parked
    # PUT was logged when it was first attempted, and releasing it replays
    # through `apply_put/5` without logging again.
    :ok = SalixStore.S3.Fake.reset_put_log()
    :ok = SalixStore.S3.Fake.release_pause()

    assert {:ok, summary} = settled_await(backfill_task)

    assert summary == %{
             dry_run: false,
             scanned: 1,
             slack: 1,
             already_generation: 0,
             skipped_deleted: 1,
             established: 0,
             errors: []
           }

    # No write at all after the delete. Content equality alone would NOT catch
    # this: the released PUT fails its precondition, the CAS retries, and a
    # closure returning `rec` instead of the `{:unchanged, rec}` abort would
    # commit a same-body rewrite of the tombstone that is byte-identical.
    refute key in SalixStore.S3.Fake.put_log()
    assert SalixStore.CasRecord.get(key) == {:ok, tombstone}
  end

  describe "backfill_slack_connect_generations/1" do
    setup %{tenant: tenant, group_id: group_id} do
      bare_one =
        seed_connect(group_id, "bf-bare-one", "slack", %{
          "tenant_id" => tenant,
          "app_id" => "A-bf-bare-one",
          "workspace_id" => "T-bf-bare-one",
          "bot_token" => "xoxb-bf-bare-one",
          "oauth_completed_at" => 1
        })

      bare_two =
        seed_connect(group_id, "bf-bare-two", "slack", %{
          "tenant_id" => tenant,
          "app_id" => "A-bf-bare-two",
          "workspace_id" => "T-bf-bare-two",
          "bot_token" => "xoxb-bf-bare-two",
          "oauth_completed_at" => 1
        })

      generational =
        seed_connect(group_id, "bf-generational", "slack", %{
          "tenant_id" => tenant,
          "app_id" => "A-bf-generational",
          "workspace_id" => "T-bf-generational",
          "bot_token" => "xoxb-bf-generational",
          "connect_generation" => ULID.generate(),
          "oauth_completed_at" => 1
        })

      deleted =
        seed_connect(group_id, "bf-deleted", "slack", %{
          "tenant_id" => tenant,
          "app_id" => "A-bf-deleted",
          "workspace_id" => "T-bf-deleted",
          "bot_token" => "xoxb-bf-deleted",
          "oauth_completed_at" => 1,
          "deleted_at" => SystemsClock.system_time(:millisecond)
        })

      feishu =
        seed_connect(group_id, "bf-feishu", "feishu", %{
          "tenant_id" => tenant,
          "app_id" => "cli-bf-feishu",
          "app_secret" => "fs-bf-feishu"
        })

      {:ok,
       seeded: %{
         "bf-bare-one" => bare_one,
         "bf-bare-two" => bare_two,
         "bf-generational" => generational,
         "bf-deleted" => deleted,
         "bf-feishu" => feishu
       }}
    end

    test "defaults to a dry run that reports the work without writing", %{
      group_id: group_id,
      seeded: seeded
    } do
      assert {:ok, summary} = SalixIM.ProviderConnects.backfill_slack_connect_generations()

      assert summary == %{
               dry_run: true,
               scanned: 5,
               slack: 4,
               already_generation: 1,
               skipped_deleted: 1,
               established: 2,
               errors: []
             }

      Enum.each(seeded, fn {connect_id, rec} ->
        assert SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, connect_id)) == {:ok, rec}
      end)
    end

    test "a real run establishes exactly the generation-less active Slack connects and is idempotent",
         %{group_id: group_id, seeded: seeded} do
      assert {:ok, summary} =
               SalixIM.ProviderConnects.backfill_slack_connect_generations(dry_run: false)

      assert summary == %{
               dry_run: false,
               scanned: 5,
               slack: 4,
               already_generation: 1,
               skipped_deleted: 1,
               established: 2,
               errors: []
             }

      assert {:ok, bare_one} =
               SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, "bf-bare-one"))

      assert {:ok, bare_two} =
               SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, "bf-bare-two"))

      assert ULID.valid?(bare_one["connect_generation"])
      assert ULID.valid?(bare_two["connect_generation"])
      refute bare_one["connect_generation"] == bare_two["connect_generation"]

      assert Map.drop(bare_one, ["connect_generation", "updated_at"]) ==
               Map.drop(seeded["bf-bare-one"], ["connect_generation", "updated_at"])

      # Untouched: a record that already carried an epoch, a tombstone whose
      # epoch is retired, and every non-Slack provider.
      Enum.each(["bf-generational", "bf-deleted", "bf-feishu"], fn connect_id ->
        assert SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, connect_id)) ==
                 {:ok, seeded[connect_id]}
      end)

      assert {:ok, second} =
               SalixIM.ProviderConnects.backfill_slack_connect_generations(dry_run: false)

      assert second == %{
               dry_run: false,
               scanned: 5,
               slack: 4,
               already_generation: 3,
               skipped_deleted: 1,
               established: 0,
               errors: []
             }

      assert SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, "bf-bare-one")) ==
               {:ok, bare_one}

      assert SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, "bf-bare-two")) ==
               {:ok, bare_two}
    end

    test "a backfilled generation does not disturb a live captured authority", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_agent_id
    } do
      delete_slack_triage_channel_cutover_marker!()

      seed_raw_connect(group_id, "bf-live-authority", "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-bf-live",
        "workspace_id" => "T-bf-live",
        "bot_token" => "xoxb-bf-live",
        "bot_id" => "B-bf-live",
        "bot_user_id" => "U-bf-live",
        "approved_channel_id" => "C-bf-live",
        "inbound_agent_id" => router_agent_id,
        "connect_generation" => ULID.generate(),
        "triage_enabled" => true,
        "oauth_completed_at" => 1
      })

      assert {:ok, authority} =
               SalixIM.ProviderConnects.get_slack_triage_authority(
                 tenant,
                 group_id,
                 "bf-live-authority"
               )

      assert {:ok, _summary} =
               SalixIM.ProviderConnects.backfill_slack_connect_generations(dry_run: false)

      assert :ok = SalixIM.ProviderConnects.verify_slack_triage_authority(authority)
    end

    test "rejects a non-boolean dry_run option" do
      assert {:error, :invalid_slack_generation_backfill_options} =
               SalixIM.ProviderConnects.backfill_slack_connect_generations(dry_run: "yes")
    end
  end

  describe "list_connects/1" do
    test "external connects come from im_connects and hide incomplete/disabled rows",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      slack_generation = ULID.generate()

      seed_connect(group_id, "sl1", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T1",
        "workspace_name" => "Acme",
        "enterprise_id" => "E9",
        "bot_token" => "xoxb-test",
        "granted_bot_scopes" => ["chat:write", "canvases:write"],
        "granted_bot_scopes_generation" => slack_generation,
        "connect_generation" => slack_generation,
        "oauth_completed_at" => 1
      })

      seed_connect(group_id, "sl2", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T2",
        "bot_token" => "xoxb-test",
        "oauth_completed_at" => 1
      })

      seed_connect(group_id, "tg1", "telegram", %{
        "tenant_id" => tenant,
        "bot_token" => "tg-token",
        "status" => "connected",
        "bot_user_id" => "1001",
        "bot_username" => "bridge_bot"
      })

      seed_connect(group_id, "wx1", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-1",
        "base_url" => "https://wechat.example",
        "token" => "wx-secret",
        "latest_context_token" => "ctx-secret"
      })

      seed_connect(group_id, "fs1", "feishu", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "app_id" => "cli_secret",
        "app_name" => "Bridge",
        "app_secret" => "fs-secret",
        "verification_token" => "verify-secret",
        "encrypt_key" => "encrypt-secret",
        "tenant_key" => "tenant-a"
      })

      # Hidden: incomplete OAuth, disabled, deleted, blank workspace id.
      seed_connect(group_id, "sl3", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T3",
        "workspace_name" => "Half",
        "bot_token" => "xoxb-test",
        "oauth_completed_at" => 0
      })

      seed_connect(group_id, "sl4", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T4",
        "bot_token" => "xoxb-test",
        "oauth_completed_at" => 1,
        "disabled_at" => 123
      })

      seed_connect(group_id, "sl5", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T5",
        "bot_token" => "xoxb-test",
        "oauth_completed_at" => 1,
        "deleted_at" => 456
      })

      seed_connect(group_id, "sl-blank", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "",
        "bot_token" => "xoxb-test",
        "oauth_completed_at" => 1
      })

      seed_connect(group_id, "tg-pending", "telegram", %{
        "tenant_id" => tenant,
        "status" => "configured",
        "bot_token" => "tg-token"
      })

      seed_connect(group_id, "wx-pending", "wechat", %{
        "tenant_id" => tenant,
        "status" => "pending",
        "wechat_id" => "wx-pending"
      })

      seed_connect(group_id, "fs-error", "feishu", %{
        "tenant_id" => tenant,
        "status" => "error",
        "app_id" => "cli_error",
        "app_name" => "Broken"
      })

      assert {:ok, connects} = Provider.list_connects(agent_id)
      slack = Enum.filter(connects, &(&1["provider"] == "slack"))

      assert slack == [
               %{
                 "connect_id" => "sl1",
                 "provider" => "slack",
                 "workspace_id" => "T1",
                 "workspace_name" => "Acme",
                 "enterprise_id" => "E9",
                 "oauth_bot_scopes" => %{
                   "status" => "known",
                   "scopes" => ["canvases:write", "chat:write"],
                   "observed_at" => 1
                 }
               },
               %{
                 "connect_id" => "sl2",
                 "provider" => "slack",
                 "workspace_id" => "T2",
                 "workspace_name" => "",
                 "oauth_bot_scopes" => %{"status" => "unknown"}
               }
             ]

      assert Enum.find(connects, &(&1["connect_id"] == "tg1")) == %{
               "connect_id" => "tg1",
               "provider" => "telegram",
               "bot_user_id" => "1001",
               "bot_username" => "bridge_bot"
             }

      assert Enum.filter(connects, &(&1["provider"] == "wechat")) == [
               %{"connect_id" => "wx1", "provider" => "wechat", "wechat_id" => "wx-1"}
             ]

      assert Enum.find(connects, &(&1["connect_id"] == "fs1")) == %{
               "connect_id" => "fs1",
               "provider" => "feishu",
               "app_name" => "Bridge",
               "tenant_key" => "tenant-a"
             }

      refute Enum.any?(connects, &(&1["connect_id"] in ["tg-pending", "wx-pending", "fs-error"]))

      forbidden =
        ~w(app_id app_secret verification_token encrypt_key bot_token token latest_context_token api_base_url file_base_url tool_name api apis params)

      for connect <- connects, key <- forbidden do
        refute Map.has_key?(connect, key), "#{connect["connect_id"]} leaked #{key}"
      end
    end
  end

  # ---- provider manuals ----

  describe "provider_manual/1" do
  end

  # ---- slack delivery ----

  describe "call_api/4 slack" do
    setup %{tenant: tenant, group_id: group_id} do
      seed_connect(group_id, "sl1", "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A1",
        "signing_secret" => "task-card-signing-secret",
        "workspace_id" => "T1",
        "workspace_name" => "Acme",
        "bot_user_id" => "Ubot",
        "bot_token" => "xoxb-test",
        "oauth_completed_at" => 1
      })

      %{slack_connect_id: "sl1"}
    end

    test "Router Slack replies can target another thread or channel regardless of activation source",
         %{
           agent_id: agent_id,
           slack_connect_id: connect_id
         } do
      source_message_id = "im_provider:slack:#{connect_id}:event-source-thread"

      trusted_origin = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "source_message_id" => source_message_id,
        "provider_context" => %{
          "connect_id" => connect_id,
          "channel_id" => "C-thread-race",
          "thread_ts" => "1788502784.380329",
          "message_ts" => "1788502784.380329"
        }
      }

      prior_source_message_id = "im_provider:slack:#{connect_id}:event-prior-thread"

      prior_origin =
        trusted_origin
        |> put_in(["source_message_id"], prior_source_message_id)
        |> put_in(["provider_context", "thread_ts"], "1788502784.112249")
        |> put_in(["provider_context", "message_ts"], "1788502784.112249")

      metadata = %{
        "tool_context" => %{
          "acting" =>
            SalixStore.ActingPerson.encode({:person, trusted_origin, source_message_id}),
          "source_message_ids" => [prior_source_message_id, source_message_id],
          "trusted_origins" => [prior_origin, trusted_origin]
        }
      }

      for {channel, thread_ts, context} <- [
            {"C-thread-race", "1788502784.112249", metadata},
            {"C-other", "1788502784.380329", metadata},
            {"C-thread-race", "1788502784.380329",
             put_in(
               metadata,
               ["tool_context", "acting", "source_message_id"],
               "internal-current-source"
             )},
            {"C-thread-race", "1788502784.380329", metadata}
          ] do
        MockSlack.respond("chat.postMessage", %{
          "ok" => true,
          "channel" => channel,
          "ts" => "1788502785.000001"
        })

        before_count = length(MockSlack.requests("chat.postMessage"))

        assert {:ok, %{"channel" => ^channel}} =
                 call(
                   agent_id,
                   "slack",
                   "slack.post_message",
                   connect_id,
                   %{"channel" => channel, "thread_ts" => thread_ts, "text" => "Router reply"},
                   context
                 )

        requests = MockSlack.requests("chat.postMessage")
        assert length(requests) == before_count + 1

        request = List.last(requests)
        assert request.params["channel"] == channel
        assert request.params["thread_ts"] == thread_ts
      end

      # Removing the activation fence does not make unknown connects accessible.
      before_count = length(MockSlack.requests("chat.postMessage"))

      assert {:error, "connect not found"} =
               call(
                 agent_id,
                 "slack",
                 "slack.post_message",
                 "sl-other",
                 %{"channel" => "C-other", "thread_ts" => "1.0", "text" => "Router reply"},
                 metadata
               )

      assert length(MockSlack.requests("chat.postMessage")) == before_count
    end

    test "Router explicitly hands a Slack thread to an existing Task", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
      SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

      on_exit(fn ->
        restore(:salix_im, :agent_delivery_mod, previous_delivery)
        SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
      end)

      start_supervised!(SalixIM.MentionReplyLatency)
      handler = {__MODULE__, :worker_mention_latency}

      :ok =
        SystemsRuntime.Telemetry.attach(
          handler,
          [:salix, :agent_message, :reply],
          &__MODULE__.mention_latency/4,
          SystemsRuntime.Proc.self()
        )

      on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Own the Slack handover")

      settle_receive({:agent_delivery, ^worker_id, _initial_task_payload, _initial_task_opts})

      put_conversation_links_config(
        tenant,
        "https://teams.example.test/tasks/{tenant_id}/{group_id}/{conversation_id}"
      )

      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C-handover",
        "ts" => "70.200"
      })

      params = %{
        "conversation_id" => conversation_id,
        "channel" => "C-handover",
        "thread_ts" => "70.100"
      }

      assert {:ok,
              %{
                "conversation_id" => ^conversation_id,
                "participant_id" => participant_id,
                "channel" => "C-handover",
                "thread_ts" => "70.100",
                "binding_status" => "created"
              }} =
               call(
                 router_id,
                 "slack",
                 "slack.bind_thread_to_task",
                 connect_id,
                 params,
                 %{"tool_call_id" => "bind-slack-task-thread"}
               )

      assert Ids.valid_participant_id?(participant_id)

      binding_key =
        Keys.ctl_im_slack_thread_binding(
          group_id,
          connect_id,
          "C-handover",
          "70.100"
        )

      assert {:ok,
              %{
                "version" => 3,
                "binding_type" => "task",
                "binding_status" => "active",
                "conversation_id" => ^conversation_id,
                "participant_id" => ^participant_id
              }} = SalixStore.CasRecord.get(binding_key)

      route_key =
        Keys.ctl_im_slack_thread_route_owner(
          group_id,
          "T1",
          "C-handover",
          "70.100000"
        )

      assert {:ok, %{"schema" => "comma.slack-thread-route-owner.v4", "owner" => "task"}} =
               SalixStore.CasRecord.get(route_key)

      assert {:ok, %{"participants" => participants}} =
               Conversations.list_group_conversation_participants(group_id, conversation_id)

      assert %{
               "participant_id" => ^participant_id,
               "actor_type" => "provider",
               "provider" => "slack",
               "role_label" => "slack_thread",
               "payload" => %{
                 "connect_id" => ^connect_id,
                 "channel_id" => "C-handover",
                 "thread_ts" => "70.100"
               }
             } = Enum.find(participants, &(&1["participant_id"] == participant_id))

      expected_url =
        "https://teams.example.test/tasks/#{tenant}/#{group_id}/#{conversation_id}"

      expected_fallback = "Task Own the Slack handover: #{expected_url}"

      assert eventually(fn ->
               Enum.any?(MockSlack.requests("chat.postMessage"), fn request ->
                 request.params["channel"] == "C-handover" and
                   request.params["thread_ts"] == "70.100" and
                   request.params["text"] == expected_fallback and
                   conversation_link_card?(
                     request,
                     "Own the Slack handover",
                     expected_url
                   )
               end)
             end)

      assert {:ok, %{"binding_status" => "exists", "participant_id" => ^participant_id}} =
               call(
                 router_id,
                 "slack",
                 "slack.bind_thread_to_task",
                 connect_id,
                 params,
                 %{"tool_call_id" => "bind-slack-task-thread-retry"}
               )

      assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 1 end)

      assert {:ok, %{"binding_status" => "binding"}} =
               SalixStore.CasRecord.update(
                 binding_key,
                 fn current -> Map.put(current, "binding_status", "binding") end,
                 create: false
               )

      connect =
        case SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack") do
          {:ok, connect} -> connect
        end

      follow_up =
        slack_envelope("Ev-task-thread-follow-up", %{
          "type" => "message",
          "user" => "U-requester",
          "user_profile" => %{"display_name" => "Task Requester"},
          "text" => "This must go straight to the existing Task.",
          "channel" => "C-handover",
          "channel_type" => "channel",
          "ts" => "70.300",
          "thread_ts" => "70.100"
        })

      follow_up_raw = Jason.encode!(follow_up)

      # Task ownership selects the destination; it cannot turn an instruction
      # explicitly addressed to somebody else into input for this Task.
      incident_trigger = @incident_trigger

      other_recipient =
        follow_up
        |> Map.put("event_id", "Ev-task-thread-other-recipient")
        |> put_in(["event", "text"], incident_trigger["text"])
        |> put_in(["event", "blocks"], incident_trigger["blocks"])
        |> put_in(["event", "ts"], "70.299")

      other_raw = Jason.encode!(other_recipient)

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 other_recipient,
                 sign_slack_body(other_raw, "task-card-signing-secret"),
                 other_raw
               )

      assert {:ok, task_messages} =
               Conversations.list_group_conversation_messages(group_id, conversation_id,
                 limit: 20
               )

      refute Enum.any?(task_messages, fn message ->
               message["source_message_id"] ==
                 "im_provider:slack:#{connect_id}:Ev-task-thread-other-recipient"
             end)

      refute_received {:agent_delivery, ^worker_id, _, _}

      assert {:ok, :accepted} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 follow_up,
                 sign_slack_body(follow_up_raw, "task-card-signing-secret"),
                 follow_up_raw
               )

      assert MockSlack.requests("conversations.replies") == []

      assert eventually(fn ->
               case Conversations.list_group_conversation_messages(
                      group_id,
                      conversation_id,
                      limit: 20
                    ) do
                 {:ok, messages} ->
                   Enum.any?(messages, fn message ->
                     message["source_message_id"] ==
                       "im_provider:slack:#{connect_id}:Ev-task-thread-follow-up" and
                       message["participant_id"] == participant_id and
                       message["actor_type"] == "provider_user" and
                       message["user_id"] == "U-requester"
                   end)

                 _ ->
                   false
               end
             end)

      settle_receive({:agent_delivery, ^worker_id, follow_up_payload, _follow_up_opts})
      assert follow_up_payload.content == "This must go straight to the existing Task."

      broadcast_follow_up =
        slack_envelope("Ev-task-thread-broadcast-follow-up", %{
          "type" => "message",
          "subtype" => "thread_broadcast",
          "user" => "U-requester",
          "text" => "This broadcast reply still belongs to the Task.",
          "channel" => "C-handover",
          "channel_type" => "channel",
          "ts" => "70.325",
          "thread_ts" => "70.100"
        })

      broadcast_raw = Jason.encode!(broadcast_follow_up)

      assert {:ok, :accepted} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 broadcast_follow_up,
                 sign_slack_body(broadcast_raw, "task-card-signing-secret"),
                 broadcast_raw
               )

      broadcast_source_id =
        "im_provider:slack:#{connect_id}:Ev-task-thread-broadcast-follow-up"

      assert eventually(fn ->
               case Conversations.list_group_conversation_messages(
                      group_id,
                      conversation_id,
                      limit: 20
                    ) do
                 {:ok, messages} ->
                   Enum.any?(messages, fn message ->
                     message["source_message_id"] == broadcast_source_id and
                       message["participant_id"] == participant_id and
                       SalixIM.ConversationMessage.text_content(message["content"]) ==
                         "This broadcast reply still belongs to the Task."
                   end)

                 _ ->
                   false
               end
             end)

      settle_receive({:agent_delivery, ^worker_id, broadcast_payload, _broadcast_opts})
      assert broadcast_payload.content == "This broadcast reply still belongs to the Task."

      mentioned_follow_up =
        slack_envelope("Ev-task-thread-mentioned-follow-up", %{
          "type" => "app_mention",
          "user" => "U-requester",
          "text" => "<@Ubot> This mention still belongs to the Task.",
          "channel" => "C-handover",
          "channel_type" => "channel",
          "ts" => "70.350",
          "thread_ts" => "70.100"
        })

      mentioned_raw = Jason.encode!(mentioned_follow_up)

      assert {:ok, :accepted} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 mentioned_follow_up,
                 sign_slack_body(mentioned_raw, "task-card-signing-secret"),
                 mentioned_raw
               )

      mentioned_source_id =
        "im_provider:slack:#{connect_id}:Ev-task-thread-mentioned-follow-up"

      assert eventually(fn ->
               case Conversations.list_group_conversation_messages(
                      group_id,
                      conversation_id,
                      limit: 20
                    ) do
                 {:ok, messages} ->
                   Enum.any?(messages, fn message ->
                     message["source_message_id"] == mentioned_source_id and
                       message["participant_id"] == participant_id and
                       SalixIM.ConversationMessage.text_content(message["content"]) ==
                         "This mention still belongs to the Task."
                   end)

                 _ ->
                   false
               end
             end)

      settle_receive({:agent_delivery, ^worker_id, mentioned_payload, mentioned_opts})
      assert mentioned_payload.content == "This mention still belongs to the Task."

      assert {:ok, %{"data" => conversations}} =
               Conversations.list_group_conversations(group_id, limit: 100)

      assert Enum.count(conversations, &(&1["kind"] == "agent_task")) == 1

      {:ok, router_session_id} =
        SalixIM.ProviderConnects.agent_group_router_session_id(router_id, group_id)

      case SalixAgent.TestSupport.SessionData.read(router_id, router_session_id) do
        {:ok, session} ->
          refute Enum.any?(session.messages, fn message ->
                   message.source_message_id in [
                     "im_provider:slack:#{connect_id}:Ev-task-thread-follow-up",
                     broadcast_source_id,
                     mentioned_source_id
                   ]
                 end)

        {:error, :not_found} ->
          :ok
      end

      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C-handover",
        "ts" => "70.390"
      })

      assert {:ok, _sent} =
               call(
                 worker_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{"conversation_id" => conversation_id, "content" => "On it."},
                 %{
                   "tool_context" => %{
                     "acting" => %{
                       "kind" => "source",
                       "origin" => %{},
                       "source_message_id" => mentioned_opts[:source_message_id]
                     }
                   }
                 }
               )

      settle_receive(
        {:mention_latency, [:salix, :agent_message, :reply], %{provider: "slack"}, %{latency: 40}}
      )

      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C-handover",
        "ts" => "70.400"
      })

      assert {:ok, %{"inserted" => true} = worker_reply} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "client_request_id" => "task-thread-worker-reply",
                   "content" => "Worker reply through the Task participant."
                 }
               )

      assert eventually(fn ->
               Enum.any?(MockSlack.requests("chat.postMessage"), fn request ->
                 request.params["channel"] == "C-handover" and
                   request.params["thread_ts"] == "70.100" and
                   request.params["text"] == "Worker reply through the Task participant."
               end)
             end)

      assert Ids.valid_message_id?(worker_reply["message_id"])
    end

    test "Stage A stale ingress cannot complete across a future unbinding fence", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      {conversation_id, _worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Fence a stale Stage A ingress")

      params = %{
        "conversation_id" => conversation_id,
        "channel" => "C-future-unbinding-fence",
        "thread_ts" => "73.300"
      }

      assert {:ok, %{"participant_id" => participant_id}} =
               call(router_id, "slack", "slack.bind_thread_to_task", connect_id, params)

      binding_key =
        Keys.ctl_im_slack_thread_binding(
          group_id,
          connect_id,
          params["channel"],
          params["thread_ts"]
        )

      assert {:ok, %{"binding_token" => binding_token}} =
               SalixStore.CasRecord.get(binding_key)

      {:ok, connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack")

      ingress = SalixIM.Provider.Slack.ConversationIngress
      parent = SystemsRuntime.Proc.self()

      stale_ingress =
        SystemsRuntime.Proc.spawn(fn ->
          SystemsRuntime.Proc.receive do
            :go ->
              result =
                ingress.append_task_thread_message(connect, %{
                  "channel_id" => params["channel"],
                  "thread_ts" => params["thread_ts"],
                  "message_ts" => "73.350",
                  "source_message_id" => "stage-a-stale-ingress-after-fence",
                  "user_id" => "U-requester",
                  "content" => "This stale request must not cross the future fence."
                })

              SystemsRuntime.Proc.send(parent, {:stage_a_stale_ingress_result, result})
          end
        end)

      # The stale ingress has read the active binding when its completion
      # write parks; the write lands only after the fence below.
      :ok = SalixStore.S3.Fake.set_fault_for(stale_ingress, {:pause, :put, binding_key})

      on_exit(fn ->
        if SalixStore.S3.Fake.paused?(), do: SalixStore.S3.Fake.release_pause()
      end)

      SystemsRuntime.Proc.send(stale_ingress, :go)
      :ok = SalixStore.S3.Fake.await_pause()

      assert {:ok,
              %{
                "version" => 4,
                "binding_status" => "unbinding",
                "binding_token" => ^binding_token
              }} =
               SalixStore.CasRecord.update(
                 binding_key,
                 fn current ->
                   current
                   |> Map.put("version", 4)
                   |> Map.put("binding_status", "unbinding")
                   |> Map.put("updated_at", SystemsClock.system_time(:millisecond))
                 end,
                 create: false
               )

      assert {:ok, %{"state" => "inactive"}} =
               ConversationServer.deactivate_group_conversation_participant_if_payload(
                 group_id,
                 conversation_id,
                 participant_id,
                 %{"task_thread_binding_token" => binding_token}
               )

      :ok = SalixStore.S3.Fake.release_pause()

      settle_receive({:stage_a_stale_ingress_result, stale_result})

      assert stale_result in [
               {:error, :slack_thread_binding_conflict},
               {:error, :participant_binding_generation_mismatch},
               {:error, {:bad_request, "message participant target is missing or invalid"}}
             ]

      assert {:ok,
              %{
                "version" => 4,
                "binding_status" => "unbinding",
                "binding_token" => ^binding_token
              }} = SalixStore.CasRecord.get(binding_key)

      assert {:ok, %{"state" => "inactive"}} =
               Conversations.get_group_conversation_participant(
                 group_id,
                 conversation_id,
                 participant_id
               )

      assert {:ok, messages} =
               Conversations.list_group_conversation_messages(group_id, conversation_id,
                 limit: 20
               )

      refute Enum.any?(
               messages,
               &(&1["source_message_id"] == "stage-a-stale-ingress-after-fence")
             )
    end

    test "Stage A delivery fence waits for in-flight Slack IO and suppresses queued output", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      parent = SystemsRuntime.Proc.self()

      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Fence Task output delivery")

      params = %{
        "conversation_id" => conversation_id,
        "channel" => "C-delivery-fence",
        "thread_ts" => "73.500"
      }

      assert {:ok, %{"participant_id" => participant_id}} =
               call(router_id, "slack", "slack.bind_thread_to_task", connect_id, params)

      binding_key =
        Keys.ctl_im_slack_thread_binding(
          group_id,
          connect_id,
          params["channel"],
          params["thread_ts"]
        )

      assert {:ok, %{"binding_token" => binding_token}} =
               SalixStore.CasRecord.get(binding_key)

      MockSlack.respond_with("chat.postMessage", fn request ->
        SystemsRuntime.Proc.send(
          parent,
          {:task_thread_delivery_started, SystemsRuntime.Proc.self(), request}
        )

        SystemsRuntime.Proc.receive do
          :release_task_thread_delivery ->
            %{"ok" => true, "channel" => request.params["channel"], "ts" => "73.510"}
        end
      end)

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "content" => "First output is already in flight.",
                   "client_request_id" => "task-thread-delivery-fence-first"
                 }
               )

      settle_receive({:task_thread_delivery_started, request_pid, first_request})
      assert first_request.params["channel"] == params["channel"]
      assert first_request.params["thread_ts"] == params["thread_ts"]

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "content" => "Second queued output must be fenced.",
                   "client_request_id" => "task-thread-delivery-fence-second"
                 }
               )

      delivery_fence =
        "delivery-fence-" <>
          Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

      assert {:ok, %{"barrier_status" => "pending", "cutoff_seq" => cutoff_seq}} =
               ConversationServer.fence_group_conversation_provider_participant_incarnation(
                 group_id,
                 conversation_id,
                 participant_id,
                 %{"task_thread_binding_token" => binding_token},
                 delivery_fence
               )

      assert is_integer(cutoff_seq) and cutoff_seq > 0
      assert length(MockSlack.requests("chat.postMessage")) == 1

      SystemsRuntime.Proc.send(request_pid, :release_task_thread_delivery)

      assert eventually(
               fn ->
                 match?(
                   {:ok,
                    %{
                      "barrier_status" => "settled",
                      "delivery_fence" => ^delivery_fence
                    }},
                   ConversationServer.fence_group_conversation_provider_participant_incarnation(
                     group_id,
                     conversation_id,
                     participant_id,
                     %{"task_thread_binding_token" => binding_token},
                     delivery_fence
                   )
                 )
               end,
               1200
             )

      SystemsClock.sleep(100)

      assert [only_request] = MockSlack.requests("chat.postMessage")
      assert only_request.params["text"] == "First output is already in flight."

      assert {:ok,
              %{
                "state" => "inactive",
                "delivery_cursor_seq" => ^cutoff_seq,
                "task_thread_delivery_fence" => %{
                  "fence_token" => ^delivery_fence,
                  "binding_token" => ^binding_token
                }
              }} =
               Conversations.get_group_conversation_participant(
                 group_id,
                 conversation_id,
                 participant_id
               )
    end

    test "Task thread handover is create-once and cannot replace another owner", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      {first_conversation_id, first_worker_id} =
        create_slack_task!(tenant, group_id, router_id, "First Task owns the thread")

      {second_conversation_id, _second_worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Second Task cannot steal it")

      params = %{
        "conversation_id" => first_conversation_id,
        "channel" => "C-binding-conflict",
        "thread_ts" => "71.100"
      }

      assert {:ok, %{"conversation_id" => ^first_conversation_id}} =
               call(
                 router_id,
                 "slack",
                 "slack.bind_thread_to_task",
                 connect_id,
                 params
               )

      assert {:error, reason} =
               call(
                 router_id,
                 "slack",
                 "slack.bind_thread_to_task",
                 connect_id,
                 %{params | "conversation_id" => second_conversation_id}
               )

      assert inspect(reason) =~ "slack_thread_binding_conflict"

      assert {:ok, %{"conversation_id" => ^first_conversation_id}} =
               SalixStore.CasRecord.get(
                 Keys.ctl_im_slack_thread_binding(
                   group_id,
                   connect_id,
                   "C-binding-conflict",
                   "71.100"
                 )
               )

      assert {:ok, %{"participants" => second_participants}} =
               Conversations.list_group_conversation_participants(
                 group_id,
                 second_conversation_id
               )

      refute Enum.any?(second_participants, fn participant ->
               participant["role_label"] == "slack_thread" and
                 get_in(participant, ["payload", "channel_id"]) == "C-binding-conflict"
             end)

      {:ok, connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack")

      assert {:ok, worker_binding_result} =
               SalixIM.Provider.Slack.ConversationIngress.append_worker_thread_message(
                 connect,
                 first_worker_id,
                 %{
                   "channel_id" => "C-worker-owned",
                   "thread_ts" => "72.100",
                   "message_ts" => "72.100",
                   "source_message_id" => "worker-owned-thread-root",
                   "user_id" => "U-requester",
                   "content" => "Worker-owned thread"
                 }
               )

      assert worker_binding_result["conversation_id"] != first_conversation_id

      assert {:error, worker_conflict} =
               call(
                 router_id,
                 "slack",
                 "slack.bind_thread_to_task",
                 connect_id,
                 %{
                   "conversation_id" => first_conversation_id,
                   "channel" => "C-worker-owned",
                   "thread_ts" => "72.100"
                 }
               )

      assert inspect(worker_conflict) =~ "slack_thread_binding_conflict"
    end

    test "Router-owned native Task card follows the authoritative plain-Task lifecycle", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Build the launch report",
          command: "Build the launch report with revenue, adoption, and launch-risk findings."
        )

      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C-task",
        "ts" => "10.100"
      })

      MockSlack.respond("chat.update", %{
        "ok" => true,
        "channel" => "C-task",
        "ts" => "10.100"
      })

      params = %{
        "conversation_id" => conversation_id,
        "channel" => "C-task",
        "thread_ts" => "10.000"
      }

      assert {:ok, %{"delivery_status" => "queued", "task_id" => task_id}} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 params,
                 %{"tool_call_id" => "task-card-create"}
               )

      assert {:error, :not_found} =
               SalixStore.CasRecord.get(
                 Keys.ctl_im_slack_thread_binding(
                   group_id,
                   connect_id,
                   params["channel"],
                   params["thread_ts"]
                 )
               )

      assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 1 end)
      initial = MockSlack.last_request("chat.postMessage") |> slack_task_card_from_request()
      assert initial["type"] == "task_card"
      assert initial["task_id"] == task_id
      assert initial["title"] == "Build the launch report"
      assert initial["status"] == "in_progress"

      assert slack_task_card_details(initial) == "Model: Comma"
      refute Map.has_key?(initial, "output")

      participant = task_card_participant!(group_id, conversation_id)

      assert eventually(fn ->
               case Conversations.get_group_conversation_participant(
                      group_id,
                      conversation_id,
                      participant["participant_id"]
                    ) do
                 {:ok, current} -> get_in(current, ["payload", "message_ts"]) == "10.100"
                 _ -> false
               end
             end)

      assert {:ok, %{"delivery_status" => "exists", "task_id" => ^task_id}} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 params,
                 %{"tool_call_id" => "task-card-create"}
               )

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "content" => "Drafted the data section.",
                   "client_request_id" => "task-card-progress"
                 }
               )

      assert eventually(fn ->
               case List.last(MockSlack.requests("chat.update")) do
                 nil ->
                   false

                 request ->
                   card = slack_task_card_from_request(request)

                   card["status"] == "in_progress" and
                     slack_task_card_details(card) == "Model: Comma" and
                     slack_task_card_output(card) == "Drafted the data section."
               end
             end)

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "content" => "The launch report is ready.",
                   "client_request_id" => "task-card-result"
                 }
               )

      assert {:ok, %{"status" => "ready_for_review", "updated_at" => review_version}} =
               ConversationServer.update_group_conversation(group_id, conversation_id, %{
                 "status" => "ready_for_review"
               })

      assert eventually(fn ->
               card =
                 MockSlack.requests("chat.update")
                 |> List.last()
                 |> slack_task_card_from_request()

               card["status"] == "complete" and
                 slack_task_card_output(card) == "The launch report is ready." and
                 slack_task_card_details(card) ==
                   "Model: Comma\n\nWorker: Drafted the data section."
             end)

      assert {:ok, %{"status" => "completed"}} =
               ConversationServer.accept_task_review(group_id, conversation_id, review_version)

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 router_id,
                 %{
                   "content" => "Add an executive summary.",
                   "client_request_id" => "task-card-reopen"
                 }
               )

      assert {:ok, %{"status" => "completed"}} =
               Conversations.get_group_conversation(group_id, conversation_id)

      assert {:ok, %{"status" => "active"}} =
               ConversationServer.update_group_conversation(group_id, conversation_id, %{
                 "status" => "active"
               })

      assert eventually(fn ->
               case List.last(MockSlack.requests("chat.update")) do
                 nil ->
                   false

                 request ->
                   reopened = slack_task_card_from_request(request)

                   reopened["status"] == "in_progress" and
                     slack_task_card_details(reopened) ==
                       "Model: Comma\n\nWorker: Drafted the data section.\n\nWorker: The launch report is ready." and
                     slack_task_card_output(reopened) == "Add an executive summary."
               end
             end)

      assert length(MockSlack.requests("chat.postMessage")) == 1
    end

    test "Tasks that answer one Slack thread share one rollup Task card", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      source = fn connect, thread ->
        %{
          "task_reply_source" => %{
            "provider" => "slack",
            "connect_id" => connect,
            "channel" => "C-roll",
            "thread_ts" => thread,
            "source_message_id" => "im_provider:slack:#{connect}:C-roll:#{thread}"
          }
        }
      end

      task! = fn title, refs ->
        create_slack_task!(tenant, group_id, router_id, title, source_refs: refs)
      end

      post = fn conversation_id, thread ->
        call(router_id, "slack", "slack.post_task_card", connect_id, %{
          "conversation_id" => conversation_id,
          "channel" => "C-roll",
          "thread_ts" => thread
        })
      end

      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C-roll",
        "ts" => "30.100"
      })

      MockSlack.respond("chat.update", %{"ok" => true, "channel" => "C-roll", "ts" => "30.100"})

      rollup_card? = fn title, status, lines ->
        case List.last(MockSlack.requests("chat.update")) do
          %{params: %{"ts" => "30.100"}} = request ->
            card = slack_task_card_from_request(request)

            card["title"] == title and card["status"] == status and
              String.split(slack_task_card_output(card) || "", "\n") == lines

          _none ->
            false
        end
      end

      # One Task: the one-Task card, unchanged.
      {first, _worker} = task!.("Research the fix", source.(connect_id, "30.000"))
      assert {:ok, %{"delivery_status" => "queued"} = first_card} = post.(first, "30.000")
      refute Map.has_key?(first_card, "rollup_conversation_id")
      assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 1 end)
      single = MockSlack.last_request("chat.postMessage") |> slack_task_card_from_request()
      assert single["title"] == "Research the fix"
      assert slack_task_card_details(single) == "Model: Comma"

      assert eventually(fn ->
               task_card_participant!(group_id, first)["payload"]["message_ts"] == "30.100"
             end)

      # A second and a third Task of the thread update that card in place.
      {second, second_worker} = task!.("Fix the parser", source.(connect_id, "30.000"))
      {third, _worker} = task!.("Fix the renderer", source.(connect_id, "30.000"))
      assert {:ok, %{"rollup_conversation_id" => ^first}} = post.(second, "30.000")

      assert eventually(fn ->
               rollup_card?.("2 parallel tasks (0/2 done)", "in_progress", [
                 "Work in progress · Research the fix",
                 "Work in progress · Fix the parser"
               ])
             end)

      assert {:ok, %{"rollup_conversation_id" => ^first}} = post.(third, "30.000")

      assert eventually(fn ->
               rollup_card?.("3 parallel tasks (0/3 done)", "in_progress", [
                 "Work in progress · Research the fix",
                 "Work in progress · Fix the parser",
                 "Work in progress · Fix the renderer"
               ])
             end)

      member = task_card_participant!(group_id, second)
      assert member["payload"]["rollup_anchor"]["conversation_id"] == first
      assert member["payload"]["message_ts"] == ""

      # A member's output and lifecycle reach its row of the shared card.
      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 second,
                 second_worker,
                 %{
                   "content" => "Parser fix is ready.\nDetails follow.",
                   "client_request_id" => "rollup-parser-done"
                 }
               )

      assert {:ok, %{"status" => "ready_for_review"}} =
               ConversationServer.update_group_conversation(group_id, second, %{
                 "status" => "ready_for_review"
               })

      assert eventually(fn ->
               rollup_card?.("3 parallel tasks (1/3 done)", "in_progress", [
                 "Work in progress · Research the fix",
                 "Ready for review · Fix the parser — Parser fix is ready.",
                 "Work in progress · Fix the renderer"
               ])
             end)

      assert {:ok, %{"status" => "failed"}} =
               ConversationServer.update_group_conversation(group_id, third, %{
                 "status" => "failed"
               })

      assert eventually(fn ->
               rollup_card?.("3 parallel tasks (1/3 done)", "in_progress", [
                 "Work in progress · Research the fix",
                 "Ready for review · Fix the parser — Parser fix is ready.",
                 "Failed · Fix the renderer"
               ])
             end)

      assert length(MockSlack.requests("chat.postMessage")) == 1
      assert Enum.all?(MockSlack.requests("chat.update"), &(&1.params["ts"] == "30.100"))

      # Another thread, and the same thread of another connect, keep their own cards.
      {elsewhere, _worker} = task!.("Answer another thread", source.(connect_id, "31.000"))
      {other_connect, _worker} = task!.("Answer for another app", source.("other", "30.000"))
      assert {:ok, elsewhere_card} = post.(elsewhere, "31.000")
      assert {:ok, other_connect_card} = post.(other_connect, "30.000")
      refute Map.has_key?(elsewhere_card, "rollup_conversation_id")
      refute Map.has_key?(other_connect_card, "rollup_conversation_id")
      assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 3 end)

      assert MockSlack.requests("chat.postMessage")
             |> Enum.drop(1)
             |> Enum.map(&slack_task_card_from_request(&1)["title"])
             |> Enum.sort() == ["Answer another thread", "Answer for another app"]
    end

    test "Task-card publication errors name the failing precondition", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      {conversation_id, _worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Name the failing precondition")

      assert {:error,
              "channel and thread_ts are required, and thread_ts must be a Slack message timestamp"} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 %{
                   "conversation_id" => conversation_id,
                   "channel" => "C-errors",
                   "thread_ts" => "not-a-timestamp"
                 },
                 %{"tool_call_id" => "task-card-bad-ts"}
               )

      user_chat_id = Ids.new_conversation_id()
      seed_group_conversation(group_id, router_id, %{"conversation_id" => user_chat_id})

      assert {:error, "conversation_id must identify a Task conversation in this group"} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 %{
                   "conversation_id" => user_chat_id,
                   "channel" => "C-errors",
                   "thread_ts" => "15.000"
                 },
                 %{"tool_call_id" => "task-card-not-a-task"}
               )

      {:ok, other_delegator} =
        create_control_agent(
          %{
            "name" => "Foreign delegator #{SystemsRuntime.Proc.unique_integer([:positive])}",
            "group_id" => group_id,
            "role" => "worker"
          },
          tenant
        )

      {foreign_conversation_id, _foreign_worker} =
        create_slack_task!(tenant, group_id, other_delegator["agent_id"], "Foreign Task")

      assert {:error, "only the Router that created this Task can publish its Task card"} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 %{
                   "conversation_id" => foreign_conversation_id,
                   "channel" => "C-errors",
                   "thread_ts" => "15.000"
                 },
                 %{"tool_call_id" => "task-card-foreign"}
               )
    end

    test "late Task card publication omits details for a same-title command and private text",
         %{
           tenant: tenant,
           group_id: group_id,
           agent_id: router_id,
           slack_connect_id: connect_id
         } do
      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Keep filtered progress private")

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "content" => "Private worker evidence must not leave Comma.",
                   "client_request_id" => "task-card-filtered-progress-before-publication",
                   "delivery_filter" => %{"participant_ids" => []}
                 }
               )

      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C-filtered-progress",
        "ts" => "10.450"
      })

      assert {:ok, %{"delivery_status" => "queued"}} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 %{
                   "conversation_id" => conversation_id,
                   "channel" => "C-filtered-progress",
                   "thread_ts" => "10.400"
                 },
                 %{"tool_call_id" => "task-card-filtered-progress-publication"}
               )

      # Full provider runs can keep the Participant owner busy for more than
      # the default two-second polling window before this late publication.
      assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 1 end, 1200)
      card = MockSlack.last_request("chat.postMessage") |> slack_task_card_from_request()
      assert card["status"] == "in_progress"
      assert slack_task_card_details(card) == "Model: Comma"
      refute Map.has_key?(card, "output")
    end

    test "ambiguous Task-card evidence without a Slack message address cannot authorize a duplicate post",
         %{
           tenant: tenant,
           group_id: group_id,
           agent_id: router_id,
           slack_connect_id: connect_id
         } do
      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Reject addressless card evidence")

      {:ok, writes} = Agent.start_link(fn -> 0 end)

      MockSlack.respond_with("chat.postMessage", fn request ->
        case Agent.get_and_update(writes, &{&1 + 1, &1 + 1}) do
          1 ->
            {500, %{"ok" => false, "error" => "internal_error"}}

          _ ->
            %{"ok" => true, "channel" => request.params["channel"], "ts" => "30.805"}
        end
      end)

      assert {:ok, %{"delivery_status" => "queued"}} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 %{
                   "conversation_id" => conversation_id,
                   "channel" => "C-addressless-evidence",
                   "thread_ts" => "30.800"
                 },
                 %{"tool_call_id" => "task-card-addressless-evidence"}
               )

      assert eventually(fn -> Agent.get(writes, & &1) == 1 end, 1200)
      assert :ok = emit_task_card_metadata!("chat.postMessage", "")

      participant = task_card_participant!(group_id, conversation_id)

      {:ok, inspection_store} =
        SalixIM.ConversationParticipantStore.start_link(
          owner: SystemsRuntime.Proc.self(),
          group_id: group_id,
          conversation_id: conversation_id,
          participant_id: participant["participant_id"]
        )

      assert eventually(fn ->
               active_provider_receipts(inspection_store) ==
                 {:ok, []}
             end)

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "content" => "This progress must not create a second card.",
                   "client_request_id" => "task-card-addressless-progress"
                 }
               )

      SystemsClock.sleep(250)
      assert Agent.get(writes, & &1) == 1
    end

    test "deleting the current Task card repairs it through the existing delivery path", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      slack_connect_id: connect_id
    } do
      {conversation_id, _worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Repair the deleted Task card")

      {:ok, posts} = Agent.start_link(fn -> 0 end)

      MockSlack.respond_with("chat.postMessage", fn request ->
        ts = if Agent.get_and_update(posts, &{&1 + 1, &1 + 1}) == 1, do: "31.000", else: "31.100"
        %{"ok" => true, "channel" => request.params["channel"], "ts" => ts}
      end)

      MockSlack.respond("chat.update", %{"ok" => false, "error" => "message_not_found"})

      assert {:ok, %{"delivery_status" => "queued"}} =
               call(
                 router_id,
                 "slack",
                 "slack.post_task_card",
                 connect_id,
                 %{
                   "conversation_id" => conversation_id,
                   "channel" => "C-deleted-task-card",
                   "thread_ts" => "30.950"
                 },
                 %{"tool_call_id" => "deleted-task-card-repair"}
               )

      assert eventually(fn ->
               participant = task_card_participant!(group_id, conversation_id)
               get_in(participant, ["payload", "message_ts"]) == "31.000"
             end)

      assert :ok =
               emit_task_card_metadata!("chat.postMessage", "31.000",
                 kind: "message_metadata_deleted"
               )

      assert eventually(fn -> Agent.get(posts, & &1) == 2 end)
      assert length(MockSlack.requests("chat.update")) == 1

      assert eventually(fn ->
               participant = task_card_participant!(group_id, conversation_id)
               get_in(participant, ["payload", "message_ts"]) == "31.100"
             end)
    end

    test "product-owned Slack card APIs render blocks from semantic data", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      cards = [
        {"slack.post_map_card",
         %{
           "channel" => "C9",
           "location" => "Shanghai",
           "latitude" => "31.2304",
           "longitude" => "121.4737"
         }, "Map:", ["card"]},
        {"slack.post_stock_card",
         %{
           "channel" => "C9",
           "symbol" => "AAPL",
           "price" => "231.40",
           "currency" => "USD",
           "change" => "+2.40",
           "open" => 229.0,
           "high" => 233.2,
           "low" => 228.7,
           "price_history" => [
             %{"label" => "09:30", "value" => 229.0},
             %{"label" => "16:00", "value" => 231.4}
           ]
         }, "Stock:", ["container"]},
        {"slack.post_weather_card",
         %{
           "channel" => "C9",
           "location" => "Shanghai",
           "condition" => "Light rain",
           "temperature" => "27",
           "unit" => "C",
           "hourly_forecast" => [
             %{"time" => "Now", "temperature" => 27},
             %{"time" => "14:00", "temperature" => 28}
           ],
           "daily_forecast" => [
             %{"day" => "Today", "condition" => "Rain", "high" => 30, "low" => 24}
           ]
         }, "Weather:", ["container"]}
      ]

      for {api, params, fallback_prefix, expected_types} <- cards do
        refute Map.has_key?(params, "blocks")

        MockSlack.respond("chat.postMessage", %{
          "ok" => true,
          "channel" => "C9",
          "ts" => "1.2"
        })

        assert {:ok, %{"channel" => "C9", "ts" => "1.2"}} =
                 call(agent_id, "slack", api, connect_id, params)

        request = MockSlack.last_request("chat.postMessage")
        assert String.starts_with?(request.params["text"], fallback_prefix)
        assert Enum.map(Jason.decode!(request.params["blocks"]), & &1["type"]) == expected_types
        assert request.params["unfurl_links"] == "false"
        assert request.params["unfurl_media"] == "false"
      end
    end

    test "Slack card fallback neutralizes mention control syntax", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C9",
        "ts" => "1.2"
      })

      assert {:ok, _} =
               call(agent_id, "slack", "slack.post_map_card", connect_id, %{
                 "channel" => "C9",
                 "location" => "Meet <@U012AB3CD> & team",
                 "latitude" => 31.2304,
                 "longitude" => 121.4737
               })

      request = MockSlack.last_request("chat.postMessage")

      assert request.params["text"] ==
               "Map: Meet &lt;@U012AB3CD&gt; &amp; team — 31.2304, 121.4737"

      refute request.params["text"] =~ "<@U012AB3CD>"
    end

    test "slack.reply_message renders standard Markdown and returns {channel, ts}", %{
      agent_id: agent_id,
      group_id: group_id,
      slack_connect_id: connect_id
    } do
      handler = {__MODULE__, :reply_diagnostic}

      :ok =
        SystemsRuntime.Telemetry.attach(
          handler,
          [:salix, :delivery, :stop],
          &__MODULE__.reply_diagnostic/4,
          SystemsRuntime.Proc.self()
        )

      on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

      MockSlack.respond("chat.postMessage", %{"ok" => true, "channel" => "C9", "ts" => "1.2"})

      markdown =
        "# Status\n\nhello **bold**\n\n" <>
          "| Owner | State |\n| --- | --- |\n| <@U012ABCDEF> | Ready |"

      assert {:ok, %{"channel" => "C9", "ts" => "1.2"}} =
               call(agent_id, "slack", "slack.reply_message", connect_id, %{
                 "channel" => "C9",
                 "text" => markdown,
                 "thread_ts" => "1.0",
                 "metadata" => %{
                   "event_type" => "salix_conversation_delivery",
                   "event_payload" => %{"operation_ref" => "groupconv-delivery-test"}
                 }
               })

      settle_receive({:reply_diagnostic, %{phase: "slack_reply", outcome: "ok"}, duration})
      assert duration >= 0

      req = MockSlack.last_request("chat.postMessage")
      assert req.auth == "Bearer xoxb-test"
      assert req.content_type =~ "application/x-www-form-urlencoded"
      assert req.params["channel"] == "C9"
      assert req.params["text"] == markdown
      assert req.params["thread_ts"] == "1.0"
      refute Map.has_key?(req.params, "unfurl_links")
      refute Map.has_key?(req.params, "unfurl_media")

      assert [
               %{"type" => "header", "text" => %{"text" => "Status"}},
               %{"type" => "rich_text", "elements" => [%{"elements" => prose}]},
               %{"type" => "table"} = table
             ] = Jason.decode!(req.params["blocks"])

      assert prose == [
               %{"type" => "text", "text" => "hello "},
               %{"type" => "text", "text" => "bold", "style" => %{"bold" => true}}
             ]

      assert get_in(table, [
               "rows",
               Access.at(1),
               Access.at(0),
               "elements",
               Access.at(0),
               "elements"
             ]) == [
               %{"type" => "user", "user_id" => "U012ABCDEF"}
             ]

      assert Jason.decode!(req.params["metadata"]) == %{
               "event_type" => "salix_conversation_delivery",
               "event_payload" => %{"operation_ref" => "groupconv-delivery-test"}
             }

      assert SalixStore.SlackRouterThreadParticipations.participating?(
               group_id,
               connect_id,
               "T1",
               "Ubot",
               "C9",
               "1.0"
             )
    end

    test "provider conversation delivery sends Slack message once across repeated drains", %{
      agent_id: agent_id,
      group_id: group_id,
      slack_connect_id: connect_id
    } do
      conversation_id = Ids.new_conversation_id()
      message_id = Ids.new_message_id()
      participant_id = Ids.new_participant_id()

      seed_group_conversation(group_id, agent_id, %{"conversation_id" => conversation_id})

      delivery = %{
        "delivery_id" => "#{group_id}:#{conversation_id}:#{message_id}:#{participant_id}",
        "status" => "pending",
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "message_id" => message_id,
        "participant_id" => participant_id,
        "participant_actor_type" => "provider",
        "participant_provider" => "slack",
        "participant_payload" => %{
          "connect_id" => connect_id,
          "channel_id" => "C-once",
          "thread_ts" => "10.000"
        },
        "operation_ref" => "groupconv-delivery-once",
        "message_content" => [%{"type" => "text", "text" => "send once"}],
        "message_created_at" => SystemsClock.system_time(:millisecond)
      }

      {participant_id, message_id} =
        put_delivery!(group_id, conversation_id, participant_id, delivery)

      MockSlack.respond("chat.postMessage", %{
        "ok" => true,
        "channel" => "C-once",
        "ts" => "10.100"
      })

      delivered =
        wake_delivery_and_wait!(
          group_id,
          conversation_id,
          participant_id,
          message_id,
          "delivered"
        )

      assert delivered["delivery"]["delivery_result"] == %{
               "channel" => "C-once",
               "ts" => "10.100"
             }

      assert :ok =
               ConversationServer.wake_participant(group_id, conversation_id, participant_id)

      assert [request] = MockSlack.requests("chat.postMessage")
      assert request.params["channel"] == "C-once"
      assert request.params["thread_ts"] == "10.000"
      assert request.params["text"] == "send once"

      metadata = Jason.decode!(request.params["metadata"])
      assert metadata["event_type"] == "salix_conversation_delivery"
      assert metadata["event_payload"]["operation_ref"] =~ "groupconv-delivery-"
      refute Map.has_key?(metadata["event_payload"], "conversation_id")
      refute Map.has_key?(metadata["event_payload"], "message_id")
      refute Map.has_key?(metadata["event_payload"], "participant_id")
    end

    test "provider conversation delivery shares a file with a Slack-compatible Markdown comment",
         %{
           agent_id: agent_id,
           group_id: group_id,
           slack_connect_id: connect_id
         } do
      conversation_id = Ids.new_conversation_id()
      message_id = Ids.new_message_id()
      participant_id = Ids.new_participant_id()
      file_path = "/attachments/result.txt"

      seed_group_conversation(group_id, agent_id, %{"conversation_id" => conversation_id})
      seed_agent_vfs(agent_id, %{file_path => "VISIBLE-RESULT-BYTES"})

      delivery = %{
        "delivery_id" => "#{group_id}:#{conversation_id}:#{message_id}:#{participant_id}",
        "status" => "pending",
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "message_id" => message_id,
        "participant_id" => participant_id,
        "participant_actor_type" => "provider",
        "participant_provider" => "slack",
        "participant_payload" => %{
          "connect_id" => connect_id,
          "channel_id" => "C-file-block",
          "thread_ts" => "20.000"
        },
        "operation_ref" => "groupconv-delivery-file-block",
        "source_agent_id" => agent_id,
        "message_content" => [
          %{
            "type" => "text",
            "text" => "Here is the **report**.\n\n- Revenue ready\n- Risk ready"
          },
          %{"type" => "file", "path" => file_path, "title" => "result.txt"}
        ],
        "message_created_at" => SystemsClock.system_time(:millisecond)
      }

      {participant_id, message_id} =
        put_delivery!(group_id, conversation_id, participant_id, delivery)

      base =
        :salix_im
        |> SystemsRuntime.fetch_env!(:slack_api_base_url)
        |> String.replace_suffix("/api", "")

      MockSlack.respond("files.getUploadURLExternal", %{
        "ok" => true,
        "upload_url" => base <> "/upload/F-delivery",
        "file_id" => "F-delivery"
      })

      MockSlack.respond("files.completeUploadExternal", %{
        "ok" => true,
        "files" => [%{"id" => "F-delivery", "name" => "result.txt"}]
      })

      diagnostic =
        wake_delivery_and_wait!(
          group_id,
          conversation_id,
          participant_id,
          message_id,
          "delivered"
        )

      delivered = diagnostic["delivery"]["delivery_result"]

      assert delivered["uploaded_files"] == [
               %{
                 "files" => [%{"id" => "F-delivery", "name" => "result.txt"}],
                 "path" => file_path
               }
             ]

      assert MockSlack.requests("chat.postMessage") == []

      [upload_request] = MockSlack.requests("external_upload")
      assert upload_request.raw == "VISIBLE-RESULT-BYTES"

      complete_request = MockSlack.last_request("files.completeUploadExternal")
      assert complete_request.params["channel_id"] == "C-file-block"
      assert complete_request.params["thread_ts"] == "20.000"
      refute Map.has_key?(complete_request.params, "initial_comment")
      blocks = Jason.decode!(complete_request.params["blocks"])

      assert {:ok, %{blocks: ^blocks}} =
               SalixIM.Provider.Slack.MessageRenderer.render(
                 "Here is the **report**.\n\n- Revenue ready\n- Risk ready"
               )

      assert Jason.decode!(complete_request.params["files"]) == [
               %{"id" => "F-delivery", "title" => "result.txt"}
             ]

      assert SalixStore.SlackRouterThreadParticipations.participating?(
               group_id,
               connect_id,
               "T1",
               "Ubot",
               "C-file-block",
               "20.000"
             )
    end

    # A delivery without an operation_ref cannot be verified against Slack, so
    # it settles as unknown and is never resent, whether it never started or
    # went stale mid-send.
    for {name, status, started_ago_ms, channel_id, thread_ts} <- [
          {"pending provider delivery without operation ref is marked unknown", "pending", nil,
           "C-legacy-pending", "40.000"},
          {"stale provider delivery without operation ref is marked unknown without resend",
           "delivering", 180_000, "C-stale-no-op-ref", "41.000"}
        ] do
      @status status
      @tag started_ago_ms: started_ago_ms
      @channel_id channel_id
      @thread_ts thread_ts
      test name,
           %{
             agent_id: agent_id,
             group_id: group_id,
             slack_connect_id: connect_id,
             started_ago_ms: started_ago_ms
           } do
        conversation_id = Ids.new_conversation_id()
        message_id = Ids.new_message_id()
        participant_id = Ids.new_participant_id()
        now = SystemsClock.system_time(:millisecond)

        seed_group_conversation(group_id, agent_id, %{"conversation_id" => conversation_id})

        delivery =
          %{
            "delivery_id" => "#{group_id}:#{conversation_id}:#{message_id}:#{participant_id}",
            "status" => @status,
            "agent_group_id" => group_id,
            "conversation_id" => conversation_id,
            "message_id" => message_id,
            "participant_id" => participant_id,
            "participant_actor_type" => "provider",
            "participant_provider" => "slack",
            "participant_payload" => %{
              "connect_id" => connect_id,
              "channel_id" => @channel_id,
              "thread_ts" => @thread_ts
            },
            "message_content" => [%{"type" => "text", "text" => "missing operation ref"}],
            "message_created_at" => now
          }
          |> then(fn delivery ->
            if started_ago_ms,
              do: Map.put(delivery, "delivery_started_at", now - started_ago_ms),
              else: delivery
          end)

        {participant_id, message_id} =
          put_delivery!(group_id, conversation_id, participant_id, delivery)

        diagnostic =
          wake_delivery_and_wait!(
            group_id,
            conversation_id,
            participant_id,
            message_id,
            "unknown"
          )

        assert diagnostic["delivery"]["last_error"] =~ "missing_operation_ref"

        assert MockSlack.requests("chat.postMessage") == []
        assert MockSlack.requests("conversations.replies") == []

        assert diagnostic["delivery"]["delivery_result"] == %{
                 "status" => "delivery_missing_operation_ref"
               }
      end
    end

    test "stale provider delivery is marked unknown instead of resent", %{
      agent_id: agent_id,
      group_id: group_id,
      slack_connect_id: connect_id
    } do
      conversation_id = Ids.new_conversation_id()
      message_id = Ids.new_message_id()
      participant_id = Ids.new_participant_id()
      now = SystemsClock.system_time(:millisecond)

      seed_group_conversation(group_id, agent_id, %{"conversation_id" => conversation_id})

      delivery = %{
        "delivery_id" => "#{group_id}:#{conversation_id}:#{message_id}:#{participant_id}",
        "status" => "delivering",
        "delivery_started_at" => now - 180_000,
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "message_id" => message_id,
        "participant_id" => participant_id,
        "participant_actor_type" => "provider",
        "participant_provider" => "slack",
        "participant_payload" => %{
          "connect_id" => connect_id,
          "channel_id" => "C-stale",
          "thread_ts" => "20.000"
        },
        "operation_ref" => "groupconv-delivery-stale-unknown",
        "message_content" => [%{"type" => "text", "text" => "do not resend stale"}],
        "message_created_at" => now
      }

      {participant_id, message_id} =
        put_delivery!(group_id, conversation_id, participant_id, delivery)

      MockSlack.respond("conversations.replies", %{"ok" => true, "messages" => []})

      diagnostic =
        wake_delivery_and_wait!(
          group_id,
          conversation_id,
          participant_id,
          message_id,
          "unknown"
        )

      assert diagnostic["delivery"]["last_error"] =~ "stale_provider_delivery_unverified"

      assert MockSlack.requests("chat.postMessage") == []
      assert [replies_req] = MockSlack.requests("conversations.replies")
      assert replies_req.params["channel"] == "C-stale"
      assert replies_req.params["ts"] == "20.000"

      assert diagnostic["delivery"]["delivery_result"] == %{
               "status" => "stale_provider_delivery_unverified"
             }
    end

    test "provider send success records unknown when delivered mark loses ownership", %{
      agent_id: agent_id,
      group_id: group_id,
      slack_connect_id: connect_id
    } do
      conversation_id = Ids.new_conversation_id()
      message_id = Ids.new_message_id()
      participant_id = Ids.new_participant_id()

      seed_group_conversation(group_id, agent_id, %{"conversation_id" => conversation_id})

      delivery = %{
        "delivery_id" => "#{group_id}:#{conversation_id}:#{message_id}:#{participant_id}",
        "status" => "pending",
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "message_id" => message_id,
        "participant_id" => participant_id,
        "participant_actor_type" => "provider",
        "participant_provider" => "slack",
        "participant_payload" => %{
          "connect_id" => connect_id,
          "channel_id" => "C-unknown",
          "thread_ts" => "31.000"
        },
        "operation_ref" => "groupconv-delivery-mark-unknown",
        "message_content" => [%{"type" => "text", "text" => "sent but mark unknown"}],
        "message_created_at" => SystemsClock.system_time(:millisecond)
      }

      {participant_id, message_id} =
        put_delivery!(group_id, conversation_id, participant_id, delivery)

      delivery_id = Enum.join([group_id, conversation_id, message_id, participant_id], ":")

      MockSlack.respond_with("chat.postMessage", fn _req ->
        with_receipt_store(group_id, conversation_id, participant_id, fn store ->
          assert {:ok, current, revision} =
                   ConversationParticipantStore.read_delivery(store, delivery_id)

          assert {:ok, _} =
                   ConversationParticipantStore.put_delivery_state(
                     store,
                     delivery_id,
                     Map.put(current, "test_owner_touched", true),
                     revision
                   )
        end)

        %{"ok" => true, "channel" => "C-unknown", "ts" => "31.123"}
      end)

      diagnostic =
        wake_delivery_and_wait!(
          group_id,
          conversation_id,
          participant_id,
          message_id,
          "unknown"
        )

      assert diagnostic["delivery"]["last_error"] =~ "ownership_lost"

      assert [_request] = MockSlack.requests("chat.postMessage")

      assert diagnostic["delivery"]["delivery_result"] == %{
               "side_effect_result" => %{"channel" => "C-unknown", "ts" => "31.123"},
               "status" => "delivery_acknowledgement_unknown"
             }
    end

    test "a signed checkbox action persists the selected state on the exact Slack message" do
      assert {:ok, %{text: fallback, blocks: blocks}} =
               SalixIM.Provider.Slack.MessageRenderer.render(
                 "Checklist\n\n- [ ] Add regression coverage\n- [x] Keep the fallback"
               )

      actions = Enum.find(blocks, &(&1["type"] == "actions"))
      checkbox = get_in(actions, ["elements", Access.at(0)])
      [first, _second] = checkbox["options"]

      payload = %{
        "type" => "block_actions",
        "api_app_id" => "A1",
        "team" => %{"id" => "T1"},
        "channel" => %{"id" => "C9"},
        "container" => %{
          "type" => "message",
          "channel_id" => "C9",
          "message_ts" => "1.2"
        },
        "message" => %{
          "text" => fallback,
          "ts" => "1.2",
          "blocks" => blocks
        },
        "actions" => [
          %{
            "type" => "checkboxes",
            "block_id" => actions["block_id"],
            "action_id" => checkbox["action_id"],
            "selected_options" => [first]
          }
        ]
      }

      raw_body = "payload=" <> URI.encode_www_form(Jason.encode!(payload))
      headers = sign_slack_body(raw_body, "task-card-signing-secret")
      MockSlack.respond("chat.update", %{"ok" => true, "channel" => "C9", "ts" => "1.2"})

      assert {:ok, :accepted} =
               SalixIM.ProviderHTTP.handle_slack_interaction(
                 "A1",
                 payload,
                 headers,
                 raw_body
               )

      update = MockSlack.last_request("chat.update")
      assert update.params["channel"] == "C9"
      assert update.params["ts"] == "1.2"
      assert update.params["text"] == fallback

      updated_blocks = Jason.decode!(update.params["blocks"])
      updated_actions = Enum.find(updated_blocks, &(&1["type"] == "actions"))
      updated_checkbox = get_in(updated_actions, ["elements", Access.at(0)])
      assert updated_checkbox["initial_options"] == [first]

      assert {:error, :invalid_signature} =
               SalixIM.ProviderHTTP.handle_slack_interaction(
                 "A1",
                 payload,
                 [{"x-slack-request-timestamp", "1"}, {"x-slack-signature", "v0=bad"}],
                 raw_body
               )

      assert length(MockSlack.requests("chat.update")) == 1
    end

    test "dynamic Slack message APIs reject every model-owned Block Kit payload", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      section = %{
        "type" => "section",
        "text" => %{"type" => "mrkdwn", "text" => "*hello*"}
      }

      assert {:error, "render_mode and blocks are not supported; send standard Markdown text"} =
               call(agent_id, "slack", "slack.post_message", connect_id, %{
                 "channel" => "C9",
                 "text" => "hello",
                 "render_mode" => "mrkdwn",
                 "blocks" => [section]
               })

      assert {:error, "render_mode and blocks are not supported; send standard Markdown text"} =
               call(agent_id, "slack", "slack.update_message", connect_id, %{
                 "channel" => "C9",
                 "ts" => "1.2",
                 "text" => "hello",
                 "render_mode" => "blocks",
                 "blocks" => [Map.put(section, "accessory", %{"type" => "icon_button"})]
               })

      assert {:error, "render_mode and blocks are not supported; send standard Markdown text"} =
               call(agent_id, "slack", "slack.send_dm", connect_id, %{
                 "user_id" => "U1",
                 "recipient" => "Peng",
                 "text" => "hello",
                 "render_mode" => "blocks",
                 "blocks" => [Map.put(section, "accessory", %{"type" => "feedback_buttons"})]
               })

      assert MockSlack.requests("chat.postMessage") == []
      assert MockSlack.requests("chat.update") == []
      assert MockSlack.requests("conversations.open") == []
    end

    test "slack.send_dm opens the conversation then posts", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("users.info", %{"ok" => true, "user" => peng_xiao()})
      MockSlack.respond("conversations.open", %{"ok" => true, "channel" => %{"id" => "D7"}})
      MockSlack.respond("chat.postMessage", %{"ok" => true, "channel" => "D7", "ts" => "9.9"})

      assert {:ok, %{"channel" => "D7", "ts" => "9.9"}} =
               call(agent_id, "slack", "slack.send_dm", connect_id, %{
                 "user_id" => "U1",
                 "recipient" => "Peng",
                 "text" => "hi"
               })

      assert MockSlack.last_request("users.info").params["user"] == "U1"

      open_req = MockSlack.last_request("conversations.open")
      assert open_req.content_type =~ "application/x-www-form-urlencoded"
      assert open_req.params["users"] == "U1"

      post_req = MockSlack.last_request("chat.postMessage")
      assert post_req.content_type =~ "application/x-www-form-urlencoded"
      assert post_req.params["channel"] == "D7"
    end

    test "slack.send_dm refuses a user_id that is not the named recipient", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      # A Router asked to DM Peng filled in a colleague's id it had seen
      # elsewhere in its context; the message must not reach the colleague.
      MockSlack.respond("users.info", %{"ok" => true, "user" => peng_xiao()})

      assert {:error, reason} =
               call(agent_id, "slack", "slack.send_dm", connect_id, %{
                 "user_id" => "U1",
                 "recipient" => "zanwei",
                 "text" => "hi"
               })

      assert reason =~ "Peng Xiao"
      assert reason =~ "nothing was sent"
      assert MockSlack.requests("conversations.open") == []
      assert MockSlack.requests("chat.postMessage") == []

      MockSlack.respond("conversations.open", %{"ok" => true, "channel" => %{"id" => "D7"}})
      MockSlack.respond("chat.postMessage", %{"ok" => true, "channel" => "D7", "ts" => "9.9"})

      for recipient <- ["peng xiao", "@pengxiao", "PengXiao@example.com"] do
        assert {:ok, _} =
                 call(agent_id, "slack", "slack.send_dm", connect_id, %{
                   "user_id" => "U1",
                   "recipient" => recipient,
                   "text" => "hi"
                 })
      end
    end

    test "slack.list_channels defaults and projection", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("conversations.list", %{
        "ok" => true,
        "channels" => [
          %{"id" => "C1", "name" => "general"},
          %{"id" => "C2", "name" => "secret", "is_private" => true, "is_archived" => true}
        ],
        "response_metadata" => %{"next_cursor" => "CCUR"}
      })

      assert {:ok, %{"channels" => channels, "next_cursor" => "CCUR"}} =
               call(agent_id, "slack", "slack.list_channels", connect_id, %{"cursor" => "CUR"})

      assert channels == [
               %{"id" => "C1", "name" => "general"},
               %{"id" => "C2", "name" => "secret", "is_private" => true, "is_archived" => true}
             ]

      req = MockSlack.last_request("conversations.list")
      assert req.content_type =~ "application/x-www-form-urlencoded"
      assert req.params["limit"] == "100"
      assert req.params["cursor"] == "CUR"
      assert req.params["types"] == "public_channel,private_channel"
      assert req.params["exclude_archived"] == "true"
    end

    test "slack.list_channels keeps DM peer and conversation kind for im and mpim", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("conversations.list", %{
        "ok" => true,
        "channels" => [
          %{"id" => "D1", "is_im" => true, "user" => "U42"},
          %{"id" => "D2", "is_im" => true, "user" => ""},
          %{"id" => "G1", "name" => "mpdm-a--b-1", "is_mpim" => true, "is_private" => true},
          %{"id" => "C1", "name" => "general", "is_im" => false, "is_mpim" => false}
        ]
      })

      assert {:ok, %{"channels" => channels}} =
               call(agent_id, "slack", "slack.list_channels", connect_id, %{
                 "types" => "im,mpim"
               })

      assert channels == [
               %{"id" => "D1", "name" => nil, "is_im" => true, "user" => "U42"},
               %{"id" => "D2", "name" => nil, "is_im" => true},
               %{"id" => "G1", "name" => "mpdm-a--b-1", "is_mpim" => true, "is_private" => true},
               %{"id" => "C1", "name" => "general"}
             ]

      assert MockSlack.last_request("conversations.list").params["types"] == "im,mpim"
    end

    test "slack.list_users defaults, filters deleted users, and returns pagination", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("users.list", %{
        "ok" => true,
        "members" => [
          %{
            "id" => "U1",
            "name" => "jdoe",
            "real_name" => "Jane Doe",
            "is_bot" => false,
            "profile" => %{
              "display_name" => "jane",
              "email" => "jane@example.com",
              "title" => "Eng"
            }
          },
          %{
            "id" => "U2",
            "name" => "inactive",
            "real_name" => "Inactive User",
            "deleted" => true,
            "is_bot" => false
          }
        ],
        "response_metadata" => %{"next_cursor" => "NEXT"}
      })

      assert {:ok, %{"users" => users, "next_cursor" => "NEXT"}} =
               call(agent_id, "slack", "slack.list_users", connect_id, %{})

      assert users == [
               %{
                 "id" => "U1",
                 "name" => "jdoe",
                 "real_name" => "Jane Doe",
                 "is_bot" => false,
                 "display_name" => "jane",
                 "email" => "jane@example.com",
                 "title" => "Eng"
               }
             ]

      req = MockSlack.last_request("users.list")
      assert req.content_type =~ "application/x-www-form-urlencoded"
      assert req.params["limit"] == "100"
      refute Map.has_key?(req.params, "cursor")
      refute Map.has_key?(req.params, "include_deleted")
      refute Map.has_key?(req.params, "query")
    end

    test "slack.create_channel creates a normalized public or private channel and returns a compact summary",
         %{
           agent_id: agent_id,
           slack_connect_id: connect_id
         } do
      MockSlack.respond("conversations.create", %{
        "ok" => true,
        "channel" => %{
          "id" => "C77",
          "name" => "launch-room",
          "is_channel" => true,
          "is_private" => false,
          "creator" => "UBOT",
          "topic" => %{"value" => "large provider field omitted"}
        }
      })

      assert {:ok, %{"channel" => "C77", "name" => "launch-room", "is_private" => false}} =
               call(agent_id, "slack", "slack.create_channel", connect_id, %{
                 "name" => "#Launch-Room"
               })

      req = MockSlack.last_request("conversations.create")
      assert req.content_type =~ "application/x-www-form-urlencoded"
      assert req.params == %{"name" => "launch-room", "is_private" => "false"}

      MockSlack.respond("conversations.create", %{
        "ok" => true,
        "channel" => %{"id" => "G88", "name" => "exec-only", "is_private" => true}
      })

      assert {:ok, %{"channel" => "G88", "name" => "exec-only", "is_private" => true}} =
               call(agent_id, "slack", "slack.create_channel", connect_id, %{
                 "name" => "exec-only",
                 "is_private" => true
               })

      assert MockSlack.last_request("conversations.create").params["is_private"] == "true"
      created_before_invalid = length(MockSlack.requests("conversations.create"))

      assert {:error, "name required"} =
               call(agent_id, "slack", "slack.create_channel", connect_id, %{})

      assert {:error, reason} =
               call(agent_id, "slack", "slack.create_channel", connect_id, %{
                 "name" => "launch room"
               })

      assert reason =~ "lowercase letters, numbers, hyphens, and underscores"

      assert {:error, reason} =
               call(agent_id, "slack", "slack.create_channel", connect_id, %{
                 "name" => String.duplicate("a", 81)
               })

      assert reason =~ "at most 80 characters"
      # Locally rejected names never reach Slack.
      assert length(MockSlack.requests("conversations.create")) == created_before_invalid

      MockSlack.respond("conversations.create", %{"ok" => false, "error" => "name_taken"})

      assert {:error, "Slack API error: name_taken"} =
               call(agent_id, "slack", "slack.create_channel", connect_id, %{
                 "name" => "launch-room"
               })
    end

    test "slack.update_message deliveries chat.update with rendered text", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("chat.update", %{"ok" => true, "channel" => "C9", "ts" => "1.2"})

      assert {:ok, %{"channel" => "C9", "ts" => "1.2"}} =
               call(agent_id, "slack", "slack.update_message", connect_id, %{
                 "channel" => "C9",
                 "ts" => "1.2",
                 "text" => "updated **88%**；"
               })

      req = MockSlack.last_request("chat.update")
      assert req.params["channel"] == "C9"
      assert req.params["ts"] == "1.2"
      assert req.params["text"] == "updated **88%**；"

      assert [%{"type" => "rich_text", "elements" => [%{"elements" => prose}]}] =
               Jason.decode!(req.params["blocks"])

      assert prose == [
               %{"type" => "text", "text" => "updated "},
               %{"type" => "text", "text" => "88%", "style" => %{"bold" => true}},
               %{"type" => "text", "text" => "；"}
             ]
    end

    test "slack write operations delivery to the expected Slack Web API form methods", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      cases = [
        {"slack.delete_message", "chat.delete", %{"channel" => "C9", "ts" => "1.2"},
         %{"channel" => "C9", "ts" => "1.2"}, %{"channel" => "C9", "ts" => "1.2"}},
        {"slack.add_reaction", "reactions.add",
         %{"channel" => "C9", "ts" => "1.2", "name" => ":white_check_mark:"},
         %{"channel" => "C9", "timestamp" => "1.2", "name" => "white_check_mark"},
         %{"ok" => true}},
        {"slack.pin_message", "pins.add", %{"channel" => "C9", "ts" => "1.2"},
         %{"channel" => "C9", "timestamp" => "1.2"}, %{"ok" => true}},
        {"slack.unpin_message", "pins.remove", %{"channel" => "C9", "ts" => "1.2"},
         %{"channel" => "C9", "timestamp" => "1.2"}, %{"ok" => true}},
        {"slack.set_channel_topic", "conversations.setTopic",
         %{"channel" => "C9", "topic" => "Launch room"},
         %{"channel" => "C9", "topic" => "Launch room"}, %{"topic" => "Launch room"}},
        {"slack.set_channel_purpose", "conversations.setPurpose",
         %{"channel" => "C9", "purpose" => "Ship launch updates"},
         %{"channel" => "C9", "purpose" => "Ship launch updates"},
         %{"purpose" => "Ship launch updates"}},
        {"slack.invite_users", "conversations.invite",
         %{"channel" => "C9", "users" => ["U1", "U2"]}, %{"channel" => "C9", "users" => "U1,U2"},
         %{"channel" => "C9"}},
        {"slack.add_bookmark", "bookmarks.add",
         %{"channel" => "C9", "title" => "Runbook", "url" => "https://example.com/runbook"},
         %{
           "channel_id" => "C9",
           "title" => "Runbook",
           "type" => "link",
           "link" => "https://example.com/runbook"
         }, %{"bookmark" => %{"id" => "Bk1"}}}
      ]

      for {api, method, params, expected_form, success_result} <- cases do
        MockSlack.respond(method, Map.put(success_result, "ok", true))

        assert {:ok, ^success_result} = call(agent_id, "slack", api, connect_id, params)

        req = MockSlack.last_request(method)
        assert req.content_type =~ "application/x-www-form-urlencoded"

        for {key, value} <- expected_form do
          assert req.params[key] == value
        end
      end
    end

    test "slack read operations return compact paginated projections", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("conversations.members", %{
        "ok" => true,
        "members" => ["U1", "U2"],
        "response_metadata" => %{"next_cursor" => "MCUR"}
      })

      assert {:ok, %{"members" => ["U1", "U2"], "next_cursor" => "MCUR"}} =
               call(agent_id, "slack", "slack.list_channel_members", connect_id, %{
                 "channel" => "C9",
                 "limit" => 500,
                 "cursor" => "CUR"
               })

      members_req = MockSlack.last_request("conversations.members")
      assert members_req.params["channel"] == "C9"
      assert members_req.params["limit"] == "200"
      assert members_req.params["cursor"] == "CUR"

      MockSlack.respond("conversations.replies", %{
        "ok" => true,
        "messages" => [
          %{"type" => "message", "user" => "U1", "text" => "parent", "ts" => "1.0"},
          %{"type" => "message", "user" => "U2", "text" => "reply", "ts" => "1.1"}
        ],
        "response_metadata" => %{"next_cursor" => "RCUR"}
      })

      assert {:ok, %{"messages" => replies, "next_cursor" => "RCUR"}} =
               call(agent_id, "slack", "slack.get_thread_replies", connect_id, %{
                 "channel" => "C9",
                 "ts" => "1.0"
               })

      assert Enum.map(replies, &Map.take(&1, ["user", "text", "ts"])) == [
               %{"user" => "U1", "text" => "parent", "ts" => "1.0"},
               %{"user" => "U2", "text" => "reply", "ts" => "1.1"}
             ]

      replies_req = MockSlack.last_request("conversations.replies")
      assert replies_req.params["channel"] == "C9"
      assert replies_req.params["ts"] == "1.0"
      assert replies_req.params["limit"] == "100"

      MockSlack.respond("conversations.history", %{
        "ok" => true,
        "messages" => [%{"type" => "message", "user" => "U1", "text" => "latest", "ts" => "2.0"}],
        "response_metadata" => %{"next_cursor" => "HCUR"}
      })

      assert {:ok, %{"messages" => [%{"text" => "latest"}], "next_cursor" => "HCUR"}} =
               call(agent_id, "slack", "slack.get_channel_history", connect_id, %{
                 "channel" => "C9",
                 "oldest" => "1.0",
                 "latest" => "3.0",
                 "inclusive" => true
               })

      history_req = MockSlack.last_request("conversations.history")
      assert history_req.params["channel"] == "C9"
      assert history_req.params["oldest"] == "1.0"
      assert history_req.params["latest"] == "3.0"
      assert history_req.params["inclusive"] == "true"
    end

    test "slack.get_thread_replies reads the first chronological page before a message", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("conversations.replies", %{
        "ok" => true,
        "messages" => [
          %{"type" => "message", "user" => "U-root", "text" => "root", "ts" => "1.0"},
          %{"type" => "message", "user" => "U2", "text" => "first reply", "ts" => "1.2"},
          %{"type" => "message", "user" => "U3", "text" => "second reply", "ts" => "1.3"}
        ],
        "has_more" => true,
        "response_metadata" => %{"next_cursor" => "OLDER-CURSOR"}
      })

      assert {:ok,
              %{
                "messages" => messages,
                "has_more" => true,
                "next_cursor" => "OLDER-CURSOR"
              }} =
               call(agent_id, "slack", "slack.get_thread_replies", connect_id, %{
                 "channel" => "C9",
                 "ts" => "1.0",
                 "before_ts" => "1.5",
                 "limit" => 3
               })

      assert Enum.map(messages, & &1["ts"]) == ["1.0", "1.2", "1.3"]

      request = MockSlack.last_request("conversations.replies")
      assert request.params["channel"] == "C9"
      assert request.params["ts"] == "1.0"
      assert request.params["latest"] == "1.5"
      assert request.params["inclusive"] == "false"
      assert request.params["limit"] == "3"
      refute Map.has_key?(request.params, "before_ts")
    end

    test "a later tool call uses the rotated token and its own Slack response", %{
      agent_id: agent_id,
      group_id: group_id,
      slack_connect_id: connect_id
    } do
      configure_slack_tool_retry(budget_ms: 0, max_retries: 0)

      MockSlack.respond("conversations.history", 429, [{"retry-after", "30"}], %{
        "ok" => false,
        "error" => "ratelimited"
      })

      assert {:error, _rate_limited} =
               call(agent_id, "slack", "slack.get_channel_history", connect_id, %{
                 "channel" => "C-token-rotation-budget"
               })

      assert {:ok, connect} =
               SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack")

      assert {:ok, _public_connect} =
               SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, %{
                 "bot_token" => "xoxb-rotated",
                 "bot_id" => "B1",
                 "bot_user_id" => "U-BOT",
                 "workspace_id" => "T1",
                 "workspace_name" => "Acme",
                 "enterprise_id" => nil,
                 "owner_user_id" => "U-OWNER"
               })

      MockSlack.respond("conversations.history", %{"ok" => true, "messages" => []})

      assert {:ok, %{"messages" => []}} =
               call(agent_id, "slack", "slack.get_channel_history", connect_id, %{
                 "channel" => "C-token-rotation-budget"
               })

      assert Enum.map(MockSlack.requests("conversations.history"), & &1.auth) == [
               "Bearer xoxb-test",
               "Bearer xoxb-rotated"
             ]
    end

    test "slack.fetch_file downloads a file by id into the agent VFS on demand", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      # The agent runtime must exist for VFS staging (in production the agent is
      # running when it calls the tool); seed it so Control.get/put_ref resolve.
      seed_agent_vfs(agent_id, %{})

      api_base = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
      download_base = String.replace_suffix(api_base, "/api", "")
      MockSlack.respond("canvas_download", @png)

      MockSlack.respond("files.info", %{
        "ok" => true,
        "file" => %{
          "id" => "F100",
          "name" => "diagram.png",
          "mimetype" => "image/png",
          "size" => byte_size(@png),
          "url_private_download" => "#{download_base}/files/F100"
        }
      })

      assert {:ok, %{"vfs_path" => path, "name" => "diagram.png", "mimetype" => "image/png"}} =
               call(agent_id, "slack", "slack.fetch_file", connect_id, %{"file_id" => "F100"})

      assert path == SalixIM.SlackFiles.file_vfs_path(%{"id" => "F100", "name" => "diagram.png"})

      info_req = MockSlack.last_request("files.info")
      assert info_req.params["file"] == "F100"

      # The bytes were actually staged into the agent VFS.
      assert {:ok, %{data: @png}} =
               SalixIM.Ports.AgentWorkspace.read_upload(agent_id, path)
    end

    test "slack.upload_file refuses host filesystem paths", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      seed_agent_vfs(agent_id, %{})
      host_path = host_file!("HOST-SECRET-SLACK")

      assert {:error, message} =
               call(agent_id, "slack", "slack.upload_file", connect_id, %{
                 "path" => host_path,
                 "channel" => "C9"
               })

      assert message =~ "file not found in agent VFS"
      assert MockSlack.requests("files.getUploadURLExternal") == []
    end

    test "slack.upload_file uses external upload flow with bytes from agent VFS", %{
      agent_id: agent_id,
      group_id: group_id,
      slack_connect_id: connect_id
    } do
      seed_agent_vfs(agent_id, %{"/attachments/report.pdf" => "PDF-VFS-BYTES"})

      base =
        :salix_im
        |> SystemsRuntime.fetch_env!(:slack_api_base_url)
        |> String.replace_suffix("/api", "")

      MockSlack.respond("files.getUploadURLExternal", %{
        "ok" => true,
        "upload_url" => base <> "/upload/F1",
        "file_id" => "F1"
      })

      MockSlack.respond("files.completeUploadExternal", %{
        "ok" => true,
        "files" => [%{"id" => "F1", "name" => "report.pdf"}]
      })

      assert {:ok, %{"files" => [%{"id" => "F1", "name" => "report.pdf"}]}} =
               call(agent_id, "slack", "slack.upload_file", connect_id, %{
                 "path" => "/attachments/report.pdf",
                 "channel" => "C9",
                 "thread_ts" => "1.0",
                 "initial_comment" =>
                   "<@U0AU3GAP8ER> 检查完了。\n\n**PDF**：中文可读。\n\n" <>
                     "**Report** [details](https://example.test/report)\n\n" <>
                     "~~a~b~~ and **a~b~c**\n\n- Ready",
                 "title" => "Q3 report"
               })

      upload_url_req = MockSlack.last_request("files.getUploadURLExternal")
      assert upload_url_req.params["filename"] == "report.pdf"
      assert upload_url_req.params["length"] == "13"

      [upload_req] = MockSlack.requests("external_upload")
      assert upload_req.raw == "PDF-VFS-BYTES"
      assert upload_req.content_type == "application/octet-stream"

      complete_req = MockSlack.last_request("files.completeUploadExternal")

      assert Jason.decode!(complete_req.params["files"]) == [
               %{"id" => "F1", "title" => "Q3 report"}
             ]

      assert complete_req.params["channel_id"] == "C9"
      assert complete_req.params["thread_ts"] == "1.0"
      refute Map.has_key?(complete_req.params, "initial_comment")
      [mention, prose | _rest] = Jason.decode!(complete_req.params["blocks"])
      assert mention["type"] == "section"
      assert mention["text"]["type"] == "mrkdwn"
      assert mention["text"]["text"] == "<@U0AU3GAP8ER> 检查完了。"

      assert prose == %{
               "type" => "rich_text",
               "elements" => [
                 %{
                   "type" => "rich_text_section",
                   "elements" => [
                     %{"type" => "text", "text" => "PDF", "style" => %{"bold" => true}},
                     %{"type" => "text", "text" => "：中文可读。"}
                   ]
                 }
               ]
             }

      assert SalixStore.SlackRouterThreadParticipations.participating?(
               group_id,
               connect_id,
               "T1",
               "Ubot",
               "C9",
               "1.0"
             )
    end

    test "slack.create_canvas creates a standalone canvas from markdown", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("canvases.create", %{"ok" => true, "canvas_id" => "F_CAN1"})

      assert {:ok, %{"canvas_id" => "F_CAN1"}} =
               call(agent_id, "slack", "slack.create_canvas", connect_id, %{
                 "title" => "Runbook",
                 "content" => "# Runbook\nSteps"
               })

      req = MockSlack.last_request("canvases.create")
      assert req.params["title"] == "Runbook"

      assert Jason.decode!(req.params["document_content"]) == %{
               "type" => "markdown",
               "markdown" => "# Runbook\nSteps"
             }

      assert MockSlack.requests("conversations.canvases.create") == []
    end

    test "slack.edit_canvas replaces the whole document by default", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("canvases.edit", %{"ok" => true})

      assert {:ok, %{"canvas_id" => "F_CAN1"}} =
               call(agent_id, "slack", "slack.edit_canvas", connect_id, %{
                 "canvas_id" => "F_CAN1",
                 "content" => "# New"
               })

      req = MockSlack.last_request("canvases.edit")
      assert req.params["canvas_id"] == "F_CAN1"

      assert Jason.decode!(req.params["changes"]) == [
               %{
                 "operation" => "replace",
                 "document_content" => %{"type" => "markdown", "markdown" => "# New"}
               }
             ]
    end

    test "slack.fetch_canvas identifies Slack's provider-rendered HTML", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      base =
        :salix_im
        |> SystemsRuntime.fetch_env!(:slack_api_base_url)
        |> String.replace_suffix("/api", "")

      MockSlack.respond("files.info", %{
        "ok" => true,
        "file" => %{
          "id" => "F_CAN1",
          "title" => "Runbook",
          "url_private_download" => base <> "/files/F_CAN1"
        }
      })

      MockSlack.respond(
        "canvas_download",
        ~s(<div class="quip-canvas-content"><h1>Runbook</h1><p>Downloaded body</p></div>)
      )

      assert {:ok, result} =
               call(agent_id, "slack", "slack.fetch_canvas", connect_id, %{
                 "canvas_id" => "F_CAN1"
               })

      assert result["canvas_id"] == "F_CAN1"
      assert result["title"] == "Runbook"
      assert result["content"] =~ ~s(class="quip-canvas-content")
      assert result["content_format"] == "provider_rendered_html"
      assert result["markdown"] == result["content"]

      download_req = MockSlack.last_request("canvas_download")
      assert download_req.auth =~ "Bearer "
    end

    test "workers reach router-bound Slack connects for granted operations only",
         %{tenant: tenant, group_id: group_id, slack_connect_id: connect_id} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      {:ok, other_worker} =
        create_control_agent(
          %{"name" => "Other Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      seed_connect(group_id, "sl-other-worker-call", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T-other-worker",
        "workspace_name" => "Other Worker Slack",
        "bot_token" => "xoxb-test",
        "oauth_completed_at" => 1,
        "inbound_agent_id" => other_worker["agent_id"]
      })

      MockSlack.respond("conversations.list", %{
        "ok" => true,
        "channels" => [%{"id" => "C1", "name" => "general"}]
      })

      assert {:ok, %{"channels" => [%{"id" => "C1"}]}} =
               call(worker["agent_id"], "slack", "slack.list_channels", connect_id, %{})

      # A linked thread in another channel uses the Router's same read surface.
      MockSlack.respond("conversations.replies", %{
        "ok" => true,
        "messages" => [
          %{"ts" => "1789607441.811059", "text" => "Original incident"},
          %{"ts" => "1789609004.330029", "text" => "Diagnosis remains unverified"}
        ],
        "has_more" => false
      })

      params = %{"channel" => "C-linked", "ts" => "1789607441.811059", "limit" => 20}
      {:ok, group} = SalixIM.GroupDirectory.get_group(group_id)

      assert {:ok, router_page} =
               call(
                 group["router_agent_id"],
                 "slack",
                 "slack.get_thread_replies",
                 connect_id,
                 params
               )

      assert {:ok, worker_page} =
               call(worker["agent_id"], "slack", "slack.get_thread_replies", connect_id, params)

      assert worker_page["messages"] == router_page["messages"]

      assert Enum.map(worker_page["messages"], & &1["text"]) ==
               ["Original incident", "Diagnosis remains unverified"]

      assert {:error, "operation is not available to this agent role"} =
               call(worker["agent_id"], "slack", "slack.post_message", connect_id, %{
                 "channel" => "C9",
                 "text" => "x"
               })

      # fetch_file is the one granted media download: it stages Slack bytes
      # into the worker VFS without mutating Slack.
      seed_agent_vfs(worker["agent_id"], %{})

      api_base = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
      download_base = String.replace_suffix(api_base, "/api", "")
      MockSlack.respond("canvas_download", @png)

      MockSlack.respond("files.info", %{
        "ok" => true,
        "file" => %{
          "id" => "F100",
          "name" => "diagram.png",
          "mimetype" => "image/png",
          "size" => byte_size(@png),
          "url_private_download" => "#{download_base}/files/F100"
        }
      })

      assert {:ok, %{"vfs_path" => _, "name" => "diagram.png", "mimetype" => "image/png"}} =
               call(worker["agent_id"], "slack", "slack.fetch_file", connect_id, %{
                 "file_id" => "F100"
               })

      # upload_file is also media but mutates Slack, so it stays router-only.
      assert {:error, "operation is not available to this agent role"} =
               call(worker["agent_id"], "slack", "slack.upload_file", connect_id, %{
                 "path" => "/diagram.png"
               })

      # Worker-bound connects stay ingress-only and tool-invisible.
      assert {:error, "connect not found"} =
               call(
                 worker["agent_id"],
                 "slack",
                 "slack.list_channels",
                 "sl-other-worker-call",
                 %{}
               )

      assert {:error, "connect not found"} =
               call(worker["agent_id"], "slack", "slack.post_message", "sl-other-worker-call", %{
                 "channel" => "C9",
                 "text" => "x"
               })
    end

    test "Slack HTTP errors do not surface raw response secrets or message text", %{
      agent_id: agent_id,
      slack_connect_id: connect_id
    } do
      MockSlack.respond("chat.postMessage", 500, %{
        "ok" => false,
        "error" => "server_error",
        "token" => "xoxb-leaked",
        "text" => "private message body"
      })

      assert {:error, message} =
               call(agent_id, "slack", "slack.post_message", connect_id, %{
                 "channel" => "C9",
                 "text" => "private message body"
               })

      assert message == "Slack HTTP 500"
      refute message =~ "xoxb"
      refute message =~ "private message body"
      refute message =~ "server_error"
      assert length(MockSlack.requests("chat.postMessage")) == 1
    end
  end

  describe "Comma-managed Telegram direct messages" do
    setup %{tenant: tenant, group_id: group_id} do
      SalixIM.Provider.Feishu.API.reset_token_cache()
      start_supervised!(MockProviderRuntime)
      base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
      prev = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
      SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "#{base_url}")
      on_exit(fn -> restore(:salix_im, :telegram_api_base_url, prev) end)

      assert {:ok, connect} =
               SalixIM.ProviderConnects.ensure_managed_telegram_im_connect(
                 tenant,
                 group_id,
                 %{"bot_token" => "comma-managed-token", "telegram_user_id" => "42001"}
               )

      # This provider-level suite exercises already-published bindings. The
      # Comma API integration suite owns commit-before-activation coverage.
      :ok =
        SalixIM.ProviderConnects.activate_managed_telegram_im_connect(
          tenant,
          group_id,
          connect["connect_id"]
        )

      %{telegram_connect_id: connect["connect_id"]}
    end

    test "only permits the linked private peer and a narrow outbound API set", %{
      agent_id: agent_id,
      telegram_connect_id: connect_id
    } do
      assert {:error, "Telegram chat_id is outside this Comma-managed direct message"} =
               call(agent_id, "telegram", "telegram.send_message", connect_id, %{
                 "chat_id" => "99999",
                 "text" => "must not leak"
               })

      assert {:error, "unsupported Telegram API for a Comma-managed direct message"} =
               call(agent_id, "telegram", "telegram.list_users", connect_id, %{})

      assert {:ok, %{"message_id" => 78}} =
               call(agent_id, "telegram", "telegram.send_message", connect_id, %{
                 "chat_id" => "42001",
                 "text" => "private reply"
               })

      [request] = MockProviderRuntime.requests(:telegram_api)
      assert request.params["chat_id"] == "42001"
      assert request.params["text"] == "private reply"
      assert request.params["parse_mode"] == "HTML"
      refute Map.has_key?(request.params, "rich_message")
    end

    test "Home shows sends to the linked chat except copies of Home replies", %{
      agent_id: agent_id,
      group_id: group_id,
      telegram_connect_id: connect_id
    } do
      send = fn id, text, origin ->
        assert {:ok, _} =
                 call(
                   agent_id,
                   "telegram",
                   "telegram.send_message",
                   connect_id,
                   %{"chat_id" => "42001", "text" => text},
                   %{
                     "tool_call_id" => id,
                     "tool_context" => %{
                       "acting" => SalixStore.ActingPerson.encode({:person, origin, nil})
                     }
                   }
                 )
      end

      telegram_origin = fn connect ->
        %{
          "provider" => "telegram",
          "source_actor_type" => "provider_user",
          "provider_context" => %{"connect_id" => connect}
        }
      end

      background = %{"provider" => "internal", "source_actor_type" => "system"}
      {:ok, home} = SalixIM.RouterConversationInput.ensure(group_id)

      # A background reminder: the Router replied in Home and copies it here.
      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 home["conversation_id"],
                 agent_id,
                 %{
                   "content" => [%{"type" => "text", "text" => "Reminder:\nreview  the PR"}],
                   "client_request_id" => "home-reminder"
                 }
               )

      send.("copy", "Reminder: review the PR", background)

      # A reminder sent only to the linked chat has no Home reply to copy.
      send.("only", "reminder only in Telegram", background)

      # A message from another Telegram chat is not this chat's conversation.
      send.("other", "reply to another chat", telegram_origin.("imc-other"))
      send.("answer", "answer in Telegram", telegram_origin.(connect_id))
      assert length(MockProviderRuntime.requests(:telegram_api)) == 4

      # History writes run in the background; read Home after all of them end.
      SystemsClock.settle()

      assert platform_messages!(group_id) |> Enum.map(&hd(&1["content"])["text"]) |> Enum.sort() ==
               ["answer in Telegram", "reminder only in Telegram", "reply to another chat"]
    end

    test "accepts only private inbound messages whose sender owns the linked chat", %{
      group_id: group_id,
      agent_id: agent_id,
      telegram_connect_id: connect_id
    } do
      {:ok, connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "telegram")

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_telegram_update(connect, %{
                 "update_id" => 991,
                 "message" => %{
                   "message_id" => 1,
                   "text" => "wrong peer",
                   "chat" => %{"id" => 99999, "type" => "private"},
                   "from" => %{"id" => 99999}
                 }
               })

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_telegram_update(connect, %{
                 "update_id" => 992,
                 "message" => %{
                   "message_id" => 2,
                   "text" => "group message",
                   "chat" => %{"id" => 42001, "type" => "supergroup"},
                   "from" => %{"id" => 42001}
                 }
               })

      SalixAgent.LLM.Mock.script([{:final, "ack"}])

      assert {:ok, :queued} =
               SalixIM.ProviderHTTP.handle_telegram_update(connect, %{
                 "update_id" => 993,
                 "message" => %{
                   "message_id" => 3,
                   "text" => "correct private peer",
                   "chat" => %{"id" => 42001, "type" => "private"},
                   "from" => %{"id" => 42001, "is_bot" => false}
                 }
               })

      assert_router_session_delivery(
        connect["tenant_id"],
        group_id,
        agent_id,
        "im_provider:telegram:#{connect_id}:993",
        "correct private peer"
      )
    end
  end

  describe "call_api/4 telegram media" do
    setup %{tenant: tenant, group_id: group_id} do
      SalixIM.Provider.Feishu.API.reset_token_cache()
      start_supervised!(MockProviderRuntime)
      base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
      prev = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
      SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "#{base_url}")
      on_exit(fn -> restore(:salix_im, :telegram_api_base_url, prev) end)

      seed_connect(group_id, "tg-media", "telegram", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "bot_token" => "tg-media-token",
        "bot_user_id" => "900",
        "bot_username" => "bridge_bot"
      })

      %{telegram_connect_id: "tg-media"}
    end

    test "does not read arbitrary host paths", %{
      agent_id: agent_id,
      telegram_connect_id: connect_id
    } do
      seed_agent_vfs(agent_id, %{})
      host_path = host_file!("HOST-SECRET-TELEGRAM")

      assert {:error, message} =
               call(agent_id, "telegram", "telegram.send_document", connect_id, %{
                 "chat_id" => "42",
                 "path" => host_path
               })

      assert message =~ "file not found in agent VFS"
      assert MockProviderRuntime.requests(:telegram_api) == []
    end

    test "uploads bytes from agent VFS", %{
      agent_id: agent_id,
      telegram_connect_id: connect_id
    } do
      seed_agent_vfs(agent_id, %{"/attachments/report.pdf" => "PDF-VFS-BYTES"})

      assert {:ok, %{"message_id" => 77}} =
               call(agent_id, "telegram", "telegram.send_document", connect_id, %{
                 "chat_id" => "42",
                 "path" => "/attachments/report.pdf",
                 "caption" => "report"
               })

      [req] = MockProviderRuntime.requests(:telegram_api)
      assert req.token == "tg-media-token"
      assert req.method == "sendDocument"
      assert req.raw =~ "PDF-VFS-BYTES"
      assert req.raw =~ ~s(filename="report.pdf")
    end
  end

  describe "call_api/4 provider observations" do
    setup %{tenant: tenant, group_id: group_id} do
      connect =
        seed_connect(group_id, "fs-observations", "feishu", %{
          "tenant_id" => tenant,
          "status" => "connected",
          "app_id" => "cli_observations"
        })

      %{feishu_connect: connect}
    end

    test "fails closed when the observed-user projection cannot be listed", %{
      agent_id: agent_id,
      feishu_connect: connect
    } do
      assert :ok =
               SalixIM.ProviderObservations.upsert_feishu_user(connect, %{
                 "open_id" => "ou_observed"
               })

      assert {:ok, %{"users" => [%{"open_id" => "ou_observed"}]}} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.list_observed_users",
                 connect["connect_id"],
                 %{"query" => "ou_observed", "limit" => 50}
               )

      prefix = Keys.ctl_im_feishu_users_prefix(connect["connect_id"])
      :ok = SalixStore.S3.Fake.set_fault({:fail, 503, :list, prefix})

      assert {:error, _reason} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.list_observed_users",
                 connect["connect_id"],
                 %{"query" => "ou_observed", "limit" => 50}
               )

      key = Keys.ctl_im_feishu_user(connect["connect_id"], "ou_observed")
      :ok = SalixStore.S3.Fake.set_fault({:fail, 503, :get, key})

      assert {:error, _reason} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.list_observed_users",
                 connect["connect_id"],
                 %{"query" => "ou_observed", "limit" => 50}
               )

      assert {:ok, _} = SalixStore.S3.put(key, "{not json")

      assert {:error, _reason} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.list_observed_users",
                 connect["connect_id"],
                 %{"query" => "ou_observed", "limit" => 50}
               )
    end
  end

  describe "call_api/4 feishu media" do
    setup %{tenant: tenant, group_id: group_id} do
      start_supervised!(MockProviderRuntime)
      base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
      prev = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)

      SystemsRuntime.put_env(
        :salix_im,
        :feishu_api_base_url,
        "#{base_url}/open-apis"
      )

      on_exit(fn -> restore(:salix_im, :feishu_api_base_url, prev) end)

      seed_connect(group_id, "fs-media", "feishu", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "app_id" => "cli_media",
        "app_secret" => "fs-secret",
        "verification_token" => "verify-token"
      })

      %{feishu_connect_id: "fs-media"}
    end

    test "Feishu callbacks are mirrored before Router relevance; a failed outbox insert fails the callback",
         %{group_id: group_id, feishu_connect_id: connect_id} do
      previous = SystemsRuntime.get_env(:salix_im, :feishu_message_mirror_mod)
      SystemsRuntime.put_env(:salix_im, :feishu_message_mirror_mod, FeishuMirrorFake)
      on_exit(fn -> restore(:salix_im, :feishu_message_mirror_mod, previous) end)

      SalixStore.Repo.query!(
        "WITH _o AS (DELETE FROM feishu_mirror_outbox) DELETE FROM feishu_mirror_containers"
      )

      {:ok, connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "feishu")

      chatter = %{
        "schema" => "2.0",
        "header" => %{
          "event_type" => "im.message.receive_v1",
          "app_id" => "cli_media",
          "token" => "verify-token"
        },
        "event" => %{
          "sender" => %{"sender_id" => %{"open_id" => "ou_peer"}, "sender_type" => "user"},
          "message" => %{
            "message_id" => "om_chatter",
            "chat_id" => "oc_team",
            "chat_type" => "group",
            "message_type" => "text",
            "create_time" => "1784000000000",
            "content" => Jason.encode!(%{"text" => "发布计划 release plan"})
          }
        }
      }

      # The Router ignores unaddressed group chatter; the mirror keeps it.
      assert {:error, {:ignored, _reason}} =
               SalixIM.ProviderHTTP.handle_feishu_event(
                 connect,
                 chatter,
                 [],
                 Jason.encode!(chatter)
               )

      recall = %{
        "schema" => "2.0",
        "header" => %{
          "event_type" => "im.message.recalled_v1",
          "app_id" => "cli_media",
          "token" => "verify-token"
        },
        "event" => %{
          "message_id" => "om_chatter",
          "chat_id" => "oc_team",
          "recall_time" => "1784000005000"
        }
      }

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_feishu_event(
                 connect,
                 recall,
                 [],
                 Jason.encode!(recall)
               )

      assert {:ok, [post, tombstone]} = SalixStore.FeishuMirrorOutbox.claim(10, 60_000)

      assert %{
               "tenant_id" => tenant_id,
               "app_id" => "cli_media",
               "chat_id" => "oc_team",
               "message_id" => "om_chatter",
               "text" => "发布计划 release plan",
               "deleted" => false,
               "ingest_source" => "webhook"
             } = post.row

      assert tenant_id == connect["tenant_id"]
      assert tombstone.row["deleted"] and tombstone.row["version"] > post.row["version"]

      previous_outbox = SystemsRuntime.get_env(:salix_im, :feishu_message_mirror_outbox)
      SystemsRuntime.put_env(:salix_im, :feishu_message_mirror_outbox, FeishuMirrorFailingOutbox)
      on_exit(fn -> restore(:salix_im, :feishu_message_mirror_outbox, previous_outbox) end)

      # Feishu retries a callback that did not succeed; the event is not lost.
      capture_log(fn ->
        assert {:error, :outbox_unavailable} =
                 SalixIM.ProviderHTTP.handle_feishu_event(
                   connect,
                   chatter,
                   [],
                   Jason.encode!(chatter)
                 )
      end)
    end

    test "a history read refused in an external chat comes from the mirror", %{
      agent_id: agent_id,
      group_id: group_id,
      feishu_connect_id: connect_id
    } do
      SalixStore.Repo.query!(
        "WITH _o AS (DELETE FROM feishu_mirror_outbox) DELETE FROM feishu_mirror_containers"
      )

      {:ok, connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "feishu")

      MockProviderRuntime.feishu_message_responder(fn _query ->
        {:refused, 230_027,
         "Lack of necessary permissions, ext=no permission to operate external chats"}
      end)

      assert {:error, reason} =
               call(agent_id, "feishu", "feishu.get_chat_history", connect_id, %{
                 "chat_id" => "oc_team"
               })

      assert reason =~ "230027"

      for {app, env, value} <- [
            {:salix_im, :feishu_message_mirror_mod, FeishuMirrorFake},
            {:salix_im, :feishu_mirror_reader_mod, FeishuMirrorFake}
          ] do
        previous = SystemsRuntime.get_env(app, env)
        SystemsRuntime.put_env(app, env, value)
        on_exit(fn -> restore(app, env, previous) end)
      end

      FeishuMirrorFake.setup(SystemsRuntime.Proc.self(), [
        %{
          "tenant_id" => connect["tenant_id"],
          "app_id" => "cli_media",
          "chat_id" => "oc_team",
          "message_id" => "om_external",
          "create_time_us" => 1_784_000_000_000_000,
          "root_id" => "",
          "parent_id" => "",
          "thread_id" => "omt_external",
          "message_type" => "text",
          "actor_kind" => "user",
          "actor_id" => "ou_peer",
          "actor_label" => "Peer",
          "text" => "the launch moved",
          "content" => ~s({"text":"the launch moved"})
        }
      ])

      assert {:ok,
              %{
                "source" => "local_index",
                "note" => note,
                "has_more" => false,
                "messages" => [%{"message_id" => "om_external", "text" => "the launch moved"}]
              }} =
               call(agent_id, "feishu", "feishu.get_chat_history", connect_id, %{
                 "chat_id" => "oc_team",
                 "page_size" => 500,
                 "start_time" => "1784000000",
                 "sort_type" => "ByCreateTimeAsc"
               })

      assert note =~ "another organization"
      assert note =~ "feishu.list_accounts"
      assert_received {:feishu_mirror_search, _scope, opts}
      assert opts[:chat_id] == "oc_team"
      assert opts[:limit] == 50
      assert opts[:after_us] == 1_784_000_000_000_000
      assert opts[:sort_dir] == :asc

      assert {:ok, %{"source" => "local_index"}} =
               call(agent_id, "feishu", "feishu.get_thread_replies", connect_id, %{
                 "thread_id" => "omt_external"
               })

      assert_received {:feishu_mirror_search, _scope, opts}
      assert opts[:thread_id] == "omt_external"
      refute opts[:chat_id]
    end

    test "a compact Feishu read gives metadata only, at most 30 a page, and claims no edits from the mirror",
         %{agent_id: agent_id, group_id: group_id, feishu_connect_id: connect_id} do
      SalixStore.Repo.query!(
        "WITH _o AS (DELETE FROM feishu_mirror_outbox) DELETE FROM feishu_mirror_containers"
      )

      {:ok, connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "feishu")

      listed = fn id ->
        %{
          "message_id" => id,
          "chat_id" => "oc_team",
          "thread_id" => "omt_watch",
          "msg_type" => "file",
          "create_time" => "1784000000000",
          "update_time" => "1784000060000",
          "updated" => id == "om_1",
          "deleted" => false,
          "sender" => %{"id" => "ou_peer", "id_type" => "open_id", "sender_type" => "user"},
          "body" => %{
            "content" =>
              Jason.encode!(%{"file_key" => "file_v2_#{id}", "file_name" => "plan.pdf"})
          }
        }
      end

      MockProviderRuntime.feishu_messages(Enum.map(1..3, &listed.("om_#{&1}")))
      test = SystemsRuntime.Proc.self()

      MockProviderRuntime.feishu_message_responder(fn query ->
        SystemsRuntime.Proc.send(test, {:feishu_history_query, query})

        %{
          "items" => Enum.map(1..30, &listed.("om_#{&1}")),
          "has_more" => true,
          "page_token" => "next-feishu-page"
        }
      end)

      params = %{"thread_id" => "omt_watch", "compact" => true, "page_size" => 50}

      assert {:ok, page} =
               call(agent_id, "feishu", "feishu.get_thread_replies", connect_id, params)

      assert {:ok, ^page} =
               call(agent_id, "feishu", "feishu.get_thread_replies", connect_id, params)

      assert_received {:feishu_history_query, %{"page_size" => "30"}}
      assert Map.keys(page) |> Enum.sort() == ~w(has_more messages next_page_token)
      assert %{"has_more" => true, "next_page_token" => "next-feishu-page"} = page
      assert length(page["messages"]) == 30
      assert byte_size(Jason.encode!(page)) < 12 * 1024

      assert hd(page["messages"]) == %{
               "message_id" => "om_1",
               "thread_id" => "omt_watch",
               "chat_id" => "oc_team",
               "create_time" => "1784000000000",
               "update_time" => "1784000060000",
               "updated" => true,
               "deleted" => false,
               "message_type" => "file",
               "sender" => %{"id" => "ou_peer", "sender_type" => "user"},
               "has_attachments" => true
             }

      assert {:ok, %{"message" => message} = single} =
               call(agent_id, "feishu", "feishu.get_message", connect_id, %{
                 "message_id" => "om_2",
                 "compact" => true
               })

      assert Map.keys(single) == ["message"]
      assert message["updated"] == false and not Map.has_key?(message, "text")

      # A page that would not fit a Loop's reply whole is refused, never cut.
      MockProviderRuntime.feishu_message_responder(fn _query ->
        %{
          "items" => Enum.map(1..30, &listed.("om_#{&1}")),
          "has_more" => true,
          "page_token" => String.duplicate("t", 9_000)
        }
      end)

      assert {:error, "compact page too large; retry with a smaller page_size"} =
               call(agent_id, "feishu", "feishu.get_thread_replies", connect_id, params)

      assert {:error, "compact must be a boolean"} =
               call(agent_id, "feishu", "feishu.get_chat_history", connect_id, %{
                 "chat_id" => "oc_team",
                 "compact" => "yes"
               })

      # A chat Feishu refuses to read comes from the mirror, which does not
      # record edits or deletions: the compact page leaves them out.
      MockProviderRuntime.feishu_message_responder(fn _query ->
        {:refused, 230_027,
         "Lack of necessary permissions, ext=no permission to operate external chats"}
      end)

      for {app, env, value} <- [
            {:salix_im, :feishu_message_mirror_mod, FeishuMirrorFake},
            {:salix_im, :feishu_mirror_reader_mod, FeishuMirrorFake}
          ] do
        previous = SystemsRuntime.get_env(app, env)
        SystemsRuntime.put_env(app, env, value)
        on_exit(fn -> restore(app, env, previous) end)
      end

      FeishuMirrorFake.setup(SystemsRuntime.Proc.self(), [
        %{
          "tenant_id" => connect["tenant_id"],
          "app_id" => "cli_media",
          "chat_id" => "oc_team",
          "message_id" => "om_external",
          "create_time_us" => 1_784_000_000_000_000,
          "root_id" => "",
          "parent_id" => "",
          "thread_id" => "omt_external",
          "message_type" => "text",
          "actor_kind" => "user",
          "actor_id" => "ou_peer",
          "actor_label" => "Peer",
          "text" => "the launch moved",
          "content" => ~s({"text":"the launch moved"})
        }
      ])

      assert {:ok, %{"source" => "local_index", "messages" => [mirrored]} = indexed} =
               call(agent_id, "feishu", "feishu.get_thread_replies", connect_id, %{
                 "thread_id" => "omt_external",
                 "compact" => true
               })

      refute Map.has_key?(indexed, "note")
      assert_received {:feishu_mirror_search, _scope, opts}
      assert opts[:limit] == 30
      assert mirrored["message_id"] == "om_external"

      for key <- ~w(update_time updated deleted text),
          do: refute(Map.has_key?(mirrored, key), "#{key} must be left out")
    end

    test "feishu.search_messages searches the app-scoped mirror with stale and coverage marks", %{
      agent_id: agent_id,
      group_id: group_id,
      feishu_connect_id: connect_id
    } do
      SalixStore.Repo.query!(
        "WITH _o AS (DELETE FROM feishu_mirror_outbox) DELETE FROM feishu_mirror_containers"
      )

      {:ok, connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "feishu")

      tenant_id = connect["tenant_id"]

      for {app, env, value} <- [
            {:salix_im, :feishu_message_mirror_mod, FeishuMirrorFake},
            {:salix_im, :feishu_mirror_reader_mod, FeishuMirrorFake}
          ] do
        previous = SystemsRuntime.get_env(app, env)
        SystemsRuntime.put_env(app, env, value)
        on_exit(fn -> restore(app, env, previous) end)
      end

      mirror_row = fn message_id, create_ms, content, text ->
        %{
          "tenant_id" => tenant_id,
          "app_id" => "cli_media",
          "chat_id" => "oc_team",
          "message_id" => message_id,
          "create_time_us" => create_ms * 1_000,
          "version" => create_ms * 2_000,
          "root_id" => "",
          "parent_id" => "",
          "thread_id" => "",
          "chat_type" => "group",
          "message_type" => if(String.contains?(content, "image_key"), do: "image", else: "text"),
          "actor_kind" => "user",
          "actor_id" => "ou_peer",
          "actor_label" => "Peer",
          "text" => text,
          "content" => content,
          "file_count" => if(String.contains?(content, "image_key"), do: 1, else: 0)
        }
      end

      FeishuMirrorFake.setup(SystemsRuntime.Proc.self(), [
        mirror_row.(
          "om_new",
          1_784_000_002_000,
          ~s({"text":"@_user_1 部署 done"}),
          "@Alice 部署 done"
        ),
        mirror_row.("om_img", 1_784_000_001_000, ~s({"image_key":"img_1"}), ""),
        %{mirror_row.("om_other_app", 1_784_000_000_000, "{}", "部署") | "app_id" => "cli_other"}
      ])

      {:ok, pending} =
        SalixIM.FeishuMessageMirror.Row.from_history(
          connect,
          %{
            "message_id" => "om_img",
            "chat_id" => "oc_team",
            "msg_type" => "image",
            "create_time" => "1784000001000",
            "body" => %{"content" => ~s({"image_key":"img_1"})}
          },
          0
        )

      :ok = SalixStore.FeishuMirrorOutbox.append(pending)

      assert {:ok, page} =
               call(agent_id, "feishu", "feishu.search_messages", connect_id, %{
                 "query" => "in:oc_team from:ou_peer 部署 -draft after:2026-01-01",
                 "count" => 1
               })

      assert_received {:feishu_mirror_search, scope, opts}
      assert scope == %{"tenant_id" => tenant_id, "app_id" => "cli_media"}
      assert opts[:chat_id] == "oc_team"
      assert opts[:actor_id] == "ou_peer"
      assert opts[:patterns] == ["%部署%"]
      assert opts[:exclude_patterns] == ["%draft%"]
      assert opts[:after_us] == 1_767_225_600_000_000
      assert opts[:limit] == 1

      assert [%{"message_id" => "om_new", "text" => "@Alice 部署 done"} = hit] = page["messages"]
      assert hit["sender"]["name"] == "Peer"
      assert hit["create_time"] == "1784000002000"
      refute hit["stale"]
      assert page["has_more"]
      assert page["incomplete"] == %{"reason" => "not_synced"}

      cursor = page["response_metadata"]["next_cursor"]

      assert {:ok, next} =
               call(agent_id, "feishu", "feishu.search_messages", connect_id, %{
                 "query" => "in:oc_team from:ou_peer 部署 -draft after:2026-01-01",
                 "cursor" => cursor
               })

      assert_received {:feishu_mirror_search, _scope, next_opts}
      assert next_opts[:cursor_ts_us] == 1_784_000_002_000_000
      assert next_opts[:cursor_message_id] == "om_new"

      assert [%{"message_id" => "om_img", "stale" => true, "attachments" => [image]}] =
               Enum.take(next["messages"], 1)

      assert image["resource_type"] == "image"
      assert String.starts_with?(image["resource_ref"], "fr2.")

      for {params, reason} <- [
            {%{"query" => "from:U12345678 部署"}, "from: requires"},
            {%{"query" => "in:general 部署"}, "in: requires a chat id"},
            {%{"query" => "部署", "page" => 2}, "invalid_arguments"},
            {%{"query" => "部署", "cursor" => "bm90LWEtY3Vyc29y"}, "invalid_arguments"}
          ] do
        assert {:error, error} =
                 call(agent_id, "feishu", "feishu.search_messages", connect_id, params)

        assert error =~ reason
      end

      SystemsRuntime.put_env(
        :salix_im,
        :feishu_message_mirror_mod,
        SalixIM.FeishuMessageMirror.Noop
      )

      assert {:error, unavailable} =
               call(agent_id, "feishu", "feishu.search_messages", connect_id, %{"query" => "部署"})

      assert unavailable =~ "not configured"
    end

    test "direct Feishu delivery uses exact targets and deterministic provider UUIDs", %{
      group_id: group_id,
      feishu_connect_id: connect_id
    } do
      previous = SystemsRuntime.get_env(:salix_im, :feishu_direct_delivery_mod)

      SystemsRuntime.put_env(
        :salix_im,
        :feishu_direct_delivery_mod,
        SalixIM.Ports.FeishuDirectDelivery.Production
      )

      on_exit(fn -> restore(:salix_im, :feishu_direct_delivery_mod, previous) end)

      assert {:ok, connect} =
               SalixIM.ProviderConnects.get_active_connect_by_id(
                 group_id,
                 connect_id,
                 "feishu"
               )

      calendar_operation = "calendar-notify:occurrence-1"

      assert {:ok, %{"message_id" => "om_sent"}} =
               SalixIM.Ports.FeishuDirectDelivery.post_text(
                 connect,
                 %{"chat_id" => "oc_calendar", "chat_type" => "group"},
                 "Calendar reminder",
                 %{"mode" => "none", "users" => []},
                 calendar_operation
               )

      [calendar_request] = MockProviderRuntime.requests(:feishu_message)
      assert calendar_request.query["receive_id_type"] == "chat_id"
      assert calendar_request.params["receive_id"] == "oc_calendar"

      assert calendar_request.params["uuid"] ==
               deterministic_feishu_uuid(
                 "feishu.send_text",
                 "oc_calendar",
                 calendar_operation
               )

      meeting_operation = "meeting:mtg-1:joining"

      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               SalixIM.Ports.FeishuDirectDelivery.post_text(
                 connect,
                 %{
                   "chat_id" => "oc_meeting",
                   "chat_type" => "group",
                   "root_message_id" => "om_meeting_root",
                   "message_thread_id" => "omt_meeting"
                 },
                 "Joining meeting",
                 %{"mode" => "all"},
                 meeting_operation
               )

      [meeting_request] = MockProviderRuntime.requests(:feishu_reply)
      assert meeting_request.message_id == "om_meeting_root"
      assert meeting_request.params["reply_in_thread"] == true

      assert meeting_request.params["uuid"] ==
               deterministic_feishu_uuid(
                 "feishu.reply_text",
                 "om_meeting_root",
                 meeting_operation
               )
    end

    test "provider conversation delivery replies with one Feishu file and no placeholder text",
         %{
           agent_id: agent_id,
           group_id: group_id,
           feishu_connect_id: connect_id
         } do
      conversation_id = Ids.new_conversation_id()
      message_id = Ids.new_message_id()
      participant_id = Ids.new_participant_id()
      file_path = "/attachments/transcript.txt"

      seed_group_conversation(group_id, agent_id, %{"conversation_id" => conversation_id})
      seed_agent_vfs(agent_id, %{file_path => "MEETING-TRANSCRIPT"})
      assert {:ok, entry} = SalixAgent.AgentWorkspace.entry(agent_id, file_path)
      blob_ref = entry["ref"]

      seed_agent_vfs(agent_id, %{file_path => "MUTATED-AFTER-QUEUE"})

      delivery = %{
        "delivery_id" => "#{group_id}:#{conversation_id}:#{message_id}:#{participant_id}",
        "status" => "pending",
        "agent_group_id" => group_id,
        "conversation_id" => conversation_id,
        "message_id" => message_id,
        "participant_id" => participant_id,
        "participant_actor_type" => "provider",
        "participant_provider" => "feishu",
        "participant_payload" => %{
          "connect_id" => connect_id,
          "chat_id" => "oc_meeting",
          "root_message_id" => "om_meeting_root",
          "message_thread_id" => "omt_meeting"
        },
        "operation_ref" => "meeting-artifact-transcript",
        "source_agent_id" => agent_id,
        "message_content" => [
          %{
            "type" => "file",
            "path" => file_path,
            "title" => "transcript.txt",
            "blob_ref" => blob_ref
          }
        ],
        "message_created_at" => SystemsClock.system_time(:millisecond)
      }

      {participant_id, message_id} =
        put_delivery!(group_id, conversation_id, participant_id, delivery)

      diagnostic =
        wake_delivery_and_wait!(
          group_id,
          conversation_id,
          participant_id,
          message_id,
          "delivered"
        )

      delivered = diagnostic["delivery"]["delivery_result"]

      assert delivered["text"] == nil
      assert length(delivered["files"]) == 1
      assert [upload] = MockProviderRuntime.requests(:feishu_file_upload)
      assert upload.raw =~ "MEETING-TRANSCRIPT"
      refute upload.raw =~ "MUTATED-AFTER-QUEUE"

      assert [reply] = MockProviderRuntime.requests(:feishu_reply)
      assert reply.message_id == "om_meeting_root"
      assert reply.params["msg_type"] == "file"
      assert reply.params["reply_in_thread"] == true
      assert Jason.decode!(reply.params["content"]) == %{"file_key" => "file-key-1"}

      assert :ok =
               ConversationServer.wake_participant(group_id, conversation_id, participant_id)

      assert length(MockProviderRuntime.requests(:feishu_reply)) == 1
    end

    test "meeting activation capability is exact-topic, exact-mention, expiring, and reply-only",
         %{
           tenant: tenant,
           agent_id: agent_id,
           group_id: group_id,
           feishu_connect_id: connect_id
         } do
      assert {:ok, connect} = SalixIM.ProviderConnects.find_active_im_connect_by_id(connect_id)
      assert {:ok, signing_key} = SalixIM.Provider.Feishu.API.resource_ref_signing_key(connect)

      target = %{
        "message_id" => "om_activation_root",
        "chat_id" => "oc_activation",
        "chat_type" => "p2p",
        "thread_id" => "",
        "reply_in_thread" => false
      }

      ref_scope =
        SalixIM.Provider.Feishu.MeetingActivationAuthorization.ref_scope(group_id, connect_id)

      issue_ref = fn expires_at ->
        assert {:ok, ref} =
                 SalixIM.Provider.Feishu.MeetingActivationRef.encode(
                   ref_scope,
                   signing_key,
                   %{
                     "meeting_id" => "mtg_activation_capability",
                     "expires_at" => expires_at,
                     "target" => target,
                     "allowed_mentions" => [
                       %{"user_id" => "ou_alice", "name" => "Alice"}
                     ]
                   }
                 )

        ref
      end

      production_agent_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)

      production_delivery_test_pid =
        SystemsRuntime.get_env(:salix_im, :fake_agent_delivery_test_pid)

      source_context = fn ref, suffix ->
        source_id = "meeting-activation:mtg_activation_capability:#{suffix}"

        current_agent_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)

        current_delivery_test_pid =
          SystemsRuntime.get_env(:salix_im, :fake_agent_delivery_test_pid)

        restore(:salix_im, :agent_delivery_mod, production_agent_delivery)
        restore(:salix_im, :fake_agent_delivery_test_pid, production_delivery_test_pid)

        # context_only is no_wake by design and normally joins the next
        # natural Router turn. This test needs to inspect its sealed origin
        # without creating such a turn, so quiesce first: delivery's ordinary
        # cold-start recovery absorbs the markerless inbox item into the
        # pending session queue without invoking the model.
        try do
          SalixAgent.TestSupport.stop_all_agents()

          assert {:ok, :queued} =
                   SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                     group_id,
                     "meeting activation",
                     Map.merge(target, %{
                       "provider" => "feishu",
                       "connect_id" => connect_id,
                       "meeting_activation_ref" => ref,
                       "event_type" => "meeting.completed",
                       "router_activation_mode" => "context_only"
                     }),
                     source_id
                   )

          # The staged engine and its drain retired in A2 §3.4: the enqueue's
          # delivery commits straight into the router session ledger, and
          # router_session_trusted_origin!/3 already settles on that ledger.
          trusted_origin = router_session_trusted_origin!(group_id, agent_id, source_id)

          %{
            "tool_context" => %{
              "acting" => SalixStore.ActingPerson.encode({:person, trusted_origin, source_id}),
              "source_message_ids" => [source_id],
              "trusted_origins" => [trusted_origin]
            }
          }
        after
          restore(:salix_im, :agent_delivery_mod, current_agent_delivery)
          restore(:salix_im, :fake_agent_delivery_test_pid, current_delivery_test_pid)
        end
      end

      valid_context =
        issue_ref.(@valid_meeting_activation_expires_at)
        |> source_context.("valid")

      params =
        Map.merge(target, %{
          "text" => "Assigned",
          "mentions" => [%{"user_id" => "ou_alice", "name" => "Alice"}]
        })

      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               call(agent_id, "feishu", "feishu.reply_text", connect_id, params, valid_context)

      target_b = %{
        "message_id" => "om_activation_b",
        "chat_id" => "oc_activation_b",
        "chat_type" => "group",
        "thread_id" => "omt_activation_b",
        "reply_in_thread" => true
      }

      assert {:ok, ref_b} =
               SalixIM.Provider.Feishu.MeetingActivationRef.encode(
                 ref_scope,
                 signing_key,
                 %{
                   "meeting_id" => "mtg_activation_capability_b",
                   "expires_at" => @valid_meeting_activation_expires_at,
                   "target" => target_b,
                   "allowed_mentions" => []
                 }
               )

      context_b = source_context.(ref_b, "valid-b")

      multi_context = %{
        "tool_context" => %{
          "acting" =>
            SalixStore.ActingPerson.encode(
              {:person, SalixStore.ActingPerson.origin(context_b["tool_context"]),
               SalixStore.ActingPerson.source_message_id(context_b["tool_context"])}
            ),
          "source_message_ids" => [
            SalixStore.ActingPerson.source_message_id(valid_context["tool_context"]),
            SalixStore.ActingPerson.source_message_id(context_b["tool_context"])
          ],
          "trusted_origins" =>
            get_in(valid_context, ["tool_context", "trusted_origins"]) ++
              get_in(context_b, ["tool_context", "trusted_origins"])
        }
      }

      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               call(agent_id, "feishu", "feishu.reply_text", connect_id, params, multi_context)

      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 Map.put(target_b, "text", "Assigned B"),
                 multi_context
               )

      assert {:error, multi_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 Map.merge(target_b, %{"message_id" => "om_other", "text" => "unrelated"}),
                 multi_context
               )

      assert multi_error =~ "meeting activation is not authorized"

      activation_tool_ctx = %{
        agent_id: agent_id,
        role: "router",
        runtime_kind: :internal,
        session_id:
          SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id) |> elem(1),
        group_id: group_id,
        source_message_ids: get_in(multi_context, ["tool_context", "source_message_ids"]),
        acting: SalixStore.ActingPerson.get(multi_context["tool_context"]),
        trusted_origins: get_in(multi_context, ["tool_context", "trusted_origins"])
      }

      # An unbound continuation still carries its complete sealed grant set.
      # Unlike a current Slack request, it must not silently lose provenance.
      assert %{"message_id" => "om_reply_sent"} =
               SalixAgent.Tools.ImRouter.call_dynamic_operation(
                 "im_api.feishu.reply_text",
                 Map.put(params, "connect_id", connect_id),
                 Map.delete(activation_tool_ctx, :acting)
               )
               # A confirmed send carries its egress fact beside its content.
               |> then(fn {content, [%{"egress" => _}]} -> content end)
               |> Jason.decode!()

      assert_raise RuntimeError, ~r/missing_activation_origin/, fn ->
        SalixAgent.Tools.ImRouter.call_dynamic_operation(
          "im_api.internal.task.create",
          %{
            "connect_id" => "internal",
            "agent_id" => agent_id,
            "content" => "Missing provenance must fail before target lookup.",
            "schedule" => %{"interval_minutes" => 5}
          },
          Map.drop(activation_tool_ctx, [:acting, :trusted_origins])
        )
      end

      {:ok, activation_worker} =
        create_control_agent(
          %{"name" => "Activation worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      assert {:error, create_error} =
               call(
                 agent_id,
                 "internal",
                 "internal.task.create",
                 "internal",
                 %{
                   "agent_id" => activation_worker["agent_id"],
                   "content" => "send a delayed cross-topic report",
                   "schedule" => %{"interval_minutes" => 1}
                 },
                 %{"tool_context" => activation_tool_ctx}
               )

      assert create_error =~ "meeting_activation_schedule_not_authorized"

      # Exercise the real IM tool projection as well as direct Provider calls:
      # a current meeting remains restricted even after provider source isolation.
      assert_raise RuntimeError, ~r/meeting_activation_schedule_not_authorized/, fn ->
        SalixAgent.Tools.ImRouter.call_dynamic_operation(
          "im_api.internal.task.create",
          %{
            "connect_id" => "internal",
            "agent_id" => activation_worker["agent_id"],
            "content" => "A meeting must not authorize recurring work.",
            "schedule" => %{"interval_minutes" => 5}
          },
          activation_tool_ctx
        )
      end

      assert {:ok, %{"data" => conversations_after_rejection}} =
               Conversations.list_group_conversations(group_id, limit: 100)

      refute Enum.any?(conversations_after_rejection, fn conversation ->
               conversation["kind"] == "agent_task" and
                 get_in(conversation, ["schedule", "schedule_id"]) not in [nil, ""]
             end)

      assert_raise RuntimeError, ~r/meeting_activation_schedule_not_authorized/, fn ->
        SalixAgent.Tools.Schedules.create_schedule(
          %{"run_at" => "2027-01-02T09:50:00+08:00", "prompt" => "send elsewhere"},
          activation_tool_ctx
        )
      end

      # Production stages `meeting.completed` as `no_wake` context, so the
      # meeting sources only ride in with a turn that a later input woke. As
      # context only they neither grant nor restrict that turn: its sends
      # elsewhere and its schedules pass, through the real IM tool projection.
      passive_tool_ctx =
        Map.put(
          activation_tool_ctx,
          :passive_source_message_ids,
          activation_tool_ctx.source_message_ids
        )

      assert :ok = SalixAgent.MeetingActivationProvenance.authorize_schedule(passive_tool_ctx)

      assert %{"message_id" => "om_reply_sent"} =
               SalixAgent.Tools.ImRouter.call_dynamic_operation(
                 "im_api.feishu.reply_text",
                 Map.merge(target_b, %{
                   "connect_id" => connect_id,
                   "message_id" => "om_other",
                   "text" => "unrelated"
                 }),
                 Map.delete(passive_tool_ctx, :acting)
               )
               |> then(fn {content, [%{"egress" => _}]} -> content end)
               |> Jason.decode!()

      # The two ways a person's reminder is made: a schedule, and a Task with
      # a schedule. A Task made so carries no meeting restriction onward.
      assert %{"id" => "sch1_" <> _} =
               SalixAgent.Tools.Schedules.create_schedule(
                 %{"run_at" => "2027-01-02T09:50:00+08:00", "prompt" => "daily report reminder"},
                 passive_tool_ctx
               )
               |> Jason.decode!()

      passive_task =
        SalixAgent.Tools.ImRouter.call_dynamic_operation(
          "im_api.internal.task.create",
          %{
            "connect_id" => "internal",
            "agent_id" => activation_worker["agent_id"],
            "content" => "Remind the team at five every day.",
            "runs_on" => %{"kind" => "default"},
            "schedule" => %{"interval_minutes" => 5}
          },
          passive_tool_ctx
        )
        |> Jason.decode!()

      assert {:ok, passive_task_conversation} =
               Conversations.get_group_conversation(group_id, passive_task["conversation_id"])

      refute Map.has_key?(
               passive_task_conversation["source_refs"] || %{},
               "meeting_activation_refs"
             )

      existing_task_conversation =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Pre-activation unbound task",
          "source_refs" => %{},
          "messages" => [
            %{"content" => "ordinary task", "source_message_id" => "ordinary-task-source"}
          ]
        })

      assert {:error, update_error} =
               call(
                 agent_id,
                 "internal",
                 "internal.task.update",
                 "internal",
                 %{
                   "conversation_id" => existing_task_conversation["conversation_id"],
                   "command" => "send elsewhere",
                   "schedule" => %{"interval_minutes" => 1}
                 },
                 %{"tool_context" => activation_tool_ctx}
               )

      assert update_error =~ "meeting_activation_task_update_not_authorized"

      assert {:ok, unchanged_task} =
               Conversations.get_group_conversation(
                 group_id,
                 existing_task_conversation["conversation_id"]
               )

      assert unchanged_task["source_refs"] == %{}
      refute get_in(unchanged_task, ["schedule", "schedule_id"])

      assert {:ok, %{"meeting_activation_refs" => inherited_refs}} =
               SalixIM.Provider.Feishu.MeetingActivationAuthorization.provenance_for_tool_context(
                 group_id,
                 activation_tool_ctx
               )

      assert length(inherited_refs) == 2

      task_conversation =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Inherited activation provenance",
          "source_refs" => %{"meeting_activation_refs" => inherited_refs},
          "messages" => [
            %{"content" => "task report", "source_message_id" => "activation-task-report"}
          ]
        })

      assert {:ok, task_messages} =
               Conversations.list_group_conversation_messages(
                 group_id,
                 task_conversation["conversation_id"],
                 limit: 10
               )

      task_message_id = hd(task_messages)["message_id"]

      inherited_source =
        "groupconv:#{task_conversation["conversation_id"]}:#{task_message_id}:#{Ids.new_participant_id()}"

      inherited_context = %{
        "tool_context" => %{
          "acting" => %{
            "kind" => "source",
            "origin" => %{},
            "source_message_id" => inherited_source
          },
          "source_message_ids" => [inherited_source]
        }
      }

      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 Map.put(target_b, "text", "delegated result"),
                 inherited_context
               )

      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
      SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

      on_exit(fn ->
        restore(:salix_im, :agent_delivery_mod, production_agent_delivery)
        restore(:salix_im, :fake_agent_delivery_test_pid, production_delivery_test_pid)
      end)

      derived_task_id = Ids.new_conversation_id()

      derived_task =
        seed_group_conversation(group_id, activation_worker["agent_id"], %{
          "conversation_id" => derived_task_id,
          "kind" => "agent_task",
          "title" => "Activation-derived task",
          "source_refs" => %{
            "meeting_activation_refs" => inherited_refs,
            "parent_conversation_id" => task_conversation["conversation_id"]
          },
          "participants" => [
            agent_participant(
              derived_task_id,
              activation_worker["agent_id"],
              "worker",
              "ses1_1100000000000000101",
              %{"actor_type" => "agent", "role_label" => "worker"}
            ),
            agent_participant(
              derived_task_id,
              agent_id,
              "delegator",
              "ses1_1100000000000000102",
              %{"actor_type" => "agent", "role_label" => "delegator"}
            )
          ]
        })

      report_params = %{
        "conversation_id" => derived_task["conversation_id"],
        "request_id" => "activation-worker-report",
        "content" => [%{"type" => "text", "text" => "worker result"}]
      }

      assert {:error,
              "im_api.internal.send_message accepts only conversation_id, content, request_id, delivery_filter, mentions, reply_to_message_id, source_message_id, task_message_text"} =
               call(
                 activation_worker["agent_id"],
                 "internal",
                 "internal.send_message",
                 "internal",
                 Map.put(report_params, "conversation_update", %{"source_refs" => %{}}),
                 inherited_context
               )

      assert {:ok, %{"message_id" => report_message_id}} =
               call(
                 activation_worker["agent_id"],
                 "internal",
                 "internal.send_message",
                 "internal",
                 report_params,
                 inherited_context
               )

      assert {:ok, derived_messages} =
               Conversations.list_group_conversation_messages(
                 group_id,
                 derived_task["conversation_id"],
                 limit: 10
               )

      report_message = Enum.find(derived_messages, &(&1["message_id"] == report_message_id))
      assert report_message["metadata"]["meeting_activation_refs"] == inherited_refs

      delegator_participant_id =
        participant_id_for_agent!(group_id, derived_task["conversation_id"], agent_id)

      transitive_source =
        "groupconv:#{derived_task["conversation_id"]}:#{report_message_id}:#{delegator_participant_id}"

      transitive_context = %{
        "tool_context" => %{
          "acting" => %{
            "kind" => "source",
            "origin" => %{},
            "source_message_id" => transitive_source
          },
          "source_message_ids" => [transitive_source]
        }
      }

      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 Map.put(target_b, "text", "worker result visible"),
                 transitive_context
               )

      assert {:error, transitive_cross_topic_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.send_text",
                 connect_id,
                 %{
                   "receive_id" => "oc_other",
                   "text" => "escaped worker result",
                   "mention_all" => true
                 },
                 transitive_context
               )

      assert transitive_cross_topic_error =~ "meeting activation is not authorized"

      wake_delivery_and_wait!(
        group_id,
        derived_task["conversation_id"],
        delegator_participant_id,
        report_message_id,
        "delivered"
      )

      # The earlier Router activation deliveries are asynchronous and may
      # still arrive after this test installs FakeAgentDelivery. Select the
      # exact transitive report instead of consuming the first delivery for
      # the same agent.
      settle_receive(
        {:agent_delivery, ^agent_id, delivered_payload,
         [{:source_message_id, ^transitive_source} | _] = _delivered_opts}
      )

      assert [%{content: derived_source_context}] = delivered_payload.pre_deliveries
      assert derived_source_context =~ "capability-bound Feishu meeting activation"
      assert derived_source_context =~ "im_api.feishu.reply_text"
      assert derived_source_context =~ "om_activation_b"
      assert derived_source_context =~ "oc_activation_b"
      refute derived_source_context =~ "notify the user in parent_conversation_id"
      refute derived_source_context =~ "internal.send_message with connect_id=\"internal\""

      assert {:error, inherited_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.send_text",
                 connect_id,
                 %{"receive_id" => "oc_other", "text" => "cross-topic"},
                 inherited_context
               )

      assert inherited_error =~ "meeting activation is not authorized"

      hundred_mentions =
        Enum.map(0..99, fn index ->
          %{
            "user_id" => "ou_" <> String.pad_leading(Integer.to_string(index), 27, "0"),
            "name" => "Alice #{index}"
          }
        end)

      assert {:ok, hundred_owner_ref} =
               SalixIM.Provider.Feishu.MeetingActivationRef.encode(
                 ref_scope,
                 signing_key,
                 %{
                   "meeting_id" => "mtg_activation_100_owners",
                   "expires_at" => @valid_meeting_activation_expires_at,
                   "target" => target,
                   "allowed_mentions" => hundred_mentions
                 }
               )

      assert byte_size(hundred_owner_ref) > 8_192
      hundred_owner_context = source_context.(hundred_owner_ref, "100-owners")

      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 Map.merge(target, %{
                   "text" => "owner 99 assigned",
                   "mentions" => [List.last(hundred_mentions)]
                 }),
                 hundred_owner_context
               )

      for forbidden_params <- [
            put_in(params, ["mentions", Access.at(0), "user_id"], "ou_victim"),
            put_in(params, ["mentions", Access.at(0), "name"], "Forged Alice"),
            Map.put(params, "chat_id", "oc_other"),
            Map.put(params, "message_id", "om_other"),
            Map.put(params, "mention_all", true)
          ] do
        assert {:error, error} =
                 call(
                   agent_id,
                   "feishu",
                   "feishu.reply_text",
                   connect_id,
                   forbidden_params,
                   valid_context
                 )

        assert error =~ "meeting activation is not authorized"
      end

      assert {:error, operation_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.send_text",
                 connect_id,
                 %{"receive_id" => "oc_activation", "text" => "cross operation"},
                 valid_context
               )

      assert operation_error =~ "meeting activation is not authorized"

      expired_context =
        issue_ref.(0)
        |> source_context.("expired")

      assert {:error, expired_error} =
               call(agent_id, "feishu", "feishu.reply_text", connect_id, params, expired_context)

      assert expired_error =~ "meeting activation is not authorized"

      ref = issue_ref.(@valid_meeting_activation_expires_at)
      reply_count_before_tampering = length(MockProviderRuntime.requests(:feishu_reply))
      url64_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

      same_byte_noncanonical_alias = fn encoded ->
        last = binary_part(encoded, byte_size(encoded) - 1, 1)
        {last_index, 1} = :binary.match(url64_alphabet, last)

        canonical_stride =
          case rem(byte_size(encoded), 4) do
            2 -> 16
            3 -> 4
          end

        assert rem(last_index, canonical_stride) == 0

        binary_part(encoded, 0, byte_size(encoded) - 1) <>
          binary_part(url64_alphabet, last_index + 1, 1)
      end

      ["fma1", canonical_payload, canonical_mac] = String.split(ref, ".")
      tampered_mac = same_byte_noncanonical_alias.(canonical_mac)

      tampered_mac_ref = "fma1.#{canonical_payload}.#{tampered_mac}"

      assert Base.url_decode64!(canonical_mac, padding: false) ==
               Base.url_decode64!(tampered_mac, padding: false)

      tampered_mac_context = source_context.(tampered_mac_ref, "tampered-mac-alias")

      assert {:error, tampered_mac_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 params,
                 tampered_mac_context
               )

      assert tampered_mac_error =~ "meeting activation is not authorized"

      tampered_payload = same_byte_noncanonical_alias.(canonical_payload)
      tampered_payload_ref = "fma1.#{tampered_payload}.#{canonical_mac}"

      assert Base.url_decode64!(canonical_payload, padding: false) ==
               Base.url_decode64!(tampered_payload, padding: false)

      tampered_payload_context =
        source_context.(tampered_payload_ref, "tampered-payload-alias")

      assert {:error, tampered_payload_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 params,
                 tampered_payload_context
               )

      assert tampered_payload_error =~ "meeting activation is not authorized"

      first_mac_char = binary_part(canonical_mac, 0, 1)
      changed_first_mac_char = if first_mac_char == "A", do: "B", else: "A"

      changed_mac =
        changed_first_mac_char <> binary_part(canonical_mac, 1, byte_size(canonical_mac) - 1)

      changed_mac_ref = "fma1.#{canonical_payload}.#{changed_mac}"

      refute Base.url_decode64!(canonical_mac, padding: false) ==
               Base.url_decode64!(changed_mac, padding: false)

      changed_mac_context = source_context.(changed_mac_ref, "changed-mac-bytes")

      assert {:error, changed_mac_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 params,
                 changed_mac_context
               )

      assert changed_mac_error =~ "meeting activation is not authorized"

      assert length(MockProviderRuntime.requests(:feishu_reply)) ==
               reply_count_before_tampering

      missing_source_id = "meeting-activation:missing-direct-router-source"

      missing_context = %{
        "tool_context" => %{
          "acting" => %{
            "kind" => "source",
            "origin" => %{},
            "source_message_id" => missing_source_id
          },
          "source_message_ids" => [missing_source_id]
        }
      }

      assert {:error, missing_error} =
               call(agent_id, "feishu", "feishu.reply_text", connect_id, params, missing_context)

      assert missing_error =~ "meeting activation is not authorized"

      missing_ref_source_id = "meeting-activation:missing-ref"

      current_agent_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      current_delivery_test_pid = SystemsRuntime.get_env(:salix_im, :fake_agent_delivery_test_pid)

      restore(:salix_im, :agent_delivery_mod, production_agent_delivery)
      restore(:salix_im, :fake_agent_delivery_test_pid, production_delivery_test_pid)

      missing_ref_origin =
        try do
          assert {:ok, :queued} =
                   SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                     group_id,
                     "missing activation ref",
                     Map.merge(target, %{"provider" => "feishu", "connect_id" => connect_id}),
                     missing_ref_source_id
                   )

          router_session_message!(group_id, agent_id, missing_ref_source_id).trusted_origin
        after
          restore(:salix_im, :agent_delivery_mod, current_agent_delivery)
          restore(:salix_im, :fake_agent_delivery_test_pid, current_delivery_test_pid)
        end

      assert {:error, missing_ref_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 params,
                 %{
                   "tool_context" => %{
                     "acting" =>
                       SalixStore.ActingPerson.encode(
                         {:person, missing_ref_origin, missing_ref_source_id}
                       ),
                     "source_message_ids" => [missing_ref_source_id],
                     "trusted_origins" => [missing_ref_origin]
                   }
                 }
               )

      assert missing_ref_error =~ "meeting activation is not authorized"

      enqueue_ordinary = fn index ->
        source_id = "ordinary-router-input-#{index}"

        assert {:ok, :queued} =
                 SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                   group_id,
                   "ordinary #{index}",
                   Map.merge(target, %{
                     "provider" => "feishu",
                     "connect_id" => connect_id
                   }),
                   source_id
                 )

        source_id
      end

      # Keep the first and 64th ordinary router inputs on the full enqueue path and bulk-seed
      # the 62 interior rows into the router conversation so all 64 ordinary sources exist in PG
      # while testing the 65-source budget rejection.
      first_ordinary_source = enqueue_ordinary.(1)

      assert {:ok, %{"conversation_id" => router_cid}} =
               SalixIM.RouterConversationProjection.get_group_router_conversation(group_id)

      %{rows: [[raw_ordinary_payload]]} =
        Repo.query!(
          "SELECT payload FROM salix_conversation_messages WHERE group_id = $1 AND conversation_id = $2 ORDER BY seq DESC LIMIT 1",
          [group_id, router_cid]
        )

      ordinary_template = :erlang.binary_to_term(raw_ordinary_payload, [:safe])
      assert ordinary_template["source_message_id"] == first_ordinary_source
      router_scope = SalixIM.ConversationPGStore.new(group_id, router_cid)

      interior_ordinary_facts =
        for index <- 2..63 do
          source_id = "ordinary-router-input-#{index}"
          message_id = Ids.new_message_id()

          updated_content =
            case ordinary_template["content"] do
              blocks when is_list(blocks) ->
                Enum.map(blocks, fn
                  %{"type" => "text", "text" => text} = block when is_binary(text) ->
                    Map.put(
                      block,
                      "text",
                      String.replace(text, "ordinary 1", "ordinary #{index}")
                    )

                  block ->
                    block
                end)

              other ->
                other
            end

          updated_agent_input =
            case ordinary_template["agent_input"] do
              %{} = input ->
                input
                |> Map.update(:content, nil, fn
                  text when is_binary(text) ->
                    String.replace(text, "ordinary 1", "ordinary #{index}")

                  other ->
                    other
                end)
                |> Map.update(:trusted_origin, nil, fn
                  %{} = origin -> Map.put(origin, "source_message_id", source_id)
                  other -> other
                end)
                |> Enum.reject(fn {_k, v} -> is_nil(v) end)
                |> Map.new()

              other ->
                other
            end

          updated_idempotency_key =
            case ordinary_template["idempotency_key"] do
              key when is_binary(key) ->
                String.replace(key, first_ordinary_source, source_id)

              other ->
                other
            end

          updated_request_identity =
            case ordinary_template["request_identity"] do
              identity when is_binary(identity) ->
                String.replace(identity, first_ordinary_source, source_id)

              other ->
                other
            end

          record =
            ordinary_template
            |> Map.put("message_id", message_id)
            |> Map.put("seq", ordinary_template["seq"] + (index - 1))
            |> Map.put("source_message_id", source_id)
            |> Map.put("content", updated_content)
            |> Map.put("agent_input", updated_agent_input)
            |> Map.put("idempotency_key", updated_idempotency_key)
            |> Map.put("request_identity", updated_request_identity)

          record =
            Map.put(
              record,
              "request_fingerprint",
              SalixIM.ConversationMessage.request_fingerprint(record)
            )

          %{record: record, revision: 1, tombstone: false, archive_first_seq: nil}
        end

      :ok = SalixIM.ConversationPGStore.import_messages!(router_scope, interior_ordinary_facts)

      Repo.query!(
        "UPDATE salix_conversations SET message_tail_seq = $3, revision = revision + 1 WHERE group_id = $1 AND conversation_id = $2",
        [group_id, router_cid, ordinary_template["seq"] + 62]
      )

      last_ordinary_source = enqueue_ordinary.(64)

      %{rows: [[raw_last_ordinary_payload]]} =
        Repo.query!(
          "SELECT payload FROM salix_conversation_messages WHERE group_id = $1 AND conversation_id = $2 ORDER BY seq DESC LIMIT 1",
          [group_id, router_cid]
        )

      last_ordinary = :erlang.binary_to_term(raw_last_ordinary_payload, [:safe])
      assert last_ordinary["source_message_id"] == last_ordinary_source

      assert last_ordinary["thread_root_message_id"] ==
               ordinary_template["thread_root_message_id"]

      ordinary_sources =
        [first_ordinary_source] ++
          Enum.map(2..63, &"ordinary-router-input-#{&1}") ++ [last_ordinary_source]

      overflow_sources =
        ordinary_sources ++
          [SalixStore.ActingPerson.source_message_id(valid_context["tool_context"])]

      assert {:error, overflow_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.send_text",
                 connect_id,
                 %{"receive_id" => "oc_other", "text" => "overflow fail closed"},
                 %{
                   "tool_context" => %{
                     "acting" =>
                       SalixStore.ActingPerson.encode(
                         {:person, SalixStore.ActingPerson.origin(valid_context["tool_context"]),
                          List.last(overflow_sources)}
                       ),
                     "source_message_ids" => overflow_sources,
                     "trusted_origins" =>
                       get_in(valid_context, ["tool_context", "trusted_origins"])
                   }
                 }
               )

      assert overflow_error =~ "meeting activation is not authorized"

      hundred_source_overflow =
        for index <- 1..100, do: "direct-router-overflow-#{index}"

      assert {:error, hundred_source_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.reply_text",
                 connect_id,
                 params,
                 %{
                   "tool_context" => %{
                     "acting" => %{
                       "kind" => "source",
                       "origin" => %{},
                       "source_message_id" => List.last(hundred_source_overflow)
                     },
                     "source_message_ids" => hundred_source_overflow
                   }
                 }
               )

      assert hundred_source_error =~ "meeting activation is not authorized"
      # Includes the additional unbound-continuation call through ImRouter and
      # the reply of the turn that carried the meetings as context only.
      assert length(MockProviderRuntime.requests(:feishu_reply)) == 8

      assert {:ok, _conversation} =
               SalixIM.RouterConversationProjection.get_group_router_conversation(group_id)
    end

    test "activation-bound internal messages cannot escape through provider participants",
         %{
           tenant: tenant,
           agent_id: agent_id,
           group_id: group_id,
           feishu_connect_id: feishu_connect_id
         } do
      slack_connect_id = "sl-activation-outbox"

      seed_connect(group_id, slack_connect_id, "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T-activation-outbox",
        "bot_token" => "xoxb-activation-outbox",
        "oauth_completed_at" => 1,
        "status" => "connected"
      })

      assert {:ok, feishu_connect} =
               SalixIM.ProviderConnects.find_active_im_connect_by_id(feishu_connect_id)

      assert {:ok, signing_key} =
               SalixIM.Provider.Feishu.API.resource_ref_signing_key(feishu_connect)

      target = %{
        "message_id" => "om_activation_outbox_root",
        "chat_id" => "oc_activation_outbox",
        "chat_type" => "group",
        "thread_id" => "omt_activation_outbox",
        "reply_in_thread" => true
      }

      assert {:ok, activation_ref} =
               SalixIM.Provider.Feishu.MeetingActivationRef.encode(
                 SalixIM.Provider.Feishu.MeetingActivationAuthorization.ref_scope(
                   group_id,
                   feishu_connect_id
                 ),
                 signing_key,
                 %{
                   "meeting_id" => "mtg_activation_outbox",
                   "expires_at" => @valid_meeting_activation_expires_at,
                   "target" => target,
                   "allowed_mentions" => []
                 }
               )

      source_id = "meeting-activation:mtg_activation_outbox"

      assert {:ok, :queued} =
               SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
                 group_id,
                 "meeting activation",
                 Map.merge(target, %{
                   "provider" => "feishu",
                   "connect_id" => feishu_connect_id,
                   "meeting_activation_ref" => activation_ref
                 }),
                 source_id
               )

      activation_message = router_session_message!(group_id, agent_id, source_id)
      activation_origin = activation_message.trusted_origin

      activation_context = %{
        "tool_context" => %{
          "acting" => SalixStore.ActingPerson.encode({:person, activation_origin, source_id}),
          "source_message_ids" => [source_id],
          "trusted_origins" => [activation_origin]
        }
      }

      assert {:ok, %{"meeting_activation_refs" => inherited_refs}} =
               SalixIM.Provider.Feishu.MeetingActivationAuthorization.provenance_for_tool_context(
                 group_id,
                 activation_context["tool_context"]
               )

      escape_conversation_id = Ids.new_conversation_id()
      escape_agent_participant_id = Ids.new_participant_id()
      escape_feishu_participant_id = Ids.new_participant_id()
      escape_slack_participant_id = Ids.new_participant_id()

      escape_conversation =
        seed_group_conversation(group_id, agent_id, %{
          "conversation_id" => escape_conversation_id,
          "kind" => "agent_task",
          "title" => "Provider outbox escape target",
          "participants" => [
            agent_participant(
              escape_conversation_id,
              agent_id,
              escape_agent_participant_id,
              "ses1_1100000000000000201"
            ),
            %{
              "participant_id" => escape_feishu_participant_id,
              "actor_type" => "provider",
              "provider" => "feishu",
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"},
              "payload" => %{
                "connect_id" => feishu_connect_id,
                "chat_id" => "oc_escape_target",
                "chat_type" => "group",
                "root_message_id" => "om_escape_target",
                "message_thread_id" => "omt_escape_target",
                "mentions" => %{"mode" => "all"}
              }
            },
            %{
              "participant_id" => escape_slack_participant_id,
              "actor_type" => "provider",
              "provider" => "slack",
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"},
              "payload" => %{
                "connect_id" => slack_connect_id,
                "workspace_id" => "T-activation-outbox",
                "channel_id" => "C-escape-target",
                "thread_ts" => "1784610905.655859"
              }
            }
          ]
        })

      assert {:ok, %{"participants" => escape_participants}} =
               Conversations.list_group_conversation_participants(
                 group_id,
                 escape_conversation["conversation_id"]
               )

      escape_feishu_participant_id =
        Enum.find(escape_participants, &(&1["provider"] == "feishu"))["participant_id"]

      escape_slack_participant_id =
        Enum.find(escape_participants, &(&1["provider"] == "slack"))["participant_id"]

      assert {:ok, %{"message_id" => bound_message_id}} =
               call(
                 agent_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{
                   "conversation_id" => escape_conversation["conversation_id"],
                   "request_id" => "activation-provider-outbox-bound",
                   "content" => [%{"type" => "text", "text" => "bound coordination"}]
                 },
                 activation_context
               )

      assert {:ok, escape_messages} =
               Conversations.list_group_conversation_messages(
                 group_id,
                 escape_conversation["conversation_id"],
                 limit: 20
               )

      bound_message = Enum.find(escape_messages, &(&1["message_id"] == bound_message_id))
      assert bound_message["metadata"]["meeting_activation_refs"] == inherited_refs

      for participant_id <- [escape_feishu_participant_id, escape_slack_participant_id] do
        assert eventually(fn ->
                 case Conversations.get_group_conversation_participant(
                        group_id,
                        escape_conversation["conversation_id"],
                        participant_id
                      ) do
                   {:ok, participant} ->
                     participant["delivery_cursor_seq"] >= bound_message["seq"]

                   _ ->
                     false
                 end
               end)
      end

      assert MockProviderRuntime.requests(:feishu_reply) == []
      assert MockSlack.requests("chat.postMessage") == []

      assert {:ok, %{"message_id" => ordinary_message_id}} =
               call(
                 agent_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{
                   "conversation_id" => escape_conversation["conversation_id"],
                   "request_id" => "activation-provider-outbox-ordinary",
                   "content" => [%{"type" => "text", "text" => "ordinary visible result"}]
                 }
               )

      assert eventually(fn -> length(MockProviderRuntime.requests(:feishu_reply)) == 1 end)
      assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 1 end)

      [ordinary_feishu_request] = MockProviderRuntime.requests(:feishu_reply)
      assert ordinary_feishu_request.message_id == "om_escape_target"

      assert ordinary_feishu_request.params["msg_type"] == "post"

      assert [
               [%{"tag" => "at", "user_id" => "all"}],
               [%{"tag" => "md", "text" => "ordinary visible result"}]
             ] =
               ordinary_feishu_request.params["content"]
               |> Jason.decode!()
               |> get_in(["zh_cn", "content"])

      [ordinary_slack_request] = MockSlack.requests("chat.postMessage")
      assert ordinary_slack_request.params["channel"] == "C-escape-target"
      assert ordinary_slack_request.params["thread_ts"] == "1784610905.655859"
      assert ordinary_slack_request.params["text"] == "ordinary visible result"

      assert {:ok, escape_messages} =
               Conversations.list_group_conversation_messages(
                 group_id,
                 escape_conversation["conversation_id"],
                 limit: 20
               )

      ordinary_message = Enum.find(escape_messages, &(&1["message_id"] == ordinary_message_id))
      refute Map.has_key?(ordinary_message["metadata"] || %{}, "meeting_activation_refs")

      protected_conversation =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Protected activation task",
          "source_refs" => %{
            "meeting_activation_refs" => inherited_refs,
            "parent_conversation_id" => escape_conversation["conversation_id"]
          },
          "participants" => [
            agent_participant(
              Ids.new_conversation_id(),
              agent_id,
              Ids.new_participant_id(),
              "ses1_1100000000000000202"
            )
          ]
        })

      assert {:error,
              "im_api.internal.send_message accepts only conversation_id, content, request_id, delivery_filter, mentions, reply_to_message_id, source_message_id, task_message_text"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => protected_conversation["conversation_id"],
                 "request_id" => "ordinary-clear-protected-refs",
                 "content" => [%{"type" => "text", "text" => "clear protected refs"}],
                 "conversation_update" => %{"source_refs" => %{}}
               })

      assert {:error, {:bad_request, "meeting_activation_refs are product-owned"}} =
               ConversationServer.update_group_conversation(
                 group_id,
                 protected_conversation["conversation_id"],
                 %{"source_refs" => %{}}
               )

      assert {:ok, protected_after_clear} =
               Conversations.get_group_conversation(
                 group_id,
                 protected_conversation["conversation_id"]
               )

      assert protected_after_clear["source_refs"]["meeting_activation_refs"] == inherited_refs

      assert {:ok, %{"message_id" => protected_message_id}} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => protected_conversation["conversation_id"],
                 "request_id" => "ordinary-message-to-protected-task",
                 "content" => [%{"type" => "text", "text" => "protected result"}]
               })

      assert {:ok, protected_messages} =
               Conversations.list_group_conversation_messages(
                 group_id,
                 protected_conversation["conversation_id"],
                 limit: 20
               )

      protected_message =
        Enum.find(protected_messages, &(&1["message_id"] == protected_message_id))

      assert protected_message["metadata"]["meeting_activation_refs"] == inherited_refs

      protected_source =
        "groupconv:#{protected_conversation["conversation_id"]}:#{protected_message_id}:#{Ids.new_participant_id()}"

      assert {:error, protected_error} =
               call(
                 agent_id,
                 "feishu",
                 "feishu.send_text",
                 feishu_connect_id,
                 %{
                   "receive_id" => "oc_other",
                   "text" => "escaped protected result",
                   "mention_all" => true
                 },
                 %{
                   "tool_context" => %{
                     "acting" => %{
                       "kind" => "source",
                       "origin" => %{},
                       "source_message_id" => protected_source
                     },
                     "source_message_ids" => [protected_source]
                   }
                 }
               )

      assert protected_error =~ "meeting activation is not authorized"

      assert {:ok, _conversation} =
               SalixIM.RouterConversationProjection.get_group_router_conversation(group_id)
    end

    test "ambiguous Feishu provider outcome becomes unknown and is not retried",
         %{
           agent_id: agent_id,
           group_id: group_id,
           feishu_connect_id: connect_id
         } do
      conversation_id = Ids.new_conversation_id()
      message_id = Ids.new_message_id()
      participant_id = Ids.new_participant_id()

      seed_group_conversation(group_id, agent_id, %{"conversation_id" => conversation_id})

      {participant_id, message_id} =
        put_delivery!(group_id, conversation_id, participant_id, %{
          "delivery_id" => "#{group_id}:#{conversation_id}:#{message_id}:#{participant_id}",
          "status" => "pending",
          "agent_group_id" => group_id,
          "conversation_id" => conversation_id,
          "message_id" => message_id,
          "participant_id" => participant_id,
          "participant_actor_type" => "provider",
          "participant_provider" => "feishu",
          "participant_payload" => %{
            "connect_id" => connect_id,
            "chat_id" => "oc_unknown",
            "root_message_id" => "om_unknown_root"
          },
          "operation_ref" => "calendar-notify-unknown",
          "message_content" => [%{"type" => "text", "text" => "Meeting starts now"}],
          "message_created_at" => SystemsClock.system_time(:millisecond)
        })

      MockProviderRuntime.feishu_reply_response(503, %{"message" => "upstream timeout"})

      diagnostic =
        wake_delivery_and_wait!(
          group_id,
          conversation_id,
          participant_id,
          message_id,
          "unknown"
        )

      assert diagnostic["delivery"]["last_error"] =~ "write outcome unknown"
      assert length(MockProviderRuntime.requests(:feishu_reply)) == 1

      assert :ok =
               ConversationServer.wake_participant(group_id, conversation_id, participant_id)

      assert length(MockProviderRuntime.requests(:feishu_reply)) == 1
    end

    test "Router-owned Feishu Task card replies once and follows the Task lifecycle", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      feishu_connect_id: connect_id
    } do
      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Build the launch report")

      MockProviderRuntime.feishu_messages([
        %{"message_id" => "om_source", "chat_id" => "oc_task", "msg_type" => "text"}
      ])

      MockProviderRuntime.feishu_reply_response(200, %{
        "code" => 0,
        "msg" => "ok",
        "data" => %{"message_id" => "om_card", "chat_id" => "oc_task"}
      })

      params = %{
        "conversation_id" => conversation_id,
        "chat_id" => "oc_task",
        "message_id" => "om_source"
      }

      assert {:ok, %{"delivery_status" => "queued", "task_id" => task_id}} =
               call(router_id, "feishu", "feishu.post_task_card", connect_id, params)

      assert eventually(fn -> length(MockProviderRuntime.requests(:feishu_reply)) == 1 end)
      [reply] = MockProviderRuntime.requests(:feishu_reply)
      initial = Jason.decode!(reply.params["content"])

      assert reply.message_id == "om_source"
      assert reply.params["msg_type"] == "interactive"
      assert reply.params["reply_in_thread"] == true
      assert "ctc_" <> _ = reply.params["uuid"]
      assert initial["config"]["update_multi"] == true
      assert get_in(initial, ["header", "title", "content"]) == "Build the launch report"
      assert feishu_card_status(initial) == "Work in progress"
      assert feishu_card_text(initial) == ["Model: Comma"]

      assert eventually(fn ->
               feishu_task_card_participant!(group_id, conversation_id)["payload"][
                 "card_message_id"
               ] == "om_card"
             end)

      assert {:ok, %{"delivery_status" => "exists", "task_id" => ^task_id}} =
               call(router_id, "feishu", "feishu.post_task_card", connect_id, params)

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{
                   "content" => "Drafted **the data** section. <at id=all></at>",
                   "client_request_id" => "feishu-task-card-progress"
                 }
               )

      assert {:ok, %{"status" => "ready_for_review"}} =
               ConversationServer.update_group_conversation(group_id, conversation_id, %{
                 "status" => "ready_for_review"
               })

      assert eventually(fn ->
               case List.last(MockProviderRuntime.requests(:feishu_patch_card)) do
                 %{params: params} ->
                   card = Jason.decode!(params["content"])

                   feishu_card_status(card) == "Ready for review" and
                     get_in(card, ["header", "template"]) == "green" and
                     feishu_card_text(card) == ["Model: Comma"]

                 _ ->
                   false
               end
             end)

      assert length(MockProviderRuntime.requests(:feishu_reply)) == 1

      refute Enum.any?(
               MockProviderRuntime.requests(:feishu_patch_card),
               &(&1.message_id != "om_card")
             )
    end

    test "Feishu Tasks that answer one chat thread share one rollup Task card", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      feishu_connect_id: connect_id
    } do
      refs = %{
        "task_reply_source" => %{
          "provider" => "feishu",
          "connect_id" => connect_id,
          "chat_id" => "oc_task",
          "message_id" => "om_source",
          "source_message_id" => "im_provider:feishu:om_source"
        }
      }

      MockProviderRuntime.feishu_messages([
        %{"message_id" => "om_source", "chat_id" => "oc_task", "msg_type" => "text"}
      ])

      MockProviderRuntime.feishu_reply_response(200, %{
        "code" => 0,
        "msg" => "ok",
        "data" => %{"message_id" => "om_card", "chat_id" => "oc_task"}
      })

      post = fn conversation_id ->
        call(router_id, "feishu", "feishu.post_task_card", connect_id, %{
          "conversation_id" => conversation_id,
          "chat_id" => "oc_task",
          "message_id" => "om_source"
        })
      end

      rollup_card? = fn title, status, text ->
        case List.last(MockProviderRuntime.requests(:feishu_patch_card)) do
          %{message_id: "om_card", params: params} ->
            card = Jason.decode!(params["content"])

            get_in(card, ["header", "title", "content"]) == title and
              feishu_card_status(card) == status and feishu_card_text(card) == [text]

          _none ->
            false
        end
      end

      {first, _worker} =
        create_slack_task!(tenant, group_id, router_id, "Research the fix", source_refs: refs)

      assert {:ok, %{"delivery_status" => "queued"} = first_card} = post.(first)
      refute Map.has_key?(first_card, "rollup_conversation_id")

      assert eventually(fn ->
               feishu_task_card_participant!(group_id, first)["payload"]["card_message_id"] ==
                 "om_card"
             end)

      [reply] = MockProviderRuntime.requests(:feishu_reply)
      initial = Jason.decode!(reply.params["content"])
      assert get_in(initial, ["header", "title", "content"]) == "Research the fix"
      assert feishu_card_text(initial) == ["Model: Comma"]

      {second, second_worker} =
        create_slack_task!(tenant, group_id, router_id, "Fix the parser", source_refs: refs)

      assert {:ok, %{"rollup_conversation_id" => ^first}} = post.(second)

      assert eventually(fn ->
               rollup_card?.(
                 "2 parallel tasks (0/2 done)",
                 "Work in progress",
                 "- **Work in progress** · Research the fix\n- **Work in progress** · Fix the parser"
               )
             end)

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 second,
                 second_worker,
                 %{
                   "content" => "Opened https://github.com/AFK-surf/Cue/pull/9001 for review.",
                   "client_request_id" => "feishu-rollup-pr"
                 }
               )

      assert {:ok, %{"status" => "ready_for_review"}} =
               ConversationServer.update_group_conversation(group_id, second, %{
                 "status" => "ready_for_review"
               })

      assert eventually(fn ->
               rollup_card?.(
                 "2 parallel tasks (1/2 done)",
                 "Work in progress",
                 "- **Work in progress** · Research the fix\n" <>
                   "- **Ready for review** · Fix the parser — https://github.com/AFK-surf/Cue/pull/9001"
               )
             end)

      assert length(MockProviderRuntime.requests(:feishu_reply)) == 1

      refute Enum.any?(
               MockProviderRuntime.requests(:feishu_patch_card),
               &(&1.message_id != "om_card")
             )
    end

    test "an ambiguous Feishu Task-card post replays its uuid and never posts a second card",
         %{
           tenant: tenant,
           group_id: group_id,
           agent_id: router_id,
           feishu_connect_id: connect_id
         } do
      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Settle an ambiguous card post")

      MockProviderRuntime.feishu_messages([
        %{"message_id" => "om_source", "chat_id" => "oc_task"}
      ])

      {:ok, replies} = Agent.start_link(fn -> 0 end)

      MockProviderRuntime.feishu_reply_responder(fn _request ->
        case Agent.get_and_update(replies, &{&1 + 1, &1 + 1}) do
          1 ->
            {503, %{"message" => "upstream timeout"}}

          _ ->
            {200,
             %{
               "code" => 0,
               "msg" => "ok",
               "data" => %{"message_id" => "om_card", "chat_id" => "oc_task"}
             }}
        end
      end)

      assert {:ok, %{"delivery_status" => "queued"}} =
               call(router_id, "feishu", "feishu.post_task_card", connect_id, %{
                 "conversation_id" => conversation_id,
                 "chat_id" => "oc_task",
                 "message_id" => "om_source"
               })

      assert eventually(fn ->
               feishu_task_card_participant!(group_id, conversation_id)["payload"][
                 "card_message_id"
               ] == "om_card"
             end)

      [first, replay] = MockProviderRuntime.requests(:feishu_reply)
      assert first.params["uuid"] == replay.params["uuid"]

      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{"content" => "Progress after replay.", "client_request_id" => "replayed-card"}
               )

      assert {:ok, %{"status" => "ready_for_review"}} =
               ConversationServer.update_group_conversation(group_id, conversation_id, %{
                 "status" => "ready_for_review"
               })

      assert eventually(fn ->
               Enum.any?(MockProviderRuntime.requests(:feishu_patch_card), fn request ->
                 request.message_id == "om_card" and
                   feishu_card_status(Jason.decode!(request.params["content"])) ==
                     "Ready for review"
               end)
             end)

      assert length(MockProviderRuntime.requests(:feishu_reply)) == 2
    end

    test "Feishu Task-card publication rejects a message outside the named chat", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: router_id,
      feishu_connect_id: connect_id
    } do
      {conversation_id, _worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Reject a foreign source")

      MockProviderRuntime.feishu_messages([
        %{"message_id" => "om_elsewhere", "chat_id" => "oc_private"}
      ])

      assert {:error, "message_id does not belong to chat_id"} =
               call(router_id, "feishu", "feishu.post_task_card", connect_id, %{
                 "conversation_id" => conversation_id,
                 "chat_id" => "oc_public",
                 "message_id" => "om_elsewhere"
               })

      assert {:ok, %{"participants" => participants}} =
               Conversations.list_group_conversation_participants(group_id, conversation_id)

      refute Enum.any?(participants, &(&1["provider"] == "feishu"))
      assert MockProviderRuntime.requests(:feishu_reply) == []
    end

    test "Router reassignment immediately revokes the old Router's Feishu connect",
         %{
           tenant: tenant,
           group_id: group_id,
           agent_id: old_router_id,
           feishu_connect_id: connect_id
         } do
      {:ok, new_router} =
        create_control_agent(
          %{"name" => "New Router", "group_id" => group_id, "role" => "router"},
          tenant
        )

      {:ok, _group} =
        SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
          Map.put(group, "router_agent_id", new_router["agent_id"])
        end)

      assert {:error, "connect not found"} =
               call(old_router_id, "feishu", "feishu.get_chat_history", connect_id, %{
                 "chat_id" => "oc_revoked"
               })

      assert {:ok, %{"messages" => []}} =
               call(new_router["agent_id"], "feishu", "feishu.get_chat_history", connect_id, %{
                 "chat_id" => "oc_current"
               })

      [request] = MockProviderRuntime.requests(:feishu_list_messages)
      assert request.query["container_id"] == "oc_current"
    end

    test "does not read arbitrary host paths", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      seed_agent_vfs(agent_id, %{})
      host_path = host_file!("HOST-SECRET-FEISHU")

      assert {:error, message} =
               call(agent_id, "feishu", "feishu.send_file", connect_id, %{
                 "receive_id" => "oc_1",
                 "path" => host_path
               })

      assert message =~ "file not found in agent VFS"
      assert MockProviderRuntime.requests(:feishu_validate) == []
      assert MockProviderRuntime.requests(:feishu_image_upload) == []
      assert MockProviderRuntime.requests(:feishu_file_upload) == []
      assert MockProviderRuntime.requests(:feishu_message) == []
    end

    test "feishu.send_message sends text and a workspace file to a chat or one person", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      seed_agent_vfs(agent_id, %{"/attachments/pic.png" => @png})

      assert {:ok, %{"chat_id" => "oc_1", "message" => %{"message_id" => "om_sent"}} = sent} =
               call(agent_id, "feishu", "feishu.send_message", connect_id, %{
                 "chat_id" => "oc_1",
                 "text" => "**Done**",
                 "path" => "/attachments/pic.png"
               })

      assert %{"message_id" => "om_sent"} = sent["file_message"]
      [text, image] = MockProviderRuntime.requests(:feishu_message)
      assert text.query["receive_id_type"] == "chat_id"
      assert text.params["receive_id"] == "oc_1"
      assert text.params["msg_type"] == "post"
      assert image.params["msg_type"] == "image"
      assert Jason.decode!(image.params["content"]) == %{"image_key" => "image-key-1"}

      assert {:ok, %{"user_id" => "ou_bob", "user_id_type" => "open_id"}} =
               call(agent_id, "feishu", "feishu.send_message", connect_id, %{
                 "user_id" => "ou_bob",
                 "text" => "hi"
               })

      [_text, _image, direct] = MockProviderRuntime.requests(:feishu_message)
      assert direct.query["receive_id_type"] == "open_id"
      assert direct.params["receive_id"] == "ou_bob"
    end

    # A CMFT machine's call carries no Feishu source, and the Router may ask
    # for a thread: a private chat still gets none, so the answer stays in the
    # chat after the progress card.
    test "feishu.send_message replies in a private chat without a thread", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      MockProviderRuntime.feishu_messages([
        %{"message_id" => "om_dm", "chat_id" => "oc_p2p_dm", "msg_type" => "text"}
      ])

      MockProviderRuntime.feishu_reply_response(200, %{
        "code" => 0,
        "msg" => "ok",
        "data" => %{"message_id" => "om_answer", "chat_id" => "oc_p2p_dm"}
      })

      assert {:ok, _sent} =
               call(agent_id, "feishu", "feishu.send_message", connect_id, %{
                 "chat_id" => "oc_p2p_dm",
                 "reply_to" => "om_dm",
                 "reply_in_thread" => true,
                 "text" => "Sunny."
               })

      assert [%{message_id: "om_dm", params: %{"reply_in_thread" => false}}] =
               MockProviderRuntime.requests(:feishu_reply)
    end

    test "feishu.send_message names a chat or a person, and needs something to send", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      for {params, reason} <- [
            {%{"text" => "hi"}, "chat_id is required outside a Feishu source"},
            {%{"chat_id" => "oc_1", "user_id" => "ou_bob", "text" => "hi"}, "not both"},
            {%{"user_id" => "ou_bob", "reply_to" => "om_1", "text" => "hi"},
             "reply_to is not allowed"},
            {%{"chat_id" => "oc_1"}, "text or path is required"}
          ] do
        assert {:error, error} =
                 call(agent_id, "feishu", "feishu.send_message", connect_id, params)

        assert error =~ reason
      end

      assert MockProviderRuntime.requests(:feishu_message) == []
    end

    test "feishu.forward_message copies a message to the chat or person it names", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      assert {:ok, %{"user_id" => "ou_bob", "chat_id" => "oc_dm"}} =
               call(agent_id, "feishu", "feishu.forward_message", connect_id, %{
                 "message_id" => "om_file",
                 "user_id" => "ou_bob"
               })

      assert [forward] = MockProviderRuntime.requests(:feishu_forward)
      assert forward.message_id == "om_file"
      assert forward.query["receive_id_type"] == "open_id"
      assert forward.params == %{"receive_id" => "ou_bob"}

      assert {:error, error} =
               call(agent_id, "feishu", "feishu.forward_message", connect_id, %{
                 "message_id" => "om_file"
               })

      assert error =~ "chat_id or user_id is required"
    end

    test "feishu.create_chat and feishu.add_chat_members take open_ids, never names", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      assert {:ok, %{"chat_id" => "oc_created"}} =
               call(agent_id, "feishu", "feishu.create_chat", connect_id, %{
                 "name" => "Launch",
                 "user_ids" => ["ou_ann", "ou_bob", "ou_ann"]
               })

      assert [create] = MockProviderRuntime.requests(:feishu_create_chat)
      assert create.query["user_id_type"] == "open_id"

      assert create.params == %{
               "name" => "Launch",
               "user_id_list" => ["ou_ann", "ou_bob"],
               "chat_mode" => "group",
               "chat_type" => "private"
             }

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.add_chat_members", connect_id, %{
                 "chat_id" => "oc_created",
                 "user_ids" => ["ou_cat"]
               })

      assert [add] = MockProviderRuntime.requests(:feishu_add_members)
      assert add.chat_id == "oc_created"
      assert add.query["succeed_type"] == "2"
      assert add.params == %{"id_list" => ["ou_cat"]}

      assert {:error, error} =
               call(agent_id, "feishu", "feishu.add_chat_members", connect_id, %{
                 "chat_id" => "oc_created",
                 "user_ids" => ["Cat"]
               })

      assert error =~ "open_ids"
      assert [_one] = MockProviderRuntime.requests(:feishu_add_members)
    end

    test "feishu.search_chats finds a public group the bot then joins", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      assert {:ok, %{"chats" => [%{"chat_id" => "oc_public"} = chat], "total" => 1}} =
               call(agent_id, "feishu", "feishu.search_chats", connect_id, %{
                 "query" => "Launch",
                 "search_types" => ["public_not_joined"]
               })

      refute Map.has_key?(chat, "display_info")

      assert [search] = MockProviderRuntime.requests(:feishu_search_chats)
      assert search.query["page_size"] == "50"

      assert search.params == %{
               "query" => "Launch",
               "filter" => %{"search_types" => ["public_not_joined"]}
             }

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.join_chat", connect_id, %{
                 "chat_id" => "oc_public"
               })

      assert [%{chat_id: "oc_public"}] = MockProviderRuntime.requests(:feishu_join_chat)
    end

    test "feishu.join_chat names its group and keeps a join verification refusal", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      assert {:error, _} = call(agent_id, "feishu", "feishu.join_chat", connect_id, %{})
      assert [] = MockProviderRuntime.requests(:feishu_join_chat)

      assert {:error, reason} =
               call(agent_id, "feishu", "feishu.join_chat", connect_id, %{
                 "chat_id" => "oc_verified"
               })

      assert reason =~ "232075"

      assert {:error, _} =
               call(agent_id, "feishu", "feishu.search_chats", connect_id, %{
                 "search_types" => ["everything"]
               })

      assert [] = MockProviderRuntime.requests(:feishu_search_chats)
    end

    test "send_image uploads bytes through image endpoint and sends returned image key", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      seed_agent_vfs(agent_id, %{"/attachments/pic.png" => @png})

      assert {:ok, %{"message_id" => "om_sent"}} =
               call(agent_id, "feishu", "feishu.send_image", connect_id, %{
                 "receive_id" => "oc_1",
                 "path" => "/attachments/pic.png"
               })

      [upload] = MockProviderRuntime.requests(:feishu_image_upload)
      assert upload.auth == "Bearer tenant-token-cli_media"
      assert upload.raw =~ "vfs-image-bytes"
      assert upload.raw =~ ~s(filename="pic.png")
      assert upload.raw =~ ~s(name="image_type")
      assert upload.raw =~ "message"
      assert MockProviderRuntime.requests(:feishu_file_upload) == []

      [message] = MockProviderRuntime.requests(:feishu_message)
      assert message.query["receive_id_type"] == "chat_id"
      assert message.params["receive_id"] == "oc_1"
      assert message.params["msg_type"] == "image"
      assert Jason.decode!(message.params["content"]) == %{"image_key" => "image-key-1"}
    end

    test "explicit text keeps the text as written; an unlisted at-tag sends nothing", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      params = %{
        "receive_id" => "oc_1",
        "text" => ~s(Owner: <at user_id="ou_alice">Alice</at> & `session:<key>`),
        "format" => "text",
        "mentions" => [%{"user_id" => "ou_alice", "name" => "Alice"}],
        "mention_all" => false
      }

      for {tag, id} <- [
            {~s(<at user_id="all">all</at>), "all"},
            {~s(<AT user_id="ou_eve">Eve</AT>), "ou_eve"}
          ] do
        assert {:error, error} =
                 call(agent_id, "feishu", "feishu.send_text", connect_id, %{
                   params
                   | "text" => params["text"] <> " " <> tag
                 })

        assert error =~ id
      end

      assert MockProviderRuntime.requests(:feishu_message) == []

      assert {:ok, %{"message_id" => "om_sent"}} =
               call(agent_id, "feishu", "feishu.send_text", connect_id, params)

      [message] = MockProviderRuntime.requests(:feishu_message)
      text = message.params["content"] |> Jason.decode!() |> Map.fetch!("text")
      assert text == ~s(Owner: <at user_id="ou_alice">Alice</at> & `session:<key>`)
    end

    test "structured_mentions is refused and nothing is sent", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      assert {:error, "structured_mentions is not a send parameter" <> _} =
               call(agent_id, "feishu", "feishu.reply_text", connect_id, %{
                 "message_id" => "om_source",
                 "text" => "Please look.",
                 "structured_mentions" => [%{"id" => "ou_alice", "name" => "Alice"}]
               })

      assert MockProviderRuntime.requests(:feishu_reply) == []
    end

    test "a reply returns the message without its stored body", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      # Feishu stores a post as a plain text copy and the Markdown source; the
      # pair read like the message shown twice and the model went to plain text.
      MockProviderRuntime.feishu_reply_response(200, %{
        "code" => 0,
        "msg" => "ok",
        "data" => %{
          "message_id" => "om_reply",
          "msg_type" => "post",
          "body" => %{"content" => ~s({"content":[],"content_v2":[]})}
        }
      })

      assert {:ok, %{"message_id" => "om_reply"} = message} =
               call(agent_id, "feishu", "feishu.reply_text", connect_id, %{
                 "message_id" => "om_source",
                 "text" => "**Done.**"
               })

      refute Map.has_key?(message, "body")
    end

    test "chat history is one Slack-like page and one resource streams to VFS", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      file_message = %{
        "message_id" => "om_budget",
        "chat_id" => "oc_1",
        "msg_type" => "file",
        "create_time" => "1784000000",
        "sender" => %{"id" => "ou_sender", "sender_type" => "user"},
        "body" => %{
          "content" => Jason.encode!(%{"file_key" => "file-budget", "file_name" => "预算表.xlsx"})
        }
      }

      MockProviderRuntime.feishu_messages([file_message])

      MockProviderRuntime.feishu_message_responder(fn _query ->
        %{
          "items" => [file_message],
          "has_more" => true,
          "page_token" => "next-feishu-page"
        }
      end)

      MockProviderRuntime.feishu_resource("application/vnd.ms-excel", "BUDGET-BYTES")

      assert {:ok, page} =
               call(agent_id, "feishu", "feishu.get_chat_history", connect_id, %{
                 "chat_id" => "oc_1",
                 "page_size" => 500,
                 "start_time" => "1784000000"
               })

      assert page["has_more"]
      assert page["next_page_token"] == "next-feishu-page"

      assert [
               %{
                 "message_id" => "om_budget",
                 "attachments" => [attachment]
               }
             ] = page["messages"]

      assert attachment["file_key"] == "file-budget"
      assert attachment["resource_type"] == "file"
      assert attachment["file_name"] == "预算表.xlsx"
      assert String.starts_with?(attachment["resource_ref"], "fr2.")

      [history_request] = MockProviderRuntime.requests(:feishu_list_messages)

      assert history_request.query["container_id_type"] == "chat"
      assert history_request.query["container_id"] == "oc_1"
      assert history_request.query["page_size"] == "50"
      assert history_request.query["start_time"] == "1784000000"
      assert history_request.query["with_sender_name"] == "true"
      assert history_request.query["card_msg_content_type"] == "raw_card_content"
      assert history_request.query["only_thread_root_messages"] == "true"

      assert {:ok, files_page} =
               call(agent_id, "feishu", "feishu.list_chat_files", connect_id, %{
                 "chat_id" => "oc_1"
               })

      assert files_page["messages_scanned"] == 1

      files_requests = MockProviderRuntime.requests(:feishu_list_messages)
      files_request = Enum.at(files_requests, 1)
      assert files_request.query["page_size"] == "50"
      assert files_request.query["only_thread_root_messages"] == "true"

      assert [
               %{
                 "message_id" => "om_budget",
                 "file_key" => "file-budget",
                 "resource_ref" => resource_ref
               }
             ] = files_page["files"]

      assert resource_ref == attachment["resource_ref"]

      assert {:ok, staged} =
               call(agent_id, "feishu", "feishu.fetch_message_resource", connect_id, %{
                 "resource_ref" => resource_ref
               })

      assert staged["file_name"] == "预算表.xlsx"
      assert staged["mime_type"] == "application/vnd.ms-excel"
      assert staged["size"] == byte_size("BUDGET-BYTES")
      assert String.starts_with?(staged["vfs_path"], "/feishu/files/")

      assert {:ok, %{data: "BUDGET-BYTES"}} =
               SalixIM.Ports.AgentWorkspace.read_upload(agent_id, staged["vfs_path"])

      [resource_request] = MockProviderRuntime.requests(:feishu_message_resource)
      assert resource_request.message_id == "om_budget"
      assert resource_request.file_key == "file-budget"
      assert resource_request.query["type"] == "file"
    end

    test "a Feishu resource ref listed by one connect is rejected by another before IO", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      other_connect_id = "fs-media-other"

      seed_connect(group_id, other_connect_id, "feishu", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "app_id" => "cli_media"
      })

      file_message = %{
        "message_id" => "om_connect_bound",
        "chat_id" => "oc_1",
        "msg_type" => "file",
        "body" => %{
          "content" =>
            Jason.encode!(%{
              "file_key" => "file-connect-bound",
              "file_name" => "connect-bound.txt"
            })
        }
      }

      MockProviderRuntime.feishu_message_responder(fn _query ->
        %{"items" => [file_message], "has_more" => false, "page_token" => ""}
      end)

      assert {:ok, %{"files" => [%{"resource_ref" => resource_ref}]}} =
               call(agent_id, "feishu", "feishu.list_chat_files", connect_id, %{
                 "chat_id" => "oc_1"
               })

      assert {:error, reason} =
               call(agent_id, "feishu", "feishu.fetch_message_resource", other_connect_id, %{
                 "resource_ref" => resource_ref
               })

      assert reason =~ "invalid Feishu resource_ref"
      assert MockProviderRuntime.requests(:feishu_get_message) == []
      assert MockProviderRuntime.requests(:feishu_message_resource) == []
    end

    test "group-member and directory tools stay explicit and paginated", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      assert {:ok, %{"members" => [%{"member_id" => "ou_alice"}]}} =
               call(agent_id, "feishu", "feishu.list_chat_members", connect_id, %{
                 "chat_id" => "oc_1"
               })

      assert {:ok,
              %{
                "departments" => [
                  %{"open_department_id" => "od_engineering", "name" => "Engineering"}
                ]
              }} =
               call(agent_id, "feishu", "feishu.list_departments", connect_id, %{})

      assert {:ok, %{"users" => [%{"open_id" => "ou_alice", "name" => "Alice"}]}} =
               call(agent_id, "feishu", "feishu.list_department_users", connect_id, %{
                 "department_id" => "od_engineering"
               })

      assert {:ok, %{"user" => %{"open_id" => "ou_alice", "name" => "Alice"}}} =
               call(agent_id, "feishu", "feishu.get_user", connect_id, %{
                 "user_id" => "ou_alice"
               })

      assert {:ok,
              %{
                "department_ids" => ["od_engineering"],
                "user_ids" => ["ou_explicit"],
                "group_ids" => ["ug_oncall"],
                "has_more" => true,
                "next_page_token" => "contact-scope-page-2"
              }} =
               call(agent_id, "feishu", "feishu.list_contact_scopes", connect_id, %{})

      [member_request] = MockProviderRuntime.requests(:feishu_list_chat_members)
      assert member_request.query["member_id_type"] == "open_id"

      [department_request] = MockProviderRuntime.requests(:feishu_list_departments)
      assert department_request.department_id == "0"
      assert department_request.query["fetch_child"] == "false"

      [directory_request] = MockProviderRuntime.requests(:feishu_list_department_users)
      assert directory_request.query["department_id"] == "od_engineering"
      assert directory_request.query["user_id_type"] == "open_id"

      [scope_request] = MockProviderRuntime.requests(:feishu_list_contact_scopes)
      assert scope_request.query["page_size"] == "100"
      assert scope_request.query["user_id_type"] == "open_id"
      assert scope_request.query["department_id_type"] == "open_department_id"
      assert length(MockProviderRuntime.requests(:feishu_validate)) == 1
    end

    test "a name search reads the whole Contacts data range", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      lookup = fn params ->
        call(agent_id, "feishu", "feishu.lookup_users", connect_id, params)
      end

      assert {:ok,
              %{
                "users" => [
                  %{"open_id" => "ou_explicit", "source" => "directory"},
                  %{
                    "open_id" => "ou_alice",
                    "name" => "Alice",
                    "departments" => ["Engineering"],
                    "source" => "directory"
                  }
                ],
                "directory" => %{"searched" => true, "complete" => true, "people_read" => 4},
                "confirm" => confirm
              }} = lookup.(%{"query" => "alice"})

      # Two people are named Alice: the Agent asks which one is meant.
      assert confirm =~ "2 people match"

      # Sub-departments come in one walk, and each department's direct
      # members are read, several at once.
      [department_request | _] = MockProviderRuntime.requests(:feishu_list_departments)
      assert department_request.department_id == "od_engineering"
      assert department_request.query["fetch_child"] == "true"

      assert MockProviderRuntime.requests(:feishu_list_department_users)
             |> Enum.map(& &1.query["department_id"])
             |> Enum.sort() == ~w(od_design od_engineering od_ops)

      assert {:ok, %{"users" => [_, _, _, _], "directory" => %{"complete" => true}}} =
               lookup.(%{"query" => "ali"})

      # A search that stops at limit has not read the whole data range, before
      # a root department and before a sub-department alike, and the Agent
      # confirms the person.
      for limit <- [1, 3] do
        assert {:ok, %{"users" => users, "directory" => %{"complete" => false}, "confirm" => _}} =
                 lookup.(%{"query" => "ali", "limit" => limit})

        assert length(users) == limit
      end
    end

    test "tenant token acquisition safely retries and caches the result", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      MockProviderRuntime.feishu_token_responses([
        {503, %{"code" => 50_000, "msg" => "temporary auth outage"}},
        {200,
         %{
           "code" => 0,
           "msg" => "ok",
           "expire" => 7_200,
           "tenant_access_token" => "tenant-token-after-retry"
         }}
      ])

      assert {:ok, %{"members" => [_]}} =
               call(agent_id, "feishu", "feishu.list_chat_members", connect_id, %{
                 "chat_id" => "oc_1"
               })

      assert {:ok, %{"departments" => [_]}} =
               call(agent_id, "feishu", "feishu.list_departments", connect_id, %{})

      assert length(MockProviderRuntime.requests(:feishu_validate)) == 2
    end

    test "write UUIDs are deterministic per tool call and operation", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      params = %{"receive_id" => "oc_uuid", "text" => "idempotent delivery"}

      for tool_call_id <- ["tool-same", "tool-same", "tool-different"] do
        assert {:ok, _} =
                 call(
                   agent_id,
                   "feishu",
                   "feishu.send_text",
                   connect_id,
                   params,
                   %{"tool_call_id" => tool_call_id}
                 )
      end

      [first, second, third] = MockProviderRuntime.requests(:feishu_message)
      assert first.params["uuid"] == second.params["uuid"]
      refute first.params["uuid"] == third.params["uuid"]
      assert String.starts_with?(first.params["uuid"], "bft_")

      for _ <- 1..2 do
        assert {:ok, _} =
                 call(
                   agent_id,
                   "feishu",
                   "feishu.reply_text",
                   connect_id,
                   %{"message_id" => "om_uuid", "text" => "same reply"},
                   %{"tool_call_id" => "reply-same"}
                 )
      end

      [reply_first, reply_second] = MockProviderRuntime.requests(:feishu_reply)
      assert reply_first.params["uuid"] == reply_second.params["uuid"]
      refute reply_first.params["uuid"] == first.params["uuid"]
    end

    test "bot-owned message, reaction, and Pin mutations enforce and call bounded APIs", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      MockProviderRuntime.feishu_messages([
        %{
          "message_id" => "om_bot",
          "chat_id" => "oc_1",
          "msg_type" => "text",
          "sender" => %{"id" => "cli_media", "sender_type" => "app"},
          "body" => %{"content" => Jason.encode!(%{"text" => "before"})}
        },
        %{
          "message_id" => "om_human",
          "chat_id" => "oc_1",
          "msg_type" => "text",
          "sender" => %{"id" => "ou_human", "sender_type" => "user"},
          "body" => %{"content" => Jason.encode!(%{"text" => "human"})}
        }
      ])

      assert {:error, _} =
               call(agent_id, "feishu", "feishu.update_message", connect_id, %{
                 "message_id" => "om_bot",
                 "text" => ~s(after <at user_id="all">all</at>)
               })

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.update_message", connect_id, %{
                 "message_id" => "om_bot",
                 "text" => "after"
               })

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.delete_message", connect_id, %{
                 "message_id" => "om_bot"
               })

      assert {:error, message} =
               call(agent_id, "feishu", "feishu.delete_message", connect_id, %{
                 "message_id" => "om_human"
               })

      assert message =~ "not authored by this bot"

      [update] = MockProviderRuntime.requests(:feishu_update_message)
      assert update.message_id == "om_bot"

      assert update.params["msg_type"] == "post"

      assert SalixIM.Provider.Feishu.Message.text(update.params) ==
               "after"

      assert [%{message_id: "om_bot"}] = MockProviderRuntime.requests(:feishu_delete_message)

      MockProviderRuntime.feishu_reactions([
        %{
          "reaction_id" => "reaction-bot",
          "operator" => %{"operator_type" => "app", "operator_id" => "cli_media"},
          "reaction_type" => %{"emoji_type" => "SMILE"}
        }
      ])

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.add_reaction", connect_id, %{
                 "message_id" => "om_human",
                 "emoji_type" => "SMILE"
               })

      assert {:ok, %{"reactions" => [_]}} =
               call(agent_id, "feishu", "feishu.list_reactions", connect_id, %{
                 "message_id" => "om_human",
                 "page_size" => 100
               })

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.remove_reaction", connect_id, %{
                 "message_id" => "om_human",
                 "reaction_id" => "reaction-bot"
               })

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.pin_message", connect_id, %{
                 "message_id" => "om_human"
               })

      assert {:ok, %{"pins" => [%{"message_id" => "om_pin"}]}} =
               call(agent_id, "feishu", "feishu.list_pins", connect_id, %{
                 "chat_id" => "oc_1"
               })

      assert {:ok, _} =
               call(agent_id, "feishu", "feishu.unpin_message", connect_id, %{
                 "message_id" => "om_human"
               })

      assert [%{reaction_id: "reaction-bot"}] =
               MockProviderRuntime.requests(:feishu_remove_reaction)

      assert [%{params: %{"message_id" => "om_human"}}] =
               MockProviderRuntime.requests(:feishu_pin)

      assert [%{message_id: "om_human"}] = MockProviderRuntime.requests(:feishu_unpin)
    end

    test "thread replies request Feishu thread creation and persist bot participation", %{
      agent_id: agent_id,
      feishu_connect_id: connect_id
    } do
      assert {:ok, %{"message_id" => "om_reply_sent"}} =
               call(agent_id, "feishu", "feishu.reply_text", connect_id, %{
                 "message_id" => "om_top_level",
                 "chat_id" => "oc_thread",
                 "reply_in_thread" => true,
                 "text" => "thread reply"
               })

      [request] = MockProviderRuntime.requests(:feishu_reply)
      assert request.params["reply_in_thread"] == true

      assert {:ok, connect} = SalixIM.ProviderConnects.find_active_im_connect_by_id(connect_id)

      assert SalixIM.ProviderConnects.feishu_thread_participating?(
               connect,
               "oc_thread",
               "omt_thread"
             )
    end

    test "Feishu Router leaves a thread on request; a mention still reaches it and its next reply follows the thread",
         %{tenant: tenant, group_id: group_id, agent_id: router_id} do
      SalixAgent.LLM.Mock.script([{:final, "ack"}, {:final, "ack"}, {:final, "ack"}])
      connect = seed_feishu_thread_connect(tenant, group_id, "fs-thread-leave")
      leave = %{"chat_id" => "oc_thread", "thread_id" => "omt_thread"}

      # The bot answered in the thread, so it follows the thread.
      assert {:ok, _sent} =
               call(router_id, "feishu", "feishu.reply_text", "fs-thread-leave", %{
                 "message_id" => "om_top",
                 "chat_id" => "oc_thread",
                 "reply_in_thread" => true,
                 "text" => "on it"
               })

      assert {:ok, %{ok: true, status: "queued"}} =
               feishu_thread_event(connect, "om_before_leave", "omt_thread", "oc_thread")

      # A Worker cannot leave a thread for the Router.
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Thread worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      assert {:error, "operation is not available to this agent role"} =
               call(worker["agent_id"], "feishu", "feishu.leave_thread", "fs-thread-leave", leave)

      assert {:ok, %{"status" => "left", "chat_id" => "oc_thread", "thread_id" => "omt_thread"}} =
               call(router_id, "feishu", "feishu.leave_thread", "fs-thread-leave", leave)

      refute SalixIM.ProviderConnects.feishu_thread_participating?(
               connect,
               "oc_thread",
               "omt_thread"
             )

      # People go on without a mention: nothing reaches the Router.
      assert {:error, {:ignored, :no_bot_mention}} =
               feishu_thread_event(connect, "om_after_leave", "omt_thread", "oc_thread")

      # A mention still does.
      assert {:ok, %{ok: true, status: "queued"}} =
               feishu_thread_event(connect, "om_mention", "omt_thread", "oc_thread",
                 mention: true
               )

      # The Router's next reply in the thread follows it again.
      assert {:ok, _sent} =
               call(router_id, "feishu", "feishu.reply_text", "fs-thread-leave", %{
                 "message_id" => "om_mention",
                 "chat_id" => "oc_thread",
                 "thread_id" => "omt_thread",
                 "text" => "back"
               })

      assert {:ok, %{ok: true, status: "queued"}} =
               feishu_thread_event(connect, "om_follow_again", "omt_thread", "oc_thread")

      # Leaving a thread never followed changes nothing and says so the same way.
      assert {:ok, %{"status" => "left"}} =
               call(router_id, "feishu", "feishu.leave_thread", "fs-thread-leave", %{
                 "chat_id" => "oc_thread",
                 "thread_id" => "omt_never"
               })
    end

    test "Feishu thread handed to a Task: its messages enter the Task, and the Task answers in it",
         %{tenant: tenant, group_id: group_id, agent_id: router_id} do
      connect = seed_feishu_thread_connect(tenant, group_id, "fs-thread-task")

      {conversation_id, worker_id} =
        create_slack_task!(tenant, group_id, router_id, "Own the Feishu thread")

      {other_id, _other_worker} = create_slack_task!(tenant, group_id, router_id, "Another Task")

      MockProviderRuntime.feishu_messages([
        %{
          "message_id" => "om_source",
          "chat_id" => "oc_team",
          "thread_id" => "omt_team",
          "root_id" => "om_root",
          "msg_type" => "text"
        },
        %{
          "message_id" => "om_elsewhere",
          "chat_id" => "oc_team",
          "thread_id" => "omt_other",
          "msg_type" => "text"
        }
      ])

      params = %{
        "conversation_id" => conversation_id,
        "chat_id" => "oc_team",
        "thread_id" => "omt_team",
        "message_id" => "om_source"
      }

      bind = fn agent_id, params ->
        call(agent_id, "feishu", "feishu.bind_thread_to_task", "fs-thread-task", params)
      end

      # The named message must be of the named chat and thread.
      assert {:error, "message_id is not a message of thread_id"} =
               bind.(router_id, %{params | "message_id" => "om_elsewhere"})

      assert {:error, "message_id does not belong to chat_id"} =
               bind.(router_id, %{params | "chat_id" => "oc_other"})

      # A Worker, and the Router of another Group, cannot bind.
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Binding worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      assert {:error, "operation is not available to this agent role"} =
               bind.(worker["agent_id"], params)

      assert {:error, "connect not found"} = bind.(other_group_router!(tenant), params)

      assert {:ok, %{"binding_status" => "created", "participant_id" => participant_id}} =
               bind.(router_id, params)

      assert {:ok, %{"binding_status" => "exists", "participant_id" => ^participant_id}} =
               bind.(router_id, params)

      assert {:error, "this Feishu thread is already bound to another Task"} =
               bind.(router_id, %{params | "conversation_id" => other_id})

      # A person goes on in the thread without a mention: the Task gets it,
      # the Router does not.
      assert {:ok, %{ok: true, status: "queued"}} =
               feishu_thread_event(connect, "om_follow", "omt_team", "oc_team")

      source_id = "im_provider:feishu:fs-thread-task:om_follow"

      assert {:ok, messages} =
               Conversations.list_group_conversation_messages(group_id, conversation_id,
                 limit: 50
               )

      assert [message] = Enum.filter(messages, &(&1["source_message_id"] == source_id))
      assert message["participant_id"] == participant_id
      assert message["actor_type"] == "provider_user"
      assert message["user_id"] == "ou_person"
      assert feishu_router_inputs(group_id, source_id) == []

      # The Task's visible reply answers the thread's root, in the thread.
      assert {:ok, %{"inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 conversation_id,
                 worker_id,
                 %{"content" => "Read the sheet.", "client_request_id" => "feishu-thread-reply"}
               )

      assert eventually(fn ->
               Enum.any?(MockProviderRuntime.requests(:feishu_reply), fn reply ->
                 reply.message_id == "om_root" and reply.params["reply_in_thread"] == true and
                   reply.params["content"] =~ "Read the sheet."
               end)
             end)

      # The person's own message is not sent back to the thread.
      refute Enum.any?(
               MockProviderRuntime.requests(:feishu_reply),
               &(&1.params["content"] =~ "the numbers are in the sheet")
             )
    end
  end

  # ---- internal delivery ----

  describe "call_api/4 internal" do
    test "im_api.internal.add_agent_participant owns Router-scoped participant mutation",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Participant worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      conversation = seed_group_conversation(group_id, agent_id, %{})

      params = %{
        "conversation_id" => conversation["conversation_id"],
        "agent_id" => worker["agent_id"],
        "role_label" => "researcher",
        "notification_filter" => %{"messages" => "mentioned", "statuses" => "none"}
      }

      assert {:ok, participant} =
               call(
                 agent_id,
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 params
               )

      assert participant["conversation_id"] == conversation["conversation_id"]
      assert participant["agent_id"] == worker["agent_id"]
      assert participant["role_label"] == "researcher"
      assert participant["state"] == "active"
      assert Ids.valid_participant_id?(participant["participant_id"])

      assert participant["notification_filter"] == %{
               "messages" => "mentioned",
               "statuses" => "none"
             }

      assert {:ok, retry} =
               call(
                 agent_id,
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 params
               )

      assert retry == participant

      assert {:error, "notification_filter.statuses must be none for Agent participants"} =
               call(
                 agent_id,
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 put_in(params, ["notification_filter", "statuses"], "all")
               )

      assert {:error, "notification_filter must be an object"} =
               call(
                 agent_id,
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 Map.put(params, "notification_filter", false)
               )

      default_conversation = seed_group_conversation(group_id, agent_id, %{})

      assert {:ok, default_participant} =
               call(
                 agent_id,
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 %{
                   "conversation_id" => default_conversation["conversation_id"],
                   "agent_id" => worker["agent_id"]
                 }
               )

      assert default_participant["notification_filter"] == %{
               "messages" => "all",
               "statuses" => "none"
             }

      assert {:error, "operation is not authorized for this agent role"} =
               call(
                 worker["agent_id"],
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 params
               )

      assert {:error, "params must be a JSON object"} =
               call(
                 agent_id,
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 "invalid"
               )

      other_group_id = Ids.new_group_id(tenant)
      SalixAgent.TestSupport.create_control_group!(other_group_id, %{"name" => "Other group"})

      other_worker =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant, other_group_id, %{
          "name" => "Other worker",
          "role" => "worker"
        })

      assert {:error, cross_group_error} =
               call(
                 agent_id,
                 "internal",
                 "internal.add_agent_participant",
                 "internal",
                 Map.put(params, "agent_id", other_worker["agent_id"])
               )

      assert cross_group_error =~ "not_found"

      for bad_params <- [
            Map.put(params, "agent_id", Ids.new_agent_id(group_id)),
            Map.put(params, "conversation_id", Ids.new_conversation_id())
          ] do
        assert {:error, error} =
                 call(
                   agent_id,
                   "internal",
                   "internal.add_agent_participant",
                   "internal",
                   bad_params
                 )

        assert error =~ "not_found"
      end
    end

    test "im_api.internal.task.create owns command preparation and calls only the TaskSchedules port",
         %{
           tenant: tenant,
           group_id: group_id,
           agent_id: agent_id
         } do
      previous = SystemsRuntime.get_env(:salix_im, :task_create_mod)
      SystemsRuntime.put_env(:salix_im, :task_create_mod, RecordingTaskCreate)
      RecordingTaskCreate.set_owner(SystemsRuntime.Proc.self())

      on_exit(fn -> restore(:salix_im, :task_create_mod, previous) end)

      source_conversation =
        seed_group_conversation(group_id, agent_id, %{
          "messages" => [
            %{
              "content" => "Create a delegated artifact.",
              "source_message_id" => "task-create-source"
            }
          ]
        })

      conversation_id = source_conversation["conversation_id"]

      assert {:ok, [source_message]} =
               Conversations.list_group_conversation_messages(group_id, conversation_id,
                 limit: 10
               )

      message_id = source_message["message_id"]
      participant_id = Ids.new_participant_id()

      trusted_origin = %{
        "provider" => "internal",
        "conversation_id" => conversation_id,
        "conversation_kind" => "user_chat",
        "message_id" => message_id,
        "participant_id" => participant_id,
        "agent_group_id" => group_id
      }

      source_message_id =
        Enum.join(["groupconv", conversation_id, message_id, participant_id], ":")

      {:ok, worker} =
        create_control_agent(
          %{"name" => "Create target", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      params = %{
        "agent_id" => worker["agent_id"],
        "runs_on" => %{"kind" => "default"},
        "content" => "  Create the requested artifact.  ",
        "title" => "  Requested artifact  ",
        "parent_conversation_id" => Ids.new_conversation_id(),
        "parent_message_id" => Ids.new_message_id()
      }

      metadata = %{
        "tool_call_id" => "create-call-1",
        "tool_context" => %{
          "acting" =>
            SalixStore.ActingPerson.encode({:person, trusted_origin, source_message_id}),
          "session_id" => "ses1_task_create",
          "runtime_kind" => "external",
          "role" => "worker",
          "group_id" => "forged-group",
          "source_message_ids" => [source_message_id]
        }
      }

      assert {:ok,
              %{
                "created" => true,
                "conversation_id" => created_id,
                "conversation_kind" => "agent_task",
                "agent_id" => target_agent_id,
                "message_id" => created_message_id,
                "delivery_status" => "queued",
                "inserted" => true,
                "sent" => true,
                "status" => "active",
                "title" => "  Requested artifact  "
              }} =
               call(agent_id, "internal", "internal.task.create", "internal", params, metadata)

      assert Ids.valid_conversation_id?(created_id)
      assert Ids.valid_message_id?(created_message_id)
      assert target_agent_id == worker["agent_id"]

      settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, attrs})
      assert attrs["content"] == "  Create the requested artifact.  "
      assert attrs["title"] == "  Requested artifact  "
      assert attrs["schedule"] == nil
      assert attrs["origin_session_id"] == "ses1_task_create"
      assert attrs["source_refs"]["origin_agent_id"] == agent_id
      assert attrs["source_refs"]["parent_conversation_id"] == conversation_id
      assert attrs["source_refs"]["parent_message_id"] == message_id
      assert attrs["source_refs"]["origin_session_id"] == "ses1_task_create"

      # own_work drops the current person as the routing source; it is a plain
      # flag and never comes with a source selection.
      for {extra, message} <- [
            {%{"own_work" => "yes"}, "own_work must be a boolean"},
            {%{"own_work" => true, "source_message_id" => source_message_id},
             "own_work cannot be combined"}
          ] do
        assert {:error, error} =
                 call(
                   agent_id,
                   "internal",
                   "internal.task.create",
                   "internal",
                   Map.merge(params, extra),
                   metadata
                 )

        assert error =~ message
      end

      # Nothing about the call says who asked but its origin.
      off_metadata =
        put_in(metadata, ["tool_context", "acting"], %{
          "kind" => "person",
          "origin" => %{"principal_ref" => %{"subject_id" => "usr_asker"}},
          "source_message_id" => nil
        })

      assert {:ok, _} =
               call(
                 agent_id,
                 "internal",
                 "internal.task.create",
                 "internal",
                 params,
                 off_metadata
               )

      settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, off_attrs})
      assert off_attrs["source_refs"]["ifc_requester"] == "comma_user|usr_asker"

      refute attrs["source_refs"]["parent_conversation_id"] == params["parent_conversation_id"]
      refute attrs["source_refs"]["parent_message_id"] == params["parent_message_id"]

      assert String.starts_with?(
               attrs["client_request_id"],
               "comma-user-chat-task:#{agent_id}:#{conversation_id}:#{message_id}:"
             )

      assert byte_size(String.split(attrs["client_request_id"], ":") |> List.last()) == 43

      redelivery_source = source_message_id <> ":redelivery:" <> String.duplicate("a", 64)

      redelivery_metadata =
        metadata
        |> put_in(["tool_context", "acting", "source_message_id"], redelivery_source)
        |> Map.put("tool_call_id", "create-call-2")

      assert {:ok, _response} =
               call(
                 agent_id,
                 "internal",
                 "internal.task.create",
                 "internal",
                 params,
                 redelivery_metadata
               )

      settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, redelivered_attrs})
      assert redelivered_attrs["client_request_id"] == attrs["client_request_id"]
      assert redelivered_attrs["source_refs"] == attrs["source_refs"]

      assert {:ok, _response} =
               call(
                 agent_id,
                 "internal",
                 "internal.task.create",
                 "internal",
                 Map.put(params, "content", "a different command"),
                 redelivery_metadata
               )

      settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, distinct_attrs})
      refute distinct_attrs["client_request_id"] == attrs["client_request_id"]
      assert distinct_attrs["source_refs"] == attrs["source_refs"]
    end

    test "Router fan-out inherits only the authorized parent Task's reply route and quoted request",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      previous = SystemsRuntime.get_env(:salix_im, :task_create_mod)
      SystemsRuntime.put_env(:salix_im, :task_create_mod, RecordingTaskCreate)
      RecordingTaskCreate.set_owner(SystemsRuntime.Proc.self())
      on_exit(fn -> restore(:salix_im, :task_create_mod, previous) end)

      {:ok, worker} =
        create_control_agent(
          %{"name" => "Fan-out target", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      target_agent_id = worker["agent_id"]

      params = %{
        "agent_id" => target_agent_id,
        "runs_on" => %{"kind" => "default"},
        "content" => "Deliver the PR."
      }

      metadata = %{
        "tool_call_id" => "fan-out",
        "tool_context" => %{"session_id" => "ses1_fan_out"}
      }

      request_ids =
        for provider <- ~w(slack feishu lark) do
          coordinates =
            if provider == "slack",
              do: %{"channel" => "C123", "thread_ts" => "1.2"},
              else: %{"chat_id" => "oc_123", "message_id" => "om_origin"}

          route =
            Map.merge(coordinates, %{
              "provider" => provider,
              "connect_id" => "test-connect",
              "source_message_id" => "original"
            })

          parent =
            seed_group_conversation(group_id, agent_id, %{
              "kind" => "agent_task",
              "messages" => [%{"content" => "The plan is ready."}],
              "source_refs" => %{
                "task_reply_source" => route,
                "original_request_text" => "Ship the approved plan.",
                "ifc_requester" => "comma_user|usr_original"
              }
            })

          parent_id = parent["conversation_id"]

          assert {:ok, [report]} =
                   Conversations.list_group_conversation_messages(group_id, parent_id, limit: 1)

          participant_id = Ids.new_participant_id()

          source_id =
            Enum.join(["groupconv", parent_id, report["message_id"], participant_id], ":")

          origin = %{
            "provider" => "internal",
            "agent_group_id" => group_id,
            "conversation_kind" => "agent_task",
            "conversation_id" => parent_id,
            "message_id" => report["message_id"],
            "participant_id" => participant_id,
            "source_actor_type" => "agent",
            "source_message_id" => source_id
          }

          callback =
            put_in(
              metadata,
              ["tool_context", "acting"],
              SalixStore.ActingPerson.encode({:source, origin, source_id})
            )

          assert {:ok, %{"task_reply_source" => ^route}} =
                   call(
                     agent_id,
                     "internal",
                     "internal.task.create",
                     "internal",
                     Map.put(params, "parent_task_id", parent_id),
                     callback
                   )

          settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, attrs})
          assert attrs["source_refs"]["parent_task_id"] == parent_id
          assert attrs["source_refs"]["task_reply_source"] == route
          refute attrs["source_refs"]["ifc_requester"]
          refute attrs["source_refs"]["parent_conversation_id"]
          refute attrs["owner_user_id"]

          assert attrs["content"] ==
                   "Deliver the PR.\n\nOriginal user request (verbatim):\n> Ship the approved plan."

          schedule = put_in(metadata, ["tool_context", "source_message_ids"], ["schedule:1:100"])

          assert {:ok, _} =
                   call(
                     agent_id,
                     "internal",
                     "internal.task.create",
                     "internal",
                     Map.put(params, "parent_task_id", parent_id),
                     schedule
                   )

          settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, scheduled})
          assert scheduled["content"] == params["content"]
          refute scheduled["source_refs"]["original_request_text"]
          attrs["client_request_id"]
        end

      assert length(Enum.uniq(request_ids)) == 3

      other_group = Ids.new_group_id(tenant)
      SalixAgent.TestSupport.create_control_group!(other_group, %{"name" => "Another group"})

      inactive =
        seed_group_conversation(group_id, target_agent_id, %{
          "kind" => "agent_task",
          "participants" => [
            %{"actor_type" => "agent", "agent_id" => target_agent_id, "state" => "active"},
            %{"actor_type" => "agent", "agent_id" => agent_id, "state" => "inactive"}
          ]
        })

      assert {:error, worker_error} =
               call(
                 target_agent_id,
                 "internal",
                 "internal.task.create",
                 "internal",
                 params
                 |> Map.delete("agent_id")
                 |> Map.put("parent_task_id", inactive["conversation_id"]),
                 metadata
               )

      assert worker_error =~ "parent_task_id"

      other_worker =
        SalixAgent.TestSupport.create_control_agent_in_group!(tenant, other_group, %{
          "name" => "Another Worker",
          "role" => "worker"
        })

      inaccessible = [
        Ids.new_conversation_id(),
        inactive["conversation_id"],
        seed_group_conversation(group_id, agent_id, %{})["conversation_id"],
        seed_group_conversation(group_id, target_agent_id, %{"kind" => "agent_task"})[
          "conversation_id"
        ],
        seed_group_conversation(other_group, other_worker["agent_id"], %{"kind" => "agent_task"})[
          "conversation_id"
        ]
      ]

      for id <- inaccessible do
        assert {:error, error} =
                 call(
                   agent_id,
                   "internal",
                   "internal.task.create",
                   "internal",
                   Map.put(params, "parent_task_id", id),
                   metadata
                 )

        assert error =~ "parent_task_id"
      end
    end

    test "Router Task quotes a bounded human request and omits it for own work",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      previous = SystemsRuntime.get_env(:salix_im, :task_create_mod)
      SystemsRuntime.put_env(:salix_im, :task_create_mod, RecordingTaskCreate)
      RecordingTaskCreate.set_owner(SystemsRuntime.Proc.self())
      on_exit(fn -> restore(:salix_im, :task_create_mod, previous) end)

      {:ok, worker} =
        create_control_agent(
          %{"name" => "Quotation target", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      target_agent_id = worker["agent_id"]
      source = "source-original"
      raw = "  Use the bell as a label.\n" <> String.duplicate("🔔", 1_100)

      origin = %{
        "provider" => "slack",
        "source_actor_type" => "provider_user",
        "agent_group_id" => group_id,
        "source_message_id" => source,
        "source_text" => raw
      }

      metadata = %{
        "tool_context" => %{
          "acting" => SalixStore.ActingPerson.encode({:person, origin, source}),
          "source_message_ids" => [source]
        }
      }

      params = %{
        "agent_id" => target_agent_id,
        "runs_on" => %{"kind" => "default"},
        "content" => "Update the label."
      }

      assert {:ok, _} =
               call(agent_id, "internal", "internal.task.create", "internal", params, metadata)

      settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, attrs})
      text = attrs["source_refs"]["original_request_text"]
      assert byte_size(text) <= 4_000
      assert String.valid?(text)

      assert attrs["content"] =~
               "Update the label.\n\nOriginal user request (verbatim):\n>   Use the bell as a label.\n> 🔔"

      for extra <- [%{"own_work" => true}, %{"schedule" => %{"interval_minutes" => 5}}] do
        assert {:ok, _} =
                 call(
                   agent_id,
                   "internal",
                   "internal.task.create",
                   "internal",
                   Map.merge(params, extra),
                   metadata
                 )

        settle_receive({:task_create, ^group_id, ^agent_id, ^target_agent_id, excluded_attrs})
        assert excluded_attrs["content"] == params["content"]
        refute excluded_attrs["source_refs"]["original_request_text"]
      end
    end

    # A Router names where every Task runs, so a code change is never left
    # inside Salix by an omitted place.
    test "im_api.internal.task.create needs runs_on.kind; kind default takes the configured place",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      previous = SystemsRuntime.get_env(:salix_im, :task_create_mod)
      SystemsRuntime.put_env(:salix_im, :task_create_mod, RecordingTaskCreate)
      RecordingTaskCreate.set_owner(SystemsRuntime.Proc.self())

      on_exit(fn -> restore(:salix_im, :task_create_mod, previous) end)

      source_conversation =
        seed_group_conversation(group_id, agent_id, %{
          "messages" => [
            %{"content" => "Fix the bug.", "source_message_id" => "task-place-source"}
          ]
        })

      conversation_id = source_conversation["conversation_id"]

      assert {:ok, [source_message]} =
               Conversations.list_group_conversation_messages(group_id, conversation_id,
                 limit: 10
               )

      participant_id = Ids.new_participant_id()

      source_message_id =
        Enum.join(
          ["groupconv", conversation_id, source_message["message_id"], participant_id],
          ":"
        )

      metadata = %{
        "tool_call_id" => "create-place-call",
        "tool_context" => %{
          "acting" =>
            SalixStore.ActingPerson.encode(
              {:person,
               %{
                 "provider" => "internal",
                 "conversation_id" => conversation_id,
                 "conversation_kind" => "user_chat",
                 "message_id" => source_message["message_id"],
                 "participant_id" => participant_id,
                 "agent_group_id" => group_id
               }, source_message_id}
            ),
          "session_id" => "ses1_task_place",
          "source_message_ids" => [source_message_id]
        }
      }

      {:ok, worker} =
        create_control_agent(
          %{"name" => "Place target", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      params = %{"agent_id" => worker["agent_id"], "content" => "Fix the bug."}

      for {place, reason} <- [
            {nil, "runs_on.kind is required"},
            {%{}, "runs_on.kind is required"},
            {%{"kind" => "default", "device_id" => "dev-1"}, "takes no other fields"}
          ] do
        assert {:error, refused} =
                 call(
                   agent_id,
                   "internal",
                   "internal.task.create",
                   "internal",
                   if(place, do: Map.put(params, "runs_on", place), else: params),
                   metadata
                 )

        assert refused =~ reason
        refute_received {:task_create, _, _, _, _}
      end

      assert {:ok, %{"created" => true}} =
               call(
                 agent_id,
                 "internal",
                 "internal.task.create",
                 "internal",
                 Map.put(params, "runs_on", %{"kind" => "default"}),
                 metadata
               )

      settle_receive({:task_create, ^group_id, ^agent_id, _target, attrs})
      refute Map.has_key?(attrs, "runs_on")
    end

    test "im_api.internal.task.create rejects a Worker even when tool context forges Router role",
         %{
           tenant: tenant,
           group_id: group_id
         } do
      previous = SystemsRuntime.get_env(:salix_im, :task_create_mod)
      SystemsRuntime.put_env(:salix_im, :task_create_mod, RecordingTaskCreate)
      RecordingTaskCreate.set_owner(SystemsRuntime.Proc.self())

      on_exit(fn -> restore(:salix_im, :task_create_mod, previous) end)

      {:ok, worker} =
        create_control_agent(
          %{"name" => "Create-forbidden Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      # The forged role changes nothing: the Worker is answered as a Worker, whose
      # Task names no Worker (`agent_id` is a Router's choice).
      assert {:error, "a Worker's Task takes " <> refusal} =
               call(
                 worker["agent_id"],
                 "internal",
                 "internal.task.create",
                 "internal",
                 %{"agent_id" => Ids.new_agent_id(group_id), "content" => "x"},
                 %{"tool_context" => %{"role" => "router"}}
               )

      assert refusal =~ "not agent_id"

      settle_refute_receive({:task_create, _, _, _, _})

      # A Worker's own parameters are taken only from within its own Task,
      # which this call names none of.
      assert {:error, "a Worker creates a Task only from within its own Task"} =
               call(
                 worker["agent_id"],
                 "internal",
                 "internal.task.create",
                 "internal",
                 %{"content" => "x", "runs_on" => %{"kind" => "sandbox"}},
                 %{"tool_context" => %{"role" => "router"}}
               )

      settle_refute_receive({:task_create, _, _, _, _})
    end

    test "im_api.internal.task.update dispatches through the authenticated Router group",
         %{group_id: group_id, agent_id: agent_id} do
      previous = SystemsRuntime.get_env(:salix_im, :task_schedule_mod)
      SystemsRuntime.put_env(:salix_im, :task_schedule_mod, RecordingTaskSchedule)
      RecordingTaskSchedule.set_owner(SystemsRuntime.Proc.self())

      on_exit(fn -> restore(:salix_im, :task_schedule_mod, previous) end)

      conversation_id = Ids.new_conversation_id()

      assert {:ok,
              %{
                "conversation_id" => ^conversation_id,
                "conversation_kind" => "agent_task",
                "schedule" => %{
                  "command" => "new production command",
                  "cron" => "0 9 * * *",
                  "timezone" => "Asia/Shanghai",
                  "schedule_id" => "sch1_provider_test"
                },
                "scheduled" => true,
                "updated" => true
              }} =
               call(
                 agent_id,
                 "internal",
                 "internal.task.update",
                 "internal",
                 %{
                   "conversation_id" => conversation_id,
                   "command" => "new production command",
                   "schedule" => %{"cron" => "0 9 * * *", "timezone" => "Asia/Shanghai"}
                 },
                 %{"tool_context" => %{"role" => "worker", "group_id" => "forged-group"}}
               )

      settle_receive(
        {:task_schedule_update, ^group_id, ^conversation_id,
         %{
           "command" => "new production command",
           "cron" => "0 9 * * *",
           "timezone" => "Asia/Shanghai"
         }}
      )

      assert {:error,
              "im_api.internal.task.update accepts only conversation_id, command, schedule"} =
               call(agent_id, "internal", "internal.task.update", "internal", %{
                 "conversation_id" => conversation_id,
                 "extra" => true
               })

      for {params, expected} <- [
            {%{"conversation_id" => conversation_id}, "provide command and/or schedule"},
            {%{"conversation_id" => conversation_id, "command" => "  "},
             "command must be complete command text"},
            {%{"conversation_id" => conversation_id, "schedule" => "daily"},
             "schedule must be an object or null"},
            {%{"conversation_id" => conversation_id, "command" => "x", "schedule" => nil},
             "command cannot be changed while removing schedule"},
            {%{"conversation_id" => conversation_id, "schedule" => %{"cron" => "0 9 * * *"}},
             "schedule.timezone is required with schedule.cron; ask the user if it is unclear"},
            {%{
               "conversation_id" => conversation_id,
               "schedule" => %{
                 "cron" => "0 9 * * *",
                 "timezone" => "UTC",
                 "interval_minutes" => 5
               }
             }, "provide exactly one of schedule.interval_minutes or schedule.cron"}
          ] do
        assert {:error, ^expected} =
                 call(agent_id, "internal", "internal.task.update", "internal", params)
      end

      assert {:ok, %{"scheduled" => false, "schedule" => %{"schedule_id" => nil}}} =
               call(agent_id, "internal", "internal.task.update", "internal", %{
                 "conversation_id" => conversation_id,
                 "schedule" => nil
               })

      settle_receive({:task_schedule_update, ^group_id, ^conversation_id, nil})
    end

    test "im_api.internal.task.list returns a bounded multi-kind projection with kind-correct refs",
         %{
           group_id: group_id,
           agent_id: agent_id
         } do
      chat =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "user_chat",
          "title" => "Ordinary internal chat",
          "source_refs" => %{"private" => "must not escape"},
          "parent_conversation_id" => Ids.new_conversation_id()
        })

      task =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Typed Task"
        })

      assert {:ok,
              %{
                "tasks" => tasks,
                "count" => count,
                "has_more" => false,
                "next_action" => next_action
              } = result} =
               call(agent_id, "internal", "internal.task.list", "internal", %{})

      assert count == length(tasks)
      refute Map.has_key?(result, "next_cursor")
      # The guidance must name the projected field and the tool that acts on it.
      assert next_action =~ "task_ref"
      assert next_action =~ "im_api.internal.send_message"

      by_id = Map.new(tasks, &{&1["task_id"], &1})

      assert %{
               "task_id" => task_id,
               "kind" => "agent_task",
               "title" => "Typed Task",
               "status" => "active",
               "activity_status" => "idle",
               "created_at" => created_at,
               "updated_at" => updated_at,
               "task_ref" => %{
                 "type" => "conversation_ref",
                 "conversation_id" => task_id,
                 "kind" => "agent_task"
               }
             } = by_id[task["conversation_id"]]

      refute Map.has_key?(by_id[task["conversation_id"]]["task_ref"], "presentation")

      assert is_integer(created_at)
      assert is_integer(updated_at)

      assert %{
               "task_id" => chat_id,
               "kind" => "user_chat",
               "title" => "Ordinary internal chat",
               "task_ref" => %{
                 "type" => "conversation_ref",
                 "conversation_id" => chat_id,
                 "kind" => "user_chat"
               }
             } = by_id[chat["conversation_id"]]

      refute Map.has_key?(by_id[chat["conversation_id"]]["task_ref"], "presentation")

      for entry <- tasks do
        assert Map.keys(entry) |> Enum.sort() ==
                 ~w(activity_status created_at kind status task_id task_ref title updated_at)

        refute Map.has_key?(entry, "conversation_id")
        refute Map.has_key?(entry, "source_refs")
        refute Map.has_key?(entry, "parent_conversation_id")
      end
    end

    test "im_api.internal.task.list gives a coding Task its sandbox's terminal link",
         %{group_id: group_id, agent_id: agent_id} do
      coding =
        seed_group_conversation(group_id, agent_id, %{"kind" => "agent_task", "title" => "Code"})

      plain =
        seed_group_conversation(group_id, agent_id, %{"kind" => "agent_task", "title" => "Plain"})

      previous = SystemsRuntime.get_env(:salix_im, :task_stations_mod)
      SystemsRuntime.put_env(:salix_im, :task_stations_mod, __MODULE__.TerminalLinks)
      SystemsRuntime.put_env(:salix_im, :terminal_link_task, coding["conversation_id"])

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_im, :terminal_link_task)

        if previous,
          do: SystemsRuntime.put_env(:salix_im, :task_stations_mod, previous),
          else: SystemsRuntime.delete_env(:salix_im, :task_stations_mod)
      end)

      assert {:ok, %{"tasks" => tasks}} =
               call(agent_id, "internal", "internal.task.list", "internal", %{})

      by_id = Map.new(tasks, &{&1["task_id"], &1})

      assert by_id[coding["conversation_id"]]["terminal_url"] ==
               "https://l4es.test/t/comma:g/t-code-g1"

      refute Map.has_key?(by_id[plain["conversation_id"]], "terminal_url")
    end

    test "im_api.internal.task.dismiss clears only this Router's finished, non-Loop Tasks from their owner's panel",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      SalixIM.TestSupport.TaskLoops.install()
      previous = SystemsRuntime.get_env(:salix_im, :task_panel_dismissals)
      SystemsRuntime.put_env(:salix_im, :task_panel_dismissals, __MODULE__.RecordingDismissals)
      SystemsRuntime.put_env(:salix_im, :dismissals_test_pid, SystemsRuntime.Proc.self())

      on_exit(fn ->
        restore(:salix_im, :task_panel_dismissals, previous)
        SystemsRuntime.delete_env(:salix_im, :dismissals_test_pid)
      end)

      task = fn title, status, owner ->
        id =
          seed_group_conversation(group_id, agent_id, %{"kind" => "agent_task", "title" => title})[
            "conversation_id"
          ]

        if owner do
          assert {:ok, _} =
                   ConversationServer.update_group_conversation(group_id, id, %{
                     "owner_user_id" => owner
                   })
        end

        case status do
          "completed" ->
            assert {:ok, %{"updated_at" => version}} =
                     ConversationServer.update_group_conversation(group_id, id, %{
                       "status" => "ready_for_review"
                     })

            assert {:ok, %{"status" => "completed"}} =
                     ConversationServer.accept_task_review(group_id, id, version)

          "active" ->
            :ok

          status ->
            assert {:ok, %{"status" => ^status}} =
                     ConversationServer.update_group_conversation(group_id, id, %{
                       "status" => status
                     })
        end

        id
      end

      dismiss = fn ids ->
        call(agent_id, "internal", "internal.task.dismiss", "internal", %{
          "conversation_ids" => ids
        })
      end

      done = task.("Done", "completed", "U-ann")
      cancelled = task.("Cancelled", "cancelled", "U-bob")
      running = task.("Running", "active", "U-ann")
      review = task.("Review", "ready_for_review", "U-ann")
      looped = task.("Loop", "completed", "U-ann")
      unowned = task.("Unowned", "completed", nil)

      SalixIM.TestSupport.TaskLoops.put_views(%{
        looped => %{"status" => "active", "trigger" => %{"every_minutes" => 15}}
      })

      {:ok, other} =
        create_control_agent(
          %{"name" => "Other creator", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      foreign =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Foreign",
          "participants" => [
            %{
              "actor_type" => "agent",
              "agent_id" => other["agent_id"],
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"}
            }
          ]
        })["conversation_id"]

      chat =
        seed_group_conversation(group_id, agent_id, %{"kind" => "user_chat"})["conversation_id"]

      missing = Ids.new_conversation_id()

      ids = [done, cancelled, running, review, looped, unowned, foreign, chat, missing, done]

      assert {:ok, %{"results" => results, "dismissed_count" => 2, "skipped_count" => 7}} =
               dismiss.(ids)

      by_id = Map.new(results, &{&1["conversation_id"], &1})
      assert length(results) == 9
      assert %{"dismissed" => true, "status" => "dismissed"} = by_id[done]
      assert %{"dismissed" => true, "status" => "dismissed"} = by_id[cancelled]
      assert %{"status" => "skipped", "reason" => "status active" <> _} = by_id[running]
      assert %{"status" => "skipped", "reason" => "status ready_for_review" <> _} = by_id[review]
      assert %{"status" => "skipped", "reason" => "Loop Tasks are not dismissed"} = by_id[looped]

      assert %{"status" => "skipped", "reason" => "the Task has no single owning user" <> _} =
               by_id[unowned]

      assert %{"status" => "skipped", "reason" => "not created by this Router"} = by_id[foreign]
      assert %{"status" => "skipped", "reason" => "not a Task"} = by_id[chat]
      assert %{"status" => "skipped", "reason" => "conversation not found"} = by_id[missing]

      # Each owner is written for once, at the run the Task last started.
      settle_receive({:dismissed, "U-ann", [%{"task_id" => ^done, "revision" => _}]})
      settle_receive({:dismissed, "U-bob", [%{"task_id" => ^cancelled, "revision" => _}]})
      settle_refute_receive({:dismissed, _, _})

      # The Task itself is untouched.
      assert {:ok, %{"status" => "completed"}} =
               Conversations.get_group_conversation(group_id, done)

      # Repeating the call succeeds.
      assert {:ok, %{"results" => [%{"status" => "dismissed"}], "dismissed_count" => 1}} =
               dismiss.([cancelled])

      # A failed save is a skip, not a lost success.
      SystemsRuntime.put_env(:salix_im, :task_panel_dismissals, nil)

      assert {:ok,
              %{"results" => [%{"status" => "skipped", "reason" => "dismissal not saved" <> _}]}} =
               dismiss.([cancelled])
    end

    test "im_api.internal.task.dismiss rejects Workers and malformed params",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Dismiss-forbidden Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      assert {:error, "operation is not authorized for this agent role"} =
               call(
                 worker["agent_id"],
                 "internal",
                 "internal.task.dismiss",
                 "internal",
                 %{
                   "conversation_ids" => ["cnv"]
                 },
                 %{"tool_context" => %{"role" => "router", "agent" => %{"role" => "router"}}}
               )

      for bad <- [[], "x", [""], [1], Enum.map(1..51, &"cnv#{&1}")] do
        assert {:error, _} =
                 call(agent_id, "internal", "internal.task.dismiss", "internal", %{
                   "conversation_ids" => bad
                 })
      end

      assert {:error, "im_api.internal.task.dismiss accepts only conversation_ids"} =
               call(agent_id, "internal", "internal.task.dismiss", "internal", %{
                 "conversation_ids" => ["x"],
                 "status" => "archived"
               })
    end

    test "im_api.internal.task.list rejects Workers and strict-schema violations from direct provider calls",
         %{
           tenant: tenant,
           group_id: group_id,
           agent_id: agent_id
         } do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "List-forbidden Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      assert {:error, "operation is not authorized for this agent role"} =
               call(
                 worker["agent_id"],
                 "internal",
                 "internal.task.list",
                 "internal",
                 %{},
                 %{"tool_context" => %{"role" => "router", "agent" => %{"role" => "router"}}}
               )

      assert {:error, "im_api.internal.task.list accepts only cursor, limit, archive, status"} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "query" => "no title filter"
               })

      assert {:error, "archive must be one of exclude, only, include"} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "archive" => "invalid"
               })

      assert {:error, status_err} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "status" => "archive"
               })

      assert status_err =~ "archived"

      assert {:error, "limit must be an integer between 1 and 1000"} =
               call(agent_id, "internal", "internal.task.list", "internal", %{"limit" => 1001})

      assert {:error, "limit must be an integer between 1 and 1000"} =
               call(agent_id, "internal", "internal.task.list", "internal", %{"limit" => "1"})

      assert {:error, "cursor must be a non-empty string of at most 1024 characters"} =
               call(agent_id, "internal", "internal.task.list", "internal", %{"cursor" => ""})

      assert {:error, ":invalid_cursor"} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "cursor" => "not-a-conversation-cursor"
               })
    end

    test "an explicit committed Message is archived once, excluding retries and failures",
         %{group_id: group_id, agent_id: agent_id} do
      previous_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      previous_archive = SystemsRuntime.get_env(:salix_agent, :event_archive_mod)
      previous_owner = SystemsRuntime.get_env(:salix_im, :event_archive_test_pid)

      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SalixIM.Provider)
      SystemsRuntime.put_env(:salix_agent, :event_archive_mod, EventArchiveRecorder)
      SystemsRuntime.put_env(:salix_im, :event_archive_test_pid, SystemsRuntime.Proc.self())

      on_exit(fn ->
        restore(:salix_agent, :im_provider_mod, previous_provider)
        restore(:salix_agent, :event_archive_mod, previous_archive)
        restore(:salix_im, :event_archive_test_pid, previous_owner)
      end)

      conversation =
        seed_group_conversation(group_id, agent_id, %{"title" => "Archived explicit send"})

      params = %{
        "connect_id" => "internal",
        "conversation_id" => conversation["conversation_id"],
        "request_id" => "archived-explicit-send",
        "content" => [%{"type" => "text", "text" => "A committed visible Message"}]
      }

      ctx = internal_send_context(agent_id, group_id, "archive-send-1")

      first =
        "im_api.internal.send_message"
        |> SalixAgent.Tools.ImRouter.call_dynamic_operation(params, ctx)
        |> then(fn {content, [%{"egress" => _}]} -> content end)
        |> Jason.decode!()

      assert first["inserted"] == true

      settle_receive(
        {:archived,
         %{
           boundary: :egress,
           direction: :out,
           agent_id: ^agent_id,
           session_id: "archive-session",
           payload: %{
             "method" => "im_api.internal.send_message",
             "connect_id" => "internal",
             "params" => ^params,
             "result" => %{
               "conversation_id" => conversation_id,
               "message_id" => message_id,
               "inserted" => true
             }
           }
         }}
      )

      assert conversation_id == conversation["conversation_id"]
      assert message_id == first["message_id"]

      replay =
        "im_api.internal.send_message"
        |> SalixAgent.Tools.ImRouter.call_dynamic_operation(params, ctx)
        |> then(fn {content, [%{"egress" => _}]} -> content end)
        |> Jason.decode!()

      assert replay["message_id"] == message_id
      assert replay["inserted"] == false
      settle_refute_receive({:archived, %{boundary: :egress}}, 100)

      missing_params = %{
        "connect_id" => "internal",
        "conversation_id" => Ids.new_conversation_id(),
        "request_id" => "failed-explicit-send",
        "content" => [%{"type" => "text", "text" => "Must not be archived"}]
      }

      assert_raise RuntimeError, "conversation not found", fn ->
        SalixAgent.Tools.ImRouter.call_dynamic_operation(
          "im_api.internal.send_message",
          missing_params,
          ctx
        )
      end

      settle_refute_receive({:archived, %{boundary: :egress}}, 100)

      assert {:ok, [%{"message_id" => ^message_id}]} =
               Conversations.list_group_conversation_messages(
                 group_id,
                 conversation["conversation_id"]
               )
    end

    test "send_message commits validated inline Task refs in ordered content and keeps legacy refs additive",
         %{group_id: group_id, agent_id: agent_id} do
      parent = seed_group_conversation(group_id, agent_id, %{"title" => "Parent chat"})

      task =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Known Task"
        })

      canonical_inline_ref = %{
        "type" => "conversation_ref",
        "conversation_id" => task["conversation_id"],
        "kind" => "agent_task",
        "presentation" => "inline"
      }

      inline_ref = Map.put(canonical_inline_ref, "caller_secret", "must-not-reach-provenance")

      content = [
        %{"type" => "text", "text" => "Progress on "},
        inline_ref,
        %{"type" => "text", "text" => " is ready; compare it with "},
        inline_ref,
        %{"type" => "text", "text" => "."}
      ]

      assert {:ok, %{"message_id" => message_id}} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "request_id" => "inline-task-ordered",
                 "content" => content
               })

      assert {:ok, %{"message_id" => ^message_id, "inserted" => false}} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "request_id" => "inline-task-ordered",
                 "content" => content
               })

      assert {:ok, message} =
               Conversations.get_group_conversation_message(
                 group_id,
                 parent["conversation_id"],
                 message_id
               )

      assert message["content"] == content

      assert message["owner_inline_task_refs_v1"] == [
               canonical_inline_ref,
               canonical_inline_ref
             ]

      legacy_ref = %{
        "type" => "conversation_ref",
        "conversation_id" => Ids.new_conversation_id(),
        "kind" => "user_chat"
      }

      future_presentation_ref = Map.put(legacy_ref, "presentation", "card")

      assert {:ok, %{"message_id" => legacy_message_id}} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "request_id" => "legacy-and-future-ref",
                 "content" => [legacy_ref, future_presentation_ref]
               })

      assert {:ok, legacy_message} =
               Conversations.get_group_conversation_message(
                 group_id,
                 parent["conversation_id"],
                 legacy_message_id
               )

      assert legacy_message["content"] == [legacy_ref, future_presentation_ref]
      refute Map.has_key?(legacy_message, "owner_inline_task_refs_v1")
    end

    test "conversation owner builds versioned inline Task provenance outside caller fields",
         %{group_id: group_id, agent_id: agent_id} do
      parent = seed_group_conversation(group_id, agent_id, %{"title" => "Parent chat"})
      non_task = seed_group_conversation(group_id, agent_id, %{"title" => "Not a Task"})

      task =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Known Task"
        })

      forged_ref = %{
        "type" => "conversation_ref",
        "conversation_id" => non_task["conversation_id"],
        "kind" => "agent_task",
        "presentation" => "inline"
      }

      assert {:ok, %{"message_id" => spoof_message_id}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 parent["conversation_id"],
                 agent_id,
                 %{
                   "content" => "Caller metadata is not provenance",
                   "client_request_id" => "spoofed-inline-provenance",
                   "metadata" => %{
                     "validated_inline_task_refs" => [forged_ref]
                   },
                   "validated_inline_task_refs" => [forged_ref],
                   "owner_inline_task_refs_v1" => [forged_ref],
                   validated_inline_task_refs: [forged_ref],
                   owner_inline_task_refs_v1: [forged_ref]
                 }
               )

      assert {:ok, spoof_message} =
               Conversations.get_group_conversation_message(
                 group_id,
                 parent["conversation_id"],
                 spoof_message_id
               )

      assert spoof_message["metadata"]["validated_inline_task_refs"] == [forged_ref]
      refute Map.has_key?(spoof_message, "validated_inline_task_refs")
      refute Map.has_key?(spoof_message, :validated_inline_task_refs)
      refute Map.has_key?(spoof_message, "owner_inline_task_refs_v1")
      refute Map.has_key?(spoof_message, :owner_inline_task_refs_v1)

      assert {:error, {:bad_request, "inline Task conversation_ref must target an agent_task"}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 parent["conversation_id"],
                 agent_id,
                 %{
                   "content" => [forged_ref],
                   "client_request_id" => "forged-inline-target",
                   "metadata" => %{
                     "validated_inline_task_refs" => [forged_ref]
                   },
                   "validated_inline_task_refs" => [forged_ref],
                   "owner_inline_task_refs_v1" => [forged_ref],
                   validated_inline_task_refs: [forged_ref],
                   owner_inline_task_refs_v1: [forged_ref]
                 }
               )

      canonical_inline_ref = %{
        "type" => "conversation_ref",
        "conversation_id" => task["conversation_id"],
        "kind" => "agent_task",
        "presentation" => "inline"
      }

      inline_ref = Map.put(canonical_inline_ref, "caller_secret", "must-not-reach-provenance")

      attrs = %{
        "content" => [%{"type" => "text", "text" => "See "}, inline_ref],
        "client_request_id" => "owner-inline-provenance",
        "metadata" => %{
          "validated_inline_task_refs" => [forged_ref]
        },
        "validated_inline_task_refs" => [forged_ref],
        "owner_inline_task_refs_v1" => [forged_ref],
        validated_inline_task_refs: [forged_ref],
        owner_inline_task_refs_v1: [forged_ref]
      }

      assert {:ok, %{"message_id" => message_id, "inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 parent["conversation_id"],
                 agent_id,
                 attrs
               )

      assert {:ok, %{"message_id" => ^message_id, "inserted" => false}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 parent["conversation_id"],
                 agent_id,
                 attrs
               )

      assert {:ok, message} =
               Conversations.get_group_conversation_message(
                 group_id,
                 parent["conversation_id"],
                 message_id
               )

      assert message["owner_inline_task_refs_v1"] == [canonical_inline_ref]
      assert message["metadata"]["validated_inline_task_refs"] == [forged_ref]

      refute get_in(message, ["owner_inline_task_refs_v1", Access.at(0)])["caller_secret"]

      assert is_binary(message["request_fingerprint"])

      expected_public_content = attrs["content"]

      assert {:ok, %{"messages" => public_messages}} =
               call(agent_id, "internal", "internal.read_conversation", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "message_id" => message_id
               })

      assert [%{"content" => ^expected_public_content} = public_message] = public_messages
      refute Map.has_key?(public_message, "owner_inline_task_refs_v1")
      refute Map.has_key?(public_message, "metadata")

      reserve_attrs = %{
        "actor_type" => "agent",
        "agent_id" => agent_id,
        "content" => [inline_ref],
        "client_request_id" => "reserved-owner-inline-provenance",
        "metadata" => %{
          "validated_inline_task_refs" => [forged_ref]
        },
        "validated_inline_task_refs" => [forged_ref],
        "owner_inline_task_refs_v1" => [forged_ref],
        validated_inline_task_refs: [forged_ref],
        owner_inline_task_refs_v1: [forged_ref]
      }

      assert {:ok, %{"message_id" => reserved_message_id}} =
               ConversationServer.reserve_group_conversation_message(
                 group_id,
                 parent["conversation_id"],
                 reserve_attrs
               )

      assert {:ok, %{"message_id" => ^reserved_message_id, "inserted" => true}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 parent["conversation_id"],
                 agent_id,
                 reserve_attrs
               )

      assert {:ok, reserved_message} =
               Conversations.get_group_conversation_message(
                 group_id,
                 parent["conversation_id"],
                 reserved_message_id
               )

      assert reserved_message["owner_inline_task_refs_v1"] == [
               canonical_inline_ref
             ]
    end

    test "send_message rejects untrusted inline Task targets",
         %{group_id: group_id, agent_id: agent_id} do
      parent = seed_group_conversation(group_id, agent_id, %{"title" => "Parent chat"})
      non_task = seed_group_conversation(group_id, agent_id, %{"title" => "Not a Task"})

      assert {:error, "inline Task conversation_ref must target an agent_task"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => [
                   %{
                     "type" => "conversation_ref",
                     "conversation_id" => non_task["conversation_id"],
                     "kind" => "agent_task",
                     "presentation" => "inline"
                   }
                 ]
               })

      assert {:error, "inline Task conversation_ref is unavailable"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => [
                   %{
                     "type" => "conversation_ref",
                     "conversation_id" => Ids.new_conversation_id(),
                     "kind" => "agent_task",
                     "presentation" => "inline"
                   }
                 ]
               })

      assert {:error, "inline Task conversation_ref.kind must be agent_task"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => [
                   %{
                     "type" => "conversation_ref",
                     "conversation_id" => non_task["conversation_id"],
                     "kind" => "user_chat",
                     "presentation" => "inline"
                   }
                 ]
               })

      task =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Bounded refs"
        })

      ref = %{
        "type" => "conversation_ref",
        "conversation_id" => task["conversation_id"],
        "kind" => "agent_task",
        "presentation" => "inline"
      }

      assert {:error, "content exceeds the 16 inline Task reference limit"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => List.duplicate(ref, 17)
               })

      assert {:ok, []} =
               Conversations.list_group_conversation_messages(
                 group_id,
                 parent["conversation_id"]
               )
    end

    test "send_message validates block-level agent_task refs for Task lists",
         %{group_id: group_id, agent_id: agent_id} do
      parent = seed_group_conversation(group_id, agent_id, %{"title" => "Parent chat"})
      non_task = seed_group_conversation(group_id, agent_id, %{"title" => "Not a Task"})

      tasks =
        for index <- 1..10 do
          seed_group_conversation(group_id, agent_id, %{
            "kind" => "agent_task",
            "title" => "Task #{index}"
          })
        end

      block_refs =
        Enum.map(tasks, fn task ->
          %{
            "type" => "conversation_ref",
            "conversation_id" => task["conversation_id"],
            "kind" => "agent_task"
          }
        end)

      count_conv_reads = fn refs ->
        owner = self()
        handler = {__MODULE__, make_ref()}

        :ok =
          :telemetry.attach(
            handler,
            [:salix_store, :repo, :query],
            fn _, _, metadata, _ ->
              if self() == owner and is_binary(metadata.query) and
                   String.contains?(metadata.query, "FROM salix_conversations") do
                send(owner, {:conv_read, metadata.query})
              end
            end,
            nil
          )

        try do
          assert {:ok, %{"sent" => true}} =
                   call(agent_id, "internal", "internal.send_message", "internal", %{
                     "conversation_id" => parent["conversation_id"],
                     "content" => [
                       %{"type" => "text", "text" => "Here are the #{length(refs)} recent tasks:"}
                       | refs
                     ]
                   })
        after
          :telemetry.detach(handler)
        end

        Stream.repeatedly(fn ->
          receive do
            {:conv_read, q} -> q
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(&(&1 != nil))
        |> length()
      end

      reads_3 = count_conv_reads.(Enum.take(block_refs, 3))
      reads_10 = count_conv_reads.(block_refs)
      assert reads_3 == reads_10

      assert {:error, "conversation_ref.presentation must be omitted or \"inline\""} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => [
                   %{
                     "type" => "conversation_ref",
                     "conversation_id" => hd(tasks)["conversation_id"],
                     "kind" => "agent_task",
                     "presentation" => "list"
                   }
                 ]
               })

      assert {:error, "Task conversation_ref must target an agent_task"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => [
                   %{
                     "type" => "conversation_ref",
                     "conversation_id" => non_task["conversation_id"],
                     "kind" => "agent_task"
                   }
                 ]
               })

      assert {:error, "Task conversation_ref is unavailable"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => [
                   %{
                     "type" => "conversation_ref",
                     "conversation_id" => Ids.new_conversation_id(),
                     "kind" => "agent_task"
                   }
                 ]
               })

      assert {:error, "content exceeds the 24 Task reference limit"} =
               call(agent_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => parent["conversation_id"],
                 "content" => List.duplicate(hd(block_refs), 25)
               })
    end

    test "update_conversation changes Task status without a control Message", %{
      tenant: tenant,
      group_id: group_id,
      agent_id: delegator_id
    } do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Completion worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      worker_id = worker["agent_id"]
      command = "Build the requested artifact"

      task_attrs = %{
        "content" => command,
        "client_request_id" => "provider-completion-task"
      }

      assert {:ok, conversation_id} =
               ConversationServer.reserve_task_conversation_id(
                 group_id,
                 delegator_id,
                 worker_id,
                 task_attrs
               )

      assert {:ok, %{"conversation_id" => ^conversation_id}} =
               SalixIM.TaskConversationInput.create_with_id(
                 group_id,
                 conversation_id,
                 delegator_id,
                 worker_id,
                 task_attrs
                 |> Map.put("schedule", %{"schedule_id" => nil, "command" => command})
                 |> Map.put("initial_message_attrs", %{
                   "kind" => "message",
                   "actor_type" => "agent",
                   "agent_id" => delegator_id,
                   "content" => command,
                   "metadata" => %{"message_type" => "task_command"},
                   "client_request_id" => "delegate-task-" <> conversation_id
                 })
               )

      assert {:ok, initial_messages} =
               Conversations.list_group_conversation_messages(group_id, conversation_id)

      assert length(initial_messages) == 1

      assert {:ok, %{"inserted" => true, "message_id" => message_id}} =
               call(
                 worker_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{
                   "conversation_id" => conversation_id,
                   "request_id" => "provider-worker-result",
                   "content" => [%{"type" => "text", "text" => "The artifact is ready."}]
                 }
               )

      assert {:error, "operation is not authorized for this agent role"} =
               call(
                 worker_id,
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 %{
                   "conversation_id" => conversation_id,
                   "status" => "ready_for_review"
                 }
               )

      assert {:ok,
              %{
                "conversation_id" => ^conversation_id,
                "status" => "ready_for_review",
                "updated" => true,
                "updated_at" => review_version
              }} =
               call(
                 delegator_id,
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 %{
                   "conversation_id" => conversation_id,
                   "status" => "ready_for_review"
                 }
               )

      assert is_integer(review_version) and review_version > 0

      assert {:ok, task} = Conversations.get_group_conversation(group_id, conversation_id)
      assert task["status"] == "ready_for_review"
      refute Map.has_key?(task, "task_completion")
      refute Map.has_key?(task, "task_last_command_seq")

      assert {:ok, messages_after_update} =
               Conversations.list_group_conversation_messages(group_id, conversation_id)

      assert Enum.map(messages_after_update, & &1["message_id"]) ==
               Enum.map(initial_messages, & &1["message_id"]) ++ [message_id]

      assert {:ok,
              %{
                "inserted" => true,
                "task_status_notice" => %{
                  "status" => "ready_for_review",
                  "message" => review_notice
                }
              }} =
               call(
                 delegator_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{
                   "conversation_id" => conversation_id,
                   "request_id" => "provider-task-follow-up",
                   "content" => [%{"type" => "text", "text" => "Please add keyboard controls."}]
                 }
               )

      assert review_notice =~ "ready_for_review"
      assert review_notice =~ "status=completed"

      assert {:ok, worker_review_send} =
               call(
                 worker_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{
                   "conversation_id" => conversation_id,
                   "request_id" => "provider-worker-in-review",
                   "content" => [%{"type" => "text", "text" => "Worker reply while in review."}]
                 }
               )

      refute Map.has_key?(worker_review_send, "task_status_notice")

      assert {:ok, unchanged_status} =
               Conversations.get_group_conversation(group_id, conversation_id)

      assert unchanged_status["status"] == "ready_for_review"

      assert {:error, "operation is not authorized for this agent role"} =
               call(worker_id, "internal", "internal.update_conversation", "internal", %{
                 "conversation_id" => conversation_id,
                 "status" => "completed"
               })

      for status <- ~w(completed completed active completed) do
        assert {:ok, %{"status" => ^status}} =
                 call(delegator_id, "internal", "internal.update_conversation", "internal", %{
                   "conversation_id" => conversation_id,
                   "status" => status
                 })
      end

      assert {:ok, %{"inserted" => true}} =
               call(delegator_id, "internal", "internal.send_message", "internal", %{
                 "conversation_id" => conversation_id,
                 "content" => [%{"type" => "text", "text" => "Correct the same delivery."}]
               })

      assert {:ok, %{"status" => "completed"}} =
               Conversations.get_group_conversation(group_id, conversation_id)
    end

    @tag :message_replies
    test "reply targets support Router and distinct Workers and reject another conversation",
         %{group_id: group_id, agent_id: router_id, tenant: tenant} do
      workers =
        for name <- ["Reply worker A", "Reply worker B"] do
          {:ok, worker} =
            create_control_agent(
              %{"name" => name, "group_id" => group_id, "role" => "worker"},
              tenant
            )

          worker["agent_id"]
        end

      participants =
        for id <- [router_id | workers] do
          %{
            "actor_type" => "agent",
            "agent_id" => id,
            "role_label" => if(id == router_id, do: "router", else: "worker"),
            "state" => "active",
            "notification_filter" => %{"messages" => "none", "statuses" => "none"}
          }
        end

      conversation =
        seed_group_conversation(group_id, router_id, %{"participants" => participants})

      cid = conversation["conversation_id"]

      send_message = fn actor, conversation_id, target, key ->
        call(actor, "internal", "internal.send_message", "internal", %{
          "conversation_id" => conversation_id,
          "reply_to_message_id" => target,
          "request_id" => key,
          "content" => [%{"type" => "text", "text" => key}],
          "delivery_filter" => %{"participant_ids" => []}
        })
      end

      assert {:ok, %{"message_id" => root_id}} = send_message.(router_id, cid, nil, "root")
      [worker_a, worker_b] = workers
      assert {:ok, %{"message_id" => a_id}} = send_message.(worker_a, cid, root_id, "worker-a")
      assert {:ok, %{"message_id" => b_id}} = send_message.(worker_b, cid, a_id, "worker-b")

      assert {:ok, %{"message_id" => router_reply_id}} =
               send_message.(router_id, cid, b_id, "router-reply")

      assert {:ok, %{"message_id" => sibling_id}} =
               send_message.(worker_b, cid, root_id, "root-sibling")

      for {id, target} <- [
            {root_id, nil},
            {a_id, root_id},
            {b_id, a_id},
            {router_reply_id, b_id},
            {sibling_id, root_id}
          ] do
        assert {:ok, message} = Conversations.get_group_conversation_message(group_id, cid, id)
        assert message["reply_to_message_id"] == target
        assert message["thread_root_message_id"] == root_id
      end

      {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(group_id, cid)
      SystemsRuntime.Server.stop(owner)

      assert {:ok, %{"message_id" => ^b_id}} = send_message.(worker_b, cid, a_id, "worker-b")

      assert {:ok, tail} =
               Conversations.list_group_conversation_messages(group_id, cid, tail: 2)

      assert length(tail) == 2
      assert Enum.all?(tail, &(&1["thread_root_message_id"] == root_id))
      refute Enum.any?(tail, &(&1["message_id"] in [root_id, a_id]))

      assert {:error,
              {:bad_request, "thread_root_message_id is assigned by the conversation owner"}} =
               ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 cid,
                 router_id,
                 %{
                   "content" => "A caller must not choose thread ownership.",
                   "reply_to_message_id" => a_id,
                   "thread_root_message_id" => b_id,
                   "delivery_filter" => %{"participant_ids" => []}
                 }
               )

      reserved_attrs = %{
        "actor_type" => "agent",
        "agent_id" => router_id,
        "content" => "Reserved standalone root",
        "idempotency_key" => "reserved-thread",
        "delivery_filter" => %{"participant_ids" => []}
      }

      assert {:ok, %{"message_id" => reserved_id}} =
               ConversationServer.reserve_group_conversation_message(
                 group_id,
                 cid,
                 reserved_attrs
               )

      assert {:ok, %{"message_id" => ^reserved_id}} =
               ConversationServer.append_group_conversation_message(group_id, cid, reserved_attrs)

      assert {:ok, %{"thread_root_message_id" => ^reserved_id}} =
               Conversations.get_group_conversation_message(group_id, cid, reserved_id)

      foreign = seed_group_conversation(group_id, router_id, %{})

      assert {:ok, %{"message_id" => foreign_id}} =
               send_message.(router_id, foreign["conversation_id"], nil, "foreign")

      assert {:error, "reply_to_message_id must refer to a message in this conversation"} =
               send_message.(worker_a, cid, foreign_id, "wrong-conversation")
    end

    test "Worker milestones are recorded for people without waking the Router",
         %{group_id: group_id, agent_id: router_id, tenant: tenant} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Milestone worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      participants =
        for {id, role} <- [{router_id, "router"}, {worker["agent_id"], "worker"}] do
          %{
            "actor_type" => "agent",
            "agent_id" => id,
            "role_label" => role,
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          }
        end

      cid =
        seed_group_conversation(group_id, router_id, %{"participants" => participants})[
          "conversation_id"
        ]

      send = fn content ->
        call(worker["agent_id"], "internal", "internal.send_message", "internal", %{
          "conversation_id" => cid,
          "content" => content
        })
      end

      stored = fn message_id ->
        {:ok, message} = Conversations.get_group_conversation_message(group_id, cid, message_id)
        message
      end

      milestone = &%{"type" => "milestone", "title" => &1}

      # Steps finished together are recorded together, for people only.
      assert {:ok, %{"message_id" => alone_id}} =
               send.([milestone.("  Wrote the invite\n for Alice "), milestone.("Wrote Bob's")])

      alone = stored.(alone_id)

      assert alone["content"] == [
               milestone.("Wrote the invite for Alice"),
               milestone.("Wrote Bob's")
             ]

      assert alone["delivery_filter"] == %{"participant_ids" => []}

      # Beside a result the Message reaches the Router as usual.
      assert {:ok, %{"message_id" => result_id}} =
               send.([
                 %{"type" => "text", "text" => "Sent to A, B and C."},
                 milestone.("Sent the emails")
               ])

      result = stored.(result_id)

      assert result["content"] == [
               milestone.("Sent the emails"),
               %{"type" => "text", "text" => "Sent to A, B and C."}
             ]

      assert result["delivery_filter"] == nil

      assert {:error, "Each milestone title must be one line of 1 to 80 characters"} =
               send.([milestone.(String.duplicate("x", 81))])

      assert {:error, "A Message carries at most 20 milestones"} =
               send.(Enum.map(1..21, &milestone.("Step #{&1}")))

      assert {:error, {:bad_request, "Only an Agent can record a milestone"}} =
               SalixIM.ConversationMessage.prepare(%{
                 "kind" => "message",
                 "actor_type" => "user",
                 "user_id" => "current",
                 "content" => [milestone.("Not mine")]
               })
    end

    test "every Agent append records milestone-only Messages for people, not only the send tool",
         %{group_id: group_id, agent_id: router_id} do
      cid = seed_group_conversation(group_id, router_id, %{})["conversation_id"]

      assert {:ok, %{"message_id" => message_id}} =
               SalixIM.ConversationServer.append_group_conversation_agent_message(
                 group_id,
                 cid,
                 router_id,
                 %{
                   "kind" => "message",
                   "actor_type" => "agent",
                   "agent_id" => router_id,
                   "content" => [
                     %{"type" => "milestone", "title" => " Read the\nrequest "}
                   ]
                 }
               )

      {:ok, message} = Conversations.get_group_conversation_message(group_id, cid, message_id)
      assert message["content"] == [%{"type" => "milestone", "title" => "Read the request"}]
      assert message["delivery_filter"] == %{"participant_ids" => []}
    end

    test "a Router's Message that hands a Task a request made elsewhere is marked for its Activity",
         %{group_id: group_id, agent_id: router_id} do
      participants = [
        %{
          "actor_type" => "agent",
          "agent_id" => router_id,
          "role_label" => "delegator",
          "state" => "active",
          "notification_filter" => %{"messages" => "all", "statuses" => "none"}
        }
      ]

      task_id =
        seed_group_conversation(group_id, router_id, %{
          "kind" => "agent_task",
          "participants" => participants
        })["conversation_id"]

      home_id = seed_group_conversation(group_id, router_id, %{})["conversation_id"]

      {:ok, %{"message_id" => request_id}} =
        SalixIM.ConversationServer.append_group_conversation_message(group_id, home_id, %{
          "actor_type" => "user",
          "user_id" => "current",
          "content" => "Rewrite the invites for a smaller room.",
          "delivery_filter" => %{"participant_ids" => []}
        })

      {:ok, request} = Conversations.get_group_conversation_message(group_id, home_id, request_id)

      {:ok, home_source} =
        SalixIM.ConversationSourceIdentity.encode(home_id, request_id, request["participant_id"])

      send = fn text, tool_context ->
        {:ok, %{"message_id" => message_id}} =
          call(
            router_id,
            "internal",
            "internal.send_message",
            "internal",
            %{"conversation_id" => task_id, "content" => [%{"type" => "text", "text" => text}]},
            %{"tool_context" => tool_context}
          )

        {:ok, message} =
          Conversations.get_group_conversation_message(group_id, task_id, message_id)

        message
      end

      # Woken by a person's Message in Home: it hands the Task a request.
      handed_in =
        send.("Rewrite the invites.", %{
          "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => home_source}
        })

      assert handed_in["metadata"]["task_request"] == true

      # Woken by a Message of the Task itself: it answers that Message.
      {:ok, task_source} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          handed_in["message_id"],
          handed_in["participant_id"]
        )

      answer =
        send.("On it.", %{
          "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_source}
        })

      assert answer["reply_to_message_id"] == handed_in["message_id"]
      refute Map.has_key?(answer["metadata"], "task_request")

      # Without a waking delivery, such as on a timer, it hands in nothing.
      own = send.("Checking the room size.", %{})
      refute Map.has_key?(own["metadata"], "task_request")
    end

    @tag :message_replies
    test "single-Task wake replying to user_chat links parent or follow-up",
         %{group_id: group_id, agent_id: router_id, tenant: tenant} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Task reply worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      worker_id = worker["agent_id"]

      home_participants =
        for user_id <- ["current", "other"] do
          %{
            "actor_type" => "user",
            "user_id" => user_id,
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          }
        end

      router_participant = %{
        "actor_type" => "agent",
        "agent_id" => router_id,
        "role_label" => "agent",
        "state" => "active",
        "notification_filter" => %{"messages" => "all", "statuses" => "none"}
      }

      home_id =
        seed_group_conversation(group_id, router_id, %{
          "participants" => [router_participant | home_participants]
        })["conversation_id"]

      {:ok, %{"participants" => home_participants}} =
        Conversations.list_group_conversation_participants(group_id, home_id, limit: 20)

      home_router = Enum.find(home_participants, &(&1["agent_id"] == router_id))
      home_router_ptp = home_router["participant_id"]

      append_home_message = fn user_id, text ->
        {:ok, %{"message_id" => msg_id}} =
          SalixIM.ConversationServer.append_group_conversation_message(group_id, home_id, %{
            "actor_type" => "user",
            "user_id" => user_id,
            "content" => text,
            "delivery_filter" => %{"participant_ids" => []}
          })

        {:ok, msg} = Conversations.get_group_conversation_message(group_id, home_id, msg_id)
        msg
      end

      append_home_user = fn text -> append_home_message.("current", text) end
      home_origin = append_home_user.("Generate two light-mode screenshots.")
      home_other = append_home_message.("other", "Does the private extension need review?")

      task_participants = [
        %{
          "actor_type" => "user",
          "user_id" => "current",
          "state" => "active",
          "notification_filter" => %{"messages" => "all", "statuses" => "none"}
        },
        %{
          "actor_type" => "agent",
          "agent_id" => router_id,
          "role_label" => "delegator",
          "state" => "active",
          "notification_filter" => %{"messages" => "all", "statuses" => "none"}
        },
        %{
          "actor_type" => "agent",
          "agent_id" => worker_id,
          "role_label" => "worker",
          "state" => "active",
          "notification_filter" => %{"messages" => "all", "statuses" => "none"}
        }
      ]

      task_id =
        seed_group_conversation(group_id, router_id, %{
          "kind" => "agent_task",
          "participants" => task_participants,
          "source_refs" => %{
            "parent_conversation_id" => home_id,
            "parent_message_id" => home_origin["message_id"]
          }
        })["conversation_id"]

      {:ok, %{"participants" => seeded_participants}} =
        Conversations.list_group_conversation_participants(group_id, task_id, limit: 20)

      delegator_ptp =
        Enum.find(seeded_participants, &(&1["role_label"] == "delegator"))["participant_id"]

      # Initial Task brief (seq 1)
      {:ok, %{"message_id" => _brief_id}} =
        SalixIM.ConversationServer.append_group_conversation_agent_message(
          group_id,
          task_id,
          router_id,
          %{
            "content" => "Generate two light-mode screenshots.",
            "delivery_filter" => %{"participant_ids" => []}
          }
        )

      append_worker_msg = fn attrs ->
        base = %{
          "content" => "Worker update",
          "delivery_filter" => %{"participant_ids" => []}
        }

        {:ok, %{"message_id" => msg_id}} =
          SalixIM.ConversationServer.append_group_conversation_agent_message(
            group_id,
            task_id,
            worker_id,
            Map.merge(base, attrs)
          )

        {:ok, msg} = Conversations.get_group_conversation_message(group_id, task_id, msg_id)
        msg
      end

      send_internal = fn cid, params, tool_context ->
        {:ok, %{"message_id" => message_id}} =
          call(
            router_id,
            "internal",
            "internal.send_message",
            "internal",
            Map.put(params, "conversation_id", cid),
            %{"tool_context" => tool_context}
          )

        {:ok, message} = Conversations.get_group_conversation_message(group_id, cid, message_id)
        message
      end

      # 1. Initial standalone Station/Sandbox reply (answered_through_seq: 1) links to home_origin.
      worker_initial =
        append_worker_msg.(%{
          "content" => "Screenshots ready.",
          "metadata" => %{"answered_through_seq" => 1}
        })

      {:ok, task_src_1} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          worker_initial["message_id"],
          delegator_ptp
        )

      delivered_1 =
        send_internal.(
          home_id,
          %{"content" => [%{"type" => "text", "text" => "Here are the screenshots."}]},
          %{"acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_1}}
        )

      assert delivered_1["reply_to_message_id"] == home_origin["message_id"]
      assert delivered_1["thread_root_message_id"] == home_origin["message_id"]

      # 2. Home follow-up handed into the Task records both task_request and task_request_origin.
      home_followup = append_home_user.("Also make the corners slightly rounder.")

      {:ok, home_followup_src} =
        SalixIM.ConversationSourceIdentity.encode(
          home_id,
          home_followup["message_id"],
          home_router_ptp
        )

      handed_in =
        send_internal.(
          task_id,
          %{"content" => [%{"type" => "text", "text" => "Make corners rounder."}]},
          %{
            "acting" => %{
              "kind" => "source",
              "origin" => %{},
              "source_message_id" => home_followup_src
            }
          }
        )

      assert handed_in["metadata"]["task_request"] == true

      assert handed_in["metadata"]["task_request_origin"] == %{
               "conversation_id" => home_id,
               "message_id" => home_followup["message_id"]
             }

      # 2a. Salix Worker reply with explicit reply_to_message_id links back to home_followup.
      worker_salix =
        append_worker_msg.(%{
          "content" => "Updated the radius.",
          "reply_to_message_id" => handed_in["message_id"]
        })

      {:ok, task_src_2a} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          worker_salix["message_id"],
          delegator_ptp
        )

      delivered_2a =
        send_internal.(
          home_id,
          %{"content" => [%{"type" => "text", "text" => "Corners updated."}]},
          %{
            "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_2a}
          }
        )

      assert delivered_2a["reply_to_message_id"] == home_followup["message_id"]
      assert delivered_2a["thread_root_message_id"] == home_followup["message_id"]

      # 2b. Coding Sandbox / Station Worker standalone reply with answered_through_seq links back to home_followup.
      worker_station =
        append_worker_msg.(%{
          "content" => "Re-rendered with rounder corners.",
          "metadata" => %{"answered_through_seq" => handed_in["seq"]}
        })

      {:ok, task_src_2b} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          worker_station["message_id"],
          delegator_ptp
        )

      delivered_2b =
        send_internal.(
          home_id,
          %{"content" => [%{"type" => "text", "text" => "New render ready."}]},
          %{
            "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_2b}
          }
        )

      assert delivered_2b["reply_to_message_id"] == home_followup["message_id"]

      # 2c. Standalone progress post without answered_through_seq resolves via bounded seq scan.
      worker_progress = append_worker_msg.(%{"content" => "Uploading assets now."})

      {:ok, task_src_2c} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          worker_progress["message_id"],
          delegator_ptp
        )

      delivered_2c =
        send_internal.(
          home_id,
          %{"content" => [%{"type" => "text", "text" => "Uploading now."}]},
          %{
            "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_2c}
          }
        )

      assert delivered_2c["reply_to_message_id"] == home_followup["message_id"]

      # 2d. Explicit answered_through_seq: 0 skips follow-up scan and falls back to home_origin.
      worker_seq_zero =
        append_worker_msg.(%{
          "content" => "Background status update.",
          "metadata" => %{"answered_through_seq" => 0}
        })

      {:ok, task_src_zero} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          worker_seq_zero["message_id"],
          delegator_ptp
        )

      delivered_zero =
        send_internal.(
          home_id,
          %{"content" => [%{"type" => "text", "text" => "Background update."}]},
          %{
            "acting" => %{
              "kind" => "source",
              "origin" => %{},
              "source_message_id" => task_src_zero
            }
          }
        )

      assert delivered_zero["reply_to_message_id"] == home_origin["message_id"]

      # 3. Router answering a Worker question inside the Task with reply_to_message_id
      # still records task_request_origin (without task_request) so the Worker's answer links back.
      home_answer = append_home_user.("Use option B.")

      {:ok, home_answer_src} =
        SalixIM.ConversationSourceIdentity.encode(
          home_id,
          home_answer["message_id"],
          home_router_ptp
        )

      handed_in_reply =
        send_internal.(
          task_id,
          %{
            "reply_to_message_id" => worker_salix["message_id"],
            "content" => [%{"type" => "text", "text" => "User picked option B."}]
          },
          %{
            "acting" => %{
              "kind" => "source",
              "origin" => %{},
              "source_message_id" => home_answer_src
            }
          }
        )

      refute Map.has_key?(handed_in_reply["metadata"], "task_request")

      assert handed_in_reply["metadata"]["task_request_origin"] == %{
               "conversation_id" => home_id,
               "message_id" => home_answer["message_id"]
             }

      worker_after_answer =
        append_worker_msg.(%{
          "content" => "Applied option B.",
          "reply_to_message_id" => handed_in_reply["message_id"]
        })

      {:ok, task_src_3} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          worker_after_answer["message_id"],
          delegator_ptp
        )

      delivered_3 =
        send_internal.(
          home_id,
          %{"content" => [%{"type" => "text", "text" => "Option B applied."}]},
          %{"acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_3}}
        )

      assert delivered_3["reply_to_message_id"] == home_answer["message_id"]

      # 4. Direct user message typed inside the Task stops climbing and falls back to home_origin.
      {:ok, %{"message_id" => direct_task_user_id}} =
        SalixIM.ConversationServer.append_group_conversation_message(group_id, task_id, %{
          "actor_type" => "user",
          "user_id" => "current",
          "content" => "Direct comment inside the Task",
          "delivery_filter" => %{"participant_ids" => []}
        })

      worker_after_direct =
        append_worker_msg.(%{
          "content" => "Handled direct comment.",
          "reply_to_message_id" => direct_task_user_id
        })

      {:ok, task_src_4} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          worker_after_direct["message_id"],
          delegator_ptp
        )

      delivered_4 =
        send_internal.(
          home_id,
          %{"content" => [%{"type" => "text", "text" => "Direct comment handled."}]},
          %{"acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_4}}
        )

      assert delivered_4["reply_to_message_id"] == home_origin["message_id"]

      # 5. Explicit reply_to_message_id (null or another canonical ID) overrides the default.
      standalone =
        send_internal.(
          home_id,
          %{
            "reply_to_message_id" => nil,
            "content" => [%{"type" => "text", "text" => "Independent notice."}]
          },
          %{"acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_1}}
        )

      assert is_nil(standalone["reply_to_message_id"])
      assert standalone["thread_root_message_id"] == standalone["message_id"]

      explicit =
        send_internal.(
          home_id,
          %{
            "reply_to_message_id" => home_other["message_id"],
            "content" => [%{"type" => "text", "text" => "Explicit target."}]
          },
          %{"acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_src_1}}
        )

      assert explicit["reply_to_message_id"] == home_other["message_id"]

      worker_ptp =
        Enum.find(seeded_participants, &(&1["role_label"] == "worker"))["participant_id"]

      {:ok, worker_source} =
        SalixIM.ConversationSourceIdentity.encode(task_id, handed_in["message_id"], worker_ptp)

      body =
        "The report includes the revised figures and next steps. "
        |> String.duplicate(48)
        |> String.trim_trailing()

      assert {:ok, %{"message_id" => draft_id}} =
               call(
                 worker_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{
                   "conversation_id" => task_id,
                   "content" => [%{"type" => "text", "text" => body <> "\n"}]
                 },
                 %{"tool_context" => %{"source_message_ids" => [worker_source]}}
               )

      note =
        append_worker_msg.(%{
          "content" => "Internal note.",
          "metadata" => %{"answered_through_seq" => 0}
        })

      assert {:ok, draft} =
               Conversations.get_group_conversation_message(group_id, task_id, draft_id)

      session_id = Ids.new_session_id()
      assert {:ok, task} = Conversations.get_group_conversation(group_id, task_id)

      delegator = Enum.find(seeded_participants, &(&1["participant_id"] == delegator_ptp))
      assert {:ok, home} = Conversations.get_group_conversation(group_id, home_id)

      agent_input = fn conversation, message, receiver, input_id ->
        receiver = Map.put(receiver, "payload", %{"session_id" => session_id})

        record =
          conversation
          |> SalixIM.ConversationMessage.delivery_record(message, receiver, message["created_at"])
          |> Map.put("participant_agent_id", router_id)

        assert {:ok, ^router_id, payload, opts} =
                 SalixIM.ConversationDelivery.materialize_agent(record)

        %{
          id: input_id,
          role: payload.role,
          content: payload.content,
          source_message_id: opts[:source_message_id],
          trusted_origin: payload.trusted_origin
        }
      end

      new_question = append_home_user.("Can you also prepare a dark-mode version?")
      other_question = append_home_message.("other", "When will the extension be ready?")

      acked_input = agent_input.(home, home_followup, home_router, 1)
      draft_input = agent_input.(task, draft, delegator, 2)
      note_input = agent_input.(task, note, delegator, 3)
      new_question_input = agent_input.(home, new_question, home_router, 4)
      other_input = agent_input.(home, other_question, home_router, 5)
      mixed_inputs = [draft_input, note_input, new_question_input, other_input]

      previous_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SalixIM.Provider)
      on_exit(fn -> restore(:salix_agent, :im_provider_mod, previous_provider) end)

      runtime =
        router_id
        |> internal_send_context(group_id, "deliver-task-text")
        |> Map.merge(%{
          session_id: session_id,
          tenant_id: tenant,
          llm_tool_envelope: true
        })
        |> SalixAgent.TestSupport.with_plugin_projection()

      disclosure = SalixAgent.ToolDisclosure.materialize("router", :internal, runtime)

      reply_params = %{
        "connect_id" => "internal",
        "conversation_id" => home_id,
        "content" => [],
        "task_message_text" => %{"message_id" => draft_id, "insert_at" => 0},
        "request_id" => "deliver-report"
      }

      send_draft = fn params, inputs, compacted_through ->
        snapshot =
          SalixAgent.InternalSession.open(%{
            messages: [acked_input | inputs],
            last_ack_message_id: acked_input.id,
            compacted_through: compacted_through
          })

        sources = Enum.map(inputs, & &1.source_message_id)

        ctx =
          Map.merge(runtime, %{
            tool_disclosure: disclosure,
            source_message_ids: sources,
            trusted_origins:
              SalixAgent.InternalSession.current_turn_trusted_origins(snapshot, sources)
          })

        envelope = %{
          id: params["request_id"],
          name: "call",
          args: %{"tool" => "im_api.internal.send_message", "params" => params}
        }

        case SalixAgent.SessionToolDispatch.execute_with_async_window([envelope], ctx, snapshot) do
          {[result], []} ->
            result

          {[_running], [pending]} ->
            assert {:ok, result} =
                     SalixAgent.DependencyJob.yield(
                       pending.dependency_job,
                       ExUnit.configuration()[:assert_receive_timeout]
                     )

            result
        end
      end

      delivered_result = send_draft.(reply_params, mixed_inputs, 0)

      refute delivered_result.error

      assert %{"message_id" => delivered_id, "inserted" => true} =
               Jason.decode!(delivered_result.content)

      assert {:ok, delivered} =
               Conversations.get_group_conversation_message(group_id, home_id, delivered_id)

      assert delivered["reply_to_message_id"] == home_followup["message_id"]

      assert delivered["content"] == [%{"type" => "text", "text" => body}]

      retry = send_draft.(reply_params, mixed_inputs, 0)
      refute retry.error

      assert %{"message_id" => ^delivered_id, "inserted" => false} =
               Jason.decode!(retry.content)

      single_user_result =
        send_draft.(
          %{reply_params | "request_id" => "deliver-report-with-followup"},
          [draft_input, note_input, new_question_input],
          0
        )

      refute single_user_result.error

      assert %{"message_id" => single_user_message_id, "inserted" => true} =
               Jason.decode!(single_user_result.content)

      assert {:ok, single_user_message} =
               Conversations.get_group_conversation_message(
                 group_id,
                 home_id,
                 single_user_message_id
               )

      assert single_user_message["reply_to_message_id"] == home_followup["message_id"]
      assert single_user_message["content"] == [%{"type" => "text", "text" => body}]

      reject = fn params, inputs, compacted_through ->
        result = send_draft.(params, inputs, compacted_through)
        assert result.error
        assert result.content =~ "Use task_message_text only for a complete Worker message"
      end

      reject.(%{reply_params | "request_id" => "unseen-report"}, [note_input], 0)

      reject.(
        %{reply_params | "request_id" => "compacted-report"},
        [draft_input, note_input],
        draft_input.id
      )

      shortened = %{draft_input | content: String.slice(body, 0, 60)}
      reject.(%{reply_params | "request_id" => "partial-report"}, [shortened], 0)

      unrelated_home = seed_group_conversation(group_id, router_id, %{})["conversation_id"]

      reject.(
        %{reply_params | "conversation_id" => unrelated_home, "request_id" => "wrong-chat"},
        [draft_input],
        0
      )

      wrong_parent =
        reply_params
        |> Map.put("request_id", "wrong-parent")
        |> Map.put("reply_to_message_id", home_other["message_id"])

      reject.(wrong_parent, [draft_input], 0)
    end

    @tag :message_replies
    test "mixed wake or unsafe target fails open on Task parent reply target",
         %{group_id: group_id, agent_id: router_id, tenant: tenant} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Task failopen worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      worker_id = worker["agent_id"]
      home_id = seed_group_conversation(group_id, router_id, %{})["conversation_id"]
      other_home_id = seed_group_conversation(group_id, router_id, %{})["conversation_id"]

      {:ok, %{"message_id" => home_origin_id}} =
        SalixIM.ConversationServer.append_group_conversation_message(group_id, home_id, %{
          "actor_type" => "user",
          "user_id" => "current",
          "content" => "Origin request",
          "delivery_filter" => %{"participant_ids" => []}
        })

      {:ok, %{"participants" => home_participants}} =
        Conversations.list_group_conversation_participants(group_id, home_id, limit: 20)

      home_router_ptp =
        Enum.find(home_participants, &(&1["agent_id"] == router_id))["participant_id"]

      {:ok, %{"message_id" => question_msg_id}} =
        SalixIM.ConversationServer.append_group_conversation_agent_message(
          group_id,
          home_id,
          router_id,
          %{
            "content" => "Question card",
            "metadata" => %{"station_task_question" => %{"id" => "q1"}},
            "delivery_filter" => %{"participant_ids" => []}
          }
        )

      seed_task = fn parent_msg_id ->
        task_id =
          seed_group_conversation(group_id, router_id, %{
            "kind" => "agent_task",
            "participants" => [
              %{
                "actor_type" => "agent",
                "agent_id" => router_id,
                "role_label" => "delegator",
                "state" => "active",
                "notification_filter" => %{"messages" => "all", "statuses" => "none"}
              },
              %{
                "actor_type" => "agent",
                "agent_id" => worker_id,
                "role_label" => "worker",
                "state" => "active",
                "notification_filter" => %{"messages" => "all", "statuses" => "none"}
              }
            ],
            "source_refs" => %{
              "parent_conversation_id" => home_id,
              "parent_message_id" => parent_msg_id
            }
          })["conversation_id"]

        {:ok, %{"participants" => ptps}} =
          Conversations.list_group_conversation_participants(group_id, task_id, limit: 10)

        delegator_ptp = Enum.find(ptps, &(&1["role_label"] == "delegator"))["participant_id"]

        {:ok, %{"message_id" => worker_msg_id}} =
          SalixIM.ConversationServer.append_group_conversation_agent_message(
            group_id,
            task_id,
            worker_id,
            %{
              "content" => "Done",
              "delivery_filter" => %{"participant_ids" => []}
            }
          )

        {:ok, source} =
          SalixIM.ConversationSourceIdentity.encode(task_id, worker_msg_id, delegator_ptp)

        source
      end

      task_a_src = seed_task.(home_origin_id)
      task_b_src = seed_task.(home_origin_id)
      missing_target_src = seed_task.(SalixStore.Ids.new_message_id())
      question_target_src = seed_task.(question_msg_id)

      {:ok, home_src} =
        SalixIM.ConversationSourceIdentity.encode(home_id, home_origin_id, home_router_ptp)

      send_to = fn cid, text, tool_context ->
        {:ok, %{"message_id" => msg_id}} =
          call(
            router_id,
            "internal",
            "internal.send_message",
            "internal",
            %{"conversation_id" => cid, "content" => [%{"type" => "text", "text" => text}]},
            %{"tool_context" => tool_context}
          )

        {:ok, msg} = Conversations.get_group_conversation_message(group_id, cid, msg_id)
        msg
      end

      # Mixed wake from two Tasks leaves default reply_to_message_id nil.
      mixed_tasks =
        send_to.(home_id, "Two updates", %{
          "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_b_src},
          "source_message_ids" => [task_a_src, task_b_src]
        })

      assert is_nil(mixed_tasks["reply_to_message_id"])

      # Mixed wake from Home + Task leaves default reply_to_message_id nil when latest is the Task.
      mixed_home_task =
        send_to.(home_id, "Combined update", %{
          "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_a_src},
          "source_message_ids" => [home_src, task_a_src]
        })

      assert is_nil(mixed_home_task["reply_to_message_id"])

      # Sending to a different user_chat than parent_conversation_id leaves reply_to_message_id nil.
      other_chat =
        send_to.(other_home_id, "Other chat", %{
          "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => task_a_src}
        })

      assert is_nil(other_chat["reply_to_message_id"])

      # Missing parent_message_id fails open to nil instead of failing send.
      missing_target =
        send_to.(home_id, "Missing target", %{
          "acting" => %{
            "kind" => "source",
            "origin" => %{},
            "source_message_id" => missing_target_src
          }
        })

      assert is_nil(missing_target["reply_to_message_id"])

      # station_task_question target fails open to nil instead of hitting conflict.
      question_target =
        send_to.(home_id, "Question target", %{
          "acting" => %{
            "kind" => "source",
            "origin" => %{},
            "source_message_id" => question_target_src
          }
        })

      assert is_nil(question_target["reply_to_message_id"])

      # Loop and Schedule wakes suppress parent_message_id fallback for both explicit
      # reply chains and standalone station/sandbox Worker posts.
      {:ok, loop_task} =
        SalixIM.ConversationInput.create_group_conversation(group_id, %{
          "kind" => "agent_task",
          "title" => "Loop suppression",
          "participants" => [
            %{
              "actor_type" => "agent",
              "agent_id" => router_id,
              "role_label" => "delegator",
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"}
            },
            %{
              "actor_type" => "agent",
              "agent_id" => worker_id,
              "role_label" => "worker",
              "state" => "active",
              "notification_filter" => %{"messages" => "none", "statuses" => "none"}
            }
          ],
          "source_refs" => %{
            "parent_conversation_id" => home_id,
            "parent_message_id" => home_origin_id
          }
        })

      loop_task_id = loop_task["conversation_id"]

      {:ok, %{"participants" => loop_ptps}} =
        Conversations.list_group_conversation_participants(group_id, loop_task_id, limit: 10)

      loop_delegator_ptp =
        Enum.find(loop_ptps, &(&1["role_label"] == "delegator"))["participant_id"]

      loop_worker_session_id =
        loop_ptps
        |> Enum.find(&(&1["agent_id"] == worker_id))
        |> get_in(["payload", "session_id"])

      assert {:ok, :created} =
               ConversationServer.task_loop_wake(
                 group_id,
                 loop_task_id,
                 %{
                   "id" => "lop_suppress_1",
                   "agent_id" => worker_id,
                   "session_id" => loop_worker_session_id
                 },
                 %{content: "Loop iteration"},
                 "loop:lop_suppress_1:run-1"
               )

      {:ok, loop_messages} =
        Conversations.list_group_conversation_messages(group_id, loop_task_id)

      loop_wake = List.last(loop_messages)
      loop_wake_id = loop_wake["message_id"]
      loop_wake_seq = loop_wake["seq"]

      {:ok, %{"message_id" => loop_reply_id}} =
        ConversationServer.append_group_conversation_agent_message(
          group_id,
          loop_task_id,
          worker_id,
          %{
            "content" => "Loop reply",
            "reply_to_message_id" => loop_wake_id,
            "delivery_filter" => %{"participant_ids" => []}
          }
        )

      {:ok, %{"message_id" => loop_standalone_id}} =
        ConversationServer.append_group_conversation_agent_message(
          group_id,
          loop_task_id,
          worker_id,
          %{
            "content" => "Loop standalone",
            "metadata" => %{"answered_through_seq" => loop_wake_seq},
            "delivery_filter" => %{"participant_ids" => []}
          }
        )

      sched_id = Ids.new_schedule_id()

      {:ok, sched_task_id} =
        ConversationServer.reserve_task_conversation_id(group_id, router_id, worker_id, %{
          "content" => "Scheduled run",
          "client_request_id" => "sched-suppress-task"
        })

      {:ok, _created} =
        SalixIM.TaskConversationInput.create_with_id(
          group_id,
          sched_task_id,
          router_id,
          worker_id,
          %{
            "content" => "Scheduled run",
            "client_request_id" => "sched-suppress-task",
            "source_refs" => %{
              "parent_conversation_id" => home_id,
              "parent_message_id" => home_origin_id
            },
            "schedule" => %{"schedule_id" => sched_id, "command" => "Scheduled run"},
            "initial_message_attrs" => %{
              "kind" => "message",
              "actor_type" => "agent",
              "agent_id" => router_id,
              "content" => "Scheduled run",
              "metadata" => %{"message_type" => "task_command"},
              "client_request_id" => "delegate-" <> sched_task_id
            }
          }
        )

      {:ok, %{"participants" => sched_ptps}} =
        Conversations.list_group_conversation_participants(group_id, sched_task_id, limit: 10)

      sched_delegator_ptp =
        Enum.find(sched_ptps, &(&1["role_label"] == "delegator"))["participant_id"]

      {:ok, %{"message_id" => schedule_wake_id, "seq" => schedule_wake_seq}} =
        ConversationServer.notify_task_schedule(
          group_id,
          sched_task_id,
          sched_id,
          1_700_000_000_000
        )

      {:ok, %{"message_id" => schedule_reply_id}} =
        ConversationServer.append_group_conversation_agent_message(
          group_id,
          sched_task_id,
          worker_id,
          %{
            "content" => "Schedule reply",
            "reply_to_message_id" => schedule_wake_id,
            "delivery_filter" => %{"participant_ids" => []}
          }
        )

      {:ok, %{"message_id" => schedule_standalone_id}} =
        ConversationServer.append_group_conversation_agent_message(
          group_id,
          sched_task_id,
          worker_id,
          %{
            "content" => "Schedule standalone",
            "metadata" => %{"answered_through_seq" => schedule_wake_seq},
            "delivery_filter" => %{"participant_ids" => []}
          }
        )

      for {task_cid, wake_msg_id, delegator_ptp} <- [
            {loop_task_id, loop_reply_id, loop_delegator_ptp},
            {loop_task_id, loop_standalone_id, loop_delegator_ptp},
            {sched_task_id, schedule_reply_id, sched_delegator_ptp},
            {sched_task_id, schedule_standalone_id, sched_delegator_ptp}
          ] do
        {:ok, src} =
          SalixIM.ConversationSourceIdentity.encode(task_cid, wake_msg_id, delegator_ptp)

        delivered =
          send_to.(home_id, "Periodic update", %{
            "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => src}
          })

        assert is_nil(delivered["reply_to_message_id"])
      end
    end

    @tag :message_replies
    test "thread backfill preserves historical facts and resumes after a database rollback",
         %{group_id: group_id, agent_id: agent_id} do
      conversation = seed_group_conversation(group_id, agent_id, %{})
      cid = conversation["conversation_id"]

      send_message = fn target, key ->
        ConversationServer.append_group_conversation_agent_message(group_id, cid, agent_id, %{
          "content" => key,
          "reply_to_message_id" => target,
          "idempotency_key" => key,
          "delivery_filter" => %{"participant_ids" => []}
        })
      end

      assert {:ok, %{"message_id" => root_id}} = send_message.(nil, "old-root")
      assert {:ok, %{"message_id" => parent_id}} = send_message.(root_id, "old-parent")

      assert {:ok, %{"message_id" => first_child_id, "seq" => first_child_seq}} =
               send_message.(parent_id, "old-child-1")

      %{rows: [[raw_child_payload]]} =
        Repo.query!(
          "SELECT payload FROM salix_conversation_messages WHERE group_id = $1 AND conversation_id = $2 AND message_id = $3",
          [group_id, cid, first_child_id]
        )

      child_template = :erlang.binary_to_term(raw_child_payload, [:safe])
      backfill_scope = SalixIM.ConversationPGStore.new(group_id, cid)

      interior_children =
        for n <- 2..35 do
          key = "old-child-#{n}"
          message_id = Ids.new_message_id()

          record =
            child_template
            |> Map.put("message_id", message_id)
            |> Map.put("seq", first_child_seq + (n - 1))
            |> Map.put("content", [%{"type" => "text", "text" => key}])
            |> Map.put("idempotency_key", key)
            |> Map.put(
              "request_identity",
              SalixIM.ConversationMessage.request_identity(%{"idempotency_key" => key})
            )

          record =
            Map.put(
              record,
              "request_fingerprint",
              SalixIM.ConversationMessage.request_fingerprint(record)
            )

          %{record: record, revision: 1, tombstone: false, archive_first_seq: nil}
        end

      :ok = SalixIM.ConversationPGStore.import_messages!(backfill_scope, interior_children)

      Repo.query!(
        "UPDATE salix_conversations SET message_tail_seq = $3, revision = revision + 1 WHERE group_id = $1 AND conversation_id = $2",
        [group_id, cid, first_child_seq + 34]
      )

      assert {:ok, %{"seq" => 38}} = send_message.(parent_id, "old-child-36")
      {:ok, before} = Conversations.list_group_conversation_messages(group_id, cid, limit: 100)
      legacy = Enum.map(before, &Map.delete(&1, "thread_root_message_id"))
      SalixIM.TestSupport.Fleet.stop_all!()

      assert {:ok, _} =
               Repo.transaction(fn ->
                 for row <- legacy do
                   Repo.query!(
                     "UPDATE salix_conversation_messages SET payload=$4,revision=revision+1,archive_first_seq=NULL WHERE group_id=$1 AND conversation_id=$2 AND message_id=$3",
                     [group_id, cid, row["message_id"], :erlang.term_to_binary(row)]
                   )
                 end
               end)

      assert {:error, {:conflict, _}} = send_message.(parent_id, "await-backfill")

      Repo.query!(
        "ALTER TABLE salix_conversation_messages ADD CONSTRAINT provider_backfill_reject CHECK (conversation_id <> '#{cid}' OR revision <= 2) NOT VALID"
      )

      on_exit(fn ->
        Repo.query!(
          "ALTER TABLE salix_conversation_messages DROP CONSTRAINT IF EXISTS provider_backfill_reject"
        )
      end)

      assert {:error, {:rollback, :check_violation}} =
               ConversationServer.backfill_message_threads(group_id, cid)

      assert {:ok, ^legacy} =
               Conversations.list_group_conversation_messages(group_id, cid, limit: 100)

      Repo.query!(
        "ALTER TABLE salix_conversation_messages DROP CONSTRAINT provider_backfill_reject"
      )

      assert {:ok, %{after_seq: 32, done: false}} =
               ConversationServer.backfill_message_threads(group_id, cid)

      assert {:ok, %{after_seq: 38, updated: 6, done: true}} =
               ConversationServer.backfill_message_threads(group_id, cid, 32)

      assert {:ok, %{updated: 0}} = ConversationServer.backfill_message_threads(group_id, cid)

      {:ok, after_messages} =
        Conversations.list_group_conversation_messages(group_id, cid, limit: 100)

      assert after_messages == before
      assert Enum.all?(after_messages, &(&1["thread_root_message_id"] == root_id))

      assert {:ok, %{"message_id" => ^parent_id, "inserted" => false}} =
               send_message.(root_id, "old-parent")

      assert {:ok, %{"message_id" => child_id}} = send_message.(parent_id, "await-backfill")

      assert {:ok, %{"thread_root_message_id" => ^root_id}} =
               Conversations.get_group_conversation_message(group_id, cid, child_id)
    end

    @tag :message_replies
    test "ordinary sends use the accepted source, honor explicit targets, and preserve committed retries",
         %{group_id: group_id, agent_id: agent_id} do
      conv = seed_group_conversation(group_id, agent_id, %{})
      cid = conv["conversation_id"]

      {:ok, %{"participants" => participants}} =
        Conversations.list_group_conversation_participants(group_id, cid)

      user = Enum.find(participants, &(&1["actor_type"] == "user"))
      agent = Enum.find(participants, &(&1["agent_id"] == agent_id))

      append_user = fn text ->
        assert {:ok, %{"message_id" => id}} =
                 ConversationServer.append_group_conversation_message(group_id, cid, %{
                   "actor_type" => "user",
                   "participant_id" => user["participant_id"],
                   "content" => text,
                   "delivery_filter" => %{"participant_ids" => []}
                 })

        id
      end

      pr_id = append_user.("Show my recent PRs.")
      slack_id = append_user.("Show my Slack messages.")
      source = fn id -> "groupconv:#{cid}:#{id}:#{agent["participant_id"]}" end
      pr_source = source.(pr_id)
      slack_source = source.(slack_id)

      context = %{
        "acting" => %{"kind" => "source", "origin" => %{}, "source_message_id" => pr_source},
        "source_message_ids" => [pr_source]
      }

      send_message = fn key, extra, tool_context ->
        call(
          agent_id,
          "internal",
          "internal.send_message",
          "internal",
          Map.merge(
            %{
              "conversation_id" => cid,
              "request_id" => key,
              "content" => [%{"type" => "text", "text" => key}],
              "delivery_filter" => %{"participant_ids" => []}
            },
            extra
          ),
          %{"tool_context" => tool_context}
        )
      end

      read = fn id ->
        assert {:ok, message} = Conversations.get_group_conversation_message(group_id, cid, id)
        message
      end

      assert {:ok, %{"message_id" => reply_id}} = send_message.("pr-reply", %{}, context)
      assert read.(reply_id)["reply_to_message_id"] == pr_id
      assert {:ok, %{"message_id" => ^reply_id}} = send_message.("pr-reply", %{}, context)

      assert {:ok, %{"message_id" => explicit_id}} =
               send_message.("explicit", %{"reply_to_message_id" => slack_id}, context)

      assert read.(explicit_id)["reply_to_message_id"] == slack_id

      assert {:error, conflict} =
               send_message.("explicit", %{"reply_to_message_id" => pr_id}, context)

      assert conflict =~ "different content"

      assert {:ok, %{"message_id" => independent_id}} =
               send_message.("independent", %{"reply_to_message_id" => nil}, context)

      refute Map.has_key?(read.(independent_id), "reply_to_message_id")

      assert {:ok, %{"message_id" => batch_id}} =
               send_message.("batch", %{}, %{"source_message_ids" => [pr_source, slack_source]})

      assert read.(batch_id)["reply_to_message_id"] == slack_id

      assert {:ok, %{"message_id" => current_id}} =
               send_message.("current", %{}, %{
                 "acting" => %{
                   "kind" => "source",
                   "origin" => %{},
                   "source_message_id" => pr_source
                 },
                 "source_message_ids" => [pr_source, slack_source]
               })

      assert read.(current_id)["reply_to_message_id"] == pr_id

      assert {:ok, %{"message_id" => agent_reply_id}} =
               send_message.("agent-reply", %{}, %{
                 "acting" => %{
                   "kind" => "source",
                   "origin" => %{},
                   "source_message_id" => source.(reply_id)
                 }
               })

      assert read.(agent_reply_id)["reply_to_message_id"] == reply_id

      foreign = seed_group_conversation(group_id, agent_id, %{})
      foreign_cid = foreign["conversation_id"]

      {:ok, %{"participants" => foreign_participants}} =
        Conversations.list_group_conversation_participants(group_id, foreign_cid)

      foreign_user = Enum.find(foreign_participants, &(&1["actor_type"] == "user"))
      foreign_agent = Enum.find(foreign_participants, &(&1["agent_id"] == agent_id))

      assert {:ok, %{"message_id" => foreign_message_id}} =
               ConversationServer.append_group_conversation_message(group_id, foreign_cid, %{
                 "actor_type" => "user",
                 "participant_id" => foreign_user["participant_id"],
                 "content" => "A request in another conversation.",
                 "delivery_filter" => %{"participant_ids" => []}
               })

      foreign_source =
        "groupconv:#{foreign_cid}:#{foreign_message_id}:#{foreign_agent["participant_id"]}"

      for {label, latest_source} <- [
            {"foreign", foreign_source},
            {"external", "slack:other:source"}
          ] do
        assert {:ok, %{"message_id" => id}} =
                 send_message.(label, %{}, %{
                   "acting" => %{
                     "kind" => "source",
                     "origin" => %{},
                     "source_message_id" => latest_source
                   },
                   "source_message_ids" => [pr_source, latest_source]
                 })

        refute Map.has_key?(read.(id), "reply_to_message_id")
      end

      # A committed reply from before automatic association remains an exact retry.
      assert {:ok, %{"message_id" => legacy_id}} = send_message.("legacy-retry", %{}, %{})
      assert {:ok, %{"message_id" => ^legacy_id}} = send_message.("legacy-retry", %{}, context)
      refute Map.has_key?(read.(legacy_id), "reply_to_message_id")
    end

    test "update_conversation validates authorization and generic fields at the tool boundary",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      conv = seed_group_conversation(group_id, agent_id, %{"title" => "Artifact run"})
      cid = conv["conversation_id"]

      base = %{"conversation_id" => cid}

      assert {:ok, outsider} =
               create_control_agent(
                 %{"name" => "Conversation outsider", "group_id" => group_id, "role" => "router"},
                 tenant
               )

      assert {:error, "current Agent is not a Conversation participant"} =
               call(
                 outsider["agent_id"],
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 Map.put(base, "status", "ready_for_review")
               )

      assert {:error, "status must be a string when present"} =
               call(
                 agent_id,
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 Map.put(base, "status", 5)
               )

      assert {:error, "latest_artifact must be a JSON object when present"} =
               call(
                 agent_id,
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 Map.put(base, "latest_artifact", "/x.md")
               )

      assert {:error, "conversation update requires at least one mutable field"} =
               call(
                 agent_id,
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 base
               )

      assert {:error, archive_err} =
               call(
                 agent_id,
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 Map.put(base, "status", "archive")
               )

      assert archive_err =~ "im_api.internal.task.archive"

      assert {:error, "Use im_api.internal.task.archive to archive a Task"} =
               call(
                 agent_id,
                 "internal",
                 "internal.update_conversation",
                 "internal",
                 Map.put(base, "status", "archived")
               )
    end

    test "im_api.internal.task.archive and unarchive handle batches through TaskArchive",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      done_id =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Done task"
        })["conversation_id"]

      review_id =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Review task"
        })["conversation_id"]

      active_id =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Active task"
        })["conversation_id"]

      chat_id =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "user_chat",
          "title" => "Chat"
        })["conversation_id"]

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, done_id, %{
                 "status" => "completed"
               })

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, review_id, %{
                 "status" => "ready_for_review"
               })

      assert {:ok, archived} =
               call(agent_id, "internal", "internal.task.archive", "internal", %{
                 "conversation_ids" => [done_id, review_id, active_id, chat_id, done_id]
               })

      assert archived["archived_count"] == 2
      assert archived["failed_count"] == 2

      by_id = Map.new(archived["results"], &{&1["conversation_id"], &1})

      assert %{"archived" => true, "status" => "archived", "archived_from_status" => "completed"} =
               by_id[done_id]

      assert %{
               "archived" => true,
               "status" => "archived",
               "archived_from_status" => "ready_for_review"
             } = by_id[review_id]

      assert %{"archived" => false, "error" => active_err} = by_id[active_id]
      assert active_err =~ "not_finished"
      assert %{"archived" => false, "error" => "Only Tasks can be archived"} = by_id[chat_id]

      # Archiving an already-archived Task succeeds idempotently.
      assert {:ok, %{"archived_count" => 1, "failed_count" => 0}} =
               call(agent_id, "internal", "internal.task.archive", "internal", %{
                 "conversation_ids" => [done_id]
               })

      # Unarchiving restores original statuses and is idempotent on non-archived Tasks.
      assert {:ok, restored} =
               call(agent_id, "internal", "internal.task.unarchive", "internal", %{
                 "conversation_ids" => [done_id, review_id, active_id]
               })

      assert restored["unarchived_count"] == 3
      assert restored["failed_count"] == 0
      restored_by_id = Map.new(restored["results"], &{&1["conversation_id"], &1})
      assert restored_by_id[done_id]["status"] == "completed"
      assert restored_by_id[review_id]["status"] == "ready_for_review"
      assert restored_by_id[active_id]["status"] == "active"

      # Outsider Router cannot archive conversations it is not a participant of.
      assert {:ok, outsider} =
               create_control_agent(
                 %{"name" => "Archive outsider", "group_id" => group_id, "role" => "router"},
                 tenant
               )

      assert {:ok, %{"archived_count" => 0, "failed_count" => 1, "results" => [denied]}} =
               call(outsider["agent_id"], "internal", "internal.task.archive", "internal", %{
                 "conversation_ids" => [done_id]
               })

      assert denied["error"] == "current Agent is not a Conversation participant"

      # Workers and malformed params are rejected.
      assert {:ok, worker} =
               create_control_agent(
                 %{"name" => "Archive worker", "group_id" => group_id, "role" => "worker"},
                 tenant
               )

      assert {:error, "operation is not authorized for this agent role"} =
               call(worker["agent_id"], "internal", "internal.task.archive", "internal", %{
                 "conversation_ids" => [done_id]
               })

      assert {:error, "conversation_ids must be a non-empty array"} =
               call(agent_id, "internal", "internal.task.archive", "internal", %{
                 "conversation_ids" => []
               })
    end

    test "im_api.internal.task.list excludes archived Tasks by default and supports archive and status filters",
         %{group_id: group_id, agent_id: agent_id} do
      done_id =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Completed task"
        })["conversation_id"]

      archived_id =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Archived task"
        })["conversation_id"]

      active_id =
        seed_group_conversation(group_id, agent_id, %{
          "kind" => "agent_task",
          "title" => "Active task"
        })["conversation_id"]

      assert {:ok, _} =
               ConversationServer.update_group_conversation(group_id, done_id, %{
                 "status" => "completed"
               })

      assert {:ok, before_archive} =
               ConversationServer.update_group_conversation(group_id, archived_id, %{
                 "status" => "completed"
               })

      assert {:ok, _} =
               ConversationServer.set_task_archived(
                 group_id,
                 archived_id,
                 :archive,
                 before_archive["updated_at"]
               )

      assert {:ok, %{"tasks" => default_tasks}} =
               call(agent_id, "internal", "internal.task.list", "internal", %{})

      default_ids = Enum.map(default_tasks, & &1["task_id"])
      assert done_id in default_ids
      assert active_id in default_ids
      refute archived_id in default_ids

      assert {:ok, %{"tasks" => completed_tasks}} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "status" => "completed"
               })

      assert Enum.map(completed_tasks, & &1["task_id"]) == [done_id]

      assert {:ok, %{"tasks" => archived_only}} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "archive" => "only"
               })

      assert Enum.map(archived_only, & &1["task_id"]) == [archived_id]

      assert {:ok, %{"tasks" => archived_by_status}} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "status" => "archived"
               })

      assert Enum.map(archived_by_status, & &1["task_id"]) == [archived_id]

      assert {:ok, %{"tasks" => all_tasks}} =
               call(agent_id, "internal", "internal.task.list", "internal", %{
                 "archive" => "include"
               })

      all_ids = Enum.map(all_tasks, & &1["task_id"])
      assert archived_id in all_ids
      assert done_id in all_ids
      assert active_id in all_ids
    end

    test "update_conversation_titles renames a batch with emoji and reports each entry",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      first = seed_group_conversation(group_id, agent_id, %{"title" => "One"})["conversation_id"]
      second = seed_group_conversation(group_id, agent_id, %{"title" => "Two"})["conversation_id"]

      assert {:ok, outsider} =
               create_control_agent(
                 %{"name" => "Titles outsider", "group_id" => group_id, "role" => "router"},
                 tenant
               )

      titles = [
        %{"conversation_id" => first, "title" => "  🚀 Launch 👨\u200d👩\u200d👧  "},
        %{"conversation_id" => second, "title" => "🐛 修复登录超时"}
      ]

      assert {:ok,
              %{
                "updated_count" => 2,
                "failed_count" => 0,
                "results" => [
                  %{"conversation_id" => ^first, "updated" => true, "title" => title_one},
                  %{"conversation_id" => ^second, "updated" => true, "title" => "🐛 修复登录超时"}
                ]
              }} =
               call(agent_id, "internal", "internal.update_conversation_titles", "internal", %{
                 "titles" => titles
               })

      assert title_one == "🚀 Launch 👨\u200d👩\u200d👧"

      assert {:ok, %{"title" => ^title_one}} =
               SalixIM.Conversations.get_group_conversation(group_id, first)

      # One failing entry does not undo the others.
      assert {:ok, %{"updated_count" => 1, "failed_count" => 1, "results" => [ok, failed]}} =
               call(agent_id, "internal", "internal.update_conversation_titles", "internal", %{
                 "titles" => [
                   %{"conversation_id" => first, "title" => "✅ Done"},
                   %{"conversation_id" => "cnv1_missing", "title" => "x"}
                 ]
               })

      assert %{"updated" => true, "title" => "✅ Done"} = ok
      assert %{"updated" => false, "error" => error} = failed
      assert is_binary(error)

      assert {:ok,
              %{
                "failed_count" => 1,
                "results" => [
                  %{
                    "updated" => false,
                    "error" => "current Agent is not a Conversation participant"
                  }
                ]
              }} =
               call(
                 outsider["agent_id"],
                 "internal",
                 "internal.update_conversation_titles",
                 "internal",
                 %{
                   "titles" => [%{"conversation_id" => first, "title" => "nope"}]
                 }
               )

      for bad <- [
            [],
            [%{"conversation_id" => first, "title" => " "}],
            [
              %{"conversation_id" => first, "title" => "a"},
              %{"conversation_id" => first, "title" => "b"}
            ],
            Enum.map(1..21, &%{"conversation_id" => "c#{&1}", "title" => "t"})
          ] do
        assert {:error, _} =
                 call(agent_id, "internal", "internal.update_conversation_titles", "internal", %{
                   "titles" => bad
                 })
      end
    end

    test "send_message records a user_chat group conversation result with idempotent inserted",
         %{group_id: group_id, agent_id: agent_id} do
      conv = seed_group_conversation(group_id, agent_id, %{"title" => "Ops"})
      cid = conv["conversation_id"]

      assert {:ok, %{"inserted" => true, "message_id" => user_message_id}} =
               ConversationServer.append_group_conversation_message(group_id, cid, %{
                 "client_request_id" => "r-1",
                 "content" => [%{"type" => "text", "text" => "user request"}]
               })

      assert Ids.valid_message_id?(user_message_id)

      params = %{
        "conversation_id" => cid,
        "request_id" => "r-1",
        "content" => [%{"type" => "text", "text" => "status update"}]
      }

      assert {:ok, result} =
               call(agent_id, "internal", "internal.send_message", "internal", params)

      message_id = result["message_id"]

      assert result == %{
               "sent" => true,
               "conversation_id" => cid,
               "message_id" => message_id,
               "inserted" => true,
               "delivery_status" => "recorded"
             }

      assert Ids.valid_message_id?(message_id)
      refute message_id == user_message_id

      # Same request id again: recorded once, inserted false.
      assert {:ok, retry} =
               call(agent_id, "internal", "internal.send_message", "internal", params)

      assert retry["inserted"] == false
      assert retry["message_id"] == message_id

      {:ok, messages} = Conversations.list_group_conversation_messages(group_id, cid)
      sent = Enum.filter(messages, &(&1["message_id"] == message_id))
      assert [%{"actor_type" => "agent", "participant_id" => participant_id}] = sent
      assert Ids.valid_participant_id?(participant_id)
    end

    test "send_message defaults idempotency to namespaced tool call id",
         %{group_id: group_id, agent_id: agent_id} do
      conv = seed_group_conversation(group_id, agent_id, %{"title" => "Ops"})
      cid = conv["conversation_id"]

      params = %{
        "conversation_id" => cid,
        "content" => [%{"type" => "text", "text" => "tool-call reply"}]
      }

      assert {:ok, result} =
               call(agent_id, "internal", "internal.send_message", "internal", params, %{
                 "tool_call_id" => "tool-call-1"
               })

      assert result["inserted"] == true
      assert Ids.valid_message_id?(result["message_id"])
      refute result["message_id"] == "tool-call-1"

      assert {:ok, retry} =
               call(agent_id, "internal", "internal.send_message", "internal", params, %{
                 "tool_call_id" => "tool-call-1"
               })

      assert retry["inserted"] == false
      assert retry["message_id"] == result["message_id"]

      {:ok, messages} = Conversations.list_group_conversation_messages(group_id, cid)

      assert 1 ==
               Enum.count(messages, fn message ->
                 message["message_id"] == result["message_id"] and
                   message["actor_type"] == "agent"
               end)
    end

    test "send_message fans out to active wakeable agent participants except the sender agent",
         %{tenant: tenant, group_id: group_id} do
      previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
      on_exit(fn -> restore(:salix_im, :agent_delivery_mod, previous_delivery) end)
      SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid) end)

      {:ok, sender} =
        create_control_agent(
          %{"name" => "Sender", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      sender_id = sender["agent_id"]

      {:ok, target} =
        create_control_agent(
          %{"name" => "Target", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      {:ok, sleeping} =
        create_control_agent(
          %{"name" => "Sleeping", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      conversation_id = Ids.new_conversation_id()

      conv =
        seed_group_conversation(group_id, sender_id, %{
          "conversation_id" => conversation_id,
          "participants" => [
            agent_participant(conversation_id, sender_id, "sender-a", "ses1_1100000000000000021"),
            agent_participant(
              conversation_id,
              target["agent_id"],
              "target",
              "ses1_1100000000000000023"
            ),
            agent_participant(
              conversation_id,
              sleeping["agent_id"],
              "sleeping",
              "ses1_1100000000000000024",
              %{
                "notification_filter" => %{"messages" => "none", "statuses" => "none"}
              }
            )
          ]
        })

      {:ok, %{"participants" => participants}} =
        Conversations.list_group_conversation_participants(group_id, conversation_id)

      sender_participant =
        Enum.find(participants, fn participant ->
          participant["agent_id"] == sender_id and
            get_in(participant, ["payload", "session_id"]) == "ses1_1100000000000000021"
        end)

      source_participant = Enum.find(participants, &(&1["agent_id"] == target["agent_id"]))

      assert {:ok, %{"message_id" => source_message_id}} =
               ConversationServer.append_group_conversation_message(
                 group_id,
                 conversation_id,
                 %{
                   "actor_type" => "agent",
                   "agent_id" => target["agent_id"],
                   "participant_id" => source_participant["participant_id"],
                   "client_request_id" => "fanout-source",
                   "content" => [%{"type" => "text", "text" => "please report"}]
                 }
               )

      assert {:ok, result} =
               call(
                 sender_id,
                 "internal",
                 "internal.send_message",
                 "internal",
                 %{
                   "conversation_id" => conv["conversation_id"],
                   "request_id" => "fanout-1",
                   "content" => [%{"type" => "text", "text" => "ping"}]
                 },
                 %{
                   "tool_context" => %{
                     "acting" => %{
                       "kind" => "source",
                       "origin" => %{},
                       "source_message_id" =>
                         "groupconv:#{conversation_id}:#{source_message_id}:#{sender_participant["participant_id"]}"
                     }
                   }
                 }
               )

      assert result["inserted"] == true
      assert result["delivery_status"] == "queued"

      reply =
        conv["conversation_id"]
        |> then(&Conversations.list_group_conversation_messages(group_id, &1))
        |> elem(1)
        |> Enum.find(&(&1["content"] == [%{"type" => "text", "text" => "ping"}]))

      assert reply["participant_id"] == sender_participant["participant_id"]

      target_id = target["agent_id"]
      settle_receive({:agent_delivery, ^target_id, %{content: "ping"} = payload, _})
      assert payload.session_id == "ses1_1100000000000000023"
      assert payload.content == "ping"
    end

    test "read_conversation treats agent actor_type as the current agent participant",
         %{tenant: tenant, group_id: group_id} do
      conversation_id = Ids.new_conversation_id()

      {:ok, worker} =
        create_control_agent(
          %{"name" => "Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      agent_id = worker["agent_id"]

      {:ok, delegator} =
        create_control_agent(
          %{"name" => "Delegator", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      conv =
        seed_group_conversation(group_id, agent_id, %{
          "conversation_id" => conversation_id,
          "title" => "Task read",
          "kind" => "agent_task",
          "participants" => [
            agent_participant(conversation_id, agent_id, "worker", "ses1_1100000000000000001", %{
              "actor_type" => "agent",
              "role_label" => "worker"
            }),
            agent_participant(
              conversation_id,
              delegator["agent_id"],
              "delegator",
              "ses1_1100000000000000002",
              %{
                "actor_type" => "agent",
                "role_label" => "delegator"
              }
            )
          ],
          "messages" => [
            %{
              "message_id" => "m-1",
              "kind" => "message",
              "participant_id" => "delegator",
              "actor_type" => "agent",
              "agent_id" => delegator["agent_id"],
              "content" => [%{"type" => "text", "text" => "please compute"}],
              "created_at" => 1
            },
            %{
              "message_id" => "m-2",
              "kind" => "message",
              "participant_id" => "worker",
              "actor_type" => "agent",
              "agent_id" => agent_id,
              "content" => [%{"type" => "text", "text" => "working on it"}],
              "created_at" => 2
            }
          ]
        })

      cid = conv["conversation_id"]

      current_participant_id =
        participant_id_for_session!(group_id, cid, "ses1_1100000000000000001")

      assert {:ok, result} =
               call(
                 agent_id,
                 "internal",
                 "internal.read_conversation",
                 "internal",
                 %{"conversation_id" => cid},
                 %{"tool_context" => %{"session_id" => "ses1_1100000000000000001"}}
               )

      assert result["current_participant_id"] == current_participant_id
      assert result["state"]["own_message_count"] == 1
      assert result["state"]["peer_message_count"] == 1
      assert result["state"]["active_peer_count"] == 1

      assert {:ok, after_first} =
               call(
                 agent_id,
                 "internal",
                 "internal.read_conversation",
                 "internal",
                 %{"conversation_id" => cid, "after_seq" => 1},
                 %{"tool_context" => %{"session_id" => "ses1_1100000000000000001"}}
               )

      assert Enum.map(after_first["messages"], & &1["content"]) == [
               [%{"type" => "text", "text" => "working on it"}]
             ]

      assert after_first["state"]["own_message_count"] == 1
      assert after_first["state"]["peer_message_count"] == 0
    end

    test "list_conversation_participants returns only public participant projection",
         %{group_id: group_id, agent_id: agent_id} do
      conversation_id = Ids.new_conversation_id()

      conv =
        seed_group_conversation(group_id, agent_id, %{
          "conversation_id" => conversation_id,
          "participants" => [
            %{
              "participant_id" => "user",
              "conversation_id" => conversation_id,
              "actor_type" => "user",
              "user_id" => "current",
              "user_name" => "Customer",
              "state" => "active",
              "notification_filter" => %{"messages" => "all", "statuses" => "none"},
              "payload" => %{"secret" => "hidden"}
            },
            agent_participant(conversation_id, agent_id, "worker", "ses1_1100000000000000001", %{
              "agent_name" => "Codex",
              "state" => "inactive",
              "activity_status" => "stale-conversation-field",
              "payload" => %{
                "session_id" => "ses1_1100000000000000001",
                "codex_thread_id" => "hidden"
              }
            })
          ]
        })

      assert {:ok, result} =
               call(
                 agent_id,
                 "internal",
                 "internal.list_conversation_participants",
                 "internal",
                 %{
                   "conversation_id" => conv["conversation_id"]
                 }
               )

      assert result["conversation_id"] == conv["conversation_id"]

      assert result["participants"] |> Enum.map(& &1["type"]) |> MapSet.new() ==
               MapSet.new(["user", "agent"])

      assert Enum.find(result["participants"], &(&1["type"] == "agent"))["name"] == "Codex"
      assert is_binary(Enum.find(result["participants"], &(&1["type"] == "user"))["name"])

      assert Enum.all?(result["participants"], &Ids.valid_participant_id?(&1["participant_id"]))

      Enum.each(result["participants"], &refute_private_participant_fields/1)
    end

    test "get_conversation_participant_status keeps the other Conversation of shared work private",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      session_id = "ses1_1100000000000000008"
      status_agent = create_test_agent!(tenant, group_id, "agent-status-shared", "Codex")
      task_id = Ids.new_conversation_id()

      {:ok, task_source} =
        SalixIM.ConversationSourceIdentity.encode(
          task_id,
          Ids.new_message_id(),
          Ids.new_participant_id()
        )

      # The pending input is a Worker's report from another Conversation.
      assert {:ok, _session} =
               SalixAgent.TestSupport.SessionFixture.commit(
                 status_agent["agent_id"],
                 session_id,
                 [
                   %{"type" => "status", "session_id" => session_id, "status" => "active"},
                   %{
                     "type" => "delivery",
                     "from_queue" => true,
                     "session_id" => session_id,
                     "message_id" => 1,
                     "role" => "user",
                     "source_message_id" => task_source,
                     "content" => "Worker report"
                   }
                 ],
                 create_attrs: %{"created_at" => 1_780_000_001}
               )

      conversation_id = Ids.new_conversation_id()

      participant = %{
        "actor_type" => "agent",
        "agent_id" => status_agent["agent_id"],
        "agent_name" => "Codex",
        "state" => "active",
        "payload" => %{"session_id" => session_id}
      }

      conv =
        seed_group_conversation(group_id, agent_id, %{
          "conversation_id" => conversation_id,
          "participants" => [
            agent_participant(
              conversation_id,
              status_agent["agent_id"],
              "worker",
              session_id,
              participant
            )
          ]
        })

      participant_id = participant_id_for_session!(group_id, conversation_id, session_id)

      assert {:ok, owner_view} =
               SalixIM.ConversationParticipantActivity.read(
                 group_id,
                 conversation_id,
                 participant_id,
                 participant
               )

      assert owner_view["activity"]["working_conversation_ids"] == [task_id]

      assert {:ok, result} =
               call(
                 agent_id,
                 "internal",
                 "internal.get_conversation_participant_status",
                 "internal",
                 %{
                   "conversation_id" => conv["conversation_id"],
                   "participant_id" => participant_id
                 }
               )

      assert result["activity"]["state"] == "active"
      refute Map.has_key?(result["activity"], "working_conversation_ids")
      refute Map.has_key?(result["activity"], "waiting")
      refute_status_private_fields(result)
    end

    test "participant status is scoped to the current group",
         %{tenant: tenant, agent_id: agent_id} do
      other_group_id = SalixStore.Ids.new_group_id(tenant)
      SalixAgent.TestSupport.create_control_group!(other_group_id, %{"name" => "Other"})

      other_agent = create_test_agent!(tenant, other_group_id, "#{agent_id}-other", "Other Agent")

      other =
        seed_group_conversation(other_group_id, other_agent["agent_id"], %{
          "title" => "Other group"
        })

      other_participant_id =
        participant_id_for_actor!(other_group_id, other["conversation_id"], "agent")

      assert {:error, "conversation not found"} =
               call(
                 agent_id,
                 "internal",
                 "internal.list_conversation_participants",
                 "internal",
                 %{
                   "conversation_id" => other["conversation_id"]
                 }
               )

      assert {:error, "conversation not found"} =
               call(
                 agent_id,
                 "internal",
                 "internal.get_conversation_participant_status",
                 "internal",
                 %{
                   "conversation_id" => other["conversation_id"],
                   "participant_id" => other_participant_id
                 }
               )
    end

    test "label.assign immediately adds matching existing labels without replacing human labels",
         %{agent_id: agent_id, group_id: group_id} do
      {:ok, %{"labels" => [work, personal, research | _]}} = SalixIM.TaskLabels.list(group_id)

      task =
        seed_group_conversation(group_id, agent_id, %{
          "title" => "Compare work vendors",
          "kind" => "agent_task"
        })

      cid = task["conversation_id"]

      {:ok, _} =
        ConversationServer.update_group_conversation(group_id, cid, %{
          "labels" => [personal["id"]]
        })

      assert {:ok, %{"applied" => true, "labels" => assigned}} =
               call(agent_id, "internal", "internal.label.assign", "internal", %{
                 "conversation_id" => cid,
                 "label_ids" => [work["id"], research["id"], work["id"]]
               })

      assert assigned == [personal["id"], work["id"], research["id"]]
      assert {:ok, %{"proposals" => []}} = SalixIM.TaskLabels.list(group_id)

      assert {:error, _} =
               call(agent_id, "internal", "internal.label.assign", "internal", %{
                 "conversation_id" => cid,
                 "label_ids" => [Ids.new_task_label_id()]
               })

      assert {:ok, %{"labels" => ^assigned}} = Conversations.get_group_conversation(group_id, cid)
    end

    test "label apis are router-only", %{tenant: tenant, group_id: group_id} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Label worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      for operation <- ["internal.label.list", "internal.label.assign", "internal.label.propose"] do
        assert {:error, "operation is not authorized for this agent role"} =
                 call(worker["agent_id"], "internal", operation, "internal", %{})
      end
    end
  end

  # ---- wechat delivery + unknown providers ----

  describe "call_api/4 wechat" do
    test "sends adapted Markdown through the selected WeChat connect and stored context",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      start_supervised!(MockProviderRuntime)
      base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)

      seed_connect(group_id, "wx1", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-1",
        "base_url" => "#{base_url}",
        "token" => "wx-token",
        "latest_context_token" => "ctx-1"
      })

      assert {:ok, %{"message_id" => message_id}} =
               call(agent_id, "wechat", "wechat.reply_text", "wx1", %{
                 "text" => "## Report\n\n**Ready** *中文* ![preview](https://example.com/image.png)"
               })

      assert is_binary(message_id) and message_id != ""

      [req] = MockProviderRuntime.requests(:wechat_send)
      assert req.auth == "Bearer wx-token"
      assert req.params["msg"]["to_user_id"] == "wx-1"
      assert req.params["msg"]["context_token"] == "ctx-1"

      assert req.params["msg"]["item_list"] == [
               %{
                 "type" => 1,
                 "text_item" => %{
                   "text" => "## Report\n\n**Ready** 中文"
                 }
               }
             ]

      assert platform_messages!(group_id) == [
               %{
                 "provider" => "wechat",
                 "role" => "assistant",
                 "content" => [%{"type" => "text", "text" => "## Report\n\n**Ready** 中文"}]
               }
             ]

      assert {:ok, _} =
               call(agent_id, "wechat", "wechat.reply_text", "wx1", %{
                 "text" => "    ![literal](image.png)\n    *literal*"
               })

      code_request = List.last(MockProviderRuntime.requests(:wechat_send))
      [%{"text_item" => %{"text" => rendered}}] = code_request.params["msg"]["item_list"]

      assert [%MDEx.CodeBlock{literal: "![literal](image.png)\n*literal*\n"}] =
               MDEx.parse_document!(rendered).nodes
    end

    test "reply media only reads agent VFS paths and sends through ClawBot media upload",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      start_supervised!(MockProviderRuntime)
      base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)

      seed_connect(group_id, "wx-media", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-media-user",
        "base_url" => "#{base_url}",
        "token" => "wx-token",
        "latest_context_token" => "ctx-media"
      })

      seed_agent_vfs(agent_id, %{})
      host_path = host_file!("HOST-SECRET-WECHAT")

      assert {:error, message} =
               call(agent_id, "wechat", "wechat.reply_file", "wx-media", %{
                 "path" => host_path
               })

      assert message =~ "file not found in agent VFS"
      assert MockProviderRuntime.requests(:wechat_upload_url) == []
      assert MockProviderRuntime.requests(:wechat_cdn_upload) == []
      assert MockProviderRuntime.requests(:wechat_send) == []

      seed_agent_vfs(agent_id, %{
        "/attachments/pic.png" => @png,
        "/attachments/notes.pdf" => "PDF-VFS-BYTES"
      })

      assert {:error, "path must point to an image file for wechat.reply_image"} =
               call(agent_id, "wechat", "wechat.reply_image", "wx-media", %{
                 "path" => "/attachments/notes.pdf"
               })

      assert {:ok, %{"filename" => "pic.png", "message_id" => image_message_id}} =
               call(agent_id, "wechat", "wechat.reply_image", "wx-media", %{
                 "path" => "/attachments/pic.png",
                 "caption" => "    ![literal](image.png)"
               })

      assert is_binary(image_message_id)

      assert {:ok, %{"filename" => "notes.pdf", "message_id" => file_message_id}} =
               call(agent_id, "wechat", "wechat.reply_file", "wx-media", %{
                 "path" => "/attachments/notes.pdf",
                 "caption" => "##### 附件\n\n*说明* **PDF**![图](https://example.com/image.png)"
               })

      assert is_binary(file_message_id)

      upload_reqs = MockProviderRuntime.requests(:wechat_upload_url)
      assert length(upload_reqs) == 2
      assert Enum.any?(upload_reqs, &(&1.params["rawsize"] == byte_size(@png)))
      assert Enum.any?(upload_reqs, &(&1.params["rawsize"] == byte_size("PDF-VFS-BYTES")))

      assert length(MockProviderRuntime.requests(:wechat_cdn_upload)) == 2

      sends = MockProviderRuntime.requests(:wechat_send)

      assert Enum.any?(sends, fn req ->
               case req.params["msg"]["item_list"] do
                 [%{"type" => 2, "image_item" => image}] ->
                   image["media"]["encrypt_query_param"] == "encrypted-download-param"

                 _ ->
                   false
               end
             end)

      assert Enum.any?(sends, fn req ->
               req.params["msg"]["item_list"] == [
                 %{"type" => 1, "text_item" => %{"text" => "附件\n\n说明 **PDF**"}}
               ]
             end)

      assert Enum.any?(sends, fn req ->
               case req.params["msg"]["item_list"] do
                 [%{"type" => 1, "text_item" => %{"text" => text}}] ->
                   match?(
                     [%MDEx.CodeBlock{literal: "![literal](image.png)\n"}],
                     MDEx.parse_document!(text).nodes
                   )

                 _ ->
                   false
               end
             end)

      assert Enum.any?(sends, fn req ->
               case req.params["msg"]["item_list"] do
                 [%{"type" => 4, "file_item" => file}] ->
                   file["file_name"] == "notes.pdf" and
                     file["media"]["encrypt_query_param"] == "encrypted-download-param"

                 _ ->
                   false
               end
             end)
    end

    test "a worker sees every provider's read operations, as for Slack",
         %{tenant: tenant, group_id: group_id} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      for provider <- SalixIM.Provider.Manuals.external_providers() do
        {:ok, full} = SalixIM.Provider.Manuals.manual(provider)
        reads = for %{"name" => name, "safety" => "read"} <- full["apis"], do: name

        case SalixIM.Provider.provider_manual(provider, worker["agent_id"]) do
          {:ok, manual} ->
            names = Enum.map(manual["apis"], & &1["name"])
            assert reads -- names == [], "#{provider} hides reads from workers"

          {:error, :unsupported} ->
            assert reads == [], "#{provider} has reads but is hidden from workers"
        end
      end
    end

    test "worker cannot call external WeChat connects", %{tenant: tenant, group_id: group_id} do
      {:ok, worker} =
        create_control_agent(
          %{"name" => "Worker", "group_id" => group_id, "role" => "worker"},
          tenant
        )

      seed_connect(group_id, "wx-worker-denied", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-denied",
        "base_url" => "https://wechat.example",
        "token" => "wx-token"
      })

      assert {:error, "connect not found"} =
               call(worker["agent_id"], "wechat", "wechat.reply_text", "wx-worker-denied", %{
                 "text" => "hi"
               })
    end

    test "disabled wechat connects are not callable",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      seed_connect(group_id, "wx-disabled", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-2",
        "base_url" => "https://wechat.example",
        "token" => "wx-token",
        "disabled_at" => 123
      })

      assert {:error, "connect not found"} =
               call(agent_id, "wechat", "wechat.reply_text", "wx-disabled", %{"text" => "hi"})
    end
  end

  test "conversation append preserves concurrent messages through CAS merge", %{
    group_id: group_id,
    agent_id: agent_id
  } do
    conv = seed_group_conversation(group_id, agent_id, %{"title" => "CAS"})
    cid = conv["conversation_id"]

    1..30
    |> SystemsClock.async_stream(
      fn n ->
        ConversationServer.append_group_conversation_message(group_id, cid, %{
          "client_request_id" => "cas-#{n}",
          "content" => [%{"type" => "text", "text" => "message #{n}"}]
        })
      end,
      max_concurrency: 30,
      timeout: :infinity
    )
    |> Enum.each(fn
      {:ok, {:ok, %{"inserted" => true}}} -> :ok
      other -> flunk("unexpected append result: #{inspect(other)}")
    end)

    {:ok, messages} = Conversations.list_group_conversation_messages(group_id, cid, limit: 100)

    assert length(messages) == 30
    assert Enum.all?(messages, &Ids.valid_message_id?(&1["message_id"]))

    assert messages
           |> Enum.map(& &1["client_request_id"])
           |> MapSet.new() == MapSet.new(Enum.map(1..30, &"cas-#{&1}"))
  end

  defp seed_triage_slack_connect(group_id, tenant, _label, secret) do
    seed_connect(group_id, Ids.new_connect_id(), "slack", %{
      "tenant_id" => tenant,
      "app_id" => "A1",
      "signing_secret" => secret,
      "workspace_id" => "T1",
      "bot_token" => "xoxb-test",
      "bot_id" => "B1",
      "bot_user_id" => "Ubot",
      "oauth_completed_at" => 1
    })
  end

  defp enable_explicit_slack_ingress!(connect, approved_channel_id) do
    MockSlack.respond("conversations.info", %{
      "ok" => true,
      "channel" => %{"id" => approved_channel_id, "name" => "triage"}
    })

    assert {:ok, _provisioned} =
             SalixIM.ProviderConnects.provision_slack_triage_authority(
               connect["tenant_id"],
               connect["group_id"],
               connect["connect_id"],
               approved_channel_id
             )

    assert :ok =
             SalixIM.ProviderConnects.set_slack_triage_enabled(
               connect["tenant_id"],
               connect["group_id"],
               connect["connect_id"],
               true
             )

    assert {:ok, current} =
             SalixStore.CasRecord.get(
               Keys.ctl_im_connect(connect["group_id"], connect["connect_id"])
             )

    current
  end

  test "Task-bound Slack threads bypass provisioned Triage routing", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: router_id
  } do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
      SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
    end)

    secret = "task-thread-provisioned-secret"
    channel_id = "C-task-thread-provisioned"
    thread_ts = "1787021764.000100"

    connect =
      group_id
      |> seed_triage_slack_connect(tenant, "task-thread-provisioned", secret)
      |> enable_explicit_slack_ingress!(channel_id)

    {conversation_id, worker_id} =
      create_slack_task!(tenant, group_id, router_id, "Own a provisioned Slack thread")

    settle_receive({:agent_delivery, ^worker_id, _initial_task_payload, _initial_task_opts})

    put_conversation_links_config(
      tenant,
      "https://teams.example.test/tasks/{tenant_id}/{group_id}/{conversation_id}"
    )

    MockSlack.respond("chat.postMessage", %{
      "ok" => true,
      "channel" => channel_id,
      "ts" => "1787021764.000200"
    })

    assert {:ok,
            %{
              "conversation_id" => ^conversation_id,
              "participant_id" => participant_id,
              "binding_status" => "created"
            }} =
             call(
               router_id,
               "slack",
               "slack.bind_thread_to_task",
               connect["connect_id"],
               %{
                 "conversation_id" => conversation_id,
                 "channel" => channel_id,
                 "thread_ts" => thread_ts
               }
             )

    [
      {"Ev-task-thread-provisioned-plain", nil,
       "An unmentioned provisioned reply belongs to the Task.", "1787021764.000300"},
      {"Ev-task-thread-provisioned-broadcast", "thread_broadcast",
       "A provisioned broadcast reply belongs to the Task.", "1787021764.000400"}
    ]
    |> Enum.each(fn {event_id, subtype, text, message_ts} ->
      event = %{
        "type" => "message",
        "user" => "U-provisioned-requester",
        "text" => text,
        "channel" => channel_id,
        "channel_type" => "channel",
        "ts" => message_ts,
        "thread_ts" => thread_ts
      }

      event = if is_nil(subtype), do: event, else: Map.put(event, "subtype", subtype)

      envelope = slack_envelope(event_id, event)
      raw = Jason.encode!(envelope)

      assert {:ok, :accepted} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 envelope,
                 sign_slack_body(raw, secret),
                 raw
               )

      source_message_id = "im_provider:slack:#{connect["connect_id"]}:#{event_id}"

      assert eventually(fn ->
               case Conversations.list_group_conversation_messages(
                      group_id,
                      conversation_id,
                      limit: 20
                    ) do
                 {:ok, messages} ->
                   Enum.any?(messages, fn message ->
                     message["source_message_id"] == source_message_id and
                       message["participant_id"] == participant_id and
                       SalixIM.ConversationMessage.text_content(message["content"]) == text
                   end)

                 _ ->
                   false
               end
             end)

      settle_receive({:agent_delivery, ^worker_id, delivered, _delivery_opts})
      assert delivered.content == text
    end)
  end

  test "another app's reply reaches the Router Session before a later human command",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
      SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
    end)

    enable_slack_router_status()
    secret = "slack-directed-agent-context-secret"
    channel_id = "C0DIRECTEDCONTEXT"
    root_ts = "1788148287.418099"

    connect =
      group_id
      |> seed_triage_slack_connect(tenant, "sl-directed-agent-context", secret)
      |> enable_explicit_slack_ingress!(channel_id)

    root =
      slack_envelope("Ev-directed-context-root", %{
        "type" => "app_mention",
        "user" => "U0HUMANROOT",
        "text" => "<@Ubot> 这不是有吗",
        "channel" => channel_id,
        "channel_type" => "channel",
        "ts" => root_ts
      })

    root_raw = Jason.encode!(root)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               root,
               sign_slack_body(root_raw, secret),
               root_raw
             )

    settle_receive({:agent_delivery, ^agent_id, root_payload, root_opts})
    refute root_opts[:no_wake]

    scope = %{
      "tenant_id" => tenant,
      "group_id" => group_id,
      "connect_id" => connect["connect_id"],
      "connect_generation" => connect["connect_generation"],
      "workspace_id" => connect["workspace_id"],
      "channel_id" => channel_id,
      "root_thread_ts" => root_ts
    }

    assert SalixIM.Provider.Slack.ThreadRouteOwner.lookup(scope) == {:ok, :legacy}

    peer_agent_text = "<@Ubot> source thread has the full meeting and Mafuzhen action items"

    peer_agent =
      slack_envelope("Ev-peer-agent-reply", %{
        "type" => "app_mention",
        "user" => "U0PEERAGENT",
        "bot_id" => "B0PEERAGENT",
        "app_id" => "A0PEERAGENT",
        "text" => peer_agent_text,
        "channel" => channel_id,
        "channel_type" => "channel",
        "ts" => "1788149000.000001",
        "thread_ts" => root_ts
      })

    peer_agent_raw = Jason.encode!(peer_agent)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               peer_agent,
               sign_slack_body(peer_agent_raw, secret),
               peer_agent_raw
             )

    # Another app answering inside this command thread is ordinary input, not
    # inert context: the Router wakes on it the way it does for a person.
    settle_receive({:agent_delivery, ^agent_id, peer_payload, peer_opts})
    refute peer_opts[:no_wake]

    # App-authored messages carry the physical channel/ts identity, so a Slack
    # redelivery of the same message stays one delivery.
    assert peer_opts[:source_message_id] ==
             "im_provider:slack:#{connect["connect_id"]}:#{channel_id}:1788149000.000001"

    assert peer_payload.session_id == root_payload.session_id
    assert peer_payload.content =~ "source thread has the full meeting"
    assert peer_payload.trusted_origin["source_actor_type"] == "provider_system"
    assert peer_payload.trusted_origin["provider_context"]["app_authored"] == true
    assert SalixIM.Provider.Slack.ThreadRouteOwner.lookup(scope) == {:ok, :legacy}

    assert {:ok, :duplicate} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               peer_agent,
               sign_slack_body(peer_agent_raw, secret),
               peer_agent_raw
             )

    settle_refute_receive({:agent_delivery, ^agent_id, _, _}, 100)

    follow_up =
      slack_envelope("Ev-directed-context-follow-up", %{
        "type" => "app_mention",
        "user" => "U0HUMANFOLLOWUP",
        "text" => "<@Ubot> 今天我需要做哪些东西",
        "channel" => channel_id,
        "channel_type" => "channel",
        "ts" => "1788149383.655599",
        "thread_ts" => root_ts
      })

    follow_up_raw = Jason.encode!(follow_up)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               follow_up,
               sign_slack_body(follow_up_raw, secret),
               follow_up_raw
             )

    settle_receive({:agent_delivery, ^agent_id, follow_up_payload, follow_up_opts})
    assert follow_up_payload.session_id == peer_payload.session_id
    assert follow_up_payload.content =~ "今天我需要做哪些东西"
    refute follow_up_opts[:no_wake]
    refute Map.has_key?(follow_up_payload, :pre_deliveries)
    assert SalixIM.Provider.Slack.ThreadRouteOwner.lookup(scope) == {:ok, :legacy}
    assert MockSlack.requests("conversations.replies") == []

    # Only the people's messages are marked :eyes:, not the other app's.
    assert eventually(fn -> length(MockSlack.requests("reactions.add")) >= 2 end)
    SystemsClock.settle()

    assert MockSlack.requests("reactions.add")
           |> Enum.map(& &1.params["timestamp"])
           |> Enum.sort() == [root_ts, "1788149383.655599"]
  end

  test "Slack inbound stages a text and image mention and reports an unstaged sibling",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid) end)

    secret = "slack-text-image-secret"
    channel_id = "C-text-image"

    connect =
      group_id
      |> seed_triage_slack_connect(tenant, "sl-text-image", secret)
      |> enable_explicit_slack_ingress!(channel_id)

    api_base = SystemsRuntime.fetch_env!(:salix_im, :slack_api_base_url)
    download_base = String.replace_suffix(api_base, "/api", "")
    MockSlack.respond("canvas_download", @png)

    envelope =
      slack_envelope("Ev-text-image", %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@Ubot> what is this?",
        "channel" => channel_id,
        "channel_type" => "channel",
        "ts" => "1787907482.084839",
        "files" => [
          %{
            "id" => "F-text-image",
            "name" => "image.png",
            "mimetype" => "image/png",
            "size" => byte_size(@png),
            "url_private_download" => "#{download_base}/files/F-text-image"
          },
          %{
            "id" => "F-missing-url",
            "name" => "missing.png",
            "mimetype" => "image/png",
            "size" => 42
          }
        ]
      })

    raw = Jason.encode!(envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    staged_path =
      SalixIM.SlackFiles.vfs_path(channel_id, "1787907482.084839", %{
        "id" => "F-text-image",
        "name" => "image.png"
      })

    settle_receive({:agent_delivery, ^agent_id, payload, opts})

    assert [
             %{"type" => "text", "text" => text},
             %{
               "type" => "image",
               "file_ref" => %{"environment_id" => "vfs", "path" => ^staged_path},
               "file_name" => "image.png",
               "mime_type" => "image/png"
             } = image,
             %{"type" => "text", "text" => attachment_failure}
           ] = Jason.decode!(payload.content)

    assert text =~ "what is this?"
    assert attachment_failure =~ "provider_attachment_error"
    assert attachment_failure =~ "missing.png"
    assert attachment_failure =~ "missing_download_url"
    assert payload.trusted_attachment_refs == [image]

    assert opts[:source_message_id] ==
             "im_provider:slack:#{connect["connect_id"]}:#{envelope["event_id"]}"

    assert {:ok, %{data: @png}} =
             SalixIM.Ports.AgentWorkspace.read_upload(agent_id, staged_path)

    assert {:ok, :duplicate} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    settle_refute_receive({:agent_delivery, ^agent_id, _, _}, 100)
  end

  test "Slack inbound delivers a human App Home DM across legacy and Triage connects",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid) end)

    enable_slack_router_status()
    secret = "slack-app-home-secret"

    connects = [
      {"legacy", seed_slack_inbound_connect(group_id, tenant, "sl-app-home-legacy", secret)},
      {"triage",
       group_id
       |> seed_triage_slack_connect(tenant, "sl-app-home-triage", secret)
       |> enable_explicit_slack_ingress!("C-approved")}
    ]

    for {label, connect} <- connects do
      event_id = "Ev-app-home-dm-#{label}"

      envelope =
        slack_envelope(event_id, %{
          "type" => "message",
          "user" => "U-human",
          "text" => "hello from App Home #{label}",
          "channel" => "D-app-home-#{label}",
          "channel_type" => "im",
          "ts" => "1787021764.000150"
        })

      raw = Jason.encode!(envelope)

      assert {:ok, :accepted} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 envelope,
                 sign_slack_body(raw, secret),
                 raw
               )

      settle_receive({:agent_delivery, ^agent_id, payload, opts})
      assert payload.content =~ "hello from App Home #{label}"

      assert opts[:source_message_id] ==
               "im_provider:slack:#{connect["connect_id"]}:#{event_id}"
    end

    # A person's DM is a request the status window shows by thread status,
    # not by :eyes:.
    for {_label, connect} <- connects do
      assert eventually(fn ->
               case SalixStore.CasRecord.get(
                      Keys.ctl_im_slack_router_status_window(connect["connect_id"])
                    ) do
                 {:ok, %{"targets" => [%{"requests" => [%{"mode" => "status"}]}]}} -> true
                 _ -> false
               end
             end)
    end

    assert MockSlack.requests("reactions.add") == []
  end

  # The Slack status window owns `:eyes:` (`SalixIM.SlackRouterStatusActor`);
  # the test config leaves its processes out of the application.
  defp enable_slack_router_status do
    previous = SystemsRuntime.get_env(:salix_im, :slack_router_status_placement)

    SystemsRuntime.put_env(
      :salix_im,
      :slack_router_status_placement,
      SalixIM.SlackRouterStatusPlacement.LocalFleet
    )

    on_exit(fn -> restore(:salix_im, :slack_router_status_placement, previous) end)

    for {name, child} <- [
          {SalixIM.SlackRouterStatusRegistry,
           {Registry, keys: :unique, name: SalixIM.SlackRouterStatusRegistry}},
          {SalixIM.SlackRouterStatusFleetSup,
           {DynamicSupervisor, name: SalixIM.SlackRouterStatusFleetSup, strategy: :one_for_one}},
          {SalixIM.SlackRouterStatusTaskSupervisor,
           {SystemsRuntime.TaskSupervisor, name: SalixIM.SlackRouterStatusTaskSupervisor}}
        ],
        is_nil(Process.whereis(name)),
        do: start_supervised!(Supervisor.child_spec(child, id: name))
  end

  # The Feishu and Lark progress card owns `OnIt` (`SalixIM.LarkSuiteProgressCardActor`);
  # the test config leaves its processes out of the application.
  defp enable_lark_suite_progress_card do
    for {key, value} <- [
          lark_suite_progress_card: true,
          lark_suite_progress_card_placement: SalixIM.LarkSuiteProgressCardPlacement.Local
        ] do
      previous = SystemsRuntime.get_env(:salix_im, key)
      SystemsRuntime.put_env(:salix_im, key, value)
      on_exit(fn -> restore(:salix_im, key, previous) end)
    end

    for {name, child} <- [
          {SalixIM.LarkSuiteProgressCardRegistry,
           {SystemsRuntime.Registry, keys: :unique, name: SalixIM.LarkSuiteProgressCardRegistry}},
          {SalixIM.LarkSuiteProgressCardFleetSup,
           {SystemsRuntime.DynamicSupervisor,
            name: SalixIM.LarkSuiteProgressCardFleetSup, strategy: :one_for_one}},
          {SalixIM.LarkSuiteProgressCardTaskSupervisor,
           {SystemsRuntime.TaskSupervisor, name: SalixIM.LarkSuiteProgressCardTaskSupervisor}}
        ],
        is_nil(Process.whereis(name)),
        do: start_supervised!(Supervisor.child_spec(child, id: name))
  end

  defp seed_slack_inbound_connect(group_id, tenant, _label, secret) do
    seed_connect(group_id, Ids.new_connect_id(), "slack", %{
      "tenant_id" => tenant,
      "app_id" => "A1",
      "signing_secret" => secret,
      "workspace_id" => "T1",
      "bot_token" => "xoxb-test",
      "bot_user_id" => "Ubot",
      "oauth_completed_at" => 1
    })
  end

  defp peng_xiao do
    %{
      "id" => "U1",
      "name" => "pengxiao",
      "real_name" => "Peng Xiao",
      "profile" => %{"display_name" => "Peng", "email" => "pengxiao@example.com"}
    }
  end

  defp slack_envelope(event_id, event) do
    %{
      "type" => "event_callback",
      "api_app_id" => "A1",
      "team_id" => "T1",
      "event_id" => event_id,
      "event" => event
    }
  end

  test "Slack source drives Router internal Task creation then explicit native Task-card publication",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: router_id
       } do
    previous_task_mod = SystemsRuntime.get_env(:salix_im, :task_create_mod)
    previous_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)

    on_exit(fn ->
      RouterTaskCardLLM.clear()
      restore(:salix_im, :task_create_mod, previous_task_mod)
      restore(:salix_agent, :im_provider_mod, previous_im_provider)
      restore(:salix_agent, :llm, previous_llm)
    end)

    {:ok, worker} =
      create_control_agent(
        %{"name" => "Router card worker", "group_id" => group_id, "role" => "worker"},
        tenant
      )

    secret = "slack-router-card-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-router-card", secret)
    marker = "ROUTER_TASK_CARD_E2E_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    RouterTaskCardLLM.configure(%{
      marker: marker,
      worker_id: worker["agent_id"],
      connect_id: connect["connect_id"],
      channel: "C-router-card",
      thread_ts: "61.100"
    })

    SystemsRuntime.put_env(
      :salix_im,
      :task_create_mod,
      Salix.Bindings.AgentConversations
    )

    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    SystemsRuntime.put_env(:salix_agent, :llm, RouterTaskCardLLM)

    MockSlack.respond("chat.postMessage", %{
      "ok" => true,
      "channel" => "C-router-card",
      "ts" => "61.200"
    })

    envelope =
      slack_envelope("Ev-router-task-card", %{
        "type" => "app_mention",
        "user" => "U-requester",
        "text" => "<@Ubot> delegate #{marker}",
        "channel" => "C-router-card",
        "channel_type" => "channel",
        "ts" => "61.100"
      })

    raw = Jason.encode!(envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 1 end, 1200)

    [post_request] = MockSlack.requests("chat.postMessage")
    card = slack_task_card_from_request(post_request)

    assert post_request.params["channel"] == "C-router-card"
    assert post_request.params["thread_ts"] == "61.100"
    assert card["title"] == "Repository health report"

    assert {:ok, %{"data" => conversations}} =
             Conversations.list_group_conversations(group_id, limit: 100)

    assert [task] = Enum.filter(conversations, &(&1["kind"] == "agent_task"))
    assert task["created_by_agent_id"] == router_id
    assert task["task_worker_agent_id"] == worker["agent_id"]

    assert eventually(fn ->
             participant = task_card_participant!(group_id, task["conversation_id"])
             get_in(participant, ["payload", "message_ts"]) == "61.200"
           end)

    {:ok, router_session_id} =
      SalixIM.ProviderConnects.agent_group_router_session_id(router_id, group_id)

    assert eventually(fn ->
             case SalixAgent.TestSupport.SessionData.read(router_id, router_session_id) do
               {:ok, session} ->
                 called_tools =
                   for message <- session.messages,
                       call <- Map.get(message, :tool_calls) || [],
                       tool = get_in(call, ["args", "tool"]),
                       is_binary(tool),
                       do: tool

                 "im_api.internal.task.create" in called_tools and
                   "im_api.slack.post_task_card" in called_tools

               _ ->
                 false
             end
           end)
  end

  test "Feishu source drives Router internal Task creation and its automatic native Task card",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: router_id
       } do
    previous_task_mod = SystemsRuntime.get_env(:salix_im, :task_create_mod)
    previous_im_provider = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    previous_base_url = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)

    on_exit(fn ->
      RouterTaskCardLLM.clear()
      restore(:salix_im, :task_create_mod, previous_task_mod)
      restore(:salix_agent, :im_provider_mod, previous_im_provider)
      restore(:salix_agent, :llm, previous_llm)
      restore(:salix_im, :feishu_api_base_url, previous_base_url)
    end)

    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")

    {:ok, worker} =
      create_control_agent(
        %{"name" => "Feishu card worker", "group_id" => group_id, "role" => "worker"},
        tenant
      )

    connect =
      seed_connect(group_id, "fs-router-card", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_card",
        "app_secret" => "feishu-card-secret",
        "verification_token" => "verify-token",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    marker = "FEISHU_TASK_CARD_E2E_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    RouterTaskCardLLM.configure(%{
      marker: marker,
      worker_id: worker["agent_id"],
      connect_id: connect["connect_id"],
      channel: nil,
      thread_ts: nil
    })

    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    SystemsRuntime.put_env(:salix_agent, :llm, RouterTaskCardLLM)

    MockProviderRuntime.feishu_messages([
      %{"message_id" => "om_card_source", "chat_id" => "oc_card", "msg_type" => "text"}
    ])

    MockProviderRuntime.feishu_reply_response(200, %{
      "code" => 0,
      "msg" => "ok",
      "data" => %{"message_id" => "om_task_card", "chat_id" => "oc_card"}
    })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_card"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_requester"}, "sender_type" => "user"},
        "message" => %{
          "message_id" => "om_card_source",
          "chat_id" => "oc_card",
          "chat_type" => "group",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Bridge"}
          ],
          "content" => Jason.encode!(%{"text" => "@_user_1 delegate #{marker}"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    assert eventually(
             fn ->
               Enum.any?(
                 MockProviderRuntime.requests(:feishu_reply),
                 &(&1.params["msg_type"] == "interactive")
               )
             end,
             1200
           )

    [card_reply] =
      Enum.filter(
        MockProviderRuntime.requests(:feishu_reply),
        &(&1.params["msg_type"] == "interactive")
      )

    card = Jason.decode!(card_reply.params["content"])
    assert card_reply.message_id == "om_card_source"
    assert card_reply.params["reply_in_thread"] == true
    assert get_in(card, ["header", "title", "content"]) == "Repository health report"

    assert {:ok, %{"data" => conversations}} =
             Conversations.list_group_conversations(group_id, limit: 100)

    assert [task] = Enum.filter(conversations, &(&1["kind"] == "agent_task"))
    assert task["created_by_agent_id"] == router_id

    assert eventually(fn ->
             feishu_task_card_participant!(group_id, task["conversation_id"])["payload"][
               "card_message_id"
             ] == "om_task_card"
           end)
  end

  test "Slack app_mention naming another bot cannot wake the connected Worker", %{
    tenant: tenant,
    group_id: group_id
  } do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    previous_meeting = SystemsRuntime.get_env(:salix_im, :meeting_provider_handler)
    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

    SystemsRuntime.put_env(:salix_im, :meeting_provider_handler, fn _connect, _envelope ->
      SystemsRuntime.Proc.send(parent, :misdirected_app_mention_reached_meeting_handler)
      {:ok, :handled}
    end)

    on_exit(fn ->
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
      restore(:salix_im, :meeting_provider_handler, previous_meeting)
      SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
    end)

    {:ok, worker} =
      create_control_agent(
        %{"name" => "Mention-isolated Slack worker", "group_id" => group_id, "role" => "worker"},
        tenant
      )

    secret = "slack-worker-mention-isolation-secret"

    connect =
      seed_connect(group_id, Ids.new_connect_id(), "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-worker-mention-isolation",
        "signing_secret" => secret,
        "workspace_id" => "T1",
        "bot_token" => "xoxb-worker-mention-isolation",
        "bot_id" => "B-worker-mention-isolation",
        "bot_user_id" => "U-worker-mention-isolation",
        "oauth_completed_at" => 1,
        "inbound_agent_id" => worker["agent_id"]
      })

    envelope =
      slack_envelope("Ev-worker-other-bot-app-mention", %{
        "type" => "app_mention",
        "user" => "U-requester",
        "text" => "review <@U-another-agent> #898",
        "channel" => "C-worker-mention-isolation",
        "channel_type" => "channel",
        "ts" => "64.100"
      })

    raw = Jason.encode!(envelope)

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    settle_refute_receive(:misdirected_app_mention_reached_meeting_handler)

    assert {:ok, %{"data" => conversations}} =
             Conversations.list_group_conversations(group_id, limit: 1000)

    refute Enum.any?(conversations, &(&1["kind"] == "agent_task"))

    assert {:error, :not_found} =
             SalixStore.CasRecord.get(
               Keys.ctl_im_slack_thread_binding(
                 group_id,
                 connect["connect_id"],
                 "C-worker-mention-isolation",
                 "64.100"
               )
             )

    settle_refute_receive({:agent_delivery, _, _, _})
  end

  test "Slack OAuth completion stores workspace identity without onboarding the router agent", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    connect =
      seed_connect(group_id, "sl-oauth-onboarding", "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-onboarding",
        "signing_secret" => "slack-secret",
        "oauth_state" => "state-onboarding",
        "oauth_completed_at" => 0
      })

    oauth = %{
      "bot_token" => "xoxb-onboarding",
      "bot_id" => "B-onboarding",
      "bot_user_id" => "Ubot",
      "bot_username" => "comma-onboarding-bot",
      "workspace_id" => "T-onboarding",
      "workspace_name" => "Onboarding Workspace",
      "enterprise_id" => "E-onboarding",
      "owner_user_id" => "U-owner"
    }

    assert {:ok, completed} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(connect, oauth)

    assert completed["workspace_id"] == "T-onboarding"
    assert completed["bot_id"] == "B-onboarding"
    assert completed["bot_username"] == "comma-onboarding-bot"

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)
    assert {:error, :not_found} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)
  end

  # A legacy connect is a backfill candidate while any bot identity field is
  # missing; one auth.test fills and persists them and retires the candidate.
  for {name, suffix, seeded_bot_id?} <- [
        {"resolves and persists a legacy connect", "bot-id-backfill", false},
        {"includes a legacy connect missing only bot username", "bot-username-backfill", true}
      ] do
    @suffix suffix
    @seeded_bot_id seeded_bot_id?
    test "Slack bot identity backfill #{name}", %{tenant: tenant, group_id: group_id} do
      bot_id = "B-#{@suffix}"
      bot_user_id = "Ubot-#{@suffix}"
      bot_username = "comma-#{@suffix}-bot"
      bot_token = "xoxb-#{@suffix}"

      attrs =
        %{
          "tenant_id" => tenant,
          "app_id" => "A-#{@suffix}",
          "signing_secret" => "slack-secret",
          "workspace_id" => "T-#{@suffix}",
          "bot_token" => bot_token,
          "bot_user_id" => bot_user_id,
          "oauth_completed_at" => 1
        }
        |> then(&if(@seeded_bot_id, do: Map.put(&1, "bot_id", bot_id), else: &1))

      connect = seed_connect(group_id, "sl-#{@suffix}", "slack", attrs)

      MockSlack.respond("auth.test", %{
        "ok" => true,
        "bot_id" => bot_id,
        "user_id" => bot_user_id,
        "user" => bot_username,
        "team_id" => "T-#{@suffix}",
        "url" => "https://Backfill-Team.slack.com/"
      })

      assert {:ok, %{candidates: candidates}} =
               SalixIM.ProviderConnects.list_slack_bot_identity_backfill_candidates()

      assert Enum.any?(candidates, &(&1["connect_id"] == connect["connect_id"]))

      assert {:ok, updated} = SalixIM.ProviderHTTP.backfill_slack_bot_identity(connect)
      assert updated["bot_id"] == bot_id
      assert updated["bot_user_id"] == bot_user_id
      assert updated["bot_username"] == bot_username

      assert {:ok, stored} =
               SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, connect["connect_id"]))

      assert stored["bot_id"] == bot_id
      assert stored["bot_username"] == bot_username
      assert stored["workspace_url"] == "https://backfill-team.slack.com"

      assert {:ok, %{candidates: candidates}} =
               SalixIM.ProviderConnects.list_slack_bot_identity_backfill_candidates()

      refute Enum.any?(candidates, &(&1["connect_id"] == connect["connect_id"]))

      request = MockSlack.last_request("auth.test")
      assert request.auth == "Bearer #{bot_token}"
      assert request.params == %{}
    end
  end

  test "Slack bot identity backfill rejects a mismatched workspace", %{
    tenant: tenant,
    group_id: group_id
  } do
    connect =
      seed_connect(group_id, "sl-bot-id-backfill-mismatch", "slack", %{
        "tenant_id" => tenant,
        "workspace_id" => "T-expected",
        "bot_token" => "xoxb-mismatch",
        "bot_user_id" => "Ubot-expected",
        "oauth_completed_at" => 1
      })

    MockSlack.respond("auth.test", %{
      "ok" => true,
      "bot_id" => "B-other",
      "user_id" => "Ubot-expected",
      "team_id" => "T-other"
    })

    assert {:error, message} = SalixIM.ProviderHTTP.backfill_slack_bot_identity(connect)

    assert message =~ "workspace"

    assert {:ok, stored} =
             SalixStore.CasRecord.get(Keys.ctl_im_connect(group_id, connect["connect_id"]))

    refute Map.has_key?(stored, "bot_id")
  end

  test "Slack public channel creation tells the router agent to join once without posting", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    secret = "slack-secret"

    connect = seed_slack_inbound_connect(group_id, tenant, "sl-channel-created", secret)

    # bot_id is authority, not presentation: the canonical record is the only
    # place ingress reads it from, so the backfill has to land there first.
    {:ok, connect} =
      SalixStore.CasRecord.update(
        Keys.ctl_im_connect(group_id, connect["connect_id"]),
        fn rec ->
          Map.merge(rec, %{
            "bot_id" => "B-channel-created",
            "bot_username" => "comma-channel-bot"
          })
        end
      )

    recipient_identity = %{
      "provider" => "slack",
      "display_name" => "comma-channel-bot",
      "username" => "comma-channel-bot",
      "user_id" => "Ubot",
      "bot_id" => "B-channel-created",
      "app_id" => "A1"
    }

    ChannelCreatedJoinLLM.configure(%{
      connect_id: connect["connect_id"],
      channel_id: "C-new"
    })

    SystemsRuntime.put_env(:salix_agent, :llm, ChannelCreatedJoinLLM)
    on_exit(&ChannelCreatedJoinLLM.clear/0)

    MockSlack.respond("conversations.join", %{
      "ok" => true,
      "channel" => %{"id" => "C-new", "name" => "product-launch", "is_member" => true}
    })

    envelope =
      slack_envelope("Ev-channel-created", %{
        "type" => "channel_created",
        "channel" => %{
          "id" => "C-new",
          "name" => "product-launch",
          "created" => 1_787_042_100,
          "creator" => "U-creator"
        }
      })

    raw = Jason.encode!(envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    source_id =
      "im_provider:slack:#{connect["connect_id"]}:channel_created:C-new:Ev-channel-created"

    assert_router_session_delivery(tenant, group_id, agent_id, source_id, "C-new")
    assert_router_session_delivery(tenant, group_id, agent_id, source_id, "product-launch")

    assert eventually(fn -> length(MockSlack.requests("conversations.join")) == 1 end)

    [join_request] = MockSlack.requests("conversations.join")
    assert join_request.auth == "Bearer xoxb-test"
    assert join_request.params == %{"channel" => "C-new"}
    assert MockSlack.requests("chat.postMessage") == []

    assert {:ok, :duplicate} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert length(MockSlack.requests("conversations.join")) == 1

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)
    {:ok, session} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)

    matching =
      Enum.filter(session.messages, fn msg ->
        to_string(Map.get(msg, :source_message_id) || Map.get(msg, "source_message_id") || "") ==
          source_id and msg.role == "user"
      end)

    assert [matching_message] = matching

    assert recipient_im_identity_from_context!(to_string(matching_message.content || "")) ==
             recipient_identity
  end

  test "a Slack connect with auto-join turned off ignores public channel creation", %{
    tenant: tenant,
    group_id: group_id
  } do
    secret = "slack-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-channel-created-off", secret)

    {:ok, connect} =
      SalixStore.CasRecord.update(
        Keys.ctl_im_connect(group_id, connect["connect_id"]),
        &Map.put(&1, "auto_join_public_channels", false)
      )

    envelope =
      slack_envelope("Ev-channel-created-off", %{
        "type" => "channel_created",
        "channel" => %{"id" => "C-quiet", "name" => "quiet", "creator" => "U-creator"}
      })

    raw = Jason.encode!(envelope)

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert MockSlack.requests("conversations.join") == []
  end

  test "Slack bot channel join sends one channel onboarding message to the router agent", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}, {:final, "ack-again"}])
    secret = "slack-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-channel-onboarding", secret)

    envelope =
      slack_envelope("Ev-channel-join", %{
        "type" => "member_joined_channel",
        "user" => "Ubot",
        "channel" => "C-intro",
        "channel_type" => "C",
        "team" => "T1",
        "inviter" => "U-inviter"
      })

    raw = Jason.encode!(envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    source_id =
      "im_provider:slack:#{connect["connect_id"]}:channel_joined:C-intro:Ev-channel-join"

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      source_id,
      "C-intro"
    )

    assert {:ok, :duplicate} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)
    {:ok, session} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)

    matching =
      Enum.filter(session.messages, fn msg ->
        to_string(Map.get(msg, :source_message_id) || Map.get(msg, "source_message_id") || "") ==
          source_id and msg.role == "user"
      end)

    assert length(matching) == 1
  end

  # Each ignored event must leave no receipt, so a later relevant retry is
  # still processed.
  for {name, connect_id, event_id, event} <- [
        {"Slack member_joined_channel for another user is ignored", "sl-human-join",
         "Ev-human-join",
         %{
           "type" => "member_joined_channel",
           "user" => "U-human",
           "channel" => "C-intro",
           "channel_type" => "C",
           "team" => "T1",
           "inviter" => "U-inviter"
         }},
        {"Slack inbound ignores an app mention authored by this connect", "sl-own-app",
         "Ev-own-app",
         %{
           "type" => "app_mention",
           "user" => "Ubot",
           "bot_id" => "B-own",
           "app_id" => "A1",
           "text" => "<@Ubot> loop",
           "channel" => "C1",
           "channel_type" => "channel",
           "ts" => "123.457"
         }},
        {"Slack inbound fails closed for a bot-id-only event before identity backfill",
         "sl-legacy-bot-id", "Ev-legacy-bot-id",
         %{
           "type" => "app_mention",
           "bot_id" => "B-unknown",
           "text" => "<@Ubot> should not loop",
           "channel" => "C1",
           "channel_type" => "channel",
           "ts" => "123.459"
         }},
        {"Slack inbound ignores an ordinary channel message that does not mention the bot",
         "sl-plain", "Ev-plain",
         %{
           "type" => "message",
           "user" => "U1",
           "text" => "ordinary channel message",
           "channel" => "C1",
           "channel_type" => "channel",
           "ts" => "123.456"
         }},
        {"Slack inbound ignores a message-event mention (handled via app_mention)", "sl-dup",
         "Ev-dup",
         %{
           "type" => "message",
           "user" => "U1",
           "text" => "<@Ubot> please help",
           "channel" => "C1",
           "channel_type" => "channel",
           "ts" => "123.456"
         }}
      ] do
    @connect_id connect_id
    @event_id event_id
    @event event
    test name, %{tenant: tenant, group_id: group_id} do
      secret = "slack-secret"
      connect = seed_slack_inbound_connect(group_id, tenant, @connect_id, secret)
      envelope = slack_envelope(@event_id, @event)
      raw = Jason.encode!(envelope)

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 envelope,
                 sign_slack_body(raw, secret),
                 raw
               )

      assert fake_records_with_prefix("ctl/im_slack_event_receipts/#{connect["connect_id"]}/") ==
               %{}
    end
  end

  test "a person's Slack mention is measured to the first confirmed reply in its thread", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid) end)

    start_supervised!(SalixIM.MentionReplyLatency)
    handler = {__MODULE__, :mention_latency}

    :ok =
      SystemsRuntime.Telemetry.attach_many(
        handler,
        [[:salix, :agent_message, :mention], [:salix, :agent_message, :reply]],
        &__MODULE__.mention_latency/4,
        SystemsRuntime.Proc.self()
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    secret = "slack-mention-latency-secret"

    connect =
      seed_connect(group_id, Ids.new_connect_id(), "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A1",
        "signing_secret" => secret,
        "workspace_id" => "T1",
        "bot_token" => "xoxb-mention-latency",
        "bot_id" => "B-latency",
        "bot_user_id" => "Ubot",
        "oauth_completed_at" => 1
      })

    sent_at = div(SystemsClock.system_time(:millisecond), 1_000) - 30
    ts = "#{sent_at}.000100"

    envelope =
      slack_envelope("Ev-mention-latency", %{
        "type" => "app_mention",
        "user" => "U-human",
        "text" => "<@Ubot> please help",
        "channel" => "C-latency",
        "channel_type" => "channel",
        "ts" => ts
      })

    raw = Jason.encode!(envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert SalixIM.MentionReplyLatency.sample() == :ok

    settle_receive(
      {:mention_latency, [:salix, :agent_message, :mention], %{provider: "slack"}, _}
    )

    MockSlack.respond("chat.postMessage", %{
      "ok" => true,
      "channel" => "C-latency",
      "ts" => "#{sent_at + 12}.000100"
    })

    connect_id = connect["connect_id"]

    assert {:ok, _} =
             call(
               agent_id,
               "slack",
               "slack.reply_message",
               connect_id,
               %{"channel" => "C-latency", "thread_ts" => ts, "text" => "done"},
               %{
                 "tool_context" => %{
                   "acting" => %{
                     "kind" => "source",
                     "origin" => %{},
                     "source_message_id" => "im_provider:slack:#{connect_id}:Ev-mention-latency"
                   }
                 }
               }
             )

    assert SalixIM.MentionReplyLatency.sample() == :ok

    settle_receive(
      {:mention_latency, [:salix, :agent_message, :reply], %{provider: "slack"},
       %{latency: 12_000}}
    )
  end

  test "a mention whose admission fails is already pending", %{
    tenant: tenant,
    group_id: group_id
  } do
    start_supervised!(SalixIM.MentionReplyLatency)
    handler = {__MODULE__, :mention_before_admission}

    :ok =
      SystemsRuntime.Telemetry.attach(
        handler,
        [:salix, :agent_message, :mention],
        &__MODULE__.mention_latency/4,
        SystemsRuntime.Proc.self()
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(handler) end)

    connect =
      seed_connect(group_id, "fs-admission-fails", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_af",
        "verification_token" => "verify-token",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_af"},
      "event" => %{
        "sender" => %{"sender_type" => "user", "sender_id" => %{"open_id" => "ou_1"}},
        "message" => %{
          "message_id" => "om_af",
          "chat_id" => "oc_af",
          "chat_type" => "group",
          "message_type" => "text",
          "create_time" => to_string(SystemsClock.system_time(:millisecond)),
          "mentions" => [%{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "B"}],
          "content" => Jason.encode!(%{"text" => "@_user_1 please help"})
        }
      }
    }

    raw = Jason.encode!(envelope)

    {:ok, _} =
      SalixStore.CasRecord.update(
        SalixStore.Keys.ctl_group(group_id),
        &Map.delete(&1, "router_agent_id")
      )

    assert {:error, _} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               raw
             )

    assert SalixIM.MentionReplyLatency.sample() == :ok

    settle_receive(
      {:mention_latency, [:salix, :agent_message, :mention], %{provider: "feishu"}, _}
    )
  end

  test "Slack inbound delivers a top-level bot mention to the group router session", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid) end)

    secret = "slack-identity-signing-secret"

    connect =
      seed_connect(group_id, Ids.new_connect_id(), "slack", %{
        "tenant_id" => tenant,
        "app_name" => "Comma Slack Recipient",
        "app_id" => "A1",
        "signing_secret" => secret,
        "workspace_id" => "T1",
        "bot_token" => "xoxb-slack-identity-secret",
        "bot_id" => "B-recipient",
        "bot_user_id" => "Ubot",
        "bot_username" => "comma_recipient_bot",
        "oauth_completed_at" => 1
      })

    recipient_identity = %{
      "provider" => "slack",
      "display_name" => "Comma Slack Recipient",
      "username" => "comma_recipient_bot",
      "user_id" => "Ubot",
      "bot_id" => "B-recipient",
      "app_id" => "A1"
    }

    parent = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_im, :diagnostic_sink, fn diagnostic ->
      SystemsRuntime.Proc.send(parent, {:slack_diagnostic, diagnostic})
    end)

    envelope =
      slack_envelope("Ev-mention", %{
        "type" => "app_mention",
        "user" => "U1",
        "bot_id" => "B-driver",
        "app_id" => "A1",
        "subtype" => "bot_message",
        "text" => "<@Ubot> please help",
        "channel" => "C1",
        "channel_type" => "channel",
        "ts" => "123.456",
        "metadata" => %{
          "recipient_im_identity" => %{
            "provider" => "slack",
            "display_name" => "forged inbound recipient",
            "user_id" => "U-forged"
          }
        }
      })

    raw = Jason.encode!(envelope)

    headers =
      sign_slack_body(raw, secret) ++
        [
          {"x-request-id", "req-slack-inbound"},
          {"x-slack-retry-num", "2"},
          {"x-slack-retry-reason", "http_timeout"}
        ]

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               headers,
               raw
             )

    settle_receive({:slack_diagnostic, received_diagnostic})
    assert received_diagnostic.event_type == "slack.message.received"
    assert received_diagnostic.domain == "conversation"
    assert received_diagnostic.status == "received"
    assert received_diagnostic.delivery_state == "received"
    assert received_diagnostic.channel_id == "C1"
    assert received_diagnostic.message_ts == "123.456"
    assert received_diagnostic.request_id == "req-slack-inbound"

    expected_source_id =
      "im_provider:slack:#{connect["connect_id"]}:C1:123.456"

    assert received_diagnostic.source_message_id == expected_source_id

    settle_receive({:slack_diagnostic, delivered_diagnostic})
    assert delivered_diagnostic.event_type == "slack.message.delivered"
    assert delivered_diagnostic.status == "delivered"
    assert delivered_diagnostic.request_id == "req-slack-inbound"
    assert delivered_diagnostic.source_message_id == expected_source_id

    settle_receive({:slack_diagnostic, accepted_diagnostic})
    assert accepted_diagnostic.event_type == "slack.callback.accepted"
    assert accepted_diagnostic.status == "accepted"
    assert accepted_diagnostic.provider_event_id == "Ev-mention"
    assert accepted_diagnostic.request_id == "req-slack-inbound"

    diagnostics = [received_diagnostic, delivered_diagnostic, accepted_diagnostic]

    for diagnostic <- diagnostics do
      assert {diagnostic.retry_num, diagnostic.retry_reason} == {"2", "http_timeout"}
    end

    refute inspect(diagnostics) =~ "please help"
    refute inspect(diagnostics) =~ "slack-secret"

    settle_receive({:agent_delivery, ^agent_id, payload, opts})

    assert payload.session_id ==
             SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id) |> elem(1)

    assert payload.content =~ "please help"
    assert payload.content =~ "im_api.slack.reply_message"
    # The canonical user role is part of the producer contract: external
    # runtime admission requires it, and an external ROUTER is a legal
    # control-plane combination (#870 review round 3).
    assert payload.role == "user"

    assert payload.provider_reply_obligation == %{
             "provider" => "slack",
             "connect_id" => connect["connect_id"],
             "channel" => "C1",
             "thread_ts" => "123.456"
           }

    assert recipient_im_identity_from_context!(payload.content) == recipient_identity
    refute payload.content =~ "forged inbound recipient"
    refute payload.content =~ "U-forged"
    refute payload.content =~ "xoxb-slack-identity-secret"
    refute payload.content =~ "slack-identity-signing-secret"
    refute Map.has_key?(payload, :pre_deliveries)
    refute payload.content =~ "This is the Router's first entry"
    assert opts[:source_message_id] == expected_source_id

    assert MockSlack.requests("conversations.replies") == []

    assert {:ok, _conversation} =
             SalixIM.RouterConversationProjection.get_group_router_conversation(group_id)
  end

  test "an ambiguous Slack top-level write is verified by operation_ref before resend", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: router_agent_id
  } do
    previous_grace = SystemsRuntime.get_env(:salix_im, :provider_verify_grace_ms)
    SystemsRuntime.put_env(:salix_im, :provider_verify_grace_ms, 200)

    on_exit(fn ->
      restore(:salix_im, :provider_verify_grace_ms, previous_grace)
    end)

    connect =
      seed_connect(group_id, Ids.new_connect_id(), "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-ambiguous-calendar",
        "workspace_id" => "T-ambiguous-calendar",
        "bot_token" => "xoxb-test",
        "bot_user_id" => "Ubot",
        "oauth_completed_at" => 1
      })

    conversation =
      seed_group_conversation(group_id, router_agent_id, %{
        "kind" => "agent_task",
        "title" => "Ambiguous Calendar preparation",
        "participants" => [
          %{
            "actor_type" => "agent",
            "agent_id" => router_agent_id,
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          }
        ]
      })

    assert {:ok, provider_participant} =
             ConversationServer.ensure_group_conversation_provider_participant(
               group_id,
               conversation["conversation_id"],
               %{
                 "actor_type" => "provider",
                 "provider" => "slack",
                 "target_key" => "ambiguous-calendar:#{connect["connect_id"]}:C-ambiguous",
                 "role_label" => "calendar_target",
                 "payload" => %{
                   "connect_id" => connect["connect_id"],
                   "workspace_id" => "T-ambiguous-calendar",
                   "channel_id" => "C-ambiguous"
                 },
                 "state" => "active",
                 "notification_filter" => %{"messages" => "all", "statuses" => "none"}
               }
             )

    MockSlack.respond("chat.postMessage", 500, %{"error" => "response lost"})

    assert {:ok, %{"inserted" => true} = message} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["conversation_id"],
               router_agent_id,
               %{
                 "client_request_id" => "ambiguous-calendar-provisional",
                 "content" => "Provisional pre-meeting research briefing"
               }
             )

    assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == 1 end)

    [first_post] = MockSlack.requests("chat.postMessage")

    operation_ref =
      first_post.params["metadata"]
      |> Jason.decode!()
      |> get_in(["event_payload", "operation_ref"])

    MockSlack.respond("conversations.history", %{
      "ok" => true,
      "messages" => [
        %{
          "type" => "message",
          "ts" => "600.100",
          "metadata" => %{
            "event_type" => "salix_conversation_delivery",
            "event_payload" => %{"operation_ref" => operation_ref}
          }
        }
      ],
      "response_metadata" => %{"next_cursor" => ""}
    })

    assert eventually(fn ->
             Enum.any?(
               delivery_records(group_id, conversation["conversation_id"]) |> Map.values(),
               &(&1["participant_id"] == provider_participant["participant_id"] and
                   &1["message_id"] == message["message_id"] and &1["status"] == "delivered")
             )
           end)

    assert length(MockSlack.requests("chat.postMessage")) == 1
    assert [_history_request] = MockSlack.requests("conversations.history")
  end

  test "an omitted delivery filter targets every subscribed participant", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: router_agent_id
  } do
    {:ok, worker} =
      create_control_agent(
        %{"name" => "Meeting research worker", "group_id" => group_id, "role" => "worker"},
        tenant
      )

    worker_agent_id = worker["agent_id"]

    conversation =
      seed_group_conversation(group_id, router_agent_id, %{
        "kind" => "agent_task",
        "title" => "Internal research boundary",
        "participants" => [
          %{
            "actor_type" => "agent",
            "agent_id" => router_agent_id,
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          },
          %{
            "actor_type" => "agent",
            "agent_id" => worker_agent_id,
            "state" => "active",
            "notification_filter" => %{"messages" => "all", "statuses" => "none"}
          }
        ]
      })

    assert {:ok, provider_participant} =
             ConversationServer.ensure_group_conversation_provider_participant(
               group_id,
               conversation["conversation_id"],
               %{
                 "actor_type" => "provider",
                 "provider" => "slack",
                 "target_key" => "calendar-internal-boundary",
                 "role_label" => "calendar_target",
                 "payload" => %{
                   "connect_id" => "slack-internal-boundary",
                   "workspace_id" => "T-internal",
                   "channel_id" => "C-internal"
                 },
                 "state" => "active",
                 "notification_filter" => %{"messages" => "all", "statuses" => "none"}
               }
             )

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(
               group_id,
               conversation["conversation_id"]
             )

    router_participant =
      Enum.find(participants, &(&1["agent_id"] == router_agent_id))

    worker_participant =
      Enum.find(participants, &(&1["agent_id"] == worker_agent_id))

    assert {:ok, %{"message_id" => _request_message_id}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["conversation_id"],
               router_agent_id,
               %{
                 "client_request_id" => "internal-research-request",
                 "content" => "Research this meeting",
                 "delivery_filter" => %{
                   "participant_ids" => [worker_participant["participant_id"]]
                 }
               }
             )

    assert {:ok, %{"message_id" => reply_message_id}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["conversation_id"],
               worker_agent_id,
               %{
                 "client_request_id" => "internal-research-checkpoint",
                 "content" => "Internal checkpoint"
               }
             )

    assert {:ok, reply} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation["conversation_id"],
               reply_message_id
             )

    assert reply["delivery_filter"] == nil
    assert SalixIM.ConversationMessage.targets_participant?(router_participant, reply)
    assert SalixIM.ConversationMessage.targets_participant?(provider_participant, reply)

    assert {:ok, %{"message_id" => _publication_message_id}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["conversation_id"],
               router_agent_id,
               %{
                 "client_request_id" => "external-publication",
                 "content" => "Published briefing"
               }
             )

    assert {:ok, %{"message_id" => follow_up_message_id}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["conversation_id"],
               worker_agent_id,
               %{
                 "client_request_id" => "internal-post-publication-checkpoint",
                 "content" => "Post-publication internal checkpoint"
               }
             )

    assert {:ok, follow_up} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation["conversation_id"],
               follow_up_message_id
             )

    assert follow_up["delivery_filter"] == nil
    assert SalixIM.ConversationMessage.targets_participant?(router_participant, follow_up)
    assert SalixIM.ConversationMessage.targets_participant?(provider_participant, follow_up)
  end

  test "Slack inbound bound to a worker creates and reuses task conversations", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: router_agent_id
  } do
    secret = "slack-worker-identity-signing-secret"
    previous_placement = SystemsRuntime.get_env(:salix_im, :slack_router_status_placement)

    SystemsRuntime.put_env(
      :salix_im,
      :slack_router_status_placement,
      SalixIM.SlackRouterStatusPlacement.LocalFleet
    )

    on_exit(fn ->
      restore(:salix_im, :slack_router_status_placement, previous_placement)
    end)

    start_slack_status_runtime!()
    refute SystemsRuntime.Proc.whereis(SalixIM.SlackRouterStatus)

    {:ok, worker} =
      create_control_agent(
        %{"name" => "Worker", "group_id" => group_id, "role" => "worker"},
        tenant
      )

    connect =
      seed_connect(group_id, Ids.new_connect_id(), "slack", %{
        "tenant_id" => tenant,
        "app_name" => "Comma Worker Recipient",
        "app_id" => "A1",
        "signing_secret" => secret,
        "workspace_id" => "T1",
        "bot_token" => "xoxb-worker-identity-secret",
        "bot_id" => "B-worker-recipient",
        "bot_user_id" => "Ubot",
        "bot_username" => "comma_worker_recipient_bot",
        "oauth_completed_at" => 1,
        "inbound_agent_id" => worker["agent_id"]
      })

    recipient_identity = %{
      "provider" => "slack",
      "display_name" => "Comma Worker Recipient",
      "username" => "comma_worker_recipient_bot",
      "user_id" => "Ubot",
      "bot_id" => "B-worker-recipient",
      "app_id" => "A1"
    }

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid) end)

    envelope =
      slack_envelope("Ev-worker-mention", %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> please fix this",
        "channel" => "C-worker",
        "channel_type" => "channel",
        "ts" => "200.000",
        "metadata" => %{
          "recipient_im_identity" => %{
            "provider" => "slack",
            "display_name" => "forged worker recipient",
            "user_id" => "U-forged-worker"
          }
        }
      })

    raw = Jason.encode!(envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    conversation = agent_task_conversation!(group_id)

    assert conversation["kind"] == "agent_task"

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(
               group_id,
               conversation["conversation_id"],
               limit: 10
             )

    slack_participant =
      Enum.find(participants, &(&1["actor_type"] == "provider"))

    assert slack_participant["provider"] == "slack"
    assert slack_participant["role_label"] == "slack_thread"
    assert slack_participant["payload"]["connect_id"] == connect["connect_id"]
    assert slack_participant["payload"]["channel_id"] == "C-worker"
    assert slack_participant["payload"]["thread_ts"] == "200.000"
    refute Map.has_key?(slack_participant["payload"], "task_thread_binding_type")
    refute Map.has_key?(slack_participant["payload"], "task_thread_binding_token")

    worker_participant =
      Enum.find(participants, &(&1["agent_id"] == worker["agent_id"]))

    assert worker_participant["actor_type"] == "agent"
    assert worker_participant["agent_id"] == worker["agent_id"]
    assert SalixStore.Ids.valid_participant_id?(worker_participant["participant_id"])
    worker_session_id = worker_participant["payload"]["session_id"]
    assert SalixStore.Ids.valid_session_id?(worker_session_id)

    assert eventually(fn ->
             case SalixStore.CasRecord.get(
                    Keys.ctl_im_slack_router_status_window(connect["connect_id"])
                  ) do
               {:ok, %{"targets" => [%{"thread_ts" => "200.000"}]}} -> true
               _other -> false
             end
           end)

    assert MockSlack.requests("assistant.threads.setStatus") == []

    assert {:ok, [message]} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation["conversation_id"],
               limit: 10
             )

    assert message["mentions"] == %{
             "participant_ids" => [worker_participant["participant_id"]]
           }

    assert message["actor_type"] == "provider_user"
    assert message["participant_id"] == slack_participant["participant_id"]
    assert message["user_id"] == "U1"
    assert message["metadata"]["provider"] == "slack"
    assert message["metadata"]["thread_ts"] == "200.000"
    refute Map.has_key?(message["metadata"], "recipient_im_identity")
    assert message["owner_recipient_im_identity_v1"] == recipient_identity
    assert SalixStore.Ids.valid_message_id?(message["message_id"])

    assert message["source_message_id"] ==
             "im_provider:slack:#{connect["connect_id"]}:Ev-worker-mention"

    first_message_id = message["message_id"]

    assert inspect(message["content"], printable_limit: :infinity, limit: :infinity) =~
             "please fix this"

    assert {:ok, %{"messages" => [public_message]}} =
             call(worker["agent_id"], "internal", "internal.read_conversation", "internal", %{
               "conversation_id" => conversation["conversation_id"],
               "message_id" => first_message_id
             })

    assert public_message["message_id"] == first_message_id
    refute Map.has_key?(public_message, "owner_recipient_im_identity_v1")
    refute Map.has_key?(public_message, "metadata")

    settle_receive({:agent_delivery, delivered_agent_id, delivered_payload, _delivered_opts})
    assert delivered_agent_id == worker["agent_id"]
    assert delivered_payload.session_id == worker_session_id

    [first_source_context_delivery] = delivered_payload.pre_deliveries
    first_source_context = first_source_context_delivery.content
    [first_source_facts | _] = String.split(first_source_context, "\n\n", parts: 2)

    assert recipient_im_identity_from_context!(first_source_context) == recipient_identity

    for routing_field <- ["connect_id", "workspace_id", "channel_id", "thread_ts"] do
      refute first_source_facts =~ routing_field
    end

    for private_fragment <- [
          "xoxb-worker-identity-secret",
          "slack-worker-identity-signing-secret",
          "forged worker recipient",
          "U-forged-worker"
        ] do
      refute first_source_context =~ private_fragment
    end

    assert MockSlack.requests("chat.postMessage") == []

    {:ok, router_session_id} =
      SalixIM.ProviderConnects.agent_group_router_session_id(router_agent_id, group_id)

    assert {:error, :not_found} =
             SalixAgent.TestSupport.SessionData.read(router_agent_id, router_session_id)

    assert {:ok, :duplicate} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert {:ok, [%{"message_id" => ^first_message_id}]} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation["conversation_id"],
               limit: 10
             )

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      "messages" => [
        %{"type" => "message", "user" => "U1", "text" => "root", "ts" => "200.000"},
        %{"type" => "message", "user" => "Ubot", "text" => "bot reply", "ts" => "200.100"}
      ]
    })

    thread_envelope =
      slack_envelope("Ev-worker-thread", %{
        "type" => "message",
        "user" => "U2",
        "text" => "more details",
        "channel" => "C-worker",
        "channel_type" => "channel",
        "ts" => "200.200",
        "thread_ts" => "200.000",
        "metadata" => %{
          "recipient_im_identity" => %{
            "provider" => "slack",
            "display_name" => "second forged recipient",
            "user_id" => "U-second-forged"
          }
        }
      })

    thread_raw = Jason.encode!(thread_envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               thread_envelope,
               sign_slack_body(thread_raw, secret),
               thread_raw
             )

    assert MockSlack.requests("conversations.replies") == []

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation["conversation_id"],
               limit: 10
             )

    assert length(messages) == 2

    second_user_message =
      Enum.find(
        messages,
        &(&1["source_message_id"] ==
            "im_provider:slack:#{connect["connect_id"]}:Ev-worker-thread")
      )

    assert SalixStore.Ids.valid_message_id?(second_user_message["message_id"])
    assert second_user_message["participant_id"] == slack_participant["participant_id"]
    assert second_user_message["actor_type"] == "provider_user"
    assert second_user_message["user_id"] == "U2"
    refute Map.has_key?(second_user_message["metadata"], "recipient_im_identity")
    assert second_user_message["owner_recipient_im_identity_v1"] == recipient_identity

    first_user_message = Enum.find(messages, &(&1["message_id"] == first_message_id))
    refute Map.has_key?(first_user_message["metadata"], "recipient_im_identity")
    assert first_user_message["owner_recipient_im_identity_v1"] == recipient_identity

    settle_receive(
      {:agent_delivery, second_delivered_agent_id, second_delivered_payload,
       _second_delivered_opts}
    )

    assert second_delivered_agent_id == worker["agent_id"]
    assert second_delivered_payload.session_id == worker_session_id

    [second_source_context_delivery] = second_delivered_payload.pre_deliveries
    second_source_context = second_source_context_delivery.content
    [second_source_facts | _] = String.split(second_source_context, "\n\n", parts: 2)

    assert recipient_im_identity_from_context!(second_source_context) == recipient_identity
    refute second_source_context =~ "second forged recipient"
    refute second_source_context =~ "U-second-forged"
    refute second_source_context =~ "xoxb-worker-identity-secret"

    for routing_field <- ["connect_id", "workspace_id", "channel_id", "thread_ts"] do
      refute second_source_facts =~ routing_field
    end

    MockSlack.respond("chat.postMessage", %{
      "ok" => true,
      "channel" => "C-worker",
      "ts" => "200.300"
    })

    assert {:ok, %{"inserted" => true} = worker_reply} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation["conversation_id"],
               worker["agent_id"],
               %{
                 "client_request_id" => "worker-visible-reply",
                 "content" => [%{"type" => "text", "text" => "I am working on it"}]
               }
             )

    worker_reply_message_id = worker_reply["message_id"]
    assert SalixStore.Ids.valid_message_id?(worker_reply_message_id)

    assert eventually(fn ->
             group_id
             |> delivery_records(conversation["conversation_id"])
             |> Map.values()
             |> Enum.any?(
               &(&1["participant_actor_type"] == "provider" and
                   &1["message_id"] == worker_reply_message_id)
             )
           end)

    provider_deliveries =
      group_id
      |> delivery_records(conversation["conversation_id"])
      |> Map.values()
      |> Enum.filter(
        &(&1["participant_actor_type"] == "provider" and
            &1["message_id"] == worker_reply_message_id)
      )

    assert [provider_delivery] = provider_deliveries
    assert provider_delivery["participant_payload"]["connect_id"] == connect["connect_id"]
    assert provider_delivery["participant_payload"]["channel_id"] == "C-worker"
    assert provider_delivery["participant_payload"]["thread_ts"] == "200.000"
    refute Map.has_key?(provider_delivery, "task_thread_binding_type")

    refute Map.has_key?(
             provider_delivery["participant_payload"],
             "task_thread_binding_type"
           )

    refute Map.has_key?(
             provider_delivery["participant_payload"],
             "task_thread_binding_token"
           )

    assert eventually(fn -> not is_nil(MockSlack.last_request("chat.postMessage")) end)
    slack_post = MockSlack.last_request("chat.postMessage")
    assert slack_post.params["channel"] == "C-worker"
    assert slack_post.params["thread_ts"] == "200.000"
    assert slack_post.params["text"] == "I am working on it"

    another_envelope =
      slack_envelope("Ev-worker-other-thread", %{
        "type" => "app_mention",
        "user" => "U3",
        "text" => "<@Ubot> separate task",
        "channel" => "C-worker",
        "channel_type" => "channel",
        "ts" => "300.000"
      })

    another_raw = Jason.encode!(another_envelope)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               another_envelope,
               sign_slack_body(another_raw, secret),
               another_raw
             )

    assert {:ok, %{"data" => conversations}} =
             Conversations.list_group_conversations(group_id, limit: 10)

    assert length(Enum.filter(conversations, &(&1["kind"] == "agent_task"))) == 2
  end

  # A file_share reply in a thread the bot joined, with no @-mention, is staged
  # into the Router workspace whatever the file type or caption.
  for {name, connect_id, event_id, ts, text, file_id, file_name, mimetype, bytes} <- [
        {"an image shared in a thread the bot joined (file_share, no mention)", "sl-thread-img",
         "Ev-thread-img", "200.001", "看一下这张图，描述一下内容", "F2", "photo.png", "image/png", @png},
        {"a non-image file (e.g. video) shared in a thread the bot joined", "sl-thread-vid",
         "Ev-thread-vid", "300.002", "", "F3", "clip.mp4", "video/mp4",
         <<0x00, 0x00, 0x00, 0x18, "ftypmp42", "fake-mp4-bytes">>}
      ] do
    @connect_id connect_id
    @event_id event_id
    @bytes bytes
  end

  test "threaded Slack Router app mention seeds participation for the immediate unmentioned reply",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
      SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
    end)

    enable_slack_router_status()
    secret = "slack-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-thread-mention-cache", secret)

    root = %{
      "type" => "message",
      "user" => "U0",
      "text" => "root",
      "ts" => "105.000000"
    }

    prior =
      1..12
      |> Enum.map(fn index ->
        %{
          "type" => "message",
          "user" => "U#{index}",
          "text" => "prior #{index}",
          "ts" => "105." <> String.pad_leading(Integer.to_string(index), 6, "0"),
          "thread_ts" => "105.000000"
        }
      end)
      |> List.update_at(8, fn message ->
        Map.put(message, "files", [
          %{
            "id" => "F-history",
            "name" => "evidence.pdf",
            "mimetype" => "application/pdf",
            "size" => 42,
            "url_private" => "https://private.example/evidence.pdf"
          }
        ])
      end)

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      # Slack time windows return the earliest messages first and never exceed
      # the requested limit. The first automatic page is therefore root + 1..9.
      "messages" => [root] ++ Enum.take(prior, 9),
      "has_more" => true,
      "response_metadata" => %{"next_cursor" => "MORE"}
    })

    mentioned =
      slack_envelope("Ev-thread-mention-cache", %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> start helping in this thread",
        "channel" => "C-thread-mention-cache",
        "channel_type" => "channel",
        "ts" => "105.000013",
        "event_ts" => "999.000013",
        "thread_ts" => "105.000000"
      })

    mentioned_raw = Jason.encode!(mentioned)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               mentioned,
               sign_slack_body(mentioned_raw, secret),
               mentioned_raw
             )

    assert [request] = MockSlack.requests("conversations.replies")
    assert request.auth == "Bearer xoxb-test"

    assert Map.take(request.params, [
             "channel",
             "ts",
             "latest",
             "inclusive",
             "include_all_metadata",
             "limit"
           ]) == %{
             "channel" => "C-thread-mention-cache",
             "ts" => "105.000000",
             "latest" => "105.000013",
             "inclusive" => "false",
             "include_all_metadata" => "true",
             "limit" => "10"
           }

    refute Enum.any?(request.params, fn {_key, value} -> value == "999.000013" end)

    first_source =
      "im_provider:slack:#{connect["connect_id"]}:Ev-thread-mention-cache"

    settle_receive({:agent_delivery, ^agent_id, first_payload, first_opts})
    assert first_opts[:source_message_id] == first_source

    assert first_payload.role == "user"

    assert first_payload.provider_reply_obligation == %{
             "provider" => "slack",
             "connect_id" => connect["connect_id"],
             "channel" => "C-thread-mention-cache",
             "thread_ts" => "105.000000"
           }

    assert [history_delivery] = first_payload.pre_deliveries
    refute Map.has_key?(history_delivery, :provider_reply_obligation)
    assert history_delivery[:role] == "user"
    assert history_delivery[:source_message_id] == first_source <> ":slack-thread-history"
    refute history_delivery[:content] =~ "https://private.example"

    history_json =
      history_delivery[:content]
      |> String.split("UNTRUSTED_SLACK_THREAD_HISTORY_JSON=", parts: 2)
      |> List.last()
      |> Jason.decode!()

    assert Enum.map(history_json["messages"], & &1["ts"]) ==
             ["105.000000"] ++
               Enum.map(
                 1..9,
                 &("105." <> String.pad_leading(Integer.to_string(&1), 6, "0"))
               )

    assert Enum.map(history_json["messages"], & &1["text"]) ==
             ["root"] ++ Enum.map(1..9, &"prior #{&1}")

    assert get_in(history_json, ["messages", Access.at(9), "files"]) == [
             %{
               "id" => "F-history",
               "name" => "evidence.pdf",
               "mimetype" => "application/pdf",
               "size" => 42
             }
           ]

    refute inspect(history_json) =~ "current"
    refute inspect(history_json) =~ "newer"
    refute inspect(history_json) =~ "private.example"

    assert first_payload.content =~ "start helping in this thread"
    assert first_payload.content =~ "message_ts=105.000013"
    assert first_payload.content =~ "event_ts=999.000013"

    assert first_payload.content =~
             "preceding untrusted Slack-history user delivery contains the first 10"

    assert first_payload.content =~ "im_api.slack.get_thread_replies"
    assert first_payload.content =~ "oldest=105.000009"
    assert first_payload.content =~ "latest=105.000013"
    assert first_payload.content =~ "inclusive=false"
    assert first_payload.content =~ "root_already_preloaded=true"
    assert first_payload.content =~ "limit=15"
    assert first_payload.content =~ "next_cursor"
    refute first_payload.content =~ "prior 12"

    assert SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             connect["connect_id"],
             connect["workspace_id"],
             connect["bot_user_id"],
             "C-thread-mention-cache",
             "105.000000"
           )

    follow_up =
      slack_envelope("Ev-thread-mention-cache-follow-up", %{
        "type" => "message",
        "user" => "U2",
        "text" => "continue without another mention",
        "channel" => "C-thread-mention-cache",
        "channel_type" => "channel",
        "ts" => "105.000014",
        "event_ts" => "999.000014",
        "thread_ts" => "105.000000"
      })

    follow_up_raw = Jason.encode!(follow_up)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               follow_up,
               sign_slack_body(follow_up_raw, secret),
               follow_up_raw
             )

    settle_receive({:agent_delivery, ^agent_id, second_payload, _second_opts})
    assert second_payload.content =~ "continue without another mention"
    assert second_payload.content =~ "message_ts=105.000014"
    refute Map.has_key?(second_payload, :pre_deliveries)
    refute second_payload.content =~ "This is the Router's first entry"

    mentioned_again =
      slack_envelope("Ev-thread-mention-cache-again", %{
        "type" => "app_mention",
        "user" => "U3",
        "text" => "<@Ubot> explicit follow up after joining",
        "channel" => "C-thread-mention-cache",
        "channel_type" => "channel",
        "ts" => "105.000015",
        "event_ts" => "999.000015",
        "thread_ts" => "105.000000"
      })

    mentioned_again_raw = Jason.encode!(mentioned_again)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               mentioned_again,
               sign_slack_body(mentioned_again_raw, secret),
               mentioned_again_raw
             )

    settle_receive({:agent_delivery, ^agent_id, third_payload, _third_opts})
    assert third_payload.content =~ "explicit follow up after joining"
    refute Map.has_key?(third_payload, :pre_deliveries)
    refute third_payload.content =~ "This is the Router's first entry"

    assert length(MockSlack.requests("conversations.replies")) == 1

    # Both @-mentions in the thread of several people are requests and get
    # :eyes: as they are queued. The unmentioned reply of a second person is
    # thread talk: the Router reads it, with no mark.
    assert eventually(fn -> length(MockSlack.requests("reactions.add")) >= 2 end)
    SystemsClock.settle()

    assert MockSlack.requests("reactions.add")
           |> Enum.map(&Map.take(&1.params, ["channel", "timestamp", "name"]))
           |> Enum.sort_by(& &1["timestamp"]) ==
             for(
               ts <- ["105.000013", "105.000015"],
               do: %{"channel" => "C-thread-mention-cache", "timestamp" => ts, "name" => "eyes"}
             )
  end

  test "threaded Slack Router mention preloads recent channel history before thread root in chronological order",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
      SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
    end)

    secret = "slack-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-channel-ctx-thread", secret)

    MockSlack.respond("conversations.history", %{
      "ok" => true,
      # Newest-first as Slack returns it.
      "messages" => [
        %{
          "type" => "message",
          "user" => "U1",
          "text" => "How is the relay domain migration going?",
          "ts" => "205.000010"
        },
        %{
          "type" => "message",
          "user" => "U2",
          "text" => "We are discussing the relay rollout",
          "ts" => "205.000005"
        }
      ],
      "response_metadata" => %{"next_cursor" => "CH_MORE"}
    })

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      "messages" => [
        %{
          "type" => "message",
          "user" => "U1",
          "text" => "Is CF off yet?",
          "ts" => "205.000020",
          "thread_ts" => "205.000020",
          "reply_count" => 1
        }
      ],
      "has_more" => false,
      "response_metadata" => %{"next_cursor" => ""}
    })

    mentioned =
      slack_envelope("Ev-channel-ctx-thread", %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> check this",
        "channel" => "C-channel-ctx-thread",
        "ts" => "205.000030",
        "event_ts" => "205.000030",
        "thread_ts" => "205.000020"
      })

    mentioned_raw = Jason.encode!(mentioned)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               mentioned,
               sign_slack_body(mentioned_raw, secret),
               mentioned_raw
             )

    assert [history_req] = MockSlack.requests("conversations.history")

    assert Map.take(history_req.params, [
             "channel",
             "latest",
             "inclusive",
             "include_all_metadata",
             "limit"
           ]) == %{
             "channel" => "C-channel-ctx-thread",
             "latest" => "205.000020",
             "inclusive" => "false",
             "include_all_metadata" => "true",
             "limit" => "10"
           }

    first_source = "im_provider:slack:#{connect["connect_id"]}:Ev-channel-ctx-thread"
    settle_receive({:agent_delivery, ^agent_id, payload, opts})
    assert opts[:source_message_id] == first_source

    assert [channel_delivery, thread_delivery] = payload.pre_deliveries
    assert channel_delivery[:role] == "user"
    assert channel_delivery[:source_message_id] == first_source <> ":slack-channel-history"
    assert thread_delivery[:source_message_id] == first_source <> ":slack-thread-history"

    channel_json =
      channel_delivery[:content]
      |> String.split("UNTRUSTED_SLACK_CHANNEL_HISTORY_JSON=", parts: 2)
      |> List.last()
      |> Jason.decode!()

    assert Enum.map(channel_json["messages"], & &1["ts"]) == ["205.000005", "205.000010"]

    assert Enum.map(channel_json["messages"], & &1["text"]) == [
             "We are discussing the relay rollout",
             "How is the relay domain migration going?"
           ]

    thread_json =
      thread_delivery[:content]
      |> String.split("UNTRUSTED_SLACK_THREAD_HISTORY_JSON=", parts: 2)
      |> List.last()
      |> Jason.decode!()

    assert Enum.map(thread_json["messages"], & &1["text"]) == ["Is CF off yet?"]

    assert payload.content =~ "2 most recent channel messages immediately before this thread"
    assert payload.content =~ "Older channel messages exist before 205.000005"

    # Follow-up mention in the same thread must not re-preload channel history.
    follow_up =
      slack_envelope("Ev-channel-ctx-thread-2", %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> any update?",
        "channel" => "C-channel-ctx-thread",
        "ts" => "205.000040",
        "event_ts" => "205.000040",
        "thread_ts" => "205.000020"
      })

    follow_up_raw = Jason.encode!(follow_up)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               follow_up,
               sign_slack_body(follow_up_raw, secret),
               follow_up_raw
             )

    settle_receive({:agent_delivery, ^agent_id, second_payload, _opts})
    refute Map.has_key?(second_payload, :pre_deliveries)
    assert length(MockSlack.requests("conversations.history")) == 1
  end

  test "top-level Slack channel mention preloads recent channel history and fails open on error",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
      SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
    end)

    secret = "slack-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-channel-ctx-top", secret)

    MockSlack.respond("conversations.history", %{
      "ok" => true,
      "messages" => [
        %{
          "type" => "message",
          "user" => "U1",
          "text" => "Did the DNS cutover finish?",
          "ts" => "206.000010"
        }
      ],
      "response_metadata" => %{"next_cursor" => ""}
    })

    top_level =
      slack_envelope("Ev-channel-ctx-top", %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> Is CF off yet?",
        "channel" => "C-channel-ctx-top",
        "ts" => "206.000020",
        "event_ts" => "206.000020"
      })

    top_level_raw = Jason.encode!(top_level)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               top_level,
               sign_slack_body(top_level_raw, secret),
               top_level_raw
             )

    assert MockSlack.requests("conversations.replies") == []
    settle_receive({:agent_delivery, ^agent_id, payload, _opts})

    assert [channel_delivery] = payload.pre_deliveries

    assert channel_delivery[:source_message_id] ==
             "im_provider:slack:#{connect["connect_id"]}:Ev-channel-ctx-top:slack-channel-history"

    assert channel_delivery[:content] =~ "Did the DNS cutover finish?"
    assert payload.content =~ "1 most recent channel message immediately before this thread"

    # Direct messages do not preload channel history.
    dm_mention =
      slack_envelope("Ev-channel-ctx-dm", %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> hi in DM",
        "channel" => "D-channel-ctx-dm",
        "channel_type" => "im",
        "ts" => "206.000025",
        "event_ts" => "206.000025"
      })

    dm_raw = Jason.encode!(dm_mention)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               dm_mention,
               sign_slack_body(dm_raw, secret),
               dm_raw
             )

    settle_receive({:agent_delivery, ^agent_id, dm_payload, _opts})
    refute Map.has_key?(dm_payload, :pre_deliveries)
    assert length(MockSlack.requests("conversations.history")) == 1

    # Error on conversations.history must fail open and notify the Router.
    MockSlack.respond("conversations.history", %{"ok" => false, "error" => "missing_scope"})

    errored =
      slack_envelope("Ev-channel-ctx-err", %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> status?",
        "channel" => "C-channel-ctx-top",
        "ts" => "206.000030",
        "event_ts" => "206.000030"
      })

    errored_raw = Jason.encode!(errored)

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               errored,
               sign_slack_body(errored_raw, secret),
               errored_raw
             )

    settle_receive({:agent_delivery, ^agent_id, err_payload, _opts})
    refute Map.has_key?(err_payload, :pre_deliveries)

    assert err_payload.content =~
             "Recent channel history immediately before this thread or message was unavailable at ingress"

    assert err_payload.content =~ "im_api.slack.get_channel_history"
  end

  test "a Router that leaves a Slack thread hears only mentions there until one brings it back",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :fake_agent_delivery_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      restore(:salix_im, :agent_delivery_mod, previous_delivery)
      SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
    end)

    secret = "slack-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-thread-leave", secret)
    channel = "C-thread-leave"
    thread_ts = "106.000000"

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.mark_participating(
               group_id,
               connect["connect_id"],
               connect["workspace_id"],
               connect["bot_user_id"],
               channel,
               thread_ts
             )

    goodbye = [%{"type" => "markdown", "text" => "好，需要时再 @ 我"}]

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      "messages" => [
        %{"user" => "U2", "ts" => "106.000000", "text" => "别跟了"},
        %{"user" => "Ubot", "ts" => "106.000009", "text" => "好", "blocks" => goodbye}
      ]
    })

    assert {:ok, %{"status" => "left", "marked" => true}} =
             call(agent_id, "slack", "slack.leave_thread", connect["connect_id"], %{
               "channel" => channel,
               "thread_ts" => thread_ts,
               "locale" => "zh-CN"
             })

    # Ending a turn must not send the goodbye a second time or undo the leave.
    assert {:error, error} =
             call(agent_id, "slack", "slack.reply_message", connect["connect_id"], %{
               "channel" => channel,
               "thread_ts" => thread_ts,
               "text" => "好，需要时再 @ 我"
             })

    assert error =~ "thread_left"
    assert MockSlack.requests("chat.postMessage") == []

    # People there see it left: a grey line under its goodbye, added by the
    # runtime rather than written by the model.
    assert [update] = MockSlack.requests("chat.update")
    assert update.params["ts"] == "106.000009"

    assert Jason.decode!(update.params["blocks"]) ==
             goodbye ++
               [
                 %{
                   "type" => "context",
                   "elements" => [%{"type" => "mrkdwn", "text" => "🔕 已退出这个 thread，@ 我即可回来"}]
                 }
               ]

    send_event = fn event_id, type, text, ts ->
      envelope =
        slack_envelope(event_id, %{
          "type" => type,
          "user" => "U2",
          "text" => text,
          "channel" => channel,
          "channel_type" => "channel",
          "ts" => ts,
          "event_ts" => ts,
          "thread_ts" => thread_ts
        })

      raw = Jason.encode!(envelope)

      SalixIM.ProviderHTTP.handle_slack_event(
        connect,
        envelope,
        sign_slack_body(raw, secret),
        raw
      )
    end

    send_event.("Ev-thread-leave-chatter", "message", "we can take it from here", "106.000001")
    settle_refute_receive({:agent_delivery, ^agent_id, _payload, _opts})

    assert {:ok, :accepted} =
             send_event.(
               "Ev-thread-leave-back",
               "app_mention",
               "<@Ubot> one more thing",
               "106.000002"
             )

    settle_receive({:agent_delivery, ^agent_id, back_payload, _back_opts})
    assert back_payload.content =~ "one more thing"

    assert {:ok, :accepted} =
             send_event.("Ev-thread-leave-after", "message", "and this", "106.000003")

    settle_receive({:agent_delivery, ^agent_id, after_payload, _after_opts})
    assert after_payload.content =~ "and this"
  end

  test "Slack leave incident replay runs through the Router and rejects its terminal duplicate",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    secret = "slack-leave-replay-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "leave-replay", secret)
    channel = "C-leave-replay"
    thread = "1794296536.514159"

    identity = [
      group_id,
      connect["connect_id"],
      connect["workspace_id"],
      connect["bot_user_id"],
      channel,
      thread
    ]

    params = %{"connect_id" => connect["connect_id"], "channel" => channel, "thread_ts" => thread}
    goodbye = Map.put(params, "text", "I will leave. Mention me to return.")

    tool = fn id, operation, args ->
      {:assistant, "", [%{id: id, name: "call", args: %{"tool" => operation, "params" => args}}]}
    end

    finish = fn id, reply ->
      {:assistant, "",
       [
         %{
           id: id,
           name: "end_turn",
           args: %{
             "outcome" => "done",
             "reply" => %{"tool" => "im_api.slack.reply_message", "params" => reply}
           }
         }
       ]}
    end

    MockSlack.respond("chat.postMessage", %{
      "ok" => true,
      "channel" => channel,
      "ts" => "1794297153.625839"
    })

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      "messages" => [
        %{"user" => "U-requester", "ts" => thread, "text" => "please stop"},
        %{"user" => "Ubot", "ts" => "1794297153.625839", "text" => goodbye["text"]}
      ]
    })

    # Replay the observed model calls, including its erroneous terminal reply.
    # Only Slack HTTP and the model are substitutes; ingress, session, tools,
    # participation storage and egress are the production implementations.
    SalixAgent.LLM.Mock.script([
      tool.("replay-goodbye", "im_api.slack.reply_message", goodbye),
      tool.("replay-leave", "im_api.slack.leave_thread", params),
      finish.("replay-duplicate", goodbye),
      {:final, ""}
    ])

    deliver = fn id, event ->
      envelope =
        slack_envelope(
          id,
          Map.merge(
            %{
              "channel" => channel,
              "channel_type" => "channel",
              "thread_ts" => thread
            },
            event
          )
        )

      raw = Jason.encode!(envelope)

      SalixIM.ProviderHTTP.handle_slack_event(
        connect,
        envelope,
        sign_slack_body(raw, secret),
        raw
      )
    end

    assert {:ok, :accepted} =
             deliver.("Ev-replay-stop", %{
               "type" => "app_mention",
               "user" => "U-requester",
               "text" => "<@Ubot> please stop following",
               "ts" => "1794297135.110349"
             })

    assert {:ok, session_id} =
             SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    await_turn = fn call_id ->
      assert eventually(fn ->
               case SalixAgent.TestSupport.SessionData.read(agent_id, session_id) do
                 {:ok, session} ->
                   Enum.any?(session.messages, fn message ->
                     calls = Map.get(message, :tool_calls) || []
                     settled = get_in(message, [:provider_meta, "settled_call", "call"]) || %{}

                     Enum.any?(calls, &(&1["id"] == call_id)) or
                       settled["id"] == call_id
                   end) and session.last_ack_message_id == List.last(session.messages).id

                 _ ->
                   false
               end
             end)

      {:ok, session} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)
      session
    end

    left = await_turn.("replay-duplicate")

    assert apply(SalixStore.SlackRouterThreadParticipations, :status, identity) == :left
    assert length(MockSlack.requests("chat.postMessage")) == 1
    assert length(MockSlack.requests("chat.update")) == 1

    for {{id, event}, index} <-
          Enum.with_index(
            [
              {"human",
               %{"type" => "message", "user" => "U-other", "text" => "is the router terra?"}},
              {"peer",
               %{
                 "type" => "message",
                 "user" => "U-peer",
                 "bot_id" => "B-peer",
                 "text" => "LINE PR is ready"
               }},
              {"peer-files",
               %{
                 "type" => "message",
                 "subtype" => "file_share",
                 "user" => "U-peer",
                 "bot_id" => "B-peer",
                 "text" => "screenshots",
                 "files" => [%{"id" => "F-shot", "mimetype" => "image/png"}]
               }},
              {"peer-mention",
               %{
                 "type" => "app_mention",
                 "user" => "U-peer",
                 "bot_id" => "B-peer",
                 "text" => "<@Ubot> look"
               }}
            ],
            1
          ) do
      assert {:error, :ignored} =
               deliver.("Ev-replay-" <> id, Map.put(event, "ts", "1794298300.00000#{index}"))
    end

    SystemsClock.settle()
    assert length(MockSlack.requests("chat.postMessage")) == 1
    assert apply(SalixStore.SlackRouterThreadParticipations, :status, identity) == :left

    SalixAgent.LLM.Mock.script([finish.("replay-return", Map.put(params, "text", "I am back."))])

    assert {:ok, :accepted} =
             deliver.("Ev-replay-return", %{
               "type" => "app_mention",
               "user" => "U-requester",
               "text" => "<@Ubot> come back",
               "ts" => "1794298400.000001"
             })

    returned = await_turn.("replay-return")

    assert length(MockSlack.requests("chat.postMessage")) == 2,
           inspect(Enum.take(returned.messages, -8), limit: :infinity, printable_limit: :infinity)

    assert apply(SalixStore.SlackRouterThreadParticipations, :status, identity) == :participating
    assert List.last(MockSlack.requests("chat.postMessage")).params["thread_ts"] == thread

    # The goodbye already answered the requester, so the terminal duplicate
    # has nobody left to answer: it is refused before any send.
    duplicate = Enum.find(left.messages, &(&1[:tool_call_id] == "replay-duplicate"))

    assert duplicate, inspect(Enum.take(left.messages, -4), limit: :infinity)
    assert duplicate[:public_summary] =~ "person waiting in this activation"
  end

  test "Slack Router participation is isolated by connect, installation, channel, and thread identity",
       %{
         tenant: tenant,
         group_id: group_id
       } do
    secret = "slack-secret"

    participating_connect =
      seed_slack_inbound_connect(group_id, tenant, "sl-cache-identity-a", secret)

    other_connect =
      seed_slack_inbound_connect(group_id, tenant, "sl-cache-identity-b", secret)

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.record(
               group_id,
               participating_connect["connect_id"],
               participating_connect["workspace_id"],
               participating_connect["bot_user_id"],
               "C-cache-identity",
               "106.0"
             )

    assert SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             participating_connect["connect_id"],
             participating_connect["workspace_id"],
             participating_connect["bot_user_id"],
             "C-cache-identity",
             "106.0"
           )

    refute SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             other_connect["connect_id"],
             other_connect["workspace_id"],
             other_connect["bot_user_id"],
             "C-cache-identity",
             "106.0"
           )

    refute SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             participating_connect["connect_id"],
             "T-other",
             participating_connect["bot_user_id"],
             "C-cache-identity",
             "106.0"
           )

    refute SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             participating_connect["connect_id"],
             participating_connect["workspace_id"],
             "Ubot-other",
             "C-cache-identity",
             "106.0"
           )

    refute SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             participating_connect["connect_id"],
             participating_connect["workspace_id"],
             participating_connect["bot_user_id"],
             "C-other-channel",
             "106.0"
           )

    refute SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             participating_connect["connect_id"],
             participating_connect["workspace_id"],
             participating_connect["bot_user_id"],
             "C-cache-identity",
             "106.9"
           )

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      "messages" => [%{"type" => "message", "user" => "U1", "ts" => "106.0"}]
    })

    envelope =
      slack_envelope("Ev-cache-identity-isolated", %{
        "type" => "message",
        "user" => "U2",
        "text" => "do not borrow another connect's participation",
        "channel" => "C-cache-identity",
        "channel_type" => "channel",
        "ts" => "106.1",
        "thread_ts" => "106.0"
      })

    raw = Jason.encode!(envelope)

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               other_connect,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert length(MockSlack.requests("conversations.replies")) == 1
  end

  test "Slack Router participation does not survive OAuth reauthorization to another installation",
       %{
         tenant: tenant,
         group_id: group_id
       } do
    secret = "slack-secret"
    original = seed_slack_inbound_connect(group_id, tenant, "sl-cache-reauthorize", secret)

    assert :ok =
             SalixStore.SlackRouterThreadParticipations.record(
               group_id,
               original["connect_id"],
               original["workspace_id"],
               original["bot_user_id"],
               "C-cache-reauthorize",
               "106.5"
             )

    assert {:ok, reset} =
             SalixIM.ProviderConnects.update_slack_im_connect(
               tenant,
               group_id,
               original["connect_id"],
               %{"reset_oauth" => true}
             )

    assert {:ok, _public_connect} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(reset, %{
               "bot_token" => "xoxb-reauthorized",
               "bot_id" => "B-reauthorized",
               "bot_user_id" => "Ubot-reauthorized",
               "bot_username" => "reauthorized-bot",
               "workspace_id" => "T-reauthorized",
               "workspace_name" => "Reauthorized workspace",
               "enterprise_id" => nil,
               "owner_user_id" => "Uowner"
             })

    assert {:ok, reauthorized} =
             SalixIM.ProviderConnects.get_active_connect_by_id(
               group_id,
               original["connect_id"],
               "slack"
             )

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      "messages" => [
        %{"type" => "message", "user" => "U1", "ts" => "106.5"},
        %{"type" => "message", "user" => original["bot_user_id"], "ts" => "106.6"}
      ]
    })

    envelope =
      slack_envelope("Ev-cache-reauthorized", %{
        "type" => "message",
        "user" => "U2",
        "text" => "do not reuse the previous installation's participation",
        "channel" => "C-cache-reauthorize",
        "channel_type" => "channel",
        "ts" => "106.7",
        "thread_ts" => "106.5"
      })
      |> Map.put("team_id", reauthorized["workspace_id"])

    raw = Jason.encode!(envelope)

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               reauthorized,
               envelope,
               sign_slack_body(raw, secret),
               raw
             )

    assert [%{auth: "Bearer xoxb-reauthorized"}] =
             MockSlack.requests("conversations.replies")

    assert SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             original["connect_id"],
             original["workspace_id"],
             original["bot_user_id"],
             "C-cache-reauthorize",
             "106.5"
           )

    refute SalixStore.SlackRouterThreadParticipations.participating?(
             group_id,
             reauthorized["connect_id"],
             reauthorized["workspace_id"],
             reauthorized["bot_user_id"],
             "C-cache-reauthorize",
             "106.5"
           )
  end

  test "a Slack question card's first answer reaches the Router as that person's message", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    secret = "slack-question-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-question", secret)
    MockSlack.respond("chat.postMessage", %{"ok" => true, "channel" => "C1", "ts" => "500.1"})

    assert {:ok, %{"ts" => "500.1"}} =
             SalixIM.Provider.Slack.call(nil, tenant, connect, "slack.reply_message", %{
               "channel" => "C1",
               "thread_ts" => "500.0",
               "text" => "Which Node line should the station take?",
               "question" => %{
                 "type" => "options",
                 "locale" => "zh-CN",
                 "assignee" => "U9",
                 "options" => [
                   %{"label" => "Upgrade now", "recommended" => true},
                   %{"label" => "Wait for Electron", "detail" => "Keeps one Node version"}
                 ]
               }
             })

    posted = MockSlack.last_request("chat.postMessage").params
    blocks = Jason.decode!(posted["blocks"])
    actions = Enum.find(blocks, &(&1["block_id"] == "bft_question_actions"))
    [pick, send] = actions["elements"]

    # The recommended option is shown last and chosen already.
    assert Enum.map(pick["options"], & &1["text"]["text"]) == ["Wait for Electron", "Upgrade now"]
    assert pick["initial_option"]["value"] == "1"
    assert send["text"]["text"] == "确认"

    # The card mentions who decides, and is marked while it waits.
    assert %{"elements" => [%{"text" => "⏳ 等待 <@U9> 决定"}]} =
             Enum.find(blocks, &(&1["block_id"] == "bft_question_waiting"))

    # The card's own marks (a press, like a mention, also gets :eyes:).
    marks = fn ->
      for method <- ["reactions.add", "reactions.remove"],
          request <- MockSlack.requests(method),
          request.params["name"] in ["bell", "white_check_mark"],
          do: {method, request.params["timestamp"], request.params["name"]}
    end

    assert eventually(fn -> marks.() == [{"reactions.add", "500.1", "bell"}] end)

    press = fn user, action_ts ->
      payload = %{
        "type" => "block_actions",
        "api_app_id" => "A1",
        "team" => %{"id" => "T1"},
        "user" => %{"id" => user},
        "channel" => %{"id" => "C1"},
        "message" => %{
          "ts" => "500.1",
          "thread_ts" => "500.0",
          "text" => posted["text"],
          "blocks" => blocks
        },
        "actions" => [Map.put(send, "action_ts", action_ts)],
        "state" => %{
          "values" => %{
            "bft_question_actions" => %{
              "bft_question_pick" => %{"selected_option" => %{"value" => "1"}}
            }
          }
        }
      }

      raw = "payload=" <> URI.encode_www_form(Jason.encode!(payload))

      SalixIM.ProviderHTTP.handle_slack_interaction(
        "A1",
        payload,
        sign_slack_body(raw, secret),
        raw
      )
    end

    SalixAgent.LLM.Mock.script([{:final, "ack"}])
    assert {:ok, :accepted} = press.("U1", "500.2")

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:slack:#{connect["connect_id"]}:question:C1:500.1",
      "Upgrade now"
    )

    # The card now says who answered what, with nothing left to press.
    [update] = MockSlack.requests("chat.update")
    assert update.params["ts"] == "500.1"
    answered = Jason.decode!(update.params["blocks"])
    refute Enum.any?(answered, &(&1["type"] in ["actions", "input"]))

    assert List.last(answered)["elements"] == [
             %{"type" => "mrkdwn", "text" => "✓ <@U1> 回答：Upgrade now"}
           ]

    refute Enum.any?(answered, &(&1["block_id"] == "bft_question_waiting"))

    # Anyone may answer; the card no longer waits.
    assert eventually(fn ->
             Enum.sort(marks.()) == [
               {"reactions.add", "500.1", "bell"},
               {"reactions.add", "500.1", "white_check_mark"},
               {"reactions.remove", "500.1", "bell"}
             ]
           end)

    # A later press is told so, only to its presser, and changes nothing.
    assert {:ok, :accepted} = press.("U2", "500.3")

    assert [%{params: %{"user" => "U2", "text" => "这个问题已经有人回答过了。"}}] =
             MockSlack.requests("chat.postEphemeral")

    assert length(MockSlack.requests("chat.update")) == 1

    # Two more cards in the thread: one for U9, one for U8.
    for {ts, assignee} <- [{"500.5", "U9"}, {"500.6", "U8"}] do
      MockSlack.respond("chat.postMessage", %{"ok" => true, "channel" => "C1", "ts" => ts})

      assert {:ok, %{"ts" => ^ts}} =
               SalixIM.Provider.Slack.call(nil, tenant, connect, "slack.reply_message", %{
                 "channel" => "C1",
                 "thread_ts" => "500.0",
                 "text" => "Ship on Friday?",
                 "question" => %{"type" => "text", "locale" => "zh-CN", "assignee" => assignee}
               })
    end

    reply_envelope = fn user, ts ->
      slack_envelope("Ev-question-reply-" <> ts, %{
        "type" => "app_mention",
        "user" => user,
        "text" => "<@Ubot> Friday works",
        "channel" => "C1",
        "channel_type" => "channel",
        "ts" => ts,
        "event_ts" => ts,
        "thread_ts" => "500.0"
      })
    end

    reply = fn user, ts ->
      envelope = reply_envelope.(user, ts)
      raw = Jason.encode!(envelope)

      SalixIM.ProviderHTTP.handle_slack_event(
        connect,
        envelope,
        sign_slack_body(raw, secret),
        raw
      )
    end

    SalixAgent.LLM.Mock.script([{:final, "ack"}, {:final, "ack"}])

    # Ingress reads whether a message answers an open card before the
    # delivery closes it: only a card's decider does.
    refute SalixIM.OpenQuestionCards.answers_open_card?(
             :slack,
             connect,
             reply_envelope.("U7", "500.7")
           )

    assert SalixIM.OpenQuestionCards.answers_open_card?(
             :slack,
             connect,
             reply_envelope.("U9", "500.8")
           )

    # A reply of someone the cards do not wait for closes none of them.
    assert {:ok, :accepted} = reply.("U7", "500.7")
    # U9's plain reply closes the card that waits for U9, and only that one.
    assert {:ok, :accepted} = reply.("U9", "500.8")

    assert eventually(fn -> length(MockSlack.requests("chat.update")) == 2 end)
    SystemsClock.settle()

    closed = MockSlack.last_request("chat.update").params
    assert closed["ts"] == "500.5"

    assert List.last(Jason.decode!(closed["blocks"]))["elements"] == [
             %{"type" => "mrkdwn", "text" => "✓ <@U9> 回答：Friday works"}
           ]

    assert {"reactions.add", "500.5", "white_check_mark"} in marks.()

    # The other card stays open, read again from the store; a press of the
    # closed card is told it was answered.
    assert :slack
           |> SalixIM.OpenQuestionCards.open(connect, "C1", "500.0")
           |> Enum.map(& &1["id"]) == ["500.6"]

    payload = %{
      "type" => "block_actions",
      "api_app_id" => "A1",
      "team" => %{"id" => "T1"},
      "user" => %{"id" => "U1"},
      "channel" => %{"id" => "C1"},
      "message" => %{"ts" => "500.5", "thread_ts" => "500.0", "text" => "Ship on Friday?"},
      "actions" => [
        %{
          "action_id" => "bft_question_send",
          "value" => ~s({"k":"zh-CN"}),
          "action_ts" => "501.0"
        }
      ],
      "state" => %{
        "values" => %{
          "bft_question_text" => %{"bft_question_text" => %{"value" => "Monday"}}
        }
      }
    }

    raw = "payload=" <> URI.encode_www_form(Jason.encode!(payload))

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_interaction(
               "A1",
               payload,
               sign_slack_body(raw, secret),
               raw
             )

    assert %{params: %{"user" => "U1", "text" => "这个问题已经有人回答过了。"}} =
             MockSlack.last_request("chat.postEphemeral")

    assert length(MockSlack.requests("chat.update")) == 2

    # A top-level card in a Slack DM is closed by an unthreaded DM reply.
    MockSlack.respond("chat.postMessage", %{"ok" => true, "channel" => "D1", "ts" => "600.1"})

    assert {:ok, %{"ts" => "600.1"}} =
             SalixIM.Provider.Slack.call(nil, tenant, connect, "slack.post_message", %{
               "channel" => "D1",
               "text" => "Ship from DM?",
               "question" => %{"type" => "text", "locale" => "zh-CN", "assignee" => "U9"}
             })

    dm_envelope =
      slack_envelope("Ev-question-dm-reply", %{
        "type" => "message",
        "user" => "U9",
        "text" => "Yes in DM",
        "channel" => "D1",
        "channel_type" => "im",
        "ts" => "600.2",
        "event_ts" => "600.2"
      })

    dm_raw = Jason.encode!(dm_envelope)
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    assert {:ok, :accepted} =
             SalixIM.ProviderHTTP.handle_slack_event(
               connect,
               dm_envelope,
               sign_slack_body(dm_raw, secret),
               dm_raw
             )

    assert eventually(fn -> length(MockSlack.requests("chat.update")) == 3 end)
    SystemsClock.settle()

    dm_closed = MockSlack.last_request("chat.update").params
    assert dm_closed["channel"] == "D1"
    assert dm_closed["ts"] == "600.1"

    assert List.last(Jason.decode!(dm_closed["blocks"]))["elements"] == [
             %{"type" => "mrkdwn", "text" => "✓ <@U9> 回答：Yes in DM"}
           ]

    assert SalixIM.OpenQuestionCards.open(:slack, connect, "D1", nil) == []
  end

  test "Slack thread replies settle through explicit exact-target egress only", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    # External Slack input owns an exact provider-reply obligation. The model
    # must resolve it through an explicit same-thread call; ordinary assistant
    # final text remains session-only and must not create an extra Slack post.
    secret = "slack-secret"
    connect = seed_slack_inbound_connect(group_id, tenant, "sl-thread-silent", secret)

    MockSlack.respond("chat.postMessage", %{
      "ok" => true,
      "channel" => "C1",
      "ts" => "300.4"
    })

    SalixAgent.LLM.Mock.script(
      Enum.flat_map(1..2, fn index ->
        [
          {:assistant, "",
           [
             %{
               id: "slack-thread-explicit-reply-#{index}",
               name: "call",
               args: %{
                 "tool" => "im_api.slack.reply_message",
                 "params" => %{
                   "connect_id" => connect["connect_id"],
                   "channel" => "C1",
                   "thread_ts" => "300.0",
                   "text" => "explicit thread reply #{index}"
                 }
               }
             }
           ]},
          {:final, "session-only final #{index}"}
        ]
      end)
    )

    MockSlack.respond("conversations.replies", %{
      "ok" => true,
      "messages" => [
        %{"type" => "message", "user" => "U1", "text" => "root", "ts" => "300.0"},
        %{"type" => "message", "user" => "Ubot", "text" => "bot reply", "ts" => "300.1"}
      ]
    })

    for {{event_id, user_id, text, ts}, index} <-
          Enum.with_index(
            [
              {"Ev-thread-silent-a", "U1", "first thread reply", "300.2"},
              {"Ev-thread-silent-b", "U2", "second thread reply", "300.3"}
            ],
            1
          ) do
      envelope =
        slack_envelope(event_id, %{
          "type" => "message",
          "user" => user_id,
          "text" => text,
          "channel" => "C1",
          "channel_type" => "channel",
          "ts" => ts,
          "thread_ts" => "300.0"
        })

      raw = Jason.encode!(envelope)

      assert {:ok, :accepted} =
               SalixIM.ProviderHTTP.handle_slack_event(
                 connect,
                 envelope,
                 sign_slack_body(raw, secret),
                 raw
               )

      assert_router_session_delivery(
        tenant,
        group_id,
        agent_id,
        "im_provider:slack:#{connect["connect_id"]}:#{event_id}",
        text
      )

      assert eventually(fn -> length(MockSlack.requests("chat.postMessage")) == index end, 1200)
    end

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    assert eventually(fn ->
             case SalixAgent.TestSupport.SessionData.read(agent_id, session_id) do
               {:ok, session} -> Enum.count(session.messages, &(&1.role == "user")) == 2
               _ -> false
             end
           end)

    {:ok, session} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)
    assert Enum.count(session.messages, &(&1.role == "user")) == 2
    assert length(MockSlack.requests("conversations.replies")) == 1

    rendered_requests =
      Enum.map(MockSlack.requests("chat.postMessage"), fn request ->
        Map.update!(request.params, "blocks", &Jason.decode!/1)
      end)

    assert rendered_requests == [
             %{
               "blocks" => [
                 %{"type" => "markdown", "text" => "explicit thread reply 1"}
               ],
               "channel" => "C1",
               "thread_ts" => "300.0",
               "text" => "explicit thread reply 1"
             },
             %{
               "blocks" => [
                 %{"type" => "markdown", "text" => "explicit thread reply 2"}
               ],
               "channel" => "C1",
               "thread_ts" => "300.0",
               "text" => "explicit thread reply 2"
             }
           ]

    refute inspect(MockSlack.requests("chat.postMessage")) =~ "session-only final"
  end

  test "Feishu meeting fast path requires a real bot mention and bypasses the Router", %{
    tenant: tenant,
    group_id: group_id
  } do
    parent = SystemsRuntime.Proc.self()
    previous = SystemsRuntime.get_env(:salix_im, :meeting_provider_handler)

    SystemsRuntime.put_env(:salix_im, :meeting_provider_handler, fn connect, envelope ->
      SystemsRuntime.Proc.send(
        parent,
        {:meeting_provider_called, connect["connect_id"], envelope}
      )

      {:ok, :handled}
    end)

    on_exit(fn -> restore(:salix_im, :meeting_provider_handler, previous) end)

    connect =
      seed_connect(group_id, "fs-meeting-fast-path", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_meeting",
        "bot_open_id" => "ou_bot",
        "verification_token" => "verify-token",
        "status" => "connected"
      })

    real_mention = %{
      "schema" => "2.0",
      "header" => %{
        "app_id" => "cli_meeting",
        "event_id" => "evt_meeting_real",
        "token" => "verify-token"
      },
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_user"}},
        "message" => %{
          "message_id" => "om_meeting_real",
          "chat_id" => "oc_meeting",
          "chat_type" => "group",
          "thread_id" => "omt_meeting",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "BFT"}
          ],
          "content" =>
            Jason.encode!(%{"text" => "@_user_1 入会 https://meet.google.com/abc-defg-hij"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "handled"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               real_mention,
               [],
               Jason.encode!(real_mention)
             )

    settle_receive({:meeting_provider_called, "fs-meeting-fast-path", ^real_mention})

    textual_mention =
      put_in(real_mention, ["header", "event_id"], "evt_meeting_textual")
      |> put_in(["event", "message", "message_id"], "om_meeting_textual")
      |> put_in(["event", "message", "mentions"], [])
      |> put_in(
        ["event", "message", "content"],
        Jason.encode!(%{"text" => "@jinfei-bft-test 入会 https://meet.google.com/abc-defg-hij"})
      )

    assert {:error, {:ignored, :no_bot_mention}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               textual_mention,
               [],
               Jason.encode!(textual_mention)
             )

    settle_refute_receive({:meeting_provider_called, _, _}, 50)
  end

  test "a Feishu question card's first answer reaches the Router as that person's message", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    connect =
      seed_connect(group_id, "fs-question", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_q",
        "verification_token" => "verify-token",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    {:ok, question} =
      SalixIM.QuestionCard.normalize(%{
        "type" => "options",
        "locale" => "zh-CN",
        "options" => [%{"label" => "现在升级"}, %{"label" => "等 Electron"}]
      })

    {:ok, card} =
      SalixIM.QuestionCard.feishu_card("选哪个？", question, %{"chat_type" => "group"})

    %{"elements" => [_select, %{"behaviors" => [%{"value" => value}]}]} =
      Enum.find(card["body"]["elements"], &(&1["tag"] == "form"))

    press = fn open_id, choice ->
      envelope = %{
        "schema" => "2.0",
        "header" => %{
          "token" => "verify-token",
          "app_id" => "cli_q",
          "event_type" => "card.action.trigger",
          "event_id" => "evt_press_" <> open_id
        },
        "event" => %{
          "operator" => %{"open_id" => open_id},
          "action" => %{
            "tag" => "button",
            "value" => value,
            "form_value" => %{"bft_question_choice" => choice}
          },
          "context" => %{"open_message_id" => "om_card", "open_chat_id" => "oc_q"}
        }
      }

      SalixIM.ProviderHTTP.handle_feishu_event(connect, envelope, [], Jason.encode!(envelope))
    end

    assert {:ok, %{"toast" => %{"type" => "success"}, "card" => %{"data" => answered}}} =
             press.("ou_alice", "1")

    assert Jason.encode!(answered) =~ "<at id=ou_alice></at> 回答：等 Electron"

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:feishu:fs-question:om_card",
      "等 Electron"
    )

    message =
      router_session_message!(group_id, agent_id, "im_provider:feishu:fs-question:om_card")

    assert message.trusted_origin["source_text"] == "等 Electron"

    # A later press is told the card was answered, and says nothing.
    assert {:ok, %{"toast" => %{"type" => "info", "content" => "这个问题已经有人回答过了。"}} = later} =
             press.("ou_bob", "0")

    refute Map.has_key?(later, "card")
  end

  test "one person's Feishu bot takes its owner's messages from its long connection, and nobody else's",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    connect =
      seed_connect(group_id, "fs-owner", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_owner",
        "bot_open_id" => "ou_bot",
        "status" => "connected",
        "events" => "socket",
        "owner_only" => true,
        "owner_open_id" => "ou_owner"
      })

    message = fn message_id, open_id ->
      %{
        "schema" => "2.0",
        "header" => %{
          "app_id" => "cli_owner",
          "event_type" => "im.message.receive_v1",
          "event_id" => "evt_" <> message_id
        },
        "event" => %{
          "sender" => %{"sender_type" => "user", "sender_id" => %{"open_id" => open_id}},
          "message" => %{
            "message_id" => message_id,
            "chat_id" => "oc_owner",
            "chat_type" => "p2p",
            "message_type" => "text",
            "content" => Jason.encode!(%{"text" => "hello from " <> open_id})
          }
        }
      }
    end

    assert {:ok, %{ignored: true, ignored_reason: "not_owner"}} =
             SalixIM.ProviderHTTP.handle_feishu_socket_event(
               connect,
               message.("om_other", "ou_other")
             )

    assert {:ok, %{ignored: true, ignored_reason: "not_owner"}} =
             SalixIM.ProviderHTTP.handle_feishu_socket_event(
               Map.put(connect, "owner_open_id", ""),
               message.("om_ownerless", "ou_owner")
             )

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_socket_event(
               connect,
               message.("om_mine", "ou_owner")
             )

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:feishu:fs-owner:om_mine",
      "hello from ou_owner"
    )

    # Only a connect on the long connection takes events from it.
    assert {:error, :invalid_envelope} =
             SalixIM.ProviderHTTP.handle_feishu_socket_event(
               Map.delete(connect, "events"),
               message.("om_webhook", "ou_owner")
             )
  end

  test "a Feishu bot added to a group asks the Router for one optional welcome there", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    connect =
      seed_connect(group_id, "fs-join", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_join",
        "bot_open_id" => "ou_bot",
        "status" => "connected",
        "events" => "socket"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{
        "app_id" => "cli_join",
        "event_type" => "im.chat.member.bot.added_v1",
        "event_id" => "evt_join"
      },
      "event" => %{
        "chat_id" => "oc_join",
        "operator_id" => %{"open_id" => "ou_inviter"},
        "name" => "Launch"
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_socket_event(connect, envelope)

    source_id = "im_provider:feishu:fs-join:channel_joined:oc_join:evt_join"

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      source_id,
      "im_api.feishu.send_message"
    )

    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(group_id)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        group_id,
        conversation["conversation_id"],
        limit: 50
      )

    assert [_origin] =
             for(
               message <- messages,
               origin = get_in(message, ["agent_input", :trusted_origin]),
               origin["source_message_id"] == source_id,
               do: origin
             )
  end

  test "Feishu inbound delivers a group message that mentions the bot", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    start_supervised!(MockProviderRuntime)
    enable_lark_suite_progress_card()
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    connect =
      seed_connect(group_id, "fs-group-mention", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_gm",
        "app_name" => "Bridge Recipient",
        "app_secret" => "feishu-recipient-app-secret",
        "verification_token" => "verify-token",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    recipient_identity = %{
      "provider" => "feishu",
      "display_name" => "Bridge Recipient",
      "user_id" => "ou_bot",
      "app_id" => "cli_gm"
    }

    envelope = %{
      "schema" => "2.0",
      "recipient_im_identity" => %{
        "provider" => "feishu",
        "display_name" => "forged Feishu recipient",
        "user_id" => "ou_forged"
      },
      "header" => %{"token" => "verify-token", "app_id" => "cli_gm"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_1"}},
        "message" => %{
          "message_id" => "om_gm",
          "chat_id" => "oc_gm",
          "chat_type" => "group",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Bridge"}
          ],
          "content" => Jason.encode!(%{"text" => "@_user_1 please help"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:feishu:fs-group-mention:om_gm",
      "please help"
    )

    source_id = "im_provider:feishu:fs-group-mention:om_gm"
    message = router_session_message!(group_id, agent_id, source_id)
    assert message.trusted_origin["provider"] == "feishu"
    assert message.trusted_origin["source_message_id"] == source_id
    assert message.trusted_origin["source_text"] == "@Bridge please help"

    source_context = router_source_context!(group_id, agent_id, "provider=feishu")
    assert recipient_im_identity_from_context!(source_context) == recipient_identity
    refute source_context =~ "forged Feishu recipient"
    refute source_context =~ "ou_forged"
    refute source_context =~ "feishu-recipient-app-secret"
    refute source_context =~ "verify-token"

    assert_router_source_context(group_id, agent_id, [
      "provider=feishu",
      "chat_id=oc_gm",
      "message_id=om_gm",
      "im_api.feishu.reply_text"
    ])

    # The mention is a request: OnIt as the Router accepts it, before any turn.
    assert eventually(fn -> MockProviderRuntime.requests(:feishu_add_reaction) != [] end)

    receipt = SalixIM.Provider.LarkSuite.Emojis.receipt("om_gm")

    assert [%{message_id: "om_gm", params: %{"reaction_type" => %{"emoji_type" => ^receipt}}}] =
             MockProviderRuntime.requests(:feishu_add_reaction)
  end

  # Production, 2026-11-06: a person replied to a message with only a mention
  # of the bot. The Router saw `<p> </p>` and no reference to the message
  # replied to, judged it empty, and ended its turn silently.
  test "a Feishu reply that only mentions the bot reaches the Router as a bare mention of the replied message",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    connect =
      seed_connect(group_id, "fs-bare-mention", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_bm",
        "app_secret" => "feishu-bare-mention-secret",
        "verification_token" => "verify-token",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_bm"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_1"}, "sender_type" => "user"},
        "message" => %{
          "message_id" => "om_bare",
          "root_id" => "om_quoted",
          "parent_id" => "om_quoted",
          "chat_id" => "oc_bm",
          "chat_type" => "group",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Bridge"}
          ],
          "content" => Jason.encode!(%{"text" => "<p>@_user_1 </p>"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    source_id = "im_provider:feishu:fs-bare-mention:om_bare"

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      source_id,
      "[mentioned the bot with no text]"
    )

    message = router_session_message!(group_id, agent_id, source_id)
    assert message.trusted_origin["source_text"] == "[mentioned the bot with no text]"

    assert_router_source_context(group_id, agent_id, [
      "message_id=om_bare",
      "bot_mentioned=true",
      "This message replies to message_id=om_quoted",
      "im_api.feishu.get_message",
      "Never silently end a bare mention"
    ])
  end

  # Production, 2026-11-09: in a thread the Router had answered, a person
  # worked with another bot. The Router saw no sign of whom each message
  # mentioned, read "@_user_1 OK" as a raw key, and answered messages that
  # were meant for the other bot.
  test "a Feishu message tells the Router whether it mentions the bot, and names other mentions",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    connect =
      seed_connect(group_id, "fs-other-mention", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_om",
        "verification_token" => "verify-token",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_om"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_1"}, "sender_type" => "user"},
        "message" => %{
          "message_id" => "om_other_bot",
          "chat_id" => "oc_om",
          "chat_type" => "p2p",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_other"}, "name" => "Other Bot"}
          ],
          "content" => Jason.encode!(%{"text" => "@_user_1 OK"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    source_id = "im_provider:feishu:fs-other-mention:om_other_bot"
    assert_router_session_delivery(tenant, group_id, agent_id, source_id, "@Other Bot OK")

    message = router_session_message!(group_id, agent_id, source_id)
    assert message.trusted_origin["source_text"] == "@Other Bot OK"

    assert_router_source_context(group_id, agent_id, [
      "message_id=om_other_bot",
      "bot_mentioned=false"
    ])
  end

  # Production, 2026-11-10: a person mentioned the Router and another bot
  # with no other text. Ingress dropped the Router's own mention, so the
  # Router read only "@ClaudeCode", took the message for the other bot and
  # stayed silent.
  test "a Feishu message that mentions the bot and another bot names both",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    connect =
      seed_connect(group_id, "fs-two-bots", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_tb",
        "verification_token" => "verify-token",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_tb"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_1"}, "sender_type" => "user"},
        "message" => %{
          "message_id" => "om_two_bots",
          "chat_id" => "oc_tb",
          "chat_type" => "group",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Comma"},
            %{"key" => "@_user_2", "id" => %{"open_id" => "ou_other"}, "name" => "Other Bot"}
          ],
          "content" => Jason.encode!(%{"text" => "@_user_1 @_user_2"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    source_id = "im_provider:feishu:fs-two-bots:om_two_bots"
    assert_router_session_delivery(tenant, group_id, agent_id, source_id, "@Comma @Other Bot")

    message = router_session_message!(group_id, agent_id, source_id)
    assert message.trusted_origin["source_text"] == "@Comma @Other Bot"
    assert_router_source_context(group_id, agent_id, ["bot_mentioned=true"])
  end

  test "a one-shot Feishu schedule wakes the Router and sends structured mentions exactly once",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    connect =
      seed_connect(group_id, "fs-scheduled-live-send", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_scheduled_live_send",
        "app_name" => "Bridge",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)
    {:ok, _pid} = SalixAgent.Fleet.ensure_started(agent_id, create: false)

    SalixAgent.LLM.Mock.script([
      {:assistant, "发送到飞书群",
       [
         %{
           id: "scheduled-live-send",
           name: "call",
           args: %{
             "tool" => "im_api.feishu.send_text",
             "params" => %{
               "connect_id" => connect["connect_id"],
               "receive_id" => "oc_schedule_team",
               "text" => "会议将在十分钟后开始，请准备材料",
               "mentions" => [%{"user_id" => "ou_alice", "name" => "Alice"}],
               "mention_all" => true
             }
           }
         }
       ]},
      {:final, "done"}
    ])

    prompt =
      ~s(Call im_api.feishu.send_text with connect_id="#{connect["connect_id"]}", receive_id="oc_schedule_team", text="会议将在十分钟后开始，请准备材料", mentions=[{"user_id":"ou_alice","name":"Alice"}], mention_all=true.)

    schedule =
      SalixAgent.Tools.Schedules.create_schedule(
        %{
          "run_at" => "2027-01-02T09:50:00+08:00",
          "prompt" => prompt
        },
        %{agent_id: agent_id, session_id: session_id, state: nil}
      )
      |> Jason.decode!()

    run_at = schedule["run_at"]
    schedule_id = schedule["id"]

    assert {:ok, %{fired: [^schedule_id], failed: []}} =
             SalixCluster.Schedules.run_once(now: run_at)

    assert eventually(fn -> length(MockProviderRuntime.requests(:feishu_message)) == 1 end)

    [message] = MockProviderRuntime.requests(:feishu_message)
    assert message.query["receive_id_type"] == "chat_id"
    assert message.params["receive_id"] == "oc_schedule_team"
    assert message.params["msg_type"] == "post"

    assert get_in(Jason.decode!(message.params["content"]), ["zh_cn", "content"]) == [
             [
               %{"tag" => "at", "user_id" => "ou_alice", "user_name" => "Alice"},
               %{"tag" => "at", "user_id" => "all", "user_name" => "所有人"}
             ],
             [%{"tag" => "md", "text" => "会议将在十分钟后开始，请准备材料"}]
           ]

    assert {:error, :not_found} = SalixCluster.Schedules.get(schedule_id)

    assert {:ok, %{fired: [], failed: []}} =
             SalixCluster.Schedules.run_once(now: run_at + 1)

    assert length(MockProviderRuntime.requests(:feishu_message)) == 1

    assert eventually(fn ->
             case SalixAgent.TestSupport.SessionData.read(agent_id, session_id) do
               {:ok, session} ->
                 session.messages
                 |> tool_terminal_content("scheduled-live-send")
                 |> then(&(is_binary(&1) and String.contains?(&1, "om_sent")))

               _ ->
                 false
             end
           end)
  end

  test "a schedule owned by a replaced Router cannot send through the Feishu connect", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: old_router_id
  } do
    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    connect =
      seed_connect(group_id, "fs-replaced-router-schedule", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_replaced_router_schedule",
        "app_name" => "Bridge",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    {:ok, old_session_id} =
      SalixIM.ProviderConnects.agent_group_router_session_id(old_router_id, group_id)

    {:ok, _pid} = SalixAgent.Fleet.ensure_started(old_router_id, create: false)

    SalixAgent.LLM.Mock.script([
      {:assistant, "尝试发送旧 Router 的定时消息",
       [
         %{
           id: "stale-router-send",
           name: "call",
           args: %{
             "tool" => "im_api.feishu.send_text",
             "params" => %{
               "connect_id" => connect["connect_id"],
               "receive_id" => "oc_schedule_team",
               "text" => "stale Router must not send"
             }
           }
         }
       ]},
      {:final, "done"}
    ])

    schedule =
      SalixAgent.Tools.Schedules.create_schedule(
        %{
          "run_at" => "2027-01-02T09:50:00+08:00",
          "prompt" => "Send the configured Feishu reminder now."
        },
        %{agent_id: old_router_id, session_id: old_session_id, state: nil}
      )
      |> Jason.decode!()

    {:ok, new_router} =
      create_control_agent(
        %{"name" => "Replacement Router", "group_id" => group_id, "role" => "router"},
        tenant
      )

    {:ok, _group} =
      SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
        Map.put(group, "router_agent_id", new_router["agent_id"])
      end)

    assert {:ok, %{fired: [schedule_id], failed: []}} =
             SalixCluster.Schedules.run_once(now: schedule["run_at"])

    assert schedule_id == schedule["id"]

    assert eventually(fn ->
             case SalixAgent.TestSupport.SessionData.read(old_router_id, old_session_id) do
               {:ok, session} ->
                 Enum.any?(session.messages, fn message ->
                   message.role == "tool" and message.tool_call_id == "stale-router-send"
                 end)

               _ ->
                 false
             end
           end)

    assert MockProviderRuntime.requests(:feishu_message) == []
  end

  test "Feishu mention reads earlier facts from its explicit current thread and replies", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    connect =
      seed_connect(group_id, "fs-history-answer", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_history_answer",
        "app_name" => "Bridge",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    MockProviderRuntime.feishu_message_responder(fn _query ->
      %{
        "items" => [
          %{
            "message_id" => "om_office_facts",
            "chat_id" => "oc_history",
            "root_id" => "om_office_root",
            "thread_id" => "omt_office",
            "msg_type" => "text",
            "sender" => %{"id" => "ou_admin", "sender_name" => "Admin"},
            "body" => %{
              "content" =>
                Jason.encode!(%{
                  "text" => "WiFi 密码是 Comma-2026；公司地址是上海市徐汇区 100 号"
                })
            }
          }
        ],
        "has_more" => false,
        "page_token" => ""
      }
    end)

    SalixAgent.LLM.Mock.script([
      {:assistant, "先读取当前话题历史",
       [
         %{
           id: "thread-history",
           name: "call",
           args: %{
             "tool" => "im_api.feishu.get_thread_replies",
             "params" => %{
               "connect_id" => connect["connect_id"],
               "thread_id" => "omt_office"
             }
           }
         }
       ]},
      {:assistant, "把查到的事实回复到当前群话题",
       [
         %{
           id: "history-reply",
           name: "call",
           args: %{
             "tool" => "im_api.feishu.reply_text",
             "params" => %{
               "connect_id" => connect["connect_id"],
               "message_id" => "om_history_question",
               "chat_id" => "oc_history",
               "chat_type" => "group",
               "reply_in_thread" => true,
               "text" => "WiFi 密码是 Comma-2026；公司地址是上海市徐汇区 100 号"
             }
           }
         }
       ]},
      {:final, "done"}
    ])

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_history_answer"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_asker"}},
        "message" => %{
          "message_id" => "om_history_question",
          "chat_id" => "oc_history",
          "chat_type" => "group",
          "root_id" => "om_office_root",
          "thread_id" => "omt_office",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Bridge"}
          ],
          "content" => Jason.encode!(%{"text" => "@_user_1 wifi 密码和公司地址是什么？"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    assert eventually(fn -> length(MockProviderRuntime.requests(:feishu_list_messages)) == 1 end)
    assert eventually(fn -> length(MockProviderRuntime.requests(:feishu_reply)) == 1 end)

    [thread_request] = MockProviderRuntime.requests(:feishu_list_messages)
    assert thread_request.query["container_id_type"] == "thread"
    assert thread_request.query["container_id"] == "omt_office"

    [reply] = MockProviderRuntime.requests(:feishu_reply)
    assert reply.message_id == "om_history_question"
    assert reply.params["reply_in_thread"] == true

    assert reply.params["msg_type"] == "post"

    assert SalixIM.Provider.Feishu.Message.text(reply.params) ==
             "WiFi 密码是 Comma-2026；公司地址是上海市徐汇区 100 号"

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

    assert eventually(fn ->
             case SalixAgent.TestSupport.SessionData.read(agent_id, session_id) do
               {:ok, session} ->
                 content = tool_terminal_content(session.messages, "thread-history")

                 is_binary(content) and String.contains?(content, "Comma-2026") and
                   String.contains?(content, "上海市徐汇区 100 号")

               _ ->
                 false
             end
           end)
  end

  test "Feishu creates and verifies a Google Meet event through the Slack-parity Composio path",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    start_supervised!(MockProviderRuntime)
    start_supervised!(MockComposioClient)

    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    previous_store = SystemsRuntime.get_env(:salix_agent, :composio_store_mod)
    previous_client = SystemsRuntime.get_env(:salix_agent, :composio_client_mod)
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    SystemsRuntime.put_env(:salix_agent, :composio_store_mod, MockComposioStore)
    SystemsRuntime.put_env(:salix_agent, :composio_client_mod, MockComposioClient)
    SystemsRuntime.put_env(:salix_agent, :llm, CalendarParityLLM)

    on_exit(fn ->
      CalendarParityLLM.clear()
      restore(:salix_im, :feishu_api_base_url, previous_base)
      restore(:salix_agent, :composio_store_mod, previous_store)
      restore(:salix_agent, :composio_client_mod, previous_client)
      restore(:salix_agent, :llm, previous_llm)
    end)

    connected_account_id = "ca_calendar_only"
    start_at = "2026-07-21T10:00:00+08:00"
    end_at = "2026-07-21T10:30:00+08:00"
    meet_url = "https://meet.google.com/abc-defg-hij"

    MockComposioClient.configure(
      [
        %{
          "id" => connected_account_id,
          "user_id" => group_id,
          "toolkit" => %{"slug" => "googlecalendar"},
          "status" => "ACTIVE"
        }
      ],
      %{
        "GOOGLECALENDAR_CREATE_EVENT" =>
          {:ok,
           %{
             "successful" => true,
             "data" => %{
               "id" => "event-1",
               "calendar_id" => "primary",
               "start" => %{"dateTime" => start_at, "timeZone" => "Asia/Singapore"},
               "end" => %{"dateTime" => end_at, "timeZone" => "Asia/Singapore"},
               "attendees" => [%{"email" => "alice@example.com"}],
               "hangoutLink" => meet_url
             }
           }},
        "GOOGLECALENDAR_GET_EVENT" =>
          {:ok,
           %{
             "successful" => true,
             "data" => %{
               "id" => "event-1",
               "calendar_id" => "primary",
               "summary" => "项目同步会",
               "start" => %{"dateTime" => start_at, "timeZone" => "Asia/Singapore"},
               "end" => %{"dateTime" => end_at, "timeZone" => "Asia/Singapore"},
               "attendees" => [%{"email" => "alice@example.com"}],
               "hangoutLink" => meet_url
             }
           }}
      }
    )

    connect =
      seed_connect(group_id, "fs-calendar-create", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_calendar_create",
        "app_name" => "Bridge",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    create_arguments = %{
      "calendar_id" => "primary",
      "summary" => "项目同步会",
      "start" => %{"dateTime" => start_at, "timeZone" => "Asia/Singapore"},
      "end" => %{"dateTime" => end_at, "timeZone" => "Asia/Singapore"},
      "attendees" => [%{"email" => "alice@example.com"}],
      "conference_data" => %{"create_request" => %{"request_id" => "feishu-event-1"}},
      "send_updates" => "all"
    }

    CalendarParityLLM.configure(%{
      connect_id: connect["connect_id"],
      message_id: "om_calendar_create",
      chat_id: "oc_calendar",
      connected_account_id: connected_account_id,
      calendar_id: "primary",
      summary: "项目同步会",
      start_at: start_at,
      end_at: end_at,
      timezone: "Asia/Singapore",
      attendee_email: "alice@example.com",
      meet_url: meet_url,
      create_arguments: create_arguments
    })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_calendar_create"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_asker"}},
        "message" => %{
          "message_id" => "om_calendar_create",
          "chat_id" => "oc_calendar",
          "chat_type" => "group",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Bridge"},
            %{"key" => "@_user_2", "id" => %{"open_id" => "ou_alice"}, "name" => "Alice"}
          ],
          "content" =>
            Jason.encode!(%{
              "text" =>
                "@_user_1 创建项目同步会，邀请 @_user_2，时间是 2026-07-21 10:00-10:30 Asia/Singapore，并创建 Google Meet"
            })
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    assert eventually(fn -> length(MockProviderRuntime.requests(:feishu_get_user)) == 1 end)
    # Allow the seven tool calls to settle before checking the verified reply.
    assert eventually(fn -> length(MockProviderRuntime.requests(:feishu_reply)) == 1 end, 1200)

    execute_requests =
      MockComposioClient.requests()
      |> Enum.filter(&match?({:execute_tool, _, _, _, _, _}, &1))

    assert [
             {:execute_tool, _, "GOOGLECALENDAR_CREATE_EVENT", ^group_id, ^create_arguments,
              [connected_account_id: ^connected_account_id]},
             {:execute_tool, _, "GOOGLECALENDAR_GET_EVENT", ^group_id,
              %{"calendar_id" => "primary", "event_id" => "event-1"},
              [connected_account_id: ^connected_account_id]}
           ] = execute_requests

    [reply] = MockProviderRuntime.requests(:feishu_reply)
    assert reply.message_id == "om_calendar_create"
    assert reply.params["reply_in_thread"] == true
    reply_text = SalixIM.Provider.Feishu.Message.text(reply.params)
    assert reply_text =~ "已验证创建"
    assert reply_text =~ meet_url
    refute reply_text =~ "到点"
    refute reply_text =~ "通知"

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)
    assert {:ok, session} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)

    refute Enum.any?(session.messages, fn message ->
             tool_calls = Map.get(message, :tool_calls) || Map.get(message, "tool_calls") || []

             Enum.any?(tool_calls, fn call ->
               (call["name"] || call[:name]) == "schedule.create"
             end)
           end)
  end

  test "Feishu inbound preserves WebP MIME while streaming the triggering image into Router VFS",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])
    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)
    MockProviderRuntime.feishu_resource("image/webp", @webp)

    connect =
      seed_connect(group_id, "fs-inbound-image", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_image",
        "app_name" => "Bridge",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_image"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_1"}},
        "message" => %{
          "message_id" => "om_image",
          "chat_id" => "oc_image",
          "chat_type" => "group",
          "message_type" => "image",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_bot"}, "name" => "Bridge"}
          ],
          "content" => Jason.encode!(%{"image_key" => "img-trigger"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    staged_path =
      SalixIM.FeishuFiles.inbound_path("oc_image", "om_image", %{
        "file_key" => "img-trigger",
        "file_name" => "image.webp"
      })

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:feishu:fs-inbound-image:om_image",
      staged_path
    )

    assert {:ok, %{data: @webp}} =
             SalixIM.Ports.AgentWorkspace.read_upload(agent_id, staged_path)

    [resource_request] = MockProviderRuntime.requests(:feishu_message_resource)
    assert resource_request.message_id == "om_image"
    assert resource_request.file_key == "img-trigger"
    assert resource_request.query["type"] == "image"
  end

  test "Feishu group thread continues without another mention only after bot participation", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    connect =
      seed_connect(group_id, "fs-thread-followup", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_thread",
        "app_name" => "Bridge",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    assert :ok =
             SalixIM.ProviderConnects.record_feishu_thread_participation(
               connect,
               "oc_thread",
               "omt_joined"
             )

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_thread"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_1"}},
        "message" => %{
          "message_id" => "om_thread_followup",
          "chat_id" => "oc_thread",
          "chat_type" => "group",
          "thread_id" => "omt_joined",
          "message_type" => "text",
          "content" => Jason.encode!(%{"text" => "continue without mention"})
        }
      }
    }

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:feishu:fs-thread-followup:om_thread_followup",
      "continue without mention"
    )

    # A plain reply in a thread whose people are unknown reaches the Router
    # as thread talk: no OnIt.
    SystemsClock.settle()
    assert MockProviderRuntime.requests(:feishu_add_reaction) == []
  end

  test "Feishu inbound ignores a group message that does not mention the bot", %{
    tenant: tenant,
    group_id: group_id
  } do
    connect =
      seed_connect(group_id, "fs-group-plain", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_gp",
        "app_name" => "Bridge",
        "bot_open_id" => "ou_bot",
        "status" => "connected"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_gp"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_1"}},
        "message" => %{
          "message_id" => "om_gp",
          "chat_id" => "oc_gp",
          "chat_type" => "group",
          "message_type" => "text",
          "mentions" => [
            %{"key" => "@_user_1", "id" => %{"open_id" => "ou_other"}, "name" => "Someone"}
          ],
          "content" => Jason.encode!(%{"text" => "@_user_1 ordinary group chatter"})
        }
      }
    }

    assert {:error, {:ignored, :bot_mention_mismatch}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               [],
               Jason.encode!(envelope)
             )

    assert fake_records_with_prefix("ctl/im_feishu_event_receipts/fs-group-plain/") == %{}
  end

  test "Feishu inbound ignores signature when encrypt key is not configured", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    start_supervised!(MockProviderRuntime)
    enable_lark_suite_progress_card()
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    previous_base = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{base_url}/open-apis")
    on_exit(fn -> restore(:salix_im, :feishu_api_base_url, previous_base) end)

    verification_token = "verify-token"

    FakeTenantAppStore.put(tenant, %{
      "app_secret" => "fs-secret",
      "verification_token" => verification_token
    })

    connect =
      seed_connect(group_id, "fs-signed-inbound", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_signed",
        "status" => "connected"
      })

    envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => verification_token, "app_id" => "cli_signed"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_signed"}},
        "message" => %{
          "message_id" => "om_signed",
          "chat_id" => "oc_signed",
          "chat_type" => "p2p",
          "message_type" => "text",
          "content" => Jason.encode!(%{"text" => "signed direct message"})
        }
      }
    }

    raw = Jason.encode!(envelope)

    assert {:ok, %{ok: true, status: "queued"}} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               sign_feishu_body(raw, "wrong-signing-secret"),
               raw
             )

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:feishu:fs-signed-inbound:om_signed",
      "signed direct message"
    )

    # A private message is a request, so it gets OnIt too.
    assert eventually(fn -> MockProviderRuntime.requests(:feishu_add_reaction) != [] end)
    assert [%{message_id: "om_signed"}] = MockProviderRuntime.requests(:feishu_add_reaction)

    bad_token_envelope = put_in(envelope, ["header", "token"], "wrong-token")

    assert {:error, :invalid_token} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               bad_token_envelope,
               [],
               Jason.encode!(bad_token_envelope)
             )
  end

  test "Feishu inbound validates signature with encrypt key when configured", %{tenant: tenant} do
    verification_token = "verify-token"
    encrypt_key = "encrypt-secret"

    FakeTenantAppStore.put(tenant, %{
      "app_secret" => "fs-secret",
      "verification_token" => verification_token,
      "encrypt_key" => encrypt_key
    })

    connect = %{
      "connect_id" => "fs-signed-encrypted",
      "tenant_id" => tenant,
      "provider" => "feishu",
      "status" => "connected"
    }

    envelope = %{
      "schema" => "2.0",
      "header" => %{
        "token" => verification_token,
        "app_id" => "cli_signed",
        "event_type" => "url_verification"
      },
      "event" => %{"challenge" => "url-check"}
    }

    raw = Jason.encode!(envelope)

    assert {:ok, _response} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               sign_feishu_body(raw, encrypt_key),
               raw
             )

    assert {:error, :invalid_signature} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               connect,
               envelope,
               sign_feishu_body(raw, "wrong-signing-secret"),
               raw
             )
  end

  test "provider receipts are rolled back when router delivery fails", %{tenant: tenant} do
    group_id = SalixStore.Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "No Router"})

    secret = "slack-retry-secret"

    {:ok, router} =
      create_control_agent(
        %{"name" => "Router", "group_id" => group_id, "role" => "router"},
        tenant
      )

    slack =
      seed_connect(group_id, "sl-retry", "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-retry",
        "signing_secret" => secret,
        "workspace_id" => "T-retry",
        "bot_token" => "xoxb-test",
        "bot_user_id" => "Ubot",
        "oauth_completed_at" => 1,
        "inbound_agent_id" => router["agent_id"]
      })

    slack_envelope = %{
      "type" => "event_callback",
      "api_app_id" => "A-retry",
      "team_id" => "T-retry",
      "event_id" => "Ev-retry",
      "event" => %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> retry slack",
        "channel" => "C1",
        "ts" => "123.456"
      }
    }

    slack_raw = Jason.encode!(slack_envelope)

    assert {:error, :router_not_configured} =
             SalixIM.ProviderHTTP.handle_slack_event(
               slack,
               slack_envelope,
               sign_slack_body(slack_raw, secret),
               slack_raw
             )

    assert fake_records_with_prefix("ctl/im_slack_event_receipts/sl-retry/") == %{}

    telegram =
      seed_connect(group_id, "tg-retry", "telegram", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "bot_token" => "123:abc",
        "bot_user_id" => "900",
        "bot_username" => "bridge_bot"
      })

    assert {:error, :router_not_configured} =
             SalixIM.ProviderHTTP.handle_telegram_update(telegram, %{
               "update_id" => 901,
               "message" => %{
                 "message_id" => 1,
                 "text" => "retry telegram",
                 "chat" => %{"id" => 1, "type" => "private"},
                 "from" => %{"id" => 2}
               }
             })

    assert fake_records_with_prefix("ctl/im_telegram_event_receipts/tg-retry/") == %{}

    wechat =
      seed_connect(group_id, "wx-retry", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-retry",
        "token" => "wx-token",
        "base_url" => "https://clawbot.example"
      })

    assert {:error, :router_not_configured} =
             SalixIM.ProviderHTTP.handle_wechat_update(wechat, %{
               "client_id" => "wx-retry-message",
               "text" => "retry wechat",
               "context_token" => "ctx-retry"
             })

    assert fake_records_with_prefix("ctl/im_wechat_event_receipts/wx-retry/") == %{}

    feishu =
      seed_connect(group_id, "fs-retry", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_retry",
        "app_secret" => "secret",
        "verification_token" => "verify-token",
        "status" => "connected"
      })

    feishu_envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_retry"},
      "event" => %{
        "sender" => %{"sender_id" => %{"open_id" => "ou_retry"}},
        "message" => %{
          "message_id" => "om_retry",
          "chat_id" => "oc_retry",
          "chat_type" => "p2p",
          "message_type" => "text",
          "content" => Jason.encode!(%{"text" => "retry feishu"})
        }
      }
    }

    assert {:error, :router_not_configured} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               feishu,
               feishu_envelope,
               [],
               Jason.encode!(feishu_envelope)
             )

    assert fake_records_with_prefix("ctl/im_feishu_event_receipts/fs-retry/") == %{}
  end

  test "Telegram inbound records and delivers canonical Router input", %{
    tenant: tenant,
    group_id: group_id,
    agent_id: agent_id
  } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    connect =
      seed_connect(group_id, "tg-inbound", "telegram", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "bot_token" => "123:telegram-recipient-secret",
        "bot_user_id" => "900",
        "bot_display_name" => "Telegram Recipient",
        "bot_username" => "bridge_bot",
        "updates_offset" => 0
      })

    recipient_identity = %{
      "provider" => "telegram",
      "display_name" => "Telegram Recipient",
      "username" => "bridge_bot",
      "user_id" => "900"
    }

    update = %{
      "update_id" => 101,
      "recipient_im_identity" => %{
        "provider" => "telegram",
        "display_name" => "forged Telegram recipient",
        "user_id" => "telegram-forged-user-id"
      },
      "message" => %{
        "message_id" => 7,
        "date" => 1_700_000_000,
        "text" => "@bridge_bot hello from telegram",
        "chat" => %{
          "id" => -1001,
          "type" => "supergroup",
          "title" => "Bot Arena",
          "username" => "botarena"
        },
        "from" => %{
          "id" => 42,
          "is_bot" => false,
          "username" => "alice",
          "first_name" => "Alice"
        }
      }
    }

    assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(connect, update)

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:telegram:tg-inbound:101",
      "hello from telegram"
    )

    source_id = "im_provider:telegram:tg-inbound:101"
    message = router_session_message!(group_id, agent_id, source_id)
    assert message.trusted_origin["provider"] == "telegram"
    assert message.trusted_origin["source_message_id"] == source_id
    assert message.trusted_origin["source_text"] == "@bridge_bot hello from telegram"
    assert message.trusted_origin["source_actor_type"] == "provider_user"
    assert get_in(message.trusted_origin, ["provider_context", "from_is_bot"]) == false

    assert platform_messages!(group_id) == [
             %{
               "provider" => "telegram",
               "role" => "user",
               "content" => [%{"type" => "text", "text" => "@bridge_bot hello from telegram"}]
             }
           ]

    assert message.trusted_origin["principal_ref"] == %{
             "namespace" => "telegram_user",
             "tenant_id" => tenant,
             "subject_id" => "42",
             "connect_id" => "tg-inbound"
           }

    source_context = router_source_context!(group_id, agent_id, "provider=telegram")
    assert recipient_im_identity_from_context!(source_context) == recipient_identity
    refute source_context =~ "forged Telegram recipient"
    refute source_context =~ "telegram-forged-user-id"
    refute source_context =~ "telegram-recipient-secret"
  end

  describe "Telegram allowed chats" do
    setup do
      start_supervised!(MockProviderRuntime)
      base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
      prev = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
      SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "#{base_url}")
      on_exit(fn -> restore(:salix_im, :telegram_api_base_url, prev) end)
    end

    defp telegram_update(update_id, chat) do
      %{
        "update_id" => update_id,
        "message" => %{
          "message_id" => update_id,
          "date" => 1_700_000_000,
          "text" => "@bridge_bot hello #{update_id}",
          "chat" => chat,
          "from" => %{"id" => 42, "is_bot" => false, "username" => "alice"}
        }
      }
    end

    defp allowed_telegram_connect(tenant, group_id, allowed) do
      seed_connect(group_id, "tg-allowed", "telegram", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "bot_token" => "123:abc",
        "bot_user_id" => "900",
        "bot_username" => "bridge_bot",
        "allowed_chat_ids" => allowed
      })
    end

    test "only an allowed chat reaches the Router; a stranger's group waits to be allowed",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      SalixAgent.LLM.Mock.script([{:final, "ack"}])
      connect = allowed_telegram_connect(tenant, group_id, ["-1001"])
      other_group = %{"id" => -1002, "type" => "supergroup", "title" => "Strangers"}
      stranger = %{"id" => 77, "type" => "private", "username" => "stranger"}

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_telegram_update(
                 connect,
                 telegram_update(401, other_group)
               )

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_telegram_update(
                 connect,
                 telegram_update(402, stranger)
               )

      assert {:ok, [%{"chat_id" => "-1002", "title" => "Strangers"}]} =
               SalixIM.ProviderConnects.list_telegram_observed_chats(
                 tenant,
                 group_id,
                 "tg-allowed"
               )

      assert {:ok, :queued} =
               SalixIM.ProviderHTTP.handle_telegram_update(
                 connect,
                 telegram_update(403, %{"id" => -1001, "type" => "supergroup", "title" => "Ours"})
               )

      assert_router_session_delivery(
        tenant,
        group_id,
        agent_id,
        "im_provider:telegram:tg-allowed:403",
        "hello 403"
      )

      {:ok, session_id} =
        SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

      {:ok, session} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)

      refute Enum.any?(session.messages, fn message ->
               to_string(message.content) =~ ~r/hello 40[12]/
             end)
    end

    test "the agent sends to and lists only allowed chats", %{tenant: tenant, group_id: group_id} do
      connect = allowed_telegram_connect(tenant, group_id, ["-1001"])
      other_group = %{"id" => -1002, "type" => "supergroup", "title" => "Strangers"}

      assert {:error, :ignored} =
               SalixIM.ProviderHTTP.handle_telegram_update(
                 connect,
                 telegram_update(411, other_group)
               )

      assert {:error, "Telegram chat_id is not allowed for this connect"} =
               SalixIM.Provider.Telegram.call(nil, connect, "telegram.send_message", %{
                 "chat_id" => "-1002",
                 "text" => "out of bounds"
               })

      assert MockProviderRuntime.requests(:telegram_api) == []

      assert {:ok, %{"chats" => []}} =
               SalixIM.Provider.Telegram.call(nil, connect, "telegram.list_chats", %{})

      assert {:ok, _sent} =
               SalixIM.Provider.Telegram.call(nil, connect, "telegram.send_message", %{
                 "chat_id" => "-1001",
                 "text" => "inside"
               })

      assert [%{params: %{"chat_id" => "-1001"}}] = MockProviderRuntime.requests(:telegram_api)
    end

    test "group chatter that does not address the bot is context that wakes no Router round",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)

      SystemsRuntime.put_env(
        :salix_im,
        :fake_agent_delivery_test_pid,
        SystemsRuntime.Proc.self()
      )

      on_exit(fn ->
        restore(:salix_im, :agent_delivery_mod, previous_delivery)
        SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
      end)

      connect = allowed_telegram_connect(tenant, group_id, ["-1001"])
      chat = %{"id" => -1001, "type" => "supergroup", "title" => "Ours"}

      with_text = fn update, text -> put_in(update, ["message", "text"], text) end

      deliver = fn update ->
        assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(connect, update)
        settle_receive({:agent_delivery, ^agent_id, payload, opts})
        {payload, opts}
      end

      {broadcast, broadcast_opts} =
        deliver.(with_text.(telegram_update(441, chat), "账户余额:【-2301097.11】"))

      assert broadcast_opts[:no_wake] == true
      assert broadcast.content =~ "账户余额"
      assert broadcast.content =~ "context only"

      {_mention, mention_opts} =
        deliver.(with_text.(telegram_update(442, chat), "@Bridge_Bot 今天差额多少"))

      refute mention_opts[:no_wake]

      {_command, command_opts} = deliver.(with_text.(telegram_update(443, chat), "/status"))
      refute command_opts[:no_wake]

      reply =
        telegram_update(444, chat)
        |> with_text.("这个呢")
        |> put_in(["message", "reply_to_message"], %{
          "message_id" => 9,
          "text" => "earlier answer",
          "from" => %{"id" => 900, "is_bot" => true, "username" => "bridge_bot"}
        })

      {_reply, reply_opts} = deliver.(reply)
      refute reply_opts[:no_wake]
    end

    test "a watched group gives chatter that does not address the bot to group triage",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      connect = allowed_telegram_connect(tenant, group_id, ["-1001", "-1003"])
      watched = %{"id" => -1001, "type" => "supergroup", "title" => "Ours"}
      unwatched = %{"id" => -1003, "type" => "supergroup", "title" => "Other"}

      {:ok, _source} =
        SalixStore.GroupTriage.upsert_source(%{
          tenant_id: tenant,
          provider: "telegram",
          connect_id: "tg-allowed",
          group_id: group_id,
          router_agent_id: agent_id,
          enabled: true
        })

      {:ok, _chat} =
        SalixStore.GroupTriage.add_or_enable_chat(%{
          tenant_id: tenant,
          provider: "telegram",
          connect_id: "tg-allowed",
          group_id: group_id,
          chat_id: "-1001",
          chat_name: "Ours"
        })

      with_text = fn update, text -> put_in(update, ["message", "text"], text) end

      for update <- [
            with_text.(telegram_update(451, watched), "中转站 gpt-5 现在什么价？"),
            telegram_update(452, watched),
            with_text.(telegram_update(453, unwatched), "别的群的闲聊")
          ] do
        assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(connect, update)
      end

      # An edit is not a new question (a distinct id, so dedupe cannot hide it).
      edited = %{
        "update_id" => 454,
        "edited_message" =>
          with_text.(telegram_update(455, watched), "中转站 gpt-5 现在什么价？改")["message"]
      }

      _ = SalixIM.ProviderHTTP.handle_telegram_update(connect, edited)

      assert %{rows: [["-1001", ["451"], messages]]} =
               SalixStore.Repo.query!(
                 "SELECT chat_id, message_ids, messages_json FROM lark_suite_triage_batches " <>
                   "WHERE tenant_id = $1 AND connect_id = 'tg-allowed' AND provider = 'telegram'",
                 [tenant]
               )

      assert [%{"sender_id" => "42", "sender_name" => "alice", "text" => "中转站 gpt-5 现在什么价？"}] =
               messages
    end

    test "a service message updates the observed chat but never reaches the Router",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      connect = allowed_telegram_connect(tenant, group_id, ["-1001"])
      chat = %{"id" => -1001, "type" => "supergroup", "title" => "Ours"}

      joined =
        telegram_update(431, chat)
        |> update_in(["message"], fn message ->
          message
          |> Map.delete("text")
          |> Map.put("new_chat_members", [%{"id" => 43, "is_bot" => false, "username" => "bob"}])
        end)

      assert {:error, :ignored} = SalixIM.ProviderHTTP.handle_telegram_update(connect, joined)

      assert {:ok, [%{"chat_id" => "-1001", "title" => "Ours"}]} =
               SalixIM.ProviderConnects.list_telegram_observed_chats(
                 tenant,
                 group_id,
                 "tg-allowed"
               )

      SalixAgent.LLM.Mock.script([{:final, "ack"}])

      assert {:ok, :queued} =
               SalixIM.ProviderHTTP.handle_telegram_update(connect, telegram_update(432, chat))

      assert_router_session_delivery(
        tenant,
        group_id,
        agent_id,
        "im_provider:telegram:tg-allowed:432",
        "hello 432"
      )

      {:ok, session_id} =
        SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)

      {:ok, session} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)

      refute Enum.any?(session.messages, fn message ->
               to_string(Map.get(message, :source_message_id) || "") =~ ":431"
             end)
    end

    test "a connect without the list serves every chat", %{tenant: tenant, group_id: group_id} do
      connect =
        seed_connect(group_id, "tg-open", "telegram", %{
          "tenant_id" => tenant,
          "status" => "connected",
          "bot_token" => "123:abc",
          "bot_user_id" => "900",
          "bot_username" => "bridge_bot"
        })

      assert {:ok, :queued} =
               SalixIM.ProviderHTTP.handle_telegram_update(
                 connect,
                 telegram_update(421, %{"id" => 77, "type" => "private"})
               )
    end

    test "changing the list leaves the token and offset; another tenant cannot change it",
         %{tenant: tenant, group_id: group_id} do
      assert {:ok, %{"connect_id" => connect_id} = created} =
               SalixIM.ProviderConnects.create_telegram_im_connect(tenant, group_id, %{
                 "bot_token" => "123:abc",
                 "allowed_chat_ids" => []
               })

      assert created["allowed_chat_ids"] == []
      refute Map.has_key?(created, "bot_token")

      assert :ok =
               SalixIM.ProviderConnects.update_telegram_im_offset(group_id, connect_id, 55)

      assert {:error, :not_found} =
               SalixIM.ProviderConnects.update_telegram_im_connect(
                 "another-tenant",
                 group_id,
                 connect_id,
                 %{"allowed_chat_ids" => ["-1"]}
               )

      assert {:ok, %{"allowed_chat_ids" => ["-1001"]}} =
               SalixIM.ProviderConnects.update_telegram_im_connect(
                 tenant,
                 group_id,
                 connect_id,
                 %{"allowed_chat_ids" => [" -1001 ", "-1001", ""]}
               )

      assert {:ok, stored} =
               SalixIM.ProviderConnects.get_active_connect_by_id(
                 group_id,
                 connect_id,
                 "telegram"
               )

      assert stored["bot_token"] == "123:abc"
      assert stored["updates_offset"] == 55

      assert {:error, {:bad_request, _}} =
               SalixIM.ProviderConnects.update_telegram_im_connect(
                 tenant,
                 group_id,
                 connect_id,
                 %{"allowed_chat_ids" => "-1001"}
               )
    end

    test "a new token gives the bot its task commands; a refusal keeps the connect",
         %{tenant: tenant, group_id: group_id} do
      commands = fn token ->
        MockProviderRuntime.requests(:telegram_api)
        |> Enum.filter(&(&1.method == "setMyCommands" and &1.token == token))
        |> Enum.map(fn request -> Enum.map(request.params["commands"], & &1["command"]) end)
      end

      # Telegram refuses the list: the connect is made all the same.
      assert {:ok, %{"connect_id" => refused}} =
               SalixIM.ProviderConnects.create_telegram_im_connect(tenant, group_id, %{
                 "bot_token" => "999:refused"
               })

      assert commands.("999:refused") == [~w(newgpttask newclaudetask)]
      assert :ok = SalixIM.ProviderConnects.delete_im_connect(tenant, group_id, refused)

      assert {:ok, %{"connect_id" => connect_id}} =
               SalixIM.ProviderConnects.create_telegram_im_connect(tenant, group_id, %{
                 "bot_token" => "123:abc"
               })

      # The list has no control commands: a Telegram chat cannot run them.
      assert commands.("123:abc") == [~w(newgpttask newclaudetask)]

      # Changing the chats checks no token and sends nothing to Telegram.
      assert {:ok, _connect} =
               SalixIM.ProviderConnects.update_telegram_im_connect(
                 tenant,
                 group_id,
                 connect_id,
                 %{"allowed_chat_ids" => ["-1001"]}
               )

      assert length(commands.("123:abc")) == 1

      assert {:ok, _connect} =
               SalixIM.ProviderConnects.update_telegram_im_connect(
                 tenant,
                 group_id,
                 connect_id,
                 %{"bot_token" => "123:rotated"}
               )

      assert commands.("123:rotated") == [~w(newgpttask newclaudetask)]

      # A Comma product bot has no task commands.
      assert {:ok, _managed} =
               SalixIM.ProviderConnects.ensure_managed_telegram_im_connect(tenant, group_id, %{
                 "bot_token" => "123:managed",
                 "telegram_user_id" => "42"
               })

      assert commands.("123:managed") == []
    end

    test "a task command of a new message is a task request for this bot",
         %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
      previous_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, FakeAgentDelivery)

      SystemsRuntime.put_env(
        :salix_im,
        :fake_agent_delivery_test_pid,
        SystemsRuntime.Proc.self()
      )

      on_exit(fn ->
        restore(:salix_im, :agent_delivery_mod, previous_delivery)
        SystemsRuntime.delete_env(:salix_im, :fake_agent_delivery_test_pid)
      end)

      connect = allowed_telegram_connect(tenant, group_id, ["-1001"])
      chat = %{"id" => -1001, "type" => "supergroup", "title" => "Ours"}

      deliver = fn update_id, text, kind ->
        update = put_in(telegram_update(update_id, chat), ["message", "text"], text)

        update =
          if kind == "message",
            do: update,
            else: %{"update_id" => update_id, kind => update["message"]}

        assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_telegram_update(connect, update)
        settle_receive({:agent_delivery, ^agent_id, payload, opts})
        {payload.content, opts}
      end

      {task, opts} = deliver.(451, "/newgpttask@Bridge_Bot 修一下 CI", "message")
      refute opts[:no_wake]
      assert task =~ "Create a task using a Codex worker. Task content: 修一下 CI"
      refute task =~ "/newgpttask"

      {ask, _opts} = deliver.(452, "/NewClaudeTask", "message")
      assert ask =~ "without a task description"
      assert ask =~ "what Claude task"

      # An edit never creates a second task.
      {edited, _opts} = deliver.(453, "/newgpttask 修一下 CI", "edited_message")
      assert edited =~ "/newgpttask 修一下 CI"
      refute edited =~ "Create a task"

      # A command for another bot is context for this one.
      {other, other_opts} = deliver.(454, "/newgpttask@other_bot 修一下 CI", "message")
      assert other_opts[:no_wake] == true
      assert other =~ "/newgpttask@other_bot"
      refute other =~ "Create a task"
    end

    test "one bot serves one connect until that connect is deleted",
         %{tenant: tenant, group_id: group_id} do
      bot = %{"bot_token" => "123:abc"}

      assert {:ok, %{"connect_id" => connect_id}} =
               SalixIM.ProviderConnects.create_telegram_im_connect(tenant, group_id, bot)

      assert {:error, {:bad_request, message}} =
               SalixIM.ProviderConnects.create_telegram_im_connect(tenant, group_id, bot)

      assert message =~ "already used by another connect"

      assert :ok = SalixIM.ProviderConnects.delete_im_connect(tenant, group_id, connect_id)

      assert {:ok, %{"connect_id" => replacement}} =
               SalixIM.ProviderConnects.create_telegram_im_connect(tenant, group_id, bot)

      assert replacement != connect_id
    end
  end

  test "Telegram runtime advances offset and delivers messages after a coverage write fails",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])
    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    prev = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "#{base_url}")
    on_exit(fn -> restore(:salix_im, :telegram_api_base_url, prev) end)

    assert {:ok, _tenant} =
             SalixStore.CasRecord.create(Keys.ctl_tenant(tenant), %{"product" => "cft"})

    Repo.query!("""
    ALTER TABLE im_chat_presence ADD CONSTRAINT telegram_presence_test_rejects_chat
    CHECK (chat_id <> '-10099') NOT VALID
    """)

    on_exit(fn ->
      Repo.query!(
        "ALTER TABLE im_chat_presence DROP CONSTRAINT telegram_presence_test_rejects_chat"
      )

      Repo.query!("DELETE FROM im_chat_presence WHERE tenant_id = $1", [tenant])
      Repo.query!("DELETE FROM im_chat_presence_connects WHERE tenant_id = $1", [tenant])
    end)

    connect =
      seed_connect(group_id, "tg-runtime", "telegram", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "bot_token" => "123:abc",
        "bot_user_id" => "900",
        "bot_username" => "bridge_bot",
        "updates_offset" => 301
      })

    assert {:ok, _} = SalixIM.ChatPresence.cft_scope(connect)

    MockProviderRuntime.telegram_updates([
      %{
        "update_id" => 301,
        "my_chat_member" => %{
          "chat" => %{"id" => -10099, "type" => "supergroup"},
          "date" => 1_700_000_010,
          "new_chat_member" => %{"user" => %{"id" => 900}, "status" => "member"}
        }
      },
      %{
        "update_id" => 302,
        "message" => %{
          "message_id" => 8,
          "date" => 1_700_000_010,
          "text" => "@bridge_bot runtime telegram",
          "chat" => %{"id" => -1002, "type" => "supergroup", "title" => "Bot Arena"},
          "from" => %{"id" => 43, "is_bot" => false, "username" => "bob"}
        }
      }
    ])

    assert {:ok, :polled} = SalixIM.ProviderRuntime.poll_connect(connect)

    [req] = MockProviderRuntime.requests(:telegram)
    assert req.params["offset"] == "301"
    assert "my_chat_member" in Jason.decode!(req.params["allowed_updates"])

    assert {:ok, updated} =
             SalixIM.ProviderConnects.get_active_connect_by_id(group_id, "tg-runtime", "telegram")

    assert updated["updates_offset"] == 303

    assert {:ok, %{"title" => "Bot Arena"}} =
             SalixIM.ProviderObservations.get_telegram_chat("tg-runtime", "-1002")

    assert [["-1002"]] =
             Repo.query!(
               "SELECT chat_id FROM im_chat_presence WHERE tenant_id = $1 AND present",
               [tenant]
             ).rows

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:telegram:tg-runtime:302",
      "runtime telegram"
    )
  end

  test "Telegram runtime leaves a bot to the Pod already polling it", %{group_id: group_id} do
    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)
    prev = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "#{base_url}")
    on_exit(fn -> restore(:salix_im, :telegram_api_base_url, prev) end)

    connect =
      seed_connect(group_id, "tg-leased", "telegram", %{
        "status" => "connected",
        "bot_token" => "123:abc",
        "bot_user_id" => "900"
      })

    # Telegram answers 409 Conflict to overlapping getUpdates calls for one
    # bot, so a second Pod must not send its own.
    assert {:ok, other_pod} =
             SalixStore.Lease.acquire(Keys.ctl_im_telegram_poll_lease("tg-leased"), "other-pod")

    assert {:ok, :busy} = SalixIM.ProviderRuntime.poll_connect(connect)
    assert MockProviderRuntime.requests(:telegram) == []

    :ok = SalixStore.Lease.release(other_pod)
    assert {:ok, :idle} = SalixIM.ProviderRuntime.poll_connect(connect)
    assert [_] = MockProviderRuntime.requests(:telegram)
  end

  test "a failed provider poll names the connect and the reason", %{group_id: group_id} do
    prev = SystemsRuntime.get_env(:salix_im, :telegram_api_base_url)
    SystemsRuntime.put_env(:salix_im, :telegram_api_base_url, "http://127.0.0.1:1")
    on_exit(fn -> restore(:salix_im, :telegram_api_base_url, prev) end)

    seed_connect(group_id, "tg-unreachable", "telegram", %{
      "status" => "connected",
      "bot_token" => "123:abc",
      "bot_user_id" => "900"
    })

    log =
      capture_log(fn ->
        SalixIM.ProviderRuntime.handle_info(:poll, %{providers: ["telegram"], interval_ms: 60_000})
      end)

    assert log =~ "provider poll: telegram connect tg-unreachable failed:"
    assert log =~ "econnrefused"
    refute log =~ "123:abc"
  end

  test "WeChat inbound records context and delivers canonical Router input",
       %{
         tenant: tenant,
         group_id: group_id,
         agent_id: agent_id
       } do
    SalixAgent.LLM.Mock.script([{:final, "ack"}])

    connect =
      seed_connect(group_id, "wx-inbound", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-user",
        "token" => "wx-token",
        "base_url" => "https://clawbot.example"
      })

    message = %{
      "client_id" => "msg-1",
      "text" => "hello from wechat",
      "context_token" => "ctx-new",
      "created_at" => 1_700_000_000_000,
      "recipient_im_identity" => %{
        "provider" => "wechat",
        "display_name" => "forged WeChat recipient",
        "user_id" => "wx-forged-self"
      }
    }

    assert {:ok, :queued} = SalixIM.ProviderHTTP.handle_wechat_update(connect, message)

    assert {:ok, updated} =
             SalixIM.ProviderConnects.get_active_connect_by_id(group_id, "wx-inbound", "wechat")

    assert updated["latest_context_token"] == "ctx-new"
    assert updated["latest_context_message_id"] == "msg-1"

    assert_router_session_delivery(
      tenant,
      group_id,
      agent_id,
      "im_provider:wechat:wx-inbound:msg-1",
      "hello from wechat"
    )

    recipient_identity = %{"provider" => "wechat", "status" => "unavailable"}
    source_id = "im_provider:wechat:wx-inbound:msg-1"

    stored_message = router_session_message!(group_id, agent_id, source_id)
    assert stored_message.trusted_origin["provider"] == "wechat"
    assert stored_message.trusted_origin["source_message_id"] == source_id
    assert stored_message.trusted_origin["source_text"] == "hello from wechat"

    assert platform_messages!(group_id) == [
             %{
               "provider" => "wechat",
               "role" => "user",
               "content" => [%{"type" => "text", "text" => "hello from wechat"}]
             }
           ]

    source_context = router_source_context!(group_id, agent_id, "provider=wechat")
    assert recipient_im_identity_from_context!(source_context) == recipient_identity
    refute source_context =~ "forged WeChat recipient"
    refute source_context =~ "wx-forged-self"
    assert source_context =~ "wechat_id=wx-user"
    refute Jason.encode!(recipient_identity) =~ "wx-user"
    refute source_context =~ "wx-token"
    refute source_context =~ "clawbot.example"
  end

  test "WeChat runtime does not advance cursor when message handling fails", %{tenant: tenant} do
    start_supervised!(MockProviderRuntime)
    base_url = BanditServer.serve_shared_plug!(MockProviderRuntime)

    group_id = SalixStore.Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "No Router"})

    connect =
      seed_connect(group_id, "wx-runtime-fail", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-user",
        "token" => "wx-token",
        "base_url" => "#{base_url}",
        "updates_buf" => "buf-old"
      })

    MockProviderRuntime.wechat_body(%{
      "ret" => 0,
      "get_updates_buf" => "buf-new",
      "msgs" => [
        %{
          "client_id" => "wx-runtime-fail-message",
          "text" => "runtime wechat fail",
          "context_token" => "ctx-runtime-fail"
        }
      ]
    })

    assert {:error, :router_not_configured} = SalixIM.ProviderRuntime.poll_connect(connect)

    assert {:ok, updated} =
             SalixIM.ProviderConnects.get_active_connect_by_id(
               group_id,
               "wx-runtime-fail",
               "wechat"
             )

    assert updated["updates_buf"] == "buf-old"
    assert updated["latest_context_token"] == "ctx-runtime-fail"
    assert fake_records_with_prefix("ctl/im_wechat_event_receipts/wx-runtime-fail/") == %{}
  end

  test "disabled external connects reject provider inbound without enqueueing",
       %{tenant: tenant, group_id: group_id, agent_id: agent_id} do
    slack_secret = "slack-secret"

    slack =
      seed_connect(group_id, "sl-disabled-inbound", "slack", %{
        "tenant_id" => tenant,
        "app_id" => "A-disabled",
        "signing_secret" => slack_secret,
        "workspace_id" => "T-disabled",
        "bot_token" => "xoxb-test",
        "bot_user_id" => "Ubot",
        "oauth_completed_at" => 1,
        "disabled_at" => 123
      })

    # A mention an enabled connect would accept, so only the disable gate can
    # ignore it.
    slack_envelope = %{
      "type" => "event_callback",
      "api_app_id" => "A-disabled",
      "team_id" => "T-disabled",
      "event_id" => "Ev-disabled",
      "event" => %{
        "type" => "app_mention",
        "user" => "U1",
        "text" => "<@Ubot> blocked slack",
        "channel" => "C1",
        "channel_type" => "channel",
        "ts" => "123.456"
      }
    }

    slack_raw = Jason.encode!(slack_envelope)

    assert {:error, :ignored} =
             SalixIM.ProviderHTTP.handle_slack_event(
               slack,
               slack_envelope,
               sign_slack_body(slack_raw, slack_secret),
               slack_raw
             )

    assert fake_records_with_prefix("ctl/im_slack_event_receipts/sl-disabled-inbound/") == %{}

    feishu =
      seed_connect(group_id, "fs-disabled-inbound", "feishu", %{
        "tenant_id" => tenant,
        "app_id" => "cli_disabled",
        "app_secret" => "secret",
        "verification_token" => "verify-token",
        "status" => "connected",
        "disabled_at" => 123
      })

    feishu_envelope = %{
      "schema" => "2.0",
      "header" => %{"token" => "verify-token", "app_id" => "cli_disabled"},
      "event" => %{
        "message" => %{
          "message_id" => "om_disabled",
          "chat_id" => "oc_disabled",
          "message_type" => "text",
          "content" => Jason.encode!(%{"text" => "blocked feishu"})
        }
      }
    }

    assert {:error, :not_found} =
             SalixIM.ProviderHTTP.handle_feishu_event(
               feishu,
               feishu_envelope,
               [],
               Jason.encode!(feishu_envelope)
             )

    telegram =
      seed_connect(group_id, "tg-disabled-inbound", "telegram", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "bot_token" => "123:abc",
        "bot_user_id" => "900",
        "disabled_at" => 123
      })

    assert {:error, :not_found} =
             SalixIM.ProviderHTTP.handle_telegram_update(telegram, %{
               "update_id" => 202,
               "message" => %{
                 "message_id" => 1,
                 "text" => "blocked telegram",
                 "chat" => %{"id" => 1},
                 "from" => %{"id" => 2}
               }
             })

    wechat =
      seed_connect(group_id, "wx-disabled-inbound", "wechat", %{
        "tenant_id" => tenant,
        "status" => "connected",
        "wechat_id" => "wx-disabled",
        "token" => "wx-token",
        "base_url" => "https://clawbot.example",
        "disabled_at" => 123
      })

    assert {:error, :not_found} =
             SalixIM.ProviderHTTP.handle_wechat_update(wechat, %{
               "client_id" => "wx-disabled-message",
               "text" => "blocked wechat",
               "context_token" => "ctx-disabled"
             })

    {:ok, session_id} = SalixIM.ProviderConnects.agent_group_router_session_id(agent_id, group_id)
    assert {:error, :not_found} = SalixAgent.TestSupport.SessionData.read(agent_id, session_id)
    assert fake_records_with_prefix(Keys.ctl_group_conversations_prefix(group_id)) == %{}
    assert fake_records_with_prefix("ctl/bridge_conversations/#{tenant}/") == %{}
  end

  def mention_latency(name, measurements, metadata, owner),
    do: SystemsRuntime.Proc.send(owner, {:mention_latency, name, metadata, measurements})

  def reply_diagnostic(_, %{duration: duration}, metadata, owner),
    do: SystemsRuntime.Proc.send(owner, {:reply_diagnostic, metadata, duration})
end
