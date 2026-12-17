defmodule SalixAgent.Tools.TeamWorkspaceAdmin do
  @moduledoc """
  Router tools that manage the organization of a Team Comma Workspace
  (`kind: "team"`): the reads and writes of the Comma app's Team Workspace
  settings. `SalixAgent.ToolDisclosure` lists them only in an active Team
  Workspace.

  The injected `:salix_agent, :team_workspace_admin_adapter_mod` (Comma's
  `CommaWeb.TeamWorkspaceAdminTools`) builds the caller from the server-sealed
  sender and the calling Group, never from arguments, and CFT authorizes the
  live role on every call. Writes run at once (no confirmation step). A refusal
  is a `user_reportable` failure whose content is
  `{"code", "message"[, "fields"]}`, so the Router can tell the person why.
  Without an adapter every call fails closed with `bft_subsystem_unavailable`.
  """

  alias SalixAgent.Tools.AsyncPolicy

  @normal_auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()
  @read [safety: "read", roles: ["router"], runtimes: [:internal]]
  @write [safety: "write", roles: ["router"], runtimes: [:internal]]

  @messages %{
    "not_team_workspace" => "This is not a Team Workspace, so it has no organization to manage.",
    "team_workspace_inactive" => "This Team Workspace is not active.",
    "forbidden" => "Only the owner of this Team Workspace, writing as themselves, can do this.",
    "guest_not_allowed" => "A guest account cannot manage an organization.",
    "unverified_email" => "The account needs a verified email to manage an organization.",
    "inactive_account" => "The account is not active.",
    "not_bound" => "This Team Workspace is no longer bound to the organization.",
    "not_member" => "The person is no longer a member of this organization.",
    "inactive_bft_user" => "The person's organization account is not active.",
    "insufficient_role" => "Only an organization owner or admin can do this.",
    "owner_required" =>
      "Only an organization owner can grant, change, or remove admin and owner roles.",
    "last_owner" =>
      "The organization must keep at least one owner. Make another member owner first.",
    "cannot_target_self" => "You cannot remove or suspend yourself here.",
    "member_not_found" => "No member of this organization has that bft_user_id.",
    "binding_not_found" => "That member has no Team Workspace to change.",
    "binding_provisioning" =>
      "That member's Team Workspace is still being set up. Try again shortly.",
    "member_inactive" => "That member's account is not active.",
    "already_member" => "That person is already a member of this organization.",
    "already_bound" => "That person already has a Team Workspace in this organization.",
    "comma_account_already_bound" =>
      "That Comma account already has a Team Workspace in this organization.",
    "teams_subscription_required" =>
      "The organization needs an active Teams subscription to add members.",
    "invalid_email" => "The email address is not valid.",
    "invalid_role" => "The role must be member, admin, or owner.",
    "invalid_cap" =>
      "The cap must be a whole number of raw credits (1,000,000 = US$1) of 0 or more, or reset_to_default.",
    "invalid_params" => "A required argument is missing or not valid.",
    "invalid_page" => "limit, offset, query, role, or binding_status is not valid.",
    "update_failed" => "The change could not be saved. Nothing changed.",
    "rate_limited" => "Too many changes in a short time. Try again later.",
    "invite_rate_limited" => "Too many invitations in a short time. Try again later.",
    "slug_taken" => "Another organization already uses that slug.",
    "models_unavailable" => "The model list cannot be checked now. Try again later.",
    "org_owner_required" =>
      "Only an organization owner can read or change the usage and models of the organization's Agent Swarms.",
    "swarm_not_found" =>
      "No active Agent Swarm of this organization has that swarm_id. Nothing changed.",
    "swarm_not_provisioned" => "That Agent Swarm is still being set up. Nothing changed.",
    "swarm_unavailable" =>
      "The Agent Swarm cannot be reached now. Nothing changed. Try again later.",
    "router_not_found" => "That Agent Swarm has no Router to change. Nothing changed.",
    "invalid_model" =>
      "Give model (a catalog choice from team_workspace.swarm_models) or clear: true, not both.",
    "model_not_allowed" =>
      "The organization's model policy does not allow that model. Nothing changed.",
    "model_not_served" =>
      "No enabled account of the organization serves that model now. Nothing changed.",
    "model_outcome_unknown" =>
      "The change was sent but its result is unknown. Read team_workspace.swarm_models to check.",
    "bft_subsystem_unavailable" =>
      "Organization management is not reachable now. Nothing changed. Try again later."
  }

  def defs do
    [
      {"team_workspace.overview",
       "Read this Team Workspace's organization: general info (name, slug, default locale, your role), seats, permissions, security, the credit pool and monthly caps, and the model policy.",
       empty_schema(), &__MODULE__.overview/2, @normal_auto_wait_seconds, @read},
      {"team_workspace.list_members",
       "List the organization's members, one page at a time, with role, Team Workspace binding, monthly cap and usage (owners and admins see every row's details). Use the bft_user_id of a row in the member tools.",
       list_schema(), &__MODULE__.list_members/2, @normal_auto_wait_seconds, @read},
      {"team_workspace.invite_member",
       "Invite a person to the organization and give them a Team Workspace. Runs at once. Needs owner or admin; only an owner invites an admin or owner.",
       invite_schema(), &__MODULE__.invite_member/2, @normal_auto_wait_seconds, @write},
      {"team_workspace.update_member_role",
       "Change a member's organization role. Setting another member to owner transfers ownership. Runs at once. Only an owner grants or removes admin or owner; the last owner stays.",
       role_schema(), &__MODULE__.update_member_role/2, @normal_auto_wait_seconds, @write},
      {"team_workspace.update_member_cap",
       "Set a member's monthly Team Workspace credit cap, or reset it to the organization default. Runs at once. Needs owner or admin.",
       cap_schema(), &__MODULE__.update_member_cap/2, @normal_auto_wait_seconds, @write},
      {"team_workspace.unbind_member",
       "Suspend a member's Team Workspace and keep them in the organization; its data stays for a later invite. Runs at once. Needs owner or admin; not yourself.",
       member_schema(), &__MODULE__.unbind_member/2, @normal_auto_wait_seconds, @write},
      {"team_workspace.remove_member",
       "Remove a member from the organization; their Team Workspace is suspended and keeps its data. Runs at once. Needs owner or admin; not yourself, not the last owner.",
       member_schema(), &__MODULE__.remove_member/2, @normal_auto_wait_seconds, @write},
      {"team_workspace.update_general",
       "Change the organization's name, slug, or default locale. An absent field keeps its value. Runs at once. Needs owner or admin.",
       general_schema(), &__MODULE__.update_general/2, @normal_auto_wait_seconds, @write},
      {"team_workspace.update_models",
       "Change the organization's model policy: the allowed models and the default Router and Task models. An absent field keeps its value. Runs at once. Needs owner or admin.",
       models_schema(), &__MODULE__.update_models/2, @normal_auto_wait_seconds, @write},
      {"team_workspace.swarm_usage",
       "List every Agent Swarm of the organization (standard, cxo and privacy) with its token usage and the organization totals, one page at a time. A privacy swarm shows its token usage only. Organization owner only.",
       swarm_page_schema(), &__MODULE__.swarm_usage/2, @normal_auto_wait_seconds, @read},
      {"team_workspace.swarm_models",
       "Read one Agent Swarm's default Task model, its Router's model, and the model choices the organization offers now. Organization owner only.",
       swarm_schema(), &__MODULE__.swarm_models/2, @normal_auto_wait_seconds, @read},
      {"team_workspace.set_swarm_task_model",
       "Set an Agent Swarm's default Task model to an offered model choice, or clear it (each Task then runs its Worker's model). Runs at once. Organization owner only.",
       swarm_model_schema(), &__MODULE__.set_swarm_task_model/2, @normal_auto_wait_seconds,
       @write},
      {"team_workspace.set_swarm_agent_model",
       "Set the model of an Agent Swarm's Router to an offered model choice, or clear it (the platform Router model). Runs at once. Organization owner only.",
       swarm_model_schema(), &__MODULE__.set_swarm_agent_model/2, @normal_auto_wait_seconds,
       @write}
    ]
  end

  def overview(args, ctx), do: run(:overview, args, ctx)
  def list_members(args, ctx), do: run(:list_members, args, ctx)
  def invite_member(args, ctx), do: run(:invite_member, args, ctx)
  def update_member_role(args, ctx), do: run(:update_member_role, args, ctx)
  def update_member_cap(args, ctx), do: run(:update_member_cap, args, ctx)
  def unbind_member(args, ctx), do: run(:unbind_member, args, ctx)
  def remove_member(args, ctx), do: run(:remove_member, args, ctx)
  def update_general(args, ctx), do: run(:update_general, args, ctx)
  def update_models(args, ctx), do: run(:update_models, args, ctx)
  def swarm_usage(args, ctx), do: run(:swarm_usage, args, ctx)
  def swarm_models(args, ctx), do: run(:swarm_models, args, ctx)
  def set_swarm_task_model(args, ctx), do: run(:set_swarm_task_model, args, ctx)
  def set_swarm_agent_model(args, ctx), do: run(:set_swarm_agent_model, args, ctx)

  defp run(fun, args, ctx) do
    case SystemsRuntime.get_env(:salix_agent, :team_workspace_admin_adapter_mod) do
      mod when is_atom(mod) and not is_nil(mod) -> answer(apply(mod, fun, [args || %{}, ctx]))
      _unconfigured -> failure(:bft_subsystem_unavailable)
    end
  end

  defp answer({:ok, %{} = result}), do: Jason.encode!(result)
  defp answer({:error, {code, %{} = details}}) when is_atom(code), do: failure(code, details)
  defp answer({:error, code}) when is_atom(code), do: failure(code)
  defp answer(_other), do: failure(:bft_subsystem_unavailable)

  defp failure(code, details \\ %{}) do
    code = Atom.to_string(code)

    message =
      Map.get(@messages, code) ||
        "The organization refused this change (#{code}). Nothing changed."

    body =
      case details["fields"] do
        %{} = fields when map_size(fields) > 0 -> %{"fields" => fields}
        _ -> %{}
      end
      |> Map.merge(%{"code" => code, "message" => message})

    {:tool_failure, Jason.encode!(body), code, "user_reportable", message, []}
  end

  # ---- schemas ----

  defp empty_schema,
    do: %{"type" => "object", "additionalProperties" => false, "properties" => %{}}

  defp object(properties, required \\ []) do
    %{"type" => "object", "additionalProperties" => false, "properties" => properties}
    |> then(fn schema ->
      if required == [], do: schema, else: Map.put(schema, "required", required)
    end)
  end

  defp member_ref,
    do: %{
      "type" => "string",
      "minLength" => 1,
      "maxLength" => 128,
      "description" => "The member's bft_user_id from team_workspace.list_members."
    }

  defp role, do: %{"type" => "string", "enum" => ["member", "admin", "owner"]}

  defp list_schema do
    object(%{
      "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 100},
      "offset" => %{"type" => "integer", "minimum" => 0},
      "query" => %{
        "type" => "string",
        "maxLength" => 100,
        "description" => "Part of a member's email or name."
      },
      "role" => role(),
      "binding_status" => %{
        "type" => "string",
        "enum" =>
          ~w(none pending_signup pending_acceptance provisioning active suspended unbound),
        "description" =>
          "Only members whose Team Workspace binding has this status (none: no binding). Owners and admins only."
      }
    })
  end

  defp invite_schema do
    object(
      %{
        "email" => %{"type" => "string", "minLength" => 3, "maxLength" => 320},
        "role" => Map.put(role(), "description", "Default member."),
        "comma_email" => %{
          "type" => "string",
          "maxLength" => 320,
          "description" => "The Comma account email when it differs from email."
        },
        "cap_credits" => %{
          "type" => "integer",
          "minimum" => 0,
          "description" =>
            "Monthly credit cap in raw micro-credits (1,000,000 = US$1; people see it in US dollars); the organization default when absent."
        }
      },
      ["email"]
    )
  end

  defp role_schema,
    do: object(%{"bft_user_id" => member_ref(), "role" => role()}, ~w(bft_user_id role))

  defp cap_schema do
    object(
      %{
        "bft_user_id" => member_ref(),
        "cap_credits" => %{
          "type" => "integer",
          "minimum" => 0,
          "description" =>
            "Monthly credit cap in raw micro-credits (1,000,000 = US$1; people see it in US dollars)."
        },
        "reset_to_default" => %{
          "type" => "boolean",
          "description" => "true to use the organization default cap instead of cap_credits."
        }
      },
      ["bft_user_id"]
    )
  end

  defp member_schema, do: object(%{"bft_user_id" => member_ref()}, ["bft_user_id"])

  defp general_schema do
    object(%{
      "name" => %{"type" => "string", "minLength" => 1, "maxLength" => 80},
      "slug" => %{"type" => "string", "minLength" => 3, "maxLength" => 40},
      "default_locale" => %{"type" => "string", "enum" => ~w(en zh_Hans)}
    })
  end

  # A Salix catalog model choice, as `team_workspace.overview` lists them
  # (`permissions.model_policy.allowed_models[].choice`). CFT checks each one against Salix.
  defp model_choice do
    object(
      %{
        "kind" => %{"type" => "string", "enum" => ["catalog"]},
        "model" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "reasoning_effort" => %{"type" => "string", "minLength" => 1, "maxLength" => 32},
        "allow_paid" => %{"type" => "boolean"}
      },
      ~w(kind model)
    )
  end

  defp swarm_ref,
    do: %{
      "type" => "string",
      "minLength" => 1,
      "maxLength" => 64,
      "description" => "The swarm_id from team_workspace.swarm_usage."
    }

  defp swarm_page_schema do
    object(%{
      "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 100},
      "offset" => %{"type" => "integer", "minimum" => 0}
    })
  end

  defp swarm_schema, do: object(%{"swarm_id" => swarm_ref()}, ["swarm_id"])

  defp swarm_model_schema do
    object(
      %{
        "swarm_id" => swarm_ref(),
        "model" =>
          Map.put(
            model_choice(),
            "description",
            "One of offered_models[].choice from team_workspace.swarm_models."
          ),
        "clear" => %{
          "type" => "boolean",
          "description" => "true, without model, to clear the model."
        }
      },
      ["swarm_id"]
    )
  end

  defp models_schema do
    default = fn role ->
      Map.put(
        model_choice(),
        "description",
        "The default #{role} model; one of allowed_models when that list is not empty."
      )
    end

    object(%{
      "allowed_models" => %{
        "type" => "array",
        "items" => model_choice(),
        "maxItems" => 500,
        "description" => "The model choices members may use. An empty list allows every model."
      },
      "default_router_model" => default.("Router"),
      "default_task_model" => default.("Task")
    })
  end
end
