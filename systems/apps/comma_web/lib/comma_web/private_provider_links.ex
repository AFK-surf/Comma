defmodule CommaWeb.PrivateProviderLinks do
  @moduledoc """
  How a chat user links their Comma account (`Comma.ProviderUserLinks`)
  without the link reaching anyone else.

    * `request/5`: a Router needs the account of the chat user it serves. The
      link goes to that person alone, privately from the connect's bot
      (`CommaWeb.ProviderLinkDelivery`). The Router is told only that it was
      sent, never the link, and waits (`{:link_required, ...}`). Where no
      private message can be sent, nothing stays made and the Router gets
      plain guidance to give (`{:link_unavailable, ...}`).
    * `accept/3`: the person opens it signed in to Comma. When the chat user is
      a member of the Comma for Teams organization whose Group the link was
      asked in, the account must be the member's own
      (`Comma.Ports.CftBridge.verify_provider_link/1`), else the link is
      refused with `:identity_conflict`. Once linked, the chat user is told
      privately which account they are now, and the organization audits it.
    * `chat_identity/4`: what the chat app says of the chat user that the
      organization's identity rests on (a Slack full member's email). A
      failed read is no answer: the organization then refuses
      (`identity_unavailable`), it never takes it for "not a member".
  """

  require Logger

  alias Comma.Ports.CftBridge
  alias Comma.ProviderUserLinks
  alias CommaWeb.ProviderLinkDelivery

  @link_path "/#/settings?category=task-requests&link="
  @private_providers ~w(slack feishu lark telegram wechat imessage line)
  @provider_context ~w(channel_id channel_type thread_ts message_ts chat_id chat_type)

  @doc """
  Starts a private link for the chat user `subject` of `connect` and sends it
  to them. `{:link_required, %{"link_id", "expires_at"}}` once it was sent
  (now or by an earlier call), `{:link_unavailable, guidance}` when it cannot
  be, or an error. `opts`: `subject_type`, the kind of id the server sealed
  for the chat user.
  """
  def request(ctx, origin, connect, subject, opts \\ []) do
    provider = origin["provider"] || "chat"
    group_id = ctx[:group_id]

    target = %{
      "provider" => provider,
      "group_id" => group_id,
      "connect_id" => connect,
      "subject_id" => subject,
      "subject_type" => opts[:subject_type],
      "context" => Map.take(origin["provider_context"] || %{}, @provider_context)
    }

    if is_binary(group_id) and group_id != "" and ProviderLinkDelivery.deliverable?(target) do
      about = SalixIM.ProviderAccounts.who(group_id, connect, provider, subject)
      name = get_in(origin, ["provider_context", "sender_name"]) || about["name"]

      with {:ok, pending} <-
             ProviderUserLinks.start(provider, connect, subject, name, about,
               group_id: group_id,
               subject_type: opts[:subject_type]
             ) do
        send_link(pending, target)
      end
    else
      {:link_unavailable, guidance(provider)}
    end
  end

  # A Slack link sent before is sent again, the same token, as a direct
  # message, which stays: an ephemeral message is gone on reload. Elsewhere it
  # went to a private chat that keeps it.
  defp send_link(%{"new" => false} = pending, %{"provider" => provider})
       when provider != "slack",
       do: waiting(pending)

  defp send_link(%{"new" => false} = pending, target) do
    target = Map.put(target, "redeliver", true)

    with {:ok, mode} <- ProviderLinkDelivery.send_private(target, link_message(pending["token"])),
         :ok <- ProviderUserLinks.delivered(pending["id"], mode) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "provider link not sent again provider=#{target["provider"]} reason=#{inspect(reason)}"
        )
    end

    waiting(pending)
  end

  defp send_link(pending, target) do
    with {:ok, mode} <- ProviderLinkDelivery.send_private(target, link_message(pending["token"])),
         :ok <- ProviderUserLinks.delivered(pending["id"], mode) do
      waiting(pending)
    else
      {:error, reason} ->
        Logger.warning(
          "provider link not sent privately provider=#{target["provider"]} reason=#{inspect(reason)}"
        )

        :ok = ProviderUserLinks.discard(pending["id"])
        {:link_unavailable, guidance(:not_sent)}
    end
  end

  defp waiting(pending),
    do: {:link_required, %{"link_id" => pending["id"], "expires_at" => pending["expires_at"]}}

  @doc """
  Links the chat user of a privately sent link to the signed-in User, after
  the organization's identity check. `{:ok, view}` or an error.
  """
  def accept(user, session, token) do
    with {:ok, view, facts} <- ProviderUserLinks.accept(user, session, token, &verify/2) do
      confirmed(user, facts)
      {:ok, view}
    end
  end

  # `{:ok, org}` names the organization that checked the chat user.
  defp verify(facts, user_id) do
    case org_group(facts["group_id"]) do
      :personal ->
        :ok

      {:error, _reason} = error ->
        error

      {:org, tenant_id} ->
        facts["group_id"]
        |> identity_params(facts["connect_id"], facts["provider"], facts["subject_id"])
        |> Map.merge(%{
          org_salix_tenant_id: tenant_id,
          group_id: facts["group_id"],
          connect_id: facts["connect_id"],
          provider: facts["provider"],
          subject: facts["subject_id"],
          provider_subject_type: facts["subject_type"],
          comma_user_id: user_id
        })
        |> CftBridge.verify_provider_link()
        |> case do
          {:ok, %{org_id: _org_id} = org} -> {:ok, org}
          {:error, :not_cft_org} -> :ok
          {:error, :identity_conflict} = conflict -> conflict
          # Fail closed: an organization's Group is never linked unchecked.
          {:error, _reason} -> {:error, :identity_unverified}
        end
    end
  end

  # The chat user is told, privately, which account they are now; the
  # organization audits it. Neither changes the link.
  defp confirmed(user, facts) do
    message = confirmed_message(user, facts)

    # The account an earlier link named is told nothing by Comma yet (no
    # per-account notice exists); the replacement is in the log and, in an
    # organization, its audit.
    if is_binary(facts["replaced_user_id"]) do
      Logger.info(
        "provider link replaced link_id=#{facts["id"]} provider=#{facts["provider"]} replaced_user_id=#{facts["replaced_user_id"]}"
      )
    end

    case ProviderLinkDelivery.send_private(facts, message) do
      {:ok, _mode} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "provider link notice not sent provider=#{facts["provider"]} reason=#{inspect(reason)}"
        )
    end

    case facts["checked"] do
      %{org_id: org_id} = org ->
        case CftBridge.record_provider_link_confirmed(%{
               org_id: org_id,
               member_user_id: org[:member_user_id],
               link_id: facts["id"],
               provider: facts["provider"],
               delivery_mode: facts["delivery_mode"],
               replaced_user_id: facts["replaced_user_id"]
             }) do
          :ok ->
            :ok

          other ->
            Logger.warning(
              "provider link confirmation not audited link_id=#{facts["id"]} reason=#{inspect(other)}"
            )
        end

      _personal ->
        :ok
    end
  end

  @doc """
  What the chat app says of a chat user that an organization identity rests
  on: for Slack, `verified_email`, the email of a full member of the
  connect's own workspace (`SalixIM.Provider.Slack.WorkspaceMember.identity/2`),
  taken only from a connect whose member scope is the organization's; `nil`
  when that is settled (another provider, an external connect, or Slack says
  the person is no full member). `{:error, :identity_unavailable}` when it
  cannot be read: the connect is gone, Slack refused or failed, a scope is
  missing, or a full member's email is not readable.
  """
  @spec chat_identity(term(), term(), term(), term()) ::
          {:ok, %{verified_email: String.t() | nil}} | {:error, :identity_unavailable}
  def chat_identity(group_id, connect_id, "slack", subject)
      when is_binary(group_id) and is_binary(connect_id) and is_binary(subject) do
    with {:ok, connect} <-
           SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack") do
      if SalixIM.ProviderConnects.member_scope(connect) == "organization" do
        case SalixIM.Provider.Slack.WorkspaceMember.identity(connect, subject) do
          {:member, email} -> {:ok, %{verified_email: email}}
          # Slack says they are not one of the workspace's own people.
          :not_member -> {:ok, %{verified_email: nil}}
          # Not readable: refused, not visible, a missing scope, no email.
          {:error, _reason} -> {:error, :identity_unavailable}
        end
      else
        {:ok, %{verified_email: nil}}
      end
    else
      _gone -> {:error, :identity_unavailable}
    end
  rescue
    _error -> {:error, :identity_unavailable}
  catch
    :exit, _reason -> {:error, :identity_unavailable}
  end

  def chat_identity(_group_id, _connect_id, "slack", _subject),
    do: {:error, :identity_unavailable}

  def chat_identity(_group_id, _connect_id, _provider, _subject),
    do: {:ok, %{verified_email: nil}}

  @doc """
  `chat_identity/4` as the parameters BridgeForTeams takes: an unread
  identity is `identity_unavailable: true`, which an organization refuses.
  """
  def identity_params(group_id, connect_id, provider, subject) do
    case chat_identity(group_id, connect_id, provider, subject) do
      {:ok, %{verified_email: email}} -> %{verified_email: email, identity_unavailable: false}
      {:error, _reason} -> %{verified_email: nil, identity_unavailable: true}
    end
  end

  # `{:org, tenant_id}` when the Group may be a Comma for Teams organization's
  # (BridgeForTeams answers whether it is), `:personal` for a Comma
  # Workspace's Group or where Comma for Teams does not run.
  defp org_group(group_id) when is_binary(group_id) and group_id != "" do
    cond do
      CftBridge.impl() == nil ->
        :personal

      match?({:ok, _workspace}, Comma.Workspaces.get_by_group(group_id)) ->
        :personal

      SalixStore.Ids.valid_group_id?(group_id) ->
        {:org, SalixStore.Ids.tenant_id_from_group!(group_id)}

      true ->
        {:error, :invalid_group}
    end
  end

  defp org_group(_group_id), do: :personal

  defp link_message(token) do
    %{
      text:
        "Link your Comma account / 关联你的 Comma 账号\n" <>
          "You asked this assistant for something that needs your Comma account. " <>
          "Open the link, sign in to Comma and confirm. It works once and expires in 1 hour. " <>
          "If you did not ask, ignore it. Do not share it.\n" <>
          "你请助手做的事需要用到你的 Comma 账号。打开链接，登录 Comma 并确认；" <>
          "链接只能用一次，1 小时后失效。如果不是你本人发起，请忽略，不要转发。",
      url: link_url(token)
    }
  end

  defp confirmed_message(user, facts) do
    account = user["email"] || user["name"] || "Comma"

    {replaced_en, replaced_zh} =
      if is_binary(facts["replaced_user_id"]),
        do: {" It replaced an earlier link to another Comma account.", "此前关联的其他 Comma 账号已解除。"},
        else: {"", ""}

    %{
      text:
        "This chat account is now linked to the Comma account #{account}." <>
          replaced_en <>
          " If this was not you, remove the link in Comma Settings > Task requests and tell your admin.\n" <>
          "此聊天账号已关联到 Comma 账号 #{account}。" <>
          replaced_zh <> "如非本人操作，请在 Comma 设置 > 任务请求 中移除该关联，并告知管理员。"
    }
  end

  # A chat app that has a private way, asked in a group chat of it.
  defp guidance(provider) when provider in @private_providers,
    do: %{
      "status" => "link_required",
      "delivery" => "unavailable",
      "instructions" =>
        "The requester has not linked a Comma account, and a link cannot be sent to them privately from this chat. " <>
          "Tell them, without any link, to message you in their private chat with this bot to link their Comma account. " <>
          "Do not ask them for an account, email or link here."
    }

  defp guidance(:not_sent),
    do: %{
      "status" => "link_required",
      "delivery" => "unavailable",
      "instructions" =>
        "The requester has not linked a Comma account, and a private link could not be sent to them. " <>
          "Tell them, without any link, to message you privately to link their Comma account. " <>
          "Do not ask them for an account, email or link here."
    }

  defp guidance(_provider),
    do: %{
      "status" => "link_required",
      "delivery" => "unavailable",
      "instructions" =>
        "The requester has not linked a Comma account, and this chat app cannot send them a private link. " <>
          "Tell them, without any link, that linking needs a private chat with you in Slack, Feishu, Lark, Telegram, WeChat, iMessage or LINE. " <>
          "Do not ask them for an account, email or link here."
    }

  defp link_url(token),
    do:
      String.trim_trailing(SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin), "/") <>
        @link_path <> token
end
