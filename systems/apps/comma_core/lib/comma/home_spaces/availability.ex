defmodule Comma.HomeSpaces.Availability do
  @moduledoc """
  Home Spaces & Widgets availability (generally available for all users).

  The `home_spaces_enabled` feature flag is retired; database columns remain in
  place for zero-downtime rolling compatibility and API endpoints continue to
  report `home_spaces_enabled: true` for older clients.
  """

  @doc "Home Spaces & Widgets is enabled for every User."
  @spec enabled_for?(map() | String.t() | nil) :: true
  def enabled_for?(_user), do: true

  @doc "Home Spaces & Widgets is enabled for every SalixAgent context."
  @spec enabled_for_ctx?(map() | nil) :: true
  def enabled_for_ctx?(_ctx), do: true

  @spec check(map() | String.t() | nil) :: :ok
  def check(_user), do: :ok
end
