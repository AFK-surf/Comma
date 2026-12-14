defmodule BridgeForTeamsWeb.CLITriage do
  @moduledoc """
  Unified triage control-plane actions behind `/v1/cli/triage/*`.

  Serves Slack, Feishu, Lark and Telegram through the single group-chat triage
  surface (`DashboardLarkSuiteTriage` / `BridgeForTeams.LarkSuiteTriage`) behind
  one provider-neutral contract (`slack | feishu | lark | telegram`) for CLI and
  AI-agent operators.

  Every endpoint requires org admin/owner authorization (enforced by
  `CLIController`) and never returns un-audited message text.
  """

  alias BridgeForTeams.{LarkSuiteTriage, Triage}
  alias BridgeForTeams.Schema.{Organization, Project, User}
  alias BridgeForTeamsWeb.DashboardLarkSuiteTriage

  @providers ~w(slack feishu lark telegram)
  @kinds ~w(reply reaction silence delegate)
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
      group_result = read_group_overview(org, project, roster_result)

      {swarms_map, group_unavailable?} =
        merge_group_overview(%{}, group_result, project_by_agent, provider_filter)

      swarms =
        swarms_map
        |> Map.values()
        |> maybe_filter_project(project)
        |> Enum.map(&finalize_swarm_state(&1, group_unavailable?))
        |> Enum.sort_by(&{&1["project_name"] || "", &1["agent_name"] || "", &1["agent_id"]})

      unavailable =
        if group_unavailable? or any_degraded?(swarms) do
          [if(provider_filter == "slack", do: "slack", else: "group_chat")]
        else
          []
        end

      public_swarms = Enum.map(swarms, &Map.drop(&1, [:group_state]))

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
         {:ok, connect_id} <- resolve_connect_id(org, agent, provider, params["connect_id"]),
         {:ok, page} <-
           DashboardLarkSuiteTriage.chats(org, %{
             "agent" => agent.agent_id,
             "_resolved_agent" => agent,
             "connect" => connect_id,
             "chat_id" => present(params["id"]) || present(params["place_id"])
           }) do
      {:ok,
       %{
         "mode" => "triage_chats",
         "provider" => provider,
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

  @doc "Enables or disables triage monitoring on a source."
  @spec set_source(Organization.t(), User.t(), Project.t() | nil, map()) ::
          {:ok, map()} | {:error, integer(), String.t(), String.t(), map()}
  def set_source(%Organization{} = org, %User{} = user, project, params) do
    with {:ok, provider} <- require_provider(params["provider"]),
         {:ok, enabled} <- require_boolean(params["enabled"], "enabled"),
         {:ok, agent} <- resolve_target_agent(org, project, params),
         {:ok, connect_id} <- resolve_connect_id(org, agent, provider, params["connect_id"]),
         {:ok, result} <-
           DashboardLarkSuiteTriage.set_source(org, user, connect_id, %{
             "agent" => agent.agent_id,
             "_resolved_agent" => agent,
             "enabled" => enabled
           }) do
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
         {:ok, connect_id} <- resolve_connect_id(org, agent, provider, params["connect_id"]) do
      requested_ids = Enum.map(places, & &1["id"]) |> Enum.uniq()

      case DashboardLarkSuiteTriage.add_chats(org, user, connect_id, %{
             "agent" => agent.agent_id,
             "_resolved_agent" => agent,
             "chats" => places
           }) do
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
         {:ok, connect_id} <- resolve_connect_id(org, agent, provider, params["connect_id"]),
         {:ok, result} <-
           DashboardLarkSuiteTriage.set_chat(org, user, connect_id, place_id, %{
             "agent" => agent.agent_id,
             "_resolved_agent" => agent,
             "enabled" => enabled
           }) do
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
         {:ok, agent} <- resolve_target_agent(org, project, params) do
      place_filter = present(params["place"]) || present(params["id"])

      case provider_filter do
        nil ->
          merged_timeline(org, agent, kind_filter, place_filter)

        provider ->
          group_timeline(org, agent, provider, kind_filter, place_filter, params["cursor"])
      end
    end
  end

  defp group_timeline(org, agent, provider, kind, place_filter, cursor) do
    with {:ok, page} <-
           DashboardLarkSuiteTriage.activity(org, %{
             "agent" => agent.agent_id,
             "_resolved_agent" => agent,
             "provider" => provider,
             "kind" => kind,
             "chat" => place_filter,
             "cursor" => cursor
           }) do
      items =
        (page["items"] || [])
        |> Enum.filter(&(&1["provider"] == provider))
        |> Enum.map(&normalize_group_item/1)
        |> maybe_filter_place(place_filter)

      {:ok,
       %{
         "mode" => "triage_timeline",
         "provider_filter" => provider,
         "agent_id" => agent.agent_id,
         "items" => items,
         "next_cursor" => page["next_cursor"],
         "truncated" => not is_nil(page["next_cursor"]),
         "unavailable" => []
       }}
    end
  end

  defp merged_timeline(org, agent, kind, place_filter) do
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
          |> Enum.sort_by(&{&1["at_ms"] || 0, &1["id"] || ""}, :desc)

        taken = Enum.take(normalized, @merged_limit)
        truncated = length(normalized) > @merged_limit or not is_nil(page["next_cursor"])

        {:ok,
         %{
           "mode" => "triage_timeline",
           "provider_filter" => nil,
           "agent_id" => agent.agent_id,
           "items" => taken,
           "next_cursor" => nil,
           "truncated" => truncated,
           "unavailable" => []
         }}

      _ ->
        {:ok,
         %{
           "mode" => "triage_timeline",
           "provider_filter" => nil,
           "agent_id" => agent.agent_id,
           "items" => [],
           "next_cursor" => nil,
           "truncated" => false,
           "unavailable" => ["group_chat"]
         }}
    end
  end

  defp maybe_filter_place(items, nil), do: items

  defp maybe_filter_place(items, place_id) do
    Enum.filter(items, &(get_in(&1, ["place", "id"]) == place_id))
  end

  # ---- scoped overview aggregation ----

  defp read_roster(org, nil), do: safely(fn -> Triage.router_agents(org) end)

  defp read_roster(org, %Project{} = project),
    do: safely(fn -> Triage.router_agents_for_project(org, project) end)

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
         {:ok, %{router_agent_id: router, connects: connects}}
       ) do
    if router == agent.salix_agent_id do
      %{
        "id" => agent.agent_id,
        "name" => agent_display_name(agent),
        "project_id" => agent.project_id,
        "project_name" => agent.project_name,
        "state" => if(connects == [], do: "empty", else: "ready"),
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

  defp merge_group_overview(acc, {:ok, %{"agents" => agents}}, project_by_agent, provider_filter) do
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

        upsert_swarm(map, agent, project_by_agent, sources, agent["state"])
      end)

    {merged, false}
  end

  defp merge_group_overview(acc, _error, _project_by_agent, _filter), do: {acc, true}

  defp upsert_swarm(map, agent, project_by_agent, new_sources, engine_state) do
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
        :group_state => engine_state || "ready"
      },
      fn existing ->
        existing
        |> Map.put("sources", existing["sources"] ++ new_sources)
        |> Map.put(:group_state, engine_state || "ready")
      end
    )
  end

  defp finalize_swarm_state(swarm, group_unavailable?) do
    group_state =
      Map.get(swarm, :group_state, if(group_unavailable?, do: "unavailable", else: "empty"))

    state =
      cond do
        group_state == "unavailable" -> "unavailable"
        group_state == "partial" -> "partial"
        swarm["sources"] == [] -> "empty"
        true -> "ready"
      end

    Map.put(swarm, "state", state)
  end

  defp any_degraded?(swarms),
    do: Enum.any?(swarms, &(Map.get(&1, :group_state) in ["unavailable", "partial"]))

  defp maybe_filter_project(swarms, nil), do: swarms

  defp maybe_filter_project(swarms, %Project{id: project_id, name: project_name}) do
    Enum.filter(swarms, fn swarm ->
      if is_binary(swarm["project_id"]),
        do: swarm["project_id"] == project_id,
        else: swarm["project_name"] == project_name
    end)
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

  defp resolve_connect_id(org, agent, provider, requested) do
    case safely(fn -> LarkSuiteTriage.call(org, agent.group_id, :overview, %{}) end) do
      {:ok, %{router_agent_id: router, connects: connects}}
      when router == agent.salix_agent_id ->
        sources =
          connects
          |> Enum.filter(&(&1.provider == provider))
          |> Enum.map(&%{"connect_id" => &1.connect_id, "provider" => &1.provider})

        select_verified_connect(sources, provider, present(requested), false)

      {:ok, _other_router} ->
        {:error, 404, "source_not_found", "This swarm has no #{provider} triage connection.",
         %{"provider" => provider}}

      _unavailable ->
        {:error, 503, "runtime_unavailable",
         "Group chat triage posture is temporarily unavailable.", %{"provider" => provider}}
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

      normalized in @kinds ->
        {:ok, normalized}

      true ->
        {:error, 400, "invalid_kind",
         "Unsupported triage kind. Use reply, reaction, silence, or delegate.",
         %{"kind" => value, "supported" => @kinds}}
    end
  end

  defp optional_kind(_value) do
    {:error, 400, "invalid_kind",
     "Unsupported triage kind. Use reply, reaction, silence, or delegate.",
     %{"supported" => @kinds}}
  end

  defp validate_timeline_cursor(nil, cursor) do
    if is_binary(present(cursor)) do
      {:error, 400, "cursor_requires_provider",
       "Pass --provider slack, feishu, lark, or telegram when paginating with --cursor.", %{}}
    else
      :ok
    end
  end

  defp validate_timeline_cursor(provider, cursor), do: valid_group_cursor(provider, cursor)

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
