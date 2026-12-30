defmodule BridgeForTeamsWeb.DashboardTeamOnboarding do
  @moduledoc """
  Slimmed Standalone Team Onboarding API (`/onboarding/team`) for
  `DashboardAPIController`.

  * `GET /orgs/:org/onboarding/team` (`show/3`) is strictly read-only: it never
    creates a Swarm, never writes `user_onboardings`, and never records
    observability diagnostics.
  * `POST /orgs/:org/onboarding/team/ensure-swarm` (`ensure_swarm/3`)
    explicitly and idempotently provisions the team's default standard Swarm
    with slug fallback and concurrent-race recovery.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  require Logger

  alias BillingCore.OrgBillingControls

  alias BridgeForTeams.{
    OnboardingStatus,
    ProjectIMConnects,
    Projects,
    TaskSupervisor
  }

  alias BridgeForTeams.Schema.Project

  @admin_roles ~w(owner admin)
  @slack_create_app_base "https://api.slack.com/apps"
  @max_slug_length 40

  # ---- Reads (strictly read-only) ----

  @doc """
  Read-only standalone team onboarding state for `org` and `user`.
  """
  def show(org, user, role, opts \\ []) do
    deadline_ms =
      Keyword.get(opts, :deadline_ms) ||
        SystemsClock.monotonic_time(:millisecond) + OnboardingStatus.default_budget_ms()

    can_create = can_create_default_swarm?(org, user, role)
    include_billing_amounts? = role in @admin_roles

    {project, project_opts} =
      if SystemsClock.monotonic_time(:millisecond) >= deadline_ms do
        {nil, []}
      else
        try do
          proj = OnboardingStatus.default_standard_project(org.id, user.id, deadline_ms)
          {proj, [project: proj]}
        rescue
          _ -> {nil, []}
        catch
          _, _ -> {nil, []}
        end
      end

    {projection, slack_info} =
      OnboardingStatus.project_org_with_slack(
        org,
        Keyword.merge(project_opts,
          actor_user: user,
          include_billing_amounts: include_billing_amounts?,
          deadline_ms: deadline_ms
        )
      )

    {:ok,
     %{
       "org" => %{"slug" => org.slug, "name" => org.name, "role" => role},
       "project" => project && serialize_project(project),
       "can_create_project" => can_create,
       "billing" =>
         billing_section(
           org,
           role,
           projection["milestones"]["org_and_billing_ready"],
           deadline_ms
         ),
       "slack" => slack_section(project, slack_info, deadline_ms),
       "milestones" => projection["milestones"],
       "blocked_stage" => projection["blocked_stage"],
       "waiting_on" => projection["waiting_on"],
       "next_action" => projection["next_action"]
     }}
  end

  # ---- Writes ----

  @doc """
  Explicitly and idempotently ensure the org has a default standard Swarm.

  Returns `{:ok, %{"project" => ..., "created" => boolean}}`. Concurrent races
  that hit a unique slug conflict re-read the created standard Swarm; when the
  candidate slug is occupied by a non-standard (e.g. `cxo`) or archived Swarm,
  an alternate slug is tried automatically.
  """
  def ensure_swarm(org, user, role, opts \\ []) do
    case OnboardingStatus.default_standard_project(org.id, user.id) do
      %Project{} = project ->
        {:ok, %{"project" => serialize_project(project), "created" => false}}

      nil ->
        if is_function(opts[:after_initial_read], 0) do
          opts[:after_initial_read].()
        end

        if can_create_default_swarm?(org, user, role) do
          name = text(org.name) || gettext("Team Swarm")
          create_default_swarm(org, user, name, candidate_swarm_slugs(org))
        else
          {:error, 403, "forbidden",
           gettext("Only organization owners and admins can initialize the default Swarm."), %{}}
        end
    end
  end

  # ---- Helpers ----

  defp can_create_default_swarm?(org, user, role) do
    role in @admin_roles and Projects.can_create_project?(org.id, user.id)
  end

  defp create_default_swarm(org, user, name, [slug | rest]) do
    case Projects.create_project(
           org.id,
           %{"name" => name, "slug" => slug},
           creator_user_id: user.id
         ) do
      {:ok, project} ->
        {:ok, %{"project" => serialize_project(project), "created" => true}}

      {:error, %Ecto.Changeset{} = changeset} ->
        if slug_conflict_error?(changeset) do
          case OnboardingStatus.default_standard_project(org.id, user.id) do
            %Project{} = existing ->
              {:ok, %{"project" => serialize_project(existing), "created" => false}}

            nil ->
              create_default_swarm(org, user, name, rest)
          end
        else
          Logger.warning(
            "team onboarding default swarm changeset failed for org=#{org.id}: #{inspect(changeset.errors)}"
          )

          {:error, 422, "swarm_provision_invalid",
           gettext("Unable to initialize the team's default Swarm with the organization name."),
           %{}}
        end

      {:error, :swarm_creation_approval_required} ->
        {:error, 403, "forbidden",
         gettext("Strict Swarm governance requires an organization owner to create a Swarm."),
         %{}}

      {:error, reason} ->
        Logger.warning(
          "team onboarding default swarm creation failed for org=#{org.id}: #{inspect(reason)}"
        )

        {:error, 500, "swarm_provision_failed",
         gettext("Unable to initialize the team's default Swarm right now."), %{}}
    end
  end

  defp create_default_swarm(org, _user, _name, []) do
    Logger.warning("team onboarding default swarm slug candidates exhausted for org=#{org.id}")

    {:error, 409, "swarm_slug_conflict",
     gettext("Unable to allocate a unique slug for the team's default Swarm."), %{}}
  end

  defp slug_conflict_error?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn
      {:slug, {_msg, opts}} -> Keyword.get(opts, :constraint) == :unique
      _ -> false
    end)
  end

  @doc false
  def slack_manifest_create_url(project, deadline_ms \\ nil)

  def slack_manifest_create_url(nil, _deadline_ms), do: nil

  def slack_manifest_create_url(%Project{} = project, deadline_ms) do
    app_name =
      case text(project.name) do
        nil -> "Comma"
        name -> String.slice("Comma - #{name}", 0, 35)
      end

    manifest_result =
      if is_integer(deadline_ms) do
        remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :timeout}
        else
          task =
            SystemsRuntime.TaskSupervisor.async_nolink(TaskSupervisor, fn ->
              try do
                ProjectIMConnects.slack_manifest(app_name)
              rescue
                _ -> {:error, :unavailable}
              catch
                _, _ -> {:error, :unavailable}
              end
            end)

          case SystemsRuntime.Task.yield(task, remaining) ||
                 SystemsRuntime.Task.shutdown(task, :brutal_kill) do
            {:ok, res} -> res
            _ -> {:error, :timeout}
          end
        end
      else
        ProjectIMConnects.slack_manifest(app_name)
      end

    case manifest_result do
      {:ok, %{"manifest" => manifest}} when is_map(manifest) ->
        @slack_create_app_base <>
          "?" <> URI.encode_query(new_app: "1", manifest_json: Jason.encode!(manifest))

      _other ->
        nil
    end
  end

  defp slack_section(nil, _slack_info, _deadline_ms) do
    %{
      "status" => "not_connected",
      "connected" => false,
      "installed" => false,
      "connect_id" => nil,
      "workspace_name" => nil,
      "bot_name" => nil,
      "install_url" => nil,
      "manifest_create_url" => nil,
      "missing_scopes" => [],
      "scope_status" => "unknown"
    }
  end

  defp slack_section(%Project{} = project, slack_info, deadline_ms) do
    manifest_url = slack_manifest_create_url(project, deadline_ms)
    connect = slack_info.primary_slack
    installed? = slack_info.installed?

    %{
      "status" => slack_info.status,
      "connected" => installed?,
      "installed" => installed?,
      "connect_id" => connect && text(connect["connect_id"]),
      "workspace_name" =>
        connect &&
          (text(connect["workspace_name"]) ||
             text(connect["workspace_id"]) ||
             text(connect["app_name"])),
      "bot_name" => slack_info.bot_name,
      "install_url" => connect && web_url(connect["oauth_url"]),
      "manifest_create_url" => manifest_url,
      "missing_scopes" => slack_info.missing_scopes,
      "scope_status" => slack_info.scope_status
    }
  end

  defp billing_section(org, role, billing_milestone, deadline_ms) do
    base = %{
      "ready" => billing_milestone["ready"] == true,
      "status" => billing_milestone["status"] || "known",
      "entitlement_mode" => billing_milestone["entitlement_mode"],
      "can_manage" => role in @admin_roles
    }

    if role in @admin_roles do
      {cap, controls_status} = safe_daily_spend_cap(org.id, deadline_ms)

      Map.merge(base, %{
        "current_credits" => billing_milestone["current_credits"],
        "daily_spend_cap_credits" => cap,
        "controls_status" => controls_status
      })
    else
      base
    end
  end

  defp safe_daily_spend_cap(org_id, deadline_ms) do
    cond do
      is_integer(deadline_ms) ->
        remaining = deadline_ms - SystemsClock.monotonic_time(:millisecond)

        if remaining <= 0 do
          {nil, "unavailable"}
        else
          case OrgBillingControls.get(org_id, timeout: remaining) do
            {:ok, controls} -> {controls[:daily_spend_cap_credits], "known"}
            {:error, :not_found} -> {nil, "no_pool"}
          end
        end

      true ->
        case OrgBillingControls.get(org_id) do
          {:ok, controls} -> {controls[:daily_spend_cap_credits], "known"}
          {:error, :not_found} -> {nil, "no_pool"}
        end
    end
  rescue
    _ -> {nil, "unavailable"}
  catch
    _, _ -> {nil, "unavailable"}
  end

  # Valid org slugs are already ASCII; "team-swarm" is only a defensive fallback
  # if an org slug is blank or conflicts with an existing non-standard Swarm.
  defp candidate_swarm_slugs(org) do
    base = default_swarm_slug(org)
    trimmed_for_suffix = base |> String.slice(0, @max_slug_length - 6) |> String.trim("-")
    trimmed_for_long = base |> String.slice(0, @max_slug_length - 11) |> String.trim("-")
    suffix = Base.encode16(SystemsRuntime.Proc.random_bytes(3), case: :lower)

    [
      base,
      "#{trimmed_for_suffix}-swarm",
      "#{trimmed_for_long}-team-swarm",
      "team-swarm",
      "team-swarm-#{suffix}"
    ]
    |> Enum.uniq()
  end

  defp default_swarm_slug(org) do
    candidate =
      (text(org.slug) || "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, @max_slug_length)
      |> String.trim("-")

    if candidate == "", do: "team-swarm", else: candidate
  end

  defp serialize_project(%Project{} = project) do
    %{
      "id" => project.id,
      "name" => project.name,
      "slug" => project.slug
    }
  end

  defp web_url(value) when is_binary(value) do
    trimmed = String.trim(value)

    case URI.parse(trimmed) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        trimmed

      _ ->
        nil
    end
  end

  defp web_url(_), do: nil

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_), do: nil
end
