defmodule SalixWeb.StationLLMTest do
  @moduledoc """
  The platform's worker model lent to a Workload's station
  (`SalixWeb.StationLLM`, `SalixWeb.StationProfiles`): the station's profile
  points at Salix with a key of its station, never the platform's; Salix
  passes what Codex sends, with the tier's model, to the tier's endpoint and
  streams the answer back as it came, metering the usage it reports; a key
  outlives a reconnect of its station and ends with its Workload generation.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  import Plug.Conn
  import Plug.Test

  alias SalixAgent.{AccountPool, PlatformModels}
  alias SalixAgent.SubscriptionStore, as: Store
  alias SalixEnv.Registry

  defmodule Provider do
    @moduledoc "The tier's endpoint: says what it was asked, and streams a Responses answer."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)
      pid = SystemsRuntime.fetch_env!(:salix_web, :station_llm_test_pid)

      SystemsRuntime.Proc.send(
        pid,
        {:provider, conn.request_path, get_req_header(conn, "authorization"), Jason.decode!(body)}
      )

      case SystemsRuntime.get_env(:salix_web, :station_llm_test_ending) do
        :large_json -> large_json(conn)
        _ -> stream(conn)
      end
    end

    defp large_json(conn) do
      conn = conn |> put_resp_content_type("application/json") |> send_chunked(200)
      {:ok, conn} = chunk(conn, ~s({"output":[{"content":[{"text":"))

      conn =
        Enum.reduce(1..18, conn, fn _, conn ->
          {:ok, conn} = chunk(conn, String.duplicate("x", 65_536))
          conn
        end)

      {:ok, conn} =
        chunk(conn, ~s("}]}],"usage":{"input_tokens":12,"output_tokens":3,"total_tokens":15}}))

      conn
    end

    defp stream(conn) do
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
      {:ok, conn} = chunk(conn, ~s(data: {"type":"response.output_text.delta","delta":"hi"}\n\n))

      # `:station_llm_test_ending`: how the stream ends after its first delta.
      case SystemsRuntime.get_env(:salix_web, :station_llm_test_ending) do
        nil ->
          {:ok, conn} =
            chunk(
              conn,
              ~s(data: {"type":"response.completed","response":{"usage":{"input_tokens":12,"output_tokens":3,"total_tokens":15,"input_tokens_details":{"cached_tokens":4}}}}\n\n)
            )

          conn

        :no_terminal_event ->
          conn

        :no_usage ->
          {:ok, conn} = chunk(conn, ~s(data: {"type":"response.completed","response":{}}\n\n))
          conn

        # SSE allows a field with no space after its colon.
        :no_space_after_colon ->
          {:ok, conn} =
            chunk(
              conn,
              ~s(data:{"type":"response.completed","response":{"usage":{"input_tokens":12,"output_tokens":3,"total_tokens":15}}}\n\n)
            )

          conn

        :failed ->
          {:ok, conn} =
            chunk(
              conn,
              ~s(data: {"type":"response.failed","response":{"status":"failed","error":{"code":"server_error"},"usage":null}}\n\n)
            )

          conn
      end
    end
  end

  defmodule Policy do
    @moduledoc "The billing account's hosted model allowance, as the test sets it."
    def policy(_account) do
      case SystemsRuntime.fetch_env!(:salix_web, :station_llm_test_policy) do
        answer when is_function(answer, 0) -> answer.()
        answer -> answer
      end
    end
  end

  defmodule FlakyS3 do
    @moduledoc """
    The test S3 backend, except that in the test process the platform models
    are read `:station_llm_test_reads` more times, then the reads fail.
    """
    alias SalixStore.S3.Fake

    for {name, arity} <- Fake.__info__(:functions), {name, arity} != {:get, 2} do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Fake.unquote(name)(unquote_splicing(args))
    end

    def get(key, opts) do
      reads = SystemsRuntime.get_env(:salix_web, :station_llm_test_reads)

      if key == SalixStore.Keys.ctl_system_platform_models() and is_reference(reads) and
           self() == SystemsRuntime.get_env(:salix_web, :station_llm_test_pid) and
           :atomics.sub_get(reads, 1, 1) < 0,
         do: {:error, :timeout},
         else: Fake.get(key, opts)
    end
  end

  defmodule Socket do
    use WebSockex

    # `hold_profiles`: its profiles are told to `owner` and left unanswered, for
    # the test to answer (`{:send, response}`).
    def start(token, owner, opts \\ []) do
      url = String.replace(SalixWeb.Application.base_url(), "http://", "ws://")

      WebSockex.start(
        url <> "/v1/connect?name=Coding",
        __MODULE__,
        {owner, opts[:hold_profiles] == true},
        extra_headers: [
          {"authorization", "Bearer " <> token},
          {"x-salix-credential-kind", "workload"}
        ]
      )
    end

    def handle_frame({:text, raw}, {owner, hold?} = state) do
      frame = Jason.decode!(raw)

      case frame do
        %{"type" => "heartbeat"} ->
          {:reply, {:text, Jason.encode!(%{"type" => "heartbeat"})}, state}

        %{"type" => "request", "id" => id, "method" => "station_profiles", "params" => params}
        when hold? ->
          send(owner, {:coding_profiles_held, id, params["profiles"]})
          {:ok, state}

        %{"type" => "request", "id" => id, "method" => "station_profiles", "params" => params} ->
          send(owner, {:coding_profiles, self(), params["profiles"]})

          {:reply,
           {:text,
            Jason.encode!(%{"type" => "response", "id" => id, "result" => %{"received" => true}})},
           state}

        %{"type" => "request", "id" => id, "method" => method} ->
          send(owner, {:coding_command, method})

          {:reply,
           {:text,
            Jason.encode!(%{"type" => "response", "id" => id, "result" => %{"received" => true}})},
           state}

        %{"type" => type, "id" => id} when type in ["response", "error"] ->
          send(owner, {:coding_answer, id, frame})
          {:ok, state}

        _ ->
          {:ok, state}
      end
    end

    def handle_info({:send, frame}, state), do: {:reply, {:text, Jason.encode!(frame)}, state}
  end

  defmodule GitHub do
    def token(_, _), do: {:ok, %{token: "ghu-managed-test", expires_at: nil}}
  end

  defmodule Meter do
    @moduledoc false
    def before_llm_call(fact) do
      tell({:before, fact})

      case SystemsRuntime.get_env(:salix_web, :station_llm_test_admission, :ok) do
        :timeout -> exit(:timeout)
        result -> result
      end
    end

    def after_llm_call(fact), do: tell({:after, fact})

    defp tell(message) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :station_llm_test_pid),
        message
      )

      :ok
    end
  end

  setup tags do
    platform = AccountPool.platform_tenant()
    # The settings outlive the test: put back what it found once its Profile is gone.
    {:ok, previous_models} = PlatformModels.get()
    port = start_provider!()

    {:ok, profile} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-platform-0123456789",
        "base_url" => "http://127.0.0.1:#{port}/v1",
        "protocol" => "responses",
        "models" => ["gpt-6-sol"]
      })

    {:ok, _} =
      PlatformModels.put(%{
        "tiers" => %{
          "worker" => %{
            "profile_id" => profile["id"],
            "model" => "gpt-6-sol",
            "max_tokens" => 12_345
          }
        }
      })

    previous_meter = SystemsRuntime.get_env(:salix_agent, :llm_metering_mod)
    SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, Meter)
    SystemsRuntime.put_env(:salix_web, :station_llm_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      _ = PlatformModels.put(Map.put_new(previous_models, "tiers", %{}))
      Store.query("DELETE FROM subscription_accounts WHERE id=$1", [profile["id"]])
      SystemsRuntime.delete_env(:salix_web, :station_llm_test_pid)
      SystemsRuntime.delete_env(:salix_web, :station_llm_test_ending)
      SystemsRuntime.delete_env(:salix_web, :station_llm_test_admission)

      if previous_meter,
        do: SystemsRuntime.put_env(:salix_agent, :llm_metering_mod, previous_meter),
        else: SystemsRuntime.delete_env(:salix_agent, :llm_metering_mod)
    end)

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Station LLM"})
    attrs = %{"name" => "Station LLM"}

    attrs =
      if tags[:billing_owner_missing] do
        attrs
      else
        Map.put(attrs, "billing_owner", %{"billing_account_id" => "ba_station_test"})
      end

    {:ok, group} = Salix.Control.Groups.create(attrs, tenant["tenant_id"])
    device = SalixStore.RuntimeIds.cloud_vm_device_id(group["group_id"])
    run = connect!(tenant["tenant_id"], group["group_id"], device)

    connection = %{
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      device_id: device,
      connector_run_id: run
    }

    {:ok, connection: connection}
  end

  test "the station is lent the platform model as a profile here, with a key of its station",
       %{
         connection: connection
       } do
    assert {:ok, [shared]} = SalixWeb.StationProfiles.profiles(connection)
    profile = shared["profile"]

    assert Map.take(profile, ~w(runtime credential protocol model models)) == %{
             "runtime" => "codex",
             "credential" => "api_key",
             "protocol" => "responses",
             "model" => "gpt-6-sol",
             "models" => ["gpt-6-sol"]
           }

    assert String.ends_with?(profile["endpoint"], "/v1/station-llm")
    refute inspect(shared) =~ "sk-platform"

    assert {:ok, %{"version" => version}} =
             SalixWeb.StationProfiles.handle(connection, "share.version", %{"id" => shared["id"]})

    assert version == shared["version"]
  end

  # The station replaces its lent profiles with the list it is sent: a list
  # without the platform profile takes it away, and the station's Codex
  # Sessions then cannot start ("no profile runs codex").
  test "a plan that cannot be read now sends no profiles; a plan without the model takes it away",
       %{connection: connection} do
    {:ok, [shared]} = SalixWeb.StationProfiles.profiles(connection)
    previous = SystemsRuntime.get_env(:salix_agent, :hosted_model_policy_mod)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, Policy)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :station_llm_test_policy)

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :hosted_model_policy_mod)
    end)

    # A billing store that does not answer, as while the nodes restart.
    SystemsRuntime.put_env(:salix_web, :station_llm_test_policy, {:error, :timeout})
    assert {:error, _} = SalixWeb.StationProfiles.profiles(connection)

    assert {:error, "the platform model is unavailable"} =
             SalixWeb.StationProfiles.handle(connection, "share.version", %{"id" => shared["id"]})

    SystemsRuntime.put_env(
      :salix_web,
      :station_llm_test_policy,
      {:ok, %{"mode" => "allowlist", "models" => []}}
    )

    assert {:ok, []} = SalixWeb.StationProfiles.profiles(connection)

    # A restricted plan reads the platform models again to find the tier's
    # model. That read failing is no answer that the model is outside the plan.
    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    reads = :atomics.new(1, signed: true)
    :atomics.put(reads, 1, 1)
    SystemsRuntime.put_env(:salix_web, :station_llm_test_reads, reads)
    SystemsRuntime.put_env(:salix_store, :s3_backend, FlakyS3)

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3)
      SystemsRuntime.delete_env(:salix_web, :station_llm_test_reads)
    end)

    assert {:error, _} = SalixWeb.StationProfiles.profiles(connection)
  end

  test "a connection that is not proved current is sent no profiles, not an empty list", %{
    connection: connection
  } do
    _ = connect!(connection.tenant_id, connection.group_id, connection.device_id)
    assert {:error, _} = SalixWeb.StationProfiles.profiles(connection)
  end

  test "Codex's request reaches the tier's endpoint with its model; the stream comes back and is metered",
       %{
         connection: connection
       } do
    {:ok, [shared]} = SalixWeb.StationProfiles.profiles(connection)
    authorized_at = ~U[2026-01-01 00:00:00Z]

    SystemsRuntime.put_env(
      :salix_web,
      :station_llm_test_admission,
      {:ok, %{authorized_at: authorized_at, binding_version: 7}}
    )

    tools = [
      %{"type" => "function", "name" => "shell"},
      %{"type" => "custom", "name" => "apply_patch"},
      %{"type" => "tool_search", "execution" => "client"},
      %{
        "type" => "namespace",
        "name" => "workspace",
        "tools" => [
          %{"type" => "function", "name" => "read"}
        ]
      }
    ]

    conn =
      ask(shared["profile"]["key"], %{
        "model" => "gpt-6-sol",
        "input" => [%{"role" => "user", "content" => "hi"}],
        "tools" => tools,
        "stream" => true,
        "store" => false
      })

    assert conn.status == 200
    assert conn.resp_body =~ "response.output_text.delta"
    assert conn.resp_body =~ "response.completed"

    assert_received {:provider, "/v1/responses", ["Bearer sk-platform-0123456789"], sent}
    assert sent["model"] == "gpt-6-sol"
    assert sent["tools"] == tools

    assert sent["store"] == false
    assert sent["max_output_tokens"] == 12_345

    assert_received {:before,
                     %{
                       entrypoint: "station_llm",
                       credential_scope: "platform",
                       billing_account_id: "ba_station_test"
                     }}

    assert_received {:after,
                     %{
                       status: "ok",
                       usage: usage,
                       authorized_at: ^authorized_at,
                       binding_version: 7
                     }}

    assert usage == %{
             "prompt_tokens" => 12,
             "completion_tokens" => 3,
             "total_tokens" => 15,
             "cache_read_input_tokens" => 4,
             "cache_write_input_tokens" => 0
           }
  end

  test "sets upstream service and storage options and clamps the output limit", %{
    connection: connection
  } do
    {:ok, key} = SalixWeb.StationLLM.token(connection)

    assert ask(key, %{
             "input" => [],
             "service_tier" => "priority",
             "background" => false,
             "store" => true,
             "max_output_tokens" => 9_999_999
           }).status == 200

    assert_received {:provider, _, _, sent}
    refute Map.has_key?(sent, "service_tier")
    refute Map.has_key?(sent, "background")
    assert sent["store"] == false
    assert sent["max_output_tokens"] == 12_345

    assert ask(key, %{"input" => [], "max_output_tokens" => 512}).status == 200
    assert_received {:provider, _, _, %{"max_output_tokens" => 512}}
  end

  test "removes default Codex web search declarations before forwarding", %{
    connection: connection
  } do
    {:ok, key} = SalixWeb.StationLLM.token(connection)
    shell = %{"type" => "function", "name" => "shell"}
    search = %{"type" => "tool_search", "execution" => "client"}

    for type <- ~w(web_search web_search_preview) do
      assert ask(key, %{
               "input" => [],
               "stream" => true,
               "store" => false,
               "tool_choice" => "auto",
               "tools" => [shell, %{"type" => type}, search]
             }).status == 200

      assert_received {:provider, _, _, %{"tools" => [^shell, ^search], "tool_choice" => "auto"}}
      assert_received {:after, %{status: "ok", usage: %{"total_tokens" => 15}}}
    end
  end

  test "rejects explicit hosted or unknown tool choices before forwarding", %{
    connection: connection
  } do
    {:ok, key} = SalixWeb.StationLLM.token(connection)

    for tool <- ~w(web_search web_search_preview code_interpreter unrecognized) do
      assert ask(key, %{
               "input" => [],
               "tools" => [%{"type" => "web_search"}],
               "tool_choice" => %{"type" => tool}
             }).status == 400
    end

    refute_received {:provider, _, _, _}
    refute_received {:before, _}
  end

  test "rejects background responses and provider-executed or unknown tools", %{
    connection: connection
  } do
    {:ok, key} = SalixWeb.StationLLM.token(connection)
    assert ask(key, %{"input" => [], "background" => true}).status == 400

    hosted_tools =
      Enum.map(
        ~w(code_interpreter image_generation file_search mcp unrecognized),
        &%{"type" => &1}
      )

    tools = [
      %{"type" => "tool_search", "execution" => "server"},
      %{"type" => "namespace", "tools" => [%{"type" => "web_search"}]}
      | hosted_tools
    ]

    for tool <- tools do
      assert ask(key, %{"input" => [], "tools" => [tool]}).status == 400
    end

    refute_received {:provider, _, _, _}
    refute_received {:before, _}
  end

  test "meters a non-streaming JSON response larger than 1 MiB", %{connection: connection} do
    {:ok, key} = SalixWeb.StationLLM.token(connection)
    SystemsRuntime.put_env(:salix_web, :station_llm_test_ending, :large_json)

    conn = ask(key, %{"input" => [], "stream" => false})
    assert conn.status == 200
    assert byte_size(conn.resp_body) > 1_048_576
    assert_received {:after, %{status: "ok", usage: %{"total_tokens" => 15}}}
  end

  test "records successful responses without usage for reconciliation", %{connection: connection} do
    {:ok, key} = SalixWeb.StationLLM.token(connection)
    SystemsRuntime.put_env(:salix_web, :station_llm_test_ending, :no_usage)

    {conn, log} =
      ExUnit.CaptureLog.with_log(fn -> ask(key, %{"input" => [], "stream" => true}) end)

    assert conn.status == 200
    assert log =~ "usage_missing"
    assert_received {:after, %{status: "ok", quality: ["usage_missing"], usage: usage}}
    assert usage == %{}
  end

  @tag billing_owner_missing: true
  test "refuses an admitted station without a billing owner", %{connection: connection} do
    {:ok, key} = SalixWeb.StationLLM.token(connection)
    {conn, log} = ExUnit.CaptureLog.with_log(fn -> ask(key, %{"input" => []}) end)
    assert conn.status == 403
    assert log =~ "billing_owner_missing"
    refute_received {:before, _}
    refute_received {:provider, _, _, _}
  end

  test "distinguishes a billing denial from a metering failure", %{connection: connection} do
    {:ok, key} = SalixWeb.StationLLM.token(connection)

    SystemsRuntime.put_env(
      :salix_web,
      :station_llm_test_admission,
      {:error, {:billing_unavailable, %{allowed?: false}}}
    )

    assert ask(key, %{"input" => []}).status == 402
    assert_received {:before, _}

    for failure <- [:timeout, {:error, :database_unavailable}] do
      SystemsRuntime.put_env(:salix_web, :station_llm_test_admission, failure)
      conn = ask(key, %{"input" => []})
      assert conn.status == 503
      assert [_retry_after] = get_resp_header(conn, "retry-after")
      assert_received {:before, _}
    end

    refute_received {:provider, _, _, _}
    refute_received {:after, _}
  end

  test "a stream that ends without its terminal event is metered as an error that says how it ended",
       %{connection: connection} do
    {:ok, [shared]} = SalixWeb.StationProfiles.profiles(connection)
    SystemsRuntime.put_env(:salix_web, :station_llm_test_ending, :no_terminal_event)

    {conn, log} =
      ExUnit.CaptureLog.with_log(fn ->
        ask(shared["profile"]["key"], %{"model" => "gpt-6-sol", "stream" => true})
      end)

    # Codex gets what came: it sees for itself that the stream has no end.
    assert conn.status == 200
    assert conn.resp_body =~ "response.output_text.delta"

    assert_received {:after, %{status: "error", error_type: "stream_ended_early", usage: usage}}
    assert usage == %{}
    assert log =~ "station llm stream ended early"
    assert log =~ "events=1 last=response.output_text.delta"
  end

  test "a stream whose data lines have no space after the colon is read the same", %{
    connection: connection
  } do
    {:ok, [shared]} = SalixWeb.StationProfiles.profiles(connection)
    SystemsRuntime.put_env(:salix_web, :station_llm_test_ending, :no_space_after_colon)

    ask(shared["profile"]["key"], %{"model" => "gpt-6-sol", "stream" => true})

    assert_received {:after, %{status: "ok", usage: %{"total_tokens" => 15}}}
  end

  test "a stream the provider ends as failed is metered as an error", %{connection: connection} do
    {:ok, [shared]} = SalixWeb.StationProfiles.profiles(connection)
    SystemsRuntime.put_env(:salix_web, :station_llm_test_ending, :failed)

    conn = ask(shared["profile"]["key"], %{"model" => "gpt-6-sol", "stream" => true})

    assert conn.resp_body =~ "response.failed"
    assert_received {:after, %{status: "error", error_type: "provider_failed"}}
  end

  test "a reconnect keeps the key; a station that is not connected is refused", %{
    connection: connection
  } do
    {:ok, [shared]} = SalixWeb.StationProfiles.profiles(connection)
    key = shared["profile"]["key"]

    run = connect!(connection.tenant_id, connection.group_id, connection.device_id)
    assert ask(key, %{"input" => []}).status == 200
    assert_received {:provider, _, _, _}

    # The new connection's profile keeps its version: the station keeps the key it has.
    {:ok, [again]} = SalixWeb.StationProfiles.profiles(%{connection | connector_run_id: run})
    assert again["version"] == shared["version"]

    _ = Registry.mark_disconnected(run)
    assert ask(key, %{"input" => []}).status == 401
    refute_received {:provider, _, _, _}

    assert ask("slm1.forged", %{"input" => []}).status == 401
    assert ask(nil, %{"input" => []}).status == 401
  end

  test "a sandbox's key outlives a reconnect of the same Workload generation", %{
    connection: connection
  } do
    {workload, socket, profiles} = coding_connection(connection)
    platform = Enum.find(profiles, &(&1["profile"]["runtime"] == "codex"))
    Process.exit(socket, :kill)

    {:ok, token} =
      SalixStore.Compute.WorkloadCredential.issue_connect(workload.id, workload.generation)

    {:ok, next_socket} = Socket.start(token, self())
    on_exit(fn -> if Process.alive?(next_socket), do: Process.exit(next_socket, :kill) end)
    settle_receive({:coding_profiles, ^next_socket, next_profiles})

    assert Enum.find(next_profiles, &(&1["id"] == platform["id"]))["version"] ==
             platform["version"]

    assert ask(platform["profile"]["key"], %{"input" => []}).status == 200
    assert_received {:provider, _, _, _}
  end

  test "a starting sandbox is marked ready only once its station has answered its profiles", %{
    connection: connection
  } do
    {socket, state} = starting_sandbox!(connection)

    # Its station has this generation's profiles on their way: the Workload
    # still starts, so its station is given nothing of its Task yet
    # (`SalixWeb.StationTasks`).
    settle_receive({:coding_profiles_held, id, [_ | _]})
    assert state.() == "starting"

    send(socket, {:send, %{"type" => "response", "id" => id, "result" => %{"received" => true}}})
    settle()
    assert state.() == "ready"
  end

  test "a starting sandbox's profiles its station did not take are sent again before it is marked ready",
       %{connection: connection} do
    {socket, state} = starting_sandbox!(connection)

    settle_receive({:coding_profiles_held, first, [_ | _]})
    refused = %{"type" => "error", "id" => first, "error" => "station_profiles: busy"}
    send(socket, {:send, refused})

    # Sent again: the Workload waits for them, still starting.
    settle_receive({:coding_profiles_held, again, [_ | _]})
    assert again != first
    assert state.() == "starting"

    taken = %{"type" => "response", "id" => again, "result" => %{"received" => true}}
    send(socket, {:send, taken})
    settle()
    assert state.() == "ready"
  end

  test "an online coding sandbox receives updated station_profiles when workspace accounts change",
       %{connection: connection} do
    {:ok, workload} =
      SalixStore.CodingSandboxes.create(%{
        tenant_id: connection.tenant_id,
        group_id: connection.group_id,
        conversation_id: "coding-" <> SystemsRuntime.Proc.uuid(),
        workspace: "comma:" <> connection.group_id,
        repo: %{"owner" => "acme", "name" => "api"}
      })

    {:ok, workload} =
      SalixStore.CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "invited" => true})}
      end)

    on_exit(fn -> delete_workload(workload) end)

    {:ok, token} =
      SalixStore.Compute.WorkloadCredential.issue_connect(workload.id, workload.generation)

    {:ok, socket} = Socket.start(token, self())
    on_exit(fn -> if Process.alive?(socket), do: Process.exit(socket, :kill) end)

    settle_receive({:coding_profiles, ^socket, initial})
    refute Enum.any?(initial, &(&1["profile"]["runtime"] == "claude"))

    {_account_id, claude_share} = account(connection.tenant_id, "live-claude")

    settle_receive({:coding_profiles, ^socket, updated})

    assert Enum.any?(
             updated,
             &(&1["id"] == claude_share and &1["profile"]["runtime"] == "claude")
           )
  end

  test "a sandbox whose profiles could not be read as it connected is sent them once they can be",
       %{connection: connection} do
    previous = SystemsRuntime.get_env(:salix_agent, :hosted_model_policy_mod)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, Policy)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :station_llm_test_policy)

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :hosted_model_policy_mod)
    end)

    # The billing store does not answer for 12 s, longer than the sandbox's
    # own attempts as it connects (about 3 s), as while the nodes restart.
    until = SystemsClock.monotonic_time(:millisecond) + 12_000

    SystemsRuntime.put_env(:salix_web, :station_llm_test_policy, fn ->
      if SystemsClock.monotonic_time(:millisecond) < until,
        do: {:error, :timeout},
        else: {:ok, %{"mode" => "unrestricted"}}
    end)

    {:ok, workload} =
      SalixStore.CodingSandboxes.create(%{
        tenant_id: connection.tenant_id,
        group_id: connection.group_id,
        conversation_id: "coding-" <> SystemsRuntime.Proc.uuid(),
        workspace: "comma:" <> connection.group_id,
        repo: %{"owner" => "acme", "name" => "api"}
      })

    {:ok, workload} =
      SalixStore.CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "invited" => true})}
      end)

    on_exit(fn -> delete_workload(workload) end)

    {:ok, token} =
      SalixStore.Compute.WorkloadCredential.issue_connect(workload.id, workload.generation)

    {:ok, socket} = Socket.start(token, self())
    on_exit(fn -> if Process.alive?(socket), do: Process.exit(socket, :kill) end)

    settle_receive({:coding_profiles, ^socket, profiles})
    assert Enum.any?(profiles, &(&1["profile"]["runtime"] == "codex"))
    assert SystemsClock.monotonic_time(:millisecond) >= until
  end

  test "account changes during a starting sandbox's initial profile push coalesce into a follow-up push",
       %{connection: connection} do
    {socket, state} = starting_sandbox!(connection)

    settle_receive({:coding_profiles_held, id, initial})
    assert length(initial) >= 1

    # Add an account while the initial push is still in flight; it must wait until the first push finishes.
    {_account_id, _share} = account(connection.tenant_id, "during-boot")
    settle()
    refute_received {:coding_profiles_held, _, _}

    send(socket, {:send, %{"type" => "response", "id" => id, "result" => %{"received" => true}}})
    settle_receive({:coding_profiles_held, second_id, _profiles})
    assert second_id != id

    send(
      socket,
      {:send, %{"type" => "response", "id" => second_id, "result" => %{"received" => true}}}
    )

    settle()
    assert state.() == "ready"
  end

  # A coding sandbox's Workload, starting, and its station connected with its
  # profiles held (`Socket`); with a reader of the Workload's state.
  defp starting_sandbox!(connection) do
    {selected, _share} = account(connection.tenant_id, "selected")

    {:ok, workload} =
      SalixStore.CodingSandboxes.create(%{
        tenant_id: connection.tenant_id,
        group_id: connection.group_id,
        conversation_id: "coding-" <> SystemsRuntime.Proc.uuid(),
        workspace: "comma:" <> connection.group_id,
        repo: %{"owner" => "acme", "name" => "api"},
        account_id: selected
      })

    {:ok, workload} =
      SalixStore.CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.put(w.spec, "invited", true)}
      end)

    on_exit(fn -> delete_workload(workload) end)
    state = fn -> SalixStore.Repo.get!(SalixStore.Compute.Workload, workload.id).spec["state"] end

    {:ok, token} =
      SalixStore.Compute.WorkloadCredential.issue_connect(workload.id, workload.generation)

    {:ok, socket} = Socket.start(token, self(), hold_profiles: true)
    on_exit(fn -> if Process.alive?(socket), do: Process.exit(socket, :kill) end)
    {socket, state}
  end

  defmodule Station do
    @moduledoc "The Cloud VM's station, answering an invite."
    def request(_run, "task.invite", params, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :station_llm_test_pid),
        {:invited, params["start"]}
      )

      {:ok, %{"session" => "ember:c-1"}}
    end
  end

  test "a managed Station uses the platform default for Codex and its cloud profile default for Claude",
       %{
         connection: connection
       } do
    SystemsRuntime.put_env(:salix_web, :station_tasks, connector: Station)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :station_tasks) end)

    invitation =
      Map.take(connection, [:tenant_id, :group_id, :device_id])
      |> Map.merge(%{conversation_id: "cnv_task", start: %{"requester" => "agt@agents.salix"}})

    assert {:ok, "ember:c-1"} = SalixWeb.StationTasks.invite(invitation)
    assert_received {:invited, %{"runtime" => "codex", "model" => "gpt-6-sol"}}

    claude = put_in(invitation, [:start, "runtime"], "claude")
    assert {:ok, "ember:c-1"} = SalixWeb.StationTasks.invite(claude)
    assert_received {:invited, %{"runtime" => "claude"} = start}
    refute Map.has_key?(start, "model")

    # A model it names is the station's to run.
    named = put_in(invitation, [:start, "model"], "gpt-5.5")
    assert {:ok, _} = SalixWeb.StationTasks.invite(named)
    assert_received {:invited, %{"model" => "gpt-5.5"}}
  end

  test "a coding sandbox's Task that names no model runs its runtime's default, not the platform model",
       %{connection: connection} do
    SystemsRuntime.put_env(:salix_web, :station_tasks, connector: Station)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :station_tasks) end)

    # Use the real Workload credential and its selected account before inviting it.
    {workload, _socket, _profiles} = coding_connection(connection)
    device = workload.spec["device_id"]

    invitation = %{
      tenant_id: connection.tenant_id,
      group_id: connection.group_id,
      device_id: device,
      conversation_id: workload.spec["conversation_id"],
      start: %{"requester" => "agt@agents.salix", "runtime" => "codex"}
    }

    assert {:ok, "ember:c-1"} = SalixWeb.StationTasks.invite(invitation)
    assert_received {:invited, start}
    assert start["runtime"] == "codex"
    refute Map.has_key?(start, "model")
  end

  test "an old sandbox connection cannot use the next generation's account or platform token", %{
    connection: connection
  } do
    {workload, socket, profiles} = coding_connection(connection)
    platform = Enum.find(profiles, &(&1["profile"]["runtime"] == "codex"))
    assert ask(platform["profile"]["key"], %{"input" => []}).status == 200
    assert_received {:provider, _, _, _}
    {account, share} = account(connection.tenant_id, "next")
    settle_receive({:coding_profiles, ^socket, _})
    settle()

    assert {:ok, _} =
             SalixStore.CodingSandboxes.update(workload.id, fn w ->
               {:ok, Map.put(w.spec, "state", "stopped")}
             end)

    assert {:ok, _} = SalixStore.CodingSandboxes.advance(workload.id, %{"account_id" => account})

    assert %{"type" => "error"} =
             socket_request(socket, "new-account", "share.get", %{"id" => share})

    assert ask(platform["profile"]["key"], %{"input" => []}).status == 401

    {:ok, device} =
      Registry.get_device(connection.tenant_id, connection.group_id, workload.spec["device_id"])

    assert {:error, _} =
             SalixEnv.Connector.Live.request(device["connector_run_id"], "exec", %{
               "command" => "echo blocked"
             })

    refute_received {:coding_command, "exec"}
    refute_received {:provider, _, _, _}
    current = SalixStore.Repo.get!(SalixStore.Compute.Workload, workload.id)

    {:ok, token} =
      SalixStore.Compute.WorkloadCredential.issue_connect(current.id, current.generation)

    {:ok, next_socket} = Socket.start(token, self())
    on_exit(fn -> if Process.alive?(next_socket), do: Process.exit(next_socket, :kill) end)
    settle_receive({:coding_profiles, ^next_socket, next_profiles})
    assert Enum.any?(next_profiles, &(&1["id"] == share))

    assert %{"type" => "response", "result" => %{"profile" => %{"key" => "sk-next"}}} =
             socket_request(next_socket, "new-generation", "share.get", %{"id" => share})
  end

  test "a profile request keeps the account restriction admitted before a concurrent replacement",
       %{
         connection: connection
       } do
    {workload, socket, _profiles} = coding_connection(connection)
    {next_account, next_share} = account(connection.tenant_id, "racing")
    settle_receive({:coding_profiles, ^socket, _})
    settle()
    handler = "station-account-snapshot-" <> SystemsRuntime.Proc.uuid()

    :ok =
      :telemetry.attach(
        handler,
        [:salix_store, :repo, :query],
        &__MODULE__.account_read_barrier/4,
        {self(), connection.tenant_id}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    send(
      socket,
      {:send,
       %{
         "type" => "request",
         "id" => "racing-account",
         "method" => "share.get",
         "params" => %{"id" => next_share}
       }}
    )

    settle_receive({:station_accounts_read, worker})

    assert {:ok, _} =
             SalixStore.CodingSandboxes.update(
               workload.id,
               fn w -> {:ok, Map.put(w.spec, "state", "stopped")} end
             )

    assert {:ok, _} =
             SalixStore.CodingSandboxes.advance(workload.id, %{"account_id" => next_account})

    send(worker, :continue_station_accounts)
    settle_receive({:coding_answer, "racing-account", answer})
    assert answer["type"] == "error"
  end

  def account_read_barrier(_event, _measurements, metadata, {parent, tenant}) do
    if match?([^tenant | _], metadata.params) and
         String.contains?(metadata.query, "FROM subscription_accounts") and
         String.contains?(metadata.query, "LIMIT 50") and
         Process.get(:station_accounts_barrier) != true do
      Process.put(:station_accounts_barrier, true)
      send(parent, {:station_accounts_read, self()})

      receive do
        :continue_station_accounts -> :ok
      end
    end
  end

  test "terminal sandbox connections receive no platform calls", %{
    connection: connection
  } do
    {workload, socket, profiles} = coding_connection(connection)
    platform = Enum.find(profiles, &(&1["profile"]["runtime"] == "codex"))

    assert {:ok, _} =
             SalixStore.CodingSandboxes.update(workload.id, fn w ->
               {:ok, Map.put(w.spec, "state", "ended")}
             end)

    assert %{"type" => "error"} = socket_request(socket, "stale-hello", "task.hello", %{})
    assert ask(platform["profile"]["key"], %{"input" => []}).status == 401
    refute_received {:provider, _, _, _}
  end

  test "a sandbox whose Workload disappeared never falls back to all workspace accounts", %{
    connection: connection
  } do
    {workload, socket, _} = coding_connection(connection)
    {_other_account, share} = account(connection.tenant_id, "unselected")
    settle_receive({:coding_profiles, ^socket, _})
    settle()
    allocation = SalixStore.Repo.get!(SalixStore.Compute.Allocation, workload.allocation_id)
    SalixStore.Repo.delete!(workload)
    SalixStore.Repo.delete!(allocation)

    SalixStore.Repo.delete!(
      SalixStore.Repo.get!(SalixStore.Compute.ProviderBinding, allocation.provider_binding_id)
    )

    SalixStore.Repo.delete!(SalixStore.CodingSandboxes.environment_of(workload))

    assert %{"type" => "error"} =
             socket_request(socket, "unselected", "share.get", %{"id" => share})
  end

  test "a proved Cloudflare connection cannot become unmanaged when its owner disappears", %{
    connection: connection
  } do
    {:ok, record, :created} =
      SalixStore.Compute.ensure_group_workload(%{
        "tenant_id" => connection.tenant_id,
        "group_id" => connection.group_id,
        "provider" => "cloudflare",
        "provider_resource_name" => "cf-llm-owner",
        "env_id" => SalixStore.RuntimeIds.cloud_vm_env_id(connection.group_id),
        "connector_id" => SalixStore.RuntimeIds.cloud_vm_connector_id(connection.group_id),
        "provider_spec" => %{"profile_key" => "station.default"},
        "device_id" => connection.device_id,
        "status" => "ready"
      })

    workload = SalixStore.Repo.get!(SalixStore.Compute.Workload, record["workload_id"])
    on_exit(fn -> delete_workload(workload) end)

    {:ok, token} =
      SalixStore.Compute.WorkloadCredential.issue_connect(workload.id, workload.generation)

    {:ok, socket} = Socket.start(token, self())
    on_exit(fn -> if Process.alive?(socket), do: Process.exit(socket, :kill) end)
    settle_receive({:coding_profiles, ^socket, [_platform]})
    {_id, share} = account(connection.tenant_id, "after-owner-deletion")
    settle_receive({:coding_profiles, ^socket, _})
    settle()
    delete_workload(workload)

    assert %{"type" => "error"} =
             socket_request(socket, "deleted-cf-owner", "share.get", %{"id" => share})
  end

  defp coding_connection(connection) do
    {selected, _share} = account(connection.tenant_id, "selected")
    conversation = "coding-" <> SystemsRuntime.Proc.uuid()

    {:ok, workload} =
      SalixStore.CodingSandboxes.create(%{
        tenant_id: connection.tenant_id,
        group_id: connection.group_id,
        conversation_id: conversation,
        workspace: "comma:" <> connection.group_id,
        repo: %{"owner" => "acme", "name" => "api"},
        account_id: selected
      })

    {:ok, workload} =
      SalixStore.CodingSandboxes.update(workload.id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "ready", "invited" => true})}
      end)

    on_exit(fn -> delete_workload(workload) end)

    previous = SystemsRuntime.get_env(:salix_web, :coding_github)
    SystemsRuntime.put_env(:salix_web, :coding_github, GitHub)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_web, :coding_github, previous),
        else: SystemsRuntime.delete_env(:salix_web, :coding_github)
    end)

    {:ok, token} =
      SalixStore.Compute.WorkloadCredential.issue_connect(workload.id, workload.generation)

    {:ok, socket} = Socket.start(token, self())
    on_exit(fn -> if Process.alive?(socket), do: Process.exit(socket, :kill) end)
    settle_receive({:coding_profiles, ^socket, profiles})
    assert Enum.count(profiles, &(&1["profile"]["runtime"] == "claude")) == 1
    {workload, socket, profiles}
  end

  defp delete_workload(workload) do
    repo = SalixStore.Repo
    repo.query!("DELETE FROM compute_workloads WHERE id=$1", [workload.id])

    repo.query!("DELETE FROM compute_allocations WHERE environment_id=$1", [
      workload.environment_id
    ])

    repo.query!("DELETE FROM compute_provider_bindings WHERE environment_id=$1", [
      workload.environment_id
    ])

    repo.query!("DELETE FROM compute_environments WHERE id=$1", [workload.environment_id])
  end

  defp socket_request(socket, id, method, params) do
    send(
      socket,
      {:send, %{"type" => "request", "id" => id, "method" => method, "params" => params}}
    )

    settle_receive({:coding_answer, ^id, answer})
    answer
  end

  defp account(tenant, name) do
    id = "managed-" <> name <> "-" <> Store.id()
    {:ok, sealed} = Store.seal(tenant, id, %{"api_key" => "sk-" <> name})

    {:ok, _} =
      Store.create(tenant, %{
        "id" => id,
        "name" => name,
        "credential" => "api_key",
        "source" => "anthropic",
        "disabled" => false,
        "credentials" => sealed,
        "endpoint" => "https://api.anthropic.com",
        "protocol" => "anthropic",
        "auth" => "api_key"
      })

    digest =
      :crypto.hash(:sha256, tenant <> ":" <> id) |> Base.encode32(case: :lower, padding: false)

    {id, "sh-" <> binary_part(digest, 0, 24)}
  end

  defp ask(key, body) do
    conn =
      conn(:post, "/v1/station-llm/responses", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")

    conn = if key, do: put_req_header(conn, "authorization", "Bearer " <> key), else: conn
    SalixWeb.Router.call(conn, SalixWeb.Router.init([]))
  end

  defp connect!(tenant, group, device) do
    transport_id = "station-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, ^transport_id, record} =
      Registry.connect(
        "test-node",
        %{
          "tenant_id" => tenant,
          "group_id" => group,
          "device_id" => device,
          "connector_id" => "connector-" <> transport_id,
          "name" => "Cloud VM"
        },
        transport_id: transport_id
      )

    record["connector_run_id"]
  end

  defp start_provider! do
    SalixIM.TestSupport.BanditServer.start!(fn p ->
      {Bandit, plug: Provider, port: p, ip: {127, 0, 0, 1}}
    end)
  end
end
