defmodule CommaWeb.ExternalAPITest do
  @moduledoc """
  The external model API (docs/architecture/external-api.md) from the key to the ledger:
  the real key store, route dispatch, fee check and charge on Postgres. A Req
  adapter answers in place of the providers.
  """
  use Comma.DataCase, async: false

  require SystemsRuntime.Proc

  import Plug.Conn
  import Plug.Test

  alias BillingCore.Credits
  alias Salix.Control.GroupApiKeys
  alias SalixAgent.{AccountPool, SubscriptionStore}
  alias SalixWeb.ExternalAPI.Calls

  @moduletag :capture_log
  @opts SalixWeb.Router.init([])
  @grant 1_000_000_000
  @platform_key "sk-platform-ds-0123456789"
  @chat %{
    "model" => "deepseek-flash",
    "messages" => [%{"role" => "user", "content" => "hi"}]
  }

  defmodule Metering do
    @moduledoc "The real meter, with the charge made before the call returns."
    @behaviour SalixAgent.LLMMetering
    alias BillingCore.LLMMetering

    @impl true
    defdelegate before_llm_call(fact), to: LLMMetering
    @impl true
    defdelegate admit_model(fact), to: LLMMetering
    @impl true
    defdelegate check_route_pricing(route), to: LLMMetering

    @impl true
    def after_llm_call(fact) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:metered, fact})
      LLMMetering.deliver_charge(fact)
    end
  end

  defmodule GoneClient do
    @moduledoc "A client that closed the connection: a write answers an error, raises, or exits."
    alias Plug.Adapters.Test.Conn, as: TestConn

    defdelegate read_req_body(state, opts), to: TestConn
    defdelegate get_http_protocol(state), to: TestConn
    defdelegate get_peer_data(state), to: TestConn

    def send_chunked(state, _status, _headers), do: {:ok, nil, state}

    def chunk(_state, _data) do
      case Process.get(__MODULE__) do
        :error -> {:error, :closed}
        :raise -> raise "connection reset"
        :exit -> exit({{:shutdown, :peer_closed}, {GenServer, :call, []}})
      end
    end
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :hosted_model_policy_mod},
            {:salix_agent, :llm_metering_mod},
            {:req, :default_options}
          ],
          do: {app, key, SystemsRuntime.fetch_env(app, key)}

    platform = AccountPool.platform_tenant()

    clear = fn ->
      SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])
    end

    clear.()

    on_exit(fn ->
      clear.()
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> SystemsRuntime.put_env(app, key, value)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, Comma.Billing.HostedModels)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Metering)

    for {source, key} <- [
          {"deepseek", @platform_key},
          {"openai", "sk-platform-oa-0123456789"},
          {"anthropic", "sk-ant-platform-0123456789"}
        ],
        do: key!(platform, source, key)

    for model <- ~w(deepseek-flash gpt-5.5 claude-sonnet-5-5), do: price!(model)

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "external-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.com"
      })

    workspace = create_ready_workspace!(user["id"], %{"name" => "External"})
    account = workspace["billing_account_id"]

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: account,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"]
      })

    tenant = workspace["salix_tenant_id"]
    group = workspace["default_group_id"]
    {:ok, key} = GroupApiKeys.create(group, tenant, %{"name" => "CI"}, "comma_user:u1", "api")

    {:ok, account: account, tenant: tenant, group: group, key: key["key"], key_id: key["key_id"]}
  end

  describe "the key" do
    test "a revoked, foreign-kind or missing key is refused before any provider call", ctx do
      provider(fn _request -> flunk("no provider may be called") end)
      grant!(ctx, "paid", %{"external_api" => true})

      {:ok, inbound} =
        GroupApiKeys.create(ctx.group, ctx.tenant, %{"name" => "In"}, "comma_user:u1")

      :ok = GroupApiKeys.delete(ctx.group, ctx.tenant, ctx.key_id, "api")

      for key <- [ctx.key, inbound["key"], "salix_ak_unknown", nil],
          path <- ["/v1/chat/completions", "/v1/responses", "/v1/messages"] do
        conn = call(:post, path, @chat, key)
        assert %{"error" => %{"type" => "authentication_error"}} = json(conn, 401)
      end

      assert %{"error" => _} = json(call(:get, "/v1/models", nil, ctx.key), 401)
      assert spent(ctx) == %{"paid" => 0}
    end

    test "opens nothing but the model API", ctx do
      for {method, path} <- [
            {:get, "/v1/agent-groups"},
            {:post, "/v1/agent-groups/#{ctx.group}/router/post-message"},
            {:get, "/v1/agent-groups/#{ctx.group}/voice"},
            {:get, "/v1/admin/tenants"}
          ] do
        assert call(method, path, %{}, ctx.key).status == 401
      end
    end

    test "is taken from x-api-key too", ctx do
      conn =
        conn(:get, "/v1/models")
        |> put_req_header("x-api-key", ctx.key)
        |> SalixWeb.Router.call(@opts)

      assert %{"object" => "list", "data" => models} = json(conn, 200)
      by_id = Map.new(models, &{&1["id"], &1})
      assert by_id["deepseek-flash"]["supported_endpoints"] == ["/v1/chat/completions"]

      assert by_id["gpt-5.5"]["supported_endpoints"] == ["/v1/chat/completions", "/v1/responses"]
      assert %{"id" => "gpt-5.5"} = json(call(:get, "/v1/models/gpt-5.5", nil, ctx.key), 200)
      assert %{"error" => _} = json(call(:get, "/v1/models/nope", nil, ctx.key), 404)
    end
  end

  describe "billing" do
    test "a call is an llm charge on the external channel: no wildcard discount", ctx do
      provider(&chat_answer/1)
      grant!(ctx, "pro", %{"external_api" => true, "credit_multipliers" => %{"llm:*" => "0.8"}})

      answer = json(call(:post, "/v1/chat/completions", @chat, ctx.key), 200)
      assert answer["model"] == "deepseek-flash"
      refute Map.has_key?(answer, "provider")
      refute Map.has_key?(answer["usage"], "cost")

      assert_received {:metered, fact}
      assert fact.channel == "external_api"
      assert fact.credential_scope == "platform"
      assert fact.catalog_id == "deepseek-flash"
      assert fact.status == "ok"

      %{"pro" => external} = spent(ctx)
      assert external > 0
      assert [["llm", _provider]] = charged_kinds(ctx)

      # The same usage inside Comma takes the plan's discount.
      {:ok, _} =
        BillingCore.LLMMetering.deliver_charge(
          fact
          |> Map.delete(:channel)
          |> Map.put(:request_id, "req-internal")
        )

      assert spent(ctx)["pro"] - external == div(external * 8, 10)
    end

    test "a contract discount on the exact model still applies", ctx do
      provider(&chat_answer/1)
      grant!(ctx, "list", %{"external_api" => true})
      json(call(:post, "/v1/chat/completions", @chat, ctx.key), 200)
      %{"list" => list_price} = spent(ctx)

      revoke!("list")

      grant!(ctx, "contract", %{
        "external_api" => true,
        "credit_multipliers" => %{"llm:*" => "0.8", "llm:deepseek-flash" => "0.5"}
      })

      json(call(:post, "/v1/chat/completions", @chat, ctx.key), 200)
      assert spent(ctx)["contract"] == div(list_price, 2)
    end

    test "Free and Personal credits do not pay", ctx do
      provider(fn _request -> flunk("no provider may be called") end)
      grant!(ctx, "free", %{"external_api" => false})
      grant!(ctx, "personal", %{"credit_multipliers" => %{"llm:deepseek-flash" => "0.125"}})

      conn = call(:post, "/v1/chat/completions", @chat, ctx.key)

      assert %{"error" => %{"type" => "billing_error", "code" => "insufficient_credits"}} =
               json(conn, 402)

      assert spent(ctx) == %{"free" => 0, "personal" => 0}
      refute_received {:metered, _}
    end

    test "never spends the tenant's own key", ctx do
      key!(ctx.tenant, "deepseek", "sk-tenant-ds-0123456789")
      grant!(ctx, "paid", %{"external_api" => true})
      test = SystemsRuntime.Proc.self()

      provider(fn request ->
        SystemsRuntime.Proc.send(test, {:auth, Req.Request.get_header(request, "authorization")})
        chat_answer(request)
      end)

      json(call(:post, "/v1/chat/completions", @chat, ctx.key), 200)
      assert_received {:auth, ["Bearer " <> @platform_key]}

      # With no platform key left the model is gone, not served by the tenant.
      SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [
        AccountPool.platform_tenant()
      ])

      assert %{"error" => %{"code" => "model_not_found"}} =
               json(call(:post, "/v1/chat/completions", @chat, ctx.key), 404)

      refute_received {:auth, _}
    end
  end

  describe "answers" do
    setup ctx do
      grant!(ctx, "paid", %{"external_api" => true})
      :ok
    end

    test "a chat stream passes through, and its usage is billed unasked", ctx do
      provider(fn request ->
        assert body(request)["stream_options"] == %{"include_usage" => true}

        sse(request, [
          ": PROVIDER QUEUE\n\n",
          data(%{"model" => "upstream/x", "provider" => "X", "choices" => [delta("he")]}),
          data(%{"model" => "upstream/x", "choices" => [], "usage" => chat_usage()}),
          "data: [DONE]\n\n"
        ])
      end)

      conn = call(:post, "/v1/chat/completions", Map.put(@chat, "stream", true), ctx.key)
      assert conn.status == 200
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
      assert [chunk, :done] = events(conn)
      assert chunk == %{"model" => "deepseek-flash", "choices" => [delta("he")]}
      assert spent(ctx)["paid"] > 0

      asked =
        Map.merge(@chat, %{"stream" => true, "stream_options" => %{"include_usage" => true}})

      assert [_, %{"choices" => [], "usage" => %{"prompt_tokens" => 1_000_000}}, :done] =
               events(call(:post, "/v1/chat/completions", asked, ctx.key))
    end

    test "a stream that breaks ends with an error and is billed for what it reported", ctx do
      provider(fn request ->
        sse(request, [
          "event: message_start\n",
          data(%{
            "type" => "message_start",
            "message" => %{
              "model" => "upstream",
              "usage" => %{"input_tokens" => 1_000_000, "output_tokens" => 1}
            }
          }),
          data(%{"type" => "error", "error" => %{"message" => "account 42 has no credit"}})
        ])
      end)

      request = Map.merge(@chat, %{"model" => "claude-sonnet-5-5", "max_tokens" => 64})
      conn = call(:post, "/v1/messages", Map.put(request, "stream", true), ctx.key)

      assert [%{"message" => %{"model" => "claude-sonnet-5-5"}}, %{"type" => "error"}] =
               events(conn)

      refute conn.resp_body =~ "account 42"
      assert_received {:metered, %{status: "error", usage: %{"prompt_tokens" => 1_000_000}}}
      assert spent(ctx)["paid"] > 0
    end

    test "text chat completions reach a model of another protocol", ctx do
      provider(fn request ->
        assert request.url.path == "/v1/responses"
        body = body(request)
        assert body["store"] == false
        assert body["max_output_tokens"] == 32_000

        if body["stream"] do
          sse(request, [
            data(%{"type" => "response.output_text.delta", "delta" => "hello"}),
            data(%{"type" => "response.completed", "response" => %{"usage" => usage()}})
          ])
        else
          answer(request, 200, %{
            "id" => "resp_1",
            "output" => [
              %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "hello"}]}
            ],
            "usage" => usage()
          })
        end
      end)

      chat = Map.put(@chat, "model", "gpt-5.5")
      answer = json(call(:post, "/v1/chat/completions", chat, ctx.key), 200)
      assert %{"object" => "chat.completion", "model" => "gpt-5.5"} = answer
      assert [%{"message" => %{"content" => "hello"}}] = answer["choices"]
      %{"paid" => first} = spent(ctx)
      assert first > 0
      # The estimate assumes the limit that the provider got.
      assert_received {:metered, %{max_output_tokens: 32_000}}

      assert [first_chunk, last_chunk, :done] =
               events(call(:post, "/v1/chat/completions", Map.put(chat, "stream", true), ctx.key))

      assert %{"delta" => %{"role" => "assistant", "content" => "hello"}} =
               hd(first_chunk["choices"])

      assert %{"finish_reason" => "stop"} = hd(last_chunk["choices"])
      assert spent(ctx)["paid"] == 2 * first

      tools = [%{"type" => "function", "function" => %{"name" => "f"}}]
      conn = call(:post, "/v1/chat/completions", Map.put(chat, "tools", tools), ctx.key)
      assert %{"error" => %{"code" => "unsupported_parameter"}} = json(conn, 400)

      # A model answers only on the endpoints it lists.
      messages = Map.put(chat, "max_tokens", 5)

      assert %{"type" => "error", "error" => %{"code" => "unsupported_endpoint"}} =
               json(call(:post, "/v1/messages", messages, ctx.key), 400)
    end

    test "a Responses call keeps no state at the provider", ctx do
      provider(fn request ->
        assert %{"store" => false, "prompt_cache_key" => scoped} = body(request)
        assert scoped != "mine"
        answer(request, 200, %{"id" => "resp_1", "output" => [], "usage" => usage()})
      end)

      request = %{"model" => "gpt-5.5", "input" => "hi", "prompt_cache_key" => "mine"}
      assert %{"id" => "resp_1"} = json(call(:post, "/v1/responses", request, ctx.key), 200)
      assert spent(ctx)["paid"] > 0
    end

    test "a provider refusal tells the caller only what is about its request", ctx do
      provider(&answer(&1, 401, %{"error" => %{"message" => "bad key sk-platform"}}))
      conn = call(:post, "/v1/chat/completions", @chat, ctx.key)
      assert %{"error" => %{"type" => "api_error"}} = json(conn, 503)
      refute conn.resp_body =~ "sk-platform"

      provider(&answer(&1, 400, %{"error" => %{"message" => "Your credit balance is too low"}}))
      conn = call(:post, "/v1/chat/completions", @chat, ctx.key)
      assert %{"error" => %{"type" => "api_error"}} = json(conn, 503)
      refute conn.resp_body =~ "credit"

      # The provider's words stay here; a field of the request may be named.
      for {error, named?} <- [
            {%{"message" => "upstream/x refused account 42"}, false},
            {%{"message" => "account 42", "param" => "account_id"}, false},
            {%{"message" => "account 42", "param" => "temperature"}, true},
            {%{"message" => "temperature: too high for account 42"}, true}
          ],
          stream? <- [true, false] do
        provider(&answer(&1, 400, %{"error" => error}))
        conn = call(:post, "/v1/chat/completions", Map.put(@chat, "stream", stream?), ctx.key)
        assert %{"error" => %{"message" => message}} = json(conn, 400)
        assert message =~ "temperature" == named?
        refute conn.resp_body =~ "account"
        refute conn.resp_body =~ "upstream"
      end

      assert spent(ctx)["paid"] == 0
    end

    # Each case on a route that passes through and on one that is translated.
    for {path, input} <- [
          {"/v1/responses", %{"input" => "hi"}},
          {"/v1/chat/completions", Map.take(@chat, ["messages"])}
        ] do
      @path path
      @body Map.merge(input, %{"model" => "gpt-5.5", "stream" => true})

      test "a stream on #{path} is a success only when the answer is complete", ctx do
        text = %{"type" => "response.output_text.delta", "delta" => "hello"}
        completed = %{"type" => "response.completed", "response" => %{"usage" => usage()}}

        failed = %{
          "type" => "response.failed",
          "response" => %{"usage" => usage(), "error" => %{"message" => "account 42"}}
        }

        for {events, broken?, sent?, complete?, charged?} <- [
              {[text, completed], false, true, true, true},
              # The connection breaks after the whole answer.
              {[text, completed], true, true, true, true},
              # The answer stops early, with no usage reported.
              {[text], false, true, false, false},
              {[text], true, true, false, false},
              # The provider fails, and reports what it used.
              {[text, failed], false, true, false, true},
              {[text, failed], true, true, false, true},
              {[failed], false, false, false, true},
              {[failed], true, false, false, true}
            ],
            # The last event may come with no line end after it.
            line_end <- ["\n\n", ""] do
          test = SystemsRuntime.Proc.self()

          provider(fn request ->
            SystemsRuntime.Proc.send(test, :called)
            lines = Enum.map_join(events, "\n\n", &String.trim_trailing(data(&1))) <> line_end
            {request, _response} = answered = sse(request, [lines])
            if broken?, do: {request, %Req.TransportError{reason: :closed}}, else: answered
          end)

          before = spent(ctx)["paid"]
          conn = call(:post, @path, @body, ctx.key)
          refute conn.resp_body =~ "account 42"

          if sent? do
            assert conn.status == 200
            last = List.last(events(conn))
            assert (last == :done or last["type"] == "response.completed") == complete?

            assert (is_map(last) and (last["type"] == "error" or is_map(last["error"]))) !=
                     complete?
          else
            assert %{"error" => %{"type" => "api_error"}} = json(conn, 502)
          end

          # The price is one credit a token.
          assert spent(ctx)["paid"] - before == if(charged?, do: 110_000, else: 0)
          assert_received :called
          refute_received :called
          assert_received {:metered, %{status: status}}
          assert status == if(complete?, do: "ok", else: "error")
          refute_received {:metered, _}
        end
      end

      test "a failed answer on #{path} is charged for the usage it reports", ctx do
        body = %{
          "status" => "failed",
          "error" => %{"message" => "account 42"},
          "usage" => usage()
        }

        provider(&answer(&1, 200, body))
        conn = call(:post, @path, Map.put(@body, "stream", false), ctx.key)
        assert %{"error" => %{"type" => "api_error"}} = json(conn, 502)
        refute conn.resp_body =~ "account 42"
        assert spent(ctx)["paid"] == 110_000
      end

      test "a stream on #{path} is read to its end after the client went away", ctx do
        provider(fn request ->
          sse(request, [
            data(%{"type" => "response.output_text.delta", "delta" => "hello"}),
            data(%{"type" => "response.completed", "response" => %{"usage" => usage()}})
          ])
        end)

        for {how, spent} <- [error: 110_000, raise: 220_000, exit: 330_000] do
          Process.put(GoneClient, how)
          conn = request(:post, @path, @body, ctx.key)
          {_test_conn, state} = conn.adapter
          SalixWeb.Router.call(%{conn | adapter: {GoneClient, state}}, @opts)
          assert spent(ctx)["paid"] == spent
        end
      end
    end

    test "an HTTP/2 connection that closes does not end the call or its charge", ctx do
      test = SystemsRuntime.Proc.self()

      provider(fn request ->
        text = data(%{"type" => "response.output_text.delta", "delta" => "hello"})
        acc = {request, Req.Response.new(status: 200)}
        {:cont, acc} = request.into.({:data, text}, acc)
        SystemsRuntime.Proc.send(test, {:serving, SystemsRuntime.Proc.self()})

        SystemsRuntime.Proc.receive do
          :finish -> :ok
        end

        completed = %{"type" => "response.completed", "response" => %{"usage" => usage()}}
        {:cont, acc} = request.into.({:data, data(completed)}, acc)
        acc
      end)

      server = start_supervised!({Bandit, plug: SalixWeb.Router, port: 0, startup_log: false})
      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      {:ok, client} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http2])

      headers = [
        {"authorization", "Bearer " <> ctx.key},
        {"content-type", "application/json"}
      ]

      body = Jason.encode!(%{"model" => "gpt-5.5", "input" => "hi", "stream" => true})
      {:ok, client, _ref} = Mint.HTTP.request(client, "POST", "/v1/responses", headers, body)

      relay =
        SystemsRuntime.Proc.receive do
          {:serving, relay} -> relay
        end

      [{call, _}] = SystemsRuntime.Registry.lookup(Calls, :streams)
      {:ok, [connection]} = ThousandIsland.connection_pids(server)
      connection_down = SystemsRuntime.Proc.monitor(connection)
      call_down = SystemsRuntime.Proc.monitor(call)
      {:ok, _client} = Mint.HTTP.close(client)

      SystemsRuntime.Proc.receive do
        {:DOWN, ^connection_down, :process, _pid, _reason} -> :ok
      end

      SystemsRuntime.Proc.send(relay, :finish)

      SystemsRuntime.Proc.receive do
        {:DOWN, ^call_down, :process, _pid, _reason} -> :ok
      end

      assert spent(ctx)["paid"] == 110_000
    end

    test "a translated stream tells a platform account without credit from a bad request", ctx do
      quota = %{"message" => "Your credit balance is too low"}
      field = %{"message" => "account 42", "param" => "temperature"}

      for model <- ["gpt-5.5", "claude-sonnet-5-5"] do
        chat = Map.merge(@chat, %{"model" => model, "stream" => true})

        for {error, status, type} <- [
              {quota, 503, "api_error"},
              {field, 400, "invalid_request_error"}
            ] do
          provider(&answer(&1, 400, %{"error" => error}))
          conn = call(:post, "/v1/chat/completions", chat, ctx.key)
          assert %{"error" => %{"type" => ^type, "message" => message}} = json(conn, status)
          assert message =~ "temperature" == (status == 400)
          refute conn.resp_body =~ "credit"
          refute conn.resp_body =~ "account"
        end
      end

      assert spent(ctx)["paid"] == 0

      # Another platform key of the model serves after the first has no credit.
      key!(AccountPool.platform_tenant(), "openai", "sk-platform-ob-0123456789")
      test = SystemsRuntime.Proc.self()
      calls = :counters.new(1, [])
      completed = %{"type" => "response.completed", "response" => %{"usage" => usage()}}

      provider(fn request ->
        authorization = Req.Request.get_header(request, "authorization")
        SystemsRuntime.Proc.send(test, {:auth, authorization})

        # The first call finds no credit.
        if :counters.get(calls, 1) == 0 do
          :counters.add(calls, 1, 1)
          answer(request, 400, %{"error" => quota})
        else
          sse(request, [data(completed)])
        end
      end)

      chat = Map.merge(@chat, %{"model" => "gpt-5.5", "stream" => true})
      assert [_chunk, :done] = events(call(:post, "/v1/chat/completions", chat, ctx.key))
      assert_received {:auth, first}
      assert_received {:auth, second}
      assert first != second
      assert spent(ctx)["paid"] == 110_000
    end

    test "a stopping node ends a stream and charges what it reported", ctx do
      on_exit(fn -> SystemsRuntime.Registry.put_meta(Calls, :draining, false) end)

      # The provider goes quiet after its first event, and the node stops.
      provider(fn request ->
        event = %{
          "type" => "message_start",
          "message" => %{"usage" => %{"input_tokens" => 1_000, "output_tokens" => 1}}
        }

        sse(request, [data(event)])
        Calls.drain()
        SystemsClock.sleep(:infinity)
      end)

      request = Map.merge(@chat, %{"model" => "claude-sonnet-5-5", "max_tokens" => 64})
      conn = call(:post, "/v1/messages", Map.put(request, "stream", true), ctx.key)
      assert [%{"type" => "message_start"}, %{"type" => "error"}] = events(conn)
      assert spent(ctx)["paid"] == 1_001

      assert %{"error" => %{"code" => "overloaded"}} =
               json(call(:post, "/v1/chat/completions", @chat, ctx.key), 503)

      assert_received {:metered, %{status: "error"}}
      refute_received {:metered, _}
    end

    test "the production meter charges a call even when its queue does not run", ctx do
      SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, BillingCore.LLMMetering)
      refute SystemsRuntime.Proc.whereis(BillingCore.Metering.LLMUsageWorker)
      provider(&chat_answer/1)
      json(call(:post, "/v1/chat/completions", @chat, ctx.key), 200)
      assert spent(ctx)["paid"] == 1_100_000
    end

    test "a modality with no metered implementation is refused", ctx do
      provider(fn _request -> flunk("no provider may be called") end)

      for path <- ~w(/v1/images/generations /v1/images/edits /v1/videos /v1/audio/speech
                     /v1/audio/transcriptions /v1/3d/generations /v1/messages/count_tokens) do
        assert %{"error" => %{"code" => "not_implemented"}} =
                 json(call(:post, path, @chat, ctx.key), 501)
      end
    end
  end

  # ---- fixtures ----

  defp key!(tenant, source, api_key) do
    {:ok, _} =
      AccountPool.create(tenant, %{
        "credential_kind" => "provider_api_key",
        "source" => source,
        "api_key" => api_key
      })
  end

  # One credit a token: the catalog price of the model, whichever route serves.
  defp price!(model) do
    sql!(
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit,
         usd_micros_per_unit, effective_at, version)
      SELECT 'external:' || $1 || ':' || component, 'llm', 'catalog', $1, component,
             'token', 1, $2, 'zz-external-test'
      FROM unnest(ARRAY['input', 'output', 'cache_read', 'cache_write', 'cache_write_1h']) component
      """,
      [model, DateTime.add(SystemsClock.utc_now(), -3600)]
    )
  end

  defp grant!(ctx, name, usage_credits) do
    {:ok, _} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        id: "external-" <> name,
        billing_account_id: ctx.account,
        credits: @grant,
        valid_from: DateTime.add(SystemsClock.utc_now(), -3600),
        source_type: "test",
        source_id: name,
        idempotency_key: name,
        policy_snapshot: %{"usage_credits" => usage_credits}
      })
  end

  defp revoke!(name),
    do:
      sql!("UPDATE credit_grants SET remaining_credits = 0 WHERE id = $1", ["external-" <> name])

  defp spent(ctx) do
    %{rows: rows} =
      sql!(
        """
        SELECT id, original_credits - remaining_credits FROM credit_grants
        WHERE billing_account_id = $1 AND id LIKE 'external-%'
        """,
        [ctx.account]
      )

    Map.new(rows, fn ["external-" <> name, spent] -> {name, spent} end)
  end

  defp charged_kinds(ctx) do
    sql!(
      "SELECT DISTINCT resource_kind, provider FROM credit_ledger WHERE billing_account_id = $1",
      [ctx.account]
    ).rows
  end

  defp sql!(sql, params), do: Ecto.Adapters.SQL.query!(BillingCore.Repo, sql, params)

  defp call(method, path, body, key),
    do: method |> request(path, body, key) |> SalixWeb.Router.call(@opts)

  defp request(method, path, body, key) do
    conn =
      if body && method != :get,
        do:
          conn(method, path, Jason.encode!(body))
          |> put_req_header("content-type", "application/json"),
        else: conn(method, path)

    if key, do: put_req_header(conn, "authorization", "Bearer " <> key), else: conn
  end

  defp json(conn, status) do
    assert conn.status == status, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp events(conn) do
    for "data: " <> data <- String.split(conn.resp_body, "\n"),
        do: if(data == "[DONE]", do: :done, else: Jason.decode!(data))
  end

  # ---- the providers ----

  defp provider(answer), do: Req.default_options(adapter: answer, retry: false)

  defp body(request), do: request.body |> IO.iodata_to_binary() |> Jason.decode!()

  defp chat_answer(request) do
    answer(request, 200, %{
      "id" => "gen-1",
      "object" => "chat.completion",
      "model" => "upstream/x",
      "provider" => "X",
      "choices" => [%{"index" => 0, "message" => %{"role" => "assistant", "content" => "hi"}}],
      "usage" => Map.put(chat_usage(), "cost", 0.01)
    })
  end

  defp answer(request, status, body) do
    if is_function(request.into, 2) do
      response = Req.Response.new(status: status)
      {:cont, acc} = request.into.({:data, Jason.encode!(body)}, {request, response})
      acc
    else
      {request, Req.Response.new(status: status, body: body)}
    end
  end

  defp sse(request, chunks) do
    response = Req.Response.new(status: 200, headers: %{"content-type" => ["text/event-stream"]})

    # Split at odd places, as a network does.
    chunks
    |> Enum.join()
    |> String.codepoints()
    |> Enum.chunk_every(37)
    |> Enum.reduce({request, response}, fn piece, acc ->
      {:cont, acc} = request.into.({:data, Enum.join(piece)}, acc)
      acc
    end)
  end

  defp data(event), do: "data: " <> Jason.encode!(event) <> "\n\n"
  defp delta(text), do: %{"index" => 0, "delta" => %{"content" => text}}

  defp chat_usage,
    do: %{
      "prompt_tokens" => 1_000_000,
      "completion_tokens" => 100_000,
      "total_tokens" => 1_100_000
    }

  defp usage,
    do: %{"input_tokens" => 100_000, "output_tokens" => 10_000, "total_tokens" => 110_000}
end
