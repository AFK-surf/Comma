defmodule SalixAgent.Tools.PluginInstall do
  @moduledoc """
  A Router installs a Comma plugin from the chat: the person says "add
  Notion", or what they asked needs a plugin the Workspace does not have.
  The Router calls `plugin.request_install`, the Comma chat shows the
  plugin's install card, and the call waits until the plugin is installed,
  so the Router goes on without asking again.

  The product adapter (`:plugin_install_adapter_mod`) owns the catalog and
  who may install (the Workspace owner, from the message's server-sealed
  principal, never from the model). Its `start/2` answers
  `{:ok, %{"status" => "installed", "plugin" => ...}}`,
  `{:ok, %{"status" => "pending", "plugin" => ..., "workspace_id" => ...}}`
  or `{:error, reason}`. The card installs the plugin the way the Plugins
  page does; any install of it ends the call
  (`SalixAgent.CapabilityRequests.complete_plugin_install/3`), a decline on
  the card or the request's expiry ends it too.
  """

  alias SalixAgent.{CapabilityRequestStore, Waits}
  alias SalixAgent.Tools.AsyncPolicy

  @user_interaction_auto_wait_seconds AsyncPolicy.user_interaction_tool_auto_wait_seconds()
  @request_seconds 600

  def defs do
    [
      {"plugin.request_install",
       "Ask the user you serve to install a Comma plugin (an integration on Comma's Plugins page, such as Notion, GitHub, Gmail, Stripe or App Store Connect) in this Workspace, " <>
         "when they ask to add, install or connect one, when what they asked needs a plugin that is not installed, or when recommending a relevant plugin at a high-signal Task milestone (such as recommending app-store-connect in an iOS development, release, or post-launch Task). " <>
         "Only the Workspace owner can install; the requester is the sender of the message you are answering. " <>
         "plugin_id is the plugin's id (e.g. notion, app-store-connect); an unknown id fails with the plugins there are. reason says in one plain sentence, in the user's language, what the user gets here (avoid internal jargon, API keys, or install mechanics). " <>
         "Optional conversation_id targets a specific Comma Task or chat in this Workspace so the install card appears directly inside that Task. " <>
         "An already-installed plugin answers status installed immediately, except feishu and lark while the owner's own account is not signed in: they show the card. Otherwise the Comma chat or Task shows the user an install card with the reason: do not post a link or steps. " <>
         "The call waits until they install it and returns status installed (or declined / expired). " <>
         "While a card for the same plugin is still shown in this chat, another call shows no second card and returns status already_requested. " <>
         "Status installed means the plugin is enabled in this Workspace: if the user only asked to install or connect it, confirm directly without re-checking plugin definitions or connections; otherwise continue their request.",
       schema(), &__MODULE__.request_install/2, @user_interaction_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["plugin_id", "reason"],
      "properties" => %{
        "plugin_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "reason" => %{"type" => "string", "minLength" => 1, "maxLength" => 1000},
        "conversation_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 200}
      }
    }
  end

  def request_install(args, ctx) do
    adapter_ctx = with_requested_conversation(ctx, args["conversation_id"])

    with :ok <- SalixAgent.Tools.validate_schema(args, schema()),
         {:ok, result} <- adapter().start(String.trim(args["plugin_id"]), adapter_ctx) do
      case result do
        %{"status" => "pending"} = pending ->
          case surface_for(pending, ctx) do
            %{} = surface ->
              await(pending, String.trim(args["reason"]), surface, ctx)

            nil ->
              failure(
                "not_in_comma_chat",
                "The install card shows only in a Comma chat. Tell the user to add #{pending["plugin"]["name"]} on Comma's Plugins page."
              )
          end

        other ->
          Jason.encode!(other)
      end
    else
      {:error, reason} when is_binary(reason) ->
        failure("invalid_arguments", reason)

      {:error, :forbidden} ->
        failure("forbidden", "Only the Workspace owner can install its plugins.")

      {:error, :invalid_conversation} ->
        failure(
          "invalid_conversation",
          "conversation_id must name a Comma chat or Task in this Workspace."
        )

      {:error, :requester_unknown} ->
        failure(
          "requester_unknown",
          "The requester is not known as this Workspace's owner; the owner must ask in their own chat."
        )

      {:error, {:unknown_plugin, plugins}} ->
        failure(
          "unknown_plugin",
          "No installable plugin in this Workspace's catalog has that id. " <>
            "Built-in capabilities are not listed here (check your tools), and an id may differ from the plugin's display name (check the returned list). " <>
            "If nothing matches and you told the user to add or wait for it, correct that plainly (and update any Task you already sent). " <>
            "This Workspace's installable plugins: " <> Jason.encode!(plugins),
          plugins
        )

      {:error, {:device_plugin, name}} ->
        failure(
          "device_plugin",
          "#{name} runs on the user's own computer: tell them to add it on the Plugins page of Comma on that computer."
        )

      {:error, reason} ->
        failure("plugins_unavailable", "The plugins could not be read: #{inspect(reason)}")
    end
  end

  # The call stays open as a capability request until the plugin is
  # installed, the person declines on the card, or the request expires.
  defp await(pending, reason, surface, ctx) do
    {:ok, %{tenant: tenant, group_id: group_id}} =
      SalixAgent.OAuthStore.agent_oauth_context(ctx.agent_id)

    plugin = pending["plugin"]

    case active_request(group_id, tenant, surface, plugin["id"]) do
      %{} = request -> already_requested(request, plugin, ctx)
      nil -> create_request(pending, reason, surface, ctx, tenant, group_id)
    end
  end

  # One card per plugin and conversation: while one is active, another call
  # gets no second card. A failed read creates the card as before.
  defp active_request(group_id, tenant, surface, plugin_id) do
    case surface["surface_ref"] do
      %{"conversation_id" => conversation_id} when is_binary(conversation_id) ->
        case CapabilityRequestStore.pending_plugin_install(
               group_id,
               tenant,
               conversation_id,
               plugin_id
             ) do
          {:ok, %{} = request} -> request
          _none_or_unreadable -> nil
        end

      _no_conversation ->
        nil
    end
  end

  # This call ends at once with no async state of its own; the earlier call
  # keeps waiting on the existing request and returns its outcome.
  defp already_requested(request, plugin, ctx) do
    same_session? = request["source_session_id"] == ctx.session_id

    %{
      "status" => "already_requested",
      "request_id" => request["request_id"],
      "plugin" => %{"id" => plugin["id"], "name" => plugin["name"]},
      "message" =>
        "The user already sees an install card for #{plugin["name"]} in this chat; no second card was shown. " <>
          if(same_session?,
            do:
              "Your earlier plugin.request_install call (tool_call_id #{request["tool_call_id"]}) returns installed or declined when they act on it. Do not call plugin.request_install again for it.",
            else:
              "The runtime plugin catalog shows it as installed once they add it. Do not call plugin.request_install again for it."
          )
    }
    |> Map.merge(
      if same_session?, do: %{"waiting_tool_call_id" => request["tool_call_id"]}, else: %{}
    )
    |> Jason.encode!()
  end

  defp create_request(pending, reason, surface, ctx, tenant, group_id) do
    session_id = ctx.session_id
    tool_call_id = ctx[:tool_call_id] || random_id()
    plugin = pending["plugin"]

    {:ok, request} =
      CapabilityRequestStore.create_capability_request(
        %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "source_agent_id" => ctx.agent_id,
          "source_session_id" => session_id,
          "tool_call_id" => tool_call_id,
          "request_type" => "plugin_install",
          "request_payload" => %{
            "plugin_install" => %{
              "plugin_id" => plugin["id"],
              "name" => plugin["name"],
              "brand" => plugin["brand"],
              "reason" => reason,
              "workspace_id" => pending["workspace_id"],
              "tool_name" => "plugin.request_install"
            }
          },
          "expires_at" => div(SystemsClock.system_time(:millisecond), 1000) + @request_seconds
        }
        |> Map.merge(surface)
      )

    content =
      Jason.encode!(%{
        "status" => "running",
        "request_id" => request["request_id"],
        "tool_call_id" => tool_call_id,
        "plugin" => %{"id" => plugin["id"], "name" => plugin["name"]},
        "message" =>
          "The user sees an install card for #{plugin["name"]} in this chat; do not post a link or steps. " <>
            "This call returns status installed once they add it."
      })

    wait =
      Waits.build(
        "plugin install: " <> plugin["id"],
        @user_interaction_auto_wait_seconds,
        "auto_wait",
        %{"tool_call_id" => tool_call_id, "tool_name" => "plugin.request_install"}
      )

    {content,
     [
       %{
         "type" => "async_tool_call_started",
         "session_id" => session_id,
         "tool_call_id" => tool_call_id,
         "tool_name" => "plugin.request_install",
         "input" => Jason.encode!(%{"plugin_id" => plugin["id"], "reason" => reason}),
         "status" => "running",
         "completion_mode" => "external_callback",
         "started_at" => SystemsClock.system_time(:millisecond),
         "auto_wait_seconds" => @user_interaction_auto_wait_seconds
       }
       |> Map.merge(CapabilityRequestStore.execution_fields(request)),
       Waits.event(session_id, wait)
     ]}
  end

  defp with_requested_conversation(ctx, conversation_id) when is_binary(conversation_id) do
    case String.trim(conversation_id) do
      "" -> ctx
      trimmed -> Map.put(ctx, :plugin_install_conversation_id, trimmed)
    end
  end

  defp with_requested_conversation(ctx, _conversation_id), do: ctx

  defp surface_for(%{"conversation_id" => conversation_id}, ctx)
       when is_binary(conversation_id) and conversation_id != "" do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

    message_id =
      if origin["provider"] == "internal" and origin["conversation_id"] == conversation_id and
           is_binary(origin["message_id"]) and origin["message_id"] != "" do
        origin["message_id"]
      else
        latest_conversation_message(ctx, conversation_id)
      end

    ref =
      if is_binary(message_id) and message_id != "",
        do: %{"conversation_id" => conversation_id, "message_id" => message_id},
        else: %{"conversation_id" => conversation_id}

    %{"surface_kind" => "conversation", "surface_ref" => ref}
  end

  defp surface_for(_pending, ctx), do: SalixAgent.Tools.OAuth.conversation_surface(ctx)

  defp latest_conversation_message(ctx, conversation_id) do
    case SalixAgent.OAuthStore.agent_oauth_context(ctx.agent_id) do
      {:ok, %{group_id: group_id}} ->
        SalixAgent.OAuthStore.latest_message(group_id, conversation_id)

      _ ->
        nil
    end
  end

  defp random_id, do: SystemsRuntime.Proc.random_bytes(8) |> Base.encode16(case: :lower)

  defp adapter do
    case SystemsRuntime.get_env(:salix_agent, :plugin_install_adapter_mod) do
      nil -> raise "plugin installs are not available here"
      module -> module
    end
  end

  defp failure(code, message, details \\ nil) do
    payload =
      if details,
        do: %{"code" => code, "message" => message, "plugins" => details},
        else: %{"code" => code, "message" => message}

    {:tool_failure, Jason.encode!(payload), code, "user_reportable", message, []}
  end
end
