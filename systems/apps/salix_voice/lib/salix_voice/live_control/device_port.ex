defmodule SalixVoice.LiveControl.DevicePort do
  @moduledoc "One physical screen lease. A lost action reply has unknown outcome."
  @callback open(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback frame_req(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback act(map(), map()) :: {:ok, map()} | {:error, term()}
  @callback cancel_act(map(), map()) :: :ok | {:error, term()}
  @callback heartbeat(map()) :: :ok | {:error, term()}
  @callback close(map()) :: :ok | {:error, term()}
  @optional_callbacks cancel_act: 2
end
