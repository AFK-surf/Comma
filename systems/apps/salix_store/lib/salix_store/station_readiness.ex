defmodule SalixStore.StationReadiness do
  @moduledoc """
  Whether a device can take Salix Tasks, read from the `tasks` capability its
  Connector run reports, and how its user upgrades it when it cannot.

  - `tasks` 2: a Comma station that speaks the current Tasks protocol
    (task.invite/put/post/hello): ready.
  - no `tasks`: the device runs the old Go connector (`salix-connect`), which
    runs no Task: `device_needs_station`. Its user installs the Comma desktop
    app (it includes the station) or the standalone station.
  - another `tasks` (1: task.changed/read/post): a station too old for the
    current protocol: `station_outdated`. Its user updates the desktop app, or
    a standalone station with `comma-station update` or its Updates page.

  A station whose computer's Device Access is below Full (`access` "read" or
  "off") reports no `tasks`, whatever station it runs (`metadataMessage` in
  systems/station/src/connector/connector.ts). `check/1` says
  `device_needs_station` of it, and Comma's device rows keep that value.
  `check_with_access/1` says `device_needs_access`: its user sets Access to
  Full and installs nothing.

  The reason is structured (`refusal/1`) so pages can say it in their own
  language; `instructions/1` is the English text for agents and APIs.
  """

  @tasks 2

  @type refusal :: %{required(String.t()) => String.t() | integer() | nil}

  @doc "The Tasks protocol version a station must report to take Tasks."
  @spec tasks_version() :: pos_integer()
  def tasks_version, do: @tasks

  @doc """
  `:ready`, or `{:device_needs_station, info}` / `{:station_outdated, info}`
  for a device's capabilities map (the device's `meta.capabilities`, or a
  projected environment's `capabilities`).
  """
  @spec check(map() | nil) ::
          :ready | {:device_needs_station, refusal()} | {:station_outdated, refusal()}
  def check(capabilities) do
    case tasks(capabilities) do
      @tasks -> :ready
      nil -> {:device_needs_station, info("device_needs_station", nil)}
      older -> {:station_outdated, info("station_outdated", older)}
    end
  end

  @doc """
  `check/1` as the `tasks_readiness` a connected device shows to its pages and
  to Agents: "ready", or why its station cannot take Tasks
  ("device_needs_station", "station_outdated").

  A station whose computer is below Full access reports no `tasks`, so this
  says "device_needs_station" of it. A caller that shows the reason reads the
  device's `access` capability first, or uses `tasks_readiness_with_access/1`.
  """
  @spec tasks_readiness(map() | nil) :: String.t()
  def tasks_readiness(capabilities), do: readiness_name(check(capabilities))

  @doc """
  `check_with_access/1` as a `tasks_readiness` value: as `tasks_readiness/1`,
  but "device_needs_access" for a station below Full access.
  """
  @spec tasks_readiness_with_access(map() | nil) :: String.t()
  def tasks_readiness_with_access(capabilities),
    do: readiness_name(check_with_access(capabilities))

  @doc "Whether a device's capabilities map declares `multi_session_tasks: true`."
  @spec multi_session_ready?(map() | nil) :: boolean()
  def multi_session_ready?(%{"multi_session_tasks" => true}), do: true
  def multi_session_ready?(%{multi_session_tasks: true}), do: true
  def multi_session_ready?(_capabilities), do: false

  @doc """
  `:ready`, or `{:device_needs_station, info}` / `{:station_outdated, info}`
  for a device taking a multi-session Task (`tasks: 2` AND `multi_session_tasks: true`).
  """
  @spec check_multi_session(map() | nil) ::
          :ready | {:device_needs_station, refusal()} | {:station_outdated, refusal()}
  def check_multi_session(capabilities) do
    case check(capabilities) do
      :ready ->
        if multi_session_ready?(capabilities) do
          :ready
        else
          {:station_outdated,
           info("station_outdated", tasks(capabilities))
           |> Map.put("required_capability", "multi_session_tasks")}
        end

      other ->
        other
    end
  end

  @doc """
  `check/1`, but `{:device_needs_access, info}` for a computer that reports no
  `tasks` because its Device Access is below Full. For callers that tell the
  user what to do.
  """
  @spec check_with_access(map() | nil) ::
          :ready
          | {:device_needs_access, refusal()}
          | {:device_needs_station, refusal()}
          | {:station_outdated, refusal()}
  def check_with_access(capabilities) do
    case {check(capabilities), access(capabilities)} do
      {{:device_needs_station, _info}, access} when access in ["read", "off"] ->
        {:device_needs_access, %{"reason" => "device_needs_access", "access" => access}}

      {readiness, _access} ->
        readiness
    end
  end

  @doc "The structured reason a device cannot take Tasks, or nil when it can."
  @spec refusal(map() | nil) :: refusal() | nil
  def refusal(capabilities) do
    case check(capabilities) do
      :ready -> nil
      {_reason, info} -> info
    end
  end

  @doc "What the user does, in English, for a reason from `check/1`."
  @spec instructions(
          :device_needs_access
          | :device_needs_station
          | :station_outdated
          | String.t()
        ) :: String.t()
  def instructions(reason) when reason in [:device_needs_access, "device_needs_access"],
    do:
      "This computer's Device Access is below Full, so it cannot take Tasks. " <>
        "Set Access to Full in Comma Settings > Devices; it needs no other install."

  def instructions(reason) when reason in [:device_needs_station, "device_needs_station"],
    do:
      "This device has no station, so it cannot take Tasks. " <>
        "Install the Comma desktop app on it (it includes the station), " <>
        "or install the station with the command from Add station in Comma."

  def instructions(reason) when reason in [:station_outdated, "station_outdated"],
    do:
      "This device's station is too old to take Tasks. " <>
        "Update the Comma desktop app, or on a standalone station " <>
        "run `comma-station update` or use its Updates page."

  defp readiness_name(:ready), do: "ready"
  defp readiness_name({reason, _info}), do: Atom.to_string(reason)

  defp info(reason, tasks),
    do: %{"reason" => reason, "tasks" => tasks, "required_tasks" => @tasks}

  defp tasks(%{"tasks" => tasks}), do: tasks
  defp tasks(%{tasks: tasks}), do: tasks
  defp tasks(_capabilities), do: nil

  defp access(%{"access" => access}), do: access
  defp access(%{access: access}), do: access
  defp access(_capabilities), do: nil
end
