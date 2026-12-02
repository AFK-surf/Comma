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
end
