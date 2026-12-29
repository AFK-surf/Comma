defmodule SalixIM.GroupTriage.Admin do
  @moduledoc """
  The admin reads and writes of Feishu, Lark, Telegram and Slack group triage
  that BFT calls over its Salix seam
  (`BridgeForTeams.Salix.Client.lark_suite_triage/2`). Every request names
  `tenant_id` and `group_id`; the Group must belong to the tenant, and its
  Router is the Agent a source answers as. Slack records live in Slack's own
  tables (`SalixIM.GroupTriage.store/1`).

  Message text leaves only through `reveal/1`, which BFT calls after it has
  recorded the access audit.
  """

  alias SalixIM.{GroupDirectory, GroupTriage, ProviderConnects}
  alias SalixIM.GroupTriage.Adapter
  alias SalixIM.Ports.GroupTriageScope

  @providers Adapter.providers()
  @max_new_chats 20

  @doc "Calls one admin function by name; an unknown name is refused."
  @spec call(atom(), map()) :: {:ok, term()} | {:error, term()}
  def call(function, request)
      when function in [:overview, :chats, :set_source, :add_chats, :set_chat, :activity, :reveal] and
             is_map(request),
      do: apply(__MODULE__, function, [request])

  def call(_function, _request), do: {:error, :invalid_request}

  @doc """
  The Group's Feishu, Lark, Telegram and Slack connects with their triage
  switch and chats. A Telegram connect also says whether its bot reads every group
  message (`reads_all_messages`: privacy mode off when it was connected).
  """
  def overview(request) do
    with {:ok, group} <- group(request),
         {:ok, connects} <- ProviderConnects.list_group_im_connects(group["group_id"]),
         {:ok, sources} <- group_sources(group) do
      by_connect = Map.new(sources, &{{&1.provider, &1.connect_id}, &1})

      {:ok,
       %{
         router_agent_id: group["router_agent_id"],
         connects:
           for connect <- connects,
               connect["provider"] in @providers,
               is_nil(connect["disabled_at"]),
               connect["owner_only"] != true,
               connect["managed_by"] != "comma_product" do
             source = by_connect[{connect["provider"], connect["connect_id"]}]

             %{
               connect_id: connect["connect_id"],
               provider: connect["provider"],
               app_name: present(connect["app_name"]) || present(connect["bot_display_name"]),
               enabled:
                 source != nil and source.enabled and
                   source.router_agent_id == group["router_agent_id"],
               chats:
                 for(
                   chat <- (source && source.chats) || [],
                   do: %{chat_id: chat.chat_id, chat_name: chat.chat_name, enabled: chat.enabled}
                 )
             }
             |> Map.merge(Adapter.for(connect["provider"]).overview_fields(connect))
           end
       }}
    end
  end

  @doc """
  The group chats the connect's bot is in, as far as its platform can list
  them, or the one chat `chat_id` names, resolved to its name.
  """
  def chats(request) do
    with {:ok, group} <- group(request),
         :ok <- require_router(group, request),
         {:ok, connect} <- connect(group, request) do
      adapter = Adapter.for(connect["provider"])

      case present(request[:chat_id]) do
        nil -> adapter.list_chats(connect)
        chat_id -> adapter.one_chat(connect, chat_id)
      end
    end
  end

  @doc "Turns a connect's triage on or off (`enabled`, `updated_by`)."
  def set_source(request) do
    with {:ok, group} <- group(request),
         :ok <- require_router(group, request),
         {:ok, connect} <- connect(group, request),
         true <- is_boolean(request[:enabled]) || {:error, :invalid_request},
         true <- connect["owner_only"] != true || {:error, :owner_only_connect},
         true <-
           (not request[:enabled] or
              present(Adapter.for(connect["provider"]).bot_identity(connect)) != nil) ||
             {:error, :bot_identity_missing},
         {:ok, knowledge_project_id} <-
           resolve_project_for_admin(group["tenant_id"], group["group_id"], request[:enabled]),
         {:ok, source} <-
           GroupTriage.store(connect["provider"]).upsert_source(%{
             tenant_id: group["tenant_id"],
             provider: connect["provider"],
             connect_id: connect["connect_id"],
             group_id: group["group_id"],
             router_agent_id: group["router_agent_id"],
             enabled: request[:enabled],
             updated_by: request[:updated_by],
             knowledge_project_id: knowledge_project_id
           }) do
      {:ok, %{enabled: source.enabled}}
    end
  end

  @doc """
  Adds up to #{@max_new_chats} chats (`chats`: `chat_id`, optional
  `chat_name`) to a connect's triage. A chat without a name is read from the
  provider. Answers the chats added and those another Group already watches.
  """
  def add_chats(request) do
    with {:ok, group} <- group(request),
         :ok <- require_router(group, request),
         {:ok, connect} <- connect(group, request),
         {:ok, chats, invalid_ids} <- new_chats(connect, request[:chats]),
         {:ok, knowledge_project_id} <-
           resolve_project_for_admin(group["tenant_id"], group["group_id"], true),
         {:ok, _source} <- ensure_source(group, connect, request[:updated_by]) do
      results =
        Enum.map(chats, fn chat ->
          name =
            present(chat[:chat_name]) ||
              Adapter.for(connect["provider"]).chat_name(connect, chat.chat_id)

          %{
            tenant_id: group["tenant_id"],
            provider: connect["provider"],
            connect_id: connect["connect_id"],
            group_id: group["group_id"],
            chat_id: chat.chat_id,
            chat_name: name || "",
            knowledge_project_id: knowledge_project_id
          }
          |> add_chat()
          |> then(&{chat.chat_id, name, &1})
        end)

      store_failed =
        for({id, _name, {:error, reason}} <- results, not claimed?(reason), do: id)

      {:ok,
       %{
         added: for({id, _name, {:ok, _chat}} <- results, do: id),
         conflicts:
           for(
             {id, name, {:error, {:chat_already_claimed, owner}}} <- results,
             do: %{
               chat_id: id,
               chat_name: name,
               group_id: owner.group_id,
               connect_id: owner.connect_id
             }
           ),
         failed: Enum.uniq(invalid_ids ++ store_failed)
       }}
    end
  end

  @doc """
  Adds or enables one chat (`chat_id`, optional `chat_name`) for a connect's
  group triage, ensuring the connect's triage source exists first.
  """
  @spec add_or_enable_chat(map()) :: {:ok, term()} | {:error, term()}
  def add_or_enable_chat(request) when is_map(request) do
    with {:ok, group} <- group(request),
         :ok <- require_router(group, request),
         {:ok, connect} <- connect(group, request),
         chat_id when is_binary(chat_id) <-
           present(request[:chat_id]) || {:error, :invalid_request},
         {:ok, knowledge_project_id} <-
           resolve_project_for_admin(group["tenant_id"], group["group_id"], true),
         {:ok, _source} <- ensure_source(group, connect, request[:updated_by]) do
      name =
        present(request[:chat_name]) ||
          Adapter.for(connect["provider"]).chat_name(connect, chat_id)

      add_chat(%{
        tenant_id: group["tenant_id"],
        provider: connect["provider"],
        connect_id: connect["connect_id"],
        group_id: group["group_id"],
        chat_id: chat_id,
        chat_name: name || "",
        knowledge_project_id: knowledge_project_id
      })
    end
  end

  # A chat whose holder's connect was removed before its retirement released
  # it is released now and claimed once more.
  defp add_chat(%{provider: provider} = attrs) do
    store = GroupTriage.store(provider)

    case store.add_or_enable_chat(attrs) do
      {:error, {:chat_already_claimed, owner}} = claimed ->
        case ProviderConnects.release_retired_triage(
               attrs.tenant_id,
               provider,
               owner.group_id,
               owner.connect_id
             ) do
          :released -> store.add_or_enable_chat(attrs)
          _held_or_unknown -> claimed
        end

      result ->
        result
    end
  end

  @doc "Pauses or resumes one chat of a connect (`chat_id`, `enabled`)."
  def set_chat(request) do
    with {:ok, group} <- group(request),
         :ok <- require_router(group, request),
         {:ok, connect} <- connect(group, request),
         chat_id when is_binary(chat_id) <-
           present(request[:chat_id]) || {:error, :invalid_request},
         true <- is_boolean(request[:enabled]) || {:error, :invalid_request},
         {:ok, knowledge_project_id} <-
           resolve_project_for_admin(group["tenant_id"], group["group_id"], request[:enabled]) do
      store_opts =
        if request[:enabled], do: [knowledge_project_id: knowledge_project_id], else: []

      case GroupTriage.store(connect["provider"]).set_chat_enabled(
             group["tenant_id"],
             connect["provider"],
             connect["connect_id"],
             chat_id,
             request[:enabled],
             store_opts
           ) do
        {:ok, chat} ->
          if chat.group_id == group["group_id"],
            do: {:ok, %{chat_id: chat.chat_id, enabled: chat.enabled}},
            else: {:error, :not_found}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc "One page of the Router's triage activity, without message text."
  def activity(request) do
    with {:ok, group} <- group(request) do
      requested_router = present(request[:router_agent_id])
      current_router = group["router_agent_id"]

      if is_binary(requested_router) and requested_router != current_router do
        {:ok, %{router_agent_id: current_router, items: [], next_cursor: nil}}
      else
        opts = [
          provider: request[:provider],
          kind: request[:kind],
          chat_id: request[:chat_id],
          before: request[:before],
          limit: request[:limit] || 20
        ]

        with {:ok, page} <- activity_page(group, current_router, opts) do
          {:ok, Map.put(page, :router_agent_id, current_router)}
        end
      end
    end
  end

  @doc "One batch of the Router with its redacted message text (`batch_id`)."
  def reveal(request) do
    with {:ok, group} <- group(request),
         requested_router = present(request[:router_agent_id]),
         true <-
           (is_nil(requested_router) or requested_router == group["router_agent_id"]) ||
             {:error, :not_found},
         batch_id when is_binary(batch_id) <-
           present(request[:batch_id]) || {:error, :invalid_request},
         {:ok, batch} <-
           batch_store(batch_id).get_batch_for_reveal(
             group["tenant_id"],
             group["router_agent_id"],
             batch_id
           ) do
      {:ok,
       %{
         batch_id: batch.id,
         connect_id: batch.connect_id,
         reply_text: batch.reply_text,
         messages:
           Enum.map(batch.messages_json, fn message ->
             %{
               message_id: message["message_id"],
               sender_name: message["sender_name"],
               sent_at_ms: message["sent_at_ms"],
               text: message["text"]
             }
           end)
       }}
    end
  end

  ## Helpers

  defp group_sources(group) do
    with {:ok, shared} <-
           SalixStore.GroupTriage.list_group_sources(group["tenant_id"], group["group_id"]),
         {:ok, slack} <-
           SalixStore.SlackGroupTriage.list_group_sources(group["tenant_id"], group["group_id"]) do
      {:ok, shared ++ slack}
    end
  end

  # One provider's page, or, without one, the newest of both stores merged
  # by the shared `{inserted_at, id}` cursor.
  defp activity_page(group, router, opts) do
    case opts[:provider] do
      provider when is_binary(provider) ->
        GroupTriage.store(provider).list_activity(group["tenant_id"], router, opts)

      _all ->
        limit = opts[:limit] |> max(1) |> min(50)

        with {:ok, shared} <-
               SalixStore.GroupTriage.list_activity(group["tenant_id"], router, opts),
             {:ok, slack} <-
               SalixStore.SlackGroupTriage.list_activity(group["tenant_id"], router, opts) do
          items =
            Enum.sort_by(
              shared.items ++ slack.items,
              &{SalixStore.GroupTriage.to_us(&1.inserted_at), &1.id},
              :desc
            )

          {page, rest} = Enum.split(items, limit)
          more? = rest != [] or shared.next_cursor != nil or slack.next_cursor != nil

          next =
            case {more?, List.last(page)} do
              {true, %{} = last} -> {SalixStore.GroupTriage.to_us(last.inserted_at), last.id}
              _none -> nil
            end

          {:ok, %{items: page, next_cursor: next}}
        end
    end
  end

  defp batch_store("sgb_" <> _id), do: SalixStore.SlackGroupTriage
  defp batch_store(_batch_id), do: SalixStore.GroupTriage

  defp group(%{tenant_id: tenant_id, group_id: group_id})
       when is_binary(tenant_id) and is_binary(group_id) do
    case GroupDirectory.get_group(group_id) do
      {:ok, %{"tenant_id" => ^tenant_id, "router_agent_id" => router} = group}
      when is_binary(router) and router != "" ->
        {:ok, Map.put(group, "group_id", group_id)}

      {:ok, _other} ->
        {:error, :not_found}

      {:error, _reason} = error ->
        error
    end
  end

  defp group(_request), do: {:error, :invalid_request}

  defp connect(group, request) do
    expected_generation = present(request[:expected_generation])

    with connect_id when is_binary(connect_id) <-
           present(request[:connect_id]) || {:error, :invalid_request},
         {:ok, %{"tenant_id" => tenant_id} = connect} <-
           ProviderConnects.get_active_connect_by_id(group["group_id"], connect_id),
         true <- connect["provider"] in @providers || {:error, :not_found},
         true <- tenant_id == group["tenant_id"] || {:error, :not_found},
         true <- connect["managed_by"] != "comma_product" || {:error, :not_found},
         true <-
           (is_nil(expected_generation) or
              connect["connect_generation"] == expected_generation) ||
             {:error, :stale_connect_generation} do
      {:ok, connect}
    end
  end

  defp ensure_source(group, connect, updated_by) do
    case GroupTriage.store(connect["provider"]).list_group_sources(
           group["tenant_id"],
           group["group_id"]
         ) do
      {:ok, sources} ->
        case Enum.find(
               sources,
               &(&1.provider == connect["provider"] and &1.connect_id == connect["connect_id"])
             ) do
          nil ->
            GroupTriage.store(connect["provider"]).upsert_source(%{
              tenant_id: group["tenant_id"],
              provider: connect["provider"],
              connect_id: connect["connect_id"],
              group_id: group["group_id"],
              router_agent_id: group["router_agent_id"],
              enabled: false,
              updated_by: updated_by
            })

          source ->
            {:ok, source}
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp require_router(group, request) do
    current = group["router_agent_id"]

    case present(request[:router_agent_id]) do
      nil -> :ok
      ^current -> :ok
      _other -> {:error, :router_changed}
    end
  end

  defp new_chats(connect, chats) when is_list(chats) do
    deduped =
      chats
      |> Enum.flat_map(fn
        %{chat_id: id} = chat when is_binary(id) ->
          trimmed = String.trim(id)
          if trimmed != "", do: [%{chat_id: trimmed, chat_name: chat[:chat_name]}], else: []

        _invalid ->
          []
      end)
      |> Enum.uniq_by(& &1.chat_id)

    adapter = Adapter.for(connect["provider"])

    {valid, invalid} =
      Enum.split_with(deduped, &adapter.valid_chat_id?(connect, &1.chat_id))

    if valid != [] and length(deduped) <= @max_new_chats,
      do: {:ok, valid, Enum.map(invalid, & &1.chat_id)},
      else: {:error, :invalid_request}
  end

  defp new_chats(_connect, _chats), do: {:error, :invalid_request}

  defp resolve_project_for_admin(_tenant_id, _group_id, false), do: {:ok, nil}

  defp resolve_project_for_admin(tenant_id, group_id, true) do
    case GroupTriageScope.resolve_project_id(tenant_id, group_id) do
      {:ok, project_id} -> {:ok, project_id}
      :none -> {:ok, nil}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp claimed?({:chat_already_claimed, _owner}), do: true
  defp claimed?(_reason), do: false

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp present(_value), do: nil
end
