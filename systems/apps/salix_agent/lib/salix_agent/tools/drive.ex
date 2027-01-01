defmodule SalixAgent.Tools.Drive do
  @moduledoc "The user's Comma Drive, as mounted at `/drive/...`."

  alias SalixAgent.{Drive, DriveMount, OrganizationDriveMount}

  @wait SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()

  def defs do
    [
      {"drive.status",
       "Whether the user's Comma Drive is reachable from this agent right now, and whether it can be written. The Drive is mounted at /drive/... for the fs.* tools.\n\nfs.list_files(\"/drive\") browses it, fs.read_file reads, fs.write_file publishes as the Drive's hosted copy (a device's own version of the same path is kept beside it), fs.delete_file withdraws the hosted copy only. fs.glob and fs.grep over the whole tree do not include the Drive: pass pattern /drive/... (or prefix: \"/drive\") to fs.glob, and pass prefix: \"/drive\" to fs.grep (its pattern matches file contents).\n\nWhen the personal cloud /drive mount is unavailable, check an online connected desktop computer (device.list / device.get) before concluding the user's personal Comma Drive is unreachable: ONLY when the desktop command environment has `SYNCH_DATA_DIR` set (authorizing this Workspace's Drive on that machine), use `synch source ls` / `synch ls comma-drive` to locate active or added shared spaces and sync roots. If `SYNCH_DATA_DIR` is unset, do NOT guess or read default disk folders like `~/Comma Drive` or `%USERPROFILE%\\Comma Drive` (the machine may belong to another Workspace or account). Never use a personal computer's local sync folder as a fallback for /org.\n\nIn a Team Workspace or CFT Swarm the organization's shared Drive is a separate mount, /org. When this agent reaches it, the result also has organization_drive with its mount and whether it can be written: browse it with fs.list_files(\"/org\"), read it with fs.read_file and fs.stat_file, search it with fs.grep using prefix: \"/org\" or fs.glob using pattern /org/... (or prefix: \"/org\"). fs.move_file does not work there. Takes no arguments.",
       &__MODULE__.status/2, @wait}
    ]
  end

  def status(_args, ctx) do
    ctx
    |> drive_status()
    |> put_organization_drive(OrganizationDriveMount.status(ctx))
    |> Jason.encode!()
  end

  defp drive_status(ctx) do
    base = %{"mount" => DriveMount.prefix()}

    case Drive.status(ctx) do
      {:ok, status} ->
        Map.merge(base, %{
          "available" => status.available,
          "writable" => status.writable,
          "detail" => status.detail
        })

      {:error, reason} ->
        Map.merge(base, %{
          "available" => false,
          "writable" => false,
          "detail" => DriveMount.describe(reason)
        })
    end
  end

  defp put_organization_drive(status, %{available: true, writable: writable}) do
    Map.put(status, "organization_drive", %{
      "mount" => "/org",
      "available" => true,
      "writable" => writable
    })
  end

  defp put_organization_drive(status, _organization_drive), do: status
end
