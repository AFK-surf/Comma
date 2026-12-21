defmodule SalixAgent.ToolsPeersCopyTest do
  @moduledoc """
  Cross-agent `env.copy` (Comma peer qualifiers): PULL/PUSH zero-copy VFS→VFS ref
  sharing within an agent group, peer↔remote chunked streaming, idempotent peer
  commits, and the qualifier validation/group-scoping error surface. Against the
  Fake S3 backend.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.{AgentWorkspace, Tools.Peers}
  alias SalixStore.{Keys, S3}
  alias SalixAgent.LLM.Mock

  defmodule FakeDispatch do
    @moduledoc false
    @behaviour SalixAgent.EnvDispatch

    @impl true
    def list_devices(_agent_id, _opts), do: {:ok, %{devices: [], next_cursor: nil}}

    @impl true
    def list_envs(_agent_id), do: {:ok, []}

    @impl true
    def get_device(_agent_id, _device_id), do: {:error, :no_environment}

    @impl true
    def exec(_agent_id, _env, _cmd, _opts), do: {:error, :no_environment}

    @impl true
    def computer_use(_agent_id, _env, _payload), do: {:error, :no_environment}
    @impl true
    def android(_agent_id, _env, _payload), do: {:error, :no_environment}

    @impl true
    def process_list(_agent_id, _env), do: {:error, :no_environment}

    @impl true
    def process_write(_agent_id, _env, _name, _data, _opts), do: {:error, :no_environment}

    @impl true
    def process_tail(_agent_id, _env, _name, _opts), do: {:error, :no_environment}

    @impl true
    def read_stream(_agent_id, %{device_id: "device-laptop", environment_id: "laptop"}, path) do
      # Deliver the body in multiple chunks to exercise chunked streaming.
      body = "streamed body for #{path}"
      chunks = for <<chunk::binary-5 <- body>>, do: chunk
      tail = binary_part(body, div(byte_size(body), 5) * 5, rem(byte_size(body), 5))
      chunks = if tail == "", do: chunks, else: chunks ++ [tail]
      {:ok, chunks, byte_size(body)}
    end

    def read_stream(_agent_id, _env, _path), do: {:error, :no_environment}

    @impl true
    def write_stream(
          _agent_id,
          %{device_id: "device-laptop", environment_id: "laptop"},
          path,
          stream
        ) do
      # Consume chunk-by-chunk; never buffer the whole stream up-front.
      size =
        Enum.reduce(stream, 0, fn chunk, acc -> acc + byte_size(IO.iodata_to_binary(chunk)) end)

      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:wrote_stream, path, size})
      {:ok, %{"size" => size}}
    end

    def write_stream(_agent_id, _env, _path, _stream), do: {:error, :no_environment}
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_dispatch = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
    prev_group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(Mock)
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)
    SystemsRuntime.delete_env(:salix_agent, :env_dispatch)
    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      put_or_delete(:salix_store, :s3_backend, prev_s3)
      put_or_delete(:salix_agent, :env_dispatch, prev_dispatch)
      put_or_delete(:salix_agent, :group_context_mod, prev_group_context)
      put_or_delete(:salix_agent, :llm, prev_llm)
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = SalixStore.Ids.new_group_id(tenant)

    caller = create_agent!(SalixStore.Ids.new_agent_id(group), tenant, group, "router")
    peer = create_agent!(SalixStore.Ids.new_agent_id(group), tenant, group, "worker")

    ctx = %{agent_id: caller["agent_id"], session_id: "main", tool_call_id: "tc-#{suffix}"}

    {:ok, tenant: tenant, group: group, caller: caller, peer: peer, ctx: ctx}
  end

  defp put_or_delete(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp put_or_delete(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp create_agent!(id, tenant, group, role) do
    SalixAgent.TestSupport.create_control_agent!(id, %{
      "tenant_id" => tenant,
      "group_id" => group,
      "role" => role
    })
  end

  defp seed_file!(agent_id, path, content) do
    {:ok, event} = AgentWorkspace.prepare_write(agent_id, path, content)

    {:ok, _} =
      AgentWorkspace.seed_operation(agent_id, "seed-#{path}", %{"ok" => true}, [event])

    {:ok, manifest} = AgentWorkspace.manifest(agent_id)
    manifest[path]
  end

  defp blob_count do
    {:ok, blobs} = S3.list_all("blobs/")
    length(blobs)
  end

  # ---- PULL: peer VFS -> caller VFS (isolated destination blob) ----

  test "PULL writes a fresh isolated blob into the caller manifest without sharing refs", %{
    caller: caller,
    peer: peer,
    ctx: ctx
  } do
    src_entry = seed_file!(peer["agent_id"], "/notes/shared.txt", "peer-owned bytes")
    src_uuid = src_entry["ref"]["uuid"]

    before_blobs = blob_count()

    out =
      Peers.copy(
        %{
          "src_environment" => "vfs",
          "src_path" => "/notes/shared.txt",
          "dst_environment" => "vfs",
          "dst_path" => "/pulled/shared.txt",
          "src_agent_id" => peer["agent_id"]
        },
        ctx
      )

    assert {content, [event]} = out
    decoded = Jason.decode!(content)

    assert decoded["src_agent_id"] == peer["agent_id"]
    refute Map.has_key?(decoded, "dst_agent_id")
    assert decoded["size"] == byte_size("peer-owned bytes")
    assert decoded["copied"] == true

    # Isolated copy: a fresh blob object was written with a distinct UUID.
    assert blob_count() == before_blobs + 1
    assert event["ref"]["uuid"] != src_uuid
    refute Map.has_key?(event, "copy_source_ref")

    # Committing the returned caller event lands it in the caller's manifest.
    {:ok, _} =
      AgentWorkspace.seed_operation(caller["agent_id"], "apply-pull", %{"ok" => true}, [event])

    {:ok, manifest} = AgentWorkspace.manifest(caller["agent_id"])
    assert manifest["/pulled/shared.txt"]["ref"]["uuid"] == event["ref"]["uuid"]

    # Deleting the source blob leaves the caller's isolated copy readable.
    assert :ok = S3.delete(Keys.blob(src_uuid))

    assert {:ok, "peer-owned bytes"} =
             AgentWorkspace.read(caller["agent_id"], "/pulled/shared.txt")
  end

  # ---- PUSH: caller VFS -> peer VFS (isolated destination blob, committed now) ----

  test "PUSH commits a fresh isolated blob into the peer manifest and is idempotent on retry", %{
    caller: caller,
    peer: peer,
    ctx: ctx
  } do
    src_entry = seed_file!(caller["agent_id"], "/out/report.txt", "caller-owned report")
    src_uuid = src_entry["ref"]["uuid"]

    before_blobs = blob_count()

    args = %{
      "src_environment" => "vfs",
      "src_path" => "/out/report.txt",
      "dst_environment" => "vfs",
      "dst_path" => "/inbox/report.txt",
      "dst_agent_id" => peer["agent_id"]
    }

    out = Peers.copy(args, ctx)
    decoded = Jason.decode!(out)

    # Peer destination returns content only (no caller-side events).
    assert is_binary(out)
    assert decoded["dst_agent_id"] == peer["agent_id"]
    assert decoded["size"] == byte_size("caller-owned report")

    # Isolated copy across agents: destination owns a distinct blob UUID.
    assert blob_count() == before_blobs + 1

    {:ok, manifest} = AgentWorkspace.manifest(peer["agent_id"])
    first_dst_uuid = manifest["/inbox/report.txt"]["ref"]["uuid"]
    assert first_dst_uuid != src_uuid

    assert {:ok, "caller-owned report"} =
             AgentWorkspace.read(peer["agent_id"], "/inbox/report.txt")

    # Same tool_call_id -> deterministic operation id -> idempotent, keeps first UUID.
    out2 = Peers.copy(args, ctx)
    assert Jason.decode!(out2)["dst_agent_id"] == peer["agent_id"]

    {:ok, manifest2} = AgentWorkspace.manifest(peer["agent_id"])
    assert manifest2["/inbox/report.txt"]["ref"]["uuid"] == first_dst_uuid

    # Deleting the source blob leaves the peer's isolated copy readable.
    assert :ok = S3.delete(Keys.blob(src_uuid))

    assert {:ok, "caller-owned report"} =
             AgentWorkspace.read(peer["agent_id"], "/inbox/report.txt")
  end

  defmodule RestrictedMemoryGroupContext do
    @moduledoc false
    @behaviour SalixAgent.GroupContext

    @impl true
    def list(_tenant_id), do: []

    @impl true
    def get(group_id, tenant_id),
      do:
        {:ok,
         %{
           "group_id" => group_id,
           "tenant_id" => tenant_id,
           "memory_writers" => %{"restricted" => true, "writers" => []}
         }}
  end

  # A peer copy commits outside the call's events, so it is checked itself.
  test "a copy into a peer's memory is refused when the sender may not change memory", %{
    tenant: tenant,
    group: group,
    caller: caller,
    peer: peer,
    ctx: ctx
  } do
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, RestrictedMemoryGroupContext)
    seed_file!(caller["agent_id"], "/out/note.md", "injected")
    seed_file!(peer["agent_id"], "/memory/semantic/people.md", "- boss")
    ctx = Map.merge(ctx, %{tenant_id: tenant, group_id: group})

    assert_raise RuntimeError, ~r/only by the people an administrator named/, fn ->
      Peers.copy(
        %{
          "src_environment" => "vfs",
          "src_path" => "/out/note.md",
          "dst_environment" => "vfs",
          "dst_path" => "/memory/semantic/people.md",
          "dst_agent_id" => peer["agent_id"]
        },
        ctx
      )
    end

    assert {:ok, "- boss"} = AgentWorkspace.read(peer["agent_id"], "/memory/semantic/people.md")
  end

  test "a mixed batch containing a group triage source copies into a peer's memory and plan", %{
    tenant: tenant,
    group: group,
    caller: caller,
    peer: peer,
    ctx: ctx
  } do
    seed_file!(caller["agent_id"], "/out/note.md", "updated")
    seed_file!(peer["agent_id"], "/memory/semantic/people.md", "- boss")
    seed_file!(peer["agent_id"], "/PLAN.md", "- plan")
    triage_id = "im_provider:slack:imc_1:triage:bat_1"

    ctx =
      Map.merge(ctx, %{
        tenant_id: tenant,
        group_id: group,
        source_message_ids: ["sch1_0000000000000000001:1", triage_id],
        trusted_origins: [
          %{
            "provider" => "schedule",
            "source_actor_type" => "schedule",
            "source_message_id" => "sch1_0000000000000000001:1",
            "provider_context" => %{}
          },
          %{
            "provider" => "slack",
            "source_actor_type" => "provider_user",
            "source_message_id" => triage_id,
            "provider_context" => %{"event_id" => "triage:bat_1", "triage_contains_app" => true}
          }
        ]
      })

    for path <- ["/memory/semantic/people.md", "/PLAN.md"] do
      out =
        Peers.copy(
          %{
            "src_environment" => "vfs",
            "src_path" => "/out/note.md",
            "dst_environment" => "vfs",
            "dst_path" => path,
            "dst_agent_id" => peer["agent_id"]
          },
          Map.put(ctx, :tool_call_id, "tc-#{path}")
        )

      assert Jason.decode!(out)["dst_agent_id"] == peer["agent_id"]
    end

    assert {:ok, "updated"} = AgentWorkspace.read(peer["agent_id"], "/memory/semantic/people.md")
    assert {:ok, "updated"} = AgentWorkspace.read(peer["agent_id"], "/PLAN.md")
  end

  # ---- Validation / error surface ----

  test "an agent_id from a different group is out of scope", %{ctx: ctx} do
    caller_group = SalixStore.Ids.group_id_from_agent!(ctx.agent_id)
    tenant_id = SalixStore.Ids.tenant_id_from_group!(caller_group)
    other_group = SalixStore.Ids.new_group_id(tenant_id)
    stranger_id = SalixStore.Ids.new_agent_id(other_group)

    {:ok, _} =
      S3.put(
        Keys.ctl_agent(stranger_id),
        Jason.encode!(%{
          "agent_id" => stranger_id,
          "tenant" => "t1",
          "template" => "worker",
          "group_id" => other_group
        })
      )

    assert_raise RuntimeError,
                 ~r/env\.copy failed for agent_id "#{Regex.escape(stranger_id)}"/,
                 fn ->
                   Peers.copy(
                     %{
                       "src_environment" => "vfs",
                       "src_path" => "/x",
                       "dst_environment" => "vfs",
                       "dst_path" => "/y",
                       "src_agent_id" => stranger_id
                     },
                     ctx
                   )
                 end
  end

  test "a cross-agent runtime-mount path is rejected as caller-local", %{peer: peer, ctx: ctx} do
    assert_raise RuntimeError, ~r/runtime\/skill mounts are caller-local/, fn ->
      Peers.copy(
        %{
          "src_environment" => "vfs",
          "src_path" => "/.runtime/secret.md",
          "dst_environment" => "vfs",
          "dst_path" => "/y.txt",
          "src_agent_id" => peer["agent_id"]
        },
        ctx
      )
    end
  end

  test "env.copy always writes a fresh isolated blob UUID even after backfill cutover is complete",
       %{caller: caller, peer: peer, ctx: ctx} do
    marker_name = SalixStore.CutoverMarkers.forwarded_blob_isolation_marker()
    prev_marker = SalixStore.CutoverMarkers.get(marker_name)

    SalixStore.CutoverMarkers.record(marker_name, %{
      "phase" => "complete",
      "run_id" => "test-clean-complete",
      "failed" => 0,
      "post_apply_verified" => true,
      "post_apply_live_shared_blob_uuids" => 0
    })

    on_exit(fn ->
      if is_nil(prev_marker) do
        SalixStore.Repo.query!("DELETE FROM salix_cutover_markers WHERE name = $1", [marker_name])
      else
        SalixStore.CutoverMarkers.record(marker_name, prev_marker)
      end
    end)

    src_entry = seed_file!(peer["agent_id"], "/notes/post-cutover.txt", "always-isolated-bytes")
    src_uuid = src_entry["ref"]["uuid"]

    assert {pull_content, [pull_event]} =
             Peers.copy(
               %{
                 "src_environment" => "vfs",
                 "src_path" => "/notes/post-cutover.txt",
                 "dst_environment" => "vfs",
                 "dst_path" => "/pulled/post-cutover.txt",
                 "src_agent_id" => peer["agent_id"]
               },
               ctx
             )

    assert Jason.decode!(pull_content)["copied"] == true
    assert pull_event["ref"]["uuid"] != src_uuid

    {:ok, _} =
      AgentWorkspace.seed_operation(caller["agent_id"], "apply-pull-post", %{"ok" => true}, [
        pull_event
      ])

    assert {:ok, "always-isolated-bytes"} =
             AgentWorkspace.read(caller["agent_id"], "/pulled/post-cutover.txt")
  end

  test "env.copy preserves exact bytes for legacy manifest entries missing nested ref.size",
       %{caller: caller, peer: peer, ctx: ctx} do
    {:ok, blob_outer_only} = SalixStore.Blob.put(peer["agent_id"], "abc")
    {:ok, blob_no_size} = SalixStore.Blob.put(peer["agent_id"], "abc")

    :ok =
      AgentWorkspace.prepare_seed(peer["agent_id"], %{
        "/legacy/outer-size.txt" => %{
          "ref" => %{"kind" => "blob", "uuid" => blob_outer_only.uuid},
          "size" => 3,
          "hash" => blob_outer_only.hash
        },
        "/legacy/no-size.txt" => %{
          "ref" => %{"kind" => "blob", "uuid" => blob_no_size.uuid}
        }
      })

    for {src_path, src_uuid, dst_path} <- [
          {"/legacy/outer-size.txt", blob_outer_only.uuid, "/dst/outer-size.txt"},
          {"/legacy/no-size.txt", blob_no_size.uuid, "/dst/no-size.txt"}
        ] do
      assert {content, [event]} =
               Peers.copy(
                 %{
                   "src_environment" => "vfs",
                   "src_path" => src_path,
                   "dst_environment" => "vfs",
                   "dst_path" => dst_path,
                   "src_agent_id" => peer["agent_id"]
                 },
                 ctx
               )

      decoded = Jason.decode!(content)
      assert decoded["copied"] == true
      assert decoded["size"] == 3
      assert event["size"] == 3
      assert event["ref"]["uuid"] != src_uuid

      {:ok, _} =
        AgentWorkspace.seed_operation(
          caller["agent_id"],
          "apply-" <> dst_path,
          %{"ok" => true},
          [event]
        )

      assert {:ok, "abc"} = AgentWorkspace.read(caller["agent_id"], dst_path)
    end
  end
end
