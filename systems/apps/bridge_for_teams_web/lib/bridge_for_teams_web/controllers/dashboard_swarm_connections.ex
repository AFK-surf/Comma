defmodule BridgeForTeamsWeb.DashboardSwarmConnections do
  @feishu_app_limit 50

  @moduledoc """
  Builds the Agent Swarm Connections page payload and applies its writes for
  `DashboardAPIController`: the messaging channels (Feishu and Slack connects
  with their Run checks, and Signal chats), the third-party accounts
  (managed OAuth and Composio toolkits), and the Tailscale network.

  The page is one read with a fixed number of database queries and Salix
  calls, whatever the number of connects, agents or accounts: the caller's
  organization role, the organization's bot-enabled Feishu apps (up to
  #{@feishu_app_limit}), the router agent and the org's model choices (a
  Slack connection delivers to the Router, or makes each new thread a Task
  that runs a chosen model or the swarm's default Task model), and one
  Salix call each for the IM
  connects, the Slack manifest, the group, Signal, the OAuth platforms, the
  OAuth accounts, the Composio accounts and the Tailscale network.
  Each section has its own `status` (`ok`, `preparing` or `unavailable`), so
  one runtime failure does not hide the others.

  Feishu and Slack Run checks record their result for the Health page's
  Delivery signal. A failed recording still returns the checks, with a
  warning.

  Showing at least one connected OAuth account marks the caller's onboarding
  connect step done, as the LiveView page did.

  Every swarm member reads the page; every write is for swarm admins. A
  refused write records a denied audit entry, as the LiveView page did.
  """
  use Gettext, backend: BridgeForTeamsWeb.Gettext

  alias BridgeForTeams.{
    GroupCoverage,
    Agents,
    FeishuAppBindings,
    Models,
    LarkRunChecks,
    LarkScopes,
    Memberships,
    Observability,
    Onboarding,
    ProjectComposioConnections,
    ProjectIMConnects,
    ProjectOAuthConnections,
    ProjectSignal,
    ProjectTailnet,
    ProviderScopes,
    RunChecks,
    UserOnboardings
  }

  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.Agent
  alias BridgeForTeamsWeb.DashboardSwarmStillfail

  @signal_binding_limit 100
  @app_name_limit 100
  @slack_create_app_base "https://api.slack.com/apps"
  @slack_fields ~w(app_name app_id client_id client_secret signing_secret inbound_agent_id inbound_tasks)
  @slack_config_token_fields ~w(config_token app_name inbound_agent_id inbound_tasks)
  @member_scopes ~w(organization external)
  @grant_days [1, 7, 30]

  # ---- Reads ----

  @doc "The page: messaging (Feishu, Slack, QQ), Signal, OAuth accounts and Composio toolkits."
  def page(org, user, project, role) do
    org_role =
      case Memberships.org_role(org.id, user.id) do
        {:ok, org_role} -> org_role
        _other -> nil
      end

    {:ok,
     %{
       "project" => public_project(project, role),
       "org_admin" => org_role in ~w(owner admin),
       "messaging" => messaging(org, project),
       "group_coverage" => if(role == "admin", do: GroupCoverage.connections(org, project)),
       "signal" => signal(org, project),
       "accounts" => accounts(org, user, project),
       "composio" => composio(org, project),
       "tailnet" => tailnet(org, project, role),
       "monoid" => DashboardSwarmStillfail.monoid_summary(org, user, project, role)
     }}
  end

  @doc "The Slack App Manifest for `app_name`; nil when Salix cannot build it."
  def slack_manifest(params) do
    name = String.slice(text(params["app_name"]) || "", 0, @app_name_limit)
    {:ok, %{"manifest" => manifest(name)}}
  end

  defp messaging(org, project) do
    case ProjectIMConnects.list_project_connects(org.id, project.id, nil) do
      {:ok, connects} ->
        router_id = router_agent_id(project)
        router = router_agent(project, router_id)
        feishu = Enum.filter(connects, &(&1["provider"] == "feishu"))
        slack = Enum.filter(connects, &(&1["provider"] == "slack"))
        qq = Enum.filter(connects, &(&1["provider"] == "qq"))
        lark = Enum.filter(connects, &(&1["provider"] == "lark"))
        telegram = Enum.filter(connects, &(&1["provider"] == "telegram"))
        wecom = Enum.filter(connects, &(&1["provider"] == "wecom"))

        %{
          "status" => "ok",
          "feishu" => feishu(org, feishu, router),
          "slack" => slack(org, project, slack, router, router_id),
          "qq" => qq(qq, router),
          "lark" => lark(lark, router),
          "telegram" => telegram(org, project, telegram, router),
          "wecom" => wecom(wecom, router)
        }

      {:error, reason} ->
        %{
          "status" => section_status(reason),
          "feishu" => nil,
          "slack" => nil,
          "qq" => nil,
          "lark" => nil,
          "telegram" => nil,
          "wecom" => nil
        }
    end
  end

  # The org's bot-enabled, secret-configured Feishu apps, oldest first (one
  # per department bot). Salix sources the bot secret from its tenant store
  # by app id, so a connect names only the app.
  defp feishu(org, connects, router) do
    apps = FeishuAppBindings.list_configured_bot_bindings(org.id, limit: @feishu_app_limit)

    %{
      "apps" => Enum.map(apps, &%{"app_id" => &1.app_id, "name" => &1.display_name || &1.app_id}),
      "connects" => Enum.map(connects, &feishu_connect/1),
      "route" => feishu_route(connects, router)
    }
  end

  defp feishu_connect(connect) do
    %{
      "connect_id" => connect["connect_id"],
      "status" => connect["status"] || "configured",
      "disabled" => not is_nil(connect["disabled_at"]),
      "app_id" => connect["app_id"],
      "webhook_url" => display_webhook_url(connect),
      "app_secret_configured" => connect["app_secret_configured"] == true,
      "verification_token_configured" => connect["verification_token_configured"] == true,
      "encrypt_key_configured" => connect["encrypt_key_configured"] == true,
      "events" => connect["events"] || "webhook",
      "missing_scopes" => List.wrap(connect["missing_scopes"]),
      "updated_at" => iso_timestamp(connect["updated_at"])
    }
    |> Map.merge(member_fields(connect))
    |> Map.merge(audience_exemption_fields(connect))
  end

  # Whether a Feishu group message reaches this swarm: an active connect and
  # the group's router. A runtime failure reads as unknown, never as missing.
  defp feishu_route(connects, router) do
    connect = Enum.find(connects, &is_nil(&1["disabled_at"])) || List.first(connects)

    {router, error} =
      case {connect, router} do
        {nil, _router} -> {nil, nil}
        {_connect, {:ok, agent}} -> {agent, nil}
        {_connect, {:error, reason}} -> {nil, reason}
      end

    status =
      cond do
        is_nil(connect) -> "not_connected"
        connect["disabled_at"] -> "disabled"
        error -> "unknown"
        is_nil(router) -> "missing_router"
        true -> "ready"
      end

    %{
      "status" => status,
      "connect_id" => connect && connect["connect_id"],
      "router" => router && (router.salix["name"] || router.salix_agent_id)
    }
  end

  # The swarm's QQ bots. Each connect holds its own bot credentials; the page
  # shows the callback address to save in the QQ bot console.
  defp qq(connects, router) do
    %{
      "connects" =>
        Enum.map(connects, fn connect ->
          %{
            "connect_id" => connect["connect_id"],
            "status" => connect["status"] || "configured",
            "disabled" => not is_nil(connect["disabled_at"]),
            "app_id" => connect["app_id"],
            "bot_name" => text(connect["bot_username"]),
            "webhook_url" => display_webhook_url(connect),
            "app_secret_configured" => connect["app_secret_configured"] == true,
            # The shortcuts of the bot's command menu, and whether QQ took the
            # menu in private chats and in groups.
            "command_menu" => List.wrap(connect["command_menu"]),
            "command_menu_sync" =>
              if(is_map(connect["command_menu_sync"]),
                do: connect["command_menu_sync"],
                else: %{}
              ),
            "updated_at" => iso_timestamp(connect["updated_at"])
          }
        end),
      "route" => feishu_route(connects, router)
    }
  end

  # The swarm's WeCom AI bots. Each connect holds its bot's Bot ID and
  # Secret; Salix holds the bot's long connection, so there is nothing to
  # paste back into WeCom.
  defp wecom(connects, router) do
    %{
      "connects" =>
        Enum.map(connects, fn connect ->
          %{
            "connect_id" => connect["connect_id"],
            "status" => connect["status"] || "configured",
            "disabled" => not is_nil(connect["disabled_at"]),
            "bot_id" => connect["app_id"],
            # The long connection is subscribed now, somewhere in the cluster.
            "online" => connect["socket_online"] == true,
            "secret_configured" => connect["app_secret_configured"] == true,
            "updated_at" => iso_timestamp(connect["updated_at"])
          }
        end),
      "route" => feishu_route(connects, router)
    }
  end

  # The swarm's Telegram bots. Each serves the chats an admin allows, picked
  # from the ones its bot has been added to.
  defp telegram(org, project, connects, router) do
    %{
      "connects" =>
        Enum.map(connects, fn connect ->
          %{
            "connect_id" => connect["connect_id"],
            "status" => connect["status"] || "configured",
            "disabled" => not is_nil(connect["disabled_at"]),
            "bot_name" => text(connect["bot_username"]),
            "reads_all_group_messages" => connect["can_read_all_group_messages"] == true,
            "chats" => telegram_chats(org, project, connect),
            "trusted_internal_chat_ids" => List.wrap(connect["trusted_internal_chat_ids"]),
            "updated_at" => iso_timestamp(connect["updated_at"])
          }
        end),
      "route" => feishu_route(connects, router)
    }
  end

  # An allowed chat stays on the page when its record is missing or unreadable:
  # the list is what the bot serves. The response sanitizer redacts a `chat_id`
  # key, and an admin needs the id here, so it goes out as `id`.
  defp telegram_chats(org, project, connect) do
    allowed = List.wrap(connect["allowed_chat_ids"])

    noted =
      case ProjectIMConnects.list_project_telegram_chats(org, project, connect["connect_id"]) do
        {:ok, chats} -> chats
        {:error, _reason} -> []
      end

    known = Map.new(noted, &{&1["chat_id"], &1})

    (allowed ++ Enum.map(noted, & &1["chat_id"]))
    |> Enum.uniq()
    |> Enum.map(fn chat_id ->
      chat = known[chat_id] || %{}

      %{
        "id" => chat_id,
        "title" => text(chat["title"]) || text(chat["username"]),
        "type" => text(chat["chat_type"]),
        "allowed" => chat_id in allowed
      }
    end)
  end

  # The swarm's Lark apps. Each connect holds its own app credentials; the
  # page shows the request URL to save in the Lark Developer Console.
  defp lark(connects, router) do
    %{
      "connects" =>
        Enum.map(connects, fn connect ->
          %{
            "connect_id" => connect["connect_id"],
            "status" => connect["status"] || "configured",
            "disabled" => not is_nil(connect["disabled_at"]),
            "app_id" => connect["app_id"],
            "app_name" => text(connect["app_name"]),
            "webhook_url" => display_webhook_url(connect),
            "app_secret_configured" => connect["app_secret_configured"] == true,
            "verification_token_configured" => connect["verification_token_configured"] == true,
            "encrypt_key_configured" => connect["encrypt_key_configured"] == true,
            "events" => connect["events"] || "webhook",
            "missing_scopes" => List.wrap(connect["missing_scopes"]),
            "updated_at" => iso_timestamp(connect["updated_at"])
          }
          |> Map.merge(member_fields(connect))
          |> Map.merge(audience_exemption_fields(connect))
        end),
      "route" => feishu_route(connects, router),
      # The JSON for the batch import of the Lark Developer Console.
      "scope_json" => LarkScopes.import_json()
    }
  end

  # A connection delivers to the Router, or binds each new Slack thread to a
  # Task (`inbound_tasks`) that runs the model it names or, without one, the
  # swarm's default Task model. Workers are retired: a connection still bound
  # to one shows it, and the create form offers the Router and Tasks only.
  defp slack(org, project, connects, router, router_id) do
    app_name = default_slack_app_name(project)
    agents = if match?({:ok, %Agent{}}, router), do: [elem(router, 1)], else: []
    catalog = Models.catalog()
    offered = org_models(org, catalog)
    served = Models.servable(org)

    %{
      "app_name" => app_name,
      "manifest" => manifest(app_name),
      "inbound_agents" => inbound_agents(agents),
      "inbound_agents_truncated" => false,
      "default_inbound_agent_id" =>
        case router_id do
          {:ok, id} -> id
          _error -> nil
        end,
      "task_models" =>
        org |> Models.offered(catalog, served, &paid_label/1) |> task_model_options(),
      "connects" => Enum.map(connects, &slack_connect(&1, agents, {offered, served}))
    }
  end

  defp slack_connect(connect, agents, models) do
    %{
      "connect_id" => connect["connect_id"],
      "app_name" => text(connect["app_name"]),
      "bot_username" => text(connect["bot_username"]),
      "installed" => (connect["oauth_completed_at"] || 0) > 0,
      "disabled" => not is_nil(connect["disabled_at"]),
      "workspace" => text(connect["workspace_name"]) || text(connect["workspace_id"]),
      "inbound" => if(is_map(connect["inbound_tasks"]), do: "tasks", else: "agent"),
      "inbound_agent" => inbound_label(connect, agents, models),
      "install_url" => web_url(connect["oauth_url"]),
      "client_secret_configured" => connect["client_secret_configured"] == true,
      "signing_secret_configured" => connect["signing_secret_configured"] == true,
      "auto_join_public_channels" => connect["auto_join_public_channels"] != false,
      "updated_at" => iso_timestamp(connect["updated_at"])
    }
    |> Map.merge(member_fields(connect))
    |> Map.merge(audience_exemption_fields(connect))
  end

  defp audience_exemption_fields(connect) do
    %{
      "trusted_internal_chat_ids" => List.wrap(connect["trusted_internal_chat_ids"]),
      "trusted_external_user_ids" => List.wrap(connect["trusted_external_user_ids"])
    }
  end

  # Whose people the connect's people are: `"organization"` (its workspace's
  # or tenant's own members) or `"external"` (only the people granted by name).
  defp member_fields(connect) do
    %{
      "member_scope" =>
        if(connect["member_scope"] == "external", do: "external", else: "organization"),
      "member_grants" =>
        connect["member_grants"]
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.map(
          &%{
            "subject" => &1["subject"],
            "name" => &1["name"],
            "email" => &1["email"],
            "expires_at" => &1["expires_at"],
            "granted_at" => &1["granted_at"]
          }
        )
    }
  end

  # A model no enabled account serves is named so: each of its Tasks stops.
  defp inbound_label(%{"inbound_tasks" => %{} = tasks}, _agents, {offered, served}) do
    case tasks["model"] do
      %{} = model ->
        label = Models.option(model, offered)["label"]

        if Models.served?(Models.normalize(model), served),
          do: gettext("Tasks · %{model}", model: label),
          else: gettext("Tasks · %{model}; no enabled account serves it", model: label)

      _default ->
        gettext("Tasks · default Task model")
    end
  end

  defp inbound_label(connect, agents, _models),
    do: agent_label(connect["inbound_agent_id"], agents)

  # The models a connection bound to Tasks may run: the swarm's default Task
  # model (key ""), then the org's offered choices that an account serves.
  defp task_model_options(offered) do
    [
      %{"key" => "", "choice" => nil, "label" => gettext("Default Task model")}
      | Enum.map(offered, &Map.take(&1, ~w(key choice label)))
    ]
  end

  defp paid_label(option),
    do: gettext("%{model} (pay-per-use)", model: option["label"])

  defp org_models(org, catalog) do
    case Models.allowed(org, catalog) do
      {:ok, options} -> options
      {:error, _reason} -> []
    end
  end

  defp inbound_agents(agents) do
    for agent <- agents,
        agent.role == "router",
        Agent.active?(agent),
        present?(agent.salix_agent_id),
        do: %{"id" => agent.salix_agent_id, "label" => agent_name(agent)}
  end

  defp agent_label(nil, _agents), do: nil

  defp agent_label(id, agents) do
    case Enum.find(agents, &(&1.salix_agent_id == id)) do
      nil -> id
      agent -> agent_name(agent)
    end
  end

  defp agent_name(agent) do
    [agent.salix["name"] || agent.salix_agent_id, agent.role]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp router_agent(project, {:ok, id}), do: Agents.get_project_agent(project.id, id)
  defp router_agent(_project, error), do: error

  # The group's current router (`router_agent_id` is an agent's
  # `salix_agent_id`).
  defp router_agent_id(project) do
    client = Client.impl()

    if function_exported?(client, :get_group, 1) do
      case client.get_group(project.salix_group_id) do
        {:ok, group} -> {:ok, group["router_agent_id"]}
        {:error, reason} -> {:error, reason}
        other -> {:error, other}
      end
    else
      {:error, :get_group_unavailable}
    end
  end

  # The Slack bot's name defaults to the swarm's name, so it is recognizable
  # in the workspace without typing.
  defp default_slack_app_name(project) do
    case text(project.name) do
      nil -> "Comma"
      name -> name
    end
  end

  # Slack pre-fills "Create New App → From a manifest" from `manifest_json`.
  defp manifest(app_name) do
    case ProjectIMConnects.slack_manifest(app_name) do
      {:ok, %{"manifest" => manifest} = payload} ->
        %{
          "json" => Jason.encode!(manifest, pretty: true),
          "create_url" =>
            @slack_create_app_base <>
              "?" <> URI.encode_query(new_app: "1", manifest_json: Jason.encode!(manifest)),
          "redirect_url" => payload["redirect_url"],
          "events_url" => payload["events_url"],
          "interactions_url" => payload["interactions_url"]
        }

      _other ->
        nil
    end
  end

  # The webhook address to paste into Feishu: only its `app_id` query stays,
  # so no credential in the stored address is shown.
  defp display_webhook_url(%{"webhook_url" => url} = connect) when is_binary(url) and url != "" do
    uri = URI.parse(url)
    app_id = text(connect["app_id"]) || URI.decode_query(uri.query || "")["app_id"]
    query = if app_id, do: URI.encode_query(%{"app_id" => app_id})
    URI.to_string(%{uri | query: query})
  rescue
    _malformed -> nil
  end

  defp display_webhook_url(_connect), do: nil

  # The project's Signal chats (docs/messaging-voice.md); a runtime failure,
  # or a Salix client without Signal, makes only this section unavailable.
  defp signal(org, project) do
    case ProjectSignal.status(org, project) do
      {:ok, %{} = status} ->
        bindings = List.wrap(status["bindings"])

        %{
          "status" => "ok",
          "number" => get_in(status, ["account", "e164"]),
          "bindings" =>
            bindings |> Enum.take(@signal_binding_limit) |> Enum.map(&signal_binding/1),
          "bindings_truncated" => length(bindings) > @signal_binding_limit
        }

      _error ->
        %{
          "status" => "unavailable",
          "number" => nil,
          "bindings" => [],
          "bindings_truncated" => false
        }
    end
  end

  # Only swarm admins see the login link: whoever opens it adds the swarm's
  # node to their tailnet.
  defp tailnet(org, project, role) do
    case ProjectTailnet.status(org, project) do
      {:ok, %{} = status} ->
        status
        |> Map.take(
          ~w(enabled state approved login_url tailnet node_name login_name node_tags addresses key_expiry error settings updated_at)
        )
        |> Map.put("status", "ok")
        |> then(&if(role == "admin", do: &1, else: Map.delete(&1, "login_url")))

      _error ->
        %{"status" => "unavailable"}
    end
  end

  defp signal_binding(binding) do
    %{
      "binding_id" => binding["binding_id"],
      "display_name" => text(binding["display_name"]),
      "kind" => if(binding["kind"] == "group", do: "group", else: "person"),
      "number" => binding["number"]
    }
  end

  defp accounts(org, user, project) do
    available = ProjectOAuthConnections.list_available_providers(org.id)
    connections = ProjectOAuthConnections.list_connections(org.id, project.id)

    case {available, connections} do
      {{:ok, providers}, {:ok, connections}} ->
        if connections != [], do: :ok = Onboarding.observe_connected(org.id, user.id)

        %{
          "status" => "ok",
          "connections" => Enum.map(connections, &oauth_connection/1),
          "providers" =>
            Enum.map(providers, fn app ->
              %{
                "provider" => app["provider"],
                "ready" => ProjectOAuthConnections.provider_authorization_ready?(app)
              }
            end)
        }

      {available, connections} ->
        reason =
          Enum.find_value([connections, available], :unavailable, fn
            {:error, reason} -> reason
            _ok -> nil
          end)

        %{"status" => section_status(reason), "connections" => [], "providers" => []}
    end
  end

  defp oauth_connection(connection) do
    %{
      "binding_id" => connection["binding_id"],
      "provider" => connection["provider"],
      "alias" => text(connection["alias"]),
      "account" =>
        text(connection["provider_account_name"]) || text(connection["provider_account_id"]),
      "scopes" => Enum.filter(List.wrap(connection["scopes"]), &is_binary/1),
      "status" => connection["status"] || "active",
      "enabled" => Map.get(connection, "enabled", true) != false,
      # A secret's field names; the values never leave Salix.
      "fields" => for(%{"name" => name} <- List.wrap(connection["fields"]), do: name)
    }
  end

  # Composio readiness is org-wide (one API key), so it degrades on its own.
  defp composio(org, project) do
    {configured, connections, status} =
      if ProjectComposioConnections.configured?(org.id) do
        case ProjectComposioConnections.list_connections(org.id, project.id) do
          {:ok, connections} -> {true, connections, "ok"}
          {:error, :not_configured} -> {false, [], "ok"}
          {:error, _reason} -> {true, [], "unavailable"}
        end
      else
        {false, [], "ok"}
      end

    %{
      "status" => status,
      "configured" => configured,
      "toolkits" =>
        Enum.map(ProjectComposioConnections.toolkits(), fn toolkit ->
          account =
            Enum.find(connections, fn account ->
              ProjectComposioConnections.connection_toolkit(account) == toolkit and
                ProjectComposioConnections.connection_active?(account)
            end)

          %{"toolkit" => toolkit, "account_id" => account && text(account["id"])}
        end)
    }
  end

  # ---- Writes: messaging ----

  @doc "Connect an org Feishu app to this swarm; the secrets stay in Salix."
  def create_feishu(org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.feishu.created"),
         {:ok, scope} <- create_member_scope(params) do
      app_id = text(params["app_id"])
      binding = app_id && FeishuAppBindings.get_binding_for_app(org.id, app_id)
      fallback = (binding && (binding.display_name || binding.app_id)) || "Comma"

      attrs = %{
        "app_id" => app_id,
        "app_name" => text(params["app_name"]) || fallback,
        "member_scope" => scope
      }

      case ProjectIMConnects.create_project_connect(
             org.id,
             project.id,
             "feishu",
             attrs,
             audit_opts(user)
           ) do
        # A resubmitted app refreshes the existing connect; say which happened.
        {:ok, %{"action" => "resynced"}} ->
          {:ok,
           %{
             "notice" =>
               gettext(
                 "Reused the existing Feishu connect and refreshed its credentials from the org app."
               )
           }}

        {:ok, _connect} ->
          {:ok, %{"notice" => gettext("Feishu webhook connect ready.")}}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  @doc """
  Connect a Lark app's bot to this swarm with the app's App ID, App Secret and
  the Verification Token or Encrypt Key of its event subscription.
  """
  def create_lark(org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.lark.created"),
         {:ok, scope} <- create_member_scope(params) do
      attrs =
        ~w(app_id app_secret verification_token encrypt_key)
        |> Map.new(&{&1, text(params[&1])})
        |> Map.put("member_scope", scope)

      cond do
        is_nil(attrs["verification_token"]) and is_nil(attrs["encrypt_key"]) ->
          {:error, 422, "missing_credentials",
           gettext(
             "Enter the Verification Token or the Encrypt Key of the Lark app. Lark signs events with them."
           ), %{"fields" => ["verification_token"]}}

        true ->
          case ProjectIMConnects.create_project_connect(
                 org.id,
                 project.id,
                 "lark",
                 attrs,
                 audit_opts(user)
               ) do
            {:ok, %{"action" => "resynced"}} ->
              {:ok, %{"notice" => gettext("Updated the Lark app's credentials.")}}

            {:ok, _connect} ->
              {:ok,
               %{
                 "notice" =>
                   gettext(
                     "Lark app connected. Save the request URL in the Lark Developer Console."
                   )
               }}

            {:error, :provider_app_in_use} ->
              {:error, 409, "provider_app_in_use",
               gettext(
                 "This Lark app is already connected to another Agent Swarm. One Lark app serves one Agent Swarm; delete the existing connect or use a different app."
               ), %{}}

            {:error, :connect_rejected} ->
              {:error, 422, "connect_rejected",
               gettext(
                 "Lark rejected these credentials. Check the App ID and App Secret, and that the app has the Bot capability and a published version."
               ), %{}}

            {:error, reason} ->
              im_error(reason)
          end
      end
    end
  end

  @registration_max_age_s 3_600

  @doc """
  Begin making a Lark app by a scan for this swarm. The answer carries the
  link to show as a QR code, how often to ask, and `registration`: the
  device code and platform, encrypted with the endpoint's secret, which the
  page sends back to `poll_lark_registration/5`.
  """
  def begin_lark_registration(org, user, project, role, params \\ %{}),
    do: begin_registration("lark", org, user, project, role, params)

  @doc "Begin making a Feishu app by a scan for this swarm, as `begin_lark_registration/4`."
  def begin_feishu_registration(org, user, project, role, params \\ %{}),
    do: begin_registration("feishu", org, user, project, role, params)

  @doc """
  Ask once whether the scan made the app. `state` is `pending` (ask again
  after `interval_s`, with the new `registration`), `connected`, `denied`,
  `expired` or `failed`.
  """
  def poll_lark_registration(org, user, project, role, params),
    do: poll_registration("lark", org, user, project, role, params)

  @doc "Ask once whether the scan made the Feishu app, as `poll_lark_registration/5`."
  def poll_feishu_registration(org, user, project, role, params),
    do: poll_registration("feishu", org, user, project, role, params)

  defp begin_registration(provider, org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.#{provider}.created") do
      case begin_scan(provider, org.id, project.id, nonblank_id(params["connect_id"])) do
        {:ok, begun} ->
          {:ok,
           %{
             "url" => begun.url,
             "interval_s" => begun.interval_s,
             "expires_in_s" => begun.expires_in_s,
             "registration" => seal_registration(provider, begun.domain, begun.device_code)
           }}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  defp poll_registration(provider, org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.#{provider}.created"),
         {:ok, scope} <- create_member_scope(params) do
      opts = [member_scope: scope] ++ audit_opts(user)

      case unseal_registration(provider, params["registration"]) do
        {:ok, domain, code} ->
          case finish_scan(provider, org.id, project.id, domain, code, opts) do
            {:ok, connect} ->
              {:ok,
               %{
                 "state" => "connected",
                 "app_id" => connect["app_id"],
                 "notice" => connected_notice(provider)
               }}

            {kind, next} when kind in [:pending, :slow_down] ->
              {:ok,
               %{
                 "state" => "pending",
                 "slow_down" => kind == :slow_down,
                 "registration" => seal_registration(provider, next, code)
               }}

            {:error, :denied} ->
              {:ok, %{"state" => "denied"}}

            {:error, :expired} ->
              {:ok, %{"state" => "expired"}}

            {:error, :provider_app_in_use} ->
              {:error, 409, "provider_app_in_use", app_in_use(provider), %{}}

            {:error, reason} when is_binary(reason) ->
              {:ok, %{"state" => "failed", "error" => reason}}

            {:error, reason} ->
              im_error(reason)
          end

        :error ->
          {:ok, %{"state" => "expired"}}
      end
    end
  end

  defp begin_scan("lark", org_id, project_id, connect_id),
    do: ProjectIMConnects.begin_lark_registration(org_id, project_id, connect_id)

  defp begin_scan("feishu", org_id, project_id, connect_id),
    do: ProjectIMConnects.begin_feishu_registration(org_id, project_id, connect_id)

  defp nonblank_id(id) when is_binary(id) and id != "", do: id
  defp nonblank_id(_id), do: nil

  defp finish_scan("lark", org_id, project_id, domain, code, opts),
    do: ProjectIMConnects.finish_lark_registration(org_id, project_id, domain, code, opts)

  defp finish_scan("feishu", org_id, project_id, domain, code, opts),
    do: ProjectIMConnects.finish_feishu_registration(org_id, project_id, domain, code, opts)

  defp connected_notice("lark"), do: gettext("Lark app made and connected.")
  defp connected_notice("feishu"), do: gettext("Feishu app made and connected.")

  defp app_in_use("lark"),
    do: gettext("This Lark app is already connected to another Agent Swarm.")

  defp app_in_use("feishu"),
    do: gettext("This Feishu app is already connected to another Agent Swarm.")

  # Each platform seals with its own salt, so a registration of one is never
  # finished as the other.
  defp registration_salt(provider), do: "bft/#{provider}/registration/v1"

  defp seal_registration(provider, domain, code),
    do:
      Plug.Crypto.encrypt(
        BridgeForTeamsWeb.DashboardEndpoint.config(:secret_key_base),
        registration_salt(provider),
        [domain, code]
      )

  defp unseal_registration(provider, sealed) when is_binary(sealed) do
    case Plug.Crypto.decrypt(
           BridgeForTeamsWeb.DashboardEndpoint.config(:secret_key_base),
           registration_salt(provider),
           sealed,
           max_age: @registration_max_age_s
         ) do
      {:ok, [domain, code]} when is_binary(domain) and is_binary(code) -> {:ok, domain, code}
      _ -> :error
    end
  end

  defp unseal_registration(_provider, _sealed), do: :error

  @doc "Connect a QQ bot to this swarm with the bot's AppID and AppSecret."
  def create_qq(org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.qq.created") do
      attrs = %{"app_id" => text(params["app_id"]), "app_secret" => text(params["app_secret"])}

      case ProjectIMConnects.create_project_connect(
             org.id,
             project.id,
             "qq",
             attrs,
             audit_opts(user)
           ) do
        {:ok, %{"action" => "resynced"}} ->
          {:ok, %{"notice" => gettext("Updated the QQ bot's credentials.")}}

        {:ok, _connect} ->
          {:ok,
           %{
             "notice" =>
               gettext("QQ bot connected. Save the callback address in the QQ bot console.")
           }}

        {:error, :provider_app_in_use} ->
          {:error, 409, "provider_app_in_use",
           gettext(
             "This QQ bot is already connected to another Agent Swarm. One QQ bot serves one Agent Swarm; delete the existing connect or use a different bot."
           ), %{}}

        {:error, :connect_rejected} ->
          {:error, 422, "connect_rejected",
           gettext("QQ rejected these credentials. Check the AppID and AppSecret and retry."),
           %{}}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  @doc "Connect a WeCom AI bot to this swarm with its Bot ID and Secret."
  def create_wecom(org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.wecom.created") do
      attrs = %{"app_id" => text(params["bot_id"]), "app_secret" => text(params["secret"])}

      case ProjectIMConnects.create_project_connect(
             org.id,
             project.id,
             "wecom",
             attrs,
             audit_opts(user)
           ) do
        {:ok, %{"action" => "resynced"}} ->
          {:ok, %{"notice" => gettext("Updated the WeCom bot's credentials.")}}

        {:ok, _connect} ->
          {:ok,
           %{
             "notice" =>
               gettext(
                 "WeCom bot connected. Write to it in WeCom, or add it to a group and mention it."
               )
           }}

        {:error, :provider_app_in_use} ->
          {:error, 409, "provider_app_in_use",
           gettext(
             "This WeCom bot is already connected to another Agent Swarm. One WeCom bot serves one Agent Swarm; delete the existing connect or use a different bot."
           ), %{}}

        {:error, :connect_rejected} ->
          {:error, 422, "connect_rejected",
           gettext("WeCom rejected these credentials. Check the Bot ID and Secret and retry."),
           %{}}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  @doc "Connect a Telegram bot to this swarm with its BotFather token."
  def create_telegram(org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.telegram.created") do
      case ProjectIMConnects.create_project_connect(
             org.id,
             project.id,
             "telegram",
             %{"bot_token" => text(params["bot_token"])},
             audit_opts(user)
           ) do
        {:ok, _connect} ->
          {:ok,
           %{
             "notice" =>
               gettext(
                 "Telegram bot connected. Add it to a group, then allow that group on this page."
               )
           }}

        {:error, :provider_app_in_use} ->
          {:error, 409, "provider_app_in_use",
           gettext(
             "This Telegram bot is already connected. One bot serves one Agent Swarm; delete the existing connect or use a different bot."
           ), %{}}

        {:error, :connect_rejected} ->
          {:error, 422, "connect_rejected",
           gettext("Telegram rejected this token. Copy it again from BotFather and retry."), %{}}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  @doc "Replace the chats a Telegram bot serves."
  def update_telegram_chats(org, user, project, role, connect_id, params) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.telegram.updated", %{
             "connect_id_configured" => present?(connect_id)
           }),
         {:ok, chat_ids} <- telegram_chat_ids(params["allowed_chat_ids"]) do
      case ProjectIMConnects.update_project_telegram_chats(
             org.id,
             project.id,
             connect_id,
             chat_ids,
             audit_opts(user)
           ) do
        {:ok, _connect} -> {:ok, %{"notice" => gettext("Telegram chats saved.")}}
        {:error, reason} -> im_error(reason)
      end
    end
  end

  defp telegram_chat_ids(ids) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1),
      do: {:ok, ids},
      else: telegram_chat_ids(nil)
  end

  defp telegram_chat_ids(_ids),
    do: {:error, 422, "invalid_chats", gettext("Send the chats as a list of ids."), %{}}

  @doc "Replace the shortcuts of a QQ bot's command menu; QQ gets the new menu at once."
  def update_qq_menu(org, user, project, role, connect_id, params) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.qq.updated", %{
             "connect_id_configured" => present?(connect_id)
           }),
         {:ok, items} <- menu_items(params["items"]) do
      case ProjectIMConnects.update_project_qq_command_menu(
             org.id,
             project.id,
             connect_id,
             items,
             audit_opts(user)
           ) do
        {:ok, connect} ->
          {:ok, %{"notice" => qq_menu_notice(connect["command_menu_sync"])}}

        {:error, {:invalid_menu, message}} ->
          {:error, 422, "invalid_menu", message, %{}}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  defp menu_items(items) when is_list(items), do: {:ok, items}

  defp menu_items(_items),
    do: {:error, 422, "invalid_menu", gettext("Send the menu items as a list."), %{}}

  # The bot's owner can have made a panel of their own in the QQ bot console;
  # that one stays, and this menu does not show in its place.
  defp qq_menu_notice(%{} = sync) do
    if "owner_panel" in Map.values(sync),
      do:
        gettext(
          "Menu saved. The bot has a command panel made in the QQ bot console, which QQ keeps showing. Delete that panel there to show this menu."
        ),
      else: gettext("Menu saved and sent to QQ.")
  end

  defp qq_menu_notice(_sync), do: gettext("Menu saved.")

  @doc """
  Turn on or off whether a Slack app joins each new public channel by itself.
  The app's Slack scopes and event subscriptions stay as they are.
  """
  def update_slack_auto_join(org, user, project, role, connect_id, params) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.slack.updated", %{
             "connect_id_configured" => present?(connect_id)
           }),
         {:ok, enabled} <- auto_join_enabled(params["enabled"]) do
      case ProjectIMConnects.update_project_slack_auto_join(
             org.id,
             project.id,
             connect_id,
             enabled,
             audit_opts(user)
           ) do
        {:ok, _connect} when enabled ->
          {:ok, %{"notice" => gettext("The Slack app joins new public channels by itself.")}}

        {:ok, _connect} ->
          {:ok,
           %{
             "notice" =>
               gettext(
                 "The Slack app no longer joins new public channels by itself. Invite it to a channel to add it."
               )
           }}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  defp auto_join_enabled(enabled) when is_boolean(enabled), do: {:ok, enabled}

  defp auto_join_enabled(_enabled),
    do: {:error, 422, "invalid_auto_join", gettext("Send enabled as true or false."), %{}}

  # A new connect's member scope: the form's choice, else the organization's.
  defp create_member_scope(params) do
    case params["member_scope"] do
      nil -> {:ok, "organization"}
      scope when scope in @member_scopes -> {:ok, scope}
      _invalid -> invalid_member_scope()
    end
  end

  defp invalid_member_scope,
    do:
      {:error, 422, "invalid_member_scope",
       gettext("Choose whether this workspace's people are your organization's or external."),
       %{"fields" => %{"member_scope" => ["organization", "external"]}}}

  @doc """
  Set `trusted_internal_chat_ids` and/or `trusted_external_user_ids` on a
  Slack, Feishu, Lark or Telegram connect.
  """
  def update_audience_exemptions(org, user, project, role, provider, connect_id, params) do
    exemptions = Map.take(params, ["trusted_internal_chat_ids", "trusted_external_user_ids"])

    with :ok <- audience_exemption_provider(provider),
         :ok <-
           authorize_im(org, user, project, role, "integration.#{provider}.updated", %{
             "connect_id_configured" => present?(connect_id)
           }),
         {:ok, connect} <- own_connect(org, project, provider, connect_id) do
      case ProjectIMConnects.update_project_connect_audience_exemptions(
             org.id,
             project.id,
             provider,
             connect["connect_id"],
             exemptions,
             audit_opts(user)
           ) do
        {:ok, _connect} ->
          {:ok, %{"notice" => gettext("Audience exemptions saved.")}}

        {:error, {:bad_request, message}} ->
          {:error, 400, "invalid_audience_exemptions", message, %{}}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  defp audience_exemption_provider(provider) when provider in ~w(slack feishu lark telegram),
    do: :ok

  defp audience_exemption_provider(_provider),
    do: {:error, 400, "unsupported_provider", gettext("Unsupported provider."), %{}}

  @doc """
  Set whose people a Slack, Feishu or Lark connect's people are:
  `"organization"` or `"external"`.
  """
  def update_member_scope(org, user, project, role, provider, connect_id, params) do
    with :ok <- member_provider(provider),
         :ok <-
           authorize_im(org, user, project, role, "integration.#{provider}.updated", %{
             "connect_id_configured" => present?(connect_id)
           }),
         {:ok, scope} <- member_scope(params["scope"]),
         {:ok, connect} <- own_connect(org, project, provider, connect_id) do
      ProjectIMConnects.update_project_connect_member_scope(
        org.id,
        project.id,
        connect["connect_id"],
        scope,
        audit_opts(user)
      )
      |> members_written(scope_notice(scope))
    end
  end

  @doc """
  Grant one person of a connect access by name, for 1, 7 or 30 days
  (`expires_in_days`) or without expiry (null).
  """
  def grant_member(org, user, project, role, provider, connect_id, params) do
    with :ok <- member_provider(provider),
         :ok <-
           authorize_im(org, user, project, role, "integration.#{provider}.updated", %{
             "connect_id_configured" => present?(connect_id)
           }),
         {:ok, subject} <- grant_subject(params["subject"]),
         {:ok, days} <- grant_days(params["expires_in_days"]),
         {:ok, connect} <- own_connect(org, project, provider, connect_id) do
      ProjectIMConnects.grant_project_connect_member(
        org.id,
        project.id,
        connect["connect_id"],
        subject,
        days,
        audit_opts(user)
      )
      |> members_written(gettext("Access granted."))
    end
  end

  @doc "Remove one person's grant from a connect."
  def revoke_member(org, user, project, role, provider, connect_id, subject) do
    with :ok <- member_provider(provider),
         :ok <-
           authorize_im(org, user, project, role, "integration.#{provider}.updated", %{
             "connect_id_configured" => present?(connect_id)
           }),
         {:ok, subject} <- grant_subject(subject),
         {:ok, connect} <- own_connect(org, project, provider, connect_id) do
      ProjectIMConnects.revoke_project_connect_member(
        org.id,
        project.id,
        connect["connect_id"],
        subject,
        audit_opts(user)
      )
      |> members_written(gettext("Access removed."))
    end
  end

  @doc """
  People of a connect by name or email, or the one person a provider user id
  names, for the grant picker. Only swarm admins search.
  """
  def people(org, _user, project, role, provider, connect_id, params) do
    with :ok <- member_provider(provider),
         :ok <-
           authorize(
             role,
             fn -> :ok end,
             gettext("Only Agent Swarm admins can manage integrations.")
           ),
         {:ok, connect} <- own_connect(org, project, provider, connect_id) do
      case ProjectIMConnects.search_project_connect_people(
             org.id,
             project.id,
             connect["connect_id"],
             to_string(params["query"] || "")
           ) do
        {:ok, %{"people" => people} = found} ->
          {:ok,
           %{
             "people" =>
               Enum.map(
                 people,
                 &%{"subject" => &1["subject"], "name" => &1["name"], "email" => &1["email"]}
               ),
             "complete" => found["complete"] == true
           }}

        {:error, :invalid_query} ->
          {:error, 422, "invalid_query", gettext("Type a name, email or user id to search."), %{}}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  defp member_provider(provider) when provider in ~w(slack feishu lark), do: :ok

  defp member_provider(_provider),
    do: {:error, 404, "connect_not_found", gettext("That connect no longer exists."), %{}}

  # The connect must be this swarm's and of the provider the path names.
  defp own_connect(org, project, provider, connect_id) do
    case ProjectIMConnects.list_project_connects(org.id, project.id, provider) do
      {:ok, connects} ->
        case Enum.find(connects, &(&1["connect_id"] == connect_id)) do
          nil -> im_error(:connect_not_found)
          connect -> {:ok, connect}
        end

      {:error, reason} ->
        im_error(reason)
    end
  end

  defp member_scope(scope) when scope in @member_scopes, do: {:ok, scope}
  defp member_scope(_scope), do: invalid_member_scope()

  defp grant_subject(subject) when is_binary(subject) do
    case String.trim(subject) do
      "" -> invalid_grant()
      subject when byte_size(subject) > 128 -> invalid_grant()
      subject -> {:ok, subject}
    end
  end

  defp grant_subject(_subject), do: invalid_grant()

  defp grant_days(nil), do: {:ok, nil}
  defp grant_days(days) when days in @grant_days, do: {:ok, days}

  defp grant_days(_days),
    do:
      {:error, 422, "invalid_member_grant", gettext("Choose 1, 7 or 30 days, or no expiry."),
       %{"fields" => %{"expires_in_days" => [1, 7, 30, nil]}}}

  defp invalid_grant,
    do:
      {:error, 422, "invalid_member_grant", gettext("Choose a person from the list."),
       %{"fields" => %{"subject" => []}}}

  defp scope_notice("organization"),
    do: gettext("People of this workspace are your organization's people now.")

  defp scope_notice("external"),
    do:
      gettext(
        "People of this workspace are external now. Only people you grant can use stations."
      )

  defp members_written({:ok, connect}, notice),
    do: {:ok, Map.put(member_fields(connect), "notice", notice)}

  defp members_written({:error, :person_not_found}, _notice),
    do:
      {:error, 422, "person_not_found",
       gettext("That person could not be found in this workspace. Search again."), %{}}

  defp members_written({:error, :too_many_member_grants}, _notice),
    do:
      {:error, 422, "too_many_member_grants",
       gettext("A connect can have at most 100 people granted. Remove one first."), %{}}

  defp members_written({:error, :invalid_member_grant}, _notice), do: invalid_grant()
  defp members_written({:error, :invalid_member_scope}, _notice), do: invalid_member_scope()
  defp members_written({:error, reason}, _notice), do: im_error(reason)

  @doc "Create a Slack connect from the app the admin created from the manifest."
  def create_slack(org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.slack.created"),
         {:ok, scope} <- create_member_scope(params) do
      attrs =
        params
        |> Map.take(@slack_fields)
        |> Map.put("member_scope", scope)
        |> put_slack_initiator_email(params, user)

      case ProjectIMConnects.create_project_connect(
             org.id,
             project.id,
             "slack",
             attrs,
             audit_opts(user)
           ) do
        {:ok, _connect} ->
          {:ok,
           %{
             "notice" =>
               gettext("Slack connect created. Open the install URL to finish the OAuth install.")
           }}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  @doc "Create a Slack app and connect from a one-shot App Configuration Token."
  def create_slack_from_config_token(org, user, project, role, params) do
    with :ok <- authorize_im(org, user, project, role, "integration.slack.created"),
         {:ok, scope} <- create_member_scope(params) do
      attrs =
        params
        |> Map.take(@slack_config_token_fields)
        |> Map.put("member_scope", scope)
        |> put_slack_initiator_email(params, user)

      case ProjectIMConnects.create_slack_connect_from_config_token(
             org.id,
             project.id,
             attrs,
             audit_opts(user)
           ) do
        {:ok, connect} ->
          {:ok,
           %{
             "connect" => connect,
             "oauth_url" => connect["oauth_url"],
             "notice" =>
               gettext("Slack connect created. Open the install URL to finish the OAuth install.")
           }}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  @doc "Turn a Feishu, Slack or QQ connect on or off; the request names the wanted state."
  def set_im_enabled(org, user, project, role, connect_id, params) do
    enabled = params["enabled"]
    name = if enabled == true, do: "enabled", else: "disabled"

    with :ok <-
           authorize_im(org, user, project, role, "integration.connect.#{name}", %{
             "connect_id_configured" => present?(connect_id)
           }),
         :ok <- boolean(enabled) do
      change =
        if enabled,
          do: &ProjectIMConnects.enable_project_connect/4,
          else: &ProjectIMConnects.disable_project_connect/4

      case change.(org.id, project.id, connect_id, audit_opts(user)) do
        {:ok, _connect} ->
          {:ok,
           %{
             "notice" =>
               if(enabled, do: gettext("Connect enabled."), else: gettext("Connect disabled."))
           }}

        {:error, reason} ->
          im_error(reason)
      end
    end
  end

  @doc "Delete a connect, which releases its provider app."
  def delete_im(org, user, project, role, connect_id) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.connect.deleted", %{
             "connect_id_configured" => present?(connect_id)
           }) do
      case ProjectIMConnects.delete_project_connect(
             org.id,
             project.id,
             connect_id,
             audit_opts(user)
           ) do
        {:ok, _result} -> {:ok, %{"notice" => gettext("Connect deleted.")}}
        {:error, reason} -> im_error(reason)
      end
    end
  end

  @doc "Run the Feishu bot checks and record them for Health."
  def run_feishu_checks(org, user, project, role) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.feishu.checks_run", %{
             "operation" => "run_checks"
           }) do
      case RunChecks.run_bot(org.id, project.id) do
        {:ok, checks} -> {:ok, recorded(checks, user)}
        {:error, _reason} -> checks_failed(gettext("Could not run Feishu checks."))
      end
    end
  end

  @doc "Run one Lark connect's checks and record them for Health."
  def run_lark_checks(org, user, project, role, connect_id) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.lark.checks_run", %{
             "operation" => "run_checks",
             "connect_id_configured" => present?(connect_id)
           }) do
      case LarkRunChecks.run_bot(org.id, project.id, connect_id: connect_id) do
        {:ok, checks} -> {:ok, recorded(checks, user)}
        {:error, :connect_not_found} -> im_error(:connect_not_found)
        {:error, _reason} -> checks_failed(gettext("Could not run Lark checks."))
      end
    end
  end

  @doc "Run one Slack connect's calendar checks and record them for Health."
  def run_slack_checks(org, user, project, role, connect_id) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.slack.calendar_checks_run", %{
             "operation" => "run_calendar_checks",
             "connect_id_configured" => present?(connect_id)
           }) do
      case RunChecks.run_slack_calendar(org.id, project.id, connect_id: connect_id) do
        {:ok, checks} -> {:ok, recorded(checks, user)}
        {:error, :connect_not_found} -> im_error(:connect_not_found)
        {:error, _reason} -> checks_failed(gettext("Could not run Slack calendar checks."))
      end
    end
  end

  @doc "Run one Slack connect's bot connectivity self-checks and record them for Health."
  def run_slack_bot_checks(org, user, project, role, connect_id) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.slack.bot_checks_run", %{
             "operation" => "run_bot_checks",
             "connect_id_configured" => present?(connect_id)
           }) do
      case RunChecks.run_slack_bot(org.id, project.id, connect_id: connect_id) do
        {:ok, checks} -> {:ok, recorded(checks, user)}
        {:error, :connect_not_found} -> im_error(:connect_not_found)
        {:error, _reason} -> checks_failed(gettext("Could not run Slack bot checks."))
      end
    end
  end

  @doc "List non-archived public Slack channels visible to one connect (bounded)."
  def list_slack_public_channels(org, user, project, role, connect_id) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.slack.public_channels_listed", %{
             "operation" => "list_public_channels",
             "connect_id_configured" => present?(connect_id)
           }) do
      client = BridgeForTeams.Salix.Client.impl()

      if function_exported?(client, :slack_public_channels, 1) do
        case client.slack_public_channels(%{
               "tenant_id" => org.salix_tenant_id,
               "group_id" => project.salix_group_id,
               "connect_id" => connect_id
             }) do
          {:ok, result} ->
            {:ok, result}

          {:error, :oauth_incomplete} ->
            {:error, 422, "oauth_incomplete",
             gettext("Complete the Slack OAuth install before listing public channels."), %{}}

          {:error, {:slack_api_error, message}} ->
            {:error, 502, "slack_api_error", message, %{}}

          {:error, reason} when reason in [:unavailable, :timeout] ->
            {:error, 503, "backend_unavailable",
             gettext("Slack channel listing is temporarily unavailable. Retry shortly."), %{}}

          {:error, reason} ->
            im_error(reason)
        end
      else
        {:error, 503, "backend_missing",
         gettext("Slack channel listing is not available on this Salix runtime."), %{}}
      end
    end
  end

  @doc "Join up to 10 Slack public channels in one batch, optionally enabling group triage."
  def join_slack_channels(org, user, project, role, connect_id, params) do
    with :ok <-
           authorize_im(org, user, project, role, "integration.slack.channels_joined", %{
             "operation" => "join_channels",
             "connect_id_configured" => present?(connect_id)
           }) do
      client = BridgeForTeams.Salix.Client.impl()

      if function_exported?(client, :slack_join_channels, 1) do
        case client.slack_join_channels(%{
               "tenant_id" => org.salix_tenant_id,
               "group_id" => project.salix_group_id,
               "connect_id" => connect_id,
               "channel_ids" => params["channel_ids"],
               "enable_triage" => params["enable_triage"] == true,
               "updated_by" => user.email || to_string(user.id)
             }) do
          {:ok, result} ->
            {:ok, result}

          {:error, :too_many_channels} ->
            {:error, 422, "too_many_channels",
             gettext("Select at most 10 Slack channels per batch."), %{}}

          {:error, :invalid_channel_ids} ->
            {:error, 422, "invalid_channel_ids",
             gettext("Provide between 1 and 10 valid Slack channel IDs."), %{}}

          {:error, :oauth_incomplete} ->
            {:error, 422, "oauth_incomplete",
             gettext("Complete the Slack OAuth install before joining channels."), %{}}

          {:error, reason} when reason in [:unavailable, :timeout] ->
            {:error, 503, "backend_unavailable",
             gettext("Slack channel join is temporarily unavailable. Retry shortly."), %{}}

          {:error, reason} ->
            im_error(reason)
        end
      else
        {:error, 503, "backend_missing",
         gettext("Slack channel join is not available on this Salix runtime."), %{}}
      end
    end
  end

  defp recorded(checks, user) do
    recorded? =
      match?(
        {:ok, _check},
        Observability.record_run_checks_activity(checks, ran_by_user_id: user.id)
      )

    %{
      "checks" => RunChecks.to_json_map(checks),
      "recorded" => recorded?,
      "warning" =>
        if(recorded?, do: nil, else: gettext("Checks ran, but Operations could not record them."))
    }
  end

  defp checks_failed(message), do: {:error, 503, "checks_failed", message, %{}}

  @doc "A one-time Signal code; it appears only in this answer."
  def create_signal_claim(org, user, project, role) do
    with :ok <- authorize_signal(org, user, project, role, "project_signal.claim_started") do
      case ProjectSignal.start_claim(org, project, user.id) do
        {:ok, %{"claim" => %{} = claim}} ->
          {:ok, %{"claim" => %{"number" => claim["number"], "command" => claim["command"]}}}

        {:error, :not_configured} ->
          {:error, 409, "signal_not_configured",
           gettext("Signal has no number on this server yet."), %{}}

        _error ->
          {:error, 503, "write_failed", gettext("Couldn't create a Signal code."), %{}}
      end
    end
  end

  @doc "Disconnect one Signal chat; a call in progress ends."
  def remove_signal_binding(org, user, project, role, binding_id) do
    with :ok <- authorize_signal(org, user, project, role, "project_signal.binding_removed") do
      case ProjectSignal.remove_binding(org, project, binding_id) do
        {:ok, _status} ->
          {:ok, %{"notice" => gettext("Signal chat disconnected.")}}

        {:error, :not_found} ->
          {:error, 404, "signal_chat_not_found",
           gettext("That Signal chat is no longer connected."), %{}}

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Couldn't disconnect the Signal chat."), %{}}
      end
    end
  end

  # ---- Writes: Tailscale ----

  @doc """
  Connect the swarm to the organization's tailnet, or change its settings.
  The result carries the tailnet status, with the login link while the node
  waits for a tailnet admin.
  """
  def connect_tailnet(org, user, project, role, params) do
    attrs = Map.take(params, ~w(tags accept_routes expected_tailnet))

    with :ok <- authorize_tailnet(org, user, project, role, "project_tailnet.connected") do
      case ProjectTailnet.connect(org, project, attrs, user.id) do
        {:ok, status} ->
          tailnet_written(org, user, project, "project_tailnet.connected")
          {:ok, %{"tailnet" => tailnet_view(status)}}

        {:error, reason}
        when reason in [:invalid_tags, :invalid_accept_routes, :invalid_expected_tailnet] ->
          {:error, 422, Atom.to_string(reason),
           gettext(
             "Use tags like tag:name (at most 8) and a tailnet name of at most 253 characters."
           ), %{}}

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Couldn't save the Tailscale settings."), %{}}
      end
    end
  end

  @doc "Disconnect the swarm from its tailnet; its node logs out."
  def disconnect_tailnet(org, user, project, role) do
    with :ok <- authorize_tailnet(org, user, project, role, "project_tailnet.disconnected") do
      case ProjectTailnet.disconnect(org, project, user.id) do
        {:ok, status} ->
          tailnet_written(org, user, project, "project_tailnet.disconnected")

          {:ok,
           %{"tailnet" => tailnet_view(status), "notice" => gettext("Tailscale disconnected.")}}

        {:error, _reason} ->
          {:error, 503, "write_failed", gettext("Couldn't disconnect Tailscale."), %{}}
      end
    end
  end

  defp tailnet_view(status),
    do:
      status
      |> Map.take(
        ~w(enabled state approved login_url tailnet node_name login_name node_tags addresses key_expiry error settings updated_at)
      )
      |> Map.put("status", "ok")

  defp authorize_tailnet(org, user, project, role, action) do
    authorize(
      role,
      fn -> denied(org, user, project, action, "project_tailnet", "tailnet", %{}) end,
      gettext("Only Agent Swarm admins can manage Tailscale.")
    )
  end

  defp tailnet_written(org, user, project, action) do
    Observability.record_write_attempt(%{
      org_id: org.id,
      actor_user_id: user.id,
      actor_label: actor_label(user),
      action: action,
      resource_type: "project_tailnet",
      resource_label: project.name,
      result: "ok",
      request_id: SystemsRuntime.Proc.uuid(),
      surface: "tailnet",
      metadata: %{"project_id" => project.id, "salix_group_id" => project.salix_group_id}
    })
  end

  # ---- Writes: accounts ----

  @doc """
  Start connecting a managed-OAuth account after the reader confirmed it.
  `base_url` is the dashboard origin the provider returns the browser to.
  """
  def connect_account(org, user, project, role, params, base_url) do
    provider = text(params["provider"])

    with :ok <-
           authorize(
             role,
             fn ->
               denied(
                 org,
                 user,
                 project,
                 "project_oauth_connection.authorization_started",
                 "project_oauth_connection",
                 "oauth",
                 %{"provider_configured" => not is_nil(provider)}
               )
             end,
             gettext("Only Agent Swarm admins can connect accounts.")
           ) do
      attrs = %{
        "alias" => text(params["alias"]),
        "fields" => params["fields"],
        "redirect_after" => return_to(base_url, org, project),
        "scopes" => ProviderScopes.scopes(provider, capabilities(user))
      }

      org.id
      |> ProjectOAuthConnections.start_connection(project.id, provider, attrs, audit_opts(user))
      |> started(&oauth_error/1)
    end
  end

  @doc "Turn a connected account on or off without deleting it."
  def set_account_enabled(org, user, project, role, binding_id, params) do
    enabled = params["enabled"]
    name = if enabled == true, do: "enabled", else: "disabled"

    with :ok <- authorize_account(org, user, project, role, name, binding_id),
         :ok <- boolean(enabled) do
      change =
        if enabled,
          do: &ProjectOAuthConnections.enable_connection/4,
          else: &ProjectOAuthConnections.disable_connection/4

      case change.(org.id, project.id, binding_id, audit_opts(user)) do
        {:ok, _binding} ->
          {:ok,
           %{
             "notice" =>
               if(enabled, do: gettext("Account enabled."), else: gettext("Account disabled."))
           }}

        {:error, reason} ->
          oauth_error(reason)
      end
    end
  end

  @doc "Disconnect an account; agents lose access to it."
  def delete_account(org, user, project, role, binding_id) do
    with :ok <- authorize_account(org, user, project, role, "deleted", binding_id) do
      case ProjectOAuthConnections.delete_connection(
             org.id,
             project.id,
             binding_id,
             audit_opts(user)
           ) do
        {:ok, _result} -> {:ok, %{"notice" => gettext("Account disconnected.")}}
        {:error, reason} -> oauth_error(reason)
      end
    end
  end

  @doc "Start connecting a Composio toolkit after the reader confirmed it."
  def connect_composio(org, user, project, role, toolkit, base_url) do
    with :ok <-
           authorize(
             role,
             fn ->
               denied(
                 org,
                 user,
                 project,
                 "project_composio_connection.authorization_started",
                 "composio_connection",
                 "composio",
                 %{"toolkit_configured" => present?(toolkit)}
               )
             end,
             gettext("Only Agent Swarm admins can connect accounts.")
           ) do
      org.id
      |> ProjectComposioConnections.start_connection(
        project.id,
        toolkit,
        %{"callback_url" => return_to(base_url, org, project)},
        audit_opts(user)
      )
      |> started(&composio_error/1)
    end
  end

  @doc "Disconnect a Composio account."
  def delete_composio(org, user, project, role, account_id) do
    with :ok <-
           authorize(
             role,
             fn ->
               denied(
                 org,
                 user,
                 project,
                 "project_composio_connection.deleted",
                 "composio_connection",
                 "composio",
                 %{"account_id_configured" => present?(account_id)}
               )
             end,
             gettext("Only Agent Swarm admins can manage connected accounts.")
           ) do
      case ProjectComposioConnections.delete_connection(
             org.id,
             project.id,
             account_id,
             audit_opts(user)
           ) do
        {:ok, _result} -> {:ok, %{"notice" => gettext("Account disconnected.")}}
        {:error, reason} -> composio_error(reason)
      end
    end
  end

  defp started({:ok, %{"authorization_url" => url}}, _error) when is_binary(url) and url != "",
    do: {:ok, %{"redirect_url" => url}}

  defp started({:ok, %{"redirect_url" => url}}, _error) when is_binary(url) and url != "",
    do: {:ok, %{"redirect_url" => url}}

  defp started({:ok, _payload}, error), do: error.(:no_redirect_url)
  defp started({:error, reason}, error), do: error.(reason)

  # The provider returns the browser to this page.
  defp return_to(base_url, org, project),
    do: "#{base_url}/orgs/#{org.slug}/projects/#{project.id}/connections"

  # The connecting user's granted capabilities (first-run onboarding); a user
  # who skipped onboarding has none and gets the provider defaults.
  defp capabilities(user) do
    case UserOnboardings.ensure_onboarding(user.id) do
      {:ok, onboarding} -> onboarding.capabilities || %{}
      _error -> %{}
    end
  end

  # ---- Authorization ----

  defp authorize("admin", _record, _message), do: :ok

  defp authorize(_role, record, message) do
    _ = record.()
    {:error, 403, "forbidden", message, %{}}
  end

  defp authorize_im(org, user, project, role, action, metadata \\ %{}) do
    authorize(
      role,
      fn ->
        denied(org, user, project, action, "project_im_connect", "integration", metadata)
      end,
      gettext("Only Agent Swarm admins can manage integrations.")
    )
  end

  defp authorize_signal(org, user, project, role, action) do
    authorize(
      role,
      fn -> denied(org, user, project, action, "project_signal", "signal", %{}) end,
      gettext("Only project admins can do this.")
    )
  end

  defp authorize_account(org, user, project, role, name, binding_id) do
    authorize(
      role,
      fn ->
        denied(
          org,
          user,
          project,
          "project_oauth_connection.#{name}",
          "project_oauth_connection",
          "oauth",
          %{"binding_id_configured" => present?(binding_id)}
        )
      end,
      gettext("Only Agent Swarm admins can manage connected accounts.")
    )
  end

  defp denied(org, user, project, action, resource_type, surface, metadata) do
    Observability.record_write_attempt(%{
      org_id: org.id,
      actor_user_id: user.id,
      actor_label: actor_label(user),
      action: action,
      resource_type: resource_type,
      resource_label: project.name,
      result: "denied",
      reason: :forbidden,
      request_id: SystemsRuntime.Proc.uuid(),
      surface: surface,
      metadata:
        Map.merge(
          %{
            "project_id" => project.id,
            "salix_group_id" => project.salix_group_id,
            "surface" => surface
          },
          metadata
        )
    })
  end

  defp boolean(value) when is_boolean(value), do: :ok

  defp boolean(_value),
    do: {:error, 422, "invalid_enablement", gettext("Choose on or off."), %{}}

  # ---- Errors ----

  defp section_status(:group_not_ready), do: "preparing"
  defp section_status(_reason), do: "unavailable"

  defp im_error(:group_not_ready),
    do:
      {:error, 409, "group_not_ready", gettext("Agent Swarm is still preparing. Retry shortly."),
       %{}}

  defp im_error(:unsupported_provider),
    do: {:error, 422, "unsupported_provider", gettext("That IM provider is not supported."), %{}}

  defp im_error(:connect_not_found),
    do: {:error, 404, "connect_not_found", gettext("That connect no longer exists."), %{}}

  defp im_error({:missing_credentials, fields}),
    do:
      {:error, 422, "missing_credentials",
       gettext("Connect is missing required fields: %{fields}.", fields: Enum.join(fields, ", ")),
       %{"fields" => fields}}

  defp im_error(:feishu_app_mismatch),
    do:
      {:error, 422, "feishu_app_mismatch",
       gettext(
         "The organization's Feishu bot app is a different app now. Reload the page and choose it again."
       ), %{}}

  defp im_error(:feishu_app_secret_missing),
    do:
      {:error, 422, "feishu_app_secret_missing",
       gettext(
         "The organization's Feishu app has no app secret. An organization admin must add it in organization settings."
       ), %{}}

  defp im_error(:workers_retired) do
    message =
      gettext(
        "Workers are retired. Deliver to the Router, or make each new thread a Task that runs a model."
      )

    {:error, 410, "workers_retired", message, %{"fields" => %{"inbound_agent_id" => [message]}}}
  end

  defp im_error(:model_not_allowed) do
    message = gettext("Choose a model this organization allows.")
    {:error, 422, "model_not_allowed", message, %{"fields" => %{"inbound_tasks" => [message]}}}
  end

  defp im_error(:invalid_inbound_agent) do
    message = gettext("Choose the Router of this Agent Swarm, or Tasks.")

    {:error, 422, "invalid_inbound_agent", message,
     %{"fields" => %{"inbound_agent_id" => [message]}}}
  end

  defp im_error(:connect_rejected),
    do:
      {:error, 422, "connect_rejected",
       gettext("The provider rejected the connect setup. Check the app credentials and retry."),
       %{}}

  defp im_error(:provider_app_in_use),
    do:
      {:error, 409, "provider_app_in_use",
       gettext(
         "This Feishu app is already connected to another Agent Swarm. Current limitation: one Feishu app can serve one Agent Swarm; delete the existing connect or use a different app."
       ), %{}}

  defp im_error(:invalid_configuration_token),
    do:
      {:error, 422, "invalid_configuration_token",
       gettext(
         "The Slack configuration token is invalid or expired. Generate a new token and retry."
       ), %{}}

  defp im_error(:configuration_access_denied),
    do:
      {:error, 403, "configuration_access_denied",
       gettext("This Slack account cannot create an app in that workspace."), %{}}

  defp im_error(:invalid_manifest),
    do:
      {:error, 422, "invalid_manifest",
       gettext("Slack rejected the generated app manifest. Retry or use manual setup."), %{}}

  defp im_error({:rate_limited, seconds}),
    do:
      {:error, 429, "rate_limited",
       gettext("Slack rate-limited app creation. Retry in %{seconds} seconds.",
         seconds: seconds
       ), %{"retry_after" => seconds}}

  defp im_error({:slack_app_created_connect_failed, app_id}),
    do:
      {:error, 502, "slack_app_created_connect_failed",
       gettext(
         "Slack app %{app_id} was created, but connecting it failed. Open that app in Slack and finish setup manually instead of retrying.",
         app_id: app_id
       ), %{"app_id" => app_id}}

  defp im_error(:slack_create_timeout),
    do:
      {:error, 504, "slack_create_timeout",
       gettext(
         "Slack did not respond in time while creating the app. Check api.slack.com/apps before retrying so you do not create a duplicate app."
       ), %{}}

  defp im_error(:slack_unavailable),
    do:
      {:error, 502, "slack_unavailable", gettext("Slack did not respond in time. Retry shortly."),
       %{}}

  defp im_error(:slack_provision_failed),
    do:
      {:error, 500, "slack_provision_failed",
       gettext("Could not provision Slack app. Retry shortly or use manual setup."), %{}}

  defp im_error(:unavailable),
    do: {:error, 503, "runtime_unavailable", gettext("Salix is unavailable. Retry shortly."), %{}}

  defp im_error(:timeout),
    do: {:error, 503, "runtime_unavailable", gettext("Salix timed out. Retry shortly."), %{}}

  defp im_error(_reason),
    do: {:error, 503, "write_failed", gettext("Could not update the IM connect."), %{}}

  defp oauth_error(:group_not_ready),
    do:
      {:error, 409, "group_not_ready", gettext("The runtime is not ready yet. Retry shortly."),
       %{}}

  defp oauth_error(reason) when reason in [:provider_not_configured, :not_configured],
    do:
      {:error, 422, "provider_not_configured",
       gettext("That platform isn't configured for your organization yet."), %{}}

  defp oauth_error({:precondition_failed, _detail}), do: oauth_error(:provider_not_configured)

  # Under strict Swarm governance Salix uses only the lead's Feishu or Lark
  # account (`BridgeForTeams.SwarmGovernance.ensure_account_connector/3`).
  defp oauth_error(:swarm_lead_required),
    do:
      {:error, 403, "swarm_lead_required",
       gettext("Only the lead of this Agent Swarm can connect a Feishu or Lark account."), %{}}

  defp oauth_error(:alias_required),
    do: {:error, 422, "alias_required", gettext("Give the key a name."), %{}}

  defp oauth_error(:alias_taken),
    do:
      {:error, 422, "alias_taken",
       gettext("A member already keeps a key under this name. Choose another name."), %{}}

  defp oauth_error(:invalid_fields),
    do:
      {:error, 422, "invalid_fields",
       gettext(
         "Check the field names: letters, numbers and _, starting with a letter, up to 32 characters, each name once, up to 8 fields."
       ), %{}}

  defp oauth_error(:not_found),
    do: {:error, 404, "account_not_found", gettext("That account is no longer connected."), %{}}

  defp oauth_error({:bad_request, _detail}),
    do:
      {:error, 422, "connection_rejected",
       gettext("The platform rejected the authorization request."), %{}}

  defp oauth_error(reason) when reason in [:unavailable, :timeout],
    do:
      {:error, 503, "runtime_unavailable",
       gettext("Salix is unavailable right now. Retry shortly."), %{}}

  defp oauth_error(_reason),
    do:
      {:error, 503, "write_failed", gettext("Could not connect the account. Please try again."),
       %{}}

  defp composio_error(:group_not_ready), do: oauth_error(:group_not_ready)

  defp composio_error(:not_configured),
    do:
      {:error, 422, "composio_not_configured",
       gettext("Composio isn't configured for your organization yet."), %{}}

  defp composio_error(:no_redirect_url),
    do:
      {:error, 503, "write_failed", gettext("Could not start the connection. Please try again."),
       %{}}

  defp composio_error(:google_admin_custom_oauth_required),
    do:
      {:error, 422, "custom_oauth_required",
       gettext(
         "Configure a Google Admin OAuth app in Composio with Directory group read scopes before connecting."
       ), %{}}

  defp composio_error({:bad_request, _detail}),
    do:
      {:error, 422, "connection_rejected",
       gettext("The platform rejected the connection request."), %{}}

  defp composio_error(reason), do: oauth_error(reason)

  # ---- Helpers ----

  defp public_project(project, role),
    do: %{
      "id" => project.id,
      "name" => project.name,
      "role" => role
    }

  defp audit_opts(user),
    do: [
      actor_user_id: user.id,
      actor_label: actor_label(user),
      request_id: SystemsRuntime.Proc.uuid()
    ]

  defp actor_label(user), do: text(user.email) || text(user.name) || user.id

  # An address the browser may open: http(s) only.
  defp web_url(value) do
    with url when is_binary(url) <- text(value),
         %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) <-
           URI.parse(url) do
      url
    else
      _other -> nil
    end
  end

  # Salix reports times in unix seconds or milliseconds.
  defp iso_timestamp(value) when is_integer(value) do
    unit = if value > 99_999_999_999, do: :millisecond, else: :second

    case DateTime.from_unix(value, unit) do
      {:ok, datetime} -> DateTime.to_iso8601(datetime)
      _invalid -> nil
    end
  end

  defp iso_timestamp(_value), do: nil

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_value), do: nil

  defp put_slack_initiator_email(attrs, params, user) do
    initiator_email =
      case params["initiator_email"] do
        email when is_binary(email) and email != "" ->
          case String.trim(email) do
            "" -> user.email
            trimmed -> trimmed
          end

        _other ->
          user.email
      end

    if is_binary(initiator_email) and String.trim(initiator_email) != "",
      do: Map.put(attrs, "initiator_email", String.trim(initiator_email)),
      else: attrs
  end
end
