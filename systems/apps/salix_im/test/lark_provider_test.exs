defmodule SalixIM.LarkProviderTest do
  @moduledoc """
  The Lark provider: a connect holds one Lark app's credentials, a verified
  callback of a private chat or a group mention enters the Group's Router
  Conversation once, `lark.send_message` answers in a chat or writes to one
  person, and every delivered message is recorded for `lark.search_messages`
  in a store of its own, which also reads in the history of the bot's chats.
  A file of an earlier message is fetched by a reference only its own connect
  takes. The chats and people of routed messages and the
  organization's directory are read with their own operations, and each
  callback leaves a diagnostic.
  """
  use SystemsClock.Case, async: false

  use SalixStore.QueueCase,
    queues: [:lark_mirror_outbox, :lark_mirror_backfill, :feishu_mirror_outbox]

  alias SalixIM.{Provider, ProviderConnects, ProviderHTTP}
  alias SalixIM.Provider.Lark.DirectorySnapshot
  alias SalixIM.Provider.LarkSuite.Emojis
  alias SalixIM.TestSupport.BanditServer
  alias SalixIM.TestSupport.RouterFixture
  alias SalixStore.{CasRecord, Ids, Keys, S3}

  @secret "lark-app-secret"
  @token "lark-verification-token"
  @encrypt_key "lark-encrypt-key"
  @bot "ou_bot"
  @user "ou_alice"
  @group "oc_group"
  @private "oc_private"

  defmodule API do
    @moduledoc "A recording stub of the Lark OpenAPI."
    import Plug.Conn

    def init(opts), do: opts

    # Contacts reads answer from the test's directory when it set one
    # (`SalixIM.TestSupport.ContactDirectory`).
    def call(%{method: "GET", path_info: ["open-apis", "contact" | path]} = conn, opts) do
      conn = fetch_query_params(conn)

      with %{} = directory <- SystemsRuntime.get_env(:salix_im, :lark_test_directory),
           {status, answer} <-
             SalixIM.TestSupport.ContactDirectory.answer(
               directory,
               ["contact" | path],
               conn.query_params
             ) do
        if pid = SystemsRuntime.get_env(:salix_im, :lark_test_pid),
          do:
            SystemsRuntime.Proc.send(
              pid,
              {:lark_api, "GET", ["contact" | path], %{}, conn.query_params}
            )

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(answer))
      else
        _none -> route(conn, opts)
      end
    end

    def call(conn, opts), do: route(conn, opts)

    defp route(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)

      body =
        case Jason.decode(raw) do
          {:ok, body} -> body
          _not_json -> %{"bytes" => byte_size(raw)}
        end

      conn = fetch_query_params(conn)
      ["open-apis" | path] = conn.path_info

      if pid = SystemsRuntime.get_env(:salix_im, :lark_test_pid),
        do: SystemsRuntime.Proc.send(pid, {:lark_api, conn.method, path, body, conn.params})

      case {conn.method, path} do
        # The bytes of a file of a message.
        {"GET", ["im", "v1", "messages", _message_id, "resources", _file_key]} ->
          conn
          |> put_resp_content_type("application/pdf")
          |> put_resp_header("content-disposition", ~s(attachment; filename="plan.pdf"))
          |> send_resp(200, "PLAN-BYTES")

        _json ->
          {status, answer} =
            case {conn.method, path} do
              {"GET", ["im", "v1", "messages"]} ->
                history(conn.params["container_id"])

              {"GET", ["contact", "v3", "departments", _id, "children"]} ->
                departments(conn.params)

              {"GET", ["contact", "v3", "users", "find_by_department"]} ->
                members(conn.params)

              _other ->
                answer(conn.method, path, body)
            end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(status, Jason.encode!(answer))
      end
    end

    # One page of a chat or a thread: the messages a test put there.
    defp history(container_id) do
      items =
        :salix_im
        |> SystemsRuntime.get_env(:lark_test_history, %{})
        |> Map.get(container_id, [])

      if SystemsRuntime.get_env(:salix_im, :lark_test_external_chat, false) do
        {400,
         %{
           "code" => 230_027,
           "msg" => "Lack of necessary permissions, ext=no permission to operate external chats."
         }}
      else
        {200, %{"code" => 0, "data" => %{"items" => items, "has_more" => false}}}
      end
    end

    defp answer("GET", ["im", "v1", "chats"], _body) do
      if SystemsRuntime.get_env(:salix_im, :lark_test_missing_scope, false) do
        {400,
         %{
           "code" => 99_991_672,
           "msg" =>
             "Access denied. One of the following scopes is required: [im:chat:readonly, im:chat]."
         }}
      else
        {200,
         %{
           "code" => 0,
           "data" => %{"items" => [%{"chat_id" => "oc_group"}], "has_more" => false}
         }}
      end
    end

    defp answer("POST", ["im", "v1", "chats"], body) do
      {200, %{"code" => 0, "data" => %{"chat_id" => "oc_created", "name" => body["name"]}}}
    end

    defp answer("POST", ["im", "v2", "chats", "search"], _body) do
      {200,
       %{
         "code" => 0,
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
       }}
    end

    defp answer("PATCH", ["im", "v1", "chats", "oc_verified", "members", "me_join"], _body) do
      {400,
       %{
         "code" => 232_075,
         "msg" => "The public group needs to apply to join"
       }}
    end

    defp answer("PATCH", ["im", "v1", "chats", _chat_id, "members", "me_join"], _body) do
      {200, %{"code" => 0, "data" => %{}}}
    end

    defp answer("POST", ["im", "v1", "chats", _chat_id, "members"], body) do
      if "ou_denied" in body["id_list"],
        do: {400, %{"code" => 230_006, "msg" => "member is outside the app availability range"}},
        else: {200, %{"code" => 0, "data" => %{"invalid_id_list" => []}}}
    end

    defp answer("POST", ["auth", "v3", "tenant_access_token", "internal"], body) do
      if body["app_secret"] == "wrong",
        do: {200, %{"code" => 10_014, "msg" => "app secret invalid"}},
        else:
          {200, %{"code" => 0, "tenant_access_token" => "t-" <> body["app_id"], "expire" => 7200}}
    end

    # An app without the Bot capability has no bot to name.
    defp answer("GET", ["bot", "v3", "info"], _body) do
      cond do
        SystemsRuntime.get_env(:salix_im, :lark_test_no_bot, false) ->
          {200, %{"code" => 0, "msg" => "ok", "bot" => %{}}}

        SystemsRuntime.get_env(:salix_im, :lark_test_blank_app_name, false) ->
          {200,
           %{"code" => 0, "msg" => "ok", "bot" => %{"open_id" => "ou_bot", "app_name" => ""}}}

        true ->
          {200,
           %{
             "code" => 0,
             "msg" => "ok",
             "bot" => %{"open_id" => "ou_bot", "app_name" => "Bridge"}
           }}
      end
    end

    # A message to a chat is of that chat. A message to a person is of the
    # private chat of the bot and that person.
    defp answer("POST", ["im", "v1", "messages"], body) do
      case body["receive_id"] do
        "oc_" <> _rest = chat_id -> sent(body, chat_id)
        _person -> sent(body, "oc_direct")
      end
    end

    # A forward is a copy of the message in the chat or private chat it names.
    defp answer("POST", ["im", "v1", "messages", _message_id, "forward"], body) do
      case body["receive_id"] do
        "oc_" <> _rest = chat_id -> sent(%{"msg_type" => "file"}, chat_id)
        _person -> sent(%{"msg_type" => "file"}, "oc_direct")
      end
    end

    # A reply in a thread is a message of the thread of the message it
    # answers: the thread that message is in, or a new one it opens. A test
    # says which thread a message it delivered is in.
    defp answer("POST", ["im", "v1", "messages", message_id, "reply"], body) do
      {status, answer} = sent(body, "oc_group")
      threads = SystemsRuntime.get_env(:salix_im, :lark_test_threads, %{})

      if body["reply_in_thread"] == true,
        do:
          {status,
           put_in(
             answer,
             ["data", "thread_id"],
             Map.get(threads, message_id, "omt_" <> message_id)
           )},
        else: {status, answer}
    end

    # The chat a message is in, and who wrote it. A message a test put into
    # a chat's history is read as it is there.
    defp answer("GET", ["im", "v1", "messages", message_id], _body) do
      :salix_im
      |> SystemsRuntime.get_env(:lark_test_history, %{})
      |> Map.values()
      |> List.flatten()
      |> Enum.find(&(&1["message_id"] == message_id))
      |> case do
        nil -> earlier_message(message_id)
        message -> {200, %{"code" => 0, "data" => %{"items" => [message]}}}
      end
    end

    defp answer("PUT", ["im", "v1", "messages", _message_id], _body),
      do: {200, %{"code" => 0, "data" => %{}}}

    # A card changed in place.
    defp answer("PATCH", ["im", "v1", "messages", _message_id], _body),
      do: {200, %{"code" => 0, "data" => %{}}}

    # One chat as Lark describes it, and its members: what a test put there.
    defp answer("GET", ["im", "v1", "chats", chat_id], _body) do
      case SystemsRuntime.get_env(:salix_im, :lark_test_chats, %{}) do
        %{^chat_id => chat} ->
          {200, %{"code" => 0, "data" => Map.delete(chat, "members")}}

        _unknown
        when chat_id in ["oc_group", "oc_private", "oc_other", "oc_direct", "oc_calendar"] ->
          {200,
           %{
             "code" => 0,
             "data" => %{
               "chat_id" => chat_id,
               "name" => chat_id,
               "chat_mode" => if(chat_id == "oc_private", do: "p2p", else: "group"),
               "chat_status" => "normal"
             }
           }}

        _unknown ->
          {404, %{"code" => 404, "msg" => "not found"}}
      end
    end

    defp answer("GET", ["im", "v1", "chats", chat_id, "members"], _body) do
      case SystemsRuntime.get_env(:salix_im, :lark_test_chats, %{}) do
        %{^chat_id => %{"members" => members} = chat} ->
          {200,
           %{
             "code" => 0,
             "data" => %{
               "items" => Enum.map(members, &%{"member_id" => &1, "member_id_type" => "open_id"}),
               "has_more" => chat["more_members"] == true
             }
           }}

        _unknown ->
          {404, %{"code" => 404, "msg" => "not found"}}
      end
    end

    defp answer("POST", ["im", "v1", "files"], _body),
      do: {200, %{"code" => 0, "data" => %{"file_key" => "file_v2_report"}}}

    defp answer("GET", ["tenant", "v2", "tenant", "query"], _body) do
      if SystemsRuntime.get_env(:salix_im, :lark_test_missing_scope, false) do
        {400, %{"code" => 99_991_672, "msg" => "Access denied."}}
      else
        {200, %{"code" => 0, "data" => %{"tenant" => %{"name" => "Acme"}}}}
      end
    end

    defp answer("GET", ["contact", "v3", "scopes"], _body) do
      {200,
       %{
         "code" => 0,
         "data" => %{
           "department_ids" => ["od_eng"],
           "user_ids" => ["ou_alice"],
           "has_more" => false
         }
       }}
    end

    # With fetch_child the walk sees every department below.
    defp departments(%{"fetch_child" => "true"}) do
      {200,
       %{
         "code" => 0,
         "data" => %{
           "items" => [
             %{"open_department_id" => "od_eng", "name" => "Engineering"},
             %{"open_department_id" => "od_design", "name" => "Design"},
             %{"open_department_id" => "od_ops", "name" => "Operations"}
           ],
           "has_more" => false
         }
       }}
    end

    defp departments(_params) do
      {200,
       %{
         "code" => 0,
         "data" => %{
           "items" => [%{"open_department_id" => "od_eng", "name" => "Engineering"}],
           "has_more" => true,
           "page_token" => "next-departments"
         }
       }}
    end

    defp answer("GET", ["contact", "v3", "departments", department_id], _body) do
      {200,
       %{
         "code" => 0,
         "data" => %{
           "department" => %{"open_department_id" => department_id, "name" => "Engineering"}
         }
       }}
    end

    defp members(%{"department_id" => department_id}) do
      {open_id, name} =
        case department_id do
          "od_design" -> {"ou_alicia", "Alicia"}
          "od_ops" -> {"ou_alina", "Alina"}
          _engineering -> {"ou_alice", "Alice"}
        end

      {200,
       %{
         "code" => 0,
         "data" => %{
           "items" => [
             %{"open_id" => open_id, "name" => name, "department_ids" => [department_id]}
           ],
           "has_more" => false
         }
       }}
    end

    # Ingress marks a message for the bot with a reaction.
    defp answer("GET", ["contact", "v3", "users", "ou_nobody"], _body),
      do: {400, %{"code" => 41_050, "msg" => "no user authority error"}}

    defp answer("GET", ["contact", "v3", "users", user_id], _body) do
      {200,
       %{
         "code" => 0,
         "data" => %{
           "user" => %{
             "open_id" => user_id,
             "name" => "Alice",
             "email" => "",
             "enterprise_email" => "alice@acme.test"
           }
         }
       }}
    end

    defp answer("POST", ["contact", "v3", "users", "batch_get_id"], body) do
      users =
        body
        |> Map.get("emails", [])
        |> List.wrap()
        |> Enum.map(fn email -> %{"email" => email, "user_id" => "ou_alice"} end)

      {200, %{"code" => 0, "data" => %{"user_list" => users}}}
    end

    defp answer("POST", ["im", "v1", "messages", _message_id, "reactions"], body) do
      {200,
       %{
         "code" => 0,
         "data" => %{"reaction_id" => "r_1", "reaction_type" => body["reaction_type"]}
       }}
    end

    defp answer(_method, _path, _body), do: {404, %{"code" => 404, "msg" => "not found"}}

    defp earlier_message(message_id) do
      {chat_id, sender} =
        case message_id do
          "om_elsewhere" -> {"oc_other", %{"id" => "ou_alice", "sender_type" => "user"}}
          "om_person" -> {"oc_group", %{"id" => "ou_alice", "sender_type" => "user"}}
          _bot -> {"oc_group", %{"id" => "ou_bot", "sender_type" => "app"}}
        end

      {200,
       %{
         "code" => 0,
         "data" => %{
           "items" => [
             %{
               "message_id" => message_id,
               "chat_id" => chat_id,
               "msg_type" => "text",
               "create_time" => "1791900000000",
               "sender" => sender,
               "body" => %{"content" => ~s({"text":"earlier"})}
             }
           ]
         }
       }}
    end

    defp sent(body, chat_id) do
      {200,
       %{
         "code" => 0,
         "data" => %{
           "message_id" => "om_sent#{SystemsRuntime.Proc.unique_integer([:positive])}",
           "chat_id" => chat_id,
           "msg_type" => body["msg_type"],
           "create_time" => "1791900001000",
           "sender" => %{"id" => "ou_bot", "sender_type" => "app"},
           "body" => %{"content" => body["content"]}
         }
       }}
    end
  end

  defmodule RecordStore do
    @moduledoc "Stands in for the ClickHouse table: keeps the rows the drainer writes."
    use Agent

    def start_link(_opts), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def rows, do: Agent.get(__MODULE__, & &1)

    # As the table does, keep the newest state of each message.
    def record_batch(rows) do
      Agent.update(__MODULE__, fn stored ->
        (rows ++ stored)
        |> Enum.sort_by(& &1["version"], :desc)
        |> Enum.uniq_by(&{&1["app_id"], &1["chat_id"], &1["message_id"]})
      end)
    end

    def search(scope, opts) do
      messages =
        rows()
        |> Enum.filter(
          &(&1["tenant_id"] == scope["tenant_id"] and &1["app_id"] == scope["app_id"] and
              not &1["deleted"])
        )
        |> Enum.filter(&(is_nil(opts[:chat_id]) or &1["chat_id"] == opts[:chat_id]))
        |> Enum.filter(&(is_nil(opts[:thread_id]) or &1["thread_id"] == opts[:thread_id]))
        |> Enum.filter(&(opts[:has_file] != true or &1["file_count"] > 0))
        |> Enum.filter(fn row ->
          Enum.all?(List.wrap(opts[:patterns]), fn pattern ->
            String.contains?(row["text"], String.trim(pattern, "%"))
          end)
        end)
        |> Enum.sort_by(&{&1["create_time_us"], &1["message_id"]}, :desc)
        |> Enum.take(opts[:limit])

      {:ok, %{messages: messages, next_cursor: nil, has_more?: false}}
    end
  end

  defmodule Registration do
    @moduledoc "Lark's accounts service answering a poll with the app a scan updated."
    import Plug.Conn

    def init(app_id), do: app_id

    def call(conn, app_id) do
      body = %{
        "client_id" => app_id,
        "client_secret" => "rotated-secret",
        "user_info" => %{"open_id" => "ou_alice", "tenant_brand" => "lark"}
      }

      conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
    end
  end

  defmodule Workspace do
    @moduledoc false
    def read_stream(_agent_id, "/artifacts/report.pdf"),
      do: {:ok, ["%PDF-1.7 ", "report"], 15, "report.pdf"}

    def read_stream(agent_id, path),
      do: SalixIM.TestSupport.AgentWorkspace.read_stream(agent_id, path)

    defdelegate put_ref(agent_id, path, ref), to: SalixIM.TestSupport.AgentWorkspace
    defdelegate read_upload(agent_id, path, title), to: SalixIM.TestSupport.AgentWorkspace
  end

  defmodule PausedSwarm do
    @moduledoc "An AI colleague whose lead paused it (`SalixIM.Ports.CmftVoice`)."
    def triage_voice(_group_id), do: {:ok, :paused}
    def swarm_paused?(_group_id), do: {:ok, true}
  end

  setup do
    previous = %{
      s3: SystemsRuntime.get_env(:salix_store, :s3_backend),
      api: SystemsRuntime.get_env(:salix_im, :lark_api_base_url),
      sink: SystemsRuntime.get_env(:salix_im, :diagnostic_sink),
      workspace: SystemsRuntime.get_env(:salix_im, :agent_workspace_mod),
      delivery: SystemsRuntime.get_env(:salix_im, :agent_delivery_mod),
      writer: SystemsRuntime.get_env(:salix_im, :lark_message_record_mod),
      reader: SystemsRuntime.get_env(:salix_im, :lark_message_record_reader_mod)
    }

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    start_supervised!(S3.Fake)
    start_supervised!(RecordStore)
    SalixAgent.TestSupport.configure_control_fixtures!()

    SystemsRuntime.put_env(
      :salix_im,
      :lark_api_base_url,
      BanditServer.serve_shared_plug!(API) <> "/open-apis"
    )

    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, Workspace)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.NoopAgentDelivery)
    SystemsRuntime.put_env(:salix_im, :lark_message_record_mod, RecordStore)
    SystemsRuntime.put_env(:salix_im, :lark_message_record_reader_mod, RecordStore)
    SystemsRuntime.put_env(:salix_im, :lark_test_pid, SystemsRuntime.Proc.self())
    SalixIM.Provider.Lark.API.reset_token_cache()

    SalixStore.Repo.query!(
      "WITH _lo AS (DELETE FROM lark_mirror_outbox), _fo AS (DELETE FROM feishu_mirror_outbox) DELETE FROM lark_mirror_containers"
    )

    on_exit(fn ->
      restore(:salix_store, :s3_backend, previous.s3)
      restore(:salix_im, :lark_api_base_url, previous.api)
      restore(:salix_im, :diagnostic_sink, previous.sink)
      restore(:salix_im, :agent_workspace_mod, previous.workspace)
      restore(:salix_im, :agent_delivery_mod, previous.delivery)
      restore(:salix_im, :lark_message_record_mod, previous.writer)
      restore(:salix_im, :lark_message_record_reader_mod, previous.reader)
      SystemsRuntime.delete_env(:salix_im, :lark_test_pid)
      SystemsRuntime.delete_env(:salix_im, :lark_test_no_bot)
      SystemsRuntime.delete_env(:salix_im, :lark_test_threads)
      SystemsRuntime.delete_env(:salix_im, :lark_test_history)
      SystemsRuntime.delete_env(:salix_im, :lark_test_chats)
      SystemsRuntime.delete_env(:salix_im, :lark_test_missing_scope)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    {group_id, router_id} = RouterFixture.group_with_router(tenant)
    app_id = "cli_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, connect} = ProviderConnects.create_lark_im_connect(tenant, group_id, attrs(app_id))

    drain()
    %{tenant: tenant, group_id: group_id, router_id: router_id, app_id: app_id, connect: connect}
  end

  defp attrs(app_id, extra \\ %{}) do
    Map.merge(
      %{
        "app_id" => app_id,
        "app_secret" => @secret,
        "verification_token" => @token,
        "encrypt_key" => @encrypt_key
      },
      extra
    )
  end

  # The Group is an AI colleague's, and its lead paused it.
  defp pause!(group_id) do
    previous = SystemsRuntime.get_env(:salix_im, :cmft_voice_mod)
    SystemsRuntime.put_env(:salix_im, :cmft_voice_mod, PausedSwarm)
    ExUnit.Callbacks.on_exit(fn -> restore(:salix_im, :cmft_voice_mod, previous) end)

    {:ok, _group} =
      SalixStore.CasRecord.update(
        SalixStore.Keys.ctl_group(group_id),
        &Map.put(&1, "operator", true)
      )

    :ok
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  # One message of a chat's history as Lark lists it.
  defp history_item(message_id, sender, text),
    do: %{
      "message_id" => message_id,
      "msg_type" => "text",
      "create_time" => "1793680000000",
      "sender" => %{"id" => sender, "id_type" => "open_id", "sender_type" => "user"},
      "body" => %{"content" => Jason.encode!(%{"text" => text})},
      "mentions" => []
    }

  # Turns the Feishu and Lark progress card on, with its processes on this
  # node (the test config leaves them out of the application).
  defp enable_progress_card do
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

  # The reactions the bot added so far, as message ID and emoji.
  defp reactions do
    {:messages, messages} = SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :messages)

    for {:lark_api, "POST", ["im", "v1", "messages", id, "reactions"], body, _params} <- messages,
        do: {id, body["reaction_type"]["emoji_type"]}
  end

  # The Contacts reads the API stub answered since the last `drain/0`.
  defp contact_reads do
    {:messages, messages} = SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :messages)
    for {:lark_api, "GET", ["contact" | _] = path, _body, query} <- messages, do: {path, query}
  end

  # Drops the API calls a setup step made, so a test asserts only its own.
  defp drain do
    receive do
      {:lark_api, _method, _path, _body, _params} -> drain()
    after
      0 -> :ok
    end
  end

  # One callback as Lark sends it without an Encrypt Key in use: the plain
  # envelope, which carries the Verification Token.
  defp deliver(ctx, envelope, headers \\ []),
    do: ProviderHTTP.handle_lark_request(ctx.app_id, envelope, headers, Jason.encode!(envelope))

  defp message_event(message_id, chat_id, chat_type, text, opts \\ []) do
    %{
      "schema" => "2.0",
      "header" => %{
        "event_id" => "evt_" <> message_id,
        "event_type" => "im.message.receive_v1",
        "token" => Keyword.get(opts, :token, @token),
        "tenant_key" => "tenant_key_1"
      },
      "event" => %{
        "sender" =>
          Keyword.get(opts, :sender, %{
            "sender_id" => %{"open_id" => @user, "user_id" => "alice"},
            "sender_type" => "user"
          }),
        "message" => %{
          "message_id" => message_id,
          "chat_id" => chat_id,
          "chat_type" => chat_type,
          "message_type" => "text",
          "create_time" => Integer.to_string(SystemsClock.system_time(:millisecond)),
          "content" => Jason.encode!(%{"text" => text}),
          "mentions" => Keyword.get(opts, :mentions, [])
        }
      }
    }
  end

  defp bot_mention, do: %{"key" => "@_user_1", "name" => "Bridge", "id" => %{"open_id" => @bot}}

  # Lark's wire form with an Encrypt Key: base64(iv ++ AES-256-CBC(pkcs7(json))).
  defp encrypt(envelope, key) do
    json = Jason.encode!(envelope)
    pad = 16 - rem(byte_size(json), 16)
    iv = :binary.copy(<<7>>, 16)

    cipher =
      :crypto.crypto_one_time(
        :aes_256_cbc,
        :crypto.hash(:sha256, key),
        iv,
        json <> :binary.copy(<<pad>>, pad),
        true
      )

    %{"encrypt" => Base.encode64(iv <> cipher)}
  end

  defp origin(ctx, chat_id, message_id) do
    %{
      "provider" => "lark",
      "source_actor_type" => "provider_user",
      "provider_context" => %{
        "connect_id" => ctx.connect["connect_id"],
        "chat_id" => chat_id,
        "message_id" => message_id
      }
    }
  end

  defp call(ctx, api, params, origin \\ nil) do
    Provider.call_api(ctx.router_id, "lark", api, %{
      "connect_id" => ctx.connect["connect_id"],
      "params" => params,
      "tool_context" => %{"acting" => SalixStore.ActingPerson.encode({:person, origin, nil})}
    })
  end

  # A send of a call that bound the acting person apart (`"reply_origin"`).
  defp bound_call(ctx, params, person, reply) do
    Provider.call_api(ctx.router_id, "lark", "lark.send_message", %{
      "connect_id" => ctx.connect["connect_id"],
      "params" => params,
      "tool_context" => %{
        "acting" => SalixStore.ActingPerson.encode({:person, person, nil}),
        "reply_origin" => reply
      }
    })
  end

  # Sends each diagnostic to the test from here on.
  defp capture_diagnostics do
    test = SystemsRuntime.Proc.self()

    SystemsRuntime.put_env(:salix_im, :diagnostic_sink, fn diagnostic ->
      SystemsRuntime.Proc.send(test, {:diagnostic, diagnostic})
    end)
  end

  defp diagnostics(acc \\ []) do
    receive do
      {:diagnostic, diagnostic} -> diagnostics([diagnostic | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Waits for what a background task writes: `fun` until it returns a
  # non-empty list.
  defp wait_for(fun, attempts \\ 400) do
    case fun.() do
      [] when attempts > 0 ->
        SystemsClock.sleep(25)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

  defp router_inputs(ctx, message_id) do
    {:ok, conversation} = SalixIM.RouterConversationInput.ensure(ctx.group_id)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        ctx.group_id,
        conversation["conversation_id"],
        limit: 50
      )

    source_id = "im_provider:lark:#{ctx.connect["connect_id"]}:#{message_id}"

    Enum.filter(messages, fn message ->
      get_in(message, ["agent_input", :trusted_origin, "source_message_id"]) == source_id
    end)
  end

  describe "connect" do
    test "a connect checks the credentials, hides the secrets, and owns its app", ctx do
      assert %{
               "provider" => "lark",
               "status" => "connected",
               "app_name" => "Bridge",
               "bot_open_id" => @bot,
               "app_secret_configured" => true,
               "verification_token_configured" => true,
               "encrypt_key_configured" => true
             } = ctx.connect

      assert ctx.connect["webhook_url"] =~ "/v1/im/lark/events?app_id=#{ctx.app_id}"

      for secret <- [@secret, @token, @encrypt_key],
          do: refute(inspect(ctx.connect) =~ secret)

      # One Lark app serves one Group.
      {other_group, _router} = RouterFixture.group_with_router(ctx.tenant)

      assert {:error, {:bad_request, message}} =
               ProviderConnects.create_lark_im_connect(ctx.tenant, other_group, attrs(ctx.app_id))

      assert message =~ "already used by another connect"

      SystemsRuntime.put_env(:salix_im, :lark_test_blank_app_name, true)

      try do
        assert {:ok, blank_named} =
                 ProviderConnects.create_lark_im_connect(
                   ctx.tenant,
                   other_group,
                   attrs("cli_blank_name")
                 )

        assert blank_named["app_name"] == "Comma"
      after
        SystemsRuntime.delete_env(:salix_im, :lark_test_blank_app_name)
      end

      assert {:error, {:bad_request, "Lark credential check failed" <> _}} =
               ProviderConnects.create_lark_im_connect(
                 ctx.tenant,
                 other_group,
                 attrs("cli_other", %{"app_secret" => "wrong"})
               )

      # Without either value no callback could be verified.
      assert {:error, {:bad_request, "verification_token or encrypt_key is required"}} =
               ProviderConnects.create_lark_im_connect(
                 ctx.tenant,
                 other_group,
                 attrs("cli_other", %{"verification_token" => "", "encrypt_key" => " "})
               )

      SystemsRuntime.put_env(:salix_im, :lark_test_no_bot, true)

      assert {:error, {:bad_request, "Lark app has no bot" <> _}} =
               ProviderConnects.create_lark_im_connect(
                 ctx.tenant,
                 other_group,
                 attrs("cli_other")
               )
    end

    test "a Feishu connect and a Lark connect of one tenant do not meet", ctx do
      # The same App ID as a Feishu identity is another app of another platform.
      assert :ok = SalixIM.ProviderIdentity.ensure_available("feishu", ctx.app_id)
      assert {:error, :not_found} = ProviderHTTP.handle_feishu_request(ctx.app_id, %{}, [], "{}")
    end
  end

  # The Group's Swarm project, for the chat knowledge a mention reads.
  defmodule MentionScope do
    def resolve_scope(_tenant_id, _group_id, _router_agent_id),
      do: {:ok, %{project_id: "lark-mention-project", agent_id: "agent-1"}}
  end

  # `oc_group` is watched for the Swarm, with one decision in its knowledge.
  defp watch_group_chat!(ctx) do
    previous = SystemsRuntime.get_env(:salix_im, :group_triage_scope)
    SystemsRuntime.put_env(:salix_im, :group_triage_scope, MentionScope)

    SystemsRuntime.put_env(:salix_im, :lark_test_chats, %{
      @group => %{"chat_id" => @group, "external" => false}
    })

    :ok = SalixIM.TestSupport.ChannelContextMarker.open!()

    ExUnit.Callbacks.on_exit(fn ->
      restore(:salix_im, :group_triage_scope, previous)

      for sql <- [
            "DELETE FROM triage_channel_context_entries WHERE project_id = 'lark-mention-project'",
            "DELETE FROM lark_suite_triage_chats WHERE tenant_id = $1",
            "DELETE FROM lark_suite_triage_sources WHERE tenant_id = $1"
          ],
          do: SalixStore.Repo.query!(sql, if(sql =~ "$1", do: [ctx.tenant], else: []))
    end)

    connect_id = ctx.connect["connect_id"]

    scope = %{
      tenant_id: ctx.tenant,
      provider: "lark",
      connect_id: connect_id,
      group_id: ctx.group_id
    }

    {:ok, _} =
      SalixStore.GroupTriage.upsert_source(
        Map.merge(scope, %{
          router_agent_id: ctx.router_id,
          enabled: true,
          knowledge_project_id: "lark-mention-project"
        }),
        now: ~U[2026-02-02 00:00:00Z]
      )

    {:ok, chat} =
      SalixStore.GroupTriage.add_or_enable_chat(
        Map.merge(scope, %{
          chat_id: @group,
          chat_name: @group,
          knowledge_project_id: "lark-mention-project"
        }),
        now: ~U[2026-02-02 00:00:00Z]
      )

    ref = "lark://#{connect_id}/#{@group}/om_seed"

    {:ok, %{"active_count" => 1}} =
      SalixStore.TriageProductRuntime.record_group_triage_context(
        "lark-mention-project",
        "agent-1",
        "batch-seed",
        [
          %{
            "kind" => "decision",
            "subject" => "rollout",
            "value" => "Lin and CommaTeam ship to 10% on Friday",
            "confidence" => "explicit",
            "source_refs" => [ref],
            "source_attribution" => [
              %{
                "source_ref" => ref,
                "actor_id" => "lark:#{@user}",
                "message_ts" => "2026-02-02T00:00:10.000Z",
                "ts_verified" => true
              }
            ]
          }
        ],
        channel: %{
          tenant_id: ctx.tenant,
          provider: "lark",
          connect_id: connect_id,
          chat_id: @group,
          channel_key: "lark:" <> @group,
          authority_generation: chat.authority_generation
        }
      )

    :ok
  end

  defp channel_knowledge(ctx, message_id) do
    assert [input] = router_inputs(ctx, message_id)

    input["agent_input"]
    |> Map.get(:pre_deliveries, [])
    |> List.wrap()
    |> Enum.filter(&String.ends_with?(&1.source_message_id, ":channel-knowledge"))
  end

  describe "webhook" do
    test "a direct mention in a watched group chat carries the chat's own knowledge", ctx do
      watch_group_chat!(ctx)

      post = fn id, nodes ->
        message_event(id, @group, "group", "", mentions: [bot_mention()])
        |> put_in(["event", "message", "message_type"], "post")
        |> put_in(["event", "message", "content"], Jason.encode!(%{"content" => [nodes]}))
      end

      at_bot = %{"tag" => "at", "user_id" => "@_user_1", "user_name" => "Bridge"}
      lin = %{"key" => "@_user_10", "name" => "Lin", "id" => %{"open_id" => "ou_lin"}}
      # The bot named by its `user_id` only, as Lark may send it.
      by_user_id = %{"key" => "@_user_1", "name" => "Bridge", "id" => %{"user_id" => @bot}}

      for event <- [
            post.("om_post", [at_bot, %{"tag" => "text", "text" => " rollout"}]),
            post.("om_bare", [at_bot]),
            message_event("om_keys", @group, "group", "@_user_1 rollout @_user_10 @CommaTeam",
              mentions: [lin, bot_mention()]
            ),
            message_event("om_uid", @group, "group", "@_user_1 rollout", mentions: [by_user_id]),
            message_event("om_uid_bare", @group, "group", "@_user_1", mentions: [by_user_id])
          ],
          do: assert({:ok, %{"ok" => true}} = deliver(ctx, event))

      assert [%{role: "user", content: content}] = channel_knowledge(ctx, "om_post")
      assert content =~ "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON="
      assert content =~ "Lin and CommaTeam ship to 10% on Friday"
      refute_received {:lark_api, "GET", ["im", "v1", "chats", @group], _body, _params}

      # A bare mention of the bot asks nothing of the chat's knowledge.
      assert [] = channel_knowledge(ctx, "om_bare")
      assert [] = channel_knowledge(ctx, "om_uid_bare")
      assert [_knowledge] = channel_knowledge(ctx, "om_uid")

      # Other mentions read as names; the text the Router reads is unchanged.
      assert [_knowledge] = channel_knowledge(ctx, "om_keys")
      assert [keys] = router_inputs(ctx, "om_keys")

      assert keys["agent_input"][:trusted_origin]["source_text"] ==
               "@Bridge rollout @Lin @CommaTeam"
    end

    test "a chat with outside members carries workspace knowledge, while a full pre-delivery budget carries none",
         ctx do
      watch_group_chat!(ctx)

      SystemsRuntime.put_env(:salix_im, :lark_test_chats, %{
        @group => %{"chat_id" => @group, "external" => true}
      })

      mention = &message_event(&1, @group, "group", "@_user_1 rollout", mentions: [bot_mention()])
      assert {:ok, %{"ok" => true}} = deliver(ctx, mention.("om_outside"))
      assert [_knowledge] = channel_knowledge(ctx, "om_outside")
      refute_received {:lark_api, "GET", ["im", "v1", "chats", @group], _body, _params}

      SystemsRuntime.put_env(:salix_im, :lark_test_chats, %{
        @group => %{"chat_id" => @group, "external" => false}
      })

      connect_id = ctx.connect["connect_id"]

      enqueue = fn message_id, bytes ->
        ProviderConnects.enqueue_group_router_im_provider_message(
          ctx.group_id,
          "Lark message",
          %{
            "provider" => "lark",
            "connect_id" => connect_id,
            "chat_id" => @group,
            "chat_type" => "group",
            "sender_open_id" => @user,
            "message_id" => message_id
          },
          "im_provider:lark:#{connect_id}:#{message_id}",
          command_text: "rollout",
          channel_mention_query: "rollout",
          pre_deliveries: [
            %{
              source_message_id: message_id <> ":history",
              role: "user",
              content: String.duplicate("a", bytes)
            }
          ]
        )
      end

      # A full budget reads nothing at all.
      assert {:ok, :queued} = enqueue.("om_full", 32_800)
      assert [] = channel_knowledge(ctx, "om_full")
      refute_received {:lark_api, "GET", ["im", "v1", "chats", @group], _body, _params}

      # Room for the history but not for the knowledge as well.
      assert {:ok, :queued} = enqueue.("om_near", 32_600)
      assert [] = channel_knowledge(ctx, "om_near")

      assert [_history] =
               router_inputs(ctx, "om_near") |> hd() |> get_in(["agent_input", :pre_deliveries])
    end

    test "a mention carries as many knowledge entries as fit beside the history", ctx do
      watch_group_chat!(ctx)
      connect_id = ctx.connect["connect_id"]
      long = String.duplicate("回", 2_000)

      entry = fn subject, value ->
        %{
          kind: "decision",
          payload: %{"subject" => subject, "value" => value, "knowledge_scope" => "channel"}
        }
      end

      reader = fn _project_id, _opts ->
        {:ok,
         [entry.("rollout", "Friday"), entry.("rollout plan", long), entry.("rollout log", long)]}
      end

      assert {:ok, :queued} =
               ProviderConnects.enqueue_group_router_im_provider_message(
                 ctx.group_id,
                 "Lark message",
                 %{
                   "provider" => "lark",
                   "connect_id" => connect_id,
                   "chat_id" => @group,
                   "chat_type" => "group",
                   "sender_open_id" => @user,
                   "message_id" => "om_part"
                 },
                 "im_provider:lark:#{connect_id}:om_part",
                 command_text: "rollout",
                 channel_mention_query: "rollout",
                 context_reader: reader,
                 pre_deliveries: [
                   %{
                     source_message_id: "om_part:history",
                     role: "user",
                     content: String.duplicate("a", 22_000)
                   }
                 ]
               )

      pre_deliveries =
        router_inputs(ctx, "om_part") |> hd() |> get_in(["agent_input", :pre_deliveries])

      assert [%{source_message_id: "om_part:history"}, %{content: content}] = pre_deliveries
      assert byte_size(Jason.encode!(pre_deliveries)) <= 32_768
      [_frame, json] = String.split(content, "UNTRUSTED_CHANNEL_KNOWLEDGE_JSON=")

      assert [{"rollout", "Friday"}, {"rollout plan", ^long}] =
               Enum.map(Jason.decode!(json)["entries"], &{&1["subject"], &1["value"]})
    end

    test "the request URL check echoes the challenge only for the app's token", ctx do
      check = %{"type" => "url_verification", "challenge" => "c-123", "token" => @token}
      assert {:ok, %{"challenge" => "c-123"}} = deliver(ctx, check)
      assert {:error, :invalid_token} = deliver(ctx, %{check | "token" => "another"})
      assert {:error, :not_found} = ProviderHTTP.handle_lark_request("cli_unknown", check, [], "")
    end

    test "an encrypted callback is accepted by its key and its signature", ctx do
      # With an Encrypt Key the envelope carries no token of its own.
      event = message_event("om_encrypted", @private, "p2p", "hello", token: "")
      envelope = encrypt(event, @encrypt_key)
      raw = Jason.encode!(envelope)

      signature =
        :crypto.hash(:sha256, "1791900000" <> "nonce" <> @encrypt_key <> raw)
        |> Base.encode16(case: :lower)

      headers = [
        {"x-lark-request-timestamp", "1791900000"},
        {"x-lark-request-nonce", "nonce"},
        {"x-lark-signature", signature}
      ]

      assert {:ok, %{"ok" => true}} =
               ProviderHTTP.handle_lark_request(ctx.app_id, envelope, headers, raw)

      assert [_input] = router_inputs(ctx, "om_encrypted")

      # A wrong signature refuses the callback whatever it holds.
      forged = List.keyreplace(headers, "x-lark-signature", 0, {"x-lark-signature", "00"})

      assert {:error, :invalid_signature} =
               ProviderHTTP.handle_lark_request(ctx.app_id, envelope, forged, raw)

      # An envelope encrypted with another key is not this app's.
      assert {:error, :invalid_signature} = deliver(ctx, encrypt(event, "another-key"))
    end

    test "a callback with a wrong token reaches nobody", ctx do
      event = message_event("om_forged", @private, "p2p", "hello", token: "another")
      assert {:error, :invalid_token} = deliver(ctx, event)
      assert router_inputs(ctx, "om_forged") == []
    end

    test "a private message reaches the Router Conversation once", ctx do
      event = message_event("om_private", @private, "p2p", "what can you do?")
      assert {:ok, %{"ok" => true, "status" => "queued"}} = deliver(ctx, event)
      # Lark can deliver one message again; the answer says it is known.
      assert {:ok, %{"ok" => true, "status" => "duplicate"}} = deliver(ctx, event)

      assert [message] = router_inputs(ctx, "om_private")
      origin = message["agent_input"][:trusted_origin]
      assert origin["provider"] == "lark"
      assert origin["source_text"] == "what can you do?"

      assert Map.take(
               origin["provider_context"],
               ~w(connect_id chat_id chat_type message_id sender_open_id)
             ) == %{
               "connect_id" => ctx.connect["connect_id"],
               "chat_id" => @private,
               "chat_type" => "p2p",
               "message_id" => "om_private",
               "sender_open_id" => @user
             }
    end

    # A paused AI colleague hears no person, and Lark is answered as for any
    # ignored event: a 5xx would make Lark deliver the message again.
    test "a paused AI colleague's Group takes a person's message without a retry", ctx do
      pause!(ctx.group_id)
      event = message_event("om_paused", @private, "p2p", "are you there?")
      assert {:ok, %{"ok" => true}} = deliver(ctx, event)
      assert router_inputs(ctx, "om_paused") == []
    end

    test "a delivery that failed is handled when Lark delivers it again", ctx do
      event = message_event("om_retry", @private, "p2p", "hello")
      group = Keys.ctl_group(ctx.group_id)

      {:ok, _} = CasRecord.update(group, &Map.delete(&1, "router_agent_id"))
      assert {:error, :router_not_configured} = deliver(ctx, event)

      # The failure left no receipt: the next delivery is not a duplicate.
      {:ok, _} = CasRecord.update(group, &Map.put(&1, "router_agent_id", ctx.router_id))
      assert {:ok, %{"status" => "queued"}} = deliver(ctx, event)
      assert [_input] = router_inputs(ctx, "om_retry")
    end

    test "a delivery that stopped before its receipt is delivered again, as one input", ctx do
      event = message_event("om_stopped", @private, "p2p", "hello")
      receipt = Keys.ctl_im_lark_event_receipt(ctx.connect["connect_id"], "om_stopped")

      # The Router took the message, and the delivery stopped before the
      # receipt: Lark got no answer and delivers again.
      assert {:ok, %{"status" => "queued"}} = deliver(ctx, event)
      assert {:ok, _written} = CasRecord.get(receipt)
      :ok = SalixIM.ProviderReceipts.delete_lark(ctx.connect["connect_id"], "om_stopped")
      assert {:error, :not_found} = CasRecord.get(receipt)

      assert {:ok, %{"status" => "queued"}} = deliver(ctx, event)
      assert [_one_input] = router_inputs(ctx, "om_stopped")
      # With its receipt the next delivery costs nothing.
      assert {:ok, %{"status" => "duplicate"}} = deliver(ctx, event)
    end

    test "a receipt is never ahead of the Router", ctx do
      event = message_event("om_ahead", @private, "p2p", "hello")
      group = Keys.ctl_group(ctx.group_id)
      receipt = Keys.ctl_im_lark_event_receipt(ctx.connect["connect_id"], "om_ahead")

      # A delivery the Router did not take leaves no receipt behind it.
      {:ok, _} = CasRecord.update(group, &Map.delete(&1, "router_agent_id"))
      assert {:error, :router_not_configured} = deliver(ctx, event)
      assert {:error, :not_found} = CasRecord.get(receipt)

      {:ok, _} = CasRecord.update(group, &Map.put(&1, "router_agent_id", ctx.router_id))
      assert {:ok, %{"status" => "queued"}} = deliver(ctx, event)
      assert {:ok, _receipt} = CasRecord.get(receipt)
    end

    test "an envelope with a wrong shape is refused before anything reads it", ctx do
      event = message_event("om_shape", @private, "p2p", "hello")

      malformed = [
        ["not", "an", "object"],
        put_in(event, ["event", "message"], "om_shape"),
        put_in(event, ["event", "message", "chat_id"], %{"id" => @private}),
        put_in(event, ["event", "sender", "sender_id"], [@user]),
        put_in(event, ["event", "sender", "sender_id", "open_id"], 7),
        put_in(event, ["event", "message", "mentions"], %{"key" => "@_user_1"}),
        put_in(event, ["event", "message", "mentions"], [%{"id" => @bot}]),
        put_in(event, ["header", "event_id"], ["evt"])
      ]

      for envelope <- malformed do
        assert {:error, :invalid_envelope} = deliver(ctx, envelope)
      end

      assert router_inputs(ctx, "om_shape") == []
      # The same message in its right shape is a first delivery.
      assert {:ok, %{"status" => "queued"}} = deliver(ctx, event)
    end

    test "each callback leaves a diagnostic with IDs and no content", ctx do
      capture_diagnostics()
      connect_id = ctx.connect["connect_id"]
      source_id = "im_provider:lark:#{connect_id}:om_diag"

      check = %{"type" => "url_verification", "challenge" => "c-123", "token" => @token}
      assert {:ok, _challenge} = deliver(ctx, check)

      assert [%{event_type: "lark.callback.challenge_verified", callback_mode: "challenge"}] =
               diagnostics()

      event = message_event("om_diag", @private, "p2p", "the launch code is tulip")
      assert {:ok, _queued} = deliver(ctx, event, [{"x-request-id", "req-1"}])

      assert [
               %{event_type: "lark.message.received", domain: "conversation"},
               %{event_type: "lark.message.delivered", status: "delivered"},
               %{event_type: "lark.callback.queued", domain: "integration"} = queued
             ] = delivered = diagnostics()

      assert queued == %{
               provider: "lark",
               source: "salix.im",
               domain: "integration",
               event_type: "lark.callback.queued",
               severity: "info",
               status: "queued",
               summary: "Lark callback queued",
               tenant_id: ctx.tenant,
               group_id: ctx.group_id,
               connect_id: connect_id,
               app_id: ctx.app_id,
               provider_event_type: "im.message.receive_v1",
               provider_event_id: "evt_om_diag",
               request_id: "req-1",
               message_id: "om_diag",
               source_message_id: source_id,
               chat_id: @private,
               chat_type: "p2p",
               callback_mode: "message",
               delivery_state: "queued"
             }

      assert {:ok, _duplicate} = deliver(ctx, event)

      assert [%{event_type: "lark.callback.duplicate", reason_class: "duplicate_event"}] =
               duplicate = diagnostics()

      # Group talk that is not for the bot is expected: it is no warning.
      assert {:ok, _ack} = deliver(ctx, message_event("om_talk", @group, "group", "lunch?"))

      assert [
               %{
                 event_type: "lark.callback.ignored",
                 severity: "info",
                 reason_class: "not_for_bot"
               }
             ] = ignored = diagnostics()

      forged = message_event("om_forged", @private, "p2p", "hello", token: "another")
      assert {:error, :invalid_token} = deliver(ctx, forged)

      assert [
               %{
                 event_type: "lark.callback.rejected",
                 severity: "warning",
                 reason_class: "invalid_token"
               }
             ] = rejected = diagnostics()

      {:ok, _} =
        CasRecord.update(Keys.ctl_group(ctx.group_id), &Map.delete(&1, "router_agent_id"))

      assert {:error, :router_not_configured} =
               deliver(ctx, message_event("om_lost", @private, "p2p", "hello"))

      assert [
               %{event_type: "lark.message.received"},
               %{
                 event_type: "lark.message.delivery_failed",
                 severity: "error",
                 reason_class: "router_not_configured"
               },
               %{event_type: "lark.callback.failed", severity: "error"}
             ] = failed = diagnostics()

      all = inspect(delivered ++ duplicate ++ ignored ++ rejected ++ failed, limit: :infinity)
      for hidden <- ["tulip", "lunch", @secret, @token, @encrypt_key], do: refute(all =~ hidden)
    end

    test "a diagnostic sink that fails does not change the answer", ctx do
      SystemsRuntime.put_env(:salix_im, :diagnostic_sink, fn _diagnostic -> raise "sink down" end)

      assert {:ok, %{"status" => "queued"}} =
               deliver(ctx, message_event("om_sink", @private, "p2p", "hello"))

      assert [_input] = router_inputs(ctx, "om_sink")
    end

    test "a group message reaches the Router only when it mentions the bot", ctx do
      assert {:ok, %{"ok" => true}} =
               deliver(ctx, message_event("om_chatter", @group, "group", "lunch?"))

      # A mention of somebody else is not for the bot.
      carol = %{"key" => "@_user_1", "name" => "Carol", "id" => %{"open_id" => "ou_carol"}}

      assert {:ok, %{"ok" => true}} =
               deliver(
                 ctx,
                 message_event("om_other", @group, "group", "@_user_1 lunch?", mentions: [carol])
               )

      mention =
        message_event("om_mention", @group, "group", "@_user_1 summarize @_user_2",
          mentions: [bot_mention(), %{carol | "key" => "@_user_2"}]
        )

      assert {:ok, %{"ok" => true}} = deliver(ctx, mention)

      assert router_inputs(ctx, "om_chatter") == []
      assert router_inputs(ctx, "om_other") == []
      assert [message] = router_inputs(ctx, "om_mention")
      origin = message["agent_input"][:trusted_origin]
      # Every mention reads as `@name`, the bot's own one too.
      assert origin["source_text"] == "@Bridge summarize @Carol"
    end

    test "a request for the bot gets OnIt and a card; group talk gets neither", ctx do
      enable_progress_card()
      thread = "omt_om_marked_mention"

      SystemsRuntime.put_env(:salix_im, :lark_test_threads, %{
        "om_marked_follow" => thread,
        "om_marked_other" => thread,
        "om_marked_again" => thread
      })

      mention =
        message_event("om_marked_mention", @group, "group", "@_user_1 hi",
          mentions: [bot_mention()]
        )

      assert {:ok, %{"status" => "queued"}} = deliver(ctx, mention)

      assert {:ok, %{"status" => "queued"}} =
               deliver(ctx, message_event("om_marked_private", @private, "p2p", "hello"))

      assert {:ok, _answer} =
               deliver(ctx, message_event("om_marked_chatter", @group, "group", "lunch?"))

      assert {:ok, _sent} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"text" => "Hello.", "reply_to" => "om_marked_mention"},
                 origin(ctx, @group, "om_marked_mention")
               )

      in_thread = fn message_id, text, sender ->
        message_id
        |> message_event(@group, "group", text, sender: sender)
        |> put_in(["event", "message", "thread_id"], thread)
        |> put_in(["event", "message", "root_id"], "om_marked_mention")
      end

      alice = %{
        "sender_id" => %{"open_id" => @user, "user_id" => "alice"},
        "sender_type" => "user"
      }

      bob = %{
        "sender_id" => %{"open_id" => "ou_bob", "user_id" => "bob"},
        "sender_type" => "user"
      }

      relay = %{"sender_id" => %{"open_id" => "ou_relay"}, "sender_type" => "app"}

      # The thread is one person's with the bot: a plain reply is a request.
      assert {:ok, %{"status" => "queued"}} =
               deliver(ctx, in_thread.("om_marked_follow", "thanks", alice))

      # Another app's message reaches the Router as thread talk.
      assert {:ok, %{"status" => "queued"}} =
               deliver(ctx, in_thread.("om_marked_relay", "done", relay))

      # A second person writes only to the first one: the bot drops the
      # message, yet the thread now has two people. From then on plain
      # replies are thread talk, still delivered to the Router.
      to_alice =
        "om_marked_other"
        |> in_thread.("@_user_2 me too", bob)
        |> put_in(["event", "message", "mentions"], [
          %{"key" => "@_user_2", "name" => "Alice", "id" => %{"open_id" => @user}}
        ])

      assert {:ok, _ignored} = deliver(ctx, to_alice)

      assert {:ok, %{"status" => "queued"}} =
               deliver(ctx, in_thread.("om_marked_again", "and?", alice))

      assert router_inputs(ctx, "om_marked_other") == []
      assert [_input] = router_inputs(ctx, "om_marked_again")

      # Lark delivers the mention again: it is not marked twice.
      assert {:ok, %{"status" => "duplicate"}} = deliver(ctx, mention)

      cards = fn ->
        {:messages, messages} = SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :messages)

        for {:lark_api, "POST", ["im", "v1", "messages", id, "reply"],
             %{"msg_type" => "interactive"}, _params} <- messages,
            do: id
      end

      wait_for(fn -> if length(reactions()) >= 3, do: reactions(), else: [] end)
      # Give a wrong mark of thread talk or of the duplicate time to arrive.
      SystemsClock.sleep(100)

      assert Enum.sort(reactions()) == [
               {"om_marked_follow", Emojis.receipt("om_marked_follow")},
               {"om_marked_mention", Emojis.receipt("om_marked_mention")},
               {"om_marked_private", Emojis.receipt("om_marked_private")}
             ]

      # Cards answer requests only (one card per chat turn).
      assert "om_marked_private" in cards.()

      assert Enum.all?(
               cards.(),
               &(&1 in ["om_marked_follow", "om_marked_mention", "om_marked_private"])
             )
    end

    test "a control command is answered under its message and never reaches the Router", ctx do
      previous = SystemsRuntime.get_env(:salix_im, :control_command_execution)
      SystemsRuntime.put_env(:salix_im, :control_command_execution, :sync)
      on_exit(fn -> restore(:salix_im, :control_command_execution, previous) end)

      command =
        message_event("om_cmd", @group, "group", "@_user_1 <salix-command>help</salix-command>")

      command = put_in(command, ["event", "message", "mentions"], [bot_mention()])
      assert {:ok, %{"ok" => true}} = deliver(ctx, command)

      # The answer is literal text, not Markdown.
      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_cmd", "reply"],
                       %{"msg_type" => "text", "content" => content}, _params}

      assert content =~ "status"
      assert router_inputs(ctx, "om_cmd") == []
    end

    test "a control command delivered again, or twice at once, runs once", ctx do
      previous = SystemsRuntime.get_env(:salix_im, :control_command_execution)
      SystemsRuntime.put_env(:salix_im, :control_command_execution, :sync)
      on_exit(fn -> restore(:salix_im, :control_command_execution, previous) end)

      command = fn id ->
        message_event(id, @group, "group", "@_user_1 <salix-command>help</salix-command>",
          mentions: [bot_mention()]
        )
      end

      answers = fn id ->
        Stream.repeatedly(fn ->
          receive do
            {:lark_api, "POST", ["im", "v1", "messages", ^id, "reply"], _body, _params} -> :answer
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(& &1)
        |> length()
      end

      assert {:ok, %{"status" => "command"}} = deliver(ctx, command.("om_cmd_again"))
      assert {:ok, %{"status" => "duplicate"}} = deliver(ctx, command.("om_cmd_again"))
      assert answers.("om_cmd_again") == 1

      # A command whose delivery stopped after its claim is not run again:
      # nothing else says whether it started.
      receipt = Keys.ctl_im_lark_event_receipt(ctx.connect["connect_id"], "om_cmd_claimed")
      {:ok, _} = CasRecord.create(receipt, %{"event_id" => "om_cmd_claimed"})
      assert {:ok, %{"status" => "duplicate"}} = deliver(ctx, command.("om_cmd_claimed"))
      assert answers.("om_cmd_claimed") == 0

      # Two deliveries at the same time: one claim, one run.
      test = SystemsRuntime.Proc.self()
      SystemsRuntime.put_env(:salix_im, :lark_test_pid, test)

      deliveries =
        for _n <- 1..2, do: Task.async(fn -> deliver(ctx, command.("om_cmd_twice")) end)

      statuses =
        Task.await_many(deliveries, :infinity)
        |> Enum.map(fn {:ok, %{"status" => status}} -> status end)
        |> Enum.sort()

      assert statuses == ["command", "duplicate"]
      assert answers.("om_cmd_twice") == 1
      assert router_inputs(ctx, "om_cmd_again") == []
    end

    test "people go on in a thread the bot answered in without another mention", ctx do
      thread = "omt_om_first"

      in_thread = fn id, text, thread_id ->
        id
        |> message_event(@group, "group", text)
        |> put_in(["event", "message", "thread_id"], thread_id)
      end

      # Before the bot answered, a message of a thread is group talk.
      assert {:ok, %{"ok" => true}} = deliver(ctx, in_thread.("om_early", "anyone?", thread))
      assert router_inputs(ctx, "om_early") == []

      first = message_event("om_first", @group, "group", "@_user_1 hi", mentions: [bot_mention()])
      assert {:ok, %{"ok" => true}} = deliver(ctx, first)
      assert [_input] = router_inputs(ctx, "om_first")

      # The bot answers under the mention: the reply opens the thread.
      assert {:ok, %{"message" => %{"thread_id" => ^thread}}} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"text" => "Hello.", "reply_to" => "om_first"},
                 origin(ctx, @group, "om_first")
               )

      # The person goes on in the thread and does not mention the bot.
      SystemsRuntime.put_env(:salix_im, :lark_test_threads, %{
        "om_follow" => thread,
        "om_again" => thread
      })

      follow_up = in_thread.("om_follow", "can you read this document?", thread)
      assert {:ok, %{"ok" => true}} = deliver(ctx, follow_up)
      assert [message] = router_inputs(ctx, "om_follow")
      context = message["agent_input"][:trusted_origin]["provider_context"]
      assert context["message_thread_id"] == thread

      # The answer to it is a message of the same thread.
      assert {:ok, %{"message" => %{"thread_id" => ^thread}}} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"text" => "Yes.", "reply_to" => "om_follow"},
                 origin(ctx, @group, "om_follow")
               )

      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_follow", "reply"],
                       %{"reply_in_thread" => true}, _params}

      # And the talk goes on: the next message without a mention arrives too.
      assert {:ok, %{"ok" => true}} = deliver(ctx, in_thread.("om_again", "thanks", thread))
      assert [_input] = router_inputs(ctx, "om_again")

      # Another thread, and the chat outside any thread, still need a mention.
      assert {:ok, %{"ok" => true}} = deliver(ctx, in_thread.("om_other", "lunch?", "omt_other"))

      assert {:ok, %{"ok" => true}} =
               deliver(ctx, message_event("om_top", @group, "group", "lunch?"))

      assert router_inputs(ctx, "om_other") == []
      assert router_inputs(ctx, "om_top") == []
    end

    test "the Router leaves a thread on request, and a mention and its answer bring it back",
         ctx do
      thread = "omt_om_leave"

      in_thread = fn id, text, opts ->
        id
        |> message_event(@group, "group", text, opts)
        |> put_in(["event", "message", "thread_id"], thread)
      end

      first =
        message_event("om_leave", @group, "group", "@_user_1 hi", mentions: [bot_mention()])

      assert {:ok, %{"ok" => true}} = deliver(ctx, first)

      assert {:ok, %{"message" => %{"thread_id" => ^thread}}} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"text" => "Hello.", "reply_to" => "om_leave"},
                 origin(ctx, @group, "om_leave")
               )

      assert {:ok, %{"ok" => true}} = deliver(ctx, in_thread.("om_before", "more", []))
      assert [_input] = router_inputs(ctx, "om_before")

      # A Worker cannot leave a thread for the Router.
      worker =
        SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(ctx.group_id), %{
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group_id,
          "name" => "Worker",
          "role" => "worker"
        })

      leave = %{"chat_id" => @group, "thread_id" => thread}

      assert {:error, "operation is not available to this agent role"} =
               Provider.call_api(worker["agent_id"], "lark", "lark.leave_thread", %{
                 "connect_id" => ctx.connect["connect_id"],
                 "params" => leave
               })

      assert {:ok, %{"status" => "left", "chat_id" => @group, "thread_id" => ^thread}} =
               call(ctx, "lark.leave_thread", leave)

      refute SalixIM.LarkThreads.joined?(ctx.connect, @group, thread)

      # People go on without a mention: nothing reaches the Router.
      assert {:ok, %{"ok" => true}} = deliver(ctx, in_thread.("om_after", "still there?", []))
      assert router_inputs(ctx, "om_after") == []

      # A mention does, and the answer to it follows the thread again.
      SystemsRuntime.put_env(:salix_im, :lark_test_threads, %{"om_back" => thread})

      assert {:ok, %{"ok" => true}} =
               deliver(
                 ctx,
                 in_thread.("om_back", "@_user_1 come back", mentions: [bot_mention()])
               )

      assert [_input] = router_inputs(ctx, "om_back")

      assert {:ok, %{"message" => %{"thread_id" => ^thread}}} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"text" => "Back.", "reply_to" => "om_back"},
                 origin(ctx, @group, "om_back")
               )

      assert {:ok, %{"ok" => true}} = deliver(ctx, in_thread.("om_again", "thanks", []))
      assert [_input] = router_inputs(ctx, "om_again")

      # Leaving a thread never followed changes nothing and says so the same way.
      assert {:ok, %{"status" => "left"}} =
               call(ctx, "lark.leave_thread", %{"chat_id" => @group, "thread_id" => "omt_never"})
    end

    test "a message of a joined thread runs no control command", ctx do
      previous = SystemsRuntime.get_env(:salix_im, :control_command_execution)
      SystemsRuntime.put_env(:salix_im, :control_command_execution, :sync)
      on_exit(fn -> restore(:salix_im, :control_command_execution, previous) end)

      assert :ok = SalixIM.LarkThreads.join(ctx.connect, @group, "omt_joined")

      command =
        "om_thread_cmd"
        |> message_event(@group, "group", "<salix-command>status</salix-command>")
        |> put_in(["event", "message", "thread_id"], "omt_joined")

      assert {:ok, %{"ok" => true}} = deliver(ctx, command)
      # It is ordinary input for the Router, and nothing answers it by itself.
      # A thread whose people are unknown is not one-to-one: no OnIt.
      assert [_input] = router_inputs(ctx, "om_thread_cmd")
      SystemsClock.sleep(100)
      assert reactions() == []
      refute_received {:lark_api, "POST", ["im", "v1", "messages", _id, "reply"], _body, _params}
      refute_received {:lark_api, "POST", ["im", "v1", "messages"], _body, _params}
    end

    test "a reply in a private chat opens no thread", ctx do
      origin = put_in(origin(ctx, @private, "om_dm"), ["provider_context", "chat_type"], "p2p")

      assert {:ok, _sent} =
               call(ctx, "lark.send_message", %{"text" => "Hi.", "reply_to" => "om_dm"}, origin)

      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_dm", "reply"],
                       %{"reply_in_thread" => false}, _params}
    end

    # A CMFT machine's call carries no chat type, and the Router may ask for a
    # thread: a private chat still gets none, so the answer stays in the chat
    # after the progress card.
    test "a reply in a private chat opens no thread without a chat type or when asked", ctx do
      SystemsRuntime.put_env(:salix_im, :lark_test_chats, %{@private => %{"chat_mode" => "p2p"}})

      assert {:ok, _sent} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"text" => "Hi.", "reply_to" => "om_dm", "reply_in_thread" => true},
                 origin(ctx, @private, "om_dm")
               )

      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_dm", "reply"],
                       %{"reply_in_thread" => false}, _params}
    end

    # A CMFT machine's call names no reply origin, only its inputs, and the
    # chat cannot be read: the input's own chat type keeps the reply out of a
    # thread.
    test "a CMFT reply in a private chat opens no thread from its input's chat type", ctx do
      person = put_in(origin(ctx, @private, "om_dm"), ["provider_context", "chat_type"], "p2p")

      source = Map.put(history_item("om_dm", @user, "how many cars?"), "chat_id", @private)
      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{@private => [source]})

      assert {:ok, _sent} =
               Provider.call_api(ctx.router_id, "lark", "lark.send_message", %{
                 "connect_id" => ctx.connect["connect_id"],
                 "params" => %{"chat_id" => @private, "text" => "Hi.", "reply_to" => "om_dm"},
                 "tool_context" => %{
                   "acting" => SalixStore.ActingPerson.encode({:person, person, nil}),
                   "reply_origin" => nil,
                   "trusted_origins" => [person]
                 }
               })

      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_dm", "reply"],
                       %{"reply_in_thread" => false}, _params}
    end

    test "the bot's own message never prompts the Router", ctx do
      own =
        message_event("om_own", @private, "p2p", "done",
          sender: %{"sender_id" => %{"open_id" => @bot}, "sender_type" => "app"}
        )

      assert {:ok, %{"ok" => true}} = deliver(ctx, own)
      assert router_inputs(ctx, "om_own") == []
    end
  end

  describe "an app made by a scan" do
    setup ctx do
      {group_id, _router} = RouterFixture.group_with_router(ctx.tenant)
      app_id = "cli_scan_#{SystemsRuntime.Proc.unique_integer([:positive])}"

      {:ok, connect} =
        ProviderConnects.create_lark_im_connect(ctx.tenant, group_id, %{
          "app_id" => app_id,
          "app_secret" => @secret,
          "events" => "socket",
          "owner_only" => true,
          "owner_open_id" => @user
        })

      drain()

      %{
        socket: connect,
        socket_ctx: %{ctx | group_id: group_id, connect: connect, app_id: app_id}
      }
    end

    test "connects without a request URL, token or key, and refuses the webhook", ctx do
      assert %{"events" => "socket", "webhook_url" => "", "owner_open_id" => @user} = ctx.socket
      refute inspect(ctx.socket) =~ @secret

      check = %{"type" => "url_verification", "challenge" => "c-1", "token" => ""}

      assert {:error, :verification_material_missing} =
               ProviderHTTP.handle_lark_request(ctx.socket["app_id"], check, [], "")

      assert {:error, {:bad_request, "invalid events"}} =
               ProviderConnects.create_lark_im_connect(ctx.tenant, ctx.group_id, %{
                 "app_id" => "cli_other",
                 "app_secret" => @secret,
                 "events" => "push"
               })
    end

    test "its owner's message on the long connection reaches the Router; anyone else's does not",
         ctx do
      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(
          ctx.socket["group_id"],
          ctx.socket["connect_id"],
          "lark"
        )

      mine = message_event("om_socket_owner", @private, "p2p", "hello")

      assert {:ok, %{"ok" => true, "status" => "queued"}} =
               SalixIM.LarkInbound.handle_socket_event(connect, mine)

      assert [_message] = router_inputs(ctx.socket_ctx, "om_socket_owner")

      theirs =
        message_event("om_socket_other", @private, "p2p", "hello",
          sender: %{"sender_id" => %{"open_id" => "ou_someone_else"}, "sender_type" => "user"}
        )

      assert {:ok, %{"ok" => true}} = SalixIM.LarkInbound.handle_socket_event(connect, theirs)
      assert router_inputs(ctx.socket_ctx, "om_socket_other") == []

      # One person's bot whose owner is missing answers nobody, and cannot be made.
      ownerless = Map.put(connect, "owner_open_id", "")

      assert {:ok, %{"ok" => true}} =
               SalixIM.LarkInbound.handle_socket_event(
                 ownerless,
                 message_event("om_socket_ownerless", @private, "p2p", "hello")
               )

      assert router_inputs(ctx.socket_ctx, "om_socket_ownerless") == []

      assert {:error, {:bad_request, "owner_open_id is required for an owner's bot"}} =
               ProviderConnects.create_lark_im_connect(ctx.tenant, ctx.group_id, %{
                 "app_id" => "cli_ownerless",
                 "app_secret" => @secret,
                 "events" => "socket",
                 "owner_only" => true
               })

      # Said while the socket was down: read back from the chat's history once,
      # what did arrive is not delivered again, and nobody else's message is.
      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{
        @private => [
          history_item("om_socket_owner", @user, "hello"),
          history_item("om_socket_missed", @user, "are you there?"),
          history_item("om_socket_other_missed", "ou_someone_else", "hi")
        ]
      })

      handed =
        SalixIM.LarkSocket.CatchUp.run(connect, 0, &SalixIM.LarkInbound.handle_socket_event/2)

      assert handed == 3
      assert [_once] = router_inputs(ctx.socket_ctx, "om_socket_owner")
      assert [missed] = router_inputs(ctx.socket_ctx, "om_socket_missed")
      assert missed["agent_input"][:trusted_origin]["source_text"] == "are you there?"
      assert router_inputs(ctx.socket_ctx, "om_socket_other_missed") == []

      # A chat silent for weeks is read back like any other, and so is a group
      # the bot is in that has had no message for it yet.
      SalixIM.ProviderObservations.upsert_lark_chat(connect, %{
        "chat_id" => "oc_silent",
        "chat_type" => "p2p",
        "last_message_at" => 0
      })

      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{
        "oc_silent" => [history_item("om_silent", @user, "back after a month")],
        "oc_group" => [history_item("om_new_group", @user, "hi all")]
      })

      test = SystemsRuntime.Proc.self()

      SalixIM.LarkSocket.CatchUp.run(connect, 0, fn _connect, envelope ->
        SystemsRuntime.Proc.send(
          test,
          {:handed, envelope["event"]["message"]["chat_id"],
           envelope["event"]["message"]["message_id"]}
        )

        {:ok, %{}}
      end)

      assert_received {:handed, "oc_silent", "om_silent"}
      assert_received {:handed, "oc_group", "om_new_group"}

      # A webhook connect takes no event as if it came on a long connection.
      assert {:error, :invalid_envelope} =
               SalixIM.LarkInbound.handle_socket_event(ctx.connect, mine)
    end

    test "a tap on the bot's menu reaches the Router once, from its owner only", ctx do
      previous = SystemsRuntime.get_env(:salix_im, :control_command_execution)
      SystemsRuntime.put_env(:salix_im, :control_command_execution, :sync)
      on_exit(fn -> restore(:salix_im, :control_command_execution, previous) end)

      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(
          ctx.socket["group_id"],
          ctx.socket["connect_id"],
          "lark"
        )

      tap = fn event_id, key, open_id ->
        %{
          "schema" => "2.0",
          "header" => %{
            "event_id" => event_id,
            "event_type" => "application.bot.menu_v6",
            "tenant_key" => "tenant_key_1"
          },
          "event" => %{
            "operator" => %{
              "operator_name" => "Alice",
              "operator_id" => %{"open_id" => open_id, "union_id" => "on_alice"}
            },
            "event_key" => key,
            "timestamp" => 1_700_000_000
          }
        }
      end

      assert {:ok, %{"ok" => true, "status" => "queued"}} =
               SalixIM.LarkInbound.handle_socket_event(
                 connect,
                 tap.("evt_gpt", "newgpttask", @user)
               )

      assert [task] = router_inputs(ctx.socket_ctx, "menu:evt_gpt")
      request = task["agent_input"][:trusted_origin]["source_text"]
      assert request =~ "Codex task"
      assert request =~ ~s(user_id "#{@user}")

      # Lark sends an event again: it reaches the Router once.
      assert {:ok, %{"status" => "duplicate"}} =
               SalixIM.LarkInbound.handle_socket_event(
                 connect,
                 tap.("evt_gpt", "newgpttask", @user)
               )

      assert [_once] = router_inputs(ctx.socket_ctx, "menu:evt_gpt")

      assert {:ok, %{"status" => "queued"}} =
               SalixIM.LarkInbound.handle_socket_event(
                 connect,
                 tap.("evt_claude", "newclaudetask: 修一下 CI", @user)
               )

      assert [claude] = router_inputs(ctx.socket_ctx, "menu:evt_claude")

      assert claude["agent_input"][:trusted_origin]["source_text"] =~
               "Create a task using a Claude worker and send the task link to #{@user} via direct message. Task content: 修一下 CI"

      # Any key an admin gives an item reaches the Router.
      assert {:ok, %{"status" => "queued"}} =
               SalixIM.LarkInbound.handle_socket_event(
                 connect,
                 tap.("evt_own", "weekly_report", @user)
               )

      assert [own] = router_inputs(ctx.socket_ctx, "menu:evt_own")
      assert own["agent_input"][:trusted_origin]["source_text"] =~ ~s("weekly_report")

      # One person's bot takes nobody else's tap.
      assert {:ok, %{"ok" => true}} =
               SalixIM.LarkInbound.handle_socket_event(
                 connect,
                 tap.("evt_other", "newgpttask", "ou_someone_else")
               )

      assert router_inputs(ctx.socket_ctx, "menu:evt_other") == []

      # A control command is answered in private: the tap names no chat.
      drain()

      assert {:ok, %{"status" => "command"}} =
               SalixIM.LarkInbound.handle_socket_event(connect, tap.("evt_help", "help", @user))

      assert_received {:lark_api, "POST", ["im", "v1", "messages"],
                       %{"receive_id" => @user, "msg_type" => "text", "content" => content},
                       %{"receive_id_type" => "open_id"}}

      assert content =~ "status"
      assert router_inputs(ctx.socket_ctx, "menu:evt_help") == []

      assert {:ok, %{"status" => "duplicate"}} =
               SalixIM.LarkInbound.handle_socket_event(connect, tap.("evt_help", "help", @user))

      refute_received {:lark_api, "POST", ["im", "v1", "messages"], _body, _params}

      # A tap that names no person is refused.
      assert {:error, :invalid_envelope} =
               SalixIM.LarkInbound.handle_socket_event(connect, tap.("evt_nobody", "help", ""))

      refute_received {:lark_api, "POST", ["im", "v1", "messages"], _body, _params}
    end

    test "the bot added to a group asks the Router for one optional welcome there", ctx do
      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(
          ctx.socket["group_id"],
          ctx.socket["connect_id"],
          "lark"
        )

      added = fn event_id, open_id ->
        %{
          "schema" => "2.0",
          "header" => %{
            "event_type" => "im.chat.member.bot.added_v1",
            "event_id" => event_id,
            "tenant_key" => "t_1"
          },
          "event" => %{
            "chat_id" => "oc_new_team",
            "operator_id" => %{"open_id" => open_id},
            "name" => "New team",
            "external" => false
          }
        }
      end

      assert {:ok, %{"ok" => true, "status" => "queued"}} =
               SalixIM.LarkInbound.handle_socket_event(connect, added.("evt_add", @user))

      assert [input] = router_inputs(ctx.socket_ctx, "channel_joined:oc_new_team:evt_add")
      origin = input["agent_input"][:trusted_origin]

      assert %{"chat_id" => "oc_new_team", "event_type" => "im.chat.member.bot.added_v1"} =
               origin["provider_context"]

      # Lark delivers it again: the Router still has one input.
      assert {:ok, _answer} =
               SalixIM.LarkInbound.handle_socket_event(connect, added.("evt_add", @user))

      assert [_once] = router_inputs(ctx.socket_ctx, "channel_joined:oc_new_team:evt_add")

      # One person's bot added by someone else stays silent.
      assert {:ok, %{"ok" => true}} =
               SalixIM.LarkInbound.handle_socket_event(
                 connect,
                 added.("evt_other", "ou_someone_else")
               )

      assert router_inputs(ctx.socket_ctx, "channel_joined:oc_new_team:evt_other") == []
    end

    test "a message the catch-up failed to hand over is tried again", ctx do
      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(
          ctx.socket["group_id"],
          ctx.socket["connect_id"],
          "lark"
        )

      # A group the bot is in, as the catch-up lists it.
      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{
        @group => [
          history_item("om_retry_ok", @user, "first"),
          history_item("om_retry_failed", @user, "second")
        ]
      })

      test = SystemsRuntime.Proc.self()
      {:ok, attempts} = Agent.start_link(fn -> %{} end)

      # The Router is unavailable for one message the first two times.
      handler = fn _connect, envelope ->
        id = envelope["event"]["message"]["message_id"]

        n =
          Agent.get_and_update(
            attempts,
            &{Map.get(&1, id, 0) + 1, Map.update(&1, id, 1, fn n -> n + 1 end)}
          )

        SystemsRuntime.Proc.send(test, {:handed, id, n})
        if id == "om_retry_failed" and n <= 2, do: {:error, :router_unavailable}, else: {:ok, %{}}
      end

      sleep = fn ms -> SystemsRuntime.Proc.send(test, {:slept, ms}) end

      assert SalixIM.LarkSocket.CatchUp.run(connect, 0, handler, sleep: sleep) == 2
      assert_received {:handed, "om_retry_ok", 1}
      assert_received {:handed, "om_retry_failed", 1}
      assert_received {:slept, _first}
      assert_received {:handed, "om_retry_failed", 2}
      assert_received {:slept, _second}
      assert_received {:handed, "om_retry_failed", 3}
      # What was handed over is not handed again, and the tries end.
      refute_received {:handed, "om_retry_ok", 2}
      refute_received {:slept, _third}
    end

    test "the socket runtime finds socket connects through their index, not by reading every connect",
         ctx do
      socket_id = ctx.socket["connect_id"]
      listed = fn -> ProviderConnects.list_socket_connects() end

      assert {:ok, connects} = listed.()
      assert socket_id in Enum.map(connects, & &1["connect_id"])
      refute ctx.connect["connect_id"] in Enum.map(connects, & &1["connect_id"])

      # A connect record nobody can read: reading every connect fails on it,
      # and the list does not read it.
      unreadable = Keys.ctl_im_connect(ctx.group_id, "imc_unreadable")
      {:ok, _} = S3.put(unreadable, "not json")

      assert {:ok, connects} = listed.()
      assert socket_id in Enum.map(connects, & &1["connect_id"])

      assert {:error, {:connect_record_unavailable, ^unreadable, _}} =
               ProviderConnects.index_socket_connects()

      # A socket connect stored before the index is found once the runtime
      # indexed the connects when it started.
      S3.delete(Keys.ctl_im_socket_connect(socket_id))
      assert {:ok, connects} = listed.()
      refute socket_id in Enum.map(connects, & &1["connect_id"])

      S3.delete(unreadable)
      assert :ok = ProviderConnects.index_socket_connects()
      assert {:ok, connects} = listed.()
      assert socket_id in Enum.map(connects, & &1["connect_id"])

      # A connect that is deleted leaves the index.
      assert :ok =
               ProviderConnects.delete_im_connect(ctx.tenant, ctx.socket["group_id"], socket_id)

      assert {:ok, connects} = listed.()
      refute socket_id in Enum.map(connects, & &1["connect_id"])
      assert {:error, :not_found} = CasRecord.get(Keys.ctl_im_socket_connect(socket_id))
    end

    test "an app the platform refuses for want of a scope names the scope, and a scan that updates the app clears it",
         ctx do
      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(
          ctx.socket["group_id"],
          ctx.socket["connect_id"],
          "lark"
        )

      SystemsRuntime.put_env(:salix_im, :lark_test_missing_scope, true)
      SalixIM.LarkSocket.CatchUp.run(connect, 0, fn _connect, _envelope -> {:ok, %{}} end)

      assert {:ok, [listed]} =
               ProviderConnects.list_group_im_connects(ctx.socket["group_id"], "lark")

      assert listed["missing_scopes"] == ["im:chat:readonly"]

      # A new scan of the same app (`clientID`) answers that app: the connect
      # is the same one, with the scopes the scan gave and a new secret.
      SystemsRuntime.put_env(:salix_im, :lark_registration_base_urls, %{
        "lark" => BanditServer.serve_plug!(__MODULE__.Registration, ctx.socket_ctx.app_id)
      })

      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_registration_base_urls) end)

      assert {:ok, updated} =
               ProviderConnects.finish_lark_registration(
                 ctx.tenant,
                 ctx.socket["group_id"],
                 "lark",
                 "device-code",
                 owner: true
               )

      assert updated["connect_id"] == ctx.socket["connect_id"]
      assert updated["missing_scopes"] == []

      assert {:ok, %{"app_secret" => "rotated-secret"}} =
               CasRecord.get(
                 Keys.ctl_im_connect(ctx.socket["group_id"], ctx.socket["connect_id"])
               )
    end
  end

  describe "lark.send_message" do
    test "a send answers in the chat of the source, under the source message", ctx do
      origin = origin(ctx, @group, "om_ask")

      assert {:ok, %{"chat_id" => @group, "message" => %{"message_id" => "om_sent" <> _}}} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"text" => "**Done.**", "reply_to" => "om_ask"},
                 origin
               )

      # The source message is known to be of its chat: no read comes first.
      # A reply in a group goes into the thread of the message.
      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_ask", "reply"],
                       %{"msg_type" => "post", "reply_in_thread" => true}, _params}

      refute_received {:lark_api, "GET", ["im", "v1", "messages", _id], _body, _params}

      # Without reply_to the message goes to the chat itself.
      assert {:ok, _sent} = call(ctx, "lark.send_message", %{"text" => "Next."}, origin)

      assert_received {:lark_api, "POST", ["im", "v1", "messages"], %{"receive_id" => @group},
                       %{"receive_id_type" => "chat_id"}}
    end

    test "a send returns the message without its stored body", ctx do
      # Lark stores a post as a plain text copy and the Markdown source; the
      # pair read like the message shown twice and the model went to plain text.
      assert {:ok, %{"message" => message}} =
               call(ctx, "lark.send_message", %{"chat_id" => @group, "text" => "**Done.**"})

      assert %{"message_id" => "om_sent" <> _, "msg_type" => "post"} = message
      refute Map.has_key?(message, "body")
    end

    test "structured_mentions is refused and nothing is sent", ctx do
      # The name of a source message's mention list is not the send's: the
      # list was ignored and the people it named were not mentioned.
      assert {:error, "structured_mentions is not a send parameter" <> _} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "text" => "Please look.",
                 "structured_mentions" => [%{"id" => "ou_alice", "name" => "Alice"}]
               })

      refute_received {:lark_api, "POST", _path, _body, _params}
    end

    test "a reply cannot leave the chat the send names", ctx do
      assert {:error, "reply_to is not a message of this chat"} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "text" => "secret",
                 "reply_to" => "om_elsewhere"
               })

      refute_received {:lark_api, "POST", _path, _body, _params}

      assert {:error, "chat_id is required outside a Lark source"} =
               call(ctx, "lark.send_message", %{"text" => "hello"})
    end

    test "a file of the workspace goes out after the text", ctx do
      assert {:ok, %{"message" => %{}, "file_message" => %{"msg_type" => "file"}}} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "text" => "The report.",
                 "path" => "/artifacts/report.pdf"
               })

      assert_received {:lark_api, "POST", ["im", "v1", "files"], _upload, _params}

      assert {:error, "text or path is required"} =
               call(ctx, "lark.send_message", %{"chat_id" => @group, "text" => " "})
    end

    test "only the bot's own message of the named chat can be edited", ctx do
      assert {:ok, _updated} =
               call(ctx, "lark.update_message", %{
                 "chat_id" => @group,
                 "message_id" => "om_bot",
                 "text" => "Corrected."
               })

      assert {:error, "Lark message is not authored by this bot"} =
               call(ctx, "lark.update_message", %{
                 "chat_id" => @group,
                 "message_id" => "om_person",
                 "text" => "Corrected."
               })

      assert {:error, "message_id is not a message of this chat"} =
               call(ctx, "lark.update_message", %{
                 "chat_id" => "oc_other",
                 "message_id" => "om_bot",
                 "text" => "Corrected."
               })
    end
  end

  test "a call that binds the acting person apart sends by default to its reply sources' chat, never the person's",
       ctx do
    person = origin(ctx, "oc_person_chat", "om_person")
    reply = origin(ctx, @group, "om_reply")
    drain()

    for acting <- [person, nil] do
      assert {:ok, %{"chat_id" => @group}} = bound_call(ctx, %{"text" => "Done."}, acting, reply)
    end

    drain()

    assert {:error, "chat_id is required outside a Lark source"} =
             bound_call(ctx, %{"text" => "Done."}, person, nil)

    refute_received {:lark_api, "POST", _path, _body, _params}
  end

  test "two people in one Lark thread are one default destination; another thread is none",
       ctx do
    # An origin as the Lark ingress seals it: the sender is part of it.
    sealed = fn message_id, sender, thread ->
      %{
        "provider" => "lark",
        "source_actor_type" => "provider_user",
        "provider_context" => %{
          "connect_id" => ctx.connect["connect_id"],
          "chat_id" => @group,
          "chat_type" => "group",
          "message_id" => message_id,
          "message_thread_id" => thread,
          "message_root_id" => "om_root",
          "sender_open_id" => sender,
          "event_type" => "lark.message"
        }
      }
    end

    reply_origin = fn origins ->
      %{trusted_origins: origins}
      |> SalixAgent.SessionToolExecution.bind_requester([], nil)
      |> Map.fetch!(:reply_origin)
    end

    same = reply_origin.([sealed.("om_1", "ou_ann", "omt_1"), sealed.("om_2", "ou_bob", "omt_1")])
    assert same["provider_context"]["message_id"] == "om_2"
    drain()
    assert {:ok, %{"chat_id" => @group}} = bound_call(ctx, %{"text" => "Done."}, nil, same)

    other =
      reply_origin.([sealed.("om_1", "ou_ann", "omt_1"), sealed.("om_3", "ou_ann", "omt_2")])

    assert other == nil

    drain()

    assert {:error, "chat_id is required outside a Lark source"} =
             bound_call(ctx, %{"text" => "Done."}, nil, nil)

    refute_received {:lark_api, "POST", _path, _body, _params}

    # A reply sealed with its root only (no thread_id): the root is the thread.
    rooted = fn message_id, sender, root ->
      origin = sealed.(message_id, sender, nil)

      context =
        origin["provider_context"]
        |> Map.delete("message_thread_id")
        |> Map.put("root_message_id", root)

      Map.put(origin, "provider_context", context)
    end

    one_root =
      reply_origin.([rooted.("om_4", "ou_ann", "om_x"), rooted.("om_5", "ou_bob", "om_x")])

    assert one_root["provider_context"]["message_id"] == "om_5"
    assert {:ok, %{"chat_id" => @group}} = bound_call(ctx, %{"text" => "Done."}, nil, one_root)

    two_roots =
      reply_origin.([rooted.("om_4", "ou_ann", "om_x"), rooted.("om_6", "ou_ann", "om_y")])

    assert two_roots == nil
  end

  describe "lark.forward_message" do
    test "a forward copies the message on Lark's side to the chat or person it names", ctx do
      assert {:ok, %{"chat_id" => @private, "message" => %{"message_id" => "om_sent" <> _}}} =
               Provider.call_api(ctx.router_id, "lark", "lark.forward_message", %{
                 "connect_id" => ctx.connect["connect_id"],
                 "tool_call_id" => "call-forward",
                 "params" => %{"message_id" => "om_installer", "chat_id" => @private},
                 "tool_context" => %{
                   "acting" =>
                     SalixStore.ActingPerson.encode({:person, origin(ctx, @group, "om_ask"), nil})
                 }
               })

      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_installer", "forward"],
                       %{"receive_id" => @private},
                       %{"receive_id_type" => "chat_id", "uuid" => "bft_" <> _}}

      # Nothing is read or uploaded: the bytes never pass through here.
      refute_received {:lark_api, _method, ["im", "v1", "messages", _id, "resources" | _], _b, _p}
      refute_received {:lark_api, "POST", ["im", "v1", "files"], _body, _params}

      assert {:ok, %{"user_id" => @user, "chat_id" => "oc_direct"}} =
               call(ctx, "lark.forward_message", %{
                 "message_id" => "om_installer",
                 "user_id" => @user
               })

      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_installer", "forward"],
                       %{"receive_id" => @user}, %{"receive_id_type" => "open_id"}}
    end

    test "a forward names its message and its target", ctx do
      origin = origin(ctx, @group, "om_ask")

      # The chat of the source is not a default target.
      assert {:error, "chat_id or user_id is required"} =
               call(ctx, "lark.forward_message", %{"message_id" => "om_installer"}, origin)

      assert {:error, "message_id is required"} =
               call(ctx, "lark.forward_message", %{"chat_id" => @group})

      assert {:error, "pass chat_id or user_id, not both"} =
               call(ctx, "lark.forward_message", %{
                 "message_id" => "om_installer",
                 "chat_id" => @group,
                 "user_id" => @user
               })

      refute_received {:lark_api, "POST", _path, _body, _params}
    end
  end

  describe "a question card" do
    defp question_press(card_id, value, form, open_id) do
      %{
        "schema" => "2.0",
        "header" => %{
          "event_id" => "evt_press_" <> open_id,
          "event_type" => "card.action.trigger",
          "token" => @token,
          "tenant_key" => "tenant_key_1"
        },
        "event" => %{
          "operator" => %{"open_id" => open_id},
          "action" => %{"tag" => "button", "value" => value, "form_value" => form},
          "context" => %{"open_message_id" => card_id, "open_chat_id" => @group}
        }
      }
    end

    test "the first answer is the presser's message to the Router, and the card says so", ctx do
      assert {:ok, %{"message" => %{"message_id" => card_id}}} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "text" => "Which line should the station take?",
                 "question" => %{
                   "type" => "options",
                   "options" => [
                     %{"label" => "Upgrade now", "recommended" => true},
                     %{"label" => "Wait for Electron", "detail" => "Keeps one Node version"}
                   ]
                 }
               })

      assert_received {:lark_api, "POST", ["im", "v1", "messages"],
                       %{"msg_type" => "interactive", "content" => content}, _params}

      %{"body" => %{"elements" => elements}} = Jason.decode!(content)
      %{"elements" => [select, send]} = Enum.find(elements, &(&1["tag"] == "form"))

      # The recommended option is shown last and chosen already.
      assert Enum.map(select["options"], & &1["text"]["content"]) ==
               ["Wait for Electron", "Upgrade now"]

      assert select["initial_option"] == "1"
      [%{"value" => value}] = send["behaviors"]

      # Nothing chosen: only the presser is told, and nothing is said.
      assert {:ok, %{"toast" => %{"type" => "warning"}} = empty} =
               deliver(ctx, question_press(card_id, value, %{}, @user))

      refute Map.has_key?(empty, "card")
      assert router_inputs(ctx, card_id) == []

      assert {:ok, %{"card" => %{"data" => answered}, "toast" => %{"type" => "success"}}} =
               deliver(
                 ctx,
                 question_press(card_id, value, %{"bft_question_choice" => "1"}, @user)
               )

      assert Jason.encode!(answered) =~ "<at id=#{@user}></at> answered: Upgrade now"
      refute Jason.encode!(answered) =~ "select_static"

      assert [message] = router_inputs(ctx, card_id)
      origin = message["agent_input"][:trusted_origin]
      assert origin["source_text"] == "Upgrade now"
      assert origin["provider_context"]["sender_open_id"] == @user
      assert origin["provider_context"]["chat_id"] == @group

      # A later press is told the card was answered, and says nothing.
      assert {:ok, %{"toast" => %{"type" => "info"}}} =
               deliver(
                 ctx,
                 question_press(card_id, value, %{"bft_question_choice" => "0"}, "ou_bob")
               )

      assert [_one] = router_inputs(ctx, card_id)
    end

    test "a card waits for its decider, whose reply closes that card only", ctx do
      card = fn params, origin ->
        assert {:ok, %{"message" => %{"message_id" => id}}} =
                 call(
                   ctx,
                   "lark.send_message",
                   Map.merge(%{"chat_id" => @group, "text" => "Ship it?"}, params),
                   origin
                 )

        assert_received {:lark_api, "POST", ["im", "v1", "messages"], %{"content" => content},
                         _params}

        %{"body" => %{"elements" => elements}} = Jason.decode!(content)
        form = Enum.find(elements, &(&1["tag"] == "form"))
        [%{"value" => value}] = List.last(form["elements"])["behaviors"]
        {id, elements, value}
      end

      # A named decider is mentioned on the card.
      {alice_card, elements, alice_value} =
        card.(%{"question" => %{"type" => "text", "assignee" => @user}}, nil)

      assert Enum.any?(
               elements,
               &(is_binary(&1["content"]) and
                   &1["content"] =~ "Waiting for <at id=#{@user}></at> to decide")
             )

      # Without one, the sender of the message the call answers decides.
      asker =
        ctx
        |> origin(@group, "om_ask")
        |> put_in(["provider_context", "sender_open_id"], "ou_carol")

      {carol_card, elements, _value} = card.(%{"question" => %{"type" => "text"}}, asker)

      assert Enum.any?(
               elements,
               &(is_binary(&1["content"]) and &1["content"] =~ "<at id=ou_carol></at>")
             )

      {alice_second, _elements, _value} =
        card.(%{"question" => %{"type" => "text", "assignee" => @user}}, nil)

      assert {:error, "question.assignee is not a Lark user ID"} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "text" => "Ship it?",
                 "question" => %{"type" => "text", "assignee" => "U123"}
               })

      drain()

      # Outside a thread, a group message answers a card only as a reply to it.
      reply = fn message_id, sender, parent ->
        message_id
        |> message_event(@group, "group", "@_user_1 Ship on Friday",
          mentions: [bot_mention()],
          sender: %{"sender_id" => %{"open_id" => sender}, "sender_type" => "user"}
        )
        |> put_in(["event", "message", "create_time"], "1791900009000")
        |> put_in(["event", "message", "parent_id"], parent)
      end

      patches = fn ->
        {:messages, messages} = SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :messages)

        for {:lark_api, "PATCH", ["im", "v1", "messages", id], body, _params} <- messages,
            do: {id, body["content"]}
      end

      # Ingress reads whether a message answers an open card before the
      # delivery closes it: only the card's decider does.
      refute SalixIM.OpenQuestionCards.answers_open_card?(
               :lark,
               ctx.connect,
               reply.("om_reply_bob", "ou_bob", alice_second)
             )

      assert SalixIM.OpenQuestionCards.answers_open_card?(
               :lark,
               ctx.connect,
               reply.("om_reply_alice", @user, alice_second)
             )

      # Someone else's reply closes no card that waits for another person.
      assert {:ok, _} = deliver(ctx, reply.("om_reply_bob", "ou_bob", alice_second))
      # The decider's group message that replies to no card closes none.
      assert {:ok, _} = deliver(ctx, reply.("om_other_alice", @user, nil))
      # The decider's reply to the card closes that card.
      assert {:ok, _} = deliver(ctx, reply.("om_reply_alice", @user, alice_second))

      assert [{^alice_second, closed}] = wait_for(patches)
      assert closed =~ "<at id=#{@user}></at> answered: Ship on Friday"
      refute closed =~ "form"

      # The other cards stay open, read again from the store.
      assert :lark
             |> SalixIM.OpenQuestionCards.open(ctx.connect, @group, nil)
             |> Enum.map(& &1["id"]) == [alice_card, carol_card]

      # A later press of the closed card is told it was answered.
      assert {:ok, %{"toast" => %{"type" => "info"}}} =
               deliver(
                 ctx,
                 question_press(alice_second, alice_value, %{"bft_question_answer" => "x"}, @user)
               )

      assert router_inputs(ctx, alice_second) == []
    end

    test "a card whose request would pass the size limit is refused before it is sent", ctx do
      assert {:error, reason} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "text" => String.duplicate("\\", 7_000),
                 "question" => %{"type" => "text"}
               })

      assert reason =~ "interactive request is"
      refute_received {:lark_api, "POST", ["im", "v1", "messages"], _body, _params}
    end
  end

  describe "a private message to one person" do
    test "a send that names a person goes to that person", ctx do
      assert {:ok,
              %{
                "user_id" => @user,
                "user_id_type" => "open_id",
                "chat_id" => "oc_direct",
                "message" => %{"message_id" => "om_sent" <> _}
              }} = call(ctx, "lark.send_message", %{"user_id" => @user, "text" => "A word."})

      assert_received {:lark_api, "POST", ["im", "v1", "messages"], %{"receive_id" => @user},
                       %{"receive_id_type" => "open_id"}}

      # A person can be named by email: verified via directory and sent to resolved open_id.
      assert {:ok, %{"user_id" => @user, "user_id_type" => "open_id"}} =
               call(ctx, "lark.send_message", %{
                 "user_id" => "alice@acme.test",
                 "user_id_type" => "email",
                 "text" => "A word."
               })

      assert_received {:lark_api, "POST", ["im", "v1", "messages"], %{"receive_id" => @user},
                       %{"receive_id_type" => "open_id"}}

      # It does not fall back to the chat of the source.
      assert {:ok, %{"user_id" => @user}} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"user_id" => @user, "text" => "A word."},
                 origin(ctx, @group, "om_ask")
               )

      assert_received {:lark_api, "POST", ["im", "v1", "messages"], %{"receive_id" => @user},
                       %{"receive_id_type" => "open_id"}}
    end

    test "a send names a chat or a person, and a reply is of a chat", ctx do
      assert {:error, "pass chat_id or user_id, not both"} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "user_id" => @user,
                 "text" => "hello"
               })

      assert {:error, "reply_to is not allowed with user_id"} =
               call(ctx, "lark.send_message", %{
                 "user_id" => @user,
                 "reply_to" => "om_person",
                 "text" => "hello"
               })

      assert {:error, "user_id_type must be open_id, user_id, union_id or email"} =
               call(ctx, "lark.send_message", %{
                 "user_id" => @group,
                 "user_id_type" => "chat_id",
                 "text" => "hello"
               })

      refute_received {:lark_api, "POST", _path, _body, _params}
    end
  end

  describe "group management" do
    test "the router discovers and creates a private group with the requested people", ctx do
      assert {:ok, manual} = Provider.provider_manual("lark", ctx.router_id)
      names = Enum.map(manual["apis"], & &1["name"])
      assert "lark.create_chat" in names
      assert "lark.add_chat_members" in names

      params = %{"name" => "测试 拉群", "user_ids" => [@user, "ou_ben", "ou_shadow"]}

      assert {:ok, %{"chat_id" => "oc_created", "name" => "测试 拉群"}} =
               call(ctx, "lark.create_chat", params)

      assert_received {:lark_api, "POST", ["im", "v1", "chats"], body, query}
      assert query == %{"user_id_type" => "open_id"}

      assert body == %{
               "name" => "测试 拉群",
               "user_id_list" => [@user, "ou_ben", "ou_shadow"],
               "chat_mode" => "group",
               "chat_type" => "private"
             }
    end

    test "a replay of one tool call uses the same Lark creation key", ctx do
      args = %{
        "connect_id" => ctx.connect["connect_id"],
        "tool_call_id" => "create-request-1",
        "params" => %{"name" => "Launch", "user_ids" => [@user]}
      }

      assert {:ok, _} = Provider.call_api(ctx.router_id, "lark", "lark.create_chat", args)
      assert_received {:lark_api, "POST", ["im", "v1", "chats"], _, %{"uuid" => first}}
      assert is_binary(first) and byte_size(first) > 0

      assert {:ok, _} = Provider.call_api(ctx.router_id, "lark", "lark.create_chat", args)
      assert_received {:lark_api, "POST", ["im", "v1", "chats"], _, %{"uuid" => ^first}}

      assert {:ok, _} =
               Provider.call_api(ctx.router_id, "lark", "lark.create_chat", %{
                 args
                 | "tool_call_id" => "create-request-2"
               })

      assert_received {:lark_api, "POST", ["im", "v1", "chats"], _, %{"uuid" => second}}
      refute first == second
    end

    test "member addition names its group and preserves an unavailable-member error", ctx do
      assert {:ok, %{"invalid_id_list" => []}} =
               call(ctx, "lark.add_chat_members", %{
                 "chat_id" => "oc_created",
                 "user_ids" => ["ou_ben", "ou_ben"]
               })

      assert_received {:lark_api, "POST", ["im", "v1", "chats", "oc_created", "members"],
                       %{"id_list" => ["ou_ben"]},
                       %{"member_id_type" => "open_id", "succeed_type" => "2"}}

      assert {:error, reason} =
               call(ctx, "lark.add_chat_members", %{
                 "chat_id" => "oc_created",
                 "user_ids" => ["ou_denied"]
               })

      assert reason =~ "230006"
      assert reason =~ "availability range"
    end

    test "finds a public group the bot has not joined and joins it", ctx do
      assert {:ok, %{"chats" => [%{"chat_id" => "oc_public"} = chat], "total" => 1}} =
               call(ctx, "lark.search_chats", %{
                 "query" => "Launch",
                 "search_types" => ["public_not_joined"]
               })

      refute Map.has_key?(chat, "display_info")

      assert_received {:lark_api, "POST", ["im", "v2", "chats", "search"],
                       %{
                         "query" => "Launch",
                         "filter" => %{"search_types" => ["public_not_joined"]}
                       }, %{"page_size" => "50"}}

      assert {:ok, _} = call(ctx, "lark.join_chat", %{"chat_id" => "oc_public"})

      assert_received {:lark_api, "PATCH",
                       ["im", "v1", "chats", "oc_public", "members", "me_join"], _, _}
    end

    test "joining names its group and keeps a join verification refusal", ctx do
      assert {:error, _} = call(ctx, "lark.join_chat", %{})
      refute_received {:lark_api, "PATCH", _, _, _}

      assert {:error, reason} = call(ctx, "lark.join_chat", %{"chat_id" => "oc_verified"})
      assert reason =~ "232075"

      assert {:error, _} = call(ctx, "lark.search_chats", %{"search_types" => ["everything"]})
      refute_received {:lark_api, "POST", ["im", "v2", "chats", "search"], _, _}
    end

    test "invalid members and an omitted target do not send a mutation", ctx do
      for ids <- [[], ["Ben"], [%{"open_id" => @user}], List.duplicate(@user, 51)] do
        assert {:error, _} =
                 call(ctx, "lark.create_chat", %{"name" => "Launch", "user_ids" => ids})
      end

      assert {:error, _} = call(ctx, "lark.create_chat", %{"user_ids" => [@user]})

      assert {:error, _} =
               call(
                 ctx,
                 "lark.add_chat_members",
                 %{"user_ids" => [@user]},
                 origin(ctx, @group, "om_request")
               )

      refute_received {:lark_api, "POST", ["im", "v1", "chats"], _, _}
      refute_received {:lark_api, "POST", ["im", "v1", "chats", _, "members"], _, _}
    end

    test "workers cannot discover or dispatch group mutations", ctx do
      worker =
        SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(ctx.group_id), %{
          "tenant_id" => ctx.tenant,
          "group_id" => ctx.group_id,
          "name" => "Worker",
          "role" => "worker"
        })

      assert {:ok, manual} = Provider.provider_manual("lark", worker["agent_id"])
      names = Enum.map(manual["apis"], & &1["name"])

      for api <- ["lark.create_chat", "lark.add_chat_members"] do
        refute api in names

        assert {:error, "operation is not available to this agent role"} =
                 Provider.call_api(worker["agent_id"], "lark", api, %{
                   "connect_id" => ctx.connect["connect_id"],
                   "params" => %{"name" => "Launch", "chat_id" => @group, "user_ids" => [@user]}
                 })
      end

      refute_received {:lark_api, "POST", ["im", "v1", "chats"], _, _}
      refute_received {:lark_api, "POST", ["im", "v1", "chats", _, "members"], _, _}
    end
  end

  describe "chats, people and the directory" do
    test "the chat and the sender of a routed message are listed", ctx do
      assert {:ok, _queued} =
               deliver(ctx, message_event("om_seen", @private, "p2p", "hello"))

      # Group talk that is not for the bot adds nothing.
      assert {:ok, _ack} = deliver(ctx, message_event("om_talk", "oc_talk", "group", "lunch?"))

      connect_id = ctx.connect["connect_id"]

      assert {:ok, %{"chats" => [%{"chat_id" => @private, "chat_type" => "p2p"} = chat]}} =
               call(ctx, "lark.list_observed_chats", %{})

      assert chat["connect_id"] == connect_id

      assert {:ok, %{"users" => [%{"open_id" => @user, "user_id" => "alice"}]}} =
               call(ctx, "lark.list_observed_users", %{"query" => "ALICE"})

      assert {:ok, %{"users" => []}} =
               call(ctx, "lark.list_observed_users", %{"query" => "nobody"})

      assert {:ok,
              %{
                "users" => [%{"open_id" => @user, "source" => "observed"}],
                "directory" => %{"searched" => false}
              }} = call(ctx, "lark.lookup_users", %{"query" => "alice", "limit" => 1})

      # The lists are Lark's own: nothing went to the Feishu lists.
      assert {:ok, []} = SalixIM.ProviderObservations.list_feishu_chats(connect_id, "", 50)
      assert {:ok, []} = SalixIM.ProviderObservations.list_feishu_users(connect_id, "", 50)
    end

    test "the directory is read one page at a time", ctx do
      assert {:ok,
              %{
                "department_ids" => ["od_eng"],
                "user_ids" => [@user],
                "group_ids" => [],
                "has_more" => false,
                "guidance" => guidance
              }} = call(ctx, "lark.list_contact_scopes", %{})

      assert guidance =~ "lark.list_departments"

      assert_received {:lark_api, "GET", ["contact", "v3", "scopes"], _body,
                       %{
                         "user_id_type" => "open_id",
                         "department_id_type" => "open_department_id",
                         "page_size" => "100"
                       }}

      # Without a department the walk starts at the root.
      assert {:ok,
              %{
                "departments" => [%{"open_department_id" => "od_eng"}],
                "has_more" => true,
                "next_page_token" => "next-departments"
              }} = call(ctx, "lark.list_departments", %{})

      assert_received {:lark_api, "GET", ["contact", "v3", "departments", "0", "children"], _body,
                       %{"fetch_child" => "false", "page_size" => "50"}}

      assert {:ok, %{"users" => [%{"open_id" => @user, "name" => "Alice"}], "has_more" => false}} =
               call(ctx, "lark.list_department_users", %{
                 "department_id" => "od_eng",
                 "user_id_type" => "union_id"
               })

      assert_received {:lark_api, "GET", ["contact", "v3", "users", "find_by_department"], _body,
                       %{"department_id" => "od_eng", "user_id_type" => "union_id"}}

      assert {:error, "department_id is required"} =
               call(ctx, "lark.list_department_users", %{})
    end

    test "a name search reads the whole contact data range", ctx do
      assert {:ok,
              %{
                "users" => [%{"open_id" => @user, "name" => "Alice", "source" => "directory"}],
                "directory" => %{"searched" => true, "complete" => true, "people_read" => 3}
              } = result} = call(ctx, "lark.lookup_users", %{"query" => "alice"})

      # One match needs no confirmation.
      refute Map.has_key?(result, "confirm")

      # Sub-departments come in one walk, and each department's direct
      # members are read.
      assert_received {:lark_api, "GET", ["contact", "v3", "departments", "od_eng", "children"],
                       _body, %{"fetch_child" => "true"}}

      assert_received {:lark_api, "GET", ["contact", "v3", "users", "find_by_department"], _body,
                       %{"department_id" => "od_eng"}}

      assert {:ok, %{"users" => [], "directory" => %{"complete" => true, "note" => note}}} =
               call(ctx, "lark.lookup_users", %{"query" => "nobody"})

      assert note =~ "Nobody in the app's Contacts data range matches"

      assert {:ok, %{"users" => [_, _, _], "directory" => %{"complete" => true}}} =
               call(ctx, "lark.lookup_users", %{"query" => "ali"})

      # A search that stops at limit has not read the whole data range, before
      # a root department and before a sub-department alike, and the Agent
      # confirms the person.
      for limit <- [1, 2] do
        assert {:ok, %{"users" => users, "directory" => %{"complete" => false}, "confirm" => _}} =
                 call(ctx, "lark.lookup_users", %{"query" => "ali", "limit" => limit})

        assert length(users) == limit
      end
    end

    test "everyone in the Contacts data range comes in one call", ctx do
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_directory) end)
      list = &call(ctx, "lark.list_directory_users", &1)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        SalixIM.TestSupport.ContactDirectory.small()
      )

      assert {:ok,
              %{
                "complete" => true,
                "users" => users,
                "people_returned" => 5,
                "departments_read" => 4,
                "data_range" => %{
                  "root_departments" => 1,
                  "root_users" => 1,
                  "all_roots_reached" => true
                }
              } = result} = list.(%{})

      refute Map.has_key?(result, "continue_from")

      # Each person once, with every department they are in, and no phone
      # number or avatar.
      assert users == [
               %{"open_id" => "ou_ceo", "name" => "Chen", "departments" => []},
               %{
                 "open_id" => "ou_alice",
                 "name" => "Alice",
                 "en_name" => "Alice Wu",
                 "email" => "alice@acme.test",
                 "employee_no" => "E1",
                 "job_title" => "Engineer",
                 "departments" => ["Engineering", "Engineering / Backend"]
               },
               %{
                 "open_id" => "ou_bob",
                 "name" => "Bob",
                 "departments" => ["Engineering / Backend"]
               },
               %{"open_id" => "ou_carol", "name" => "Carol", "departments" => ["Design"]},
               %{"open_id" => "ou_dana", "name" => "Dana", "departments" => ["Design"]}
             ]
    end

    test "a range past one call's request budget goes on where it stopped", ctx do
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_directory) end)
      list = &call(ctx, "lark.list_directory_users", &1)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        SalixIM.TestSupport.ContactDirectory.wide(130)
      )

      assert {:ok, %{"complete" => false, "continue_from" => at, "requests" => 120} = first} =
               list.(%{})

      assert first["note"] =~ "continue_from"

      assert {:ok, %{"complete" => true, "departments_read_total" => 131} = last} =
               list.(%{"continue_from" => at})

      refute Map.has_key?(last, "continue_from")

      # Nobody is skipped, a call lists a person once, and the person in the
      # first and the last department is in both calls.
      ids = Enum.map(first["users"] ++ last["users"], & &1["open_id"])
      departments = for n <- 1..130, do: "od_" <> String.pad_leading(Integer.to_string(n), 3, "0")
      people = for "od_" <> n <- departments, do: "ou_" <> n
      assert Enum.sort(Enum.uniq(ids)) == Enum.sort(["ou_both" | people])
      assert length(ids) == length(people) + 2

      for %{"users" => users} <- [first, last],
          do: assert(Enum.uniq_by(users, & &1["open_id"]) == users)

      # The second call read no department the first one had read.
      for department <- ["0" | departments],
          do:
            assert_received(
              {:lark_api, "GET", ["contact", "v3", "users", "find_by_department"], _,
               %{"department_id" => ^department}}
            )

      refute_received {:lark_api, "GET", ["contact", "v3", "users", "find_by_department"], _, _}
    end

    test "a refused read is reported and the walk resumes at that department", ctx do
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_directory) end)
      list = &call(ctx, "lark.list_directory_users", &1)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        Map.put(SalixIM.TestSupport.ContactDirectory.small(), :failing, ["od_design"])
      )

      assert {:ok,
              %{"complete" => false, "error" => error, "continue_from" => at, "users" => users}} =
               list.(%{})

      assert error =~ "Access denied"
      assert Enum.map(users, & &1["open_id"]) == ~w(ou_ceo ou_alice ou_bob)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        SalixIM.TestSupport.ContactDirectory.small()
      )

      assert {:ok, %{"complete" => true, "users" => rest}} = list.(%{"continue_from" => at})
      assert Enum.map(rest, & &1["open_id"]) == ~w(ou_carol ou_dana)

      assert {:error, invalid} = list.(%{"continue_from" => "not-a-position"})
      assert invalid =~ "without continue_from"
    end

    test "a name search reads departments at once and answers in the data range's order", ctx do
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_directory) end)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        SalixIM.TestSupport.ContactDirectory.wide(130)
      )

      drain()

      # P001 to P009 match, in departments that different chunks read.
      assert {:ok,
              %{
                "users" => users,
                "directory" => %{
                  "complete" => false,
                  "departments_read" => 117,
                  "people_read" => 116
                }
              }} = call(ctx, "lark.lookup_users", %{"query" => "p00"})

      assert Enum.map(users, & &1["open_id"]) == for(n <- 1..9, do: "ou_00#{n}")

      # The request budget holds: 120 reads in all, of them the members of the
      # first 116 departments of the listing (the tenant root first).
      reads = contact_reads()
      assert length(reads) == 120

      members =
        for {["contact", "v3", "users", "find_by_department"], query} <- reads,
            do: query["department_id"]

      departments = for n <- 1..115, do: "od_" <> String.pad_leading(Integer.to_string(n), 3, "0")
      assert Enum.sort(members) == Enum.sort(["0" | departments])
    end

    test "a name search matches the stored directory first and walks it on a miss", ctx do
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_directory) end)
      small = SalixIM.TestSupport.ContactDirectory.small()
      SystemsRuntime.put_env(:salix_im, :lark_test_directory, small)

      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, ctx.connect["connect_id"])

      assert :ok = DirectorySnapshot.sync(connect)

      assert %{"complete" => true, "people" => people, "synced_at" => synced_at} =
               DirectorySnapshot.read(connect)

      assert Enum.map(people, & &1["open_id"]) == ~w(ou_ceo ou_alice ou_bob ou_carol ou_dana)

      assert %{
               "name" => "Alice",
               "email" => "alice@acme.test",
               "job_title" => "Engineer",
               "departments" => ["Engineering", "Engineering / Backend"]
             } = Enum.at(people, 1)

      drain()

      assert {:ok,
              %{
                "users" => [
                  %{
                    "open_id" => "ou_alice",
                    "source" => "directory",
                    "departments" => ["Engineering", "Engineering / Backend"]
                  }
                ],
                "directory" => %{"stored" => true, "synced_at" => ^synced_at, "complete" => true}
              }} = call(ctx, "lark.lookup_users", %{"query" => "alice"})

      assert contact_reads() == []

      # A person added after the sync is not stored: the search walks the
      # directory and finds them.
      erin = %{"open_id" => "ou_erin", "name" => "Erin", "department_ids" => ["od_design"]}

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        update_in(small, [:members, "od_design"], &(&1 ++ [erin]))
      )

      assert {:ok,
              %{
                "users" => [%{"open_id" => "ou_erin", "source" => "directory"}],
                "directory" => %{"complete" => true} = directory
              }} = call(ctx, "lark.lookup_users", %{"query" => "erin"})

      refute Map.has_key?(directory, "stored")
      assert contact_reads() != []
    end

    test "an unfinished sync keeps the last whole copy, one run at a time, and goes on later",
         ctx do
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_directory) end)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        SalixIM.TestSupport.ContactDirectory.small()
      )

      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, ctx.connect["connect_id"])

      assert :ok = DirectorySnapshot.sync(connect)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        SalixIM.TestSupport.ContactDirectory.wide(130)
      )

      # One call of 120 requests does not read the whole range.
      assert :incomplete = DirectorySnapshot.sync(connect, max_calls: 1)

      assert %{"complete" => false, "continue_from" => at, "people" => kept} =
               DirectorySnapshot.read(connect)

      assert is_binary(at)
      assert length(kept) == 5

      assert {:ok, %{"users" => [%{"open_id" => "ou_alice"}], "directory" => %{"stored" => true}}} =
               call(ctx, "lark.lookup_users", %{"query" => "alice"})

      # A run another node holds keeps this one from reading anything.
      key = Keys.ctl_im_lark_directory(connect["connect_id"])
      now = SystemsClock.system_time(:millisecond)
      {:ok, _} = CasRecord.update(key, &Map.put(&1, "sync_started_at", now))
      drain()

      assert :busy = DirectorySnapshot.sync(connect)
      assert contact_reads() == []

      # Once that claim is free, the next run goes on from where the first
      # stopped and replaces the copy.
      {:ok, _} = CasRecord.update(key, &Map.put(&1, "sync_started_at", nil))
      assert :ok = DirectorySnapshot.sync(connect)
      assert %{"complete" => true, "people" => people} = DirectorySnapshot.read(connect)
      ids = Enum.map(people, & &1["open_id"])
      assert length(ids) == 131
      assert Enum.uniq(ids) == ids
      refute "ou_alice" in ids

      # The person of the first and the last department, read in different
      # calls, is one entry with both departments.
      assert %{"departments" => ["Team od_001", "Team od_130"]} =
               Enum.find(people, &(&1["open_id"] == "ou_both"))
    end

    test "a new connect reads its directory in the background", ctx do
      previous = SystemsRuntime.get_env(:salix_im, :directory_sync)

      on_exit(fn ->
        restore(:salix_im, :directory_sync, previous)
        SystemsRuntime.delete_env(:salix_im, :lark_test_directory)
      end)

      SystemsRuntime.put_env(
        :salix_im,
        :lark_test_directory,
        SalixIM.TestSupport.ContactDirectory.small()
      )

      SystemsRuntime.put_env(:salix_im, :directory_sync, true)

      {:ok, other} =
        ProviderConnects.create_lark_im_connect(ctx.tenant, ctx.group_id, attrs("cli_directory"))

      for pid <- SystemsRuntime.TaskSupervisor.children(SalixIM.DirectorySyncTasks) do
        ref = SystemsRuntime.Proc.monitor(pid)

        receive do
          {:DOWN, ^ref, _, _, _} -> :ok
        end
      end

      assert %{"complete" => true, "people" => [_, _, _, _, _]} = DirectorySnapshot.read(other)
    end
  end

  describe "who a person is" do
    test "the app says a person's name, email and tenant", ctx do
      assert {:ok, connect} =
               SalixIM.ProviderConnects.get_active_connect_by_id(
                 ctx.group_id,
                 ctx.connect["connect_id"],
                 "lark"
               )

      assert SalixIM.Provider.Lark.account(connect, @user) == %{
               "name" => "Alice",
               "email" => "alice@acme.test",
               "workspace" => "Acme"
             }
    end

    test "what the app may not read stays out, and nothing fails", ctx do
      SystemsRuntime.put_env(:salix_im, :lark_test_missing_scope, true)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_missing_scope) end)

      assert {:ok, connect} =
               SalixIM.ProviderConnects.get_active_connect_by_id(
                 ctx.group_id,
                 ctx.connect["connect_id"],
                 "lark"
               )

      assert %{"name" => nil, "email" => nil, "workspace" => nil} =
               SalixIM.Provider.Lark.account(connect, "ou_nobody")
    end
  end

  describe "which account a person is on a connect" do
    defmodule Organizations do
      @moduledoc "The product's organization names."
      def organization_name(_tenant_id), do: "Acme Org"
    end

    setup do
      SystemsRuntime.put_env(:salix_im, :organizations, Organizations)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :organizations) end)
    end

    test "the connect's bot is named with the person and the tenant", ctx do
      assert SalixIM.ProviderAccounts.who(
               ctx.group_id,
               ctx.connect["connect_id"],
               "lark",
               @user
             ) == %{
               "name" => "Alice",
               "email" => "alice@acme.test",
               "workspace" => "Acme",
               "bot" => "Bridge"
             }
    end

    test "a tenant the app may not read gives the connect's organization", ctx do
      SystemsRuntime.put_env(:salix_im, :lark_test_missing_scope, true)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_missing_scope) end)

      assert %{"workspace" => "Acme Org", "bot" => "Bridge"} =
               SalixIM.ProviderAccounts.who(
                 ctx.group_id,
                 ctx.connect["connect_id"],
                 "lark",
                 @user
               )
    end

    test "a connect that cannot be read says nothing", ctx do
      assert SalixIM.ProviderAccounts.who(ctx.group_id, "con_gone", "lark", @user) == %{}
      assert SalixIM.ProviderAccounts.who(ctx.group_id, "con_gone", "telegram", @user) == %{}
    end
  end

  describe "message record" do
    defp drain_outbox do
      assert :idle = SalixIM.LarkMessageRecord.OutboxDrainer.drain_once()
      # The Lark record has its own outbox: nothing went to the Feishu mirror's.
      assert {:ok, []} = SalixStore.FeishuMirrorOutbox.claim(10, 1_000)
    end

    test "every delivered message is recorded and found by search", ctx do
      assert {:ok, _ack} =
               deliver(
                 ctx,
                 message_event("om_noon", @group, "group", "the deploy finished at noon")
               )

      # Lark can deliver a message again; the record keeps one row for it.
      assert {:ok, _ack} =
               deliver(
                 ctx,
                 message_event("om_noon", @group, "group", "the deploy finished at noon")
               )

      assert {:ok, _ack} =
               deliver(
                 ctx,
                 message_event("om_ask", @group, "group", "@_user_1 what was deployed?",
                   mentions: [bot_mention()]
                 )
               )

      assert {:ok, _sent} =
               call(ctx, "lark.send_message", %{"chat_id" => @group, "text" => "Release 42."})

      drain_outbox()
      rows = RecordStore.rows()
      assert Enum.all?(rows, &(&1["app_id"] == ctx.app_id and &1["chat_id"] == @group))

      assert rows |> Enum.map(&{&1["actor_kind"], &1["ingest_source"]}) |> Enum.sort() == [
               {"app", "send"},
               {"user", "webhook"},
               {"user", "webhook"}
             ]

      assert {:ok, %{"messages" => [%{"message_id" => "om_noon", "text" => text}]}} =
               call(ctx, "lark.search_messages", %{"query" => "deploy noon"})

      assert text == "the deploy finished at noon"

      # What the bot wrote is found as it wrote it.
      assert {:ok, %{"messages" => [%{"text" => "Release 42."}]}} =
               call(ctx, "lark.search_messages", %{"query" => "Release"})

      # A file the bot sent is a message of its own in the record.
      assert {:ok, %{"file_message" => %{"message_id" => file_message_id}}} =
               call(ctx, "lark.send_message", %{
                 "chat_id" => @group,
                 "text" => "The report.",
                 "path" => "/artifacts/report.pdf"
               })

      drain_outbox()

      assert {:ok, %{"messages" => [%{"message_id" => ^file_message_id}]}} =
               call(ctx, "lark.search_messages", %{"query" => "in:#{@group} has:file"})

      # A recalled message leaves the record.
      recall = %{
        "schema" => "2.0",
        "header" => %{"event_type" => "im.message.recalled_v1", "token" => @token},
        "event" => %{
          "message_id" => "om_noon",
          "chat_id" => @group,
          "recall_time" => Integer.to_string(SystemsClock.system_time(:millisecond) + 1_000)
        }
      }

      assert {:ok, %{"ok" => true}} = deliver(ctx, recall)
      drain_outbox()

      assert {:ok, %{"messages" => []}} =
               call(ctx, "lark.search_messages", %{"query" => "deploy noon"})
    end

    test "a callback fails when the record cannot keep the message", ctx do
      defmodule DownOutbox do
        def append(_row, _kind), do: {:error, :down}
      end

      SystemsRuntime.put_env(:salix_im, :lark_message_record_outbox, DownOutbox)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_message_record_outbox) end)

      # Lark delivers again after a failure; nothing reached the Router yet.
      assert {:error, :outbox_unavailable} =
               deliver(ctx, message_event("om_lost", @private, "p2p", "hello"))

      assert router_inputs(ctx, "om_lost") == []
    end

    test "search says so when the record is off", ctx do
      SystemsRuntime.delete_env(:salix_im, :lark_message_record_mod)

      assert {:error, "Lark search is unavailable (message index is not configured)"} =
               call(ctx, "lark.search_messages", %{"query" => "deploy"})
    end
  end

  defmodule SignedInMember do
    @moduledoc "One Lark person who signed in for the Group."
    @behaviour SalixIM.Ports.LarkUserAccounts

    @impl true
    def list(_group_id, _acting) do
      {:ok,
       [%{"alias" => "lark-ann", "open_id" => "ou_ann", "name" => "Ann", "status" => "active"}]}
    end

    @impl true
    def access_token(_agent_id, alias_name, _acting), do: {:ok, "u-" <> alias_name}
  end

  describe "an external chat Lark refuses to read" do
    alias SalixIM.LarkMessageRecord.BackfillRunner

    setup do
      SystemsRuntime.put_env(:salix_im, :lark_test_external_chat, true)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :lark_test_external_chat) end)
    end

    test "its history and threads come from the record, and say so", ctx do
      event =
        message_event("om_external", @group, "group", "the launch moved")
        |> put_in(["event", "message", "thread_id"], "omt_ext")

      assert {:ok, _ack} = deliver(ctx, event)
      drain_outbox()

      assert {:ok,
              %{
                "source" => "local_index",
                "note" => note,
                "has_more" => false,
                "messages" => [%{"message_id" => "om_external", "text" => "the launch moved"}]
              }} = call(ctx, "lark.get_chat_history", %{"chat_id" => @group})

      assert note =~ "another organization"
      assert note =~ "lark.list_accounts"

      assert {:ok, %{"source" => "local_index", "messages" => [%{"message_id" => "om_external"}]}} =
               call(ctx, "lark.get_thread_replies", %{"thread_id" => "omt_ext"})

      assert {:ok, %{"messages" => []}} =
               call(ctx, "lark.get_thread_replies", %{"thread_id" => "omt_other"})
    end

    test "a compact page from the record claims no edits or deletions", ctx do
      event =
        message_event("om_external", @group, "group", "the launch moved")
        |> put_in(["event", "message", "thread_id"], "omt_ext")

      assert {:ok, _ack} = deliver(ctx, event)
      drain_outbox()

      assert {:ok, %{"source" => "local_index", "messages" => [message]} = page} =
               call(ctx, "lark.get_thread_replies", %{"thread_id" => "omt_ext", "compact" => true})

      refute Map.has_key?(page, "note")
      assert message["message_id"] == "om_external"
      assert message["has_attachments"] == false

      for key <- ~w(update_time updated deleted text),
          do: refute(Map.has_key?(message, key), "#{key} must be left out")
    end

    test "a member's read that Lark refuses stays a refusal", ctx do
      previous = SystemsRuntime.get_env(:salix_im, :lark_user_accounts_mod)
      SystemsRuntime.put_env(:salix_im, :lark_user_accounts_mod, SignedInMember)
      on_exit(fn -> restore(:salix_im, :lark_user_accounts_mod, previous) end)

      assert {:error, reason} =
               call(ctx, "lark.get_chat_history", %{"chat_id" => @group, "account" => "lark-ann"})

      assert reason =~ "230027"
    end

    test "without a record the refusal stands", ctx do
      SystemsRuntime.delete_env(:salix_im, :lark_message_record_reader_mod)

      assert {:error, reason} = call(ctx, "lark.get_chat_history", %{"chat_id" => @group})
      assert reason =~ "230027"
    end

    test "the backfill sets it aside until the next listing, and search stays incomplete", ctx do
      assert {:ok, %{scan_complete: true}} = BackfillRunner.discover_once(nil)
      drain()

      assert {:ok, :idle} = BackfillRunner.run_once(pace_ms: 0)
      assert :empty = BackfillRunner.run_once(pace_ms: 0)

      assert {:ok, %{"incomplete" => %{"reason" => "not_synced"}}} =
               call(ctx, "lark.search_messages", %{"query" => "in:#{@group} launch"})

      # Once the app may read it, the next listing walks it.
      SystemsRuntime.put_env(:salix_im, :lark_test_external_chat, false)
      scope = %{"tenant_id" => ctx.connect["tenant_id"], "app_id" => ctx.app_id}

      assert :ok =
               SalixStore.LarkMirrorBackfillLedger.upsert_containers(scope, [
                 %{"container_type" => "chat", "container_id" => @group, "chat_id" => @group}
               ])

      assert {:ok, [%{"container_id" => @group}]} =
               SalixStore.LarkMirrorBackfillLedger.next_containers(scope, 1)
    end
  end

  describe "history in the record" do
    alias SalixIM.LarkMessageRecord.BackfillRunner
    alias SalixStore.LarkMirrorBackfillLedger

    defp history_message(message_id, text, thread_id) do
      %{
        "message_id" => message_id,
        "chat_id" => @group,
        "thread_id" => thread_id,
        "msg_type" => "text",
        "create_time" => "1700000000000",
        "sender" => %{"id" => @user, "sender_type" => "user"},
        "body" => %{"content" => Jason.encode!(%{"text" => text})}
      }
    end

    test "the history of the bot's chats is read in, and search says what is not yet", ctx do
      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{
        @group => [history_message("om_march", "the launch was in March", "omt_launch")],
        "omt_launch" => [history_message("om_reply", "the launch slipped a week", "omt_launch")]
      })

      # Nothing is walked yet: no hit does not mean nothing was said.
      assert {:ok, %{"messages" => [], "incomplete" => %{"reason" => "not_synced"}}} =
               call(ctx, "lark.search_messages", %{"query" => "launch"})

      # The connect is found, and its chat and the thread of it are walked as
      # the connect's own app.
      connect_id = ctx.connect["connect_id"]
      assert {:ok, %{scan_complete: true}} = BackfillRunner.discover_once(nil)
      drain()
      assert {:ok, :more} = BackfillRunner.run_once(pace_ms: 0)
      assert {:ok, :idle} = BackfillRunner.run_once(pace_ms: 0)
      assert :empty = BackfillRunner.run_once(pace_ms: 0)

      assert_received {:lark_api, "GET", ["im", "v1", "chats"], _body, _params}

      assert_received {:lark_api, "GET", ["im", "v1", "messages"], _body,
                       %{"container_id_type" => "chat", "container_id" => @group}}

      assert_received {:lark_api, "GET", ["im", "v1", "messages"], _body,
                       %{"container_id_type" => "thread", "container_id" => "omt_launch"}}

      rows = RecordStore.rows()
      assert Enum.map(rows, & &1["message_id"]) |> Enum.sort() == ~w(om_march om_reply)
      assert Enum.all?(rows, &(&1["app_id"] == ctx.app_id and &1["ingest_source"] == "backfill"))

      assert {:ok, page} = call(ctx, "lark.search_messages", %{"query" => "launch"})

      assert page["messages"] |> Enum.map(& &1["message_id"]) |> Enum.sort() ==
               ~w(om_march om_reply)

      refute Map.has_key?(page, "incomplete")

      # The walk kept its state in the Lark tables, under this connect.
      assert %{rows: [[^connect_id]]} =
               SalixStore.Repo.query!("SELECT connect_id FROM lark_mirror_backfill_connects")

      # Not in the Feishu ones. SalixStore.Repo is not in the sandbox: the
      # table holds the rows other suites of this process wrote, so only this
      # connect's app counts.
      assert %{rows: [[0]]} =
               SalixStore.Repo.query!(
                 "SELECT count(*) FROM feishu_mirror_containers WHERE tenant_id = $1 AND app_id = $2",
                 [ctx.tenant, ctx.app_id]
               )
    end

    test "search names the time before which a chat is not read in yet", ctx do
      scope = %{"tenant_id" => ctx.tenant, "app_id" => ctx.app_id}
      chat = %{"container_type" => "chat", "container_id" => @group, "chat_id" => @group}
      assert :ok = LarkMirrorBackfillLedger.upsert_containers(scope, [chat])

      # One page landed, down to 2023-11-14, and Lark has more below it.
      assert :ok =
               LarkMirrorBackfillLedger.commit_page(scope, chat, %{
                 "oldest_us" => 1_700_000_000_000_000,
                 "observed_us" => 1_791_900_000_000_000,
                 "page_token" => "older",
                 "exhausted" => false
               })

      assert {:ok, page} = call(ctx, "lark.search_messages", %{"query" => "in:#{@group} launch"})

      assert page["incomplete"] == %{
               "reason" => "not_synced",
               "older_than" => "1700000000000"
             }

      # A search of the part that is read in is whole.
      assert {:ok, recent} =
               call(ctx, "lark.search_messages", %{"query" => "launch after:2024-01-01"})

      refute Map.has_key?(recent, "incomplete")

      # Another chat of the app has no walk at all.
      assert {:ok, %{"incomplete" => %{"reason" => "not_synced"}}} =
               call(ctx, "lark.search_messages", %{"query" => "in:oc_other launch"})
    end
  end

  describe "a file of an earlier message" do
    defp file_message do
      %{
        "message_id" => "om_plan",
        "chat_id" => @group,
        "msg_type" => "file",
        "create_time" => "1700000000000",
        "sender" => %{"id" => @user, "sender_type" => "user"},
        "body" => %{
          "content" => Jason.encode!(%{"file_key" => "file_v2_plan", "file_name" => "plan.pdf"})
        }
      }
    end

    test "every read gives the file one reference, and the reference fetches it", ctx do
      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{
        @group => [file_message()],
        "omt_plan" => [file_message()]
      })

      assert {:ok, %{"messages" => [%{"attachments" => [attachment]}]}} =
               call(ctx, "lark.get_chat_history", %{"chat_id" => @group})

      assert %{"file_key" => "file_v2_plan", "resource_type" => "file", "resource_ref" => ref} =
               attachment

      assert String.starts_with?(ref, "lr1.")

      assert {:ok, %{"messages" => [%{"attachments" => [%{"resource_ref" => ^ref}]}]}} =
               call(ctx, "lark.get_thread_replies", %{"thread_id" => "omt_plan"})

      assert {:ok, %{"message" => %{"attachments" => [%{"resource_ref" => ^ref}]}}} =
               call(ctx, "lark.get_message", %{"message_id" => "om_plan"})

      assert {:ok, %{"files" => [%{"message_id" => "om_plan", "resource_ref" => ^ref}]}} =
               call(ctx, "lark.list_chat_files", %{"chat_id" => @group})

      # A hit of the record carries the same reference.
      assert {:ok, %{scan_complete: true}} =
               SalixIM.LarkMessageRecord.BackfillRunner.discover_once(nil)

      assert {:ok, :idle} = SalixIM.LarkMessageRecord.BackfillRunner.run_once(pace_ms: 0)

      assert {:ok, %{"messages" => [%{"attachments" => [%{"resource_ref" => ^ref}]}]}} =
               call(ctx, "lark.search_messages", %{"query" => "in:#{@group} has:file"})

      drain()

      assert {:ok, staged} = call(ctx, "lark.fetch_message_resource", %{"resource_ref" => ref})
      assert staged["file_name"] == "plan.pdf"
      assert staged["mime_type"] == "application/pdf"
      assert staged["size"] == byte_size("PLAN-BYTES")
      assert staged["resource_ref"] == ref
      assert String.starts_with?(staged["vfs_path"], "/lark/files/")

      assert {:ok, %{data: "PLAN-BYTES"}} =
               SalixIM.Ports.AgentWorkspace.read_upload(ctx.router_id, staged["vfs_path"])

      assert_received {:lark_api, "GET",
                       ["im", "v1", "messages", "om_plan", "resources", "file_v2_plan"], _body,
                       %{"type" => "file"}}

      # A caller without a reference still names the file by its three parts.
      assert {:ok, %{"vfs_path" => "/lark/files/" <> _, "resource_ref" => ^ref}} =
               call(ctx, "lark.fetch_message_resource", %{
                 "message_id" => "om_plan",
                 "file_key" => "file_v2_plan",
                 "resource_type" => "file"
               })
    end

    test "a reference one connect listed is refused by another before anything is read",
         ctx do
      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{@group => [file_message()]})

      assert {:ok, %{"files" => [%{"resource_ref" => ref}]}} =
               call(ctx, "lark.list_chat_files", %{"chat_id" => @group})

      # Another Lark app of the same tenant, with the same App Secret.
      {other_group, other_router} = RouterFixture.group_with_router(ctx.tenant)
      other_app = "cli_other#{SystemsRuntime.Proc.unique_integer([:positive])}"

      {:ok, other_connect} =
        ProviderConnects.create_lark_im_connect(ctx.tenant, other_group, attrs(other_app))

      other = %{router_id: other_router, connect: other_connect}
      drain()

      assert {:error, reason} =
               call(other, "lark.fetch_message_resource", %{"resource_ref" => ref})

      assert reason =~ "invalid Lark resource_ref"

      # A changed reference, and a reference of another kind, are refused too.
      for bad <- [ref <> "A", String.replace_prefix(ref, "lr1.", "fr2."), "om_plan"] do
        assert {:error, reason} =
                 call(ctx, "lark.fetch_message_resource", %{"resource_ref" => bad})

        assert reason =~ "invalid Lark resource_ref"
      end

      refute_received {:lark_api, "GET", ["im", "v1", "messages" | _rest], _body, _params}
    end
  end

  describe "a compact read" do
    # One message as Lark lists it, edited once, with a file.
    defp listed_message(id, opts \\ []) do
      %{
        "message_id" => id,
        "chat_id" => @group,
        "thread_id" => "omt_watch",
        "msg_type" => "file",
        "create_time" => "1700000000000",
        "update_time" => "1700000060000",
        "updated" => Keyword.get(opts, :updated, false),
        "deleted" => false,
        "sender" => %{"id" => @user, "id_type" => "open_id", "sender_type" => "user"},
        "body" => %{
          "content" => Jason.encode!(%{"file_key" => "file_v2_#{id}", "file_name" => "plan.pdf"})
        }
      }
    end

    test "gives message metadata only, at most 30 a page, the same on every read", ctx do
      messages = for n <- 1..40, do: listed_message("om_#{n}", updated: n == 1)
      SystemsRuntime.put_env(:salix_im, :lark_test_history, %{"omt_watch" => messages})

      params = %{"thread_id" => "omt_watch", "compact" => true, "page_size" => 50}
      assert {:ok, page} = call(ctx, "lark.get_thread_replies", params)
      assert {:ok, ^page} = call(ctx, "lark.get_thread_replies", params)

      assert_received {:lark_api, "GET", ["im", "v1", "messages"], _body, %{"page_size" => "30"}}

      assert Map.keys(page) |> Enum.sort() == ~w(has_more messages next_page_token)
      assert [first | _] = page["messages"]

      assert first == %{
               "message_id" => "om_1",
               "thread_id" => "omt_watch",
               "chat_id" => @group,
               "create_time" => "1700000000000",
               "update_time" => "1700000060000",
               "updated" => true,
               "deleted" => false,
               "message_type" => "file",
               "sender" => %{"id" => @user, "sender_type" => "user"},
               "has_attachments" => true
             }

      # The fake lists all 40; a page of 30 IDs as long as Lark's stays
      # under 12 KiB, so a Loop gets every page whole.
      assert byte_size(Jason.encode!(%{page | "messages" => Enum.take(page["messages"], 30)})) <
               12 * 1024

      assert {:ok, %{"message" => message}} =
               call(ctx, "lark.get_message", %{"message_id" => "om_2", "compact" => true})

      assert message["updated"] == false and not Map.has_key?(message, "text")

      assert {:ok, %{"message" => %{"text" => _}}} =
               call(ctx, "lark.get_message", %{"message_id" => "om_2", "compact" => false})

      assert {:error, "compact must be a boolean"} =
               call(ctx, "lark.get_chat_history", %{"chat_id" => @group, "compact" => "yes"})
    end
  end

  describe "a message the runtime sends by itself" do
    defp lark_uuid(api, target, operation_ref) do
      digest =
        :crypto.hash(:sha256, Enum.join([api, target, operation_ref], "\0"))
        |> Base.encode16(case: :lower)
        |> binary_part(0, 40)

      "bft_" <> digest
    end

    defp stored_connect(ctx) do
      {:ok, connect} =
        ProviderConnects.get_active_connect_by_id(ctx.group_id, ctx.connect["connect_id"], "lark")

      connect
    end

    test "a direct delivery names its chat, and the same operation has the same uuid", ctx do
      alias SalixIM.Ports.LarkDirectDelivery

      connect = stored_connect(ctx)
      reminder = "calendar-notify:occurrence-1"
      chat = %{"chat_id" => "oc_calendar", "chat_type" => "group"}
      nobody = %{"mode" => "none", "users" => []}

      assert {:ok, %{"chat_id" => "oc_calendar", "message" => %{"message_id" => _id}}} =
               LarkDirectDelivery.post_text(connect, chat, "Calendar reminder", nobody, reminder)

      uuid = lark_uuid("lark.send_message", "oc_calendar", reminder)

      assert_received {:lark_api, "POST", ["im", "v1", "messages"],
                       %{"receive_id" => "oc_calendar", "uuid" => ^uuid},
                       %{"receive_id_type" => "chat_id"}}

      # The delivery sent again is the same request to Lark.
      assert {:ok, _sent} =
               LarkDirectDelivery.post_text(connect, chat, "Calendar reminder", nobody, reminder)

      assert_received {:lark_api, "POST", ["im", "v1", "messages"], %{"uuid" => ^uuid}, _params}

      # With a root message the text answers it, in the thread of a group.
      joining = "meeting:mtg-1:joining"
      thread = %{"chat_id" => @group, "chat_type" => "group", "root_message_id" => "om_root"}

      assert {:ok, %{"message" => %{"thread_id" => "omt_om_root"}}} =
               LarkDirectDelivery.post_text(
                 connect,
                 thread,
                 "Joining meeting",
                 %{"mode" => "all"},
                 joining
               )

      reply_uuid = lark_uuid("lark.send_message", "om_root", joining)

      assert_received {:lark_api, "POST", ["im", "v1", "messages", "om_root", "reply"],
                       %{"reply_in_thread" => true, "uuid" => ^reply_uuid, "content" => content},
                       _params}

      assert content =~ ~s("user_id":"all")
      # The thread is one the bot answered in, as after any reply of the bot.
      assert SalixIM.LarkThreads.joined?(connect, @group, "omt_om_root")

      # A file of the workspace goes the same way, under its own uuid.
      assert {:ok, %{"file_message" => %{"msg_type" => "file"}}} =
               LarkDirectDelivery.post_file(
                 ctx.router_id,
                 connect,
                 chat,
                 "/artifacts/report.pdf",
                 nil,
                 "meeting:mtg-1:transcript"
               )

      file_uuid = lark_uuid("lark.send_message.file", "oc_calendar", "meeting:mtg-1:transcript")

      assert_received {:lark_api, "POST", ["im", "v1", "messages"],
                       %{"msg_type" => "file", "uuid" => ^file_uuid}, _params}
    end

    test "a direct delivery without its chat, its operation or valid mentions sends nothing",
         ctx do
      alias SalixIM.Ports.LarkDirectDelivery

      connect = stored_connect(ctx)
      chat = %{"chat_id" => @group}

      assert {:error, {:missing, :chat_id}} =
               LarkDirectDelivery.post_text(connect, %{}, "text", nil, "op-1")

      assert {:error, {:missing, :operation_ref}} =
               LarkDirectDelivery.post_text(connect, chat, "text", nil, " ")

      assert {:error, :invalid_lark_delivery_mentions} =
               LarkDirectDelivery.post_text(
                 connect,
                 chat,
                 "text",
                 %{"mode" => "users", "users" => []},
                 "op-1"
               )

      assert {:error, {:missing, :path}} =
               LarkDirectDelivery.post_file(ctx.router_id, connect, chat, "", nil, "op-1")

      refute_received {:lark_api, "POST", _path, _body, _params}
    end

    defp router_messages(ctx) do
      {:ok, conversation} = SalixIM.RouterConversationInput.ensure(ctx.group_id)

      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(
          ctx.group_id,
          conversation["conversation_id"],
          limit: 50
        )

      messages
    end

    test "a send of the Router shows in the Home conversation", ctx do
      assert {:ok, _sent} =
               call(
                 ctx,
                 "lark.send_message",
                 %{"chat_id" => @group, "text" => "The report is ready."}
               )

      platform = fn ->
        for %{"platform_message" => %{} = message} <- router_messages(ctx), do: message
      end

      assert [
               %{
                 "provider" => "lark",
                 "role" => "assistant",
                 "content" => [%{"type" => "text", "text" => "The report is ready."}]
               }
             ] = wait_for(platform)
    end
  end
end
