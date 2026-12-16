defmodule SalixAgent.Tools.PersonalIMSend do
  @moduledoc """
  Router-only tool (`personal_im.send_message`) that lets a sole-owner
  Workspace owner send a Feishu or Lark message as their own signed-in user
  account.

  Defense-in-depth gates (positive allowlist; any missing gate refuses):
    1. Feature gate (`enabled?/0`, on by default; can be disabled via
       `{:salix_agent, :personal_im_send_enabled, false}`).
    2. Router-only & never inside a Task: refuses non-router roles, verified
       against `SalixAgent.Control.get(ctx.agent_id)`, and refuses any
       `ctx[:task_conversation_id]`.
    3. Direct owner interactive Comma conversation: reads
       `SalixAgent.ToolCallProvenance.origins(ctx)` and
       `SalixStore.ActingPerson.person!(ctx)` and requires `origins != []` and
       every origin to be a human-authored `internal` `user_chat` message with
       `owner_comma_interaction_v1: true`, `task_schedule: nil`, matching the
       Group's `router_conversation_id` (when present) and the exact
       `{:comma_user, uid}` principal. Refuses schedules, loops, colleague task
       requests, API keys, external provider users, and mixed batches.
    4. Sole-owner Workspace, non-privacy Group, verified `<provider>-member`
       account with `im_speak` (`im:message` + `im:message.send_as_user`),
       4A `require_directory_email_match` enforcement, and server-verified
       reply target / chat name enforced by `SalixAgent.PersonalIMSendPort`.

  Execution branches:
    * Target in the owner's trusted allowlist (`prepared["allowlisted"] == true`):
      executes immediately with `approval_mode: "allowlist"` and records an
      immutable audit row.
    * Default (1A): creates a `personal_im_send` CapabilityRequest (TTL 600s)
      binding sender `open_id`, target, canonical `content_sha256`, full `text`,
      attribution suffix, and scoped `idempotency_key`, and waits for the owner
      to approve or decline on the confirmation card.
  """

  alias SalixAgent.{
    CapabilityRequestStore,
    Control,
    GroupContext,
    OAuthStore,
    PersonalIMSendPort,
    Principal,
    ToolCallProvenance,
    Waits
  }

  alias SalixAgent.Tools.AsyncPolicy

  @user_interaction_auto_wait_seconds AsyncPolicy.user_interaction_tool_auto_wait_seconds()
  @request_seconds 600
  @max_preview_chars 280

  @doc "Whether `personal_im.send_message` is enabled (on by default; set `:personal_im_send_enabled` to `false` to disable)."
  @spec enabled?() :: boolean()
  def enabled?,
    do: SystemsRuntime.get_env(:salix_agent, :personal_im_send_enabled, true) == true

  @doc """
  Whether `personal_im.send_message` should be disclosed in tool discovery for
  the given agent context (Router-only, sole-owner Workspace with at least one
  valid `<provider>-member` Feishu/Lark connection).
  """
  @spec disclosed?(map()) :: boolean()
  def disclosed?(ctx) when is_map(ctx) do
    role = ctx[:role] || ctx["role"]
    task_conv = blank_to_nil(ctx[:task_conversation_id] || ctx["task_conversation_id"])
    tenant = ctx[:tenant_id] || ctx["tenant_id"] || ctx[:tenant] || ctx["tenant"]
    group = ctx[:group_id] || ctx["group_id"]

    enabled?() and
      is_nil(task_conv) and
      role in [nil, "router"] and
      is_binary(tenant) and tenant != "" and
      is_binary(group) and group != "" and
      PersonalIMSendPort.disclosed?(tenant, group)
  end

  def disclosed?(_ctx), do: false

  def defs do
    [
      {"personal_im.send_message",
       "Send or reply to a Feishu, Lark, or Slack text message as the signed-in Workspace owner's own personal account. " <>
         "Only available in interactive sole-owner Comma conversations (never in Workers, schedules, loops, colleague task requests, or privacy Groups). " <>
         "By default this shows a confirmation card in the Comma chat for the owner to review and approve before sending; " <>
         "if the target is in the owner's trusted allowlist, it sends directly. " <>
         "For Slack, use target_type \"chat_id\" with a channel/DM ID (C.../G.../D...) or \"open_id\" with a Slack user ID (U.../W...), and pass a Slack message ts as reply_to_message_id to reply in a thread. " <>
         "If a Feishu/Lark account lacks `im_speak` permission, call oauth.request_authorization with capabilities: [\"im_speak\"] first; " <>
         "if a Slack account lacks `chat:write`, call oauth.request_authorization(provider: \"slack\", alias: \"slack\", scopes: [\"chat:write\"], ...) first.",
       schema(), &__MODULE__.send_message/2, @user_interaction_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["provider", "target_type", "target_id", "text"],
      "properties" => %{
        "provider" => %{"type" => "string", "enum" => ["feishu", "lark", "slack"]},
        "target_type" => %{"type" => "string", "enum" => ["chat_id", "open_id"]},
        "target_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 256},
        "text" => %{"type" => "string", "minLength" => 1, "maxLength" => 16_000},
        "recipient" => %{"type" => "string", "maxLength" => 256},
        "reply_to_message_id" => %{"type" => "string", "maxLength" => 256},
        "reply_in_thread" => %{"type" => "boolean"}
      }
    }
  end

  def send_message(args, ctx) do
    do_send_message(args, "personal_im.send_message", ctx, false)
  end

  @doc """
  Entry point for `SalixMCP.SlackSendGuard` (`mcp.<alias>.slack_send_message`)
  in sole-owner Workspaces.

  Returns `:not_sole_owner` ONLY when the Workspace is not a sole-owner
  Workspace (e.g. a multi-owner Swarm Workspace) so the caller may apply the
  multi-owner guard path. Any other refusal or confirmation card or send result
  is returned as `{:tool_result, result}` and must NEVER fall back to
  `SalixMCP.Gateway.call_tool`.
  """
  @spec send_message_for_mcp(map(), String.t(), map()) ::
          :not_sole_owner | {:tool_result, term()}
  def send_message_for_mcp(args, operation_id, ctx)
      when is_map(args) and is_binary(operation_id) and is_map(ctx) do
    case do_send_message(args, operation_id, ctx, true) do
      :not_sole_owner -> :not_sole_owner
      result -> {:tool_result, result}
    end
  end

  @doc """
  Verifies a `slack_schedule_message` call against sole-owner Workspace policy,
  direct-owner provenance, live target verification, and trusted target
  allowlist.

  Returns:
    * `:not_sole_owner` when the Workspace is not a sole-owner Workspace
    * `{:ok, prepared}` when verified AND the target is in `trusted_targets`
    * `{:tool_result, failure}` on any refusal (including untrusted target)
  """
  @spec verify_scheduled_slack_send(map(), map()) ::
          :not_sole_owner | {:ok, map()} | {:tool_result, term()}
  def verify_scheduled_slack_send(args, ctx) when is_map(args) and is_map(ctx) do
    case prepare_for_send(args, ctx, true) do
      {:ok, %{prepared: prepared}} ->
        if prepared["allowlisted"] == true do
          {:ok, prepared}
        else
          {:tool_result,
           failure(
             "scheduled_send_requires_trusted_target",
             "Scheduling a Slack message in a sole-owner Workspace is only permitted for targets already in your trusted allowlist; send an immediate message via slack_send_message or personal_im.send_message first so the owner can approve and trust the target."
           )}
        end

      :not_sole_owner ->
        :not_sole_owner

      {:error, reason} ->
        {:tool_result, map_error(reason, args)}
    end
  end

  defp do_send_message(args, operation_id, ctx, mcp_mode?) do
    case prepare_for_send(args, ctx, mcp_mode?) do
      {:ok,
       %{
         tenant: tenant,
         group_id: group_id,
         actor_principal: actor_principal,
         surface: surface,
         prepared: prepared
       }} ->
        tool_call_id = ctx[:tool_call_id] || ctx["tool_call_id"] || random_id()
        session_id = ctx[:session_id] || ctx["session_id"]

        if prepared["allowlisted"] == true do
          execute_allowlisted(
            tenant,
            group_id,
            actor_principal,
            prepared,
            session_id,
            tool_call_id,
            args
          )
        else
          create_confirmation_card(
            tenant,
            group_id,
            actor_principal,
            prepared,
            surface,
            ctx,
            tool_call_id,
            operation_id
          )
        end

      :not_sole_owner ->
        :not_sole_owner

      {:error, reason} ->
        map_error(reason, args)
    end
  end

  defp prepare_for_send(args, ctx, mcp_mode?) do
    with :ok <- ensure_enabled(),
         :ok <- SalixAgent.Tools.validate_schema(args, schema()),
         {:ok, %{tenant: tenant, group_id: group_id}} <- resolve_agent_context(ctx),
         {:ok, params} <- normalize_params(args) do
      ownership =
        if mcp_mode?,
          do: PersonalIMSendPort.sole_owner_workspace?(tenant, group_id),
          else: true

      case ownership do
        false ->
          :not_sole_owner

        true ->
          with :ok <- ensure_router_not_task(ctx),
               {:ok, actor_principal, surface} <-
                 verify_direct_owner_interaction(ctx, tenant, group_id),
               {:ok, prepared} <-
                 PersonalIMSendPort.prepare_send(tenant, group_id, actor_principal, params) do
            {:ok,
             %{
               tenant: tenant,
               group_id: group_id,
               actor_principal: actor_principal,
               surface: surface,
               prepared: prepared
             }}
          end

        :unknown ->
          with :ok <- ensure_router_not_task(ctx),
               {:ok, actor_principal, surface} <-
                 verify_direct_owner_interaction(ctx, tenant, group_id) do
            case PersonalIMSendPort.prepare_send(tenant, group_id, actor_principal, params) do
              {:ok, prepared} ->
                {:ok,
                 %{
                   tenant: tenant,
                   group_id: group_id,
                   actor_principal: actor_principal,
                   surface: surface,
                   prepared: prepared
                 }}

              {:error, :not_sole_owner} ->
                :not_sole_owner

              {:error, reason} ->
                {:error, reason}
            end
          end
      end
    end
  end

  defp map_error(reason, args) do
    case reason do
      reason when is_binary(reason) ->
        failure("invalid_arguments", reason)

      {:tool_error, code, message} ->
        failure(code, message)

      {:missing_scope, "slack", missing_scopes} ->
        missing_str = Enum.join(List.wrap(missing_scopes), ", ")

        failure(
          "missing_im_speak_scope",
          "The slack personal account is missing required send scopes (#{missing_str}). " <>
            "Call oauth.request_authorization(provider: \"slack\", alias: \"slack\", scopes: [\"chat:write\"], reason: \"Send Slack messages as yourself\") first, then retry personal_im.send_message."
        )

      {:missing_scope, provider, missing_scopes} ->
        missing_str = Enum.join(List.wrap(missing_scopes), ", ")

        failure(
          "missing_im_speak_scope",
          "The #{provider} personal account is missing required send scopes (#{missing_str}). " <>
            "Call oauth.request_authorization(provider: #{inspect(provider)}, capabilities: [\"im_speak\"], reason: \"Send Feishu/Lark messages as yourself\") first, then retry personal_im.send_message."
        )

      :not_sole_owner ->
        failure(
          "not_sole_owner",
          "personal_im.send_message is only allowed for the sole owner of a single-owner Workspace."
        )

      :workspace_inactive ->
        failure(
          "workspace_inactive",
          "This Workspace is not active; personal IM sending is blocked."
        )

      :workspace_binding_changed ->
        failure(
          "workspace_binding_changed",
          "Workspace membership or binding changed after approval was requested; send was blocked."
        )

      :privacy_group_forbidden ->
        failure(
          "privacy_group_forbidden",
          "personal_im.send_message is forbidden in privacy Groups."
        )

      :member_account_not_connected ->
        failure(
          "member_account_not_connected",
          "No verified personal #{args["provider"]} account is connected in this Workspace. Connect it in Plugins or via oauth.request_authorization first."
        )

      :account_reauthorization_required ->
        failure(
          "account_reauthorization_required",
          "The personal #{args["provider"]} account needs reauthorization before sending messages."
        )

      :directory_email_verification_required ->
        failure(
          "directory_email_verification_required",
          "Your organization requires Feishu/Lark directory email verification before sending personal IM messages. Reconnect in Settings -> Plugins with your organization email."
        )

      :org_policy_unavailable ->
        failure(
          "org_policy_unavailable",
          "Organization IM policy could not be verified right now; refusing to send."
        )

      :capability_disabled_by_org_policy ->
        failure(
          "capability_disabled_by_org_policy",
          "Your organization policy disables personal IM message sending (im_speak)."
        )

      :reply_requires_chat_id ->
        failure(
          "reply_requires_chat_id",
          "Replying to a message requires target_type \"chat_id\" matching the message's chat."
        )

      :reply_target_mismatch ->
        failure(
          "reply_target_mismatch",
          "reply_to_message_id does not belong to target_id; refusing to send."
        )

      :reply_message_not_found ->
        failure(
          "reply_message_not_found",
          "Could not verify the chat of reply_to_message_id; refusing to send."
        )

      :target_not_found ->
        failure(
          "target_not_found",
          "The target user or conversation was not found; nothing was sent."
        )

      :target_inactive ->
        failure(
          "target_inactive",
          "The target user is deactivated/resigned or the conversation is archived/dissolved; nothing was sent."
        )

      {:target_recipient_mismatch, %{expected: expected, actual: actual}} ->
        failure(
          "target_recipient_mismatch",
          "Target identity (#{actual}) does not match expected recipient #{inspect(expected)}; nothing was sent."
        )

      :target_verification_unavailable ->
        failure(
          "target_verification_unavailable",
          "Could not verify the target recipient before sending; refusing to send without verification."
        )

      :delivery_outcome_unknown ->
        failure(
          "unknown_delivery_outcome_do_not_retry",
          "Delivery outcome is unknown because the request timed out or lost connection after dispatch. " <>
            "Do NOT resend this message and do NOT fall back to another messaging platform; check the target conversation or ask the user."
        )

      :personal_im_send_unavailable ->
        failure(
          "personal_im_send_unavailable",
          "Personal IM sending is not available on this server."
        )

      other ->
        failure("personal_im_send_failed", format_reason(other))
    end
  end

  defp ensure_enabled do
    if enabled?(),
      do: :ok,
      else:
        {:error,
         {:tool_error, "personal_im_send_disabled",
          "personal_im.send_message is currently disabled."}}
  end

  defp ensure_router_not_task(ctx) do
    task_conv = blank_to_nil(ctx[:task_conversation_id] || ctx["task_conversation_id"])
    role = ctx[:role] || ctx["role"]

    cond do
      not is_nil(task_conv) ->
        {:error,
         {:tool_error, "worker_forbidden",
          "personal_im.send_message cannot run inside a Task conversation."}}

      role not in [nil, "router"] ->
        {:error,
         {:tool_error, "worker_forbidden",
          "personal_im.send_message cannot run in a Worker or non-Router agent."}}

      true ->
        case Control.get(ctx.agent_id) do
          {:ok, %{"role" => agent_role}} when agent_role != "router" ->
            {:error,
             {:tool_error, "worker_forbidden",
              "personal_im.send_message cannot run in a Worker or non-Router agent."}}

          _ ->
            :ok
        end
    end
  end

  defp verify_direct_owner_interaction(ctx, tenant, group_id) do
    origins = ToolCallProvenance.origins(ctx)
    acting_origin = SalixStore.ActingPerson.person!(ctx)

    with {:ok, %{"router_conversation_id" => router_conv_id}}
         when is_binary(router_conv_id) and router_conv_id != "" <-
           GroupContext.get(group_id, tenant),
         true <- is_list(origins) and origins != [],
         true <- is_map(acting_origin),
         {:comma_user, uid} when is_binary(uid) and uid != "" <-
           Principal.from_origin(acting_origin),
         true <- direct_owner_origin?(acting_origin, uid, router_conv_id),
         true <- Enum.all?(origins, &direct_owner_origin?(&1, uid, router_conv_id)) do
      cid = acting_origin["conversation_id"]

      surface_ref =
        %{"conversation_id" => cid}
        |> then(fn ref ->
          case blank_to_nil(acting_origin["source_message_id"]) do
            nil -> ref
            msg_id -> Map.put(ref, "message_id", msg_id)
          end
        end)

      {:ok, Principal.encode!({:comma_user, uid}),
       %{"surface_kind" => "conversation", "surface_ref" => surface_ref}}
    else
      _ ->
        {:error,
         {:tool_error, "direct_owner_required",
          "personal_im.send_message requires a direct interactive owner message in the Comma home chat; schedules, loops, task requests, and mixed batches are forbidden."}}
    end
  end

  defp direct_owner_origin?(origin, uid, router_conv_id),
    do: SalixAgent.OwnerOrigin.direct_owner_origin?(origin, uid, router_conv_id)

  defp resolve_agent_context(ctx) do
    case OAuthStore.agent_oauth_context(ctx.agent_id) do
      {:ok, %{tenant: tenant, group_id: group_id}}
      when is_binary(tenant) and tenant != "" and is_binary(group_id) and group_id != "" ->
        {:ok, %{tenant: tenant, group_id: group_id}}

      _ ->
        {:error,
         {:tool_error, "missing_agent_context", "Agent workspace context is unavailable."}}
    end
  end

  defp normalize_params(args) do
    target_id = String.trim(args["target_id"] || "")
    text = args["text"] || ""

    cond do
      target_id == "" ->
        {:error, "target_id must not be blank"}

      String.trim(text) == "" ->
        {:error, "text must not be blank"}

      Regex.match?(~r/[\x00-\x08\x0B\x0C\x0E-\x1F]/u, text) ->
        {:error, "text must not contain control characters"}

      true ->
        {:ok,
         %{
           "provider" => args["provider"],
           "target_type" => args["target_type"],
           "target_id" => target_id,
           "text" => text,
           "recipient" => blank_to_nil(args["recipient"]),
           "reply_to_message_id" => blank_to_nil(args["reply_to_message_id"]),
           "reply_in_thread" => args["reply_in_thread"] == true
         }}
    end
  end

  defp execute_allowlisted(
         tenant,
         group_id,
         actor_principal,
         prepared,
         session_id,
         tool_call_id,
         args
       ) do
    scoped_key = "#{group_id}:#{session_id}:#{tool_call_id}"

    send_spec =
      prepared
      |> Map.put("approval_mode", "allowlist")
      |> Map.put("idempotency_key", scoped_key)

    case PersonalIMSendPort.execute_send(tenant, group_id, actor_principal, send_spec) do
      {:ok, sent} ->
        Jason.encode!(%{
          "status" => "sent",
          "approval_mode" => "allowlist",
          "provider" => prepared["provider"],
          "target_type" => prepared["target_type"],
          "target_id" => prepared["target_id"],
          "message_id" => sent["message_id"],
          "content_sha256" => prepared["content_sha256"],
          "attribution_applied" => prepared["attribution_applied"] == true
        })

      {:error, reason} when is_binary(reason) ->
        failure("personal_im_send_failed", reason)

      {:error, reason} ->
        map_error(reason, args)
    end
  end

  defp create_confirmation_card(
         tenant,
         group_id,
         actor_principal,
         prepared,
         surface,
         ctx,
         tool_call_id,
         operation_id
       ) do
    session_id = ctx[:session_id] || ctx["session_id"]
    text = prepared["text"] || ""
    scoped_key = "#{group_id}:#{session_id}:#{tool_call_id}"

    send_spec = %{
      "provider" => prepared["provider"],
      "tool_name" => operation_id,
      "owner_principal" => prepared["owner_principal"] || actor_principal,
      "sender_open_id" => prepared["sender_open_id"],
      "sender_name" => prepared["sender_name"],
      "target_type" => prepared["target_type"],
      "target_id" => prepared["target_id"],
      "target_label" => prepared["target_label"],
      "target_label_verified" => prepared["target_label_verified"] == true,
      "recipient" => prepared["recipient"],
      "workspace_kind" => prepared["workspace_kind"],
      "workspace_binding_version" => prepared["workspace_binding_version"],
      "reply_to_message_id" => prepared["reply_to_message_id"],
      "reply_in_thread" => prepared["reply_in_thread"] == true,
      "text" => text,
      "text_preview" => preview_text(text),
      "content_sha256" => prepared["content_sha256"],
      "attribution_applied" => prepared["attribution_applied"] == true,
      "attribution_text" => prepared["attribution_text"],
      "idempotency_key" => scoped_key
    }

    {:ok, request} =
      CapabilityRequestStore.create_capability_request(
        %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "source_agent_id" => ctx.agent_id,
          "source_session_id" => session_id,
          "tool_call_id" => tool_call_id,
          "request_type" => "personal_im_send",
          "request_payload" => %{"personal_im_send" => send_spec},
          "expires_at" => div(SystemsClock.system_time(:millisecond), 1000) + @request_seconds
        }
        |> Map.merge(surface)
      )

    content =
      Jason.encode!(%{
        "status" => "running",
        "request_id" => request["request_id"],
        "tool_call_id" => tool_call_id,
        "content_sha256" => send_spec["content_sha256"],
        "message" =>
          "A confirmation card has been shown in Comma Web and Desktop for this chat so the owner can review the recipient, content, and attribution before sending. " <>
            "Wait for them to approve or decline (mobile and Pion clients do not yet render this card; if the owner is on mobile, ask them to confirm on Web or Desktop). " <>
            "Do not call #{operation_id} again for the same message."
      })

    wait =
      Waits.build(
        "personal IM send confirmation",
        @user_interaction_auto_wait_seconds,
        "auto_wait",
        %{"tool_call_id" => tool_call_id, "tool_name" => operation_id}
      )

    {content,
     [
       %{
         "type" => "async_tool_call_started",
         "session_id" => session_id,
         "tool_call_id" => tool_call_id,
         "tool_name" => operation_id,
         "input" =>
           Jason.encode!(
             Map.take(send_spec, [
               "provider",
               "target_type",
               "target_id",
               "target_label",
               "target_label_verified",
               "reply_to_message_id",
               "content_sha256",
               "attribution_applied"
             ])
           ),
         "status" => "running",
         "completion_mode" => "external_callback",
         "started_at" => SystemsClock.system_time(:millisecond),
         "auto_wait_seconds" => @user_interaction_auto_wait_seconds
       }
       |> Map.merge(CapabilityRequestStore.execution_fields(request)),
       Waits.event(session_id, wait)
     ]}
  end

  defp preview_text(text) when is_binary(text) do
    trimmed = String.trim(text)

    if String.length(trimmed) > @max_preview_chars do
      String.slice(trimmed, 0, @max_preview_chars) <> "…"
    else
      trimmed
    end
  end

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp random_id, do: SystemsRuntime.Proc.random_bytes(8) |> Base.encode16(case: :lower)

  defp format_reason(reason), do: inspect(reason)

  defp failure(code, message) do
    {:tool_failure, Jason.encode!(%{"code" => code, "message" => message}), code,
     "user_reportable", message, []}
  end
end
