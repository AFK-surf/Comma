defmodule SalixAgent.VoiceDevicePolicyTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.VoiceDevicePolicy

  defmodule FakeOwnerDispatch do
    def device_owner(_agent_id, "dev-owned-u1"), do: {:ok, "usr_1"}
    def device_owner(_agent_id, "dev-owned-u2"), do: {:ok, "usr_2"}
    def device_owner(_agent_id, "dev-unowned"), do: {:ok, nil}
    def device_owner(_agent_id, "dev-error"), do: {:error, :unavailable}
  end

  setup do
    prev = SystemsRuntime.get_env(:salix_agent, :env_dispatch)
    SystemsRuntime.put_env(:salix_agent, :env_dispatch, FakeOwnerDispatch)

    on_exit(fn ->
      if is_nil(prev),
        do: SystemsRuntime.delete_env(:salix_agent, :env_dispatch),
        else: SystemsRuntime.put_env(:salix_agent, :env_dispatch, prev)
    end)

    :ok
  end

  test "worker internal origin with voice_caller_user_id enforces owner match and fails closed on lookup error" do
    worker_ctx = %{
      agent_id: "agt_worker_1",
      trusted_origins: [
        %{"provider" => "internal", "voice_caller_user_id" => "usr_1"}
      ]
    }

    assert :ok = VoiceDevicePolicy.authorize(worker_ctx, device_ids: ["dev-owned-u1"])
    assert :ok = VoiceDevicePolicy.authorize(worker_ctx, device_ids: ["dev-unowned"])

    assert {:error, msg_other} =
             VoiceDevicePolicy.authorize(worker_ctx, device_ids: ["dev-owned-u2"])

    assert msg_other =~ "voice_device_access_denied:"

    assert {:error, msg_err} = VoiceDevicePolicy.authorize(worker_ctx, device_ids: ["dev-error"])
    assert msg_err =~ "voice_device_access_denied:"
  end
end
