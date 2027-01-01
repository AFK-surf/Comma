defmodule BridgeForTeamsWeb.DashboardAPIController do
  @moduledoc """
  JSON API for the React dashboard (`clients/apps/bft`).

  The SPA is served same-origin, so these endpoints use the browser session
  (`:dashboard_api` pipeline). Every org-scoped action resolves the org and the
  caller's membership first. A caller who is not a member gets the same 404 as
  an unknown slug, so the endpoint does not reveal which orgs exist.
  """
  use BridgeForTeamsWeb.Dashboard, :controller
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  import BridgeForTeamsWeb.ProjectAPIResponse, only: [send_ok: 2, send_ok: 3, send_error: 5]

  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.CLI.Login, as: CLILogin

  alias BridgeForTeams.{
    Accounts,
    Agents,
    Analytics,
    DashboardProjection,
    Environments,
    GroupCoverage,
    Memberships,
    Onboarding,
    Orgs,
    Projects,
    Sites,
    WhatsNew
  }

  alias BridgeForTeamsWeb.{
    DashboardCLILogin,
    DashboardDailyBrief,
    DashboardDataPolicy,
    DashboardHealth,
    DashboardMeetings,
    DashboardMemberImPolicy,
    DashboardMembers,
    DashboardModelAccounts,
    DashboardOnboardingWizard,
    DashboardTeamOnboarding,
    DashboardPersonalLinks,
    DashboardPlugins,
    DashboardProjects,
    DashboardRunners,
    DashboardSettings,
    DashboardSwarmAgents,
    DashboardSwarmConnections,
    DashboardSwarmDevices,
    DashboardProjectCreationRequests,
    DashboardSwarmGovernance,
    DashboardSwarmPlugins,
    DashboardSwarmSettings,
    DashboardSwarmSkills,
    DashboardSwarmStillfail,
    DashboardUsage,
    DashboardSwarmTaskDetail,
    DashboardOrgSchedules,
    DashboardSwarmLoops,
    DashboardSwarmTasks,
    DashboardLarkSuiteTriage,
    DashboardCrossSwarmAsks,
    DashboardDreamingSkills,
    DashboardDreaming,
    DashboardTriage,
    JSON
  }

  # The Overview's Websites panel lists at most this many sites.
  @overview_site_limit 50

  @admin_roles ~w(owner admin)
  # Names of members waiting for an OAuth client that the Overview shows.
  @oauth_waiting_limit 5

  def session(conn, _params) do
    user = conn.assigns.current_user
    send_ok(conn, %{"user" => public_user(user), "orgs" => public_orgs(conn)})
  end

  def org_billing_overview(conn, %{"org" => slug}) do
    org_billing_action(conn, slug, fn org, _user ->
      BridgeForTeams.OrgTopup.get_billing_overview(org)
    end)
  end

  def org_topup_checkout(conn, %{"org" => slug} = params) do
    org_billing_action(conn, slug, fn org, _user ->
      BridgeForTeams.OrgTopup.create_topup_checkout(org, params, dashboard_base_url(conn))
    end)
  end

  def org_billing_setup_checkout(conn, %{"org" => slug}) do
    org_billing_action(conn, slug, fn org, _user ->
      with {:ok, session} <-
             BridgeForTeams.OrgTopup.create_setup_checkout(org, dashboard_base_url(conn)) do
        {:ok, Map.take(session, ["id", "url"])}
      end
    end)
  end

  def org_billing_setup_intent(conn, %{"org" => slug}) do
    org_billing_action(
      conn,
      slug,
      fn org, _user -> BridgeForTeams.OrgTopup.create_setup_intent(org) end,
      fn conn, %{client_secret: secret} ->
        BridgeForTeamsWeb.JSON.send_json(conn, %{ok: true, data: %{client_secret: secret}})
      end
    )
  end

  def org_billing_auto_topup(conn, %{"org" => slug} = params) do
    with %{halted: false} = conn <-
           if(params["enabled"] == false,
             do: conn,
             else: BridgeForTeamsWeb.OfacGeo.enforce(conn, :json)
           ) do
      org_billing_action(conn, slug, fn org, user ->
        BridgeForTeams.OrgTopup.update_auto_topup(org, params, user)
      end)
    end
  end

  def org_seat_checkout(conn, %{"org" => slug} = params) do
    org_billing_action(conn, slug, fn org, user ->
      return_url =
        dashboard_base_url(conn) <>
          "/orgs/" <> URI.encode_www_form(org.slug) <> "/settings/billing"

      with {:ok, session} <-
             BridgeForTeams.TeamWorkspaceSeats.dashboard_checkout(org, user, params, return_url) do
        {:ok, Map.take(session, ["id", "url"])}
      end
    end)
  end

  def org_seat_change(conn, %{"org" => slug} = params) do
    org_billing_action(conn, slug, fn org, user ->
      BridgeForTeams.TeamWorkspaceSeats.dashboard_change(org, user, params)
    end)
  end

  defp org_billing_action(conn, slug, action, render \\ &send_ok/2) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    admin_action(
      conn,
      slug,
      fn org, user ->
        case action.(org, user) do
          {:ok, _} = result ->
            result

          {:error, {:team_seat_limit_reached, details}} ->
            {:error, 402, "team_seat_limit_reached", "Select enough seats for all members.",
             details}

          {:error, {:team_seat_change_unknown, details}} ->
            {:error, 503, "team_seat_change_unknown",
             "Retry the same change to check its status.", details}

          {:error, :insufficient_role} ->
            :not_found

          {:error, reason}
          when reason in [
                 :teams_self_serve_account,
                 :teams_managed_account,
                 :team_seat_price_not_configured,
                 :team_seat_change_pending,
                 :team_seat_paid_cycle_required,
                 :team_seat_subscription_required,
                 :team_seat_proration_mismatch,
                 :team_seat_change_rejected,
                 :team_seat_operation_key_conflict,
                 :team_seat_dispute_pending,
                 :team_seat_period_changed,
                 :team_seat_billing_mode_unsupported,
                 :subscription_already_exists,
                 :subscription_checkout_pending
               ] ->
            {:error, 409, Atom.to_string(reason), "Check the current subscription and try again.",
             %{}}

          {:error, reason}
          when reason in [
                 :invalid_topup_amount,
                 :invalid_auto_topup,
                 :payment_method_required,
                 :invalid_team_seat_quantity,
                 :invalid_team_seat_operation_key,
                 :team_seat_change_too_small
               ] ->
            {:error, 422, Atom.to_string(reason), "Check the billing settings and try again.",
             %{}}

          {:error, _} ->
            {:error, 503, "teams_billing_unavailable", "Billing is unavailable. Try again later.",
             %{}}
        end
      end,
      render
    )
  end

  def teams_billing_portal(conn, %{"org" => slug}) do
    admin_action(conn, slug, fn org, _user ->
      base =
        SystemsRuntime.fetch_env!(:bridge_for_teams_web, :public_base_url)
        |> String.trim_trailing("/")

      case BridgeForTeams.PaidSignup.portal(
             org,
             base <> "/orgs/" <> URI.encode_www_form(org.slug) <> "/settings/general"
           ) do
        {:ok, portal} ->
          {:ok, Map.take(portal, ["url"])}

        {:error, _} ->
          {:error, 503, "teams_billing_unavailable", "Billing is unavailable. Try again later.",
           %{}}
      end
    end)
  end

  def teams_billing_renew(conn, %{"org" => slug} = params) do
    admin_action(conn, slug, fn org, _user ->
      base =
        SystemsRuntime.fetch_env!(:bridge_for_teams_web, :public_base_url)
        |> String.trim_trailing("/")

      case BridgeForTeams.PaidSignup.renew_with_quote(org, params, params["quote_token"], base) do
        {:ok, checkout} ->
          {:ok, Map.take(checkout, ["url"])}

        {:error, reason} ->
          teams_renew_error(reason)
      end
    end)
  end

  defp teams_renew_error(reason)
       when reason in [:quote_expired, :invalid_quote_token, :quote_signing_unconfigured] do
    {:error, 422, "quote_expired",
     "This payment session has expired. Re-open this page to start payment again.", %{}}
  end

  defp teams_renew_error({:invalid_seats_range, _, _} = reason),
    do: teams_renew_seat_error(reason)

  defp teams_renew_error({:invalid_seats_min, _} = reason), do: teams_renew_seat_error(reason)

  defp teams_renew_error(:subscription_already_exists) do
    {:error, 409, "subscription_already_exists",
     "A subscription already exists. Use Manage billing to update its payment method.", %{}}
  end

  defp teams_renew_error(:future_cycle_already_paid) do
    {:error, 409, "future_cycle_already_paid", "The next billing period is already paid.", %{}}
  end

  defp teams_renew_error(:subscription_checkout_pending) do
    {:error, 409, "subscription_checkout_pending",
     "A checkout session is already in progress. Finish or wait for it to expire before starting another.",
     %{}}
  end

  defp teams_renew_error(:m2square_country_unavailable) do
    {:error, 422, "m2square_country_unavailable",
     "Local payment is not available for this country.",
     %{"fields" => %{"country" => ["Local payment is not available for this country."]}}}
  end

  defp teams_renew_error(:invalid_seats) do
    {:error, 422, "invalid_seats", "Choose between 30 and 48 seats.",
     %{"fields" => %{"seats" => ["Choose between 30 and 48 seats."]}}}
  end

  defp teams_renew_error(:teams_seats_below_minimum) do
    {:error, 422, "teams_seats_below_minimum", "Seat count must cover all licensed seats.",
     %{
       "fields" => %{"seats" => ["Seat count must cover all licensed seats."]}
     }}
  end

  defp teams_renew_error(:amount_out_of_bounds) do
    {:error, 422, "amount_out_of_bounds",
     "Selected seat count exceeds the local payment transaction limit for this country.",
     %{
       "fields" => %{
         "seats" => ["Exceeds the local payment transaction limit for this country."]
       }
     }}
  end

  defp teams_renew_error({:payer_invalid, field_reason}) do
    {field, message} =
      case field_reason do
        :invalid_firstname -> {"firstname", "Enter a valid first name."}
        :invalid_lastname -> {"lastname", "Enter a valid last name."}
        :invalid_email -> {"email", "Enter a valid email address."}
        :invalid_phone -> {"phone", "Enter a valid phone number."}
        :invalid_doc_number -> {"doc_number", "Enter a valid 11-digit CPF."}
        :unsupported_payment_type -> {"payment_type", "Choose a supported payment method."}
        :passport_requires_net_banking -> {"payment_type", "Passport requires online banking."}
        :invalid_beneficiary_type -> {"beneficiary_type", "Choose a supported document type."}
        :invalid_beneficiary_id -> {"beneficiary_id", "Enter a valid document number."}
        _ -> {nil, "Check your payment details and try again."}
      end

    details = if field, do: %{"fields" => %{field => [message]}}, else: %{}
    {:error, 422, Atom.to_string(field_reason), message, details}
  end

  defp teams_renew_error(_other) do
    {:error, 503, "teams_billing_unavailable", "Checkout is unavailable. Try again later.", %{}}
  end

  defp teams_renew_seat_error({:invalid_seats_range, min, max}),
    do: invalid_renew_seats("Enter between #{min} and #{max} seats.")

  defp teams_renew_seat_error({:invalid_seats_min, min}),
    do: invalid_renew_seats("Enter at least #{min} seats.")

  defp invalid_renew_seats(message) do
    {:error, 422, "invalid_seats", message, %{"fields" => %{"seats" => [message]}}}
  end

  def context(conn, %{"org" => slug}) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user) do
      admin? = role in @admin_roles

      :ok = WhatsNew.ensure_current()

      send_ok(conn, %{
        "user" => public_user(user),
        "whats_new" => WhatsNew.list(conn.assigns.locale),
        "orgs" => public_orgs(conn),
        "org" => %{"slug" => org.slug, "name" => org.name, "role" => role},
        "capabilities" => %{
          "operations" => admin?,
          "group_coverage" => GroupCoverage.details_allowed?(org, user, role),
          "usage" => admin?,
          "triage" => admin?,
          "data_policy" => admin?,
          "meetings" => admin?,
          "daily_brief" => admin?,
          "settings" => admin?
        },
        "projects" =>
          org.id
          |> Projects.list_projects_for_user(user.id)
          |> Enum.map(&%{"id" => &1.id, "name" => &1.name})
      })
    else
      :not_found -> org_not_found(conn)
    end
  end

  def overview(conn, %{"org" => slug}) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user) do
      summary = Analytics.org_home_summary(org.id, user.id)
      runners = Environments.mac_mini_health_summary(org.id)
      projects = Enum.map(summary.project_usage_rows, &public_project_usage/1)

      send_ok(conn, %{
        "project_count" => summary.project_count,
        "used_project_count" => summary.used_project_count,
        "conversation_count" => summary.conversation_count,
        "token_totals" => summary.token_totals,
        "member_count" => Memberships.count_org_members(org.id),
        "runners" => %{"total" => runners.total, "online" => runners.online},
        "projects" => projects,
        "attention" => attention(org, summary.project_usage_rows, runners.unhealthy),
        "oauth_waiting" => oauth_waiting(org, role),
        "group_coverage" => GroupCoverage.org_summary(org, user, role)
      })
    else
      :not_found -> org_not_found(conn)
    end
  end

  def group_coverage_chats(conn, %{"org" => slug} = params) do
    org_action(conn, slug, 200, fn org, user, role ->
      coverage_result(GroupCoverage.chats(org, user, role, params))
    end)
  end

  def group_coverage_refresh(conn, %{"org" => slug}) do
    request_id = conn |> get_resp_header("x-request-id") |> List.first()

    org_action(conn, slug, 202, fn org, user, role ->
      coverage_result(GroupCoverage.refresh(org, user, role, request_id))
    end)
  end

  defp coverage_result({:ok, _} = result), do: result

  defp coverage_result({:error, :forbidden}),
    do: {:error, 403, "forbidden", gettext("Access denied."), %{}}

  defp coverage_result({:error, :invalid_filter}),
    do: {:error, 400, "invalid_filter", gettext("Invalid coverage filter."), %{}}

  defp coverage_result({:error, {:cooldown, seconds}}),
    do:
      {:error, 429, "refresh_cooldown", gettext("Wait before you refresh coverage again."),
       %{"retry_after_seconds" => seconds}}

  defp coverage_result({:error, :refresh_unavailable}),
    do: {:error, 503, "refresh_unavailable", gettext("Coverage refresh is unavailable."), %{}}

  defp coverage_result({:error, _reason}),
    do: {:error, 503, "coverage_unavailable", gettext("Group coverage is unavailable."), %{}}

  # ---- Quick setup checklist ----
  #
  # The Overview shows the steps of `BridgeForTeams.Onboarding`; it is the
  # only checklist.
  # `active: false` once the user skipped or finished it.

  def onboarding(conn, %{"org" => slug}),
    do: org_action(conn, slug, 200, &{:ok, public_onboarding(&1, &2, &3)})

  @doc "Skips the checklist for good, or acknowledges it when every step is done."
  def dismiss_onboarding(conn, %{"org" => slug}) do
    org_action(conn, slug, 200, fn org, user, role ->
      {:ok, _state} =
        if Onboarding.snapshot(org, user.id, role).all_done?,
          do: Onboarding.celebrate(org.id, user.id),
          else: Onboarding.dismiss(org.id, user.id)

      {:ok, public_onboarding(org, user, role)}
    end)
  end

  @doc """
  A member whose connect step waits for an OAuth client asks the org admins to
  configure one. Idempotent; admins configure it themselves.
  """
  def remind_onboarding_admins(conn, %{"org" => slug}) do
    org_action(conn, slug, 200, fn org, user, role ->
      if role == "member" do
        case Onboarding.remind_admins(org.id, user.id) do
          {:ok, _state} ->
            {:ok, public_onboarding(org, user, role)}

          {:error, _reason} ->
            {:error, 500, "write_failed", gettext("Could not remind the admins. Try again."), %{}}
        end
      else
        {:error, 403, "forbidden",
         gettext("Admins configure OAuth clients in Settings → Integrations."), %{}}
      end
    end)
  end

  defp public_onboarding(org, user, role) do
    state = Onboarding.get_state(org.id, user.id)

    if Onboarding.steps_for_role(role) == [] or not is_nil(state.dismissed_at) or
         not is_nil(state.celebrated_at) do
      %{
        "active" => false,
        "steps" => [],
        "first_project_id" => nil,
        "oauth_configured" => nil,
        "oauth_reminded" => false
      }
    else
      snapshot = Onboarding.snapshot(org, user.id, role, state: state)

      %{
        "active" => true,
        "steps" =>
          for(step <- snapshot.steps, do: %{"id" => step, "done" => snapshot.done[step] == true}),
        "first_project_id" => snapshot.first_project && snapshot.first_project.id,
        # A member's connect step waits for an admin's OAuth client.
        "oauth_configured" => snapshot.oauth_configured,
        "oauth_reminded" => not is_nil(state.oauth_reminded_at)
      }
    end
  end

  def health(conn, %{"org" => slug}) do
    with {:ok, org, role} <- admin_org_role(slug, conn.assigns.current_user) do
      send_ok(conn, DashboardHealth.health(org, role))
    else
      :not_found -> org_not_found(conn)
    end
  end

  def audit(conn, %{"org" => slug} = params) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- admin_org_role(slug, user) do
      cursor = if is_binary(params["cursor"]), do: params["cursor"]
      # `action=inbound_whitelist` keeps the `inbound_whitelist.*` rows.
      action = if is_binary(params["action"]), do: params["action"]
      send_ok(conn, DashboardHealth.audit_page(org, user, cursor, role, action))
    else
      :not_found -> org_not_found(conn)
    end
  end

  def project_overview(conn, %{"org" => slug, "id" => id}) do
    swarm_action(conn, slug, id, fn org, _user, project, role ->
      snapshot = DashboardProjection.snapshot_for_project(project.id)

      {:ok,
       %{
         "project" => %{
           "id" => project.id,
           "name" => project.name,
           "slug" => project.slug,
           "status" => project.status,
           "created_at" => project.created_at,
           "created_by" => creator_label(project.created_by_user_id),
           "role" => role,
           "kind" => project.kind
         },
         "usage" => project_usage(snapshot),
         "recent_conversations" => recent_conversations(org, project, snapshot),
         "connected_providers" => (snapshot && snapshot.connected_providers) || [],
         "agents" => overview_agents(project),
         "group_coverage" => GroupCoverage.project_summary(org, project)
       }}
    end)
  end

  @doc """
  The Overview's Websites panel, loaded apart from the Overview because it
  reads every agent's sites from Salix (bounded fan-out, cached for 45 s).
  """
  def project_websites(conn, %{"org" => slug, "id" => id}) do
    swarm_action(conn, slug, id, fn org, _user, project, _role ->
      {:ok,
       case Sites.list_project_sites(project, cache: true) do
         {:ok, sites} ->
           %{
             "status" => "ok",
             "items" =>
               sites
               |> Enum.take(@overview_site_limit)
               |> Enum.map(&public_site(org, project, &1)),
             "total" => length(sites)
           }

         {:error, _reason} ->
           %{"status" => "unavailable", "items" => [], "total" => 0}
       end}
    end)
  end

  defp public_site(org, project, site) do
    %{
      "name" => site["name"],
      "url" => text_or_nil(site["url"]),
      "agent_name" => site["agent_name"],
      "agent_href" => "/orgs/#{org.slug}/projects/#{project.id}/agents/#{site["agent_id"]}"
    }
  end

  # ---- Agent Swarm Agents, Devices, Plugins, Skills, Tasks and Settings (swarm members read; swarm admins write) ----

  def project_agents(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, role ->
        DashboardSwarmAgents.page(org, project, role, params)
      end)

  def create_project_agent(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, 201, &DashboardSwarmAgents.create(&1, &2, &3, &4, params))

  def project_agent_targets(conn, %{"org" => slug, "id" => id}),
    do:
      swarm_action(conn, slug, id, fn _org, _user, project, role ->
        DashboardSwarmAgents.targets(project, role)
      end)

  def project_agent(conn, %{"org" => slug, "id" => id, "agent_id" => agent}),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, role ->
        DashboardSwarmAgents.show(org, project, role, agent)
      end)

  def project_agent_config(conn, %{"org" => slug, "id" => id, "agent_id" => agent}),
    do:
      swarm_action(conn, slug, id, fn org, user, project, role ->
        DashboardSwarmAgents.config(org, user, project, role, agent)
      end)

  def configure_project_agent(conn, %{"org" => slug, "id" => id, "agent_id" => agent} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmAgents.configure(&1, &2, &3, &4, agent, params)
      )

  def rebind_project_agent(conn, %{"org" => slug, "id" => id, "agent_id" => agent} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmAgents.rebind(&1, &2, &3, &4, agent, params))

  def archive_project_agent(conn, %{"org" => slug, "id" => id, "agent_id" => agent} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmAgents.archive(&1, &2, &3, &4, agent, params))

  def switch_project_agent_session(
        conn,
        %{"org" => slug, "id" => id, "agent_id" => agent} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmAgents.switch_router_session(&1, &2, &3, &4, agent, params)
        )

  def project_devices(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmDevices.page/4)

  def org_usage(conn, %{"org" => slug} = params),
    do: org_action(conn, slug, 200, &DashboardUsage.org(&1, &2, &3, params))

  def project_usage(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_org_action(conn, slug, id, &DashboardUsage.swarm(&1, &2, &3, &4, &5, params))

  def project_stillfail(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmStillfail.page(&1, &2, &3, &4, params))

  def connect_project_stillfail(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmStillfail.connect(&1, &2, &3, &4, params))

  def attach_project_stillfail(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmStillfail.attach(&1, &2, &3, &4, params))

  def reuse_project_stillfail(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmStillfail.reuse(&1, &2, &3, &4, params))

  def set_project_stillfail_takeover(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, &DashboardSwarmStillfail.set_takeover(&1, &2, &3, &4, params))

  def disconnect_project_stillfail(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmStillfail.disconnect/4)

  def cancel_pending_project_stillfail_station(
        conn,
        %{"org" => slug, "id" => id, "device_id" => device_id}
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmStillfail.cancel_pending(&1, &2, &3, &4, device_id)
        )

  def disconnect_project_stillfail_station(
        conn,
        %{"org" => slug, "id" => id, "device_id" => device_id}
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmStillfail.disconnect_one(&1, &2, &3, &4, device_id)
        )

  def project_device_runners(conn, %{"org" => slug, "id" => id}),
    do:
      swarm_action(conn, slug, id, fn org, _user, _project, role ->
        DashboardSwarmDevices.runners(org, role)
      end)

  def set_project_cloud_vm_runner(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmDevices.choose_runner(&1, &2, &3, &4, params))

  def remove_project_cloud_vm_runner(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmDevices.remove_runner/4)

  def disconnect_project_device(conn, %{"org" => slug, "id" => id, "device_id" => device}),
    do: swarm_action(conn, slug, id, &DashboardSwarmDevices.disconnect(&1, &2, &3, &4, device))

  def refresh_project_devices(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmDevices.refresh/4)

  def delete_project_device(conn, %{"org" => slug, "id" => id, "device_id" => device}),
    do: swarm_action(conn, slug, id, &DashboardSwarmDevices.delete(&1, &2, &3, &4, device))

  def create_project_station_install(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmDevices.create_station_install(&1, &2, &3, &4, params)
      )

  def provision_project_hardware_device(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmDevices.provision_hardware(&1, &2, &3, &4, params)
      )

  def set_project_device_operations(
        conn,
        %{"org" => slug, "id" => id, "device_id" => device} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmDevices.set_operations(&1, &2, &3, &4, device, params)
        )

  def create_project_shell_workload(
        conn,
        %{"org" => slug, "id" => id, "environment_id" => environment}
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          201,
          &DashboardSwarmDevices.create_shell(&1, &2, &3, &4, environment)
        )

  def drain_project_environment(conn, params), do: environment_intent(conn, params, :drain)
  def revoke_project_environment(conn, params), do: environment_intent(conn, params, :revoke)

  defp environment_intent(
         conn,
         %{"org" => slug, "id" => id, "environment_id" => environment} = params,
         intent
       ),
       do:
         swarm_action(
           conn,
           slug,
           id,
           &DashboardSwarmDevices.environment_intent(&1, &2, &3, &4, environment, intent, params)
         )

  def project_plugins(conn, %{"org" => slug, "id" => id}),
    do:
      swarm_action(conn, slug, id, fn org, user, project, role ->
        DashboardSwarmPlugins.page(org, user, project, role)
      end)

  def project_plugin(conn, %{"org" => slug, "id" => id, "plugin_id" => plugin}),
    do:
      swarm_action(conn, slug, id, fn org, user, project, role ->
        DashboardSwarmPlugins.show(org, user, project, role, plugin)
      end)

  def create_project_plugin(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, 201, &DashboardSwarmPlugins.create(&1, &2, &3, &4, params))

  def update_project_plugin(conn, %{"org" => slug, "id" => id, "plugin_id" => plugin} = params),
    do:
      swarm_action(conn, slug, id, &DashboardSwarmPlugins.update(&1, &2, &3, &4, plugin, params))

  def set_project_plugin_enablement(
        conn,
        %{"org" => slug, "id" => id, "plugin_id" => plugin} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmPlugins.set_enabled(&1, &2, &3, &4, plugin, params)
        )

  # The provider sends the browser back to the plugin page on this origin.
  def connect_project_plugin(
        conn,
        %{"org" => slug, "id" => id, "plugin_id" => plugin, "connection_id" => connection} =
          params
      ) do
    base_url = dashboard_base_url(conn)

    swarm_action(
      conn,
      slug,
      id,
      &DashboardSwarmPlugins.connect(&1, &2, &3, &4, plugin, connection, base_url, params)
    )
  end

  def disconnect_project_plugin(
        conn,
        %{"org" => slug, "id" => id, "plugin_id" => plugin, "connection_id" => connection} =
          params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmPlugins.disconnect(&1, &2, &3, &4, plugin, connection, params)
        )

  def project_connections(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmConnections.page/4)

  def project_slack_manifest(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, fn _org, _user, _project, _role ->
        DashboardSwarmConnections.slack_manifest(params)
      end)

  def create_project_feishu_connect(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmConnections.create_feishu(&1, &2, &3, &4, params)
      )

  def create_project_lark_connect(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmConnections.create_lark(&1, &2, &3, &4, params)
      )

  def begin_project_feishu_registration(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        200,
        &DashboardSwarmConnections.begin_feishu_registration(&1, &2, &3, &4, params)
      )

  def poll_project_feishu_registration(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        200,
        &DashboardSwarmConnections.poll_feishu_registration(&1, &2, &3, &4, params)
      )

  def begin_project_lark_registration(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        200,
        &DashboardSwarmConnections.begin_lark_registration(&1, &2, &3, &4, params)
      )

  def poll_project_lark_registration(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        200,
        &DashboardSwarmConnections.poll_lark_registration(&1, &2, &3, &4, params)
      )

  def create_project_qq_connect(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmConnections.create_qq(&1, &2, &3, &4, params)
      )

  def create_project_wecom_connect(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmConnections.create_wecom(&1, &2, &3, &4, params)
      )

  def create_project_telegram_connect(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmConnections.create_telegram(&1, &2, &3, &4, params)
      )

  def update_project_telegram_chats(
        conn,
        %{"org" => slug, "id" => id, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.update_telegram_chats(&1, &2, &3, &4, connect, params)
        )

  def update_project_qq_command_menu(
        conn,
        %{"org" => slug, "id" => id, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.update_qq_menu(&1, &2, &3, &4, connect, params)
        )

  def update_project_slack_auto_join(
        conn,
        %{"org" => slug, "id" => id, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.update_slack_auto_join(&1, &2, &3, &4, connect, params)
        )

  def update_project_connect_member_scope(
        conn,
        %{"org" => slug, "id" => id, "provider" => provider, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.update_member_scope(
            &1,
            &2,
            &3,
            &4,
            provider,
            connect,
            params
          )
        )

  def update_project_connect_audience_exemptions(
        conn,
        %{"org" => slug, "id" => id, "provider" => provider, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.update_audience_exemptions(
            &1,
            &2,
            &3,
            &4,
            provider,
            connect,
            params
          )
        )

  def grant_project_connect_member(
        conn,
        %{"org" => slug, "id" => id, "provider" => provider, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.grant_member(&1, &2, &3, &4, provider, connect, params)
        )

  def revoke_project_connect_member(
        conn,
        %{
          "org" => slug,
          "id" => id,
          "provider" => provider,
          "connect_id" => connect,
          "subject" => subject
        }
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.revoke_member(&1, &2, &3, &4, provider, connect, subject)
        )

  def project_connect_people(
        conn,
        %{"org" => slug, "id" => id, "provider" => provider, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.people(&1, &2, &3, &4, provider, connect, params)
        )

  def create_project_slack_connect(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmConnections.create_slack(&1, &2, &3, &4, params)
      )

  def create_project_slack_connect_from_config_token(
        conn,
        %{"org" => slug, "id" => id} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          201,
          &DashboardSwarmConnections.create_slack_from_config_token(&1, &2, &3, &4, params)
        )

  def set_project_im_connect_enablement(
        conn,
        %{"org" => slug, "id" => id, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.set_im_enabled(&1, &2, &3, &4, connect, params)
        )

  def delete_project_im_connect(conn, %{"org" => slug, "id" => id, "connect_id" => connect}),
    do:
      swarm_action(conn, slug, id, &DashboardSwarmConnections.delete_im(&1, &2, &3, &4, connect))

  def run_project_feishu_checks(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmConnections.run_feishu_checks/4)

  def run_project_lark_checks(conn, %{"org" => slug, "id" => id, "connect_id" => connect}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmConnections.run_lark_checks(&1, &2, &3, &4, connect)
      )

  def run_project_slack_checks(conn, %{"org" => slug, "id" => id, "connect_id" => connect}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmConnections.run_slack_checks(&1, &2, &3, &4, connect)
      )

  def run_project_slack_bot_checks(conn, %{"org" => slug, "id" => id, "connect_id" => connect}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmConnections.run_slack_bot_checks(&1, &2, &3, &4, connect)
      )

  def list_project_slack_public_channels(
        conn,
        %{"org" => slug, "id" => id, "connect_id" => connect}
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.list_slack_public_channels(&1, &2, &3, &4, connect)
        )

  def join_project_slack_channels(
        conn,
        %{"org" => slug, "id" => id, "connect_id" => connect} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.join_slack_channels(&1, &2, &3, &4, connect, params)
        )

  def create_project_signal_claim(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, 201, &DashboardSwarmConnections.create_signal_claim/4)

  def remove_project_signal_binding(
        conn,
        %{"org" => slug, "id" => id, "binding_id" => binding}
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.remove_signal_binding(&1, &2, &3, &4, binding)
        )

  # The provider sends the browser back to the Connections page on this origin.
  def connect_project_tailnet(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmConnections.connect_tailnet(&1, &2, &3, &4, params)
      )

  def disconnect_project_tailnet(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmConnections.disconnect_tailnet/4)

  def connect_project_account(conn, %{"org" => slug, "id" => id} = params) do
    base_url = dashboard_base_url(conn)

    swarm_action(
      conn,
      slug,
      id,
      &DashboardSwarmConnections.connect_account(&1, &2, &3, &4, params, base_url)
    )
  end

  def set_project_account_enablement(
        conn,
        %{"org" => slug, "id" => id, "binding_id" => binding} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmConnections.set_account_enabled(&1, &2, &3, &4, binding, params)
        )

  def delete_project_account(conn, %{"org" => slug, "id" => id, "binding_id" => binding}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmConnections.delete_account(&1, &2, &3, &4, binding)
      )

  def connect_project_composio(conn, %{"org" => slug, "id" => id, "toolkit" => toolkit}) do
    base_url = dashboard_base_url(conn)

    swarm_action(
      conn,
      slug,
      id,
      &DashboardSwarmConnections.connect_composio(&1, &2, &3, &4, toolkit, base_url)
    )
  end

  def delete_project_composio(conn, %{"org" => slug, "id" => id, "account_id" => account}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmConnections.delete_composio(&1, &2, &3, &4, account)
      )

  def project_skills(conn, %{"org" => slug, "id" => id}),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, role ->
        DashboardSwarmSkills.page(org, project, role)
      end)

  def project_skill(conn, %{"org" => slug, "id" => id, "skill_id" => skill}),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, _role ->
        DashboardSwarmSkills.show(org, project, skill)
      end)

  def create_project_skill(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, 201, &DashboardSwarmSkills.create(&1, &2, &3, &4, params))

  def upload_project_skill(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, 201, &DashboardSwarmSkills.upload(&1, &2, &3, &4, params))

  def update_project_skill(conn, %{"org" => slug, "id" => id, "skill_id" => skill} = params),
    do: swarm_action(conn, slug, id, &DashboardSwarmSkills.update(&1, &2, &3, &4, skill, params))

  def delete_project_skill(conn, %{"org" => slug, "id" => id, "skill_id" => skill}),
    do: swarm_action(conn, slug, id, &DashboardSwarmSkills.delete(&1, &2, &3, &4, skill))

  def project_tasks(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, role ->
        DashboardSwarmTasks.page(org, project, role, params)
      end)

  def create_project_task(conn, %{"org" => slug, "id" => id} = params),
    do: swarm_action(conn, slug, id, 201, &DashboardSwarmTasks.create(&1, &2, &3, &4, params))

  def project_task_targets(conn, %{"org" => slug, "id" => id}),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, role ->
        DashboardSwarmTasks.targets(org, project, role)
      end)

  # ---- Task detail ----

  def project_task(conn, %{"org" => slug, "id" => id, "task_id" => task}),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, role ->
        DashboardSwarmTaskDetail.show(org, project, role, task)
      end)

  def project_task_messages(conn, %{"org" => slug, "id" => id, "task_id" => task} = params),
    do:
      swarm_action(conn, slug, id, fn org, _user, project, _role ->
        DashboardSwarmTaskDetail.messages(org, project, task, params)
      end)

  def send_project_task_message(conn, %{"org" => slug, "id" => id, "task_id" => task} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        201,
        &DashboardSwarmTaskDetail.send_message(&1, &2, &3, &4, task, params)
      )

  def accept_project_task_review(
        conn,
        %{"org" => slug, "id" => id, "task_id" => task} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmTaskDetail.accept_review(&1, &2, &3, &4, task, params)
        )

  def put_project_task_schedule(conn, %{"org" => slug, "id" => id, "task_id" => task} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmTaskDetail.put_schedule(&1, &2, &3, &4, task, params)
      )

  def delete_project_task_schedule(conn, %{"org" => slug, "id" => id, "task_id" => task}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmTaskDetail.delete_schedule(&1, &2, &3, &4, task)
      )

  def preview_project_task_schedule(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, fn _org, _user, _project, _role ->
        DashboardSwarmTaskDetail.preview_schedule(params)
      end)

  def org_schedules(conn, %{"org" => slug} = params),
    do:
      org_action(conn, slug, 200, fn org, user, _role ->
        DashboardOrgSchedules.page(org, user, params)
      end)

  def project_schedules(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, fn org, user, project, role ->
        DashboardSwarmTasks.schedules(org, user, project, role, params["cursor"])
      end)

  def delete_project_schedule(conn, %{"org" => slug, "id" => id, "schedule_id" => schedule}),
    do:
      swarm_action(conn, slug, id, &DashboardSwarmTasks.delete_schedule(&1, &2, &3, &4, schedule))

  def update_project_schedule(
        conn,
        %{"org" => slug, "id" => id, "schedule_id" => schedule} = params
      ),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmTasks.edit_schedule(&1, &2, &3, &4, schedule, params)
        )

  def preview_project_schedule(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, fn _org, _user, _project, _role ->
        DashboardSwarmTasks.preview_schedule(params)
      end)

  def pause_project_schedule(conn, %{"org" => slug, "id" => id, "schedule_id" => schedule}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmTasks.set_schedule_paused(&1, &2, &3, &4, schedule, true)
      )

  def resume_project_schedule(conn, %{"org" => slug, "id" => id, "schedule_id" => schedule}),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmTasks.set_schedule_paused(&1, &2, &3, &4, schedule, false)
      )

  def update_project_loop(conn, %{"org" => slug, "id" => id, "loop_id" => loop} = params),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmLoops.update_trigger(&1, &2, &3, &4, loop, params)
      )

  def pause_project_loop(conn, params), do: manage_project_loop(conn, params, :pause)
  def resume_project_loop(conn, params), do: manage_project_loop(conn, params, :resume)
  def end_project_loop(conn, params), do: manage_project_loop(conn, params, :end)

  def restore_project_loop_preset(conn, %{
        "org" => slug,
        "id" => id,
        "preset_key" => preset_key
      }),
      do:
        swarm_action(
          conn,
          slug,
          id,
          &DashboardSwarmLoops.restore_preset(&1, &2, &3, &4, preset_key)
        )

  defp manage_project_loop(conn, %{"org" => slug, "id" => id, "loop_id" => loop}, action),
    do:
      swarm_action(
        conn,
        slug,
        id,
        &DashboardSwarmLoops.manage(&1, &2, &3, &4, loop, action)
      )

  def project_settings(conn, %{"org" => slug, "id" => id}),
    do:
      swarm_org_action(conn, slug, id, fn org, _user, project, role, org_role ->
        DashboardSwarmSettings.page(org, project, role, org_role)
      end)

  def update_project_settings(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_org_action(
        conn,
        slug,
        id,
        &DashboardSwarmSettings.rename(&1, &2, &3, &4, params, &5)
      )

  def put_project_department(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_org_action(
        conn,
        slug,
        id,
        &DashboardSwarmSettings.set_department(&1, &2, &3, &4, &5, params)
      )

  def put_project_search_grants(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_org_action(
        conn,
        slug,
        id,
        &DashboardSwarmSettings.set_search_grants(&1, &2, &3, &4, &5, params)
      )

  def put_project_task_model(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_org_action(
        conn,
        slug,
        id,
        &DashboardSwarmSettings.set_task_model(&1, &2, &3, &4, params, &5)
      )

  def put_project_task_place(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_org_action(
        conn,
        slug,
        id,
        &DashboardSwarmSettings.set_task_place(&1, &2, &3, &4, params, &5)
      )

  def delete_project_task_model(conn, %{"org" => slug, "id" => id}),
    do:
      swarm_org_action(
        conn,
        slug,
        id,
        &DashboardSwarmSettings.clear_task_model(&1, &2, &3, &4, &5)
      )

  def archive_project(conn, %{"org" => slug, "id" => id}),
    do: swarm_action(conn, slug, id, &DashboardSwarmSettings.archive(&1, &2, &3, &4))

  def project_access(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_action(conn, slug, id, fn _org, _user, project, _role ->
        DashboardSwarmSettings.access(project, params)
      end)

  def grant_project_access(conn, %{"org" => slug, "id" => id} = params),
    do:
      swarm_org_action(conn, slug, id, &DashboardSwarmSettings.grant(&1, &2, &3, &4, params, &5))

  def update_project_access(conn, %{"org" => slug, "id" => id, "user_id" => target} = params),
    do:
      swarm_org_action(
        conn,
        slug,
        id,
        &DashboardSwarmSettings.change_role(&1, &2, &3, &4, target, params, &5)
      )

  def remove_project_access(conn, %{"org" => slug, "id" => id, "user_id" => target}),
    do:
      swarm_org_action(conn, slug, id, &DashboardSwarmSettings.remove(&1, &2, &3, &4, target, &5))

  # A read or write inside one Agent Swarm the caller can see; anyone else gets
  # the same 404 as an unknown swarm.
  defp swarm_action(conn, slug, project_id, status \\ 200, action) do
    user = conn.assigns.current_user

    with {:ok, org, _org_role} <- member_org(slug, user),
         {:ok, project, role} <- visible_project(org, project_id, user),
         {:ok, data} <- action.(org, user, project, role) do
      send_ok(conn, data, status)
    else
      :not_found ->
        org_not_found(conn)

      :project_not_found ->
        project_not_found(conn)

      {:error, 429, code, message, %{"retry_after" => retry_after} = details}
      when is_integer(retry_after) and retry_after > 0 ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", Integer.to_string(retry_after))
        |> send_error(429, code, message, details)

      {:error, status, code, message, details} ->
        send_error(conn, status, code, message, details)
    end
  end

  defp swarm_org_action(conn, slug, project_id, status \\ 200, action) do
    user = conn.assigns.current_user

    with {:ok, org, org_role} <- member_org(slug, user),
         {:ok, project, role} <- visible_project(org, project_id, user),
         {:ok, data} <- action.(org, user, project, role, org_role) do
      send_ok(conn, data, status)
    else
      :not_found -> org_not_found(conn)
      :project_not_found -> project_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  # ---- Agent Swarms ----

  def projects(conn, %{"org" => slug} = params) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user) do
      send_ok(conn, DashboardProjects.page(org, user, params, role))
    else
      :not_found -> org_not_found(conn)
    end
  end

  def create_project(conn, %{"org" => slug} = params) do
    org_action(conn, slug, 201, fn org, user, _role ->
      DashboardProjects.create(org, user, params)
    end)
  end

  # ---- Agent Swarm creation requests (strict Swarm governance) ----

  def project_creation_requests(conn, %{"org" => slug} = params) do
    org_action(conn, slug, 200, fn org, user, _role ->
      DashboardProjectCreationRequests.index(org, user, params)
    end)
  end

  def create_project_creation_request(conn, %{"org" => slug} = params) do
    org_action(conn, slug, 201, fn org, user, _role ->
      DashboardProjectCreationRequests.create(org, user, params)
    end)
  end

  def project_creation_request(conn, %{"org" => slug, "id" => id}) do
    org_action(conn, slug, 200, fn org, user, _role ->
      DashboardProjectCreationRequests.show(org, user, id)
    end)
  end

  def cancel_project_creation_request(conn, %{"org" => slug, "id" => id}) do
    org_action(conn, slug, 200, fn org, user, _role ->
      DashboardProjectCreationRequests.cancel(org, user, id)
    end)
  end

  def approve_project_creation_request(conn, %{"org" => slug, "id" => id} = params) do
    org_action(conn, slug, 200, fn org, user, _role ->
      DashboardProjectCreationRequests.approve(org, user, id, params)
    end)
  end

  def reject_project_creation_request(conn, %{"org" => slug, "id" => id} = params) do
    org_action(conn, slug, 200, fn org, user, _role ->
      DashboardProjectCreationRequests.reject(org, user, id, params)
    end)
  end

  def create_department(conn, %{"org" => slug} = params),
    do:
      department_action(conn, slug, 201, &DashboardProjects.create_department(&1, &2, &3, params))

  def update_department(conn, %{"org" => slug, "department_id" => dept_id} = params),
    do:
      department_action(
        conn,
        slug,
        200,
        &DashboardProjects.update_department(&1, &2, &3, dept_id, params)
      )

  def delete_department(conn, %{"org" => slug, "department_id" => dept_id} = params),
    do:
      department_action(
        conn,
        slug,
        200,
        &DashboardProjects.delete_department(&1, &2, &3, dept_id, params)
      )

  # Department writes: anyone but an org owner or admin gets the non-member
  # 404; `DashboardProjects` refuses an admin under strict Swarm governance.
  defp department_action(conn, slug, status, action) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- admin_org_role(slug, user),
         {:ok, data} <- action.(org, user, role) do
      send_ok(conn, data, status)
    else
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  # ---- Plugins ----

  def plugins(conn, %{"org" => slug}),
    do: org_action(conn, slug, 200, &DashboardPlugins.page/3)

  def create_plugin(conn, %{"org" => slug} = params) do
    org_action(conn, slug, 201, &DashboardPlugins.create(&1, &2, &3, params))
  end

  def update_plugin(conn, %{"org" => slug, "plugin_id" => plugin_id} = params) do
    org_action(conn, slug, 200, &DashboardPlugins.update(&1, &2, &3, plugin_id, params))
  end

  # ---- Meetings and Data policy (owner/admin; members get the non-member 404) ----

  def meetings(conn, %{"org" => slug, "project_id" => id}),
    do: admin_action(conn, slug, &DashboardMeetings.overview(&1, &2, id))

  def meetings_read(conn, %{"org" => slug, "project_id" => id, "read" => read} = params),
    do: admin_action(conn, slug, &DashboardMeetings.read(&1, &2, id, read, params))

  def save_meetings(conn, %{"org" => slug, "project_id" => id} = params),
    do: admin_action(conn, slug, &DashboardMeetings.save(&1, &2, id, params))

  def subscribe_meeting_calendar(conn, %{"org" => slug, "project_id" => id} = params),
    do: admin_action(conn, slug, &DashboardMeetings.subscribe_calendar(&1, &2, id, params))

  def data_policy(conn, %{"org" => slug, "project_id" => id}),
    do:
      data_policy_action(conn, slug, fn org, user ->
        DashboardDataPolicy.overview(org, user, id)
      end)

  def data_policy_people(
        conn,
        %{"org" => slug, "project_id" => id, "connect_id" => connect_id} = params
      ),
      do:
        data_policy_action(conn, slug, fn org, user ->
          DashboardDataPolicy.people(org, user, id, connect_id, params)
        end)

  def data_policy_departments(
        conn,
        %{"org" => slug, "project_id" => id, "connect_id" => connect_id}
      ),
      do:
        data_policy_action(conn, slug, fn org, user ->
          DashboardDataPolicy.departments(org, user, id, connect_id)
        end)

  # Browser only (`DashboardRouter`): a BFT CLI session, and so no agent or
  # MCP tool, reads it.
  def data_policy_recent_blocks(conn, %{"org" => slug, "project_id" => id}),
    do:
      data_policy_action(conn, slug, fn org, user ->
        DashboardDataPolicy.recent_blocks(org, user, id)
      end)

  # Browser only, as the recent blocks.
  def data_policy_pending_requests(conn, %{"org" => slug, "project_id" => id}),
    do:
      data_policy_action(conn, slug, fn org, user ->
        DashboardDataPolicy.pending_requests(org, user, id)
      end)

  def update_data_policy(conn, %{"org" => slug, "project_id" => id} = params) do
    data_policy_action(conn, slug, fn org, user ->
      DashboardDataPolicy.change(org, user, id, params)
    end)
  end

  # The Data policy is an owner/admin page. Under strict Swarm governance
  # (`BridgeForTeams.SwarmGovernance`) a Swarm's lead who is an org member
  # reaches it too: `DashboardDataPolicy` answers only the Swarm's admins
  # (`Memberships.project_role/2`), which then excludes an org admin without
  # a grant.
  defp data_policy_action(conn, slug, action) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user),
         true <- role in @admin_roles or BridgeForTeams.SwarmGovernance.strict?(org),
         {:ok, data} <- action.(org, user) do
      send_ok(conn, data)
    else
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
      _not_found -> org_not_found(conn)
    end
  end

  # ---- Daily brief (owner/admin) ----

  def daily_brief(conn, %{"org" => slug} = params),
    do:
      daily_brief_action(conn, slug, :settings, params, fn org, _user ->
        DashboardDailyBrief.overview(org, params)
      end)

  def daily_brief_channels(conn, %{"org" => slug} = params),
    do:
      daily_brief_action(conn, slug, :settings, params, fn org, _user ->
        DashboardDailyBrief.channels(org, params)
      end)

  def save_daily_brief(conn, %{"org" => slug} = params),
    do:
      daily_brief_action(conn, slug, :settings, params, fn org, _user ->
        DashboardDailyBrief.save(org, params)
      end)

  def request_daily_brief(conn, %{"org" => slug, "member" => member_id} = params),
    do:
      daily_brief_action(conn, slug, {:member, member_id}, params, fn org, _user ->
        DashboardDailyBrief.request_brief(org, member_id)
      end)

  def sync_daily_brief_members(conn, %{"org" => slug} = params),
    do:
      daily_brief_action(conn, slug, :settings, params, fn org, _user ->
        DashboardDailyBrief.sync_members(org, params)
      end)

  def update_daily_brief_member(conn, %{"org" => slug, "member" => member_id} = params),
    do:
      daily_brief_action(conn, slug, {:member, member_id}, params, fn org, _user ->
        DashboardDailyBrief.update_member(org, member_id, params)
      end)

  # A daily brief belongs to one Swarm's bot. Under strict Swarm governance
  # (`BridgeForTeams.SwarmGovernance`) an org admin who is not an owner acts
  # only on Swarms they hold an explicit `"admin"` grant on; anyone else gets
  # the non-member 404.
  defp daily_brief_action(conn, slug, call, params, action) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- admin_org_role(slug, user),
         :ok <- daily_brief_swarms(org, user, role, DashboardDailyBrief.swarms(org, call, params)),
         {:ok, data} <- action.(org, user) do
      send_ok(conn, data)
    else
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  # ---- Dreaming Skill proposals (owners only; anyone else gets the non-member 404) ----

  def dreaming_skills(conn, %{"org" => slug} = params),
    do: owner_action(conn, slug, 200, &DashboardDreamingSkills.list(&1, &2, params))

  def dreaming_skill(conn, %{"org" => slug, "id" => id}),
    do: owner_action(conn, slug, 200, &DashboardDreamingSkills.show(&1, &2, id))

  def create_dreaming_skill(conn, %{"org" => slug} = params),
    do:
      owner_action(
        conn,
        slug,
        201,
        &DashboardDreamingSkills.create(&1, &2, params, request_id(conn))
      )

  def approve_dreaming_skill(conn, %{"org" => slug, "id" => id}),
    do: dreaming_skill_decision(conn, slug, id, "approve")

  def reject_dreaming_skill(conn, %{"org" => slug, "id" => id}),
    do: dreaming_skill_decision(conn, slug, id, "reject")

  def revoke_dreaming_skill(conn, %{"org" => slug, "id" => id}),
    do: dreaming_skill_decision(conn, slug, id, "revoke")

  defp dreaming_skill_decision(conn, slug, id, decision),
    do:
      owner_action(
        conn,
        slug,
        200,
        &DashboardDreamingSkills.decide(&1, &2, id, decision, request_id(conn))
      )

  # ---- Offline Dreaming schedule (owners only; anyone else gets the non-member 404) ----

  def dreaming(conn, %{"org" => slug}),
    do: member_action(conn, slug, &DashboardDreaming.show(&1, &2))

  def update_dreaming(conn, %{"org" => slug} = params),
    do: member_action(conn, slug, &DashboardDreaming.update(&1, &2, params, request_id(conn)))

  def trigger_dreaming(conn, %{"org" => slug}),
    do: member_action(conn, slug, &DashboardDreaming.trigger(&1, &2, request_id(conn)))

  # ---- Cross-Swarm asks (a Swarm's leads and org owners; anyone else gets project_not_found) ----

  def cross_swarm_ask_settings(conn, %{"org" => slug, "project" => project}),
    do: member_action(conn, slug, &DashboardCrossSwarmAsks.settings(&1, &2, project))

  def update_cross_swarm_ask_settings(conn, %{"org" => slug, "project" => project} = params),
    do:
      member_action(
        conn,
        slug,
        &DashboardCrossSwarmAsks.update_settings(&1, &2, project, params, request_id(conn))
      )

  def cross_swarm_asks(conn, %{"org" => slug, "project" => project} = params),
    do: member_action(conn, slug, &DashboardCrossSwarmAsks.list(&1, &2, project, params))

  def cross_swarm_ask(conn, %{"org" => slug, "project" => project, "id" => id}),
    do: member_action(conn, slug, &DashboardCrossSwarmAsks.show(&1, &2, project, id))

  def approve_cross_swarm_ask(conn, %{"org" => slug, "project" => project, "id" => id}),
    do:
      member_action(
        conn,
        slug,
        &DashboardCrossSwarmAsks.decide(&1, &2, project, id, "approve", request_id(conn))
      )

  def reject_cross_swarm_ask(conn, %{"org" => slug, "project" => project, "id" => id}),
    do:
      member_action(
        conn,
        slug,
        &DashboardCrossSwarmAsks.decide(&1, &2, project, id, "reject", request_id(conn))
      )

  # The authority is read inside the action (`CrossSwarmAsks`, `DreamingDistillation`).
  defp member_action(conn, slug, action) do
    user = conn.assigns.current_user

    with {:ok, org, _role} <- member_org(slug, user),
         {:ok, data} <- action.(org, user) do
      send_ok(conn, data, 200)
    else
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  # The role is read again inside the action (`DreamingSkillProposals`); a
  # non-owner gets the non-member 404 there as well as here.
  defp owner_action(conn, slug, status, action) do
    user = conn.assigns.current_user

    with {:ok, org, "owner"} <- member_org(slug, user),
         {:ok, data} <- action.(org, user) do
      send_ok(conn, data, status)
    else
      {:ok, _org, _role} -> org_not_found(conn)
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  defp daily_brief_swarms(_org, _user, "owner", _swarms), do: :ok

  defp daily_brief_swarms(org, user, role, swarms) do
    if BridgeForTeams.SwarmGovernance.strict?(org) do
      swarms
      |> Enum.reject(&is_nil/1)
      |> Enum.all?(fn id ->
        with {:ok, id} <- Ecto.UUID.cast(id),
             %BridgeForTeams.Schema.Project{org_id: org_id} = project when org_id == org.id <-
               BridgeForTeams.Repo.get(BridgeForTeams.Schema.Project, id) do
          BridgeForTeams.SwarmGovernance.org_admin_manages?(project, user.id, role)
        else
          _unknown -> false
        end
      end)
      |> if(do: :ok, else: :not_found)
    else
      :ok
    end
  end

  defp request_id(conn), do: conn |> get_resp_header("x-request-id") |> List.first()

  # ---- Feishu / Lark triage (owner/admin; members get the non-member 404) ----

  def lark_triage(conn, %{"org" => slug}),
    do: triage_action(conn, slug, fn org, _user -> DashboardLarkSuiteTriage.overview(org) end)

  def lark_triage_chats(conn, %{"org" => slug} = params),
    do:
      triage_action(conn, slug, fn org, _user -> DashboardLarkSuiteTriage.chats(org, params) end)

  def set_lark_triage_source(conn, %{"org" => slug, "connect_id" => id} = params),
    do: triage_action(conn, slug, &DashboardLarkSuiteTriage.set_source(&1, &2, id, params))

  def add_lark_triage_chats(conn, %{"org" => slug, "connect_id" => id} = params),
    do: triage_action(conn, slug, &DashboardLarkSuiteTriage.add_chats(&1, &2, id, params))

  def set_lark_triage_chat(
        conn,
        %{"org" => slug, "connect_id" => id, "chat_id" => chat} = params
      ),
      do: triage_action(conn, slug, &DashboardLarkSuiteTriage.set_chat(&1, &2, id, chat, params))

  def lark_triage_activity(conn, %{"org" => slug} = params),
    do:
      triage_action(conn, slug, fn org, _user ->
        DashboardLarkSuiteTriage.activity(org, params)
      end)

  def reveal_lark_triage_text(conn, %{"org" => slug} = params),
    do: triage_action(conn, slug, &DashboardLarkSuiteTriage.reveal(&1, &2, params))

  # ---- Triage knowledge (owner/admin; members get the non-member 404) ----

  def triage_knowledge(conn, %{"org" => slug} = params),
    do: triage_action(conn, slug, &DashboardTriage.knowledge(&1, &2, params))

  # Triage manages the Swarms' chat connects from the organization. Under
  # strict Swarm governance (`BridgeForTeams.SwarmGovernance`) an org admin
  # who is not an owner manages no Swarm, so only an owner reaches it.
  defp triage_action(conn, slug, action) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- admin_org_role(slug, user),
         :ok <- triage_role(org, role),
         {:ok, data} <- action.(org, user) do
      send_ok(conn, data)
    else
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  defp triage_role(_org, "owner"), do: :ok

  defp triage_role(org, _admin),
    do: if(BridgeForTeams.SwarmGovernance.strict?(org), do: :not_found, else: :ok)

  defp admin_action(conn, slug, action, render \\ &send_ok/2) do
    user = conn.assigns.current_user

    with {:ok, org} <- admin_org(slug, user),
         {:ok, data} <- action.(org, user) do
      render.(conn, data)
    else
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  # A member-scoped read or write whose helper answers `{:ok, data}` or an error tuple.
  defp org_action(conn, slug, status, action) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user),
         {:ok, data} <- action.(org, user, role) do
      send_ok(conn, data, status)
    else
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  # ---- Members ----

  def members(conn, %{"org" => slug}) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user) do
      send_members(conn, org, user, role)
    else
      :not_found -> org_not_found(conn)
    end
  end

  def invite_member(conn, %{"org" => slug} = params) do
    member_write(conn, slug, &DashboardMembers.invite(&1, &2, &3, params))
  end

  def update_member(conn, %{"org" => slug, "user_id" => target} = params) do
    member_write(conn, slug, &DashboardMembers.change_role(&1, &2, &3, target, params))
  end

  def remove_member(conn, %{"org" => slug, "user_id" => target}) do
    member_write(conn, slug, &DashboardMembers.remove(&1, &2, &3, target))
  end

  def bind_member_comma(conn, %{"org" => slug, "user_id" => target} = params) do
    member_write(conn, slug, &DashboardMembers.bind_comma(&1, &2, &3, target, params))
  end

  def unbind_member_comma(conn, %{"org" => slug, "user_id" => target}) do
    member_write(conn, slug, &DashboardMembers.unbind_comma(&1, &2, &3, target))
  end

  def resend_member_comma_invite(conn, %{"org" => slug, "user_id" => target}) do
    member_write(conn, slug, &DashboardMembers.resend_comma_invite(&1, &2, &3, target))
  end

  def revoke_member_comma_invite(conn, %{"org" => slug, "user_id" => target}) do
    member_write(conn, slug, &DashboardMembers.revoke_comma_invite(&1, &2, &3, target))
  end

  def update_member_credit_cap(conn, %{"org" => slug, "user_id" => target} = params) do
    member_write(conn, slug, &DashboardMembers.update_credit_cap(&1, &2, &3, target, params))
  end

  defp member_write(conn, slug, write) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user) do
      case write.(org, user, role) do
        :ok ->
          send_members(conn, org, user, role)

        {:ok, sync_status} when is_binary(sync_status) ->
          data =
            org
            |> DashboardMembers.page(user, role)
            |> Map.put("sync_status", sync_status)

          JSON.send_json(conn, %{"ok" => true, "data" => data})

        {:error, status, code, message, details} ->
          send_error(conn, status, code, message, details)
      end
    else
      :not_found -> org_not_found(conn)
    end
  end

  # Member ids are the payload here, so skip the generic `user_id` redaction.
  defp send_members(conn, org, user, role),
    do: JSON.send_json(conn, %{"ok" => true, "data" => DashboardMembers.page(org, user, role)})

  # ---- Runners ----

  def runners(conn, %{"org" => slug} = params) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user) do
      send_ok(conn, DashboardRunners.page(org, role in @admin_roles, params["cursor"]))
    else
      :not_found -> org_not_found(conn)
    end
  end

  def runner_onboarding(conn, %{"org" => slug}) do
    runner_admin(conn, slug, fn org, _user -> {:ok, DashboardRunners.onboarding(org)} end)
  end

  def create_runner_install_command(conn, %{"org" => slug}) do
    runner_admin(conn, slug, &DashboardRunners.create_install_command/2, 201)
  end

  def revoke_runner_key(conn, %{"org" => slug, "id" => key_id}) do
    runner_admin(conn, slug, &DashboardRunners.revoke_key(&1, &2, key_id))
  end

  def rotate_runner_key(conn, %{"org" => slug, "id" => key_id}) do
    runner_admin(conn, slug, &DashboardRunners.rotate_key(&1, &2, key_id), 201)
  end

  def remove_runner(conn, %{"org" => slug, "id" => runner_id}) do
    runner_admin(conn, slug, &DashboardRunners.remove(&1, &2, runner_id))
  end

  defp runner_admin(conn, slug, action, status \\ 200) do
    user = conn.assigns.current_user

    with {:ok, org, role} <- member_org(slug, user),
         :ok <- require_runner_admin(role),
         {:ok, data} <- action.(org, user) do
      send_ok(conn, data, status)
    else
      :not_found -> org_not_found(conn)
      {:error, status, code, message, details} -> send_error(conn, status, code, message, details)
    end
  end

  defp require_runner_admin(role) when role in @admin_roles, do: :ok

  defp require_runner_admin(_role),
    do: {:error, 403, "forbidden", gettext("Only organization admins can manage runners."), %{}}

  # ---- Settings (owner/admin) ----

  def settings_general(conn, %{"org" => slug} = params) do
    cf_country =
      case conn |> get_req_header("cf-ipcountry") |> List.first() do
        value when is_binary(value) ->
          normalized = value |> String.trim() |> String.upcase()
          if normalized in ["", "XX", "T1"], do: nil, else: normalized

        _ ->
          nil
      end

    settings_read(conn, slug, fn org, user ->
      DashboardSettings.general(org, user,
        detected_country: cf_country,
        m2_order: params["m2_order"]
      )
    end)
  end

  def update_settings_general(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "org.settings.updated", fn org, user ->
      DashboardSettings.update_general(org, user, params)
    end)
  end

  def revoke_settings_cli_session(conn, %{"org" => slug, "id" => session_id}) do
    settings_write(conn, slug, "cli_session.revoked", fn _org, user ->
      DashboardSettings.revoke_cli_session(user, session_id)
    end)
  end

  def settings_models(conn, %{"org" => slug}),
    do: settings_read(conn, slug, fn org, _user -> DashboardSettings.models(org) end)

  def update_settings_models(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "org.model_settings.updated", fn org, user ->
      DashboardSettings.update_models(org, user, params)
    end)
  end

  # ---- AI models: organization accounts ----

  def model_accounts(conn, %{"org" => slug} = params) do
    settings_read(conn, slug, fn org, user ->
      DashboardModelAccounts.accounts(org, user, params["cursor"])
    end)
  end

  def create_model_account(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "model_account.created", fn org, user ->
      DashboardModelAccounts.create_account(org, user, params)
    end)
  end

  def update_model_account(conn, %{"org" => slug, "id" => id} = params) do
    settings_write(conn, slug, "model_account.updated", fn org, user ->
      DashboardModelAccounts.update_account(org, user, id, params)
    end)
  end

  def delete_model_account(conn, %{"org" => slug, "id" => id} = params) do
    settings_write(conn, slug, "model_account.deleted", fn org, user ->
      DashboardModelAccounts.delete_account(org, user, id, params)
    end)
  end

  def refresh_model_account_quota(conn, %{"org" => slug, "id" => id} = params) do
    settings_write(conn, slug, "model_account.quota_refreshed", fn org, user ->
      DashboardModelAccounts.refresh_quota(org, user, id, params)
    end)
  end

  def reset_model_account_quota(conn, %{"org" => slug, "id" => id} = params) do
    settings_write(conn, slug, "model_account.quota_reset", fn org, user ->
      DashboardModelAccounts.reset_quota(org, user, id, params)
    end)
  end

  def model_account_usage(conn, %{"org" => slug, "id" => id} = params) do
    settings_read(conn, slug, fn org, user ->
      DashboardModelAccounts.account_usage(org, user, id, params["cursor"])
    end)
  end

  def begin_model_account_oauth(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "model_account.authorized", fn org, user ->
      DashboardModelAccounts.begin_oauth(org, user, params)
    end)
  end

  def complete_model_account_oauth(conn, %{"org" => slug, "attempt_id" => id} = params) do
    settings_write(conn, slug, "model_account.authorized", fn org, user ->
      DashboardModelAccounts.complete_oauth(org, user, id, params)
    end)
  end

  def settings_sso(conn, %{"org" => slug}),
    do: settings_read(conn, slug, fn org, _user -> DashboardSettings.sso(org) end)

  def update_settings_sso(conn, %{"org" => slug} = params) do
    owner_settings_write(
      conn,
      slug,
      "sso_connection.updated",
      DashboardSettings.sso_owner_forbidden(),
      fn org, user ->
        DashboardSettings.update_sso(org, user, params)
      end
    )
  end

  def run_settings_sso_checks(conn, %{"org" => slug}),
    do: settings_write(conn, slug, "run_checks.ran", &DashboardSettings.run_sso_checks/2)

  def settings_integrations(conn, %{"org" => slug}),
    do: settings_read(conn, slug, fn org, _user -> DashboardSettings.integrations(org) end)

  def save_settings_oauth_app(conn, %{"org" => slug, "provider" => provider} = params) do
    settings_write(conn, slug, "oauth_provider_app.saved", fn org, user ->
      DashboardSettings.save_oauth_app(org, user, provider, params)
    end)
  end

  def delete_settings_oauth_app(conn, %{"org" => slug, "provider" => provider}) do
    settings_write(conn, slug, "oauth_provider_app.deleted", fn org, user ->
      DashboardSettings.delete_oauth_app(org, user, provider)
    end)
  end

  def save_settings_composio(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "composio_settings.saved", fn org, user ->
      DashboardSettings.save_composio(org, user, params)
    end)
  end

  def delete_settings_composio(conn, %{"org" => slug}),
    do:
      settings_write(
        conn,
        slug,
        "composio_settings.deleted",
        &DashboardSettings.delete_composio/2
      )

  def save_settings_signal(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "signal_number.saved", fn org, user ->
      DashboardSettings.save_signal(org, user, params)
    end)
  end

  def create_settings_feishu_app(conn, %{"org" => slug} = params) do
    settings_write_with_role(conn, slug, "feishu_app_binding.created", fn org, user, role ->
      DashboardSettings.save_feishu_app(org, user, role, nil, params)
    end)
  end

  def update_settings_feishu_app(conn, %{"org" => slug, "id" => id} = params) do
    settings_write_with_role(conn, slug, "feishu_app_binding.updated", fn org, user, role ->
      DashboardSettings.save_feishu_app(org, user, role, id, params)
    end)
  end

  def delete_settings_feishu_app(conn, %{"org" => slug, "id" => id}) do
    settings_write_with_role(conn, slug, "feishu_app_binding.deleted", fn org, user, role ->
      DashboardSettings.delete_feishu_app(org, user, role, id)
    end)
  end

  defp settings_read(conn, slug, read) do
    user = conn.assigns.current_user

    case member_org(slug, user) do
      {:ok, org, role} when role in @admin_roles ->
        case read.(org, user) do
          {:error, status, code, message, details} ->
            send_error(conn, status, code, message, details)

          {:ok, data} ->
            send_ok(conn, data)

          data ->
            send_ok(conn, data)
        end

      {:ok, _org, _role} ->
        {:error, status, code, message, details} = DashboardSettings.forbidden()
        send_error(conn, status, code, message, details)

      :not_found ->
        org_not_found(conn)
    end
  end

  defp settings_write(conn, slug, action, write) do
    settings_write_with_role(conn, slug, action, fn org, user, _role -> write.(org, user) end)
  end

  defp settings_write_with_role(conn, slug, action, write) do
    user = conn.assigns.current_user

    result =
      case member_org(slug, user) do
        {:ok, org, role} when role in @admin_roles -> write.(org, user, role)
        {:ok, org, _role} -> DashboardSettings.deny(org, user, action)
        :not_found -> :org_not_found
      end

    send_settings_write_result(conn, result)
  end

  defp owner_settings_write(conn, slug, action, forbidden_error, write) do
    user = conn.assigns.current_user

    result =
      case member_org(slug, user) do
        {:ok, org, "owner"} ->
          write.(org, user)

        {:ok, org, _role} ->
          _ = DashboardSettings.deny(org, user, action)
          forbidden_error

        :not_found ->
          :org_not_found
      end

    send_settings_write_result(conn, result)
  end

  defp send_settings_write_result(conn, result) do
    case result do
      :org_not_found ->
        org_not_found(conn)

      {:ok, data} ->
        send_ok(conn, data)

      {:error, status, code, message, details} ->
        send_error(conn, status, code, message, details)
    end
  end

  # ---- Task handoff switches (owner/admin) and personal Comma links ----

  def settings_task_handoff(conn, %{"org" => slug}),
    do: settings_read(conn, slug, fn org, _user -> DashboardPersonalLinks.policy(org) end)

  def update_settings_task_handoff(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "org.task_handoff.updated", fn org, user ->
      DashboardPersonalLinks.update_policy(org, user, params)
    end)
  end

  # ---- Strict Agent Swarm governance (read: owner/admin; write: owner) ----

  def settings_swarm_governance(conn, %{"org" => slug}),
    do: settings_read(conn, slug, fn org, _user -> DashboardSwarmGovernance.policy(org) end)

  def update_settings_swarm_governance(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "org.swarm_governance.updated", fn org, user ->
      DashboardSwarmGovernance.update(org, user, params)
    end)
  end

  # ---- Member personal IM policy (read/write: owner/admin) ----

  def settings_member_im_policy(conn, %{"org" => slug}),
    do: settings_read(conn, slug, fn org, _user -> DashboardMemberImPolicy.policy(org) end)

  def update_settings_member_im_policy(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "org.member_im_policy.updated", fn org, user ->
      DashboardMemberImPolicy.update(org, user, params)
    end)
  end

  def settings_member_im_policy_health(conn, %{"org" => slug} = params) do
    settings_read(conn, slug, fn org, user ->
      DashboardMemberImPolicy.health(org, user, params)
    end)
  end

  # ---- CXO global read (read by owners and admins, changed by owners) ----

  def settings_cxo_global_read(conn, %{"org" => slug}),
    do:
      settings_read(conn, slug, fn org, _user -> DashboardPersonalLinks.cxo_global_read(org) end)

  def update_settings_cxo_global_read(conn, %{"org" => slug} = params) do
    settings_write(conn, slug, "org.cxo_global_read.updated", fn org, user ->
      DashboardPersonalLinks.update_cxo_global_read(org, user, params)
    end)
  end

  def describe_personal_link(conn, params),
    do:
      cli_login_reply(
        conn,
        DashboardPersonalLinks.describe(
          conn.assigns.current_user,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  def approve_personal_link(conn, %{"org" => slug} = params),
    do:
      org_action(conn, slug, 200, fn org, user, _role ->
        DashboardPersonalLinks.approve(org, user, params)
      end)

  # ---- BFT CLI device login (outside any organization) ----

  def cli_login(conn, %{"user_code" => code}),
    do:
      cli_login_reply(
        conn,
        DashboardCLILogin.show(
          conn.assigns.current_user,
          code,
          conn.assigns[:current_auth_session]
        )
      )

  def approve_cli_login(conn, %{"user_code" => code} = params),
    do:
      cli_login_reply(
        conn,
        DashboardCLILogin.approve(
          conn.assigns.current_user,
          code,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  def deny_cli_login(conn, %{"user_code" => code}),
    do:
      cli_login_reply(
        conn,
        DashboardCLILogin.deny(
          conn.assigns.current_user,
          code,
          conn.assigns[:current_auth_session]
        )
      )

  # ---- Standalone team onboarding ----

  def team_onboarding(conn, %{"org" => slug}) do
    org_action(conn, slug, 200, fn org, user, role ->
      DashboardTeamOnboarding.show(org, user, role)
    end)
  end

  def ensure_team_onboarding_swarm(conn, %{"org" => slug}) do
    org_action(conn, slug, 200, fn org, user, role ->
      DashboardTeamOnboarding.ensure_swarm(org, user, role)
    end)
  end

  # ---- First-run onboarding wizard (outside any organization) ----

  def onboarding_wizard(conn, params),
    do:
      wizard_reply(
        conn,
        DashboardOnboardingWizard.show(
          conn.assigns.current_user,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  def onboarding_wizard_integrations(conn, params),
    do:
      wizard_reply(
        conn,
        DashboardOnboardingWizard.integrations(
          conn.assigns.current_user,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  def save_onboarding_capabilities(conn, params),
    do:
      wizard_reply(
        conn,
        DashboardOnboardingWizard.save_capabilities(
          conn.assigns.current_user,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  def save_onboarding_profile(conn, params),
    do:
      wizard_reply(
        conn,
        DashboardOnboardingWizard.save_profile(
          conn.assigns.current_user,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  def connect_onboarding_toolkit(conn, params),
    do:
      wizard_reply(
        conn,
        DashboardOnboardingWizard.connect(
          conn.assigns.current_user,
          params,
          dashboard_base_url(conn),
          conn.assigns[:current_auth_session]
        )
      )

  def complete_onboarding(conn, params),
    do:
      wizard_reply(
        conn,
        DashboardOnboardingWizard.complete(
          conn.assigns.current_user,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  def skip_onboarding(conn, params),
    do:
      wizard_reply(
        conn,
        DashboardOnboardingWizard.skip(
          conn.assigns.current_user,
          params,
          conn.assigns[:current_auth_session]
        )
      )

  defp wizard_reply(conn, {:ok, data}), do: send_ok(conn, data)

  defp wizard_reply(conn, {:error, status, code, message, details}),
    do: send_error(conn, status, code, message, details)

  defp cli_login_reply(conn, {:ok, data}), do: send_ok(conn, data)

  defp cli_login_reply(conn, {:error, status, code, message, details}),
    do: send_error(conn, status, code, message, details)

  defp visible_project(org, project_id, user) do
    with {:ok, _uuid} <- Ecto.UUID.cast(project_id),
         {:ok, project} <- Projects.get_project(project_id),
         true <- project.org_id == org.id,
         {:ok, role} <- Memberships.project_role(project.id, user.id) do
      {:ok, project, role}
    else
      _ -> :project_not_found
    end
  end

  defp creator_label(nil), do: nil

  defp creator_label(user_id) do
    case Accounts.get_user(user_id) do
      {:ok, user} -> if(present?(user.name), do: user.name, else: user.email)
      _ -> nil
    end
  end

  defp project_usage(nil),
    do: %{
      "conversation_count" => 0,
      "token_total" => 0,
      "refreshed_at" => nil,
      "status" => "missing"
    }

  defp project_usage(snapshot) do
    %{
      "conversation_count" => snapshot.conversation_count || 0,
      "token_total" => snapshot.token_total || 0,
      "refreshed_at" => snapshot.refreshed_at,
      "status" => snapshot_status(snapshot)
    }
  end

  defp snapshot_status(%{refresh_error: error}) when is_binary(error) and error != "", do: "error"
  defp snapshot_status(%{refreshing_at: %DateTime{}}), do: "refreshing"
  defp snapshot_status(%{stale_at: %DateTime{}}), do: "stale"
  defp snapshot_status(_snapshot), do: "ready"

  defp recent_conversations(_org, _project, nil), do: []

  defp recent_conversations(org, project, snapshot) do
    for %{"conversation_id" => id} = conversation <- snapshot.recent_conversations || [],
        is_binary(id) do
      %{
        "id" => id,
        "title" => text_or_nil(conversation["title"]),
        "status" => text_or_nil(conversation["status"]),
        "updated_at" => iso_timestamp(conversation["updated_at"]),
        "href" => "/orgs/#{org.slug}/projects/#{project.id}/tasks/#{id}"
      }
    end
  end

  # The Agents panel lists the Router (Workers are retired). A Salix outage
  # degrades the panel, not the page.
  defp overview_agents(project) do
    case Agents.current_router(project) do
      {:ok, router} ->
        %{
          "status" => "ok",
          "items" => [DashboardSwarmAgents.summary(router)],
          "truncated" => false
        }

      _ ->
        unavailable_agents()
    end
  rescue
    _exception -> unavailable_agents()
  catch
    :exit, _reason -> unavailable_agents()
  end

  defp unavailable_agents, do: %{"status" => "unavailable", "items" => [], "truncated" => false}

  defp text_or_nil(value) when is_binary(value), do: value
  defp text_or_nil(_value), do: nil

  # Salix stores conversation times as unix seconds or milliseconds.
  defp iso_timestamp(value) when is_integer(value) do
    unit = if value > 99_999_999_999, do: :millisecond, else: :second

    case DateTime.from_unix(value, unit) do
      {:ok, datetime} -> DateTime.to_iso8601(datetime)
      _ -> nil
    end
  end

  defp iso_timestamp(value) when is_binary(value), do: value
  defp iso_timestamp(_value), do: nil

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # The configured public origin; the request's own origin in dev and e2e.
  defp dashboard_base_url(conn) do
    case SystemsRuntime.get_env(:bridge_for_teams_web, :public_base_url) do
      base when is_binary(base) and base != "" ->
        String.trim_trailing(base, "/")

      _unset ->
        port =
          case {conn.scheme, conn.port} do
            {:http, 80} -> ""
            {:https, 443} -> ""
            {_scheme, port} -> ":#{port}"
          end

        "#{conn.scheme}://#{conn.host}#{port}"
    end
  end

  defp member_org(slug, user) do
    with {:ok, org} <- Orgs.get_org_by_slug(slug),
         {:ok, role} <- Memberships.org_role(org.id, user.id) do
      {:ok, org, role}
    else
      _ -> :not_found
    end
  end

  # Owner/admin pages (Health, Meetings, Data policy, Slack triage): anyone else gets the non-member 404.
  defp admin_org(slug, user) do
    with {:ok, org, _role} <- admin_org_role(slug, user), do: {:ok, org}
  end

  defp admin_org_role(slug, user) do
    case member_org(slug, user) do
      {:ok, org, role} when role in @admin_roles -> {:ok, org, role}
      _ -> :not_found
    end
  end

  defp attention(org, usage_rows, runners) do
    failed_snapshots =
      for %{snapshot_status: :error} = row <- usage_rows do
        %{
          "id" => "usage-refresh-#{row.project_id}",
          "severity" => "warning",
          "title" => gettext("Usage for %{name} could not be refreshed", name: row.name),
          "detail" => gettext("The numbers shown may be out of date."),
          "href" => "/orgs/#{org.slug}/projects/#{row.project_id}"
        }
      end

    unhealthy_runners =
      for runner <- runners do
        %{
          "id" => "runner-#{runner.id}",
          "severity" => if(runner.effective_status == "offline", do: "error", else: "warning"),
          "title" => runner_title(runner),
          "detail" => gettext("Agents that run on it cannot start new work."),
          "href" => "/orgs/#{org.slug}/fin"
        }
      end

    unhealthy_runners ++ failed_snapshots
  end

  # Org admins see the members who asked for an OAuth client while none is
  # configured: one bounded query, and the cached OAuth answer only when
  # someone is waiting.
  defp oauth_waiting(org, role) when role in @admin_roles do
    case Onboarding.pending_oauth_reminders(org.id, limit: @oauth_waiting_limit + 1) do
      [] ->
        nil

      waiting ->
        if Onboarding.oauth_configured?(org.id) do
          nil
        else
          %{
            "names" =>
              waiting
              |> Enum.take(@oauth_waiting_limit)
              |> Enum.map(fn %{user: user} -> user.name || user.email || user.id end),
            "truncated" => length(waiting) > @oauth_waiting_limit
          }
        end
    end
  end

  defp oauth_waiting(_org, _role), do: nil

  defp runner_title(%{effective_status: "degraded", name: name}),
    do: gettext("Runner %{name} is degraded", name: name)

  defp runner_title(%{name: name}), do: gettext("Runner %{name} is offline", name: name)

  defp public_project_usage(row) do
    %{
      "id" => row.project_id,
      "name" => row.name,
      "conversation_count" => row.conversation_count,
      "token_total" => row.token_usage.total,
      "status" => Atom.to_string(row.snapshot_status),
      "refreshed_at" => Map.get(row, :refreshed_at)
    }
  end

  defp public_user(user), do: %{"id" => user.id, "name" => user.name, "email" => user.email}

  # A BFT CLI session sees only the orgs granted to it where the user is
  # still a member. An SSO session sees only the org that issued it.
  defp public_orgs(conn) do
    auth_session = conn.assigns[:current_auth_session]

    conn.assigns.current_user.id
    |> Orgs.list_orgs_for_user()
    |> Enum.filter(&Sessions.allows_org?(auth_session, &1.id))
    |> granted_orgs(conn.assigns[:current_cli_session])
    |> Enum.map(&%{"slug" => &1.slug, "name" => &1.name})
  end

  defp granted_orgs(orgs, nil), do: orgs

  defp granted_orgs(orgs, cli_session) do
    granted = cli_session |> CLILogin.list_active_cli_session_orgs() |> MapSet.new(& &1.id)
    Enum.filter(orgs, &MapSet.member?(granted, &1.id))
  end

  defp project_not_found(conn),
    do: send_error(conn, 404, "project_not_found", gettext("Agent Swarm not found."), %{})

  defp org_not_found(conn),
    do: send_error(conn, 404, "org_not_found", gettext("Organization not found."), %{})
end
