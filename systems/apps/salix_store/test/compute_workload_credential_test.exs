defmodule SalixStore.Compute.WorkloadCredentialTest do
  use SystemsClock.Case, async: false

  alias SalixStore.Compute.WorkloadCredential

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      String.duplicate("k", 32)
    )

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, previous),
        else: SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)
    end)

    :ok
  end

  test "signed credential is exact-workload and exact-scope while public metadata stays provider-neutral" do
    assert {:ok, credential} =
             WorkloadCredential.issue("workload-1", "runtime-1", ["runtime"], 60)

    assert {:ok, claims} =
             WorkloadCredential.verify(credential["token"], "workload-1", "runtime")

    assert claims["runtime_instance_id"] == "runtime-1"
    refute Map.has_key?(claims, "provider")
    refute Map.has_key?(claims, "host")
    refute Map.has_key?(claims, "operator")
    refute Map.has_key?(claims, "registration_id")
    refute Map.has_key?(claims, "lease_id")
    refute Map.has_key?(claims, "endpoint")
    refute Map.has_key?(credential, "claims")
    refute inspect(Map.drop(credential, ["token"])) =~ credential["token"]

    assert {:error, :invalid_workload_credential} =
             WorkloadCredential.verify(credential["token"], "workload-2", "runtime")

    assert {:error, :invalid_workload_credential} =
             WorkloadCredential.verify(credential["token"], "workload-1", "hosting")
  end

  test "tampering and unavailable signer fail closed without echoing the token" do
    assert {:ok, credential} = WorkloadCredential.issue("workload-1", nil, ["runtime"], 60)
    tampered = credential["token"] <> "x"

    result = WorkloadCredential.verify(tampered, "workload-1", "runtime")
    assert result == {:error, :invalid_workload_credential}
    refute inspect(result) =~ credential["token"]

    SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)

    assert {:error, :credential_signer_unavailable} =
             WorkloadCredential.issue("workload-1", nil, ["runtime"], 60)

    assert {:error, :credential_signer_unavailable} =
             WorkloadCredential.verify_connect(credential["token"])
  end
end
