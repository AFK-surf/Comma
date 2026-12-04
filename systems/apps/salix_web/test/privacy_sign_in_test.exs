defmodule Salix.PrivacySignInTest do
  @moduledoc """
  A person's own read-only Feishu or Lark sign-in with the CFT organization's
  privacy bot (`privacy_im.sign_in`, `SalixWeb.OAuthFlow.poll_privacy_device/6`,
  `Salix.Bindings.IMUserAccounts`): only the person who asks can confirm it,
  it asks only read-only scopes of the bot's own app and refreshes with that
  app, and it serves nobody but its owner, under strict governance too,
  without listing the Group's bindings.
  """
  use SystemsClock.Case, async: false

  alias Salix.Bindings.IMUserAccounts
  alias Salix.Control.OAuthBindings
  alias SalixAgent.OAuthCredentials
  alias SalixAgent.Tools.PrivacySignIn
  alias SalixStore.{CasRecord, Ids, Keys, PrivacyCftBindings}
  alias SalixStore.OAuth.LarkDevice

  @chat "oc_private_alice"
  @write_scopes ~w(drive:drive wiki:wiki im:message.send_as_user docx:document
                   calendar:calendar calendar:calendar.event:create offline_access_write)

  defmodule DeviceAPI do
    @moduledoc """
    Feishu's and Lark's accounts service and user info. The device token
    answers what the test set (`:privacy_device`): pending, or confirmed by an
    open_id. Each device authorization is reported to the test.
    """
    import Plug.Conn

    def init(test_pid), do: test_pid

    def call(conn, test_pid) do
      {:ok, raw, conn} = read_body(conn)
      form = URI.decode_query(raw)

      {status, body} =
        case conn.request_path do
          "/oauth/v1/device_authorization" ->
            SystemsRuntime.Proc.send(
              test_pid,
              {:device_authorization, form, get_req_header(conn, "authorization")}
            )

            case SystemsRuntime.get_env(:salix_store, :privacy_device_begin, :ok) do
              :ok ->
                {200,
                 %{
                   "device_code" => "dc-1",
                   "verification_uri_complete" => "https://accounts.example/verify?code=UC-1",
                   "interval" => 5,
                   "expires_in" => 240
                 }}

              {:refuse, error} ->
                {400, %{"error" => error}}
            end

          "/oauth/v3/token" ->
            case SystemsRuntime.get_env(:salix_store, :privacy_device, :pending) do
              :pending ->
                {400, %{"error" => "authorization_pending"}}

              {:confirmed, open_id} ->
                {200,
                 %{
                   "access_token" => "at-" <> open_id,
                   "refresh_token" => "rt-" <> open_id,
                   "expires_in" => 7200,
                   "scope" =>
                     SystemsRuntime.get_env(
                       :salix_store,
                       :privacy_device_grant,
                       Enum.join(LarkDevice.privacy_readonly_scopes("feishu"), " ")
                     )
                 }}
            end

          "/open-apis/authen/v1/user_info" ->
            ["Bearer at-" <> open_id] = get_req_header(conn, "authorization")

            {200,
             %{"code" => 0, "data" => %{"open_id" => open_id, "name" => "Name of " <> open_id}}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  defmodule ListSpy do
    @moduledoc "The fake store, reporting every listing to the test."
    @behaviour SalixStore.S3
    alias SalixStore.S3.Fake

    @impl true
    def list(prefix, opts) do
      case SystemsRuntime.get_env(:salix_store, :privacy_list_spy) do
        pid when is_pid(pid) -> SystemsRuntime.Proc.send(pid, {:s3_list, prefix})
        _ -> :ok
      end

      Fake.list(prefix, opts)
    end

    @impl true
    def put(key, body, opts), do: Fake.put(key, body, opts)
    @impl true
    def put_stream(key, stream, opts), do: Fake.put_stream(key, stream, opts)
    @impl true
    def get(key, opts), do: Fake.get(key, opts)
    @impl true
    def presign_get(key, opts), do: Fake.presign_get(key, opts)
    @impl true
    def stream(key, opts), do: Fake.stream(key, opts)
    @impl true
    def head(key), do: Fake.head(key)
    @impl true
    def delete(key, opts), do: Fake.delete(key, opts)
    @impl true
    def multipart_create(key, opts), do: Fake.multipart_create(key, opts)
    @impl true
    def multipart_upload_part(key, id, n, body), do: Fake.multipart_upload_part(key, id, n, body)
    @impl true
    def multipart_complete(key, id, parts), do: Fake.multipart_complete(key, id, parts)
    @impl true
    def multipart_abort(key, id), do: Fake.multipart_abort(key, id)
    @impl true
    def multipart_uploads(prefix, opts), do: Fake.multipart_uploads(prefix, opts)
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, ListSpy)
    start_supervised!(SalixStore.S3.Fake)
    :ok = SalixStore.S3.Fake.reset()

    for {app, key, value} <- [
          {:salix_store, :lark_device_http_options, [plug: {DeviceAPI, self()}]},
          {:salix_store, :privacy_device, :pending},
          {:salix_store, :privacy_device_begin, :ok},
          {:salix_store, :privacy_list_spy, nil},
          {:salix_store, :privacy_device_grant, nil},
          {:salix_agent, :oauth_refresher_fn, nil}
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
        group_id: group_id
      })

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router["agent_id"],
      "project_kind" => "privacy"
    })

    %{tenant_id: tenant_id, group_id: group_id, worker_id: worker["agent_id"]}
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    describe provider do
      setup ctx do
        provider = @provider
        suffix = SystemsRuntime.Proc.unique_integer([:positive])
        connect_id = "con_#{provider}_#{suffix}"
        app_id = "cli_privacy_#{provider}_#{suffix}"

        {:ok, _connect} =
          CasRecord.create(Keys.ctl_im_connect(ctx.group_id, connect_id), %{
            "provider" => provider,
            "tenant_id" => ctx.tenant_id,
            "group_id" => ctx.group_id,
            "connect_id" => connect_id,
            "app_id" => app_id,
            "app_secret" => "privacy-secret",
            "status" => "connected",
            "created_at" => 1,
            "updated_at" => 1
          })

        chat!(ctx.group_id, provider, connect_id, @chat, "p2p")

        {:ok, _scope} =
          PrivacyCftBindings.put_worker_scope(ctx.worker_id, %{
            "agent_id" => ctx.worker_id,
            "group_id" => ctx.group_id,
            "provider" => provider,
            "connect_id" => connect_id,
            "chat_id" => @chat,
            "external" => false
          })

        %{
          provider: provider,
          connect_id: connect_id,
          app_id: app_id,
          alice: person(provider, connect_id, ctx.group_id, "ou_alice"),
          bob: person(provider, connect_id, ctx.group_id, "ou_bob"),
          nobody: %{acting: %{"group_id" => ctx.group_id, "connect_id" => connect_id}}
        }
      end

      test "the person's own confirmation signs them in read-only with the bot's app, which refreshes it",
           ctx do
        assert %{"status" => "waiting", "url" => url} = call!(ctx, ctx.alice, "start")
        assert url =~ "UC-1"

        assert_received {:device_authorization, form, [basic]}
        assert form["client_id"] == ctx.app_id
        assert basic == "Basic " <> Base.encode64(ctx.app_id <> ":privacy-secret")
        scopes = String.split(form["scope"])

        assert Enum.sort(scopes) ==
                 Enum.sort(LarkDevice.privacy_readonly_scopes(ctx.provider) ++ ["offline_access"])

        assert Enum.filter(scopes, &(&1 in @write_scopes or String.starts_with?(&1, "calendar"))) ==
                 []

        # Not confirmed yet.
        assert %{"status" => "waiting"} = call!(ctx, ctx.alice, "status")
        assert {:ok, []} = IMUserAccounts.list(ctx.provider, ctx.group_id, ctx.alice.acting)

        # Not signed in: no token, and never the app's own.
        assert {:error, :not_found} = token(ctx, ctx.alice, alias_of(ctx, ctx.alice))

        SystemsRuntime.put_env(:salix_store, :privacy_device, {:confirmed, "ou_alice"})
        assert %{"status" => "signed_in"} = call!(ctx, ctx.alice, "status")
        assert %{"status" => "signed_in"} = call!(ctx, ctx.alice, "status")

        alias_name = alias_of(ctx, ctx.alice)

        assert {:ok, binding} =
                 OAuthBindings.get(
                   ctx.group_id,
                   PrivacyCftBindings.sign_in_binding_id(ctx.provider, alias_name)
                 )

        assert binding["alias"] == alias_name

        assert {:ok, conn} = SalixStore.OAuth.get(binding["connection_id"])
        assert conn["owner"] == ctx.alice.key
        assert conn["app_source"]["kind"] == "privacy_im_connect"

        assert {:ok, [%{"alias" => ^alias_name, "open_id" => "ou_alice"}]} =
                 IMUserAccounts.list(ctx.provider, ctx.group_id, ctx.alice.acting)

        assert {:ok, "at-ou_alice"} = token(ctx, ctx.alice, alias_name)

        # The token expires: it refreshes with the privacy bot's own app.
        :ok =
          SalixStore.OAuth.put(
            binding["connection_id"],
            Map.put(conn, "expires_at", SystemsClock.system_time(:millisecond) - 1_000)
          )

        test_pid = self()

        SystemsRuntime.put_env(:salix_agent, :oauth_refresher_fn, fn _adapter, app, _conn ->
          SystemsRuntime.Proc.send(test_pid, {:refreshed_with, app})

          {:ok,
           %{
             "access_token" => "at-refreshed",
             "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000
           }}
        end)

        assert {:ok, "at-refreshed"} = token(ctx, ctx.alice, alias_name)
        assert_received {:refreshed_with, app}
        assert app["client_id"] == ctx.app_id
        assert app["source"] == "privacy_im_connect"
      end

      test "a link confirmed by anyone else is refused and nothing is kept", ctx do
        assert %{"status" => "waiting"} = call!(ctx, ctx.alice, "start")
        SystemsRuntime.put_env(:salix_store, :privacy_device, {:confirmed, "ou_mallory"})

        assert {:tool_failure, _content, "not_requester", _kind, _message, _} =
                 PrivacySignIn.sign_in(%{"action" => "status"}, tool_ctx(ctx, ctx.alice))

        assert {:error, :not_found} =
                 OAuthBindings.get(
                   ctx.group_id,
                   PrivacyCftBindings.sign_in_binding_id(ctx.provider, alias_of(ctx, ctx.alice))
                 )

        assert connections() == []

        assert :none =
                 PrivacyCftBindings.pending_sign_in(ctx.group_id, ctx.connect_id, "ou_alice")

        assert %{"status" => "not_signed_in"} = call!(ctx, ctx.alice, "status")
      end

      test "a token granted more than read-only access is not kept", ctx do
        assert %{"status" => "waiting"} = call!(ctx, ctx.alice, "start")
        SystemsRuntime.put_env(:salix_store, :privacy_device, {:confirmed, "ou_alice"})

        SystemsRuntime.put_env(
          :salix_store,
          :privacy_device_grant,
          "docx:document:readonly drive:drive"
        )

        assert %{"status" => "failed"} = call!(ctx, ctx.alice, "status")
        assert connections() == []
        assert {:ok, []} = IMUserAccounts.list(ctx.provider, ctx.group_id, ctx.alice.acting)

        # A token response that names no scopes holds what was asked.
        SystemsRuntime.put_env(:salix_store, :privacy_device_grant, nil)
        sign_in!(ctx, ctx.alice)
      end

      test "a sign-in serves only its owner, under strict governance too, and no read lists the Group",
           ctx do
        sign_in!(ctx, ctx.alice)
        alice_alias = alias_of(ctx, ctx.alice)

        # Under strict governance with Alice as the lead, her sign-in still
        # serves nobody else.
        SalixAgent.TestSupport.create_control_group!(ctx.group_id, %{
          "project_kind" => "privacy",
          "strict_governance" => true,
          "lead_principals" => [ctx.alice.key]
        })

        SystemsRuntime.put_env(:salix_store, :privacy_list_spy, self())

        for asker <- [ctx.bob, ctx.nobody] do
          assert {:ok, []} = IMUserAccounts.list(ctx.provider, ctx.group_id, asker.acting)
          assert {:error, :not_found} = token(ctx, asker, alice_alias)
        end

        # Alice through another connect is not the same person.
        elsewhere = put_in(ctx.alice, [:acting, "connect_id"], "con_other")
        assert {:ok, []} = IMUserAccounts.list(ctx.provider, ctx.group_id, elsewhere.acting)

        assert {:ok, [%{"alias" => ^alice_alias}]} =
                 IMUserAccounts.list(ctx.provider, ctx.group_id, ctx.alice.acting)

        assert {:ok, "at-ou_alice"} = token(ctx, ctx.alice, alice_alias)
        refute IMUserAccounts.member_connect?(ctx.provider, ctx.group_id)

        # A refused token's note reads the sign-in by its id too.
        assert :ok =
                 OAuthCredentials.note_response(
                   ctx.worker_id,
                   [
                     %{
                       "env_var" => "T",
                       "provider" => ctx.provider,
                       "alias" => alice_alias,
                       "value" => "access_token"
                     }
                   ],
                   %{"T" => "at-ou_alice"},
                   "open.feishu.cn",
                   401,
                   %{}
                 )

        refute_received {:s3_list, "ctl/oauth/group_bindings" <> _}

        # The spy sees a listing when one happens.
        _ = OAuthBindings.list(ctx.group_id)
        assert_received {:s3_list, "ctl/oauth/group_bindings/" <> _}
      end

      test "the sign-in is only in a private chat, and an app without it says what to turn on",
           ctx do
        {:ok, _scope} =
          PrivacyCftBindings.put_worker_scope(ctx.worker_id, %{
            "agent_id" => ctx.worker_id,
            "group_id" => ctx.group_id,
            "provider" => ctx.provider,
            "connect_id" => ctx.connect_id,
            "chat_id" => "oc_team",
            "external" => false
          })

        chat!(ctx.group_id, ctx.provider, ctx.connect_id, "oc_team", "group")

        assert {:tool_failure, _content, "private_chat_only", _kind, _message, _} =
                 PrivacySignIn.sign_in(%{"action" => "start"}, tool_ctx(ctx, ctx.alice))

        refute_received {:device_authorization, _form, _auth}

        {:ok, _scope} =
          PrivacyCftBindings.put_worker_scope(ctx.worker_id, %{
            "agent_id" => ctx.worker_id,
            "group_id" => ctx.group_id,
            "provider" => ctx.provider,
            "connect_id" => ctx.connect_id,
            "chat_id" => @chat,
            "external" => false
          })

        SystemsRuntime.put_env(:salix_store, :privacy_device_begin, {:refuse, "invalid_scope"})

        assert {:tool_failure, _content, "app_not_ready", _kind, message, _} =
                 PrivacySignIn.sign_in(%{"action" => "start"}, tool_ctx(ctx, ctx.alice))

        assert message =~ "device-code sign-in"
        assert message =~ "docx:document:readonly"

        assert_received {:device_authorization, _form, _auth}

        # An external private chat, or one whose kind is unknown, signs nobody in.
        for {scope_external, chat_external} <- [
              {true, true},
              {false, true},
              {:absent, false},
              {false, nil}
            ] do
          scope!(ctx, "oc_private_ext", scope_external)

          chat!(
            ctx.group_id,
            ctx.provider,
            ctx.connect_id,
            "oc_private_ext",
            "p2p",
            chat_external
          )

          assert {:tool_failure, _content, "internal_only", _kind, _message, _} =
                   PrivacySignIn.sign_in(%{"action" => "start"}, tool_ctx(ctx, ctx.alice))
        end

        SystemsRuntime.put_env(:salix_store, :privacy_device_begin, :ok)
        refute_received {:device_authorization, _form, _auth}
        scope!(ctx, @chat, false)

        # No person (a bot's or an agent's delivery), or arguments that name
        # someone, are refused before anything begins.
        assert {:tool_failure, _content, "no_person", _kind, _message, _} =
                 PrivacySignIn.sign_in(%{"action" => "start"}, %{agent_id: ctx.worker_id})

        assert {:tool_failure, _content, "invalid_argument", _kind, _message, _} =
                 PrivacySignIn.sign_in(
                   %{"action" => "start", "open_id" => "ou_bob"},
                   tool_ctx(ctx, ctx.alice)
                 )
      end
    end
  end

  # ---- helpers ----

  defp person(provider, connect_id, group_id, open_id) do
    origin = %{
      "provider" => provider,
      "source_actor_type" => "provider_user",
      "principal_ref" => %{"connect_id" => connect_id, "subject_id" => open_id},
      "provider_context" => %{"connect_id" => connect_id, "chat_id" => @chat}
    }

    key = OAuthCredentials.origin_person(origin)
    assert key == "provider_user|#{connect_id}|#{open_id}"

    %{
      key: key,
      open_id: open_id,
      origin: origin,
      acting: %{"trusted_origin" => origin, "connect_id" => connect_id, "group_id" => group_id}
    }
  end

  defp chat!(group_id, provider, connect_id, chat_id, chat_type, external \\ false) do
    {:ok, _binding} =
      PrivacyCftBindings.update(group_id, connect_id, chat_id, fn _current ->
        %{
          "provider" => provider,
          "group_id" => group_id,
          "connect_id" => connect_id,
          "chat_id" => chat_id,
          "chat_type" => chat_type,
          "external" => external,
          "status" => "active"
        }
      end)
  end

  defp scope!(ctx, chat_id, external) do
    {:ok, _scope} =
      PrivacyCftBindings.put_worker_scope(
        ctx.worker_id,
        %{
          "agent_id" => ctx.worker_id,
          "group_id" => ctx.group_id,
          "provider" => ctx.provider,
          "connect_id" => ctx.connect_id,
          "chat_id" => chat_id
        }
        |> then(&if(external == :absent, do: &1, else: Map.put(&1, "external", external)))
      )
  end

  defp tool_ctx(ctx, person),
    do: %{agent_id: ctx.worker_id, acting: {:person, person.origin, "om_ask"}}

  defp call!(ctx, person, action) do
    result = PrivacySignIn.sign_in(%{"action" => action}, tool_ctx(ctx, person))
    assert is_binary(result), "#{action} failed: #{inspect(result)}"
    Jason.decode!(result)
  end

  defp sign_in!(ctx, person) do
    SystemsRuntime.put_env(:salix_store, :privacy_device, {:confirmed, person.open_id})
    assert %{"status" => "waiting"} = call!(ctx, person, "start")
    assert %{"status" => "signed_in"} = call!(ctx, person, "status")
  end

  defp alias_of(ctx, person),
    do: PrivacyCftBindings.sign_in_alias(ctx.provider, ctx.connect_id, person.open_id)

  defp token(ctx, asker, alias_name),
    do: IMUserAccounts.access_token(ctx.provider, "T", ctx.worker_id, alias_name, asker.acting)

  defp connections do
    for {"ctl/oauth/connections/" <> _ = key, _value} <- SalixStore.S3.Fake.dump(), do: key
  end
end
