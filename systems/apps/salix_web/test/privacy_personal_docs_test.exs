defmodule Salix.PrivacyPersonalDocsTest do
  @moduledoc """
  A privacy chat's Worker reads the person's own Feishu or Lark documents
  with their read-only sign-in (`SalixIM.Provider`, `privacy_im.sign_in`):
  only in an internal private chat, only the read-only operations, only as
  the person the call acts for, and never with the app's identity. A local
  Plug stands in for the Feishu and Lark Open Platforms and their accounts
  service.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.OAuthCredentials
  alias SalixAgent.Tools.PrivacySignIn
  alias SalixIM.Provider
  alias SalixStore.{CasRecord, Ids, Keys, PrivacyCftBindings}
  alias SalixStore.OAuth.LarkDevice

  @chat "oc_private_alice"
  @tenant_token_path "/open-apis/auth/v3/tenant_access_token/internal"

  defmodule OpenApi do
    @moduledoc """
    The Open Platform: the device sign-in, user info, and the document reads.
    Every request is kept with its Authorization header.
    """
    use Agent
    import Plug.Conn

    def start_link(_ \\ []), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def requests, do: Agent.get(__MODULE__, &Enum.reverse/1)
    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, _raw, conn} = read_body(conn)
      auth = conn |> get_req_header("authorization") |> List.first()
      Agent.update(__MODULE__, &[%{path: conn.request_path, authorization: auth} | &1])

      {status, body} =
        case conn.request_path do
          "/oauth/v1/device_authorization" ->
            {200,
             %{
               "device_code" => "dc-1",
               "verification_uri_complete" => "https://accounts.example/verify?code=UC-1",
               "interval" => 5,
               "expires_in" => 240
             }}

          "/oauth/v3/token" ->
            open_id = SystemsRuntime.get_env(:salix_store, :privacy_device_open_id)

            {200,
             %{
               "access_token" => "at-" <> open_id,
               "refresh_token" => "rt-" <> open_id,
               "expires_in" => 7200,
               "scope" => Enum.join(LarkDevice.privacy_readonly_scopes("feishu"), " ")
             }}

          "/open-apis/authen/v1/user_info" ->
            "Bearer at-" <> open_id = auth
            {200, %{"code" => 0, "data" => %{"open_id" => open_id, "name" => open_id}}}

          "/open-apis/auth/v3/tenant_access_token/internal" ->
            {200, %{"code" => 0, "tenant_access_token" => "t-app", "expire" => 7200}}

          "/open-apis/docs_ai/v1/documents/DocxTok00001/fetch" ->
            {200, ok(%{"document" => %{"content" => "Plan"}})}

          "/open-apis/search/v2/doc_wiki/search" ->
            {200,
             ok(%{
               "res_units" => [
                 %{"title" => "Plan", "result_meta" => %{"token" => "DocxTok00001"}}
               ],
               "has_more" => false
             })}

          _other ->
            {200, %{"code" => 1_770_002, "msg" => "not found"}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end

    defp ok(data), do: %{"code" => 0, "msg" => "success", "data" => data}
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    start_supervised!(OpenApi)

    port = SalixIM.TestSupport.BanditServer.start_plug!(OpenApi)
    base = "http://127.0.0.1:#{port}"

    for {app, key, value} <- [
          {:salix_store, :lark_device_http_options, [plug: OpenApi]},
          {:salix_store, :privacy_device_open_id, nil},
          {:salix_im, :feishu_api_base_url, base <> "/open-apis"},
          {:salix_im, :lark_api_base_url, base <> "/open-apis"}
        ] do
      prev = SystemsRuntime.get_env(app, key)

      if is_nil(value),
        do: SystemsRuntime.delete_env(app, key),
        else: SystemsRuntime.put_env(app, key, value)

      on_exit(fn ->
        if is_nil(prev),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, prev)
      end)
    end

    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev_backend)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router",
        group_id: group_id
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "worker",
        group_id: group_id,
        purpose: SalixAgent.PrivacyCftPolicy.purpose()
      })

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router["agent_id"],
      "project_kind" => "privacy"
    })

    %{
      tenant_id: tenant_id,
      group_id: group_id,
      router_id: router["agent_id"],
      worker_id: worker["agent_id"]
    }
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    describe provider do
      setup ctx do
        provider = @provider
        suffix = SystemsRuntime.Proc.unique_integer([:positive])
        connect_id = "con_#{provider}_#{suffix}"

        {:ok, _connect} =
          CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), %{
            "provider" => provider,
            "tenant_id" => ctx.tenant_id,
            "group_id" => ctx.group_id,
            "connect_id" => connect_id,
            "app_id" => "cli_privacy_#{suffix}",
            "app_secret" => "privacy-secret",
            "status" => "connected",
            "created_at" => 1,
            "updated_at" => 1
          })

        ctx = Map.merge(ctx, %{provider: provider, connect_id: connect_id})
        chat!(ctx, "p2p", false)
        scope!(ctx, %{"chat_type" => "p2p", "external" => false})

        Map.merge(ctx, %{
          alice: person(ctx, "ou_alice"),
          bob: person(ctx, "ou_bob")
        })
      end

      test "a signed-in person's documents are read as them, never with an app token", ctx do
        sign_in!(ctx, ctx.alice)
        before = length(OpenApi.requests())

        assert {:ok, %{"content" => "Plan"}} =
                 read(ctx, ctx.alice, "fetch_doc", %{"doc" => "DocxTok00001"})

        # Whatever account the call names, it reads as the person.
        assert {:ok, %{"content" => "Plan"}} =
                 read(ctx, ctx.alice, "fetch_doc", %{"doc" => "DocxTok00001", "account" => "app"})

        assert {:ok, %{"documents" => [%{"title" => "Plan"}]}} =
                 read(ctx, ctx.alice, "search_docs", %{"query" => "Plan"})

        reads = Enum.drop(OpenApi.requests(), before)
        assert length(reads) == 3
        assert Enum.all?(reads, &(&1.authorization == "Bearer at-ou_alice")), inspect(reads)
        assert tenant_token_requests() == []
      end

      test "a person not signed in is told to sign in, and nobody reads as someone else", ctx do
        sign_in!(ctx, ctx.alice)
        alice_alias = PrivacyCftBindings.sign_in_alias(ctx.provider, ctx.connect_id, "ou_alice")
        before = length(OpenApi.requests())

        # Bob in his own private chat, naming Alice's sign-in or none.
        for params <- [%{}, %{"account" => alice_alias}, %{"account" => "ou_alice"}] do
          assert {:error, reason} =
                   read(ctx, ctx.bob, "fetch_doc", Map.put(params, "doc", "DocxTok00001"))

          assert reason =~ "privacy_im.sign_in"
          assert reason =~ "action start"
        end

        # A call that acts for nobody reads nothing either.
        assert {:error, reason} = read(ctx, nil, "search_docs", %{"query" => "Plan"})
        assert reason =~ "privacy_im.sign_in"

        # Alice through another connect is not the same person.
        elsewhere = person(%{ctx | connect_id: "con_elsewhere"}, "ou_alice")
        assert {:error, _} = read(ctx, elsewhere, "fetch_doc", %{"doc" => "DocxTok00001"})

        assert Enum.drop(OpenApi.requests(), before) == []
      end

      test "a revoked sign-in is not replaced by the app: the person signs in again", ctx do
        sign_in!(ctx, ctx.alice)
        before = length(OpenApi.requests())

        for {"ctl/oauth/connections/" <> _ = key, _value} <- SalixStore.S3.Fake.dump(),
            do: :ok = SalixStore.S3.delete(key)

        assert {:error, reason} = read(ctx, ctx.alice, "fetch_doc", %{"doc" => "DocxTok00001"})
        assert reason =~ "privacy_im.sign_in"
        assert Enum.drop(OpenApi.requests(), before) == []
      end

      test "a group chat, an external chat, or a scope without a chat type reads nothing", ctx do
        sign_in!(ctx, ctx.alice)
        before = length(OpenApi.requests())

        for {scope, chat} <- [
              {%{"chat_type" => "group", "external" => false}, {"group", false}},
              {%{"external" => false}, {"p2p", false}},
              {%{"chat_type" => nil, "external" => false}, {"p2p", false}},
              {%{"chat_type" => "p2p", "external" => true}, {"p2p", true}},
              {%{"chat_type" => "p2p"}, {"p2p", false}},
              # The scope says private, the chat's binding does not.
              {%{"chat_type" => "p2p", "external" => false}, {"group", false}},
              {%{"chat_type" => "p2p", "external" => false}, {"p2p", true}}
            ] do
          scope!(ctx, scope)
          {chat_type, external} = chat
          chat!(ctx, chat_type, external)

          assert {:error, reason} = read(ctx, ctx.alice, "fetch_doc", %{"doc" => "DocxTok00001"})
          assert reason =~ "private chat", inspect({scope, chat})
        end

        # Another Agent of the Group has no scope of its own.
        assert {:error, "connect not found"} =
                 Provider.call_api(ctx.router_id, ctx.provider, "#{ctx.provider}.fetch_doc", %{
                   "connect_id" => ctx.connect_id,
                   "params" => %{"doc" => "DocxTok00001"},
                   "tool_context" => tool_context(ctx.alice)
                 })

        assert Enum.drop(OpenApi.requests(), before) == []
      end

      test "writes, comments, media, chats, the directory and calendars are refused", ctx do
        sign_in!(ctx, ctx.alice)
        before = length(OpenApi.requests())

        for op <- ~w(update_doc add_doc_comment reply_doc_comment resolve_doc_comment
                     insert_doc_media request_doc_access fetch_doc_media fetch_minute_media
                     list_doc_members create_doc share_doc delete_doc send_message
                     search_messages get_thread_replies get_message list_chats get_user
                     list_departments search_meetings get_meeting get_note list_accounts) do
          assert {:error, reason} =
                   read(ctx, ctx.alice, op, %{"doc" => "DocxTok00001", "chat_id" => @chat})

          assert reason == "#{ctx.provider}.#{op} is not available to the privacy bot"
        end

        # Its own chat's history stays; another chat's is refused.
        assert {:error, reason} =
                 read(ctx, ctx.alice, "get_chat_history", %{"chat_id" => "oc_other"})

        assert reason =~ "not available to the privacy bot"

        assert Enum.drop(OpenApi.requests(), before) == []
      end

      test "privacy Group refuses all personal IM read operations", ctx do
        sign_in!(ctx, ctx.alice)

        for {op, params} <- [
              {"list_chats", %{}},
              {"search_chats", %{"query" => "team"}},
              {"get_chat", %{"chat_id" => @chat}},
              {"list_chat_members", %{"chat_id" => @chat}},
              {"get_thread_replies", %{"thread_id" => "omt_1"}},
              {"get_message", %{"message_id" => "om_1"}},
              {"list_chat_files", %{"chat_id" => @chat}},
              {"read_message_link",
               %{"url" => "https://applink.feishu.cn/client/message/link/open?token=t"}},
              {"list_reactions", %{"message_id" => "om_1"}},
              {"list_pins", %{"chat_id" => @chat}},
              {"search_user_messages", %{"query" => "secret"}}
            ] do
          assert {:error, reason} = read(ctx, ctx.alice, op, params)
          assert reason =~ "not available to the privacy bot"
        end
      end
    end
  end

  # ---- helpers ----

  defp person(ctx, open_id) do
    origin = %{
      "provider" => ctx.provider,
      "source_actor_type" => "provider_user",
      "principal_ref" => %{"connect_id" => ctx.connect_id, "subject_id" => open_id},
      "provider_context" => %{"connect_id" => ctx.connect_id, "chat_id" => @chat}
    }

    assert OAuthCredentials.origin_person(origin) ==
             "provider_user|#{ctx.connect_id}|#{open_id}"

    %{open_id: open_id, origin: origin}
  end

  defp tool_context(nil), do: %{}

  defp tool_context(person),
    do: %{"acting" => SalixStore.ActingPerson.encode({:person, person.origin, "om_ask"})}

  defp read(ctx, person, op, params) do
    Provider.call_api(ctx.worker_id, ctx.provider, "#{ctx.provider}.#{op}", %{
      "connect_id" => ctx.connect_id,
      "params" => params,
      "tool_context" => tool_context(person)
    })
  end

  defp chat!(ctx, chat_type, external) do
    {:ok, _binding} =
      PrivacyCftBindings.update(ctx.group_id, ctx.connect_id, @chat, fn _current ->
        %{
          "provider" => ctx.provider,
          "group_id" => ctx.group_id,
          "connect_id" => ctx.connect_id,
          "chat_id" => @chat,
          "chat_type" => chat_type,
          "external" => external,
          "status" => "active"
        }
      end)
  end

  defp scope!(ctx, fields) do
    {:ok, _scope} =
      PrivacyCftBindings.put_worker_scope(
        ctx.worker_id,
        Map.merge(
          %{
            "agent_id" => ctx.worker_id,
            "group_id" => ctx.group_id,
            "provider" => ctx.provider,
            "connect_id" => ctx.connect_id,
            "chat_id" => @chat
          },
          fields
        )
      )
  end

  defp sign_in!(ctx, person) do
    SystemsRuntime.put_env(:salix_store, :privacy_device_open_id, person.open_id)
    tool_ctx = %{agent_id: ctx.worker_id, acting: {:person, person.origin, "om_ask"}}

    for {action, status} <- [{"start", "waiting"}, {"status", "signed_in"}] do
      result = PrivacySignIn.sign_in(%{"action" => action}, tool_ctx)
      assert is_binary(result), "#{action} failed: #{inspect(result)}"
      assert %{"status" => ^status} = Jason.decode!(result)
    end
  end

  defp tenant_token_requests,
    do: Enum.filter(OpenApi.requests(), &(&1.path == @tenant_token_path))
end
