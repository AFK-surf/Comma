defmodule SalixWeb.VMAuthorization do
  @moduledoc """
  The fee control of VM time. `authorize_vm/1` answers `:ok`,
  `{:error, {:billing_unavailable, decision}}` for a refusal that asking
  again does not change, or `{:error, reason}` for one that is not decided
  now. A month's organization pool whose next grant is planned but not yet
  given (`grant_pending`) is not decided: what runs keeps running until the
  grant lands.

  With `require_metered: true` (a keepalive's grant and its 15-minute
  checks, `SalixWeb.CodingSandboxes.Keepalive`) the time must be charged to
  credits: an account whose usage is recorded at no charge
  (`allowed_unlimited`) is refused as `keepalive_requires_metered_billing`.
  """
  @callback authorize_vm(map()) :: :ok | {:error, term()}

  @doc "The refusal of time that must be charged to credits and would not be."
  def metered_refusal(decision \\ %{}) do
    {:error,
     {:billing_unavailable,
      Map.merge(decision, %{
        allowed?: false,
        would_block: true,
        reason: "keepalive_requires_metered_billing"
      })}}
  end

  defmodule Noop do
    @moduledoc false
    @behaviour SalixWeb.VMAuthorization

    @impl true
    def authorize_vm(_attrs), do: :ok
  end

  defmodule BillingCore do
    @moduledoc false
    @behaviour SalixWeb.VMAuthorization

    @impl true
    def authorize_vm(attrs) do
      owner = attrs[:billing_owner] || %{}

      account_id = owner["billing_account_id"] || owner[:billing_account_id]
      entrypoint = attrs[:entrypoint] || "cloud_vm_reconcile"
      actor_type = attrs[:actor_type] || "system"

      provider = attrs[:provider] || "cloudflare"
      sku = attrs[:sku] || "runtime-minimum"
      fee_control = Module.concat([:BillingCore, :FeeControl])

      # Keepalive meters ready time in 15-minute segments.
      estimate =
        apply(fee_control, :estimate_list_credits, [
          %{provider: provider, sku: sku, resource_kind: :vm},
          [%{component: :runtime, meter_unit: :second, quantity: 900}]
        ])

      request =
        Module.concat([:BillingCore, :FeeControl, :Request])
        |> struct(%{
          billing_account_id: account_id,
          resource_kind: :vm,
          action: attrs[:action] || :resume,
          mode: :enforce,
          estimated_credits: estimate,
          balance_snapshot: attrs[:balance_snapshot] || owner["balance_snapshot"] || 0,
          provider: provider,
          sku: sku,
          typed_sink: attrs[:typed_sink],
          source: "vm_authorization",
          source_key: attrs[:source_key] || "vm:#{account_id}:#{entrypoint}",
          row_context: %{
            "billing_account_id" => account_id,
            "surface" => owner["surface"] || owner[:surface] || "unknown",
            "product_owner_type" =>
              owner["product_owner_type"] || owner[:product_owner_type] || "unknown",
            "product_owner_id" =>
              owner["product_owner_id"] || owner[:product_owner_id] || "unknown",
            "tenant_id" => owner["salix_tenant_id"] || owner[:salix_tenant_id] || "",
            "group_id" => owner["salix_group_id"] || owner[:salix_group_id] || "",
            "entrypoint" => entrypoint,
            "actor_type" => actor_type
          }
        })

      case apply(fee_control, :authorize, [request]) do
        {:ok, %{allowed?: true, reason: "allowed_unlimited"} = decision} ->
          if attrs[:require_metered] == true,
            do: SalixWeb.VMAuthorization.metered_refusal(decision),
            else: :ok

        {:ok, %{allowed?: true}} ->
          :ok

        {:ok, %{grant_pending: true}} ->
          {:error, :pool_grant_pending}

        {:ok, decision} ->
          {:error, {:billing_unavailable, decision}}

        {:error, _} = err ->
          err
      end
    end
  end
end
