defmodule CommaWeb.ProactiveDelivery do
  @moduledoc "Personal binding lookup for owner authority and Task status cards."
  require Logger

  alias SalixIM.Provider.OperationRegistry
  alias SalixIM.ProviderConnects

  @link_modules %{
    "telegram" => Comma.TelegramLinks,
    "imessage" => Comma.IMessageLinks,
    "line" => Comma.LineLinks
  }

  def principal_owner(group, connect_id, subject) do
    with {:ok, connect} <- ProviderConnects.get_active_connect_by_id(group, connect_id),
         "comma_product" <- connect["managed_by"] do
      case connect["provider"] do
        "wechat" ->
          owner = connect["owner_user_id"]

          with true <- connect["wechat_id"] == subject and is_binary(owner),
               {:ok, workspace} <- Comma.Workspaces.authorize_group(%{"id" => owner}, %{}, group),
               {:ok, %{current: ^connect_id}} <- Comma.WeChatLinks.references(workspace["id"]),
               do: {:ok, owner}

        provider ->
          case Map.fetch(@link_modules, provider) do
            {:ok, links} ->
              with {:ok, %{link: link, user: user, workspace: workspace}} <-
                     links.resolve_sender(subject),
                   true <-
                     link.connect_id == connect_id and workspace["default_group_id"] == group,
                   do: {:ok, user["id"]}

            :error ->
              {:error, :comma_owner_authority_required}
          end
      end
    else
      _ -> {:error, :comma_owner_authority_required}
    end
  end

  @doc """
  The owner's bound personal chats where the Router may send a reminder it
  decided on, as the exact reply tool and arguments. The server never sends
  through them on this path. WeChat can only reply after the owner has written once since
  binding; until then its target is not `ready`. Credentials stay out.
  """
  def personal_targets(workspace, owner) do
    Enum.flat_map(OperationRegistry.personal_providers(), fn provider ->
      case personal_target(provider, workspace, owner) do
        nil ->
          []

        target ->
          [
            Map.merge(target, %{
              "provider" => provider,
              "tool" => OperationRegistry.personal_message_tool(provider)
            })
          ]
      end
    end)
  end

  defp personal_target("telegram", workspace, owner) do
    case telegram_target(workspace, owner) do
      {:ok, %{"connect_id" => connect, "chat_id" => chat}} ->
        %{"connect_id" => connect, "chat_id" => chat, "ready" => true}

      _ ->
        nil
    end
  end

  defp personal_target("imessage", workspace, owner) do
    with %{owner_user_id: ^owner} = link <- Comma.IMessageLinks.get_link(workspace["id"]),
         {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             workspace["default_group_id"],
             link.connect_id,
             "imessage"
           ),
         true <-
           connect["status"] == "connected" and
             SalixIM.Provider.IMessage.current_transport?(connect) and
             SalixIM.Provider.IMessage.transport(connect) == link.transport and
             connect["tenant_id"] == workspace["salix_tenant_id"] and
             connect["managed_peer_id"] == link.sender_handle and
             connect["managed_chat_id"] == link.chat_guid and
             is_binary(link.chat_guid) and link.chat_guid != "" do
      ready =
        if link.transport == "photon" do
          case SalixIM.PhotonIMessage.delivery_state(
                 link.chat_guid,
                 connect["bot_user_id"],
                 link.sender_handle
               ) do
            :ok ->
              true

            {:undelivered, info} ->
              Logger.warning("imessage_proactive_target_suppressed",
                connect_id: link.connect_id,
                space_id: link.chat_guid,
                reason: info.reason,
                bad_count: info.count,
                first_bad_message_id: info.first_bad_message_id
              )

              false
          end
        else
          true
        end

      %{"connect_id" => link.connect_id, "chat_id" => link.chat_guid, "ready" => ready}
    else
      _ -> nil
    end
  end

  defp personal_target("line", workspace, owner) do
    with %{owner_user_id: ^owner} = link <- Comma.LineLinks.get_link(workspace["id"]),
         {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             workspace["default_group_id"],
             link.connect_id,
             "line"
           ),
         true <-
           connect["status"] == "connected" and
             connect["managed_by"] == "comma_product" and
             connect["tenant_id"] == workspace["salix_tenant_id"] and
             connect["group_id"] == workspace["default_group_id"] and
             connect["managed_peer_id"] == link.line_user_id,
         chat_id when chat_id != "" <-
           SalixIM.Provider.Line.chat_id(%{"type" => "user", "userId" => link.line_user_id}) do
      %{"connect_id" => link.connect_id, "chat_id" => chat_id, "ready" => true}
    else
      _ -> nil
    end
  end

  defp personal_target("wechat", workspace, owner) do
    with {:ok, %{current: id}} when is_binary(id) <- Comma.WeChatLinks.references(workspace["id"]),
         {:ok, %{"managed_by" => "comma_product", "owner_user_id" => ^owner} = connect} <-
           ProviderConnects.get_active_connect_by_id(workspace["default_group_id"], id, "wechat") do
      %{
        "connect_id" => id,
        "ready" =>
          SalixIM.Provider.Util.ensure_connected(connect) == :ok and
            SalixIM.Provider.Util.str(connect["latest_context_token"]) != ""
      }
    else
      _ -> nil
    end
  end

  @doc "The owner's current bound Telegram private chat, shared with Task review cards."
  def telegram_target(workspace, owner) do
    case Comma.TelegramLinks.get_link(workspace["id"]) do
      nil ->
        {:ok, nil}

      %{owner_user_id: ^owner} = link ->
        case ProviderConnects.get_active_connect_by_id(
               workspace["default_group_id"],
               link.connect_id,
               "telegram"
             ) do
          {:ok, %{"managed_by" => "comma_product", "managed_peer_id" => peer}}
          when peer == link.telegram_user_id ->
            {:ok,
             %{
               "provider" => "telegram",
               "connect_id" => link.connect_id,
               "chat_id" => peer,
               "chat_type" => "private"
             }}

          {:error, :not_found} ->
            {:ok, nil}

          _ ->
            {:error, :telegram_link_inconsistent}
        end

      _ ->
        {:ok, nil}
    end
  end
end
