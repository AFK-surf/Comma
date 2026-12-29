defmodule CommaWeb.WeChatReplyWindow do
  @moduledoc """
  Reminds an owner that WeChat no longer takes replies from their Comma until
  they write to it again (`SalixIM.Ports.WeChatReplyWindow`).

  One job for each closed window sends one fixed text to one other chat the
  same owner bound and that can be written to now
  (`CommaWeb.ProactiveDelivery.personal_targets/2`). The text says nothing of
  what waited, and the job holds none of it. Nothing is sent when the owner
  wrote again meanwhile, unbound WeChat, or bound no other chat; the message is
  in Comma either way.
  """

  @behaviour SalixIM.Ports.WeChatReplyWindow

  # A send with an unknown outcome is not repeated, and a window that closes
  # again while a reminder waits or was just sent adds no second one.
  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 1,
    unique: [fields: [:worker, :args], period: 300]

  require Logger

  alias CommaWeb.ProactiveDelivery
  alias SalixIM.ProviderConnects

  @impl SalixIM.Ports.WeChatReplyWindow
  def reply_window_closed(group_id, connect_id) do
    %{"group_id" => group_id, "connect_id" => connect_id}
    |> new()
    |> then(&Oban.insert(Comma.Oban, &1))
  end

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"group_id" => group_id, "connect_id" => connect_id}}) do
    outcome =
      with {:ok, %{"managed_by" => "comma_product", "owner_user_id" => owner} = connect}
           when is_binary(owner) <-
             ProviderConnects.get_active_connect_by_id(group_id, connect_id, "wechat"),
           true <- closed?(connect) || :reopened,
           {:ok, workspace} <- Comma.Workspaces.authorize_group(%{"id" => owner}, %{}, group_id),
           {:ok, %{current: ^connect_id}} <- Comma.WeChatLinks.references(workspace["id"]) do
        remind(workspace, owner)
      else
        :reopened -> :reopened
        _gone -> :unbound
      end

    Logger.info("wechat_reply_window outcome=#{outcome}")
    :ok
  end

  defp closed?(connect), do: SalixIM.Provider.Util.str(connect["latest_context_token"]) == ""

  defp remind(workspace, owner) do
    text = text(Comma.Accounts.locale(owner))

    workspace
    |> ProactiveDelivery.personal_targets(owner)
    |> Enum.filter(&(&1["ready"] == true and &1["provider"] != "wechat"))
    |> Enum.take(1)
    |> case do
      [] -> :no_other_chat
      [target] -> send_to(workspace["router_agent_id"], target, text)
    end
  end

  defp send_to(router_agent_id, target, text) do
    provider = target["provider"]
    api = String.replace_prefix(target["tool"], "im_api.", "")

    case SalixIM.Provider.call_api(router_agent_id, provider, api, %{
           "connect_id" => target["connect_id"],
           "params" => %{"text" => text, "chat_id" => target["chat_id"]}
         }) do
      {:ok, _sent} -> :sent
      _failed -> :failed
    end
  end

  defp text("zh" <> _rest),
    do: "微信暂时收不到 Comma 的回复了：有一条消息没有送达，内容还在 Comma 里。给微信里的 Comma 发一条消息，就能恢复微信回复。"

  defp text(_locale),
    do:
      "WeChat no longer takes replies from Comma, so a message was not delivered. It is still in Comma. To get replies in WeChat again, send Comma a message there."
end
