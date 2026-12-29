defmodule BridgeForTeams.PresetReflectionLoops do
  @moduledoc "Installs one persistent reflection Task and renders each eligible wake."
  require Logger
  alias BridgeForTeams.ProactiveReflection
  alias BridgeForTeams.Salix.Client

  @presets [
    {"2h", "Proactive reflection", %{"every_minutes" => 120}}
  ]

  def ensure_seeded(opts), do: ProactiveReflection.batch(opts, &seed/4)

  defp seed(project, org, _, _) do
    group = project.salix_group_id

    with :ok <- ProactiveReflection.check_billing(org),
         {:ok, router} <- ProactiveReflection.fetch_router_agent_id(group) do
      for {cadence, name, trigger} <- @presets do
        key = "cft-preset-loop-#{cadence}:#{group}"

        attrs = %{
          "client_request_id" => key,
          "title" => name,
          "content" => name,
          "conversation_metadata" => %{
            "proactive_reflection" => %{"preset" => true, "cadence" => cadence}
          },
          "loop" => %{"cadence" => trigger}
        }

        with {:ok, request} <- Client.call_optional(:lookup_task_create_request, [group, key]),
             {:ok, %{"conversation_id" => id} = created} <- task(request, group, router, attrs),
             {:ok, :installed} <-
               Client.call_optional(:install_reflection_loop, [
                 group,
                 id,
                 cadence,
                 %{"name" => name, "worker_id" => created["worker_agent_id"]}
               ]) do
          {:started, cadence, key}
        else
          {:error, reason} ->
            Logger.warning(
              "preset reflection seed deferred cadence=#{cadence} reason=#{inspect(reason, limit: 4, printable_limit: 80)}"
            )

            {:error, cadence, reason}

          other ->
            other
        end
      end
    else
      {:skip, reason} -> [{:skipped, reason}]
    end
  end

  defp task(%{"disposition" => "not_created"}, group, router, attrs),
    do:
      Client.call_optional(:create_preset_reflection_task, [
        %{"group_id" => group, "router_id" => router, "task" => attrs}
      ])

  # A deleted Task retains its reservation. Never recreate it.
  defp task(%{"disposition" => "reserved_task_unavailable"}, group, _, %{
         "client_request_id" => key
       }) do
    Logger.debug("preset reflection task unavailable group=#{group} key=#{key}")
    {:skip, :unavailable}
  end

  defp task(%{"disposition" => "created"} = request, _, _, _), do: {:ok, request}
  defp task(%{"disposition" => other}, _, _, _), do: {:error, {:unexpected_disposition, other}}
  defp task(_, _, _, _), do: {:error, {:unexpected_disposition, nil}}

  def enabled?, do: ProactiveReflection.Worker.enabled?()

  def wake(group, cadence, wake_ctx \\ %{}) do
    if enabled?(),
      do: ProactiveReflection.preset_prompt(group, cadence, SystemsClock.utc_now(), wake_ctx),
      else: {:skip, :disabled}
  end
end
