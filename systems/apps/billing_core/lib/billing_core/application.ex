defmodule BillingCore.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    repo_children =
      if SystemsRuntime.get_env(:billing_core, :start_repo, false) do
        [BillingCore.Repo]
      else
        []
      end

    children =
      repo_children
      |> Kernel.++([BillingCore.PricingCoverage.Cache])
      |> maybe_add(
        SystemsRuntime.get_env(
          :billing_core,
          :pending_charge_worker_enabled,
          repo_children != []
        ),
        BillingCore.Metering.PendingChargeWorker
      )
      |> maybe_add(
        SystemsRuntime.get_env(:billing_core, :media_job_sweeper_enabled, repo_children != []),
        BillingCore.MediaJobs.Sweeper
      )

    children =
      maybe_add(
        children,
        SystemsRuntime.get_env(:billing_core, :llm_usage_worker_enabled, true),
        {SalixAnalytics.TypedSinkWorker, llm_usage_worker_opts()}
      )

    SystemsRuntime.Supervisor.start_link(children,
      strategy: :one_for_one,
      name: BillingCore.Supervisor
    )
  end

  @doc false
  def llm_usage_worker_opts(overrides \\ %{}) do
    Keyword.merge(
      [
        name: BillingCore.Metering.LLMUsageWorker,
        sink: BillingCore.Metering.LLMUsageSink,
        sink_name: "llm_usage",
        retry_on_error: true
      ],
      Enum.to_list(overrides)
    )
  end

  defp maybe_add(children, true, child), do: children ++ [child]
  defp maybe_add(children, _enabled, _child), do: children
end
