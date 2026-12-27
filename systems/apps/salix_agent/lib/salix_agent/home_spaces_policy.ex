defmodule SalixAgent.HomeSpacesPolicy do
  @moduledoc """
  Feature-flag gate for Home Spaces & Widgets tools (`home.space.*`, `home.widget.*`).

  When `home_spaces_enabled` is `false` (the default), all `home.space.*` and
  `home.widget.*` tools are hidden from tool disclosure and rejected at execution
  time, and the Router UI prompt stays byte-for-byte identical to `main` (zero
  extra prompt tokens and zero accidental triggers).
  """

  @doc "Returns true when `tool_name` belongs to the Home Spaces & Widgets tool family."
  @spec home_tool?(String.t() | term()) :: boolean()
  def home_tool?(name) when is_binary(name) do
    String.starts_with?(name, "home.space.") or String.starts_with?(name, "home.widget.")
  end

  def home_tool?(_), do: false

  @doc "Returns true when Home Spaces is enabled for `ctx`."
  @spec enabled?(map() | nil) :: boolean()
  def enabled?(ctx) when is_map(ctx) do
    case Map.fetch(ctx, :home_spaces_enabled) do
      {:ok, flag} when is_boolean(flag) ->
        flag

      _ ->
        case Map.fetch(ctx, "home_spaces_enabled") do
          {:ok, flag} when is_boolean(flag) -> flag
          _ -> check_runtime_flag(ctx)
        end
    end
  end

  def enabled?(_), do: check_runtime_flag(%{})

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
    if home_tool?(name) do
      enabled?(ctx)
    else
      true
    end
  end

  defp check_runtime_flag(ctx) do
    availability = Module.concat([Comma, HomeSpaces, Availability])

    if Code.ensure_loaded?(availability) and
         function_exported?(availability, :enabled_for_ctx?, 1) do
      apply(availability, :enabled_for_ctx?, [ctx]) == true
    else
      SystemsRuntime.get_env(:comma_core, :home_spaces_enabled, false) == true
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
