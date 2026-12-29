defmodule SalixStore.IntelligentUI do
  @moduledoc """
  Feature-flag and capability gating for Comma Intelligent UI (`CIR v1`, Level 6).

  While production clients are still at `<= Level 5`, Intelligent UI defaults to
  disabled so Router prompts, inline `<UI>` compilation, and `ui.create(code)`
  stay on Level 4/5 declarative views until explicitly enabled via runtime config
  (`config :salix_store, :intelligent_ui_enabled, true`) or per-context
  capability flag (`intelligent_ui_enabled: true`).
  """

  @doc """
  Returns whether Intelligent UI (`CIR v1`, Level 6) is globally enabled.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    SystemsRuntime.get_env(:salix_store, :intelligent_ui_enabled, false) == true
  end

  @doc """
  Returns whether Intelligent UI (`CIR v1`, Level 6) is enabled for the given
  context/disclosure map or keyword options.

  An explicit boolean in `ctx`/`opts` (`:intelligent_ui_enabled` or
  `"intelligent_ui_enabled"`) takes precedence over the global config default.
  """
  @spec enabled?(map() | keyword() | nil) :: boolean()
  def enabled?(opts) when is_list(opts) do
    case Keyword.fetch(opts, :intelligent_ui_enabled) do
      {:ok, val} when is_boolean(val) -> val
      _ -> enabled?()
    end
  end

  def enabled?(ctx) when is_map(ctx) do
    cond do
      is_boolean(Map.get(ctx, :intelligent_ui_enabled)) ->
        Map.get(ctx, :intelligent_ui_enabled)

      is_boolean(Map.get(ctx, "intelligent_ui_enabled")) ->
        Map.get(ctx, "intelligent_ui_enabled")

      true ->
        enabled?()
    end
  end

  def enabled?(_), do: enabled?()
end
