defmodule Salix.Bindings.MeetingConnectDispatchTest do
  use SystemsClock.Case, async: false

  alias Salix.Bindings.MeetingConnectDispatch
  alias Salix.Control.{Groups, Tenants}
  alias SalixEnv.Registry
  alias SalixMeet.Store
  alias SalixStore.{CodingSandboxes, Ids, Keys, S3}

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    case SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      nil -> start_supervised!(SalixStore.S3.Fake)
      _pid -> SalixStore.S3.Fake.reset()
    end

    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, previous) end)
    :ok
  end

  test "send rejects a payload connector identity that differs from durable meeting state" do
    assert {:ok, _doc, _etag} =
             Store.create_once("meeting-connect-identity",
               state: %{
                 "group_id" => "group-connect-identity",
                 "connect_id" => "durable-connect"
               }
             )

    assert {:error, :meeting_connector_identity_mismatch} =
             MeetingConnectDispatch.send_chat(%{
               "meeting_id" => "meeting-connect-identity",
               "group_id" => "group-connect-identity",
               "runtime_source" => "connected_runtime",
               "connect_id" => "different-connect",
               "text" => "hello"
             })
  end

  test "chat before automatic placement returns a bounded error" do
    assert {:error, :meeting_runtime_not_selected} =
             MeetingConnectDispatch.send_chat(%{
               "meeting_id" => "meeting-awaiting-placement",
               "runtime_source" => "automatic",
               "text" => "hello"
             })
  end

  test "meeting dispatch skips >100 dev-sbx-* coding sandboxes to reach a ready meeting runtime" do
    {:ok, tenant} = Tenants.create(%{"name" => "Meeting Dispatch Tenant"})
    {:ok, group} = Groups.create(%{"name" => "Meeting Dispatch Group"}, tenant["tenant_id"])

    for idx <- 1..105 do
      sbx_id =
        CodingSandboxes.device_id("cnv1_#{String.pad_leading(Integer.to_string(idx), 4, "0")}")

      {:ok, _} =
        S3.put(
          Keys.ctl_group_device(tenant["tenant_id"], group["group_id"], sbx_id),
          Jason.encode!(%{
            "device_id" => sbx_id,
            "tenant_id" => tenant["tenant_id"],
            "group_id" => group["group_id"],
            "status" => "disconnected",
            "meta" => %{"kind" => "coding_sandbox"}
          })
        )
    end

    meeting_device = Ids.new_device_id()

    {:ok, _run, _record} =
      Registry.connect("meeting-node", %{
        "tenant_id" => tenant["tenant_id"],
        "group_id" => group["group_id"],
        "device_id" => meeting_device,
        "connector_id" => "conn-meeting",
        "connect_id" => "durable-meeting-connect",
        "capabilities" => %{"meeting_runtime" => true}
      })

    assert {:ok, _doc, _etag} =
             Store.create_once("meeting-past-sandboxes",
               state: %{
                 "group_id" => group["group_id"],
                 "connect_id" => "durable-meeting-connect"
               }
             )

    # Selecting the meeting runtime succeeds (reaches Bridge dispatch instead of :no_meeting_runtime_available).
    S3.Fake.reset_read_log()

    result =
      MeetingConnectDispatch.send_chat(%{
        "meeting_id" => "meeting-past-sandboxes",
        "group_id" => group["group_id"],
        "runtime_source" => "connected_runtime",
        "connect_id" => "durable-meeting-connect",
        "text" => "hello"
      })

    refute result == {:error, :no_meeting_runtime_available}

    reads = S3.Fake.read_log(SystemsRuntime.Proc.self())

    refute Enum.any?(reads, fn
             {:get, key} -> String.contains?(key, "dev-sbx-")
             _ -> false
           end)
  end

  test "automatic placement routes guest personal meetings directly to native_runtime even when a connected meeting station exists" do
    {:ok, tenant} = Tenants.create(%{"name" => "Guest Native Tenant"})
    {:ok, group} = Groups.create(%{"name" => "Guest Native Group"}, tenant["tenant_id"])

    {:ok, _run, _record} =
      Registry.connect("station-node", %{
        "tenant_id" => tenant["tenant_id"],
        "group_id" => group["group_id"],
        "device_id" => Ids.new_device_id(),
        "connector_id" => "conn-station",
        "connect_id" => "station-connect-1",
        "capabilities" => %{"meeting_runtime" => true}
      })

    meeting_id = "mtg-guest-native-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, _doc, _etag} =
      Store.create_once(meeting_id,
        state: %{
          "tenant_id" => tenant["tenant_id"],
          "group_id" => group["group_id"],
          "provider" => "comma",
          "meet_url" => "https://meet.google.com/abc-defg-hij",
          "comma_ref" => %{"personal_bot" => true},
          "runtime_source" => "automatic",
          "runtime_policy" => %{"source" => "automatic", "join_as" => "guest"},
          "join_dispatch" => %{"status" => "dispatching", "generation" => "gen-guest-1"}
        }
      )

    # Dispatching selects native_runtime before invoking SalixMeetNative (which fails without token_factory
    # or succeeds in test), proving connected_runtime was bypassed.
    _ =
      MeetingConnectDispatch.join(%{
        "meeting_id" => meeting_id,
        "tenant_id" => tenant["tenant_id"],
        "group_id" => group["group_id"],
        "meet_url" => "https://meet.google.com/abc-defg-hij",
        "comma_ref" => %{"personal_bot" => true},
        "runtime_source" => "automatic",
        "runtime_policy" => %{"source" => "automatic", "join_as" => "guest"},
        "join_dispatch_generation" => "gen-guest-1"
      })

    assert {:ok, %{"state" => %{"runtime_target" => %{"source" => "native_runtime"}}}, _etag} =
             Store.get(meeting_id)
  end

  test "MeetingNativeRuntime.leave returns :runtime_unreachable when remote native_node is unreachable" do
    meeting_id = "mtg-unreachable-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, _doc, _etag} =
             Store.create_once(meeting_id,
               state: %{
                 "group_id" => "group-unreachable",
                 "runtime_source" => "native_runtime",
                 "native_node" => "unreachable_node@127.0.0.1",
                 "status" => "active"
               }
             )

    assert {:error, :runtime_unreachable} =
             Salix.Bindings.MeetingNativeRuntime.leave(%{
               "meeting_id" => meeting_id,
               "native_node" => "unreachable_node@127.0.0.1"
             })

    unknown_node = "never_seen_node_#{SystemsRuntime.Proc.unique_integer([:positive])}@127.0.0.1"

    assert {:ok, _doc, _etag} =
             Store.update_state_retrying(meeting_id, &Map.put(&1, "native_node", unknown_node))

    assert {:error, :runtime_unreachable} =
             Salix.Bindings.MeetingNativeRuntime.leave(%{
               "meeting_id" => meeting_id,
               "native_node" => unknown_node
             })

    assert {:ok, :unavailable} =
             Salix.Bindings.MeetingNativeRuntime.session_status(%{
               "meeting_id" => meeting_id,
               "timeout_ms" => 100
             })

    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown_node) end
  end
end
