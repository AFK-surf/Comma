defmodule BridgeForTeamsWeb.DashboardMemberImPolicy do
  @moduledoc """
  Dashboard API adapter for organization-level member personal IM policies
  (`BridgeForTeams.MemberImPolicy`). Active organization owners and admins may
  read and update both switches.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.MemberImPolicy
  alias BridgeForTeamsWeb.DashboardSettings

  @doc "Current member IM policy switches."
  def policy(org), do: {:ok, public(MemberImPolicy.policy(org))}

  @doc "Updates member IM policy switches; owners and admins only."
  def update(org, user, params) do
    opts = [
      actor_user_id: user.id,
      actor_label: user.email,
      request_id: SystemsRuntime.Proc.uuid()
    ]

    case MemberImPolicy.set(org, params, opts) do
      {:ok, policy} ->
        {:ok, public(policy)}

      {:error, :forbidden} ->
        DashboardSettings.forbidden()

      {:error, reason} ->
        error(reason)
    end
  end

  @doc "On-demand live permission health check for the organization's Feishu/Lark OAuth apps."
  def health(org, _user, params) do
    with {:ok, providers} <- parse_health_providers(params["provider"]) do
      refresh? = params["refresh"] in [true, "true", "1"]
      policy = MemberImPolicy.policy(org)

      opts = [
        refresh: refresh?,
        disabled_capabilities: policy.disabled_personal_im_capabilities,
        require_directory_email_match: policy.require_directory_email_match
      ]

      results =
        Enum.reduce_while(providers, {:ok, []}, fn provider, {:ok, acc} ->
          case salix_client().oauth_app_health(org.salix_tenant_id, provider, opts) do
            {:ok, %{} = report} ->
              {:cont, {:ok, [report | acc]}}

            {:error, {:bad_request, msg}} ->
              {:halt, {:error, 400, "invalid_provider", msg, %{}}}

            {:error, _reason} ->
              {:halt,
               {:error, 503, "salix_unavailable",
                gettext("App permission check is temporarily unavailable."), %{}}}
          end
        end)

      case results do
        {:ok, list} -> {:ok, %{"providers" => Enum.reverse(list)}}
        {:error, _, _, _, _} = err -> err
      end
    end
  end

  defp parse_health_providers(nil), do: {:ok, ["feishu", "lark"]}
  defp parse_health_providers(""), do: {:ok, ["feishu", "lark"]}

  defp parse_health_providers(provider) when is_binary(provider) do
    case String.downcase(String.trim(provider)) do
      p when p in ["feishu", "lark"] -> {:ok, [p]}
      "" -> {:ok, ["feishu", "lark"]}
      _ -> {:error, 400, "invalid_provider", gettext("Provider must be feishu or lark."), %{}}
    end
  end

  defp parse_health_providers(_other),
    do: {:error, 400, "invalid_provider", gettext("Provider must be feishu or lark."), %{}}

  defp salix_client,
    do: SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client, BridgeForTeams.Salix.Erpc)

  defp public(policy) do
    %{
      "require_directory_email_match" => policy.require_directory_email_match,
      "personal_im_attribution_suffix" => policy.personal_im_attribution_suffix,
      "disabled_personal_im_capabilities" => policy.disabled_personal_im_capabilities,
      "standing_memory_enabled" => policy.standing_memory_enabled
    }
  end

  defp error(:invalid_policy),
    do: {:error, 422, "invalid_policy", gettext("Each switch is on or off."), %{}}

  defp error(:org_not_found),
    do: {:error, 404, "org_not_found", gettext("Organization not found."), %{}}

  defp error(_reason),
    do: {:error, 500, "write_failed", gettext("That change could not be saved."), %{}}
end
