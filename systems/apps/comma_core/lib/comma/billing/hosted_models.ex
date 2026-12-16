defmodule Comma.Billing.HostedModels do
  @moduledoc """
  The `:billing_core, :llm_billing_policy` port for Comma: the free Router
  main-model rule (`Comma.Billing.RouterModels`) and the hosted model
  allowance (docs/billing-models.md#hosted-model-allowance).

  `BillingCore.LLMMetering.before_llm_call/1` calls `admit_model/1` for every
  call that is not tenant-funded, before the fee check. The account's policy
  comes from `BillingCore.HostedModels`; the outbound `(provider, model)`
  maps to a catalog id through `SalixAgent.Models`.
  """

  require Logger

  @behaviour SalixAgent.HostedModelPolicy

  @doc """
  The hosted model policy of `account_id` (`BillingCore.HostedModels.resolve/2`)
  for the runtime's model choice (`SalixAgent.HostedModelPolicy`).
  """
  @impl SalixAgent.HostedModelPolicy
  def policy(account_id) do
    case BillingCore.HostedModels.resolve(account_id) do
      {:ok, %{policy: policy}} -> {:ok, policy}
      {:error, _reason} = error -> error
    end
  end

  # Platform work that is not a chat model choice: Jev decisions, the balance
  # probe that names no model, and the Proactive image that the platform
  # records at no charge (`settlement: "record"`). Each caller sets its purpose
  # explicitly. Every other call is checked, including hosted image and video
  # generation.
  @exempt_purposes ~w(decision billing_probe)

  def free_call?(fact), do: Comma.Billing.RouterModels.free_call?(fact)

  @doc """
  `:ok` when the account's hosted model policy allows the call's model.
  `{:error, :model_not_in_plan}` when it does not, or when the request names
  no catalog model. `{:error, reason}` when the policy cannot be read; the
  caller refuses the call.
  """
  @spec admit_model(map()) :: :ok | {:error, term()}
  def admit_model(%{billing_account_id: account_id} = fact) do
    if exempt?(fact[:model_purpose], fact[:settlement]) do
      :ok
    else
      case BillingCore.HostedModels.resolve(account_id,
             repo: fact[:repo],
             sql_runner: fact[:sql_runner]
           ) do
        {:ok, %{policy: %{"mode" => "unrestricted"}}} ->
          :ok

        {:ok, %{policy: policy}} ->
          case SalixAgent.Models.catalog_id(fact[:provider], fact[:model]) do
            {:ok, id} ->
              if SalixAgent.Models.policy_allows?(policy, id),
                do: :ok,
                else: {:error, :model_not_in_plan}

            :error ->
              Logger.warning(
                "hosted model route has no catalog id provider=#{bounded(fact[:provider])}"
              )

              {:error, :model_not_in_plan}
          end

        {:error, reason} = error ->
          Logger.warning("hosted model policy refused a call reason=#{reason}")
          error
      end
    end
  end

  defp bounded(value) when is_binary(value), do: String.slice(value, 0, 64)
  defp bounded(_value), do: "none"

  defp exempt?(purpose, settlement) when is_atom(purpose) and not is_nil(purpose),
    do: exempt?(Atom.to_string(purpose), settlement)

  defp exempt?("proactive_image", settlement), do: settlement == "record"
  defp exempt?(purpose, _settlement) when is_binary(purpose), do: purpose in @exempt_purposes
  defp exempt?(_purpose, _settlement), do: false
end
