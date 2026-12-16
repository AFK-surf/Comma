defmodule SalixVoice.LiveControl.ModelAdapter do
  @moduledoc """
  The current frame's jpeg_base64 stays in memory for this request only.
  Never write it to history, storage, Backroom, or logs.
  """
  @callback coord_space(map()) :: :normalized_1000 | :pixel
  @callback model_id(map()) :: String.t()
  @callback next_action(map(), String.t(), map(), [map()]) ::
              {:ok, map(), map()} | {:error, term()}
end
