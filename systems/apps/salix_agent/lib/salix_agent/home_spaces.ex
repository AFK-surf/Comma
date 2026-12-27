defmodule SalixAgent.HomeSpaces do
  @moduledoc """
  Whether Home Spaces (`home_spaces_enabled`) is on for the Group a tool call or
  a disclosure belongs to.

  Comma owns the flag (`Comma.HomeSpaces.Availability`: the admin policy, then
  the choice of the Group's owner). Salix asks it as `SalixAgent.TeamWorkspace`
  does, without a compile-time dependency. An answer Salix cannot get is off: a
  client that lacks Home Spaces must not receive its widgets.
  """

  @availability :"Elixir.Comma.HomeSpaces.Availability"

  @spec enabled?(map()) :: boolean()
  def enabled?(ctx) when is_map(ctx) do
    case ctx[:group_id] || ctx["group_id"] do
      group_id when is_binary(group_id) and group_id != "" -> group_enabled?(group_id)
      _ -> false
    end
  end

  def enabled?(_ctx), do: false

  defp group_enabled?(group_id) do
    availability = SystemsRuntime.get_env(:salix_agent, :home_spaces_mod, @availability)

    Code.ensure_loaded?(availability) and
      function_exported?(availability, :enabled_for_ctx?, 1) and
      apply(availability, :enabled_for_ctx?, [%{group_id: group_id}]) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
