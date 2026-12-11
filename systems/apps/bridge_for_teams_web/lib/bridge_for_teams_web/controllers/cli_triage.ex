defmodule BridgeForTeamsWeb.CLITriage do
  @moduledoc """
  Unified triage control-plane actions behind `/v1/cli/triage/*`.

  Aggregates Slack triage (`DashboardTriage`) and group-chat triage for Feishu,
  Lark and Telegram (`DashboardLarkSuiteTriage` / `BridgeForTeams.LarkSuiteTriage`)
  behind one provider-neutral contract (`slack | feishu | lark | telegram`) for
  CLI and AI-agent operators.

  For an organization on Slack group triage (`SalixIM.GroupTriage.Slack`,
  `slack_group_triage` in the group overview) `slack` is group-chat triage
  too: every action reads and writes its Slack sources there, and the older
  Slack triage, off for it, is neither shown nor changed.

  Every endpoint requires org admin/owner authorization (enforced by
  `CLIController`) and never returns un-audited message text.
  """

  alias BridgeForTeams.{LarkSuiteTriage, Triage}
  alias BridgeForTeams.Schema.{Organization, Project, User}
  alias BridgeForTeamsWeb.{DashboardLarkSuiteTriage, DashboardTriage}

  @group_providers ~w(feishu lark telegram)
  @providers ["slack" | @group_providers]
  @slack_kinds ~w(reply reaction silence investigation)
  @group_kinds ~w(reply reaction silence delegate)
  @all_kinds Enum.uniq(@slack_kinds ++ @group_kinds)
  @merged_limit 30

  @doc "Unified triage posture across Slack, Feishu, Lark, and Telegram."
  @spec status(Organization.t(), Project.t() | nil, map()) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t(), map()}
  def status(%Organization{} = org, project, params) do
    with {:ok, provider_filter} <- optional_provider(params["provider"]) do
      roster_result = read_roster(org, project)

      roster =
        case roster_result do
          {:ok, agents} -> agents
          _ -> []
        end

      project_by_agent = Map.new(roster, &{&1.agent_id, &1.project_id})

      wants_slack? = is_nil(provider_filter) or provider_filter == "slack"

      group_result =
        if wants_slack? or provider_filter in @group_providers,
          do: read_group_overview(org, project, roster_result),
          else: :skipped

      # Slack group triage is a tenant's: one Swarm on it puts the whole
      # organization on it. Its Slack sources and their state are then the
      # group overview's alone, and the older engine is not read; when no
      # Swarm says which engine serves Slack, neither is shown.
      slack_engine = if wants_slack?, do: slack_engine(group_result, roster_result), else: :none
      include_slack? = slack_engine == :slack

      include_group? =
        slack_engine == :group or is_nil(provider_filter) or provider_filter in @group_providers

      slack_result =
        if include_slack?, do: read_slack_overview(org, project, roster_result), else: :skipped

      {swarms_map, slack_unavailable?} =
        merge_slack_overview(%{}, slack_result, project_by_agent, project)

      {swarms_map, group_unavailable?} =
        if include_group?,
          do:
            merge_group_overview(
              swarms_map,
              group_result,
              project_by_agent,
              provider_filter,
              project
            ),
          else: {swarms_map, false}

      swarms =
        swarms_map
        |> Map.values()
        |> maybe_filter_project(project)
        |> Enum.map(
          &finalize_swarm_state(
            &1,
            include_slack?,
            include_group?,
            slack_unavailable?,
            group_unavailable?
          )
        )
        |> Enum.sort_by(&{&1["project_name"] || "", &1["agent_name"] || "", &1["agent_id"]})

      unavailable =
        if(slack_engine == :unknown, do: ["slack"], else: [])
        |> then(fn acc ->
          if include_slack? and
               (slack_unavailable? or any_engine_degraded?(swarms, :slack)),
             do: acc ++ ["slack"],
             else: acc
        end)
        |> then(fn acc ->
          if include_group? and
               (group_unavailable? or any_engine_degraded?(swarms, :group)),
             do:
               Enum.uniq(acc ++ [if(provider_filter == "slack", do: "slack", else: "group_chat")]),
             else: acc
        end)

      public_swarms = Enum.map(swarms, &Map.drop(&1, [:slack_state, :group_state]))

      {:ok,
       %{
         "mode" => "triage_status",
         "provider_filter" => provider_filter,
         "swarms" => public_swarms,
         "unavailable" => unavailable
       }}
    end
  end

  @doc "Lists candidate channels or group chats that a triage source can watch."
  @spec chats(Organization.t(), Project.t() | nil, map()) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t(), map()}
  def chats(%Organization{} = org, project, params) do
    with {:ok, provider} <- require_provider(params["provider"]),
         {:ok, agent} <- resolve_target_agent(org, project, params),
         {:ok, engine} <- engine(org, agent, provider),
         {:ok, connect_id} <- resolve_connect_id(org, agent, engine, params["connect_id"]) do
      case engine do
        :slack ->
          with {:ok, page} <-
                 DashboardTriage.channels(org, %{
                   "agent" => agent.agent_id,
                   "_resolved_agent" => agent,
                   "connect" => connect_id,
                   "cursor" => params["cursor"]
                 }) do
            {:ok,
             %{
               "mode" => "triage_chats",
               "provider" => "slack",
               "agent_id" => agent.agent_id,
               "connect_id" => connect_id,
               "places" =>
                 Enum.map(page["channels"] || [], fn ch ->
                   %{
                     "id" => ch["id"],
                     "name" => ch["name"],
                     "private" => ch["private"] == true
                   }
                 end),
               "complete" => is_nil(page["next_cursor"]),
               "next_cursor" => page["next_cursor"]
             }}
          end

        {:group, group_provider} ->
          with {:ok, page} <-
                 DashboardLarkSuiteTriage.chats(org, %{
                   "agent" => agent.agent_id,
                   "_resolved_agent" => agent,
                   "connect" => connect_id,
                   "chat_id" => present(params["id"]) || present(params["place_id"])
                 }) do
            {:ok,
             %{
               "mode" => "triage_chats",
               "provider" => group_provider,
               "agent_id" => agent.agent_id,
               "connect_id" => connect_id,
               "places" =>
                 Enum.map(page["chats"] || [], fn chat ->
                   %{
                     "id" => chat["id"],
                     "name" => chat["name"],
                     "private" => nil
                   }
                 end),
               "complete" => page["complete"] == true,
               "next_cursor" => nil
             }}
          end
      end
    end
  end

  @doc "Enables or disables triage monitoring on a source."
  @spec set_source(Organization.t(), User.t(), Project.t() | nil, map()) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t(), map()}
  def set_source(%Organization{} = org, %User{} = user, project, params) do
    with {:ok, provider} <- require_provider(params["provider"]),
         {:ok, enabled} <- require_boolean(params["enabled"], "enabled"),
         {:ok, agent} <- resolve_target_agent(org, project, params),
         {:ok, engine} <- engine(org, agent, provider),
         {:ok, connect_id} <- resolve_connect_id(org, agent, engine, params["connect_id"]),
         {:ok, result} <- do_set_source(engine, org, user, agent, connect_id, enabled) do
      {:ok,
       %{
         "mode" => "triage_source",
         "provider" => provider,
         "agent_id" => agent.agent_id,
         "connect_id" => connect_id,
         "enabled" => enabled,
         "notice" => result["notice"]
       }}
    end
  end

  @doc "Adds one or more watched channels or group chats to a triage source."
  @spec add_chats(Organization.t(), User.t(), Project.t() | nil, map()) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t(), map()}
  def add_chats(%Organization{} = org, %User{} = user, project, params) do
    with {:ok, provider} <- require_provider(params["provider"]),
         {:ok, places} <- require_places(params["places"]),
         {:ok, agent} <- resolve_target_agent(org, project, params),
         {:ok, engine} <- engine(org, agent, provider),
         {:ok, connect_id} <- resolve_connect_id(org, agent, engine, params["connect_id"]) do
      requested_ids = Enum.map(places, & &1["id"]) |> Enum.uniq()

      case do_add_chats(engine, org, user, agent, connect_id, places) do
        {:ok, result} ->
          added_ids = List.wrap(result["added"])
          unconfirmed_ids = List.wrap(result["unconfirmed"])
          handled_set = MapSet.new(added_ids ++ unconfirmed_ids)
          rejected_ids = Enum.reject(requested_ids, &MapSet.member?(handled_set, &1))

          {:ok,
           %{
             "mode" => "triage_chats_add",
             "provider" => provider,
             "agent_id" => agent.agent_id,
             "connect_id" => connect_id,
             "added" => added_ids,
             "rejected" => rejected_ids,
             "unconfirmed" => unconfirmed_ids,
             "notice" => result["notice"]
           }}

        {:error, status, code, message, details} ->
          {:error, status, code, message,
           normalize_add_error_details(status, details, requested_ids)}
      end
    end
  end

  defp normalize_add_error_details(status, details, requested_ids) when is_map(details) do
    has_explicit? =
      Enum.any?(
        ["added_ids", "rejected_ids", "unconfirmed_ids", "rejected", "unconfirmed"],
        &is_list(details[&1])
      ) or is_list(details["added"])

    {added_ids, rejected_ids, unconfirmed_ids} =
      cond do
        has_explicit? ->
          added =
            cond do
              is_list(details["added_ids"]) -> details["added_ids"]
              is_list(details["added"]) -> details["added"]
              true -> []
            end

          unconfirmed =
            cond do
              is_list(details["unconfirmed_ids"]) -> details["unconfirmed_ids"]
              is_list(details["unconfirmed"]) -> details["unconfirmed"]
              true -> []
            end

          rejected =
            cond do
              is_list(details["rejected_ids"]) -> details["rejected_ids"]
              is_list(details["rejected"]) -> details["rejected"]
              true -> []
            end

          {added, rejected, unconfirmed}

        status in [503, 504] ->
          {[], [], requested_ids}

        true ->
          {[], requested_ids, []}
      end

    details
    |> Map.drop(["added_ids", "rejected_ids", "unconfirmed_ids"])
    |> Map.put("added", added_ids)
    |> Map.put("rejected", rejected_ids)
    |> Map.put("unconfirmed", unconfirmed_ids)
  end

  defp normalize_add_error_details(status, _details, requested_ids) when status in [503, 504] do
    %{"added" => [], "rejected" => [], "unconfirmed" => requested_ids}
  end

  defp normalize_add_error_details(_status, _details, requested_ids) do
    %{"added" => [], "rejected" => requested_ids, "unconfirmed" => []}
  end

  @doc "Pauses or resumes one watched channel or group chat."
  @spec set_chat(Organization.t(), User.t(), Project.t() | nil, map()) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t(), map()}
  def set_chat(%Organization{} = org, %User{} = user, project, params) do
    with {:ok, provider} <- require_provider(params["provider"]),
         {:ok, place_id} <- require_place_id(params),
         {:ok, enabled} <- require_boolean(params["enabled"], "enabled"),
         {:ok, agent} <- resolve_target_agent(org, project, params),
         {:ok, engine} <- engine(org, agent, provider),
         {:ok, connect_id} <- resolve_connect_id(org, agent, engine, params["connect_id"]),
         {:ok, result} <- do_set_chat(engine, org, user, agent, connect_id, place_id, enabled) do
      {:ok,
       %{
         "mode" => "triage_chat",
         "provider" => provider,
         "agent_id" => agent.agent_id,
         "connect_id" => connect_id,
         "id" => place_id,
         "enabled" => enabled,
         "notice" => result["notice"]
       }}
    end
  end

  @doc "Unified settled triage activity without un-audited message text."
  @spec timeline(Organization.t(), Project.t() | nil, map()) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t(), map()}
  def timeline(%Organization{} = org, project, params) do
    with {:ok, provider_filter} <- optional_provider(params["provider"]),
         {:ok, kind_filter} <- optional_kind(params["kind"]),
         :ok <- validate_timeline_cursor(provider_filter, params["cursor"]),
         {:ok, agent} <- resolve_target_agent(org, project, params),
         {:ok, engine} <- timeline_engine(org, agent, provider_filter),
         :ok <- validate_group_slack_cursor(engine, params["cursor"]) do
      place_filter = present(params["place"]) || present(params["id"])

      case engine do
        :slack ->
          slack_timeline(org, agent, kind_filter, place_filter, params["cursor"])

        {:group, group_provider} ->
          group_timeline(org, agent, group_provider, kind_filter, place_filter, params["cursor"])

        {:merged, slack_engine} ->
          merged_timeline(org, agent, kind_filter, place_filter, slack_engine)
      end
    end
  end

  # ---- timeline engines ----

  defp slack_timeline(org, agent, kind, place_filter, cursor) do
    cond do
      not is_nil(kind) and kind not in @slack_kinds ->
        {:ok, empty_timeline("slack", agent.agent_id)}

      true ->
        case slack_place_lookup(org, agent, place_filter) do
          :no ->
            {:ok, empty_timeline("slack", agent.agent_id)}

          :unavailable ->
            {:error, 503, "runtime_unavailable",
             "Slack triage posture is temporarily unavailable.", %{"provider" => "slack"}}

          :yes ->
            with {:ok, page} <-
                   DashboardTriage.activity(org, %{
                     "agent" => agent.agent_id,
                     "_resolved_agent" => agent,
                     "kind" => kind,
                     "channel" => place_filter,
                     "cursor" => cursor
                   }) do
              items =
                (page["items"] || [])
                |> Enum.map(&normalize_slack_item/1)
                |> maybe_filter_place(place_filter)

              unavailable =
                if page["intake_status"] == "unavailable", do: ["slack_intake"], else: []

              {:ok,
               %{
                 "mode" => "triage_timeline",
                 "provider_filter" => "slack",
                 "agent_id" => agent.agent_id,
                 "items" => items,
                 "next_cursor" => page["next_cursor"],
                 "truncated" => not is_nil(page["next_cursor"]),
                 "unavailable" => unavailable
               }}
            end
        end
    end
  end

  defp group_timeline(org, agent, group_provider, kind, place_filter, cursor) do
    if not is_nil(kind) and kind not in @group_kinds do
      {:ok, empty_timeline(group_provider, agent.agent_id)}
    else
      with {:ok, page} <-
             DashboardLarkSuiteTriage.activity(org, %{
               "agent" => agent.agent_id,
               "_resolved_agent" => agent,
               "provider" => group_provider,
               "kind" => kind,
               "chat" => place_filter,
               "cursor" => cursor
             }) do
        items =
          (page["items"] || [])
          |> Enum.filter(&(&1["provider"] == group_provider))
          |> Enum.map(&normalize_group_item/1)
          |> maybe_filter_place(place_filter)

        {:ok,
         %{
           "mode" => "triage_timeline",
           "provider_filter" => group_provider,
           "agent_id" => agent.agent_id,
           "items" => items,
           "next_cursor" => page["next_cursor"],
           "truncated" => not is_nil(page["next_cursor"]),
           "unavailable" => []
         }}
      end
    end
  end

  # On Slack group triage the group activity holds the Slack batches, and
  # the older engine's activity is not read.
  defp merged_timeline(org, agent, kind, place_filter, slack_engine) do
    slack_kind_ok? = slack_engine == :slack and (is_nil(kind) or kind in @slack_kinds)

    slack_lookup =
      if slack_kind_ok?, do: slack_place_lookup(org, agent, place_filter), else: :no

    group_applicable? = is_nil(kind) or kind in @group_kinds

    {slack_items, slack_has_more?, unavailable} =
      case slack_lookup do
        :yes ->
          case safely(fn ->
                 DashboardTriage.activity(org, %{
                   "agent" => agent.agent_id,
                   "_resolved_agent" => agent,
                   "kind" => kind,
                   "channel" => place_filter
                 })
               end) do
            {:ok, %{"items" => items} = page} ->
              normalized =
                items
                |> Enum.map(&normalize_slack_item/1)
                |> maybe_filter_place(place_filter)

              unavail =
                if page["intake_status"] == "unavailable", do: ["slack_intake"], else: []

              {normalized, not is_nil(page["next_cursor"]), unavail}

            _ ->
              {[], false, ["slack"]}
          end

        :no ->
          {[], false, []}

        :unavailable ->
          {[], false, ["slack"]}
      end

    {group_items, group_has_more?, unavailable} =
      if group_applicable? do
        case safely(fn ->
               DashboardLarkSuiteTriage.activity(org, %{
                 "agent" => agent.agent_id,
                 "_resolved_agent" => agent,
                 "kind" => kind,
                 "chat" => place_filter
               })
             end) do
          {:ok, %{"items" => items} = page} ->
            normalized =
              items
              |> Enum.map(&normalize_group_item/1)
              |> maybe_filter_place(place_filter)

            {normalized, not is_nil(page["next_cursor"]), unavailable}

          _ ->
            {[], false, unavailable ++ ["group_chat"]}
        end
      else
        {[], false, unavailable}
      end

    combined =
      (slack_items ++ group_items)
      |> Enum.sort_by(&{&1["at_ms"] || 0, &1["id"] || ""}, :desc)

    items = Enum.take(combined, @merged_limit)
    truncated = length(combined) > @merged_limit or slack_has_more? or group_has_more?

    {:ok,
     %{
       "mode" => "triage_timeline",
       "provider_filter" => nil,
       "agent_id" => agent.agent_id,
       "items" => items,
       "next_cursor" => nil,
       "truncated" => truncated,
       "unavailable" =>
         if(slack_engine == :unknown, do: ["slack" | unavailable], else: unavailable)
     }}
  end

  defp empty_timeline(provider, agent_id) do
    %{
      "mode" => "triage_timeline",
      "provider_filter" => provider,
      "agent_id" => agent_id,
      "items" => [],
      "next_cursor" => nil,
      "truncated" => false,
      "unavailable" => []
    }
  end

  defp maybe_filter_place(items, nil), do: items

  defp maybe_filter_place(items, place_id) do
    Enum.filter(items, &(get_in(&1, ["place", "id"]) == place_id))
  end

  defp slack_place_lookup(_org, _agent, nil), do: :yes

  defp slack_place_lookup(org, agent, channel_id) do
    case safely(fn -> Triage.connect_posture_for_project(org, agent.project_id) end) do
      {:ok, %{connects: connects, unavailable_groups: unavailable}} ->
        matched? =
          Enum.any?(connects, fn connect ->
            connect[:inbound_agent_id] == agent.salix_agent_id and
              Enum.any?(connect[:configured_channels] || [], &(&1.channel_id == channel_id))
          end)

        agent_unavailable? =
          Enum.any?(
            unavailable,
            &(&1[:project_id] == agent.project_id or &1[:group_id] == agent.group_id)
          )

        cond do
          matched? -> :yes
          agent_unavailable? -> :unavailable
          true -> :no
        end

      _unavailable ->
        :unavailable
    end
  end

  # ---- dispatch ----

  defp do_set_source(:slack, org, user, agent, connect_id, enabled) do
    DashboardTriage.set_source(org, user, connect_id, %{
      "agent" => agent.agent_id,
      "_resolved_agent" => agent,
      "enabled" => enabled
    })
  end

  defp do_set_source(_provider, org, user, agent, connect_id, enabled) do
    DashboardLarkSuiteTriage.set_source(org, user, connect_id, %{
      "agent" => agent.agent_id,
      "_resolved_agent" => agent,
      "enabled" => enabled
    })
  end

  defp do_add_chats(:slack, org, user, agent, connect_id, places) do
    DashboardTriage.add_channels(org, user, connect_id, %{
      "agent" => agent.agent_id,
      "_resolved_agent" => agent,
      "channel_ids" => Enum.map(places, & &1["id"])
    })
  end

  defp do_add_chats(_provider, org, user, agent, connect_id, places) do
    DashboardLarkSuiteTriage.add_chats(org, user, connect_id, %{
      "agent" => agent.agent_id,
      "_resolved_agent" => agent,
      "chats" => places
    })
  end

  defp do_set_chat(:slack, org, user, agent, connect_id, place_id, enabled) do
    DashboardTriage.set_channel(org, user, connect_id, place_id, %{
      "agent" => agent.agent_id,
      "_resolved_agent" => agent,
      "enabled" => enabled
    })
  end

  defp do_set_chat(_provider, org, user, agent, connect_id, place_id, enabled) do
    DashboardLarkSuiteTriage.set_chat(org, user, connect_id, place_id, %{
      "agent" => agent.agent_id,
      "_resolved_agent" => agent,
      "enabled" => enabled
    })
  end

  # ---- scoped overview aggregation ----

  defp read_roster(org, nil), do: safely(fn -> Triage.router_agents(org) end)

  defp read_roster(org, %Project{} = project),
    do: safely(fn -> Triage.router_agents_for_project(org, project) end)

  defp read_slack_overview(org, nil, _roster_result) do
    safely(fn -> DashboardTriage.overview(org) end)
  end

  defp read_slack_overview(org, %Project{} = project, {:ok, agents}) do
    posture = safely(fn -> Triage.connect_posture_for_project(org, project) end)

    entries =
      Enum.map(agents, fn agent ->
        {sources, incomplete?} =
          case posture do
            {:ok, %{connects: connects, unavailable_groups: groups}} ->
              {connects
               |> Enum.filter(&(&1[:inbound_agent_id] == agent.salix_agent_id))
               |> Enum.sort_by(&{&1[:app_name] || "", &1[:workspace_name] || "", &1.connect_id}),
               Enum.any?(
                 groups,
                 &(&1[:project_id] == agent.project_id or &1[:group_id] == agent.group_id)
               )}

            _unavailable ->
              {[], true}
          end

        %{
          "id" => agent.agent_id,
          "name" => agent_display_name(agent),
          "project_id" => agent.project_id,
          "project_name" => agent.project_name,
          "state" =>
            cond do
              incomplete? and sources == [] -> "unavailable"
              incomplete? -> "partial"
              sources == [] -> "empty"
              true -> "ready"
            end,
          "sources" =>
            Enum.map(sources, fn connect ->
              %{
                "connect_id" => connect.connect_id,
                "bot_name" => present(connect[:app_name]),
                "workspace_name" => present(connect[:workspace_name]),
                "enabled" => connect[:triage_enabled] == true,
                "channels" =>
                  Enum.map(connect[:configured_channels] || [], fn channel ->
                    %{
                      "id" => channel.channel_id,
                      "name" => channel[:channel_name],
                      "enabled" => channel[:enabled] == true
                    }
                  end)
              }
            end)
        }
      end)

    posture_status = if match?({:ok, _}, posture), do: "ok", else: "unavailable"

    unavailable_projects =
      case posture do
        {:ok, %{unavailable_groups: groups}} -> Enum.map(groups, & &1[:project_name])
        _ -> [project.name]
      end

    {:ok,
     %{
       "agents_status" => "ok",
       "agents" => entries,
       "posture_status" => posture_status,
       "unavailable_projects" => unavailable_projects
     }}
  end

  defp read_slack_overview(_org, %Project{}, _error), do: {:error, :unavailable}

  # When a single project is requested, query only its group(s) instead of
  # fanning out across every group in the organization.
  defp read_group_overview(org, nil, _roster_result) do
    safely(fn -> DashboardLarkSuiteTriage.overview(org) end)
  end

  defp read_group_overview(org, %Project{id: project_id}, {:ok, agents}) do
    project_agents = Enum.filter(agents, &(&1.project_id == project_id))

    entries =
      Enum.map(project_agents, fn agent ->
        result = safely(fn -> LarkSuiteTriage.call(org, agent.group_id, :overview, %{}) end)
        project_group_agent_overview(agent, result)
      end)
      |> Enum.reject(&is_nil/1)

    {:ok, %{"agents" => entries}}
  end

  defp read_group_overview(_org, %Project{}, _error), do: {:error, :unavailable}

  defp project_group_agent_overview(
         agent,
         {:ok, %{router_agent_id: router, connects: connects} = overview}
       ) do
    if router == agent.salix_agent_id do
      %{
        "id" => agent.agent_id,
        "name" => agent_display_name(agent),
        "project_id" => agent.project_id,
        "project_name" => agent.project_name,
        "state" => if(connects == [], do: "empty", else: "ready"),
        "slack_group_triage" => slack_group_triage(overview),
        "sources" =>
          connects
          |> Enum.sort_by(&{&1.provider, &1.app_name || "", &1.connect_id})
          |> Enum.map(fn source ->
            %{
              "connect_id" => source.connect_id,
              "provider" => source.provider,
              "app_name" => source.app_name,
              "enabled" => source.enabled,
              "reads_all_messages" => Map.get(source, :reads_all_messages),
              "chats" =>
                for(
                  chat <- source.chats,
                  do: %{
                    "id" => chat.chat_id,
                    "name" => present(chat.chat_name),
                    "enabled" => chat.enabled
                  }
                )
            }
          end)
      }
    else
      nil
    end
  end

  defp project_group_agent_overview(agent, _unavailable) do
    %{
      "slack_group_triage" => nil,
      "id" => agent.agent_id,
      "name" => agent_display_name(agent),
      "project_id" => agent.project_id,
      "project_name" => agent.project_name,
      "state" => "unavailable",
      "sources" => []
    }
  end

  defp agent_display_name(%{agent_name: name, project_name: project}) do
    if is_binary(name) and String.trim(name) != "" and
         String.downcase(String.trim(name)) != "router",
       do: name,
       else: project
  end

  defp merge_slack_overview(acc, :skipped, _project_by_agent, _project), do: {acc, false}

  defp merge_slack_overview(
         acc,
         {:ok, %{"agents" => agents} = overview},
         project_by_agent,
         project
       ) do
    unavailable_projects = List.wrap(overview["unavailable_projects"])

    global_degraded? =
      overview["agents_status"] != "ok" or
        overview["posture_status"] != "ok" or
        (is_nil(project) and unavailable_projects != []) or
        (not is_nil(project) and project.name in unavailable_projects)

    merged =
      Enum.reduce(agents, acc, fn agent, map ->
        sources =
          Enum.map(agent["sources"] || [], fn source ->
            %{
              "provider" => "slack",
              "connect_id" => source["connect_id"],
              "name" => source["bot_name"] || source["workspace_name"] || source["connect_id"],
              "enabled" => source["enabled"] == true,
              "reads_all_messages" => nil,
              "places" =>
                Enum.map(source["channels"] || [], fn ch ->
                  %{
                    "id" => ch["id"],
                    "name" => ch["name"],
                    "enabled" => ch["enabled"] == true
                  }
                end)
            }
          end)

        upsert_swarm(map, agent, project_by_agent, sources, :slack_state, agent["state"])
      end)

    {merged, global_degraded?}
  end

  defp merge_slack_overview(acc, _error, _project_by_agent, _project), do: {acc, true}

  # Which engine serves the organization's Slack, from the group overview:
  # `:group` when a Swarm says its tenant is on Slack group triage, `:slack`
  # when one says it is not, `:unknown` when none can say (an organization
  # without a Swarm has nothing to show either way).
  defp slack_engine({:ok, %{"agents" => agents}}, roster_result) do
    flags = Enum.map(agents, & &1["slack_group_triage"])

    cond do
      true in flags -> :group
      false in flags -> :slack
      roster_result == {:ok, []} -> :slack
      true -> :unknown
    end
  end

  defp slack_engine(_unavailable, {:ok, []}), do: :slack
  defp slack_engine(_unavailable, _roster_result), do: :unknown

  defp slack_group_triage(%{slack_group_triage: on?}) when is_boolean(on?), do: on?
  defp slack_group_triage(_overview), do: nil

  defp merge_group_overview(acc, :skipped, _project_by_agent, _filter, _project),
    do: {acc, false}

  defp merge_group_overview(
         acc,
         {:ok, %{"agents" => agents}},
         project_by_agent,
         provider_filter,
         _project
       ) do
    merged =
      Enum.reduce(agents, acc, fn agent, map ->
        sources =
          (agent["sources"] || [])
          |> Enum.filter(fn source ->
            is_nil(provider_filter) or source["provider"] == provider_filter
          end)
          |> Enum.map(fn source ->
            %{
              "provider" => source["provider"],
              "connect_id" => source["connect_id"],
              "name" => source["app_name"] || source["connect_id"],
              "enabled" => source["enabled"] == true,
              "reads_all_messages" => source["reads_all_messages"],
              "places" =>
                Enum.map(source["chats"] || [], fn chat ->
                  %{
                    "id" => chat["id"],
                    "name" => chat["name"],
                    "enabled" => chat["enabled"] == true
                  }
                end)
            }
          end)

        upsert_swarm(map, agent, project_by_agent, sources, :group_state, agent["state"])
      end)

    {merged, false}
  end

  defp merge_group_overview(acc, _error, _project_by_agent, _filter, _project), do: {acc, true}

  defp upsert_swarm(map, agent, project_by_agent, new_sources, state_key, engine_state) do
    agent_id = agent["id"]
    project_id = agent["project_id"] || Map.get(project_by_agent, agent_id)

    Map.update(
      map,
      agent_id,
      %{
        "agent_id" => agent_id,
        "agent_name" => agent["name"],
        "project_id" => project_id,
        "project_name" => agent["project_name"],
        "sources" => new_sources,
        state_key => engine_state || "ready"
      },
      fn existing ->
        existing
        |> Map.put("sources", existing["sources"] ++ new_sources)
        |> Map.put(state_key, engine_state || "ready")
      end
    )
  end

  defp finalize_swarm_state(
         swarm,
         include_slack?,
         include_group?,
         slack_unavailable?,
         group_unavailable?
       ) do
    slack_default = if slack_unavailable?, do: "unavailable", else: "empty"
    group_default = if group_unavailable?, do: "unavailable", else: "empty"

    states =
      []
      |> then(
        &if(include_slack?, do: [Map.get(swarm, :slack_state, slack_default) | &1], else: &1)
      )
      |> then(
        &if(include_group?, do: [Map.get(swarm, :group_state, group_default) | &1], else: &1)
      )

    state =
      cond do
        states != [] and Enum.all?(states, &(&1 == "unavailable")) -> "unavailable"
        Enum.any?(states, &(&1 in ["unavailable", "partial"])) -> "partial"
        swarm["sources"] == [] -> "empty"
        true -> "ready"
      end

    Map.put(swarm, "state", state)
  end

  defp any_engine_degraded?(swarms, :slack),
    do: Enum.any?(swarms, &(Map.get(&1, :slack_state) in ["unavailable", "partial"]))

  defp any_engine_degraded?(swarms, :group),
    do: Enum.any?(swarms, &(Map.get(&1, :group_state) in ["unavailable", "partial"]))

  defp maybe_filter_project(swarms, nil), do: swarms

  defp maybe_filter_project(swarms, %Project{id: project_id, name: project_name}) do
    Enum.filter(swarms, fn swarm ->
      if is_binary(swarm["project_id"]),
        do: swarm["project_id"] == project_id,
        else: swarm["project_name"] == project_name
    end)
  end

  # ---- timeline normalization (never emits ResponseSanitizer secret keys) ----

  defp normalize_slack_item(item) do
    source = item["source"] || %{}
    communication = item["communication"] || %{}

    %{
      "id" => item["id"],
      "provider" => "slack",
      "place" => %{
        "id" => source["channel_id"],
        "name" => nil
      },
      "state" => item["state"] || item["kind"],
      "kind" => communication["kind"] || item["kind"],
      "reason_code" => communication["reason"],
      "reaction" => communication["emoji"],
      "task_title" => nil,
      "task_conversation_id" => nil,
      "error_code" => nil,
      "at_ms" => item["at"],
      "message_count" => source["message_count"] || length(item["messages"] || [])
    }
  end

  defp normalize_group_item(item) do
    %{
      "id" => item["id"],
      "provider" => item["provider"],
      "place" => %{
        "id" => item["chat_id"],
        "name" => item["chat_name"]
      },
      "state" => item["state"],
      "kind" => item["kind"],
      "reason_code" => item["reason_code"],
      "reaction" => item["reaction"],
      "task_title" => item["task_title"],
      "task_conversation_id" => item["task_conversation_id"],
      "error_code" => item["error_code"],
      "at_ms" => item["at_ms"],
      "message_count" => item["message_count"]
    }
  end

  # ---- resolution & validation ----

  # Which engine serves `provider` for the Swarm: `:slack`, the older Slack
  # triage, or `{:group, provider}`. Slack is group triage when the Swarm's
  # tenant is on Slack group triage; a write never guesses when that cannot
  # be read.
  defp engine(_org, _agent, provider) when provider in @group_providers,
    do: {:ok, {:group, provider}}

  defp engine(org, agent, "slack") do
    case safely(fn -> LarkSuiteTriage.call(org, agent.group_id, :overview, %{}) end) do
      {:ok, %{slack_group_triage: true}} ->
        {:ok, {:group, "slack"}}

      {:ok, %{slack_group_triage: false}} ->
        {:ok, :slack}

      _unavailable_or_unsaid ->
        {:error, 503, "runtime_unavailable", "Triage posture is temporarily unavailable.",
         %{"provider" => "slack"}}
    end
  end

  # When the engine of Slack cannot be read, a Slack timeline is
  # unavailable, and a merged one leaves Slack out: the older engine is
  # never read in its place.
  defp timeline_engine(org, agent, "slack"), do: engine(org, agent, "slack")

  defp timeline_engine(org, agent, nil) do
    case engine(org, agent, "slack") do
      {:ok, slack} -> {:ok, {:merged, slack}}
      _unavailable -> {:ok, {:merged, :unknown}}
    end
  end

  defp timeline_engine(org, agent, provider), do: engine(org, agent, provider)

  # A group-chat timeline cursor, Slack's too on Slack group triage.
  defp validate_group_slack_cursor({:group, "slack"}, cursor),
    do: valid_group_cursor("slack", cursor)

  defp validate_group_slack_cursor(_engine, _cursor), do: :ok

  defp resolve_target_agent(org, project, params) do
    requested_agent = present(params["agent"])

    cond do
      is_binary(requested_agent) ->
        case safely(fn -> Triage.fetch_router_agent(org, requested_agent, project) end) do
          {:ok, agent} ->
            {:ok, agent}

          {:error, :not_found} ->
            {:error, 404, "agent_not_found", "No matching Router agent was found for this swarm.",
             %{}}

          {:error, :agent_ambiguous} ->
            {:error, 400, "agent_ambiguous",
             "Multiple agents match that reference. Pass an agent ID instead.", %{}}

          _error ->
            {:error, 503, "runtime_unavailable", "Triage agents are unavailable.", %{}}
        end

      match?(%Project{}, project) ->
        case safely(fn -> Triage.router_agents_for_project(org, project) end) do
          {:ok, [agent]} ->
            {:ok, agent}

          {:ok, []} ->
            {:error, 404, "agent_not_found", "No matching Router agent was found for this swarm.",
             %{}}

          {:ok, many} ->
            {:error, 400, "agent_required",
             "Multiple Router agents match. Pass --project or --agent.",
             %{"agent_ids" => Enum.map(many, & &1.agent_id)}}

          _error ->
            {:error, 503, "runtime_unavailable", "Triage agents are unavailable.", %{}}
        end

      true ->
        case safely(fn -> Triage.router_agents(org) end) do
          {:ok, [agent]} ->
            {:ok, agent}

          {:ok, []} ->
            {:error, 404, "agent_not_found", "No matching Router agent was found for this swarm.",
             %{}}

          {:ok, many} ->
            {:error, 400, "agent_required",
             "Multiple Router agents match. Pass --project or --agent.",
             %{"agent_ids" => Enum.map(many, & &1.agent_id)}}

          _error ->
            {:error, 503, "runtime_unavailable", "Triage agents are unavailable.", %{}}
        end
    end
  end

  # Resolves and verifies the connect against the exact target agent and
  # requested provider — for both explicit --connect and auto-selection — and
  # returns 503 when that agent's posture cannot be read.
  defp resolve_connect_id(org, agent, :slack, requested) do
    case safely(fn -> Triage.connect_posture_for_project(org, agent.project_id) end) do
      {:ok, %{connects: connects, unavailable_groups: unavailable}} ->
        agent_unavailable? =
          Enum.any?(
            unavailable,
            &(&1[:project_id] == agent.project_id or &1[:group_id] == agent.group_id)
          )

        sources =
          connects
          |> Enum.filter(&(&1[:inbound_agent_id] == agent.salix_agent_id))
          |> Enum.map(&%{"connect_id" => &1.connect_id, "provider" => "slack"})

        select_verified_connect(sources, "slack", present(requested), agent_unavailable?)

      _unavailable ->
        {:error, 503, "runtime_unavailable", "Slack triage posture is temporarily unavailable.",
         %{"provider" => "slack"}}
    end
  end

  defp resolve_connect_id(org, agent, {:group, group_provider}, requested) do
    case safely(fn -> LarkSuiteTriage.call(org, agent.group_id, :overview, %{}) end) do
      {:ok, %{router_agent_id: router, connects: connects}}
      when router == agent.salix_agent_id ->
        sources =
          connects
          |> Enum.filter(&(&1.provider == group_provider))
          |> Enum.map(&%{"connect_id" => &1.connect_id, "provider" => &1.provider})

        select_verified_connect(sources, group_provider, present(requested), false)

      {:ok, _other_router} ->
        {:error, 404, "source_not_found",
         "This swarm has no #{group_provider} triage connection.",
         %{"provider" => group_provider}}

      _unavailable ->
        {:error, 503, "runtime_unavailable",
         "Group chat triage posture is temporarily unavailable.", %{"provider" => group_provider}}
    end
  end

  defp select_verified_connect(sources, provider, requested_id, degraded?)
       when is_binary(requested_id) do
    case Enum.find(sources, &(&1["connect_id"] == requested_id)) do
      %{"connect_id" => id} ->
        {:ok, id}

      nil when degraded? ->
        {:error, 503, "runtime_unavailable",
         "Triage posture for this swarm is temporarily unavailable.", %{"provider" => provider}}

      nil ->
        {:error, 404, "source_not_found",
         "No #{provider} triage connection matching #{requested_id} was found on this swarm.",
         %{"provider" => provider, "connect_id" => requested_id}}
    end
  end

  defp select_verified_connect(sources, provider, nil, degraded?) do
    cond do
      degraded? ->
        {:error, 503, "runtime_unavailable",
         "Triage posture for this swarm is temporarily unavailable.", %{"provider" => provider}}

      length(sources) == 1 ->
        {:ok, hd(sources)["connect_id"]}

      sources == [] ->
        {:error, 404, "source_not_found", "This swarm has no #{provider} triage connection.",
         %{"provider" => provider}}

      true ->
        {:error, 400, "connect_required",
         "This swarm has multiple #{provider} connections. Pass --connect.",
         %{"provider" => provider, "connect_ids" => Enum.map(sources, & &1["connect_id"])}}
    end
  end

  defp require_provider(value) do
    case optional_provider(value) do
      {:ok, nil} ->
        {:error, 400, "provider_required",
         "Pass --provider with one of: slack, feishu, lark, telegram.",
         %{"supported" => @providers}}

      other ->
        other
    end
  end

  defp optional_provider(nil), do: {:ok, nil}
  defp optional_provider(""), do: {:ok, nil}

  defp optional_provider(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    cond do
      normalized == "" ->
        {:ok, nil}

      normalized in @providers ->
        {:ok, normalized}

      true ->
        {:error, 400, "invalid_provider",
         "Unsupported triage provider. Use slack, feishu, lark, or telegram.",
         %{"provider" => value, "supported" => @providers}}
    end
  end

  defp optional_provider(_value) do
    {:error, 400, "invalid_provider",
     "Unsupported triage provider. Use slack, feishu, lark, or telegram.",
     %{"supported" => @providers}}
  end

  defp optional_kind(nil), do: {:ok, nil}
  defp optional_kind(""), do: {:ok, nil}

  defp optional_kind(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()

    cond do
      normalized == "" ->
        {:ok, nil}

      normalized in @all_kinds ->
        {:ok, normalized}

      true ->
        {:error, 400, "invalid_kind",
         "Unsupported triage kind. Use reply, reaction, silence, delegate, or investigation.",
         %{"kind" => value, "supported" => @all_kinds}}
    end
  end

  defp optional_kind(_value) do
    {:error, 400, "invalid_kind",
     "Unsupported triage kind. Use reply, reaction, silence, delegate, or investigation.",
     %{"supported" => @all_kinds}}
  end

  defp validate_timeline_cursor(nil, cursor) do
    if is_binary(present(cursor)) do
      {:error, 400, "cursor_requires_provider",
       "Pass --provider slack, feishu, lark, or telegram when paginating with --cursor.", %{}}
    else
      :ok
    end
  end

  defp validate_timeline_cursor(provider, cursor) when provider in @group_providers,
    do: valid_group_cursor(provider, cursor)

  defp validate_timeline_cursor(_provider, _cursor), do: :ok

  defp valid_group_cursor(provider, cursor) do
    case present(cursor) do
      nil ->
        :ok

      raw ->
        case String.split(raw, ":", parts: 2) do
          [us, id] ->
            with {int, ""} <- Integer.parse(us),
                 true <- byte_size(id) > 0 and byte_size(id) <= 128,
                 {:ok, %DateTime{year: year}} when year in 1970..9999 <-
                   DateTime.from_unix(int, :microsecond) do
              :ok
            else
              _invalid ->
                {:error, 400, "invalid_cursor", "Invalid timeline cursor.",
                 %{"provider" => provider}}
            end

          _invalid ->
            {:error, 400, "invalid_cursor", "Invalid timeline cursor.", %{"provider" => provider}}
        end
    end
  end

  defp require_boolean(value, _name) when is_boolean(value), do: {:ok, value}

  defp require_boolean(_value, name) do
    {:error, 400, "invalid_#{name}", "Field `#{name}` must be a boolean.", %{}}
  end

  defp require_places(places) when is_list(places) do
    normalized =
      for place <- places,
          is_map(place),
          id = present(place["id"]),
          is_binary(id),
          do: %{"id" => id, "name" => present(place["name"])}

    if normalized != [] do
      {:ok, normalized}
    else
      {:error, 400, "places_required", "Pass at least one --chat <id> to add.", %{}}
    end
  end

  defp require_places(_other),
    do: {:error, 400, "places_required", "Pass at least one --chat <id> to add.", %{}}

  defp require_place_id(params) do
    case present(params["id"]) || present(params["place_id"]) do
      id when is_binary(id) ->
        {:ok, id}

      nil ->
        {:error, 400, "place_id_required", "Pass --chat <id>.", %{}}
    end
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil

  defp safely(fun) do
    fun.()
  rescue
    _exception -> {:error, :unavailable}
  catch
    :exit, _reason -> {:error, :unavailable}
  end
end
