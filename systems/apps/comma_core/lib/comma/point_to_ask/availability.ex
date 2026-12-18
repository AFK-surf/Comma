defmodule Comma.PointToAsk.Availability do
  @moduledoc "Controls which Users can send screen context with Quick Chat (generally available)."

  @spec enabled_for?(map() | String.t() | nil) :: boolean()
  def enabled_for?(_user), do: true

  @spec check(map() | String.t() | nil) :: :ok
  def check(_user), do: :ok
end
