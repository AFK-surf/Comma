defmodule Comma.PointToAsk.Availability do
  @moduledoc "Controls which Users can send screen context with Quick Chat."

  alias Comma.DesktopFeatureFlags, as: Flags

  @spec enabled_for?(map() | String.t() | nil) :: boolean()
  def enabled_for?(user) do
    Flags.enabled_for?(
      Flags.overrides(),
      user_id(user),
      :point_to_ask_enabled,
      :point_to_ask_user_ids
    )
  end

  @spec check(map() | String.t() | nil) :: :ok | {:error, :point_to_ask_unavailable}
  def check(user),
    do: if(enabled_for?(user), do: :ok, else: {:error, :point_to_ask_unavailable})

  defp user_id(%{"id" => id}), do: id
  defp user_id(id) when is_binary(id), do: id
  defp user_id(_user), do: nil
end
