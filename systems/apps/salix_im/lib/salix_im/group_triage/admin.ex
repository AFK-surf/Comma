defmodule SalixIM.GroupTriage.Admin do
  @moduledoc """
  The admin reads and writes of Feishu, Lark and Telegram group triage that BFT calls
  over its Salix seam (`BridgeForTeams.Salix.Client.lark_suite_triage/2`).
  Every request names `tenant_id` and `group_id`; the Group must belong to the
  tenant, and its Router is the Agent a source answers as.

  Message text leaves only through `reveal/1`, which BFT calls after it has
  recorded the access audit.
  """

  alias SalixIM.{GroupDirectory, ProviderConnects}
  alias SalixIM.GroupTriage.Adapter
  alias SalixStore.GroupTriage, as: Store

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
  The Group's Feishu, Lark and Telegram connects with their triage switch and
  chats. A Telegram connect also says whether its bot reads every group
  message (`reads_all_messages`: privacy mode off when it was connected).
  """
  def overview(request) do
    with {:ok, group} <- group(request),
         {:ok, connects} <- ProviderConnects.list_group_im_connects(group["group_id"]),
         {:ok, sources} <- Store.list_group_sources(group["tenant_id"], group["group_id"]) do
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
         {:ok, source} <-
           Store.upsert_source(%{
             tenant_id: group["tenant_id"],
             provider: connect["provider"],
             connect_id: connect["connect_id"],
             group_id: group["group_id"],
             router_agent_id: group["router_agent_id"],
             enabled: request[:enabled],
             updated_by: request[:updated_by]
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
         {:ok, _source} <- ensure_source(group, connect, request[:updated_by]) do
      results =
        Enum.map(chats, fn chat ->
          name =
            present(chat[:chat_name]) ||
              Adapter.for(connect["provider"]).chat_name(connect, chat.chat_id)

          Store.add_or_enable_chat(%{
            tenant_id: group["tenant_id"],
            provider: connect["provider"],
            connect_id: connect["connect_id"],
            group_id: group["group_id"],
            chat_id: chat.chat_id,
            chat_name: name || ""
          })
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

  @doc "Pauses or resumes one chat of a connect (`chat_id`, `enabled`)."
  def set_chat(request) do
    with {:ok, group} <- group(request),
         :ok <- require_router(group, request),
         {:ok, connect} <- connect(group, request),
         chat_id when is_binary(chat_id) <-
           present(request[:chat_id]) || {:error, :invalid_request},
         true <- is_boolean(request[:enabled]) || {:error, :invalid_request} do
      case Store.set_chat_enabled(
             group["tenant_id"],
             connect["provider"],
             connect["connect_id"],
             chat_id,
             request[:enabled]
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
        with {:ok, page} <-
               Store.list_activity(group["tenant_id"], current_router,
                 provider: request[:provider],
                 kind: request[:kind],
                 chat_id: request[:chat_id],
                 before: request[:before],
                 limit: request[:limit] || 20
               ) do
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
           Store.get_batch_for_reveal(group["tenant_id"], group["router_agent_id"], batch_id) do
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
    with connect_id when is_binary(connect_id) <-
           present(request[:connect_id]) || {:error, :invalid_request},
         {:ok, %{"provider" => provider, "tenant_id" => tenant_id} = connect}
         when provider in @providers <-
           ProviderConnects.get_active_connect_by_id(group["group_id"], connect_id),
         true <- tenant_id == group["tenant_id"] || {:error, :not_found},
         true <- connect["managed_by"] != "comma_product" || {:error, :not_found} do
      {:ok, connect}
    else
      {:ok, _other_provider} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp ensure_source(group, connect, updated_by) do
    case Store.list_group_sources(group["tenant_id"], group["group_id"]) do
      {:ok, sources} ->
        case Enum.find(
               sources,
               &(&1.provider == connect["provider"] and &1.connect_id == connect["connect_id"])
             ) do
          nil ->
            Store.upsert_source(%{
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
