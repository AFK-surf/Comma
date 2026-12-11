defmodule BridgeForTeamsWeb.OperatorReachableCommitTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias BridgeForTeams.{Operators, Repo}
  alias BridgeForTeams.Schema.{Project, ReconcileOutbox}
  alias Ecto.Adapters.SQL.Sandbox

  test "readers observe both reachable rows together" do
    project = %Project{id: SystemsRuntime.Proc.uuid()}
    rows = from(r in ReconcileOutbox, where: r.aggregate_id == ^project.id)
    reader = self()
    id = {__MODULE__, project.id}
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(id, event, &__MODULE__.inserted/4, nil)

    try do
      writer =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Process.put(:watch_operator_insert, reader)
            Operators.enqueue_reachable(project)
          end)
        end)

      pid =
        receive do
          {:first_insert, pid} -> pid
        end

      visible = Sandbox.unboxed_run(Repo, fn -> Repo.aggregate(rows, :count) end)
      send(pid, :finish_pair)
      assert :ok = Task.await(writer, :infinity)
      assert Sandbox.unboxed_run(Repo, fn -> Repo.aggregate(rows, :count) end) == 2
      assert visible == 0
    after
      :telemetry.detach(id)
      Sandbox.unboxed_run(Repo, fn -> Repo.delete_all(rows) end)
    end
  end

  def inserted(_event, _measurements, %{source: "reconcile_outbox", query: query}, _config) do
    if String.starts_with?(query, "INSERT") do
      if reader = Process.delete(:watch_operator_insert) do
        send(reader, {:first_insert, self()})

        receive do
          :finish_pair -> :ok
        end
      end
    end
  end

  def inserted(_event, _measurements, _metadata, _config), do: :ok
end
