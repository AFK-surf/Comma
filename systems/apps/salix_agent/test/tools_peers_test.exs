defmodule SalixAgent.ToolsPeersTest do
  @moduledoc """
  Remote-environment tools (`SalixAgent.Tools.Peers`) against the
  Fake S3 backend: `env.exec` / `env.computer_use` /
  `device.list` through both an in-test
  `SalixAgent.EnvDispatch` implementation and the `None` default error path.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.{ToolDisclosure, Tools}
  alias SalixAgent.Tools.Peers

  defmodule FakeDispatch do
    @moduledoc false
    @behaviour SalixAgent.EnvDispatch

    @impl true
    def list_devices(_agent_id, opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:device_page_requested, opts})

      {:ok,
       %{
         devices: [%{"device_id" => "device-laptop", "name" => "Laptop", "status" => "connected"}],
         next_cursor: "next-page"
       }}
    end

    @impl true
    def list_envs(_agent_id) do
      {:ok,
       [
         %{
           "environment_id" => "laptop",
           "alias" => "laptop",
           "name" => "Laptop",
           "status" => "connected",
           "description" => "a developer laptop",
           "memory_path" => "/memory/environments/laptop.md",
           "os" => "darwin",
           "arch" => "arm64"
         },
         %{
           "environment_id" => "cloud-vm",
           "alias" => "cloud-vm",
           "name" => "Cloud VM",
           "status" => "connected",
           "persistence_scope" => "connector root files restore; processes do not"
         },
         %{
           "environment_id" => "comma-disabled",
           "alias" => "comma-client",
           "name" => "Comma Client",
           "status" => "permission_required",
           "requires_permission" => true,
           "permission_message" =>
             "Comma Full Access is off. Ask the user to enable Full Access in Comma Settings > General, then retry."
         }
       ]}
    end

    @impl true
    def device_owner(_agent_id, "device-owned-u1"), do: {:ok, "usr_1"}
    def device_owner(_agent_id, "device-owned-u2"), do: {:ok, "usr_2"}
    def device_owner(_agent_id, "device-laptop"), do: {:ok, nil}
    def device_owner(_agent_id, _device_id), do: {:error, :not_found}

    @impl true
    def get_device(_agent_id, "device-laptop" = id) do
      send(self(), {:get_device, id})

      {:ok,
       %{
         "device_id" => id,
         "environments" =>
           Enum.map(["vfs", "", nil, "laptop", "laptop"], &%{"environment_id" => &1}),
         "name" => "Laptop",
         "status" => "connected",
         "device_runtimes" => []
       }}
    end

    def get_device(_agent_id, "dev-sbx-task") do
      {:ok,
       %{"device_id" => "dev-sbx-task", "environments" => [%{"environment_id" => "sbx-task"}]}}
    end

    # A computer added through Add computer: its environment ids are hashes.
    def get_device(_agent_id, "dev_added") do
      {:ok,
       %{
         "device_id" => "dev_added",
         "environments" => [
           %{"environment_id" => "env-3f9a", "status" => "connected"},
           %{"environment_id" => "env-offline", "status" => "disconnected"}
         ]
       }}
    end

    def get_device(_agent_id, "dev_idle"),
      do: {:ok, %{"device_id" => "dev_idle", "environments" => []}}

    def get_device(_agent_id, "dev_offline") do
      {:ok,
       %{
         "device_id" => "dev_offline",
         "name" => "Office Mac",
         "status" => "disconnected",
         "environments" => [%{"environment_id" => "mac", "status" => "disconnected"}]
       }}
    end

    def get_device(_agent_id, "dev_waking") do
      {:ok,
       %{
         "device_id" => "dev_waking",
         "name" => "Cloud VM",
         "status" => "waking",
         "environments" => [%{"environment_id" => "cloud-vm", "status" => "disconnected"}]
       }}
    end

    def get_device(_agent_id, "dev_offline_unnamed"),
      do:
        {:ok,
         %{"device_id" => "dev_offline_unnamed", "status" => "disconnected", "environments" => []}}

    # A still.fail station: a whole still.fail workspace, with no command environment.
    def get_device(_agent_id, "dev_stillfail"),
      do:
        {:ok,
         %{"device_id" => "dev_stillfail", "device_kind" => "stillfail", "environments" => []}}

    def get_device(_agent_id, "device-owned-u1") do
      {:ok,
       %{
         "device_id" => "device-owned-u1",
         "name" => "User 1 Mac",
         "status" => "connected",
         "owner_user_id" => "usr_1",
         "device_runtimes" => []
       }}
    end

    def get_device(_agent_id, "device-owned-u2" = id) do
      send(self(), {:get_device, id})

      {:ok,
       %{
         "device_id" => "device-owned-u2",
         "name" => "User 2 Mac",
         "status" => "connected",
         "owner_user_id" => "usr_2",
         "device_runtimes" => []
       }}
    end

    # Computers for an env.computer_use call that omits environment.
    def get_device(_agent_id, "dev_cua" <> _ = id) do
      send(self(), {:get_device, id})
      cua = %{"computer_use_tool" => true}

      envs =
        case id do
          "dev_cua_one" ->
            [%{"environment_id" => "shell"}, %{"environment_id" => "desk", "capabilities" => cua}]

          "dev_cua_none" ->
            [%{"environment_id" => "shell", "capabilities" => %{"computer_use_tool" => false}}]

          "dev_cua_two" ->
            [
              %{"environment_id" => "a", "capabilities" => cua},
              %{"environment_id" => "b", "capabilities" => cua}
            ]
        end

      {:ok, %{"device_id" => id, "environments" => envs}}
    end

    def get_device(_agent_id, "lookup-failed"), do: {:error, :timeout}

    def get_device(_agent_id, "station:" <> _ = id) do
      send(self(), {:get_device, id})
      {:error, :not_found}
    end

    def get_device(_agent_id, _device_id), do: {:error, :not_found}

    @impl true
    def exec(_agent_id, %{device_id: "dev-sbx-task", environment_id: "sbx-task"}, cmd, _opts) do
      {:ok, %{"status" => "completed", "exit_code" => 0, "stdout" => "self: " <> cmd}}
    end

    def exec(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, cmd, opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:forwarded_env, opts["env"]})

      {:ok,
       %{
         "status" => "completed",
         "exit_code" => 0,
         "stdout" => "ran: " <> cmd,
         "stderr" => "",
         "description" => opts["description"],
         "timeout" => opts["timeout"],
         # Echo the full forwarded opts so tests can assert what the
         # connector would actually see (env injected, credential_env absent).
         "forwarded_opts" => opts
       }}
    end

    def exec(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "cloud-vm"},
          "interrupt",
          _opts
        ) do
      {:error,
       %{
         "error_class" => "vm_call_interrupted",
         "message" => "VM call interrupted",
         "retryable" => true,
         "env_id" => "cloud-vm-env",
         "sandbox_id" => "sandbox-1",
         "connection_generation" => 42
       }}
    end

    def exec(_agent_id, %{device_id: "device-laptop", environment_id: "cloud-vm"}, "wake", _opts) do
      {:error, {:vm_waking, %{"retry_after_ms" => 1_000, "env_id" => "cloud-vm-env"}}}
    end

    def exec(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "cloud-vm"},
          "maintenance",
          _opts
        ) do
      {:error,
       {:vm_service_upgrading,
        %{"retry_after_ms" => 2_000, "maintenance_id" => "maint-1", "env_id" => "cloud-vm-env"}}}
    end

    def exec(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "comma-disabled"},
          _cmd,
          _opts
        ) do
      {:error,
       {:permission_required,
        "Comma Full Access is off. Ask the user to enable Full Access in Comma Settings > General, then retry."}}
    end

    def exec(_agent_id, _env, _cmd, _opts), do: {:error, :no_environment}

    @impl true
    def computer_use(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          %{"thinking" => "fail_timeout"} = payload
        ) do
      send(self(), {:computer_use_payload, payload})
      {:ok, %{"ok" => false, "error" => "connector request timed out"}}
    end

    def computer_use(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          %{"thinking" => "fail_busy_other_session"} = payload
        ) do
      send(self(), {:computer_use_payload, payload})
      {:ok, %{"ok" => false, "error" => "Computer Use is busy with another session"}}
    end

    def computer_use(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          %{"thinking" => "fail_user_took_control"} = payload
        ) do
      send(self(), {:computer_use_payload, payload})
      {:ok, %{"ok" => false, "error" => "user_took_control: paused by user"}}
    end

    def computer_use(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          %{"thinking" => "fail_end"} = payload
        ) do
      send(self(), {:computer_use_payload, payload})
      {:ok, %{"ok" => false, "error" => "daemon busy"}}
    end

    def computer_use(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          %{"thinking" => "echo payload"} = payload
        ) do
      send(self(), {:computer_use_payload, payload})
      {:ok, %{"ok" => true, "result" => "echoed"}}
    end

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, %{
          "action" => "screenshot"
        }),
        do:
          {:ok,
           %{
             "ok" => true,
             "image_path" => "capture-example.png",
             "image_content_type" => "image/png",
             "image_width" => 800,
             "image_height" => 600,
             "image_size_bytes" => 1234
           }}

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, %{
          "action" => "get_app_state",
          "args" => %{"app" => "Notes"}
        }),
        do:
          {:ok,
           %{
             "ok" => true,
             "auto_started" => true,
             "help" => "use snapshot then click",
             "text" => "Computer Use state (ComputerUseNext Snapshot: s2)",
             "image_path" => "capture-state.jpg",
             "image_content_type" => "image/jpeg",
             "image_width" => 1536,
             "image_height" => 288,
             "image_size_bytes" => 4321
           }}

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, %{
          "action" => "get_app_state"
        }),
        do:
          {:ok,
           %{
             "ok" => true,
             "text" => "Computer Use state (ComputerUseNext Snapshot: s1)",
             "image_path" => "capture-state.png",
             "image_content_type" => "image/png",
             "image_width" => 800,
             "image_height" => 600,
             "image_size_bytes" => 1234
           }}

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, %{
          "action" => "boom"
        }),
        do: {:ok, %{"ok" => false, "error" => "daemon exploded"}}

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, %{
          "action" => "script"
        }),
        do:
          {:ok,
           %{
             "ok" => false,
             "error" => "cua.click failed: elementNotFound 9",
             "text" =>
               Jason.encode!(%{
                 "ok" => false,
                 "error" => "cua.click failed: elementNotFound 9",
                 "logs" => ["step 1 done"],
                 "calls" => 2,
                 "last_snapshot_id" => "s2"
               })
           }}

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, %{
          "action" => "start"
        }),
        do:
          {:ok,
           %{
             "ok" => true,
             "mode" => "background",
             "help" => "use snapshot then click",
             "message" => "session started"
           }}

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, %{
          "action" => "raw_echo_with_inline"
        }),
        do:
          {:ok,
           %{
             "ok" => true,
             "custom" => "ok",
             "inline_image_base64" => "U0VDUkVUX0JBU0U2NA==",
             "image_base64" => "U0VDUkVUX1JFQURfSU1BR0U="
           }}

    def computer_use(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          %{"action" => "end", "session_scope" => "direct-screen:" <> _} = payload
        ) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:computer_use_payload, payload})
      {:ok, %{"ok" => true, "result" => "ended"}}
    end

    def computer_use(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, payload),
      do:
        {:ok,
         %{
           "ok" => true,
           "result" => "did #{payload["action"]} (thinking: #{payload["thinking"]})"
         }}

    def computer_use(_agent_id, %{device_id: "dev_cua_one", environment_id: "desk"}, payload) do
      send(self(), {:computer_use_payload, payload})
      {:ok, %{"ok" => true, "result" => "desk"}}
    end

    def computer_use(_agent_id, _env, _payload), do: {:error, :no_environment}

    @impl true
    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-host"},
          payload
        ),
        do: {:ok, Map.merge(%{"ok" => true, "image_data" => "private-image"}, payload)}

    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-timeout"},
          _payload
        ),
        do: {:error, :timeout}

    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-disconnected"},
          _payload
        ),
        do: {:error, :disconnected}

    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-profile-required"},
          _payload
        ),
        do: {:error, :android_profile_required}

    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-profile-not-allowed"},
          _payload
        ),
        do: {:error, :android_profile_not_allowed}

    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-profile-unavailable"},
          _payload
        ),
        do: {:error, :android_profile_unavailable}

    # A computer's own phone (device mode): a start without Salix's consent is refused.
    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-own"},
          %{"action" => "start"} = payload
        ) do
      if payload["consent"] == true,
        do: {:ok, %{"ok" => true, "lease_id" => "lease-1"}},
        else:
          {:ok,
           %{
             "ok" => false,
             "error_code" => "android_consent_required",
             "target" => payload["target"],
             "title" => "Pixel 8 · Android 15"
           }}
    end

    def android(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "android-own"},
          %{"action" => "observe"}
        ),
        do:
          {:ok,
           %{
             "ok" => true,
             "observation_id" => 1,
             "image_path" => "capture-phone.png",
             "image_content_type" => "image/png",
             "image_size_bytes" => 10,
             "image_width" => 1080,
             "image_height" => 2400,
             "locked" => false
           }}

    def android(_agent_id, _env, _payload), do: {:error, :android_not_authorized}

    # A computer's own simulator: a start without Salix's consent is refused; a station from
    # before has no simulators to offer.
    @impl true
    def screen(_agent_id, %{environment_id: "sim-old"}, _payload),
      do: {:error, :screen_capability_missing}

    def screen(_agent_id, %{environment_id: "sim-mac"}, %{"action" => "start"} = payload) do
      if payload["consent"] == true,
        do: {:ok, %{"ok" => true, "lease_id" => "lease-sim"}},
        else:
          {:ok,
           %{
             "ok" => false,
             "error_code" => "screen_consent_required",
             "target" => payload["target"],
             "title" => "iPhone 17 Pro · iOS 27.2"
           }}
    end

    def screen(_agent_id, %{environment_id: "sim-mac"}, %{"action" => "tap"}),
      do:
        {:ok,
         %{
           "ok" => false,
           "error_code" => "screen_held_by_person",
           "error" => "a person is driving this simulator in Comma now"
         }}

    def screen(_agent_id, %{environment_id: "sim-mac"}, %{"action" => "observe"}),
      do:
        {:ok,
         %{
           "ok" => true,
           "observation_id" => 1,
           "image_path" => "capture-sim.png",
           "image_content_type" => "image/png",
           "image_size_bytes" => 10,
           "image_width" => 1206,
           "image_height" => 2622
         }}

    @impl true
    def request(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          "screen_links",
          %{}
        ) do
      {:ok,
       %{
         "device_id" => "device-laptop",
         "screens" => [
           %{
             "link" =>
               "comma:screen/device-laptop/simulator%3A0702F8CC-2E2A-4D0A-8401-C37FA01E1646",
             "kind" => "simulator",
             "title" => "iPhone 17 Pro · iOS 27.2"
           }
         ],
         "bootable_simulators" => [],
         "startable_avds" => []
       }}
    end

    # A station from before `screen_links`, as the connector answers it.
    def request(_agent_id, %{device_id: "device-old"}, "screen_links", _params),
      do: {:error, "screen_links: unknown method: screen_links"}

    def request(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          "find_files",
          params
        ) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:find_files_requested, params})

      {:ok,
       %{
         "ok" => true,
         "files" => [
           %{
             "path" => "/Users/lin/report.pdf",
             "name" => "report.pdf",
             "size_bytes" => 4096,
             "modified_at_ms" => 1_750_000_000_000,
             "ext" => "pdf",
             "kind" => "document"
           }
         ],
         "truncated" => false,
         "timed_out" => false,
         "source" => "spotlight"
       }}
    end

    def request(_agent_id, %{device_id: "device-old"}, "find_files", _params),
      do: {:error, "find_files: unknown method: find_files"}

    def request(_agent_id, %{device_id: "device-read-refused"}, "find_files", _params),
      do:
        {:error,
         ~s(find_files: method "find_files" is not permitted for a local_file_read station)}

    def request(_agent_id, %{device_id: "device-read-refused-hyphen"}, "find_files", _params),
      do:
        {:error,
         ~s(find_files: method "find_files" is not permitted for a local-file-read station)}

    def request(_agent_id, %{device_id: "device-owned-u1"}, "find_files", _params),
      do: {:ok, %{"matches" => [], "truncated" => false, "backend" => "spotlight"}}

    def request(_agent_id, %{device_id: "device-owned-u2"}, "find_files", _params),
      do: {:ok, %{"matches" => [], "truncated" => false, "backend" => "spotlight"}}

    def request(_agent_id, _env, _method, _params), do: {:error, :no_environment}

    @impl true
    def process_list(_agent_id, _env), do: {:error, :no_environment}

    @impl true
    def process_write(_agent_id, _env, _process_name, _data, _opts),
      do: {:error, :no_environment}

    @impl true
    def process_tail(_agent_id, _env, _process_name, _opts), do: {:error, :no_environment}

    @impl true
    def read_stream(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, path) do
      body = "streamed #{path}"
      {:ok, [body], byte_size(body)}
    end

    def read_stream(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "cloud-vm"},
          "/interrupt"
        ) do
      {:error,
       %{
         "error_class" => "vm_call_interrupted",
         "message" => "VM call interrupted",
         "retryable" => true,
         "env_id" => "cloud-vm-env",
         "sandbox_id" => "sandbox-1",
         "connection_generation" => 42
       }}
    end

    def read_stream(_agent_id, %{device_id: "device-laptop", environment_id: "cloud-vm"}, "/wake") do
      {:error, {:vm_waking, %{"retry_after_ms" => 1_000, "env_id" => "cloud-vm-env"}}}
    end

    def read_stream(_agent_id, _env, _path), do: {:error, :no_environment}

    @impl true
    def write_stream(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          _path,
          stream
        ) do
      body = IO.iodata_to_binary(Enum.to_list(stream))
      {:ok, %{"size" => byte_size(body)}}
    end

    def write_stream(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "cloud-vm"},
          "/interrupt",
          _stream
        ) do
      {:error,
       %{
         "error_class" => "vm_call_interrupted",
         "message" => "VM call interrupted",
         "retryable" => true,
         "env_id" => "cloud-vm-env",
         "sandbox_id" => "sandbox-1",
         "connection_generation" => 42
       }}
    end

    def write_stream(_agent_id, _env, _path, _stream), do: {:error, :no_environment}
  end

  defmodule OAuthStubStore do
    @moduledoc false
    @behaviour SalixAgent.OAuthStore

    defp cfg, do: SystemsRuntime.get_env(:salix_agent, :oauth_store_stub, %{})

    @impl true
    def agent_oauth_context(_agent_id) do
      case cfg()[:context] do
        nil -> {:error, :agent_not_found}
        ctx -> {:ok, ctx}
      end
    end

    @impl true
    def provider_app(tenant, provider) do
      case get_in(cfg(), [:provider_apps, {tenant, provider}]) do
        nil -> {:error, :not_configured}
        app -> {:ok, app}
      end
    end

    @impl true
    def bindings_for_group(_group_id), do: {:ok, cfg()[:bindings] || []}

    @impl true
    def public_base_url, do: cfg()[:base_url]

    @impl true
    def delete_binding(_tenant, _group_id, _binding_id), do: :ok
  end

  defmodule FakeOAuthAdapter do
    @moduledoc false
    def refresh(_app, _conn) do
      {:ok,
       %{
         "access_token" => "tok-refreshed",
         "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
         # blank/empty refresh fields must be dropped, preserving the
         # authorization-time values (willow token_type/scopes carry-over)
         "refresh_token" => nil,
         "token_type" => "",
         "scopes" => []
       }}
    end

    def resolve_credential_value(conn, "access_token"), do: {:ok, conn["access_token"]}

    def resolve_credential_value(_conn, value),
      do: {:error, "unsupported credential value #{value}"}

    def validate_credential_value(_value, _scopes), do: :ok
    def default_env_var, do: "GH_TOKEN"
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev = SystemsRuntime.get_env(:salix_store, :s3_backend)
    # Capture and RESTORE (not delete) the dispatcher: in the umbrella's shared
    # test VM another app (salix_web) configures a real dispatcher at boot;
    # deleting it would clobber that for tests that run later.
    prev_dispatch = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
    prev_group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    SystemsRuntime.delete_env(:salix_agent, :env_dispatch)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:salix_store, :s3_backend, prev)
      restore_dispatch(prev_dispatch)
      restore_env(:group_context_mod, prev_group_context)
    end)

    agent = SalixAgent.TestSupport.new_agent_id()

    ctx =
      %{agent_id: agent}
      |> SalixAgent.TestSupport.with_plugin_projection()

    {:ok, agent: agent, ctx: ctx}
  end

  defp with_fake_dispatch do
    prev = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
    SystemsRuntime.put_env(:salix_agent, :env_dispatch, FakeDispatch)
    on_exit(fn -> restore_dispatch(prev) end)
  end

  defp restore_dispatch(nil), do: SystemsRuntime.delete_env(:salix_agent, :env_dispatch)
  defp restore_dispatch(mod), do: SystemsRuntime.put_env(:salix_agent, :env_dispatch, mod)

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)

  # ---- defs ----

  # ---- device discovery ----

  test "device.screens returns the station's links, and an older station says it cannot", %{
    ctx: ctx
  } do
    with_fake_dispatch()

    assert %{"result" => %{"screens" => [%{"link" => link, "kind" => "simulator"}]}} =
             Jason.decode!(
               Peers.screens(%{"device_id" => "device-laptop", "environment" => "laptop"}, ctx)
             )

    assert link == "comma:screen/device-laptop/simulator%3A0702F8CC-2E2A-4D0A-8401-C37FA01E1646"

    assert_raise RuntimeError, ~r/^screens_unsupported: .*update Comma/, fn ->
      Peers.screens(%{"device_id" => "device-old", "environment" => "mac"}, ctx)
    end

    assert_raise RuntimeError, ~r/'environment' is required/, fn ->
      Peers.screens(%{"device_id" => "device-laptop"}, ctx)
    end
  end

  test "device.find_files resolves only one distinct non-VFS environment", %{ctx: ctx} do
    with_fake_dispatch()
    voice = Map.put(ctx, :trusted_origins, [app_ws_origin("usr_1")])

    for args <- [%{}, %{"environment" => ""}] do
      Peers.find_files(Map.put(args, "device_id", "device-laptop"), voice)
      assert_received {:get_device, "device-laptop"}
      assert_received {:find_files_requested, %{}}
      refute_received {:get_device, _}
    end

    assert_raise RuntimeError,
                 ~s|tool "device.find_files": device dev_idle has no environment|,
                 fn ->
                   Peers.find_files(%{"device_id" => "dev_idle"}, ctx)
                 end

    assert_raise RuntimeError,
                 ~s|tool "device.find_files": device dev_added has several environments (env-3f9a, env-offline); pass environment|,
                 fn -> Peers.find_files(%{"device_id" => "dev_added"}, ctx) end

    assert_raise RuntimeError,
                 ~r/tool "device.find_files": device missing is not in this workspace/,
                 fn ->
                   Peers.find_files(%{"device_id" => "missing"}, ctx)
                 end
  end

  test "device.find_files validates params, dispatches find_files, and rejects station targets or older stations",
       %{ctx: ctx} do
    with_fake_dispatch()

    assert %{
             "result" => %{
               "ok" => true,
               "source" => "spotlight",
               "files" => [%{"name" => "report.pdf", "kind" => "document"}]
             }
           } =
             Jason.decode!(
               Peers.find_files(
                 %{
                   "device_id" => "device-laptop",
                   "environment" => "laptop",
                   "query" => "  report  ",
                   "kind" => "document",
                   "recent_hours" => 24,
                   "limit" => 5
                 },
                 ctx
               )
             )

    settle_receive(
      {:find_files_requested,
       %{"query" => "report", "kind" => "document", "recent_hours" => 24, "limit" => 5}}
    )

    refute_received {:get_device, _}

    for args <- [%{}, %{"environment" => "station:st-1"}] do
      assert_raise RuntimeError, ~r/^find_files_unsupported: .*does not support/, fn ->
        Peers.find_files(Map.put(args, "device_id", "station:st-1"), ctx)
      end
    end

    refute_received {:get_device, _}

    assert_raise RuntimeError, ~r/^find_files_unsupported: .*update Comma/, fn ->
      Peers.find_files(%{"device_id" => "device-old", "environment" => "mac"}, ctx)
    end

    for refused_id <- ["device-read-refused", "device-read-refused-hyphen"] do
      assert_raise RuntimeError,
                   ~r/^find_files_unavailable: .*Read or Full.*update Comma.*Full access is not required/,
                   fn ->
                     Peers.find_files(
                       %{"device_id" => refused_id, "environment" => "mac"},
                       ctx
                     )
                   end
    end

    for bad <- [
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "query" => String.duplicate("a", 161)
          },
          %{"device_id" => "device-laptop", "environment" => "laptop", "kind" => "binary"},
          %{"device_id" => "device-laptop", "environment" => "laptop", "recent_hours" => 0},
          %{"device_id" => "device-laptop", "environment" => "laptop", "limit" => 21}
        ] do
      assert_raise RuntimeError, fn -> Peers.find_files(bad, ctx) end
    end
  end

  test "device discovery forwards a bounded page and opaque cursor", %{ctx: ctx} do
    with_fake_dispatch()

    assert %{"devices" => [%{"device_id" => "device-laptop"}], "next_cursor" => "next-page"} =
             Jason.decode!(Peers.list_devices(%{}, ctx))

    settle_receive({:device_page_requested, [limit: 20]})
    Peers.list_devices(%{"limit" => 1, "cursor" => "next-page"}, ctx)
    settle_receive({:device_page_requested, [limit: 1, cursor: "next-page"]})

    assert_raise RuntimeError, ~r/limit must be/, fn ->
      Peers.list_devices(%{"limit" => 101}, ctx)
    end

    settle_refute_receive({:device_page_requested, _})
  end

  # ---- Copy ----

  for {name, tool, args, error_class} <- [
        {"copy VM lifecycle tuple errors are failed runtime tool results", "env.copy",
         %{
           "src_device_id" => "device-laptop",
           "src_environment" => "cloud-vm",
           "src_path" => "/wake",
           "dst_environment" => "vfs",
           "dst_path" => "/out"
         }, "vm_waking"},
        {"exec VM interruption is a failed runtime tool result", "env.exec",
         %{
           "device_id" => "device-laptop",
           "environment" => "cloud-vm",
           "command" => "interrupt",
           "description" => "interrupt"
         }, "vm_call_interrupted"},
        {"exec VM waking is a failed runtime tool result", "env.exec",
         %{
           "device_id" => "device-laptop",
           "environment" => "cloud-vm",
           "command" => "wake",
           "description" => "wake"
         }, "vm_waking"},
        {"exec VM maintenance is a failed runtime tool result", "env.exec",
         %{
           "device_id" => "device-laptop",
           "environment" => "cloud-vm",
           "command" => "maintenance",
           "description" => "maintenance"
         }, "vm_service_upgrading"}
      ] do
    test name, %{ctx: ctx} do
      with_fake_dispatch()

      [result] =
        Tools.execute(
          [
            %{
              "id" => "vm-failure",
              "name" => unquote(tool),
              "args" => unquote(Macro.escape(args))
            }
          ],
          worker_tool_ctx(ctx)
        )

      assert result.error == true
      assert result.status == "error"
      assert result.error_class == unquote(error_class)
      assert Jason.decode!(result.content)["error_class"] == unquote(error_class)
    end
  end

  # ---- Exec ----

  test "exec dispatches through the seam and returns the result map", %{ctx: ctx} do
    with_fake_dispatch()

    out =
      Peers.exec(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "command" => "echo hi",
          "description" => "say hi",
          "timeout" => 5
        },
        ctx
      )

    decoded = Jason.decode!(out)
    assert decoded["stdout"] == "ran: echo hi"
    assert decoded["exit_code"] == 0
    assert decoded["description"] == "say hi"
    assert decoded["timeout"] == 5
  end

  test "an env tool that reaches no environment says whether the device or its environment is wrong",
       %{ctx: ctx} do
    with_fake_dispatch()

    exec = fn device_id, environment ->
      Peers.exec(
        %{
          "device_id" => device_id,
          "environment" => environment,
          "command" => "expense-cli list",
          "description" => "list expenses"
        },
        ctx
      )
    end

    assert_raise RuntimeError,
                 ~s|tool "env.exec": device dev_added has no environment "station"; its environments: env-3f9a, env-offline|,
                 fn -> exec.("dev_added", "station") end

    assert_raise RuntimeError,
                 ~s|tool "env.process_list": device dev_added has no environment "station"; its environments: env-3f9a, env-offline|,
                 fn ->
                   Peers.process_list(
                     %{"device_id" => "dev_added", "environment" => "station"},
                     ctx
                   )
                 end

    assert_raise RuntimeError,
                 ~r/device dev_idle has no environment "station"; it has no environment connected/,
                 fn ->
                   exec.("dev_idle", "station")
                 end

    assert_raise RuntimeError, ~r/device dev_gone is not in this workspace; device.list/, fn ->
      exec.("dev_gone", "station")
    end

    # A still.fail station runs no command: the error leads to its Tasks and chats instead.
    assert_raise RuntimeError,
                 ~r/device dev_stillfail is a connected still.fail workspace.*runs_on \{"kind":"station"/s,
                 fn -> exec.("dev_stillfail", "279b3c8e") end

    # Wrong environment on a non-connected device still lists its available environments.
    assert_raise RuntimeError,
                 ~s|tool "env.exec": device dev_waking has no environment "wrong-env"; its environments: cloud-vm|,
                 fn -> exec.("dev_waking", "wrong-env") end

    # Non-connected devices with a matching environment report their connection status instead of not_installed.
    assert_raise RuntimeError,
                 ~s|tool "env.exec": device dev_offline (Office Mac) is not connected (status: disconnected); check its connection or wake it before retrying|,
                 fn -> exec.("dev_offline", "mac") end

    assert_raise RuntimeError,
                 ~s|tool "env.exec": device dev_waking (Cloud VM) is not connected (status: waking); check its connection or wake it before retrying|,
                 fn -> exec.("dev_waking", "cloud-vm") end

    # Non-connected devices with no environments report both status and absence of environments.
    assert_raise RuntimeError,
                 ~s|tool "env.exec": device dev_offline_unnamed is not connected (status: disconnected) and has no available environments; check its connection or setup before retrying|,
                 fn -> exec.("dev_offline_unnamed", "mac") end

    # The right environment, not connected now, or a failed lookup: not connected.
    for {device_id, environment} <- [{"dev_added", "env-offline"}, {"lookup-failed", "station"}] do
      assert_raise RuntimeError,
                   ~s|tool "env.exec" unavailable (not_installed): no environment connected|,
                   fn -> exec.(device_id, environment) end
    end
  end

  # ---- Exec credential_env (willow exec.go + internal/oauth/resolver.go) ----

  @oauth_envs [:oauth_store_mod, :oauth_store_stub, :oauth_adapters_fn, :oauth_refresher_fn]

  defp with_oauth_seams(bindings) do
    prev = Map.new(@oauth_envs, fn k -> {k, SystemsRuntime.get_env(:salix_agent, k)} end)

    SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, OAuthStubStore)

    SystemsRuntime.put_env(:salix_agent, :oauth_store_stub, %{
      context: %{tenant: "t1", group_id: "g1"},
      bindings: bindings,
      provider_apps: %{{"t1", "github"} => %{"client_id" => "cid", "client_secret" => "sec"}}
    })

    SystemsRuntime.put_env(:salix_agent, :oauth_adapters_fn, fn
      "github" -> {:ok, FakeOAuthAdapter}
      _ -> {:error, :unsupported_provider}
    end)

    on_exit(fn ->
      for {k, v} <- prev do
        if v,
          do: SystemsRuntime.put_env(:salix_agent, k, v),
          else: SystemsRuntime.delete_env(:salix_agent, k)
      end
    end)
  end

  defp github_binding do
    %{
      "binding_id" => "b1",
      "provider" => "github",
      "alias" => "work",
      "connection_id" => "conn-cred-1",
      "status" => "active",
      "provider_account_name" => "octocat",
      "scopes" => ["repo"]
    }
  end

  defp seed_connection(record) do
    :ok = SalixStore.OAuth.put("conn-cred-1", record)
  end

  defp exec_with_credential_env(ctx, credential_env) do
    Peers.exec(
      %{
        "device_id" => "device-laptop",
        "environment" => "laptop",
        "command" => "gh repo list",
        "description" => "list repos",
        "credential_env" => credential_env
      },
      ctx
    )
  end

  @gh_entry %{
    "env_var" => "GH_TOKEN",
    "provider" => "github",
    "alias" => "work",
    "value" => "access_token"
  }

  test "exec on self runs on the sandbox the call came through, and only from one", %{ctx: ctx} do
    with_fake_dispatch()

    args = %{
      "device_id" => "self",
      "environment" => "self",
      "command" => "ls",
      "description" => "list"
    }

    assert Jason.decode!(Peers.exec(args, Map.put(ctx, :station_device_id, "dev-sbx-task")))[
             "stdout"
           ] == "self: ls"

    assert_raise RuntimeError, ~r/own sandbox/, fn -> Peers.exec(args, ctx) end

    assert_raise RuntimeError, ~r/no other device_id/, fn ->
      Peers.exec(
        Map.put(args, "device_id", "device-laptop"),
        Map.put(ctx, :station_device_id, "dev-sbx-task")
      )
    end
  end

  test "exec resolves credential_env into env and strips the references", %{ctx: ctx} do
    with_fake_dispatch()
    with_oauth_seams([github_binding()])

    seed_connection(%{
      "provider" => "github",
      "access_token" => "tok-live",
      "expires_at" => SystemsClock.system_time(:millisecond) + 3_600_000,
      "status" => "active",
      "scopes" => ["repo"]
    })

    decoded = Jason.decode!(exec_with_credential_env(ctx, [@gh_entry]))
    forwarded = decoded["forwarded_opts"]

    assert_received {:forwarded_env, %{"GH_TOKEN" => "tok-live"}}
    # What the command prints reaches the model with the credential taken out.
    assert forwarded["env"] == %{"GH_TOKEN" => "[redacted credential]"}
    refute Map.has_key?(forwarded, "credential_env")
    # untouched still-fresh connection: no refresh write happened
    assert {:ok, conn} = SalixStore.OAuth.get("conn-cred-1")
    assert conn["access_token"] == "tok-live"
  end

  test "exec passes a secret's fields and keeps only the secret ones out of its output",
       %{ctx: ctx} do
    with_fake_dispatch()

    with_oauth_seams([
      %{"provider" => "secret", "alias" => "hly", "connection_id" => "conn-cred-1"}
    ])

    SystemsRuntime.put_env(:salix_agent, :oauth_adapters_fn, fn
      "secret" -> {:ok, SalixStore.OAuth.Adapters.Secret}
      _ -> {:error, :unsupported_provider}
    end)

    seed_connection(%{
      "provider" => "secret",
      "status" => "active",
      "fields" => [
        %{"name" => "tenant", "secret" => false, "value" => "1001"},
        %{"name" => "app_secret", "secret" => true, "value" => "s3cr3t-value"}
      ]
    })

    entry = fn env_var, value ->
      %{"env_var" => env_var, "provider" => "secret", "alias" => "hly", "value" => value}
    end

    decoded =
      Jason.decode!(
        exec_with_credential_env(ctx, [
          entry.("HLY_TENANT", "tenant"),
          entry.("HLY_APP_SECRET", "app_secret")
        ])
      )

    assert_received {:forwarded_env,
                     %{"HLY_TENANT" => "1001", "HLY_APP_SECRET" => "s3cr3t-value"}}

    assert decoded["forwarded_opts"]["env"] == %{
             "HLY_TENANT" => "1001",
             "HLY_APP_SECRET" => "[redacted credential]"
           }
  end

  test "exec refreshes an expiring token via CAS before injecting", %{ctx: ctx} do
    with_fake_dispatch()
    with_oauth_seams([github_binding()])

    seed_connection(%{
      "provider" => "github",
      "access_token" => "tok-stale",
      "refresh_token" => "ref-1",
      "token_type" => "bearer",
      "scopes" => ["repo"],
      # already past expiry (also exercises willow's 60s leeway window)
      "expires_at" => SystemsClock.system_time(:millisecond) - 1_000,
      "status" => "active",
      "version" => 1
    })

    exec_with_credential_env(ctx, [@gh_entry])
    assert_received {:forwarded_env, %{"GH_TOKEN" => "tok-refreshed"}}

    # the refreshed token was persisted; blank refresh fields preserved old values
    assert {:ok, conn} = SalixStore.OAuth.get("conn-cred-1")
    assert conn["access_token"] == "tok-refreshed"
    assert conn["refresh_token"] == "ref-1"
    assert conn["token_type"] == "bearer"
    assert conn["scopes"] == ["repo"]
    assert conn["version"] == 2
    assert conn["expires_at"] > SystemsClock.system_time(:millisecond)
  end

  test "exec rejects a disabled OAuth credential before dispatch", %{ctx: ctx} do
    with_fake_dispatch()
    with_oauth_seams([Map.put(github_binding(), "enabled", false)])

    assert_raise RuntimeError, "oauth credential github/work for GH_TOKEN: is disabled", fn ->
      exec_with_credential_env(ctx, [@gh_entry])
    end
  end

  # ---- ComputerUse ----

  test "computer_use forwards action/thinking/args and maps the result envelope", %{ctx: ctx} do
    with_fake_dispatch()

    decoded =
      Jason.decode!(
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "click",
            "thinking" => "press OK",
            "args" => %{"x" => 1}
          },
          ctx
        )
      )

    assert decoded["result"] == "did click (thinking: press OK)"

    # start: message/mode/help joined like willow's computerUseResultFromRaw
    start =
      Jason.decode!(
        Peers.computer_use(
          %{"device_id" => "device-laptop", "environment" => "laptop", "action" => "start"},
          ctx
        )
      )

    assert start["result"] =~ "session started"
    assert start["result"] =~ "Mode: background"
    assert start["result"] =~ "Help:\nuse snapshot then click"

    # The screenshot remains on the device and returns a model-readable reference.
    shot =
      Jason.decode!(
        Peers.computer_use(
          %{"device_id" => "device-laptop", "environment" => "laptop", "action" => "screenshot"},
          Map.put(ctx, :model_supports_images, true)
        )
      )

    assert [%{"type" => "image", "file_ref" => ref, "width" => 800, "height" => 600}] = shot

    assert ref == %{
             "device_id" => "device-laptop",
             "environment_id" => "laptop",
             "path" => "capture-example.png"
           }

    # A background state keeps the accessibility tree beside its screenshot.
    state =
      Jason.decode!(
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "get_app_state"
          },
          Map.put(ctx, :model_supports_images, true)
        )
      )

    assert [
             %{"type" => "text", "text" => "Computer Use state (ComputerUseNext Snapshot: s1)"},
             %{"type" => "image", "file_ref" => %{"path" => "capture-state.png"}}
           ] = state

    # Without image input the state still returns its tree: the action already ran.
    text_only =
      Jason.decode!(
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "get_app_state"
          },
          Map.put(ctx, :model_supports_images, false)
        )
      )

    assert text_only == %{"result" => "Computer Use state (ComputerUseNext Snapshot: s1)"}

    # Auto-started get_app_state carries authoritative help alongside state text and JPEG screenshot.
    auto_started =
      Jason.decode!(
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "get_app_state",
            "args" => %{"app" => "Notes"}
          },
          Map.put(ctx, :model_supports_images, true)
        )
      )

    assert [
             %{
               "type" => "text",
               "text" =>
                 "Help:\nuse snapshot then click\n\nComputer Use state (ComputerUseNext Snapshot: s2)"
             },
             %{
               "type" => "image",
               "mime_type" => "image/jpeg",
               "file_ref" => %{"path" => "capture-state.jpg"}
             }
           ] = auto_started

    auto_started_text =
      Jason.decode!(
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "get_app_state",
            "args" => %{"app" => "Notes"}
          },
          Map.put(ctx, :model_supports_images, false)
        )
      )

    assert auto_started_text == %{
             "result" =>
               "Help:\nuse snapshot then click\n\nComputer Use state (ComputerUseNext Snapshot: s2)"
           }

    # connector error envelope raises
    assert_raise RuntimeError, ~r/daemon exploded/, fn ->
      Peers.computer_use(
        %{"device_id" => "device-laptop", "environment" => "laptop", "action" => "boom"},
        ctx
      )
    end

    # mid-script failure preserves structured summary (logs, calls, last_snapshot_id)
    assert_raise RuntimeError, ~r/elementNotFound 9.*"last_snapshot_id":"s2"/s, fn ->
      Peers.computer_use(
        %{"device_id" => "device-laptop", "environment" => "laptop", "action" => "script"},
        ctx
      )
    end

    # fallback echo branch never serializes inline_image_base64 or image_base64 into tool output
    raw_echo =
      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "raw_echo_with_inline"
        },
        ctx
      )

    refute raw_echo =~ "inline_image_base64"
    refute raw_echo =~ "image_base64"
    refute raw_echo =~ "U0VDUkVUX0JBU0U2NA=="
    refute raw_echo =~ "U0VDUkVUX1JFQURfSU1BR0U="
    assert Jason.decode!(raw_echo) == %{"ok" => true, "custom" => "ok"}
  end

  test "android forwards the bounded envelope and strips screenshot bytes", %{ctx: ctx} do
    with_fake_dispatch()

    decoded =
      Peers.android(
        %{
          "device_id" => "device-laptop",
          "environment" => "android-host",
          "action" => "tap",
          "profile" => "api30-phone",
          "lease_id" => "lease-1",
          "lease_epoch" => 2,
          "observation_id" => 7,
          "args" => %{"ref" => "@3"}
        },
        ctx
      )
      |> Jason.decode!()

    assert decoded["result"]["action"] == "tap"
    assert decoded["result"]["profile"] == "api30-phone"
    assert decoded["result"]["lease_epoch"] == 2
    refute Map.has_key?(decoded["result"], "image_data")
  end

  test "android on a computer's own phone: an Agent's own consent is dropped, and a screenshot is a device image",
       %{ctx: ctx} do
    with_fake_dispatch()
    own = %{"device_id" => "device-laptop", "environment" => "android-own"}

    # Outside a Comma conversation nobody can be asked, whatever the Agent says it has.
    assert_raise RuntimeError, ~r/android_consent_unavailable/, fn ->
      Peers.android(
        Map.merge(own, %{
          "action" => "start",
          "target" => "android:3B162S00P0N00000",
          "consent" => true,
          "args" => %{"consent" => true}
        }),
        ctx
      )
    end

    assert [
             %{"type" => "text", "text" => text},
             %{"type" => "image", "file_ref" => ref, "width" => 1080}
           ] =
             Peers.android(
               Map.put(own, "action", "observe"),
               Map.put(ctx, :model_supports_images, true)
             )
             |> Jason.decode!()

    assert %{"result" => %{"observation_id" => 1, "locked" => false}} = Jason.decode!(text)

    assert ref == %{
             "device_id" => "device-laptop",
             "environment_id" => "android-own",
             "path" => "capture-phone.png"
           }
  end

  test "env.screen on a computer's simulator: an Agent's own consent is dropped, a person driving it and an old station refuse",
       %{ctx: ctx} do
    with_fake_dispatch()
    mac = %{"device_id" => "device-laptop", "environment" => "sim-mac"}

    # Outside a Comma conversation the computer's owner cannot be asked, whatever the Agent says it has.
    assert_raise RuntimeError, ~r/screen_consent_unavailable/, fn ->
      Peers.screen(
        Map.merge(mac, %{
          "action" => "start",
          "target" => "simulator:0702F8CC-2E2A-4D0A-8401-C37FA01E1646",
          "consent" => true,
          "args" => %{"consent" => true}
        }),
        ctx
      )
    end

    assert [%{"type" => "text"}, %{"type" => "image", "file_ref" => ref, "width" => 1206}] =
             Peers.screen(
               Map.put(mac, "action", "observe"),
               Map.put(ctx, :model_supports_images, true)
             )
             |> Jason.decode!()

    assert ref["path"] == "capture-sim.png"

    assert_raise RuntimeError, ~r/^screen_held_by_person: /, fn ->
      Peers.screen(Map.put(mac, "action", "tap"), ctx)
    end

    assert_raise RuntimeError, ~r/^screen_capability_missing: .*update Comma/, fn ->
      Peers.screen(
        %{"device_id" => "device-laptop", "environment" => "sim-old", "action" => "status"},
        ctx
      )
    end
  end

  test "computer_use without environment uses the device's one computer_use environment", %{
    ctx: ctx
  } do
    with_fake_dispatch()
    call = &Peers.computer_use(Map.merge(%{"action" => "get_app_state"}, &1), ctx)

    assert call.(%{"device_id" => "dev_cua_one"}) |> Jason.decode!() == %{"result" => "desk"}
    assert_received {:get_device, "dev_cua_one"}
    assert_received {:computer_use_payload, %{"environment" => "desk"}}

    # A named environment is used as given, without a device read.
    assert call.(%{"device_id" => "dev_cua_one", "environment" => "desk"}) =~ "desk"
    refute_received {:get_device, _}

    assert_raise RuntimeError, ~r/dev_cua_none has no computer_use environment/, fn ->
      call.(%{"device_id" => "dev_cua_none"})
    end

    assert_raise RuntimeError,
                 ~r/several computer_use environments \(a, b\); pass environment/,
                 fn ->
                   call.(%{"device_id" => "dev_cua_two"})
                 end

    assert_received {:get_device, "dev_cua_none"}
    assert_received {:get_device, "dev_cua_two"}

    assert_raise RuntimeError, ~r/dev_missing is not in this workspace/, fn ->
      call.(%{"device_id" => "dev_missing"})
    end

    assert_raise RuntimeError, "env.computer_use is not available on stations", fn ->
      call.(%{"device_id" => "station:st-1"})
    end

    # A denied voice origin fails before the device is read.
    denied =
      Map.put(ctx, :trusted_origins, [
        %{"provider" => "internal", "voice_device_access_denied" => true}
      ])

    assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
      Peers.computer_use(%{"device_id" => "dev_cua_one", "action" => "get_app_state"}, denied)
    end

    refute_received {:get_device, _}

    # Targeting Comma itself via env.computer_use is rejected before touching the device.
    for target_args <- [
          %{"app" => "Comma"},
          %{"app" => "Comma Staging"},
          %{"app" => "Comma Beta.app"},
          %{"app" => "surf.comma.desktop"},
          %{"app" => "surf.comma.desktop.staging"},
          %{"app" => "surf.cue.desktop"},
          %{"apps" => ["Notes", "Comma"]}
        ] do
      assert_raise RuntimeError, ~r/^computer_use_self_target:.*in-app-browser/, fn ->
        Peers.computer_use(
          %{"device_id" => "dev_cua_one", "action" => "get_app_state", "args" => target_args},
          ctx
        )
      end
    end

    refute_received {:get_device, _}

    # Unrelated apps sharing the surf.cue.* / surf.comma.* namespace are not misclassified as Comma.
    assert_raise RuntimeError, ~r/dev_missing is not in this workspace/, fn ->
      Peers.computer_use(
        %{
          "device_id" => "dev_missing",
          "action" => "get_app_state",
          "args" => %{"app" => "surf.cue.other"}
        },
        ctx
      )
    end
  end

  describe "voice call device access gate" do
    defp app_ws_origin(user_id) do
      %{
        "provider" => "voice",
        "source_actor_type" => "provider_system",
        "provider_context" => %{
          "voice_carrier" => "websocket",
          "voice_caller_kind" => "api_key",
          "api_key_principal" => "api_key|vk_1|comma_user|#{user_id}"
        }
      }
    end

    defp pstn_origin do
      %{
        "provider" => "voice",
        "source_actor_type" => "provider_user",
        "provider_context" => %{
          "voice_carrier" => "twilio",
          "voice_caller_kind" => "e164"
        }
      }
    end

    defp signal_voice_origin do
      %{
        "provider" => "voice",
        "source_actor_type" => "provider_user",
        "provider_context" => %{
          "voice_carrier" => "signal",
          "voice_caller_kind" => "signal_group"
        }
      }
    end

    defp system_key_voice_origin do
      %{
        "provider" => "voice",
        "source_actor_type" => "provider_system",
        "provider_context" => %{
          "voice_carrier" => "websocket",
          "voice_caller_kind" => "api_key",
          "api_key_principal" => "api_key|vk_sys|system"
        }
      }
    end

    defp missing_principal_voice_origin do
      %{
        "provider" => "voice",
        "source_actor_type" => "provider_system",
        "provider_context" => %{
          "voice_carrier" => "websocket",
          "voice_caller_kind" => "api_key"
        }
      }
    end

    test "phone and Quick CUA computer use stays on the physical screen in its own session; chat keeps its args",
         %{ctx: ctx} do
      with_fake_dispatch()
      voice = app_ws_origin("usr_1")
      qcc = put_in(voice, ["provider_context", "voice_cua_mode"], true)

      chat = fn id ->
        %{
          "provider" => "internal",
          "source_actor_type" => "user",
          "source_message_id" => id,
          "provider_context" => %{"user_id" => "usr_1"}
        }
      end

      {c, d} = {chat.("msg_c"), chat.("msg_d")}
      voice = Map.put(voice, "source_message_id", "msg_v")
      qcc = Map.put(qcc, "source_message_id", "msg_q")
      worker = %{"provider" => "internal", "voice_caller_user_id" => "usr_1"}

      # As a Router round binds the call: `named` is the request it names, if any.
      activation = fn origins, named ->
        call = %{name: "env.computer_use", args: %{}, acting_source_message_id: named}

        context =
          Map.merge(ctx, %{
            trusted_origins: origins,
            source_message_ids: Enum.map(origins, & &1["source_message_id"])
          })

        {:ok, bound} = SalixAgent.ToolCallProvenance.select(call, context)
        bound
      end

      sent = fn call_ctx, action, args ->
        base = %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => action,
          "thinking" => "echo payload"
        }

        Peers.computer_use(if(args, do: Map.put(base, "args", args), else: base), call_ctx)
        assert_received {:computer_use_payload, payload}
        payload
      end

      direct_ctxs = [
        activation.([voice], nil),
        activation.([qcc], nil),
        activation.([worker], nil)
      ]

      for call_ctx <- direct_ctxs,
          action <- ~w(start get_app_state get-app-state script mode_help mode-help) do
        assert %{"session_scope" => "direct-screen", "args" => args} =
                 sent.(call_ctx, action, %{"app" => "Slack", "virtual_desktop" => true})

        assert args == %{"app" => "Slack", "virtual_desktop" => false}

        assert %{"args" => %{"virtual_desktop" => false}} = sent.(call_ctx, action, nil)
        assert %{"args" => args} = sent.(call_ctx, action, %{virtual_desktop: true})
        assert args == %{"virtual_desktop" => false}

        assert_raise RuntimeError, "'args' must be a JSON object", fn ->
          sent.(call_ctx, action, [])
        end
      end

      voice_ctx = Map.put(ctx, :trusted_origins, [voice])

      assert %{"session_scope" => "direct-screen", "args" => %{"x" => 1}} =
               sent.(voice_ctx, "click", %{"x" => 1})

      # Naming the chat's request narrows the call's origins to it.
      chat_ctxs = [ctx, activation.([voice, c], "msg_c"), activation.([c, qcc], "msg_c")]

      for call_ctx <- chat_ctxs do
        payload = sent.(call_ctx, "start", %{"virtual_desktop" => true})
        assert payload["args"] == %{"virtual_desktop" => true}
        refute Map.has_key?(payload, "session_scope")
        refute Map.has_key?(sent.(call_ctx, "get_app_state", nil), "args")
      end

      unnamed = [[voice, c], [c, qcc], [voice, c, d], [c, d, voice], [d, voice, c]]

      for origins <- unnamed do
        assert_raise RuntimeError, ~r/answers both a voice call and a chat/, fn ->
          sent.(activation.(origins, nil), "get_app_state", nil)
        end
      end
    end

    test "tracks direct-screen leases with unique scopes, passive actions, error classification, and end confirmation",
         %{ctx: ctx} do
      with_fake_dispatch()
      SalixAgent.DirectScreenComputerUse.create_table()

      target = %{device_id: "device-laptop", environment_id: "laptop"}
      session_id = "ses1_peers_direct_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      qcc_origin = put_in(app_ws_origin("usr_1"), ["provider_context", "voice_cua_mode"], true)

      qcc_ctx =
        ctx
        |> Map.put(:session_id, session_id)
        |> Map.put(:trusted_origins, [qcc_origin])

      chat_ctx = Map.put(ctx, :session_id, session_id)

      # Ordinary chat calls (no direct-screen scope) are never tracked.
      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "start",
          "thinking" => "echo payload"
        },
        chat_ctx
      )

      assert_received {:computer_use_payload, chat_payload}
      refute Map.has_key?(chat_payload, "session_scope")
      refute SalixAgent.DirectScreenComputerUse.session_tracked?(ctx.agent_id, session_id)

      # Passive direct-screen actions (status, read_image, open_permission_flow) do not activate.
      for passive_action <- ~w(status read_image open_permission_flow) do
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => passive_action,
            "thinking" => "echo payload"
          },
          qcc_ctx
        )

        assert_received {:computer_use_payload, %{"session_scope" => passive_scope}}
        assert passive_scope == "direct-screen:#{session_id}"
        refute SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_id, target)
      end

      # Failed start (:no_environment) rolls back tracking.
      assert_raise RuntimeError, ~r/unavailable|computer_use/, fn ->
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "missing-env",
            "action" => "start"
          },
          qcc_ctx
        )
      end

      refute SalixAgent.DirectScreenComputerUse.active?(
               ctx.agent_id,
               session_id,
               %{device_id: "device-laptop", environment_id: "missing-env"}
             )

      # Definite daemon rejection (`busy with another session`) rolls back without keeping a lease.
      assert_raise RuntimeError, ~r/another session/, fn ->
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "start",
            "thinking" => "fail_busy_other_session"
          },
          qcc_ctx
        )
      end

      assert_received {:computer_use_payload, _}
      refute SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_id, target)

      # Ambiguous connector timeout (`ok: false`) is fail-safe :unknown and keeps lease tracked.
      assert_raise RuntimeError, ~r/timed out/, fn ->
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "click",
            "thinking" => "fail_timeout"
          },
          qcc_ctx
        )
      end

      assert_received {:computer_use_payload, %{"session_scope" => lease_scope}}
      assert String.starts_with?(lease_scope, "direct-screen:#{session_id}:")
      assert SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_id, target)

      # Subsequent activating action reuses the exact same lease scope.
      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "get_app_state",
          "thinking" => "echo payload"
        },
        qcc_ctx
      )

      assert_received {:computer_use_payload, %{"session_scope" => ^lease_scope}}
      assert SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_id, target)

      # Explicit end that fails (ok: false) moves lease to closing_by_target (preserving original scope)
      # and blocks new activating calls until confirmed closed.
      assert_raise RuntimeError, ~r/daemon busy/, fn ->
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "end",
            "thinking" => "fail_end"
          },
          qcc_ctx
        )
      end

      assert_received {:computer_use_payload,
                       %{"action" => "end", "session_scope" => ^lease_scope}}

      assert SalixAgent.DirectScreenComputerUse.closing?(ctx.agent_id, session_id, target)

      assert_raise RuntimeError, ~r/still closing/, fn ->
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "get_app_state",
            "thinking" => "echo payload"
          },
          qcc_ctx
        )
      end

      # Explicit end retry reuses the exact same original UUID scope and closes cleanly on ok: true.
      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "end",
          "thinking" => "echo payload"
        },
        qcc_ctx
      )

      assert_received {:computer_use_payload,
                       %{"action" => "end", "session_scope" => ^lease_scope}}

      refute SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_id, target)
      refute SalixAgent.DirectScreenComputerUse.closing?(ctx.agent_id, session_id, target)
      refute SalixAgent.DirectScreenComputerUse.session_tracked?(ctx.agent_id, session_id)

      # Reconcile-first: a lease parked in :pending_reconcile is closed with its original UUID scope
      # before the next activating call seamlessly opens a fresh UUID scope.
      {:ok, stale_scope, stale_tok} =
        SalixAgent.DirectScreenComputerUse.begin_call(
          ctx.agent_id,
          session_id,
          target,
          :activating,
          actor_pid: nil
        )

      :ok = SalixAgent.DirectScreenComputerUse.finish_call(stale_tok, :acquired)

      :ok =
        SalixAgent.DirectScreenComputerUse.release_session(ctx.agent_id, session_id,
          async: false,
          retry_backoff_ms: [],
          dispatch: fn _, _, _ -> {:error, :offline} end
        )

      assert SalixAgent.DirectScreenComputerUse.pending_reconcile?(
               ctx.agent_id,
               session_id,
               target
             )

      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "get_app_state",
          "thinking" => "echo payload"
        },
        qcc_ctx
      )

      assert_received {:computer_use_payload,
                       %{"action" => "end", "session_scope" => ^stale_scope}}

      assert_received {:computer_use_payload,
                       %{"action" => "get_app_state", "session_scope" => fresh_scope}}

      assert fresh_scope != stale_scope
      assert String.starts_with?(fresh_scope, "direct-screen:#{session_id}:")
      assert SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_id, target)

      # Cleanup fresh lease.
      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "end",
          "thinking" => "echo payload"
        },
        qcc_ctx
      )

      assert_received {:computer_use_payload,
                       %{"action" => "end", "session_scope" => ^fresh_scope}}

      # Cross-session reconcile via Peers: retired session A's :pending_reconcile lease on the same
      # {agent_id, target} is closed with A's original UUID scope before session B opens its own UUID.
      session_b = "ses1_peers_direct_b_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      qcc_ctx_b = Map.put(qcc_ctx, :session_id, session_b)

      {:ok, stale_a, tok_a} =
        SalixAgent.DirectScreenComputerUse.begin_call(
          ctx.agent_id,
          session_id,
          target,
          :activating,
          actor_pid: nil
        )

      :ok = SalixAgent.DirectScreenComputerUse.finish_call(tok_a, :acquired)

      :ok =
        SalixAgent.DirectScreenComputerUse.release_session(ctx.agent_id, session_id,
          async: false,
          retry_backoff_ms: [],
          dispatch: fn _, _, _ -> {:error, :offline} end
        )

      assert SalixAgent.DirectScreenComputerUse.pending_reconcile?(
               ctx.agent_id,
               session_id,
               target
             )

      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "get_app_state",
          "thinking" => "echo payload"
        },
        qcc_ctx_b
      )

      assert_received {:computer_use_payload, %{"action" => "end", "session_scope" => ^stale_a}}

      assert_received {:computer_use_payload,
                       %{"action" => "get_app_state", "session_scope" => fresh_b}}

      assert fresh_b != stale_a
      assert String.starts_with?(fresh_b, "direct-screen:#{session_b}:")

      refute SalixAgent.DirectScreenComputerUse.pending_reconcile?(
               ctx.agent_id,
               session_id,
               target
             )

      assert SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_b, target)

      Peers.computer_use(
        %{
          "device_id" => "device-laptop",
          "environment" => "laptop",
          "action" => "end",
          "thinking" => "echo payload"
        },
        qcc_ctx_b
      )

      assert_received {:computer_use_payload, %{"action" => "end", "session_scope" => ^fresh_b}}

      refute SalixAgent.DirectScreenComputerUse.closing?(ctx.agent_id, session_b, target)

      # Station target (empty environment_id) with QCC direct-screen skips lease tracking
      # and returns the explicit station-unsupported error instead of FunctionClauseError.
      assert_raise RuntimeError, "env.computer_use is not available on stations", fn ->
        Peers.computer_use(
          %{"device_id" => "station:st_qcc", "action" => "get_app_state"},
          qcc_ctx
        )
      end

      # R6 P1-1: When DirectScreenComputerUse tracker is unavailable, explicit `end` fails closed
      # (never sends a fallback non-UUID `end`), records lease_id-bound :pending_release in ETS,
      # and passive `status` still works; restarting tracker retires the original lease.
      {:ok, tracked_scope, {tracked_lease_id, _ref} = tracked_tok} =
        SalixAgent.DirectScreenComputerUse.begin_call(
          ctx.agent_id,
          session_id,
          target,
          :activating,
          actor_pid: nil
        )

      :ok = SalixAgent.DirectScreenComputerUse.finish_call(tracked_tok, :acquired)

      :ok = Supervisor.terminate_child(SalixAgent.Supervisor, SalixAgent.DirectScreenComputerUse)

      try do
        assert_raise RuntimeError, ~r/tracker unavailable; retry end shortly/, fn ->
          Peers.computer_use(
            %{
              "device_id" => "device-laptop",
              "environment" => "laptop",
              "action" => "end",
              "thinking" => "echo payload"
            },
            qcc_ctx
          )
        end

        refute_received {:computer_use_payload, %{"action" => "end"}}

        assert [{{:pending_release, ^tracked_lease_id}, nil}] =
                 SystemsRuntime.ETS.lookup(
                   SalixAgent.DirectScreenComputerUse,
                   {:pending_release, tracked_lease_id}
                 )

        # Passive status still degrades cleanly with fallback scope while tracker is down.
        Peers.computer_use(
          %{
            "device_id" => "device-laptop",
            "environment" => "laptop",
            "action" => "status",
            "thinking" => "echo payload"
          },
          qcc_ctx
        )

        assert_received {:computer_use_payload,
                         %{"action" => "status", "session_scope" => fallback_status_scope}}

        assert fallback_status_scope == "direct-screen:#{session_id}"
      after
        {:ok, _pid} =
          Supervisor.restart_child(SalixAgent.Supervisor, SalixAgent.DirectScreenComputerUse)
      end

      # After restart, original lease was parked/retired with its original UUID scope intact.
      refute SalixAgent.DirectScreenComputerUse.active?(ctx.agent_id, session_id, target)

      if SalixAgent.DirectScreenComputerUse.closing?(ctx.agent_id, session_id, target) do
        case SalixAgent.DirectScreenComputerUse.begin_call(ctx.agent_id, session_id, target, :end) do
          {:ok, ^tracked_scope, end_tok} ->
            :ok = SalixAgent.DirectScreenComputerUse.finish_call(end_tok, :ended)

          _ ->
            :ok
        end
      end
    end

    test "allows authenticated Comma app WebSocket calls across device tools and enforces device owner_user_id",
         %{ctx: ctx} do
      with_fake_dispatch()
      ws_ctx = Map.put(ctx, :trusted_origins, [app_ws_origin("usr_1")])

      assert %{"devices" => _} = Peers.list_devices(%{}, ws_ctx) |> Jason.decode!()

      assert %{"device_id" => "device-owned-u1"} =
               Peers.get_device(%{"device_id" => "device-owned-u1"}, ws_ctx) |> Jason.decode!()

      assert %{"result" => %{"matches" => _}} =
               Peers.find_files(
                 %{"device_id" => "device-owned-u1", "environment" => "laptop"},
                 ws_ctx
               )
               |> Jason.decode!()

      assert %{"result" => _} =
               Peers.computer_use(
                 %{
                   "device_id" => "device-laptop",
                   "environment" => "laptop",
                   "action" => "click",
                   "thinking" => "click button"
                 },
                 ws_ctx
               )
               |> Jason.decode!()

      assert {copy_json, _events} =
               Peers.copy(
                 %{
                   "src_device_id" => "device-laptop",
                   "src_environment" => "laptop",
                   "src_path" => "/tmp/hello.txt",
                   "dst_environment" => "vfs",
                   "dst_path" => "/copied.txt"
                 },
                 ws_ctx
               )

      assert %{"copied" => true} = Jason.decode!(copy_json)

      # Accessing another user's owned device is fail-closed denied.
      assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
        Peers.get_device(%{"device_id" => "device-owned-u2"}, ws_ctx)
      end

      for args <- [%{}, %{"environment" => "laptop"}] do
        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.find_files(Map.put(args, "device_id", "device-owned-u2"), ws_ctx)
        end
      end

      refute_received {:get_device, "device-owned-u2"}

      # Omitting environment resolves nothing on another user's device.
      assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
        Peers.computer_use(%{"device_id" => "device-owned-u2", "action" => "click"}, ws_ctx)
      end
    end

    test "denies PSTN, Signal, system-key, missing-principal, mixed-batch, and tainted-task origins across all device tools",
         %{ctx: ctx} do
      with_fake_dispatch()

      denied_batches = [
        [pstn_origin()],
        [signal_voice_origin()],
        [system_key_voice_origin()],
        [missing_principal_voice_origin()],
        [app_ws_origin("usr_1"), pstn_origin()],
        [%{"provider" => "internal", "voice_device_access_denied" => true}]
      ]

      for origins <- denied_batches do
        denied_ctx = Map.put(ctx, :trusted_origins, origins)

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.list_devices(%{}, denied_ctx)
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.get_device(%{"device_id" => "device-laptop"}, denied_ctx)
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.screens(%{"device_id" => "device-laptop", "environment" => "laptop"}, denied_ctx)
        end

        for args <- [%{}, %{"environment" => "laptop"}] do
          assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
            Peers.find_files(Map.put(args, "device_id", "device-laptop"), denied_ctx)
          end
        end

        refute_received {:get_device, _}

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.exec(
            %{
              "device_id" => "device-laptop",
              "environment" => "laptop",
              "command" => "ls",
              "description" => "list"
            },
            denied_ctx
          )
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.process_list(
            %{"device_id" => "device-laptop", "environment" => "laptop"},
            denied_ctx
          )
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.process_write(
            %{
              "device_id" => "device-laptop",
              "environment" => "laptop",
              "process_name" => "p",
              "data" => "hi"
            },
            denied_ctx
          )
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.process_tail(
            %{
              "device_id" => "device-laptop",
              "environment" => "laptop",
              "process_name" => "p"
            },
            denied_ctx
          )
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.computer_use(
            %{
              "device_id" => "device-laptop",
              "environment" => "laptop",
              "action" => "click"
            },
            denied_ctx
          )
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.android(
            %{
              "device_id" => "device-laptop",
              "environment" => "android-host",
              "action" => "status"
            },
            denied_ctx
          )
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.screen(
            %{
              "device_id" => "device-laptop",
              "environment" => "sim-mac",
              "action" => "status"
            },
            denied_ctx
          )
        end

        assert_raise RuntimeError, ~r/^voice_device_access_denied:/, fn ->
          Peers.copy(
            %{
              "src_device_id" => "device-laptop",
              "src_environment" => "laptop",
              "src_path" => "/tmp/hello.txt",
              "dst_environment" => "vfs",
              "dst_path" => "/copied.txt"
            },
            denied_ctx
          )
        end
      end

      # Pure VFS->VFS copy is not blocked on PSTN (raises normal not_found, not voice_device_access_denied).
      pstn_ctx = Map.put(ctx, :trusted_origins, [pstn_origin()])

      assert_raise RuntimeError, ~r/^copy: no such file:/, fn ->
        Peers.copy(
          %{
            "src_environment" => "vfs",
            "src_path" => "/missing.txt",
            "dst_environment" => "vfs",
            "dst_path" => "/copy.txt"
          },
          pstn_ctx
        )
      end

      # Non-voice origins are completely unaffected.
      slack_ctx =
        Map.put(ctx, :trusted_origins, [
          %{"provider" => "slack", "source_actor_type" => "provider_user"}
        ])

      assert %{"devices" => _} = Peers.list_devices(%{}, slack_ctx) |> Jason.decode!()
    end
  end

  defp worker_tool_ctx(ctx) do
    ctx = SalixAgent.TestSupport.with_plugin_projection(ctx)
    Map.put(ctx, :tool_disclosure, ToolDisclosure.materialize("worker", :internal, ctx))
  end
end
