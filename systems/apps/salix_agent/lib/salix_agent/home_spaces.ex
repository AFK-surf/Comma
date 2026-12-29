defmodule SalixAgent.HomeSpaces do
  @moduledoc """
  Home Spaces & Widgets availability for tool disclosure, tool execution
  (`home.space.*`, `home.widget.*`), and `ui.create` `$size` / level-5
  capabilities.

  Home Spaces & Widgets is generally available for all workspaces; guest
  restrictions are enforced independently by `SalixAgent.GuestPolicy`.
  """

  @doc "Returns true when `tool_name` belongs to the Home Spaces & Widgets tool family."
  @spec home_tool?(String.t() | term()) :: boolean()
  def home_tool?(name) when is_binary(name) do
    String.starts_with?(name, "home.space.") or String.starts_with?(name, "home.widget.")
  end

  def home_tool?(_), do: false

  @doc "Returns true for all non-guest contexts (Home Spaces & Widgets is GA)."
  @spec enabled?(map() | nil) :: boolean()
  def enabled?(%{guest_policy: :restricted}), do: false
  def enabled?(%{"guest_policy" => "restricted"}), do: false
  def enabled?(_ctx), do: true

  @doc "Disclosure filter compatible with `SalixAgent.ToolDisclosure`."
  @spec allowed_disclosure?(map(), map()) :: boolean()
  def allowed_disclosure?(ctx, candidate) when is_map(candidate) do
    name = Map.get(candidate, "name") || Map.get(candidate, :name)
    allowed_tool?(ctx, name)
  end

  def allowed_disclosure?(_ctx, _candidate), do: true

  @doc "Execution guard for `home.space.*` and `home.widget.*` tool handlers."
  @spec allowed_tool?(map(), String.t() | term()) :: boolean()
  def allowed_tool?(ctx, name) do
    if home_tool?(name), do: enabled?(ctx), else: true
  end
end
