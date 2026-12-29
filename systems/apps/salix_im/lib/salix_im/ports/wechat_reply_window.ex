defmodule SalixIM.Ports.WeChatReplyWindow do
  @moduledoc """
  WeChat stopped taking replies on a connect (`sendmessage` answered
  `ret=-2`): the person must write to the bot again before it can answer.

  The refused message is not sent anywhere else. It stays where it was
  written: the Router's Session and the Conversation it answers. What a Loop
  reported there stays too, and the Loop goes on: it reports to its Session,
  never to WeChat. Only the fact that something waits is passed on, once for
  each window that closes:

    * a Comma-managed connect: the product (`config :salix_im,
      :wechat_reply_window_mod`) reminds the same owner in another chat they
      bound;
    * any other connect: the Group's owners hear of it
      (`SalixIM.Ports.OwnerAlerts`, kind `"reply_window_closed"`).

  A failure here is logged and never changes the caller's result.
  """

  require Logger

  @callback reply_window_closed(group_id :: String.t(), connect_id :: String.t()) :: term()

  @spec closed(map()) :: :ok
  def closed(%{"group_id" => group_id, "connect_id" => connect_id} = connect) do
    if connect["managed_by"] == "comma_product" do
      case SystemsRuntime.get_env(:salix_im, :wechat_reply_window_mod) do
        nil -> :ok
        module -> module.reply_window_closed(group_id, connect_id)
      end
    else
      SalixIM.Ports.OwnerAlerts.notify(group_id, "reply_window_closed", connect_id, %{
        "provider" => "wechat"
      })
    end

    :ok
  rescue
    exception ->
      Logger.warning("wechat_reply_window_notice_failed #{inspect(exception.__struct__)}")
      :ok
  catch
    kind, _reason ->
      Logger.warning("wechat_reply_window_notice_failed #{kind}")
      :ok
  end
end
