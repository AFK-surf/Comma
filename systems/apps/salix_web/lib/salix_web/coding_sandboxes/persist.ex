defmodule SalixWeb.CodingSandboxes.Persist do
  @moduledoc false

  require Logger

  alias SalixStore.CodingSandboxes, as: Store
  alias SalixWeb.{L4ES, StationTasks}

  @mount_path "/persist"
  @size_limit_gib 20

  # A run keeps its chosen mode across retries. When a subsequent run changes
  # mode, park the old disk name so that switching back can reuse that sandbox.
  def plan(%{spec: spec, generation: generation} = workload, new_name) do
    disk = existing_disk(%{"disk" => spec["disk"], "disk_generation" => spec["disk_generation"]})

    if Store.shared?(workload) do
      mode = spec["persist_mode"] || "local"

      wanted =
        if spec["persist_run_generation"] == generation or is_binary(spec["sandbox"]),
          do: mode,
          else: configured_mode()

      fresh = %{"disk" => mode_name(wanted, new_name), "disk_generation" => generation}
      standby = spec["persist_standby_disk"]

      {selected, parked} =
        if wanted == mode, do: {disk || fresh, standby}, else: {standby || fresh, disk}

      Map.merge(selected, %{
        "persist_mode" => wanted,
        "persist_run_generation" => generation,
        "persist_standby_disk" => parked
      })
    else
      disk || %{"disk" => new_name, "disk_generation" => generation}
    end
  end

  defp existing_disk(%{"disk" => name} = disk) when is_binary(name), do: disk
  defp existing_disk(_), do: nil

  defp mode_name("local", name), do: name <> "-b"
  defp mode_name("volume", name), do: name

  defp configured_mode do
    case L4ES.config() do
      %{persist_volumes_enabled: true, persist_bypass: false} -> "volume"
      _ -> "local"
    end
  end

  def prepare(spec, %{"persist_mode" => "volume"}, epoch) do
    group = spec["group_id"]
    hash = Store.member_key(group, spec["member_user_id"])
    # L4ES accepts up to 31 lowercase ASCII characters, digits or hyphens.
    name = "persist-" <> String.slice(hash, 7, 23)

    case L4ES.ensure_volume(group, name,
           epoch: epoch,
           mount_path: @mount_path,
           size_limit_gib: @size_limit_gib
         ) do
      {:ok, _volume} ->
        {:ok, name}

      {:error, {fence, _}} = error when fence in [:workspace_fenced, :workspace_epoch_mismatch] ->
        error

      {:error, {_, status, _}} ->
        {:error, "L4ES could not prepare /persist (HTTP #{status})"}

      {:error, _} ->
        {:error, "L4ES could not prepare /persist"}
    end
  end

  def prepare(_spec, _plan, _epoch), do: {:ok, nil}

  # A previous mount can still be releasing its lease. Remaking the target
  # sandbox would discard its cache without releasing the other holder.
  def volume_busy?(volume, "Persistent volume " <> message) when is_binary(volume),
    do: String.contains?(message, " is already attached to active sandbox ")

  def volume_busy?(volume, "The sandbox's persistent volume is attached to active sandbox " <> _)
      when is_binary(volume),
      do: true

  def volume_busy?(_volume, _reason), do: false

  def env(env, nil), do: env
  def env(env, _volume), do: Map.put(env, "COMMA_PERSIST_DIR", @mount_path)

  def notice_cold_disk(
        %{
          generation: generation,
          spec: %{"persist_mode" => "volume"} = spec
        } = task,
        %{"state" => "running", "volume_id" => volume_id} = sandbox
      )
      when is_binary(volume_id) do
    first_invited = spec["first_invited_generation"] || spec["invited_generation"]

    if is_integer(first_invited) and first_invited < generation and
         spec["cold_disk_generation"] != generation and
         fresh_disk?(sandbox, spec["disk_generation"] == generation) do
      case StationTasks.notice(
             spec["group_id"],
             spec["conversation_id"],
             spec["agent_id"],
             "cold_disk:#{generation}",
             "The sandbox restarted on a fresh local disk ($HOME and /workspace), so use " <>
               "the restored /persist volume to recover saved files and restart background processes as needed."
           ) do
        {:ok, _} ->
          Store.update(Store.task_ref(task), fn live ->
            if live.generation == generation,
              do: {:ok, Map.put(live.spec, "cold_disk_generation", generation)},
              else: {:error, :stale_generation}
          end)

        {:error, reason} ->
          Logger.warning(
            "a coding sandbox's cold disk notice was not written: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  def notice_cold_disk(_task, _sandbox), do: :ok

  # At ready, L4ES sets data_status to retained even for a newly created disk.
  # The node's boot result tells whether it reused the disk on this run.
  defp fresh_disk?(%{"data_reused" => true}, _new_disk), do: false
  defp fresh_disk?(%{"data_reused" => false}, _new_disk), do: true
  defp fresh_disk?(%{"data_reset" => true}, _new_disk), do: true
  defp fresh_disk?(%{"data_status" => "missing"}, _new_disk), do: true
  defp fresh_disk?(_sandbox, new_disk), do: new_disk
end
