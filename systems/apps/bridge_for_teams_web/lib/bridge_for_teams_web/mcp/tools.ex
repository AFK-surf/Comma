defmodule BridgeForTeamsWeb.MCP.Tools do
  @moduledoc """
  The tool catalog of the remote MCP server (`BridgeForTeamsWeb.MCP.Server`):
  each tool's MCP definition (`inputSchema`, `annotations`) and the
  dashboard API request it makes.

  A tool only names a request under `/dashboard/api/v1`. It has no
  authorization of its own: `BridgeForTeamsWeb.MCP.InternalDispatch` sends the
  request through `BridgeForTeamsWeb.DashboardRouter`, whose pipelines and
  controllers decide, with the caller's live org role, what the call may do.

  `cft_api_call` reaches any other dashboard API route. Its path must stay
  under `/dashboard/api/v1/`.

  Other surfaces can reuse the catalog: `list/0` is the MCP definitions,
  `access/1` classifies a tool as `:read`, `:write` or `:destructive`, and
  `request/2` turns arguments into the request.
  """

  @api_prefix "/dashboard/api/v1"
  @api_methods ~w(GET POST PUT PATCH DELETE)
  @max_path_bytes 2048

  @type access :: :read | :write | :destructive
  @type request :: %{method: String.t(), target: String.t(), body: map() | nil}

  # ── Shared argument schemas ─────────────────────────────────────────────

  @org %{
    "type" => "string",
    "description" => "Organization slug (from cft_session_info)."
  }
  @swarm_id %{
    "type" => "string",
    "description" => "Agent Swarm id (from cft_swarms_list)."
  }
  @query %{
    "type" => "object",
    "description" => "Optional query parameters, for example {\"cursor\": \"...\"}.",
    "additionalProperties" => %{"type" => ["string", "number", "boolean"]}
  }

  # ── Catalog ─────────────────────────────────────────────────────────────

  # Each tool: name, access, idempotent, description, route ({method, path
  # template} or {:by, arg, %{value => {method, template}}}), properties,
  # required, query (whether the `query` object is sent), and body_fields
  # (arguments sent as the JSON body; "body" merges an object argument).
  @tools [
    # Session and organization
    %{
      name: "cft_session_info",
      access: :read,
      idempotent: true,
      description:
        "The signed-in user and the organizations this CLI session may use (slugs and roles).",
      route: {"GET", "/session"},
      properties: %{}
    },
    %{
      name: "cft_org_overview",
      access: :read,
      idempotent: true,
      description: "Organization overview: Agent Swarms, members, usage and setup state.",
      route: {"GET", "/orgs/{org}/overview"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_org_health",
      access: :read,
      idempotent: true,
      description: "Organization health: agents, devices, connections and recent failures.",
      route: {"GET", "/orgs/{org}/health"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_org_audit",
      access: :read,
      idempotent: true,
      description:
        "One page of the organization audit log (owners and admins). Page with `cursor`.",
      route: {"GET", "/orgs/{org}/audit"},
      properties: %{"org" => @org, "query" => @query},
      query: true
    },
    %{
      name: "cft_org_settings_get",
      access: :read,
      idempotent: true,
      description: "Organization profile settings (name, slug, icon, default locale).",
      route: {"GET", "/orgs/{org}/settings/general"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_org_settings_update",
      access: :write,
      idempotent: true,
      description:
        "Change the organization profile (owners and admins). Send only the fields to change.",
      route: {"PATCH", "/orgs/{org}/settings/general"},
      properties: %{
        "org" => @org,
        "name" => %{"type" => "string"},
        "slug" => %{"type" => "string"},
        "icon" => %{"type" => "string"},
        "default_locale" => %{"type" => "string", "description" => "For example en or zh_Hans."}
      },
      body_fields: ~w(name slug icon default_locale)
    },
    %{
      name: "cft_org_billing_overview",
      access: :read,
      idempotent: true,
      description: "Organization billing: plan, credit balance, usage and auto top-up.",
      route: {"GET", "/orgs/{org}/billing/overview"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_org_billing_controls_get",
      access: :read,
      idempotent: true,
      description: "Organization spend caps and spend alerts (owners and admins).",
      route: {"GET", "/orgs/{org}/billing/controls"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_org_billing_controls_update",
      access: :destructive,
      idempotent: true,
      description:
        "Change spend caps and spend alerts (owners and admins). A lower cap can stop agents. Send only the fields to change.",
      route: {"PATCH", "/orgs/{org}/billing/controls"},
      properties: %{
        "org" => @org,
        "body" => %{
          "type" => "object",
          "description" =>
            "Fields: daily_spend_cap_credits, monthly_spend_cap_credits (integer or null), " <>
              "alert_thresholds_pct (list of integers), alert_channels, alert_targets."
        }
      },
      required: ["org", "body"],
      body_fields: ["body"]
    },

    # Agent Swarms
    %{
      name: "cft_swarms_list",
      access: :read,
      idempotent: true,
      description:
        "The Agent Swarms the user can see, with the organization's departments. Filter with query.query, page with query.cursor.",
      route: {"GET", "/orgs/{org}/projects"},
      properties: %{"org" => @org, "query" => @query},
      query: true
    },
    %{
      name: "cft_swarm_overview",
      access: :read,
      idempotent: true,
      description: "One Agent Swarm's overview: agents, devices, connections and activity.",
      route: {"GET", "/orgs/{org}/projects/{swarm_id}/overview"},
      properties: %{"org" => @org, "swarm_id" => @swarm_id}
    },
    %{
      name: "cft_swarm_create",
      access: :write,
      additive: true,
      idempotent: false,
      description: "Create an Agent Swarm.",
      route: {"POST", "/orgs/{org}/projects"},
      properties: %{
        "org" => @org,
        "name" => %{"type" => "string"},
        "slug" => %{"type" => "string"},
        "kind" => %{"type" => "string", "description" => "Optional Swarm kind, for example cxo."},
        "department_id" => %{"type" => "string"}
      },
      required: ["org", "name"],
      body_fields: ~w(name slug kind department_id)
    },
    %{
      name: "cft_swarm_settings_get",
      access: :read,
      idempotent: true,
      description:
        "One Agent Swarm's settings: name, department, task model and place, search grants.",
      route: {"GET", "/orgs/{org}/projects/{swarm_id}/settings"},
      properties: %{"org" => @org, "swarm_id" => @swarm_id}
    },
    %{
      name: "cft_swarm_settings_update",
      access: :write,
      idempotent: true,
      description: "Rename an Agent Swarm (Swarm admins).",
      route: {"PATCH", "/orgs/{org}/projects/{swarm_id}/settings"},
      properties: %{"org" => @org, "swarm_id" => @swarm_id, "name" => %{"type" => "string"}},
      required: ["org", "swarm_id", "name"],
      body_fields: ["name"]
    },
    %{
      name: "cft_swarm_governance_get",
      access: :read,
      idempotent: true,
      description:
        "The organization's strict Agent Swarm governance setting (owners and admins).",
      route: {"GET", "/orgs/{org}/settings/swarm-governance"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_swarm_governance_update",
      access: :write,
      idempotent: true,
      description: "Turn strict Agent Swarm governance on or off (owners).",
      route: {"PUT", "/orgs/{org}/settings/swarm-governance"},
      properties: %{"org" => @org, "strict_swarm_governance" => %{"type" => "boolean"}},
      required: ["org", "strict_swarm_governance"],
      body_fields: ["strict_swarm_governance"]
    },
    %{
      name: "cft_swarm_resources_list",
      access: :read,
      idempotent: true,
      description:
        "List one kind of resource of an Agent Swarm: agents, devices, connections, the still.fail link, plugins, skills, tasks, schedules or websites. The access list is in cft_swarm_settings_get.",
      route: {"GET", "/orgs/{org}/projects/{swarm_id}/{resource}"},
      properties: %{
        "org" => @org,
        "swarm_id" => @swarm_id,
        "resource" => %{
          "type" => "string",
          "enum" =>
            ~w(agents devices connections stillfail plugins skills tasks schedules websites)
        },
        "query" => @query
      },
      query: true
    },
    %{
      name: "cft_swarm_agent_configure",
      access: :write,
      idempotent: true,
      description: "Change an Agent Swarm Router agent's configuration (Swarm admins).",
      route: {"PATCH", "/orgs/{org}/projects/{swarm_id}/agents/{agent_id}"},
      properties: %{
        "org" => @org,
        "swarm_id" => @swarm_id,
        "agent_id" => %{"type" => "string"},
        "body" => %{
          "type" => "object",
          "description" =>
            "Fields to change, for example model settings, system_prompt or router_system_prompt."
        }
      },
      required: ["org", "swarm_id", "agent_id", "body"],
      body_fields: ["body"]
    },

    # Members and departments
    %{
      name: "cft_members_list",
      access: :read,
      idempotent: true,
      description: "Organization members, their roles and pending invites.",
      route: {"GET", "/orgs/{org}/members"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_member_invite",
      access: :write,
      additive: true,
      idempotent: false,
      description: "Invite a person to the organization (owners and admins).",
      route: {"POST", "/orgs/{org}/members"},
      properties: %{
        "org" => @org,
        "email" => %{"type" => "string"},
        "role" => %{"type" => "string", "enum" => ~w(owner admin member)}
      },
      required: ["org", "email"],
      body_fields: ~w(email role)
    },
    %{
      name: "cft_member_update",
      access: :write,
      idempotent: true,
      description: "Change a member's organization role (owners and admins).",
      route: {"PATCH", "/orgs/{org}/members/{user_id}"},
      properties: %{
        "org" => @org,
        "user_id" => %{"type" => "string"},
        "role" => %{"type" => "string", "enum" => ~w(owner admin member)}
      },
      required: ["org", "user_id", "role"],
      body_fields: ["role"]
    },
    %{
      name: "cft_member_remove",
      access: :destructive,
      idempotent: true,
      description: "Remove a member from the organization (owners and admins).",
      route: {"DELETE", "/orgs/{org}/members/{user_id}"},
      properties: %{"org" => @org, "user_id" => %{"type" => "string"}}
    },
    %{
      name: "cft_department_manage",
      access: :destructive,
      idempotent: false,
      description:
        "Create, rename or delete a department (owners; admins too without strict governance). Departments are listed by cft_swarms_list.",
      route:
        {:by, "action",
         %{
           "create" => {"POST", "/orgs/{org}/departments"},
           "update" => {"PATCH", "/orgs/{org}/departments/{department_id}"},
           "delete" => {"DELETE", "/orgs/{org}/departments/{department_id}"}
         }},
      properties: %{
        "org" => @org,
        "action" => %{"type" => "string", "enum" => ~w(create update delete)},
        "department_id" => %{
          "type" => "string",
          "description" => "Required for update and delete."
        },
        "name" => %{"type" => "string"},
        "targets" => %{"type" => "array", "description" => "Optional department targets."}
      },
      required: ["org", "action"],
      body_fields: ~w(name targets)
    },

    # Models, data policy, cross-Swarm asks, daily brief, Dreaming, plugins
    %{
      name: "cft_models_get",
      access: :read,
      idempotent: true,
      description: "The organization's AI model settings (owners and admins).",
      route: {"GET", "/orgs/{org}/settings/models"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_models_update",
      access: :write,
      idempotent: true,
      description: "Change the organization's AI model settings (owners and admins).",
      route: {"PUT", "/orgs/{org}/settings/models"},
      properties: %{
        "org" => @org,
        "body" => %{
          "type" => "object",
          "description" =>
            "Fields: default_router_model, default_task_model, allowed_models (as cft_models_get returns them)."
        }
      },
      required: ["org", "body"],
      body_fields: ["body"]
    },
    %{
      name: "cft_data_policy_get",
      access: :read,
      idempotent: true,
      description:
        "One Agent Swarm's data policy: memory writers, supervisors and inbound allow list.",
      route: {"GET", "/orgs/{org}/data-policy/{swarm_id}"},
      properties: %{"org" => @org, "swarm_id" => @swarm_id}
    },
    %{
      name: "cft_data_policy_update",
      access: :write,
      idempotent: true,
      description: "Change one part of an Agent Swarm's data policy.",
      route: {"PATCH", "/orgs/{org}/data-policy/{swarm_id}"},
      properties: %{
        "org" => @org,
        "swarm_id" => @swarm_id,
        "body" => %{
          "type" => "object",
          "description" =>
            "Exactly one of: memory_writers {restricted, writers}, supervisors [..], " <>
              "inbound_whitelist {restricted, members, deny_external?, departments?}."
        }
      },
      required: ["org", "swarm_id", "body"],
      body_fields: ["body"]
    },
    %{
      name: "cft_cross_swarm_asks_list",
      access: :read,
      idempotent: true,
      description: "Cross-Swarm asks sent to an Agent Swarm (its leads and org owners).",
      route: {"GET", "/orgs/{org}/projects/{swarm_id}/cross-swarm-asks"},
      properties: %{"org" => @org, "swarm_id" => @swarm_id, "query" => @query},
      query: true
    },
    %{
      name: "cft_cross_swarm_ask_decide",
      access: :write,
      idempotent: false,
      description: "Approve or reject a cross-Swarm ask.",
      route: {"POST", "/orgs/{org}/projects/{swarm_id}/cross-swarm-asks/{ask_id}/{decision}"},
      properties: %{
        "org" => @org,
        "swarm_id" => @swarm_id,
        "ask_id" => %{"type" => "string"},
        "decision" => %{"type" => "string", "enum" => ~w(approve reject)}
      }
    },
    %{
      name: "cft_daily_brief_get",
      access: :read,
      idempotent: true,
      description: "The organization's daily brief settings and members (owners and admins).",
      route: {"GET", "/orgs/{org}/daily-brief"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_daily_brief_update",
      access: :write,
      idempotent: true,
      description: "Change the daily brief settings (owners and admins).",
      route: {"PUT", "/orgs/{org}/daily-brief/settings"},
      properties: %{
        "org" => @org,
        "body" => %{
          "type" => "object",
          "description" =>
            "Settings as cft_daily_brief_get returns them, for example project_id and provider."
        }
      },
      required: ["org", "body"],
      body_fields: ["body"]
    },
    %{
      name: "cft_dreaming_get",
      access: :read,
      idempotent: true,
      description: "The offline Dreaming schedule (owners).",
      route: {"GET", "/orgs/{org}/dreaming"},
      properties: %{"org" => @org}
    },
    %{
      name: "cft_dreaming_update",
      access: :write,
      idempotent: true,
      description: "Change the offline Dreaming schedule (owners).",
      route: {"PUT", "/orgs/{org}/dreaming"},
      properties: %{
        "org" => @org,
        "enabled" => %{"type" => "boolean"},
        "period" => %{"type" => "string", "description" => "For example hourly, daily or weekly."}
      },
      body_fields: ~w(enabled period)
    },
    %{
      name: "cft_dreaming_skills_list",
      access: :read,
      idempotent: true,
      description: "Skill proposals from Dreaming (owners).",
      route: {"GET", "/orgs/{org}/dreaming-skills"},
      properties: %{"org" => @org, "query" => @query},
      query: true
    },
    %{
      name: "cft_dreaming_skill_decide",
      access: :destructive,
      idempotent: false,
      description: "Approve, reject or revoke a Dreaming Skill proposal (owners).",
      route: {"POST", "/orgs/{org}/dreaming-skills/{skill_id}/{decision}"},
      properties: %{
        "org" => @org,
        "skill_id" => %{"type" => "string"},
        "decision" => %{"type" => "string", "enum" => ~w(approve reject revoke)}
      }
    },
    %{
      name: "cft_plugins_list",
      access: :read,
      idempotent: true,
      description: "The organization's plugins.",
      route: {"GET", "/orgs/{org}/plugins"},
      properties: %{"org" => @org}
    }
  ]

  @api_call %{
    name: "cft_api_call",
    access: :destructive,
    idempotent: false,
    description:
      "Call any other Comma for Teams dashboard API route under /dashboard/api/v1 " <>
        "(for example meetings, triage, lark-triage, runners, tasks, model accounts, billing export). " <>
        "The same permissions apply as in the dashboard.",
    properties: %{
      "method" => %{"type" => "string", "enum" => @api_methods},
      "path" => %{
        "type" => "string",
        "description" =>
          "A path under /dashboard/api/v1/, or one relative to it such as /orgs/acme/runners."
      },
      "query" => @query,
      "body" => %{
        "type" => "object",
        "description" => "JSON body for POST, PUT, PATCH and DELETE."
      }
    },
    required: ["method", "path"]
  }

  @by_name Map.new([@api_call | @tools], &{&1.name, &1})

  # ── Public API ──────────────────────────────────────────────────────────

  @doc "The MCP tool definitions, in catalog order."
  @spec list() :: [map()]
  def list, do: Enum.map(@tools ++ [@api_call], &definition/1)

  @doc "The tool names."
  @spec names() :: [String.t()]
  def names, do: Enum.map(@tools ++ [@api_call], & &1.name)

  @doc """
  Whether a tool only reads (`:read`), writes (`:write`), or can remove,
  revoke or change billing (`:destructive`). A caller that asks a person to
  confirm writes confirms every tool that is not `:read`. The MCP
  `destructiveHint` is set on every non-`:read` tool except the purely
  additive ones (`cft_swarm_create`, `cft_member_invite`).
  """
  @spec access(String.t()) :: access() | nil
  def access(name) do
    case Map.fetch(@by_name, name) do
      {:ok, tool} -> tool.access
      :error -> nil
    end
  end

  @doc """
  The dashboard API request for a call of tool `name` with `args`.
  `{:error, :unknown_tool}` for a name not in the catalog and
  `{:error, {:invalid_params, message}}` for arguments it cannot use.
  """
  @spec request(String.t(), map()) ::
          {:ok, request()} | {:error, :unknown_tool | {:invalid_params, String.t()}}
  def request(name, args) when is_binary(name) and is_map(args) do
    case Map.fetch(@by_name, name) do
      {:ok, %{name: "cft_api_call"} = tool} -> with :ok <- check(tool, args), do: api_call(args)
      {:ok, tool} -> with :ok <- check(tool, args), do: tool_request(tool, args)
      :error -> {:error, :unknown_tool}
    end
  end

  def request(_name, _args), do: {:error, :unknown_tool}

  # ── Definitions ─────────────────────────────────────────────────────────

  defp definition(tool) do
    %{
      "name" => tool.name,
      "description" => tool.description,
      "inputSchema" => %{
        "type" => "object",
        "properties" => tool.properties,
        "required" => required(tool),
        "additionalProperties" => false
      },
      "annotations" => %{
        "readOnlyHint" => tool.access == :read,
        "destructiveHint" => destructive?(tool),
        "idempotentHint" => tool.idempotent,
        "openWorldHint" => false
      }
    }
  end

  # MCP `destructiveHint`: every write that can overwrite or remove existing
  # state. Only a purely additive write (it creates something new) is not.
  defp destructive?(%{access: :read}), do: false
  defp destructive?(tool), do: not Map.get(tool, :additive, false)

  # Path arguments are required unless the tool says otherwise.
  defp required(%{required: required}), do: required

  defp required(%{route: {_method, template}}), do: template_vars(template)

  defp required(_tool), do: []

  defp template_vars(template) do
    ~r/\{([a-z_]+)\}/
    |> Regex.scan(template, capture: :all_but_first)
    |> List.flatten()
  end

  # ── Argument checks ─────────────────────────────────────────────────────

  defp check(tool, args) do
    with :ok <- check_known(tool, args),
         :ok <- check_required(tool, args) do
      check_types(tool, args)
    end
  end

  defp check_known(tool, args) do
    case Enum.reject(Map.keys(args), &Map.has_key?(tool.properties, &1)) do
      [] -> :ok
      [key | _] -> invalid("Unknown argument: #{key}")
    end
  end

  defp check_required(tool, args) do
    case Enum.find(required(tool), &(not Map.has_key?(args, &1))) do
      nil -> :ok
      key -> invalid("Missing required argument: #{key}")
    end
  end

  defp check_types(tool, args) do
    Enum.reduce_while(args, :ok, fn {key, value}, :ok ->
      schema = Map.fetch!(tool.properties, key)

      if valid?(schema, value),
        do: {:cont, :ok},
        else: {:halt, invalid("Invalid argument: #{key}")}
    end)
  end

  defp valid?(%{"enum" => values}, value), do: value in values
  defp valid?(%{"type" => "string"}, value), do: is_binary(value) and value != ""
  defp valid?(%{"type" => "boolean"}, value), do: is_boolean(value)
  defp valid?(%{"type" => "array"}, value), do: is_list(value)

  defp valid?(%{"type" => "object", "additionalProperties" => _}, value),
    do: is_map(value) and Enum.all?(value, fn {_k, v} -> scalar?(v) end)

  defp valid?(%{"type" => "object"}, value), do: is_map(value)

  defp scalar?(value), do: is_binary(value) or is_number(value) or is_boolean(value)

  defp invalid(message), do: {:error, {:invalid_params, message}}

  # ── Requests ────────────────────────────────────────────────────────────

  defp tool_request(tool, args) do
    with {:ok, method, template} <- route(tool.route, args),
         {:ok, path} <- fill(template, args) do
      {:ok,
       %{
         method: method,
         target: with_query(@api_prefix <> path, if(tool[:query], do: args["query"])),
         body: request_body(method, Map.get(tool, :body_fields, []), args)
       }}
    end
  end

  defp route({method, template}, _args), do: {:ok, method, template}

  defp route({:by, key, routes}, args) do
    {method, template} = Map.fetch!(routes, Map.fetch!(args, key))
    {:ok, method, template}
  end

  # Each argument fills one path segment, percent-encoded so that it stays
  # one segment: the router decodes it back to the argument.
  defp fill(template, args) do
    Enum.reduce_while(template_vars(template), {:ok, template}, fn var, {:ok, path} ->
      case args do
        %{^var => value} when is_binary(value) and value != "" ->
          {:cont, {:ok, String.replace(path, "{#{var}}", encode_segment(value))}}

        _missing ->
          {:halt, invalid("Missing required argument: #{var}")}
      end
    end)
  end

  defp encode_segment(value), do: URI.encode(value, &URI.char_unreserved?/1)

  defp request_body("GET", _fields, _args), do: nil

  defp request_body(_method, fields, args) do
    body =
      Enum.reduce(fields, %{}, fn
        "body", acc ->
          Map.merge(Map.get(args, "body", %{}), acc)

        field, acc ->
          if Map.has_key?(args, field), do: Map.put(acc, field, args[field]), else: acc
      end)

    if body == %{} and fields == [], do: nil, else: body
  end

  defp with_query(path, query) when is_map(query) and map_size(query) > 0,
    do: path <> "?" <> URI.encode_query(query)

  defp with_query(path, _query), do: path

  # ── cft_api_call ────────────────────────────────────────────────────────

  defp api_call(%{"method" => method, "path" => path} = args) do
    with {:ok, path, query} <- api_path(path) do
      query =
        [query, encode_query(args["query"])]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("&")

      target = if query == "", do: path, else: path <> "?" <> query

      body =
        cond do
          method == "GET" -> nil
          is_map(args["body"]) -> args["body"]
          method == "DELETE" -> nil
          true -> %{}
        end

      {:ok, %{method: method, target: target, body: body}}
    end
  end

  defp encode_query(query) when is_map(query) and map_size(query) > 0,
    do: URI.encode_query(query)

  defp encode_query(_query), do: nil

  # The path stays under /dashboard/api/v1/: no scheme or host, no `..`
  # segment, backslash, NUL, control character or fragment. A path that does
  # not start with the prefix is taken as relative to it. The path and query
  # are split by `URI.parse/1`, and the router decodes the segments, as for an
  # HTTP request.
  defp api_path(path) do
    cond do
      byte_size(path) > @max_path_bytes ->
        invalid("path is too long")

      not String.starts_with?(path, "/") or String.starts_with?(path, "//") ->
        invalid("path must start with /dashboard/api/v1/")

      String.contains?(path, ["\\", "#"]) or String.match?(path, ~r/[\x00-\x20\x7f]/) ->
        invalid("path has a character that is not allowed")

      true ->
        path
        |> prefixed()
        |> URI.parse()
        |> scoped()
    end
  end

  defp prefixed(path) do
    if String.starts_with?(path, @api_prefix <> "/"), do: path, else: @api_prefix <> path
  end

  defp scoped(%URI{scheme: nil, host: nil, path: path, query: query} = _uri)
       when is_binary(path) do
    segments = String.split(path, "/")

    cond do
      Enum.any?(segments, &(&1 in [".", ".."])) ->
        invalid("path must not contain . or .. segments")

      not String.starts_with?(path, @api_prefix <> "/") or path == @api_prefix <> "/" ->
        invalid("path must be under /dashboard/api/v1/")

      true ->
        {:ok, path, query}
    end
  end

  defp scoped(_uri), do: invalid("path must be under /dashboard/api/v1/")
end
