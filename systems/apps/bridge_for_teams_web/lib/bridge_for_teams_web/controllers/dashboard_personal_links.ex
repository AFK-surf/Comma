defmodule BridgeForTeamsWeb.DashboardPersonalLinks do
  @moduledoc """
  The dashboard side of a member's personal Comma link and the organization's
  task handoff switches (`BridgeForTeams.PersonalBridge`), for
  `DashboardAPIController`.

  The signed-in user sees and approves only their own memberships; Comma
  completes a link with the approved grant. The switches are read and written
  by organization owners and admins only (the controller's settings gate).

  It also serves the organization's CXO global read switch
  (`BridgeForTeams.CxoGlobalRead`): owners and admins read it, only owners
  change it.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  import Ecto.Query

  alias BridgeForTeams.{CxoGlobalRead, PersonalBridge, Repo}
  alias BridgeForTeams.Schema.{OrgMembership, Organization}

  @max_orgs 50

  @doc "The signed-in user's organizations and whether each has a personal link."
  def list(user) do
    links =
      from(m in OrgMembership,
        join: o in Organization,
        on: o.id == m.org_id,
        where: m.user_id == ^user.id and o.status == "active",
        order_by: [asc: o.name, asc: o.id],
        limit: @max_orgs,
        select: %{
          "org_id" => o.id,
          "org_name" => o.name,
          "org_slug" => o.slug,
          "linked" => not is_nil(m.personal_comma_user_id),
          "linked_at" => m.personal_linked_at
        }
      )
      |> Repo.all()

    {:ok, %{"personal_links" => links}}
  end

  @doc "The Comma account a link request names, and the user's organizations."
  def describe(user, params) do
    case PersonalBridge.describe_personal_link_request(user, params["request"]) do
      {:ok, %{comma_email: email, orgs: orgs}} ->
        origin = SystemsRuntime.get_env(:comma_web, :web_cookie_origin)

        {:ok,
         %{
           "comma_email" => email,
           "comma_origin" => if(is_binary(origin), do: String.trim_trailing(origin, "/")),
           "orgs" => Enum.map(orgs, &Map.new(&1, fn {k, v} -> {Atom.to_string(k), v} end))
         }}

      {:error, reason} ->
        error(reason)
    end
  end

  @doc "The signed-in member approves the link request for this organization."
  def approve(org, user, params) do
    case PersonalBridge.approve_personal_link(org, user, params["request"], audit_opts(user)) do
      {:ok, %{grant: grant, expires_in: expires_in}} ->
        {:ok, %{"grant" => grant, "expires_in" => expires_in}}

      {:error, reason} ->
        error(reason)
    end
  end

  @doc "The signed-in member ends their own personal link in this organization."
  def unlink(org, user) do
    case PersonalBridge.unlink_member_personal_link(org, user, audit_opts(user)) do
      {:ok, _link} -> {:ok, %{"linked" => false}}
      {:error, reason} -> error(reason)
    end
  end

  @doc "The organization's task handoff switches."
  def policy(org), do: {:ok, public_policy(PersonalBridge.handoff_policy(org))}

  @doc "Set the task handoff switches; owners and admins only (the caller's gate)."
  def update_policy(org, user, params) do
    case PersonalBridge.set_handoff_policy(
           org,
           Map.take(params, ~w(allow_cft_to_personal allow_personal_to_cft)),
           audit_opts(user)
         ) do
      {:ok, policy} -> {:ok, public_policy(policy)}
      {:error, reason} -> error(reason)
    end
  end

  @doc "The organization's CXO global read switch and since when it is on."
  def cxo_global_read(org), do: {:ok, CxoGlobalRead.public(CxoGlobalRead.status(org))}

  @doc "Turn CXO global read on or off; owners only (checked again under the org lock)."
  def update_cxo_global_read(org, user, params) do
    with enabled when is_boolean(enabled) <- params["enabled"],
         {:ok, status} <- CxoGlobalRead.set_enabled(org, enabled, audit_opts(user)) do
      {:ok, CxoGlobalRead.public(status)}
    else
      {:error, reason} -> error(reason)
      _not_boolean -> error(:invalid_policy)
    end
  end

  defp public_policy(policy),
    do: %{
      "allow_cft_to_personal" => policy.allow_cft_to_personal,
      "allow_personal_to_cft" => policy.allow_personal_to_cft
    }

  defp audit_opts(user),
    do: [
      actor_user_id: user.id,
      actor_label: user.email,
      request_id: SystemsRuntime.Proc.uuid()
    ]

  defp error(reason) when reason in [:invalid_request, :expired_request],
    do:
      {:error, 422, Atom.to_string(reason),
       gettext("This link request is no longer valid. Start again from Comma."), %{}}

  defp error(:not_member),
    do: {:error, 404, "org_not_found", gettext("Organization not found."), %{}}

  defp error(:not_found),
    do: {:error, 404, "not_linked", gettext("No personal Comma account is linked here."), %{}}

  defp error(:comma_account_in_use),
    do:
      {:error, 409, "comma_account_in_use",
       gettext("This Comma account belongs to another member of the organization."), %{}}

  defp error(:forbidden), do: BridgeForTeamsWeb.DashboardSettings.forbidden()

  defp error(:personal_link_disabled),
    do:
      {:error, 503, "personal_link_disabled",
       gettext("Linking a personal Comma account is not available yet."), %{}}

  defp error(:invalid_policy),
    do: {:error, 422, "invalid_policy", gettext("Each switch is on or off."), %{}}

  defp error(:unavailable),
    do:
      {:error, 503, "unavailable",
       gettext("This could not be done just now. Nothing has changed."), %{}}

  defp error(_reason),
    do: {:error, 500, "write_failed", gettext("That change could not be saved."), %{}}
end
