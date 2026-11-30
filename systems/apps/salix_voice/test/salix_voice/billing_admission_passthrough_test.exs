defmodule SalixVoice.BillingAdmissionPassthroughTest do
  use ExUnit.Case, async: false

  defmodule FakeGroupDirectory do
    def get_group(group_id) do
      {:ok,
       %{
         "group_id" => group_id,
         "billing_owner" => %{
           "billing_account_id" => "ba_team_ws_wsp_voice_1",
           "surface" => "comma",
           "product_owner_type" => "workspace",
           "product_owner_id" => "wsp_voice_1"
         }
       }}
    end
  end

  defmodule FakeVoiceMetering do
    def authorize(_attrs) do
      {:ok, %{authorized_at: ~U[2026-11-27 10:00:00.000000Z], binding_version: 5}}
    end

    def charge(attrs) do
      if pid = SystemsRuntime.get_env(:salix_voice, :test_charge_pid) do
        send(pid, {:voice_charged, attrs})
      end

      :ok
    end
  end

  setup do
    prev_metering = SystemsRuntime.get_env(:salix_voice, :metering_mod)
    prev_dir = SystemsRuntime.get_env(:salix_voice, :group_directory_mod)
    prev_pid = SystemsRuntime.get_env(:salix_voice, :test_charge_pid)

    SystemsRuntime.put_env(:salix_voice, :metering_mod, FakeVoiceMetering)
    SystemsRuntime.put_env(:salix_voice, :group_directory_mod, FakeGroupDirectory)
    SystemsRuntime.put_env(:salix_voice, :test_charge_pid, self())

    on_exit(fn ->
      restore_env(:metering_mod, prev_metering)
      restore_env(:group_directory_mod, prev_dir)
      restore_env(:test_charge_pid, prev_pid)
    end)

    :ok
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_voice, key)
  defp restore_env(key, val), do: SystemsRuntime.put_env(:salix_voice, key, val)

  test "authorize_decision captures authorized_at and binding_version and CallActor.metering_attrs passes them through" do
    assert {:ok, admission} =
             SalixVoice.authorize_decision(%{group_id: "grp_v1", sku: "gpt-live-1"})

    assert admission.authorized_at == ~U[2026-11-27 10:00:00.000000Z]
    assert admission.binding_version == 5

    attrs =
      SalixVoice.CallActor.metering_attrs(%{
        call_id: "vc_1",
        carrier: :ws,
        carrier_call_id: "vc_1",
        group_id: "grp_v1",
        tenant_id: "tnt_1",
        connect_id: "cnt_1",
        key_id: nil,
        sku: "gpt-live-1",
        started_mono: 0,
        attached_mono: 0,
        model_started_mono: 0,
        model_closed_mono: 1_000_000_000,
        ended_mono: 1_000_000_000,
        model_usage: %{"seconds" => 12},
        model_transport_lost?: false,
        billing_admission: admission
      })

    assert attrs.authorized_at == ~U[2026-11-27 10:00:00.000000Z]
    assert attrs.binding_version == 5
  end

  test "charge/3 synchronously persists durable retry intent via :metering_retry_mod before returning and propagates enqueue failure" do
    defmodule FailingVoiceMetering do
      def charge(_attrs), do: {:error, :db_unavailable}
    end

    defmodule FakeRetryQueue do
      def enqueue(attrs, label) do
        if pid = SystemsRuntime.get_env(:salix_voice, :test_charge_pid) do
          send(pid, {:enqueued_voice_retry, attrs, label})
        end

        {:ok, :queued}
      end
    end

    defmodule FailingRetryQueue do
      def enqueue(_attrs, _label), do: {:error, :oban_unavailable}
    end

    prev_retry = SystemsRuntime.get_env(:salix_voice, :metering_retry_mod)
    SystemsRuntime.put_env(:salix_voice, :metering_mod, FailingVoiceMetering)
    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, FakeRetryQueue)

    on_exit(fn ->
      restore_env(:metering_retry_mod, prev_retry)
    end)

    auth_at = ~U[2026-11-27 10:00:00.000000Z]

    attrs = %{
      source_key: "voice:ws:vc_fail_1",
      provider: "openai",
      sku: "gpt-live-1",
      carrier: :ws,
      authorized_at: auth_at,
      binding_version: 9,
      owner_snapshot: %{"billing_account_id" => "ba_team_ws_wsp_voice_1"},
      components: [%{component: "model_seconds", meter_unit: :second, quantity: 15}]
    }

    # Persists synchronously BEFORE charge/3 returns :ok (so assert_received passes immediately!)
    assert :ok = SalixVoice.charge("grp_v1", attrs, "vc_fail_1")
    assert_received {:enqueued_voice_retry, queued_attrs, "vc_fail_1"}

    assert queued_attrs.source_key == "voice:ws:vc_fail_1"
    assert queued_attrs.authorized_at == auth_at
    assert queued_attrs.binding_version == 9
    assert queued_attrs.owner_snapshot == %{"billing_account_id" => "ba_team_ws_wsp_voice_1"}

    # When durable enqueue fails, charge/3 MUST return {:error, reason} instead of :ok
    SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, FailingRetryQueue)
    assert {:error, :oban_unavailable} = SalixVoice.charge("grp_v1", attrs, "vc_fail_2")
  end
end
