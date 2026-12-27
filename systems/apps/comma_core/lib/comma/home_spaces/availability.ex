defmodule Comma.HomeSpaces.Availability do
  @moduledoc """
  The Home Spaces & Widgets feature flag (`home_spaces_enabled`, default `false`).

  - `comma.home_spaces_enabled` (`:comma_core, :home_spaces_enabled`) turns
    it on for every User.
  - `comma.home_spaces_user_ids` (`:comma_core, :home_spaces_user_ids`)
    turns it on for these Comma User ids only.

  Admin overrides in `Comma.DesktopFeatureFlags` take precedence over config
  defaults. Registered Users can opt in through Debug (`PUT /v1/comma/me/desktop-flags`)
  unless an admin explicitly disables `home_spaces_enabled`.
  """

  import Ecto.Query

  alias Comma.DesktopFeatureFlags, as: Flags
  alias Comma.Repo

  @doc "Whether `user` (a public User map, or its id) has Home Spaces enabled."
  @spec enabled_for?(map() | String.t() | nil) :: boolean()
  def enabled_for?(user), do: enabled?(Flags.overrides(), user_id(user))

  @doc """
  Whether Home Spaces is enabled for a SalixAgent tool/disclosure context (`ctx`).
  Checks the global switch first; if unset, checks personal opt-in / allowlist for
  the explicit user or the owner of `ctx.group_id`.
  """
  @spec enabled_for_ctx?(map() | nil) :: boolean()
  def enabled_for_ctx?(ctx) when is_map(ctx) do
    flags = Flags.overrides()

    cond do
      Flags.value(flags, :home_spaces_enabled) == true ->
        true

      true ->
        uid =
          user_id(Map.get(ctx, :user_id) || Map.get(ctx, "user_id")) ||
            user_id(Map.get(ctx, :owner_id) || Map.get(ctx, "owner_id")) ||
            owner_id_for_group(Map.get(ctx, :group_id) || Map.get(ctx, "group_id"))

        enabled?(flags, uid)
    end
  end

  def enabled_for_ctx?(_), do: enabled_for?(nil)

  @spec check(map() | String.t() | nil) :: :ok | {:error, :home_spaces_unavailable}
  def check(user) do
    if enabled_for?(user), do: :ok, else: {:error, :home_spaces_unavailable}
  end

  defp enabled?(flags, id) do
    Flags.enabled_for?(flags, id, :home_spaces_enabled, :home_spaces_user_ids)
  end

  defp owner_id_for_group(group_id) when is_binary(group_id) and group_id != "" do
    Repo.one(
      from(w in "comma_workspaces",
        where: w.salix_group_id == ^group_id,
        select: w.owner_user_id,
        limit: 1
      )
    )
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp owner_id_for_group(_), do: nil

  defp user_id(%{"id" => id}), do: user_id(id)
  defp user_id(%{id: id}), do: user_id(id)

  defp user_id(id) when is_binary(id) do
    trimmed = String.trim(id)
    if trimmed == "", do: nil, else: trimmed
  end

  defp user_id(_), do: nil
end
