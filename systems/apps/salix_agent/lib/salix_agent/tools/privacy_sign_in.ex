defmodule SalixAgent.Tools.PrivacySignIn do
  @moduledoc """
  `privacy_im.sign_in`: a person's own read-only Feishu or Lark sign-in in a
  private chat with the CFT organization's privacy bot
  (`SalixAgent.PrivacyCftPolicy`). Only a privacy chat's Worker has it.

  The tool takes no person, alias, scope or sharing argument. Who signs in is
  the person the tool call acts for, from the sealed origin of their message
  (`SalixStore.ActingPerson`), and it must be someone who writes to the
  Worker's own connect (`SalixStore.PrivacyCftBindings.worker_scope/1`), in a
  private chat that is not external (the Worker's scope and the chat's binding
  both say `external: false`). The sign-in uses the privacy bot's own app and only the
  read-only user scopes (`SalixStore.OAuth.LarkDevice.privacy_readonly_scopes/1`).

    * `start` begins a device-code sign-in and answers the link the person
      confirms in Feishu or Lark. It replaces a sign-in begun before.
    * `status` asks once whether the person confirmed. Confirmed by that
      person, the sign-in becomes their own OAuth Binding of the Group
      (`SalixWeb.OAuthFlow.poll_privacy_device/6`). Confirmed by anyone else
      (the link forwarded), it is refused and nothing is kept. With nothing
      begun, it says whether the person is signed in.

  Nothing polls on its own: each `status` is one poll.
  """

  alias SalixAgent.{OAuthCredentials, OAuthStore, Principal}
  alias SalixStore.{ActingPerson, PrivacyCftBindings}
  alias SalixStore.OAuth.LarkDevice

  @wait SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds()
  @name "privacy_im.sign_in"

  @schema %{
    "type" => "object",
    "additionalProperties" => false,
    "properties" => %{
      "action" => %{
        "type" => "string",
        "enum" => ["start", "status"],
        "description" =>
          "start: begin the sign-in and get the link the person confirms. status: check once whether they confirmed, or whether they are signed in."
      }
    },
    "required" => ["action"]
  }

  @doc "The tool's name."
  def name, do: @name

  def defs do
    [
      {@name,
       "Sign the person you are answering in to Feishu or Lark, read-only, for themselves: their documents, comments, wiki, Drive, spreadsheets, Base and Minutes. Only in a private chat. The person is always the one whose message you answer; you cannot name anyone. action start answers a link: send it to them and ask them to open it in Feishu or Lark and confirm. Then call action status to finish. Only the person themselves can confirm; a link confirmed by anyone else is refused. Once they are signed in, read their own documents with the im_api read operations of this chat's connect.",
       @schema, &__MODULE__.sign_in/2, @wait,
       [safety: "write", roles: ["worker"], runtimes: [:internal]]}
    ]
  end

  def sign_in(args, ctx) do
    cond do
      not is_map(args) or Map.keys(args) -- ["action"] != [] or
          args["action"] not in ["start", "status"] ->
        failure("invalid_argument", "action must be start or status, and nothing else.")

      ActingPerson.unnamed?(ctx) ->
        failure("person_not_named", ActingPerson.guidance())

      true ->
        case {args["action"], requester(ctx)} do
          {"start", {:ok, who}} -> start(who)
          {"status", {:ok, who}} -> status(who)
          {_action, {:error, code, message}} -> failure(code, message)
        end
    end
  end

  # ---- who signs in ----

  defp requester(ctx) do
    agent_id = ctx[:agent_id]

    with {:ok, scope} <- worker_scope(agent_id),
         {:ok, %{tenant: tenant, group_id: group_id}} <- oauth_context(agent_id),
         true <- group_id == scope["group_id"] || not_privacy(),
         {:ok, connect_id, open_id} <- person(ctx, scope),
         :ok <- private_chat(scope) do
      {:ok,
       %{
         tenant: tenant,
         group_id: group_id,
         provider: scope["provider"],
         connect_id: connect_id,
         open_id: open_id
       }}
    end
  end

  defp worker_scope(agent_id) when is_binary(agent_id) do
    case PrivacyCftBindings.worker_scope(agent_id) do
      {:ok, %{"agent_id" => ^agent_id, "provider" => provider} = scope}
      when provider in ["feishu", "lark"] ->
        {:ok, scope}

      _none ->
        not_privacy()
    end
  end

  defp worker_scope(_agent_id), do: not_privacy()

  defp oauth_context(agent_id) do
    case OAuthStore.agent_oauth_context(agent_id) do
      {:ok, %{tenant: _, group_id: _} = context} -> {:ok, context}
      _error -> {:error, "sign_in_unavailable", "The sign-in is not available here now."}
    end
  end

  defp not_privacy,
    do:
      {:error, "not_available",
       "This sign-in is only for a private chat with the organization's privacy bot."}

  # The person the call acts for, by the sealed origin of their own message:
  # a Feishu or Lark user of the Worker's own connect.
  defp person(ctx, scope) do
    with key when is_binary(key) <- OAuthCredentials.origin_person(ActingPerson.person(ctx)),
         {:ok, {:provider_user, connect_id, open_id}} <- Principal.decode(key),
         true <- connect_id == scope["connect_id"] do
      {:ok, connect_id, open_id}
    else
      _nobody ->
        {:error, "no_person",
         "Only a person who writes to this bot can sign in, for themselves, in answer to their own message."}
    end
  end

  # A private chat of the organization's own member: the Worker's scope and
  # the chat's binding both say `external: false`. An external or unknown
  # chat never signs anyone in.
  defp private_chat(%{"external" => false} = scope) do
    case PrivacyCftBindings.get(scope["group_id"], scope["connect_id"], scope["chat_id"]) do
      {:ok, %{"chat_type" => "p2p", "external" => false}} ->
        :ok

      {:ok, %{"chat_type" => "p2p"}} ->
        external_chat()

      {:ok, _group_chat} ->
        {:error, "private_chat_only",
         "Sign-in is only in a private chat with the bot. Ask the person to message the bot directly."}

      _unreadable ->
        {:error, "sign_in_unavailable", "The sign-in is not available here now."}
    end
  end

  defp private_chat(_external_or_unknown), do: external_chat()

  defp external_chat,
    do:
      {:error, "internal_only",
       "Sign-in is only for members of the organization, in a private chat with the bot."}

  # ---- start ----

  defp start(who) do
    case OAuthStore.begin_privacy_sign_in(who.tenant, who.group_id, who.provider, who.connect_id) do
      {:ok, %{device_code: code, url: url, interval_s: interval, expires_in_s: expires_in}} ->
        now = SystemsClock.system_time(:millisecond)

        pending = %{
          "provider" => who.provider,
          "device_code" => code,
          "url" => url,
          "interval_s" => interval,
          "expires_at" => now + expires_in * 1000,
          "created_at" => now
        }

        case PrivacyCftBindings.put_pending_sign_in(
               who.group_id,
               who.connect_id,
               who.open_id,
               pending
             ) do
          {:ok, _record} ->
            ok(%{
              "status" => "waiting",
              "url" => url,
              "expires_in_seconds" => expires_in,
              "next" =>
                "Send this link to the person. They open it in #{brand(who.provider)} and confirm. Then call #{@name} with action status."
            })

          {:error, _reason} ->
            failure("sign_in_unavailable", "The sign-in could not be started. Try again.")
        end

      {:error, {:device_refused, _code}} ->
        failure("app_not_ready", app_not_ready(who.provider))

      {:error, {:precondition_failed, _message}} ->
        failure("app_not_ready", app_not_ready(who.provider))

      {:error, _reason} ->
        failure("sign_in_unavailable", "The sign-in could not be started. Try again later.")
    end
  end

  defp app_not_ready(provider) do
    "The bot's #{brand(provider)} app does not offer this read-only sign-in yet. " <>
      "Tell the person an administrator of the app must, in the #{brand(provider)} developer console: " <>
      "turn on device-code sign-in (OAuth device flow) for the app; add these user scopes: " <>
      Enum.join(LarkDevice.privacy_readonly_scopes(provider), ", ") <>
      "; then publish a new version of the app. Nothing was signed in."
  end

  # ---- status ----

  defp status(who) do
    case PrivacyCftBindings.pending_sign_in(who.group_id, who.connect_id, who.open_id) do
      {:ok, %{"device_code" => code} = pending} when is_binary(code) ->
        if expired?(pending) do
          finished(who, "expired", "The link expired. Call #{@name} with action start again.")
        else
          poll(who, pending)
        end

      {:ok, _unreadable} ->
        finished(who, "expired", "No sign-in is waiting. Call #{@name} with action start.")

      :none ->
        signed_in(who)

      {:error, _reason} ->
        failure("sign_in_unavailable", "The sign-in could not be read now. Try again.")
    end
  end

  defp poll(who, pending) do
    case OAuthStore.poll_privacy_sign_in(
           who.tenant,
           who.group_id,
           who.provider,
           who.connect_id,
           who.open_id,
           pending["device_code"]
         ) do
      {:ok, completion} ->
        _ = PrivacyCftBindings.delete_pending_sign_in(who.group_id, who.connect_id, who.open_id)

        ok(%{
          "status" => "signed_in",
          "account_name" => completion["provider_account_name"],
          "scopes" => "read-only"
        })

      kind when kind in [:pending, :slow_down] ->
        ok(%{
          "status" => "waiting",
          "url" => pending["url"],
          "next" =>
            "The person has not confirmed yet. Wait for them to say they did, then call #{@name} with action status again."
        })

      {:error, :denied} ->
        finished(who, "denied", "The person declined the sign-in. Nothing was kept.")

      {:error, :expired} ->
        finished(who, "expired", "The link expired. Call #{@name} with action start again.")

      {:error, {:device_refused, "not_requester"}} ->
        _ = PrivacyCftBindings.delete_pending_sign_in(who.group_id, who.connect_id, who.open_id)

        failure(
          "not_requester",
          "The link was confirmed by a different #{brand(who.provider)} account, so it was refused and nothing was kept. Only the person who asked can confirm their own sign-in. Call #{@name} with action start again and ask them to open it themselves."
        )

      {:error, {:device_refused, "grant_not_read_only"}} ->
        finished(
          who,
          "failed",
          "The person's #{brand(who.provider)} account had granted this bot's app more than read-only access before, so nothing was kept. They remove the app's access in #{brand(who.provider)} (Settings, Privacy, authorized apps), then call #{@name} with action start again."
        )

      {:error, {:device_refused, _code}} ->
        finished(who, "failed", app_not_ready(who.provider))

      {:error, {:precondition_failed, _message}} ->
        finished(who, "failed", app_not_ready(who.provider))

      _error ->
        failure("sign_in_unavailable", "The sign-in could not be checked now. Try again.")
    end
  end

  defp finished(who, status, message) do
    _ = PrivacyCftBindings.delete_pending_sign_in(who.group_id, who.connect_id, who.open_id)
    ok(%{"status" => status, "next" => message})
  end

  defp signed_in(who) do
    case OAuthStore.privacy_sign_in(who.group_id, who.provider, who.connect_id, who.open_id) do
      {:ok, binding} ->
        ok(%{
          "status" =>
            if(binding["status"] in ["active", nil], do: "signed_in", else: "sign_in_again"),
          "account_name" => binding["provider_account_name"],
          "scopes" => "read-only"
        })

      :none ->
        ok(%{
          "status" => "not_signed_in",
          "next" => "Call #{@name} with action start to sign the person in."
        })

      {:error, _reason} ->
        failure("sign_in_unavailable", "The sign-in could not be read now. Try again.")
    end
  end

  defp expired?(%{"expires_at" => at}) when is_integer(at),
    do: SystemsClock.system_time(:millisecond) >= at

  defp expired?(_pending), do: true

  defp brand("lark"), do: "Lark"
  defp brand(_feishu), do: "Feishu"

  defp ok(value), do: Jason.encode!(value)

  defp failure(code, message) do
    {:tool_failure,
     Jason.encode!(%{"ok" => false, "error" => %{"code" => code, "message" => message}}), code,
     "user_reportable", message, []}
  end
end
