defmodule BillingCore.VoiceMetering do
  @moduledoc """
  Voice call metering seam (docs/messaging-voice.md).

  `SalixVoice.CallActor` calls `charge/1` once when a call ends, with the
  Group billing owner snapshot and two components: GPT-Live `model_seconds`
  and `carrier_seconds`. The charge uses the shared engine with
  `resource_kind: "voice"` and the idempotency key
  `voice:<carrier>:<carrier call ID>`, so a retry never charges twice.

  GPT-Live duration uses the catalog's per-second rate. Signal and direct
  WebSocket transport have no carrier charge. Other carriers remain pending
  until their own rate is available. A call without a billing owner is not charged.
  """

  require Logger

  @doc "Authorize a metered voice call against the current Group billing owner."
  def authorize(attrs) do
    case authorize_with_decision(attrs) do
      {:ok, _decision} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Authorize a metered voice call and return the full `BillingCore.FeeControl.Decision`
  so callers (such as `SalixVoice`) can forward `authorized_at` and `binding_version`
  to end-of-call settlement.
  """
  def authorize_with_decision(attrs) do
    owner = stringify(attrs[:owner_snapshot] || %{})

    if present?(owner["billing_account_id"]) do
      sku = attrs[:sku] || "gpt-live-1.2"

      estimate =
        BillingCore.FeeControl.estimate_list_credits(
          Map.merge(attrs, %{provider: "openai", sku: sku, resource_kind: :voice}),
          [%{component: :model_seconds, meter_unit: :second, quantity: 60}]
        )

      case BillingCore.FeeControl.authorize(%{
             repo: attrs[:repo],
             sql_runner: attrs[:sql_runner],
             billing_account_id: owner["billing_account_id"],
             resource_kind: :voice,
             action: :start,
             mode: :enforce,
             estimated_credits: estimate,
             provider: "openai",
             sku: sku,
             source: "voice_admission",
             source_key: "voice:#{attrs[:group_id]}:admission",
             row_context:
               Map.merge(owner, %{"entrypoint" => "voice_call", "actor_type" => "user"})
           }) do
        {:ok, %{allowed?: true} = decision} -> {:ok, decision}
        {:ok, decision} -> {:error, {:billing_unavailable, decision}}
        {:error, _} = error -> error
      end
    else
      {:ok,
       %BillingCore.FeeControl.Decision{
         allowed?: true,
         mode: :enforce,
         reason: "unattributed"
       }}
    end
  end

  @doc """
  Charge one ended call. Returns the engine result, or `{:unattributed, attrs}`
  when the owner snapshot names no billing account.
  """
  @spec charge(map()) :: term()
  def charge(attrs) when is_map(attrs) do
    owner = stringify(attrs[:owner_snapshot] || %{})
    account_id = owner["billing_account_id"]
    components = Enum.filter(attrs[:components] || [], &(quantity(&1) > 0))

    cond do
      not present?(account_id) ->
        {:unattributed, Map.take(attrs, [:source_key, :group_id, :tenant_id])}

      components == [] ->
        :ok

      true ->
        BillingCore.RepoCharges.charge_meter_event(%{
          repo: attrs[:repo],
          sql_runner: attrs[:sql_runner],
          resource_kind: "voice",
          billing_account_id: account_id,
          source_key: attrs[:source_key],
          provider: attrs[:provider],
          sku: attrs[:sku],
          metered_at: attrs[:metered_at] || SystemsClock.utc_now(),
          meter_components: Enum.map(components, &component/1),
          owner_snapshot: owner,
          surface: owner["surface"] || "unknown",
          product_owner_type: owner["product_owner_type"] || "unknown",
          product_owner_id: owner["product_owner_id"] || "unknown",
          tenant_id: owner["salix_tenant_id"] || attrs[:tenant_id],
          group_id: owner["salix_group_id"] || attrs[:group_id],
          entrypoint: "voice_call",
          actor_type: "system",
          carrier: attrs[:carrier],
          key_id: attrs[:key_id],
          authorized_at:
            attrs[:authorized_at] || attrs["authorized_at"] || owner["authorized_at"],
          binding_version:
            attrs[:binding_version] || attrs["binding_version"] || owner["binding_version"]
        })
        |> tap(&log_failure(&1, attrs))
    end
  end

  defp component(component) do
    %{
      component: component[:component],
      meter_unit: component[:meter_unit] || :second,
      quantity: quantity(component)
    }
  end

  defp quantity(%{quantity: quantity}) when is_integer(quantity) and quantity > 0, do: quantity
  defp quantity(_component), do: 0

  defp log_failure({:error, reason}, attrs),
    do:
      Logger.error(
        "voice charge failed source_key=#{attrs[:source_key]} reason=#{inspect(reason)}"
      )

  defp log_failure(_result, _attrs), do: :ok

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp stringify(_value), do: %{}

  defp present?(value), do: is_binary(value) and value != ""
end
