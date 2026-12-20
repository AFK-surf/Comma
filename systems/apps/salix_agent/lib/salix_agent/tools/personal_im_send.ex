defmodule SalixAgent.Tools.PersonalIMSend do
  @moduledoc """
  Tool (`personal_im.send_message`) that lets a sole-owner Workspace owner send
  a Feishu, Lark, or Slack message as their own signed-in user account.

  Policy split by Workspace kind (`SalixAgent.PersonalIMSendPort.workspace_policy_mode/2`):
    * **Active sole-owner personal Workspaces (`:personal`, `kind in ["standard", "guest"]`)**:
      available in both the Router and allowed owner Workers across Comma App,
      linked personal 1:1 DM channels (WeChat, Telegram, iMessage, Line, etc.),
      owner-created schedules, Loops, and `station:` schedules. Sends immediately
      with `approval_mode: "direct"`, no target allowlist, no confirmation card,
      and no attribution suffix, while rejecting unattributed/empty turns,
      `:unnamed` turns, multi-person group chats, creator-less or foreign
      schedules/loops/stations, `email`/`webhook`/`provider_system` origins,
      foreign `comma_user` principals, passive `proactive_handoff: true`
      triggers, meeting/triage/collaboration/task-request/privacy tasks, and
      privacy Groups.
    * **Team Workspaces (`:team`, `kind == "team"`) and strict/fallback modes**:
      Router-only & never inside a Task. Admits only the positive allowlist of
      sole-owner Router origins (direct Comma home chat, owner home-chat
      `task_schedule`, owner-created schedules/Loops excluding `station:`, and
      same-Group internal `agent_task` reports verified by `owner_agent_task?/4`),
      enforces 4A `require_directory_email_match` and org `im_speak` policy,
      and either sends immediately when the target is in `trusted_targets`
      (`approval_mode: "allowlist"`) or creates a `personal_im_send`
      confirmation card (TTL 600s) in the owner's Comma home chat.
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
  the given agent context.

  In active sole-owner personal Workspaces (`:personal`), discloses in both the
  Router and allowed owner Workers. In Team Workspaces and fallback modes,
  discloses only in Router turns outside Tasks.
  """
  @spec disclosed?(map()) :: boolean()
  def disclosed?(ctx) when is_map(ctx) do
    role = ctx[:role] || ctx["role"]
    task_conv = blank_to_nil(ctx[:task_conversation_id] || ctx["task_conversation_id"])
    tenant = ctx[:tenant_id] || ctx["tenant_id"] || ctx[:tenant] || ctx["tenant"]
    group = ctx[:group_id] || ctx["group_id"]

    if enabled?() and is_binary(tenant) and tenant != "" and is_binary(group) and group != "" do
      case PersonalIMSendPort.workspace_policy_mode(tenant, group) do
        :personal ->
          role in [nil, "router", "worker"] and
            (is_nil(task_conv) or personal_task_allowed_for_ctx?(tenant, group, task_conv)) and
            PersonalIMSendPort.disclosed?(tenant, group)

        _strict ->
          is_nil(task_conv) and role in [nil, "router"] and
            PersonalIMSendPort.disclosed?(tenant, group)
      end
    else
      false
    end
  end

  def disclosed?(_ctx), do: false

  defp personal_task_allowed_for_ctx?(tenant, group, task_conv) do
    case PersonalIMSendPort.sole_owner_principal(tenant, group) do
      {:ok, owner_principal} when is_binary(owner_principal) and owner_principal != "" ->
        PersonalIMSendPort.personal_task_allowed?(tenant, group, task_conv, owner_principal)

      _ ->
        false
    end
  end

  def defs do
    [
      {"personal_im.send_message",
       "Send or reply to a Feishu, Lark, or Slack text message as the signed-in Workspace owner's own personal account. " <>
         "In active sole-owner personal Workspaces (`standard` / `guest`), this is available in both the Router and owner Workers across Comma App, linked personal 1:1 channels (WeChat, Telegram, iMessage, Line, etc.), and owner-created schedules/loops, and sends directly without a confirmation card, allowlist, or attribution suffix (still refusing unattributed turns, multi-person group chats, foreign users, creator-less/foreign schedules, passive proactive handoffs, collaboration/task-request/triage/meeting-preparation tasks, and privacy Groups). " <>
         "In Team Workspaces (`team`), this is Router-only and shows a confirmation card in the owner's Comma home chat before sending unless the target is in the owner's trusted allowlist (and enforces org admin `im_speak` and directory-email policy). " <>
         "For Slack, use target_type \"chat_id\" with a channel/DM ID (C.../G.../D...) or \"open_id\" with a Slack user ID (U.../W...), and pass a Slack message ts as reply_to_message_id to reply in a thread. " <>
         "If a Feishu/Lark account lacks `im_speak` permission, call oauth.request_authorization with capabilities: [\"im_speak\"] first; " <>
         "if a Slack account lacks `chat:write`, call oauth.request_authorization(provider: \"slack\", alias: \"slack\", scopes: [\"chat:write\"], ...) first.",
       schema(), &__MODULE__.send_message/2, @user_interaction_auto_wait_seconds,
       [safety: "write", runtimes: [:internal]]}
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
  Returns the sole-owner principal (`"comma_user|<uid>"`) when `ctx` is a
  verified sole-owner turn (safe to stamp as schedule/loop creator), or `nil`
  otherwise. Decoupled from `:personal_im_send_enabled`, and fails closed
  (`nil`) when `sole_owner_principal/2` is unavailable or raises.
  """
  @spec verified_sole_owner_principal(map()) :: String.t() | nil
  def verified_sole_owner_principal(ctx) when is_map(ctx) do
    agent_id = ctx[:agent_id] || ctx["agent_id"]

    with true <- is_binary(agent_id) and agent_id != "",
         {:ok, %{tenant: tenant, group_id: group_id}} <- resolve_agent_context(ctx),
         {:sole_owner, owner_uid} when is_binary(owner_uid) and owner_uid != "" <-
           resolve_sole_owner(tenant, group_id),
         {:ok, owner_principal, _surface} <-
           verify_sole_owner_turn(ctx, tenant, group_id, owner_uid) do
      owner_principal
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def verified_sole_owner_principal(_ctx), do: nil

  @doc """
  Returns the sole-owner principal (`"comma_user|<uid>"`) only when `ctx` is a
  verified active sole-owner personal Workspace turn (`:personal` policy mode
  and `verify_personal_workspace_access/4` succeeds — e.g. verified owner 1:1
  DM or Comma App turn). Returns `nil` for Team/CFT Workspaces, group chats,
  stranger DMs, and passive handoffs.
  """
  @spec verified_personal_owner_principal(map()) :: String.t() | nil
  def verified_personal_owner_principal(ctx) when is_map(ctx) do
    agent_id = ctx[:agent_id] || ctx["agent_id"]

    with true <- is_binary(agent_id) and agent_id != "",
         {:ok, %{tenant: tenant, group_id: group_id}} <- resolve_agent_context(ctx),
         :personal <- PersonalIMSendPort.workspace_policy_mode(tenant, group_id),
         {:sole_owner, owner_uid} when is_binary(owner_uid) and owner_uid != "" <-
           resolve_sole_owner(tenant, group_id),
         {:ok, owner_principal, _surface} <-
           verify_personal_workspace_access(ctx, tenant, group_id, owner_uid) do
      owner_principal
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def verified_personal_owner_principal(_ctx), do: nil

  defp verify_sole_owner_turn(ctx, tenant, group_id, owner_uid) do
    if PersonalIMSendPort.workspace_policy_mode(tenant, group_id) == :personal do
      verify_personal_workspace_access(ctx, tenant, group_id, owner_uid)
    else
      with :ok <- ensure_router_not_task(ctx) do
        verify_owner_router_context(ctx, tenant, group_id, owner_uid)
      end
    end
  end

  @doc """
  Minimal cross-person and passive-automation guard for `SalixMCP.SlackSendGuard`
  in active sole-owner personal Workspaces (`:personal`).
  """
  @spec verify_personal_workspace_access_for_mcp(String.t(), String.t(), map()) ::
          :ok | {:tool_result, term()}
  def verify_personal_workspace_access_for_mcp(tenant, group_id, ctx)
      when is_binary(tenant) and is_binary(group_id) and is_map(ctx) do
    case resolve_sole_owner(tenant, group_id) do
      {:sole_owner, owner_uid} when is_binary(owner_uid) and owner_uid != "" ->
        case verify_personal_workspace_access(ctx, tenant, group_id, owner_uid) do
          {:ok, _owner_principal, nil} -> :ok
          {:error, reason} -> {:tool_result, map_error(reason, %{"provider" => "slack"})}
        end

      _ ->
        {:tool_result, map_error(:not_sole_owner, %{"provider" => "slack"})}
    end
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
         prepared: prepared,
         policy_mode: policy_mode
       }} ->
        tool_call_id = ctx[:tool_call_id] || ctx["tool_call_id"] || random_id()
        session_id = ctx[:session_id] || ctx["session_id"]

        cond do
          policy_mode == :personal ->
            execute_direct(
              tenant,
              group_id,
              actor_principal,
              prepared,
              session_id,
              tool_call_id,
              args,
              "direct"
            )

          prepared["allowlisted"] == true ->
            execute_direct(
              tenant,
              group_id,
              actor_principal,
              prepared,
              session_id,
              tool_call_id,
              args,
              "allowlist"
            )

          true ->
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
      policy_mode = PersonalIMSendPort.workspace_policy_mode(tenant, group_id)

      if policy_mode == :personal do
        case resolve_sole_owner(tenant, group_id) do
          {:sole_owner, owner_uid} when is_binary(owner_uid) and owner_uid != "" ->
            with {:ok, actor_principal, surface} <-
                   verify_personal_workspace_access(ctx, tenant, group_id, owner_uid),
                 {:ok, prepared} <-
                   PersonalIMSendPort.prepare_send(tenant, group_id, actor_principal, params) do
              {:ok,
               %{
                 tenant: tenant,
                 group_id: group_id,
                 actor_principal: actor_principal,
                 surface: surface,
                 prepared: prepared,
                 policy_mode: :personal
               }}
            end

          _ ->
            if mcp_mode?, do: :not_sole_owner, else: {:error, :not_sole_owner}
        end
      else
        case resolve_sole_owner(tenant, group_id) do
          :not_sole_owner ->
            if mcp_mode?, do: :not_sole_owner, else: {:error, :not_sole_owner}

          {ownership, expected_owner_uid} ->
            with :ok <- ensure_router_not_task(ctx),
                 {:ok, actor_principal, surface} <-
                   verify_owner_router_context(ctx, tenant, group_id, expected_owner_uid) do
              case PersonalIMSendPort.prepare_send(tenant, group_id, actor_principal, params) do
                {:ok, prepared} ->
                  {:ok,
                   %{
                     tenant: tenant,
                     group_id: group_id,
                     actor_principal: actor_principal,
                     surface: surface,
                     prepared: prepared,
                     policy_mode: policy_mode
                   }}

                {:error, :not_sole_owner} when mcp_mode? and ownership == :unknown ->
                  :not_sole_owner

                {:error, reason} ->
                  {:error, reason}
              end
            end
        end
      end
    end
  end

  defp resolve_sole_owner(tenant, group_id) do
    case PersonalIMSendPort.sole_owner_principal(tenant, group_id) do
      {:ok, "comma_user|" <> owner_uid} when byte_size(owner_uid) > 0 ->
        {:sole_owner, owner_uid}

      {:ok, _other} ->
        :not_sole_owner

      :none ->
        :not_sole_owner

      :unknown ->
        case PersonalIMSendPort.sole_owner_workspace?(tenant, group_id) do
          false -> :not_sole_owner
          true -> {:sole_owner, nil}
          :unknown -> {:unknown, nil}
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

  defp verify_personal_workspace_access(ctx, tenant, group_id, expected_owner_uid)
       when is_binary(expected_owner_uid) and expected_owner_uid != "" do
    role = ctx[:role] || ctx["role"]
    task_conv = blank_to_nil(ctx[:task_conversation_id] || ctx["task_conversation_id"])
    acting_state = SalixStore.ActingPerson.get(ctx)
    origins = ToolCallProvenance.origins(ctx)
    owner_principal = Principal.encode!({:comma_user, expected_owner_uid})

    acting_origin =
      case acting_state do
        {kind, origin, _source} when kind in [:person, :source] and is_map(origin) -> origin
        _ -> nil
      end

    all_origins =
      (List.wrap(origins) ++ List.wrap(acting_origin))
      |> Enum.filter(&is_map/1)
      |> Enum.uniq()

    with :ok <- ensure_personal_role(ctx, role),
         false <- acting_state == :unnamed,
         :ok <- ensure_personal_task(tenant, group_id, task_conv, owner_principal),
         :ok <-
           verify_personal_origins(
             all_origins,
             task_conv,
             tenant,
             group_id,
             expected_owner_uid,
             owner_principal
           ) do
      {:ok, owner_principal, nil}
    else
      true -> {:error, direct_owner_required_error()}
      {:error, _} = err -> err
    end
  end

  defp verify_personal_workspace_access(_ctx, _tenant, _group_id, _expected_owner_uid),
    do: {:error, :not_sole_owner}

  defp ensure_personal_role(ctx, role) do
    agent_id = ctx[:agent_id] || ctx["agent_id"]

    cond do
      role not in [nil, "router", "worker"] ->
        {:error,
         {:tool_error, "worker_forbidden",
          "personal_im.send_message can only run in a Router or owner Worker agent."}}

      is_binary(agent_id) and agent_id != "" ->
        case Control.get(agent_id) do
          {:ok, %{"role" => agent_role}} when agent_role not in ["router", "worker"] ->
            {:error,
             {:tool_error, "worker_forbidden",
              "personal_im.send_message can only run in a Router or owner Worker agent."}}

          _ ->
            :ok
        end

      true ->
        :ok
    end
  end

  defp ensure_personal_task(_tenant, _group_id, nil, _owner_principal), do: :ok

  defp ensure_personal_task(tenant, group_id, task_conv, owner_principal) do
    if PersonalIMSendPort.personal_task_allowed?(tenant, group_id, task_conv, owner_principal) do
      :ok
    else
      {:error,
       {:tool_error, "worker_forbidden",
        "personal_im.send_message cannot run inside a collaboration, task-request, triage, meeting-preparation, or privacy Task."}}
    end
  end

  defp verify_personal_origins(
         [],
         nil,
         _tenant,
         _group_id,
         _expected_owner_uid,
         _owner_principal
       ),
       do: {:error, direct_owner_required_error()}

  defp verify_personal_origins(
         all_origins,
         task_conv,
         tenant,
         group_id,
         expected_owner_uid,
         owner_principal
       ) do
    cond do
      Enum.any?(all_origins, fn origin ->
        match?(
          {:comma_user, other} when other != expected_owner_uid,
          Principal.from_origin(origin)
        )
      end) ->
        {:error, :not_sole_owner}

      Enum.all?(
        all_origins,
        &allowed_personal_origin?(
          &1,
          task_conv,
          tenant,
          group_id,
          expected_owner_uid,
          owner_principal
        )
      ) ->
        :ok

      true ->
        {:error, direct_owner_required_error()}
    end
  end

  defp allowed_personal_origin?(
         origin,
         task_conv,
         tenant,
         group_id,
         expected_owner_uid,
         owner_principal
       )
       when is_map(origin) do
    cond do
      blocked_automated_origin?(origin) ->
        false

      not is_nil(origin["task_request_id"]) or not is_nil(origin["collaboration_id"]) or
          origin["conversation_kind"] in ["collaboration", "task_request"] ->
        false

      true ->
        principal = Principal.from_origin(origin)

        cond do
          principal == {:comma_user, expected_owner_uid} and Principal.human_authored?(origin) ->
            true

          match?({:provider_user, _, _}, principal) ->
            {:provider_user, connect_id, subject_id} = principal

            Principal.human_authored?(origin) and
              Principal.direct_dm_origin?(origin) and
              PersonalIMSendPort.personal_provider_user_owner?(
                group_id,
                connect_id,
                subject_id,
                expected_owner_uid
              )

          origin["provider"] in ["schedule", "loop"] and
              personal_schedule_or_loop_principal?(
                principal,
                origin,
                task_conv,
                group_id,
                expected_owner_uid
              ) ->
            true

          origin["provider"] == "internal" and origin["conversation_kind"] == "agent_task" and
            origin["agent_group_id"] == group_id and
            is_binary(origin["conversation_id"]) and origin["conversation_id"] != "" ->
            PersonalIMSendPort.personal_task_allowed?(
              tenant,
              group_id,
              origin["conversation_id"],
              owner_principal
            )

          true ->
            false
        end
    end
  end

  defp allowed_personal_origin?(
         _origin,
         _task_conv,
         _tenant,
         _group_id,
         _expected_owner_uid,
         _owner_principal
       ),
       do: false

  defp personal_schedule_or_loop_principal?(
         {:schedule, sched_id, creator},
         origin,
         task_conv,
         group_id,
         expected_owner_uid
       )
       when is_binary(sched_id) and sched_id != "" do
    case creator do
      {:comma_user, ^expected_owner_uid} ->
        true

      {:provider_user, connect_id, subject_id} ->
        origin["provider"] == "schedule" and
          String.starts_with?(sched_id, "station:") and
          byte_size(sched_id) > byte_size("station:") and
          is_binary(task_conv) and task_conv != "" and
          PersonalIMSendPort.personal_provider_user_owner?(
            group_id,
            connect_id,
            subject_id,
            expected_owner_uid
          )

      _ ->
        false
    end
  end

  defp personal_schedule_or_loop_principal?(
         _principal,
         _origin,
         _task_conv,
         _group_id,
         _expected_owner_uid
       ),
       do: false

  defp verify_owner_router_context(ctx, tenant, group_id, expected_owner_uid) do
    acting_state = SalixStore.ActingPerson.get(ctx)
    origins = ToolCallProvenance.origins(ctx)
    source_ids = ToolCallProvenance.source_ids(ctx)

    acting_origin =
      case acting_state do
        {kind, origin, _source} when kind in [:person, :source] and is_map(origin) -> origin
        _ -> nil
      end

    all_origins =
      (List.wrap(origins) ++ List.wrap(acting_origin))
      |> Enum.filter(&is_map/1)
      |> Enum.uniq()

    with {:ok, %{"router_conversation_id" => router_conv_id}}
         when is_binary(router_conv_id) and router_conv_id != "" <-
           GroupContext.get(group_id, tenant),
         false <- acting_state == :unnamed,
         {:ok, uid} <- resolve_owner_uid(all_origins, expected_owner_uid),
         true <-
           allowed_turn_origins?(all_origins, source_ids, tenant, uid, group_id, router_conv_id) do
      surface_ref = build_surface_ref(router_conv_id, acting_origin, all_origins, uid)

      {:ok, Principal.encode!({:comma_user, uid}),
       %{"surface_kind" => "conversation", "surface_ref" => surface_ref}}
    else
      {:error, :not_sole_owner} ->
        {:error, :not_sole_owner}

      _ ->
        {:error, direct_owner_required_error()}
    end
  end

  defp direct_owner_required_error do
    {:tool_error, "direct_owner_required",
     "personal_im.send_message is only allowed in sole-owner Router turns from the owner's Comma home chat, owner schedules/loops, or same-Group internal task reports; external users, colleague task requests, other users' schedules/loops, and passive proactive handoffs are forbidden."}
  end

  defp resolve_owner_uid(all_origins, expected_owner_uid) do
    {direct_uids, schedule_uids} =
      Enum.reduce(all_origins, {[], []}, fn origin, {direct_acc, sched_acc} ->
        case Principal.from_origin(origin) do
          {:comma_user, u} when is_binary(u) and u != "" ->
            {[u | direct_acc], sched_acc}

          {:schedule, _id, {:comma_user, u}} when is_binary(u) and u != "" ->
            {direct_acc, [u | sched_acc]}

          _ ->
            {direct_acc, sched_acc}
        end
      end)

    direct_uids = Enum.uniq(direct_uids)
    all_uids = Enum.uniq(direct_uids ++ schedule_uids)

    case all_uids do
      [u] ->
        cond do
          is_binary(expected_owner_uid) and expected_owner_uid != "" and u != expected_owner_uid ->
            if u in direct_uids,
              do: {:error, :not_sole_owner},
              else: {:error, :direct_owner_required}

          true ->
            {:ok, u}
        end

      [] ->
        if is_binary(expected_owner_uid) and expected_owner_uid != "",
          do: {:ok, expected_owner_uid},
          else: {:error, :direct_owner_required}

      _multiple ->
        {:error, :direct_owner_required}
    end
  end

  defp allowed_turn_origins?([], _source_ids, _tenant, _uid, _group_id, _router_conv_id),
    do: false

  defp allowed_turn_origins?(all_origins, source_ids, tenant, uid, group_id, router_conv_id) do
    Enum.all?(
      all_origins,
      &allowed_sole_owner_origin?(&1, tenant, uid, group_id, router_conv_id)
    ) and
      unattributed_sources_safe?(all_origins, source_ids, uid)
  end

  defp unattributed_sources_safe?(_all_origins, [], _uid), do: true

  defp unattributed_sources_safe?(all_origins, source_ids, uid) do
    origin_sids =
      all_origins
      |> Enum.map(&blank_to_nil(&1["source_message_id"]))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    owner_schedule_ids =
      all_origins
      |> Enum.filter(fn origin ->
        origin["provider"] == "schedule" and owner_schedule_or_loop_origin?(origin, uid)
      end)
      |> Enum.map(&blank_to_nil(&1["schedule_id"]))
      |> Enum.reject(&is_nil/1)

    owner_loop_ids =
      all_origins
      |> Enum.filter(fn origin ->
        origin["provider"] == "loop" and owner_schedule_or_loop_origin?(origin, uid)
      end)
      |> Enum.map(&blank_to_nil(&1["loop_id"]))
      |> Enum.reject(&is_nil/1)

    Enum.all?(source_ids, fn sid ->
      MapSet.member?(origin_sids, sid) or
        Enum.any?(owner_schedule_ids, fn id ->
          sid == "schedule:" <> id or String.starts_with?(sid, "schedule:" <> id <> ":")
        end) or
        Enum.any?(owner_loop_ids, fn id ->
          sid == "loop:" <> id or String.starts_with?(sid, "loop:" <> id <> ":")
        end)
    end)
  end

  defp allowed_sole_owner_origin?(origin, tenant, uid, group_id, router_conv_id)
       when is_map(origin) do
    cond do
      blocked_automated_origin?(origin) ->
        false

      direct_owner_origin?(origin, uid, router_conv_id) ->
        true

      owner_task_schedule_origin?(origin, uid, router_conv_id) ->
        true

      owner_schedule_or_loop_origin?(origin, uid) ->
        true

      same_group_agent_task_origin?(origin, tenant, group_id, uid) ->
        true

      true ->
        false
    end
  end

  defp allowed_sole_owner_origin?(_origin, _tenant, _uid, _group_id, _router_conv_id), do: false

  defp blocked_automated_origin?(origin) do
    origin["proactive_handoff"] == true or
      not is_nil(origin["meeting_preparation"]) or
      not is_nil(origin["triage_investigation"]) or
      not is_nil(origin["group_triage"])
  end

  defp direct_owner_origin?(origin, uid, router_conv_id),
    do: SalixAgent.OwnerOrigin.direct_owner_origin?(origin, uid, router_conv_id)

  defp owner_task_schedule_origin?(
         %{
           "provider" => "internal",
           "source_actor_type" => "user",
           "conversation_kind" => "user_chat",
           "owner_comma_interaction_v1" => true,
           "conversation_id" => cid
         } = origin,
         uid,
         router_conv_id
       )
       when is_binary(cid) and cid != "" and is_binary(uid) and uid != "" and
              is_binary(router_conv_id) and router_conv_id != "" do
    not is_nil(origin["task_schedule"]) and
      cid == router_conv_id and
      Principal.human_authored?(origin) and
      Principal.from_origin(origin) == {:comma_user, uid}
  end

  defp owner_task_schedule_origin?(_origin, _uid, _router_conv_id), do: false

  defp owner_schedule_or_loop_origin?(%{"provider" => provider} = origin, uid)
       when provider in ["schedule", "loop"] and is_binary(uid) and uid != "" do
    is_nil(origin["device_id"]) and
      case Principal.from_origin(origin) do
        {:schedule, sched_id, {:comma_user, ^uid}}
        when is_binary(sched_id) and sched_id != "" ->
          not String.starts_with?(sched_id, "station:")

        _ ->
          false
      end
  end

  defp owner_schedule_or_loop_origin?(_origin, _uid), do: false

  defp same_group_agent_task_origin?(
         %{
           "provider" => "internal",
           "conversation_kind" => "agent_task",
           "source_actor_type" => actor_type,
           "agent_group_id" => origin_group_id,
           "conversation_id" => cid
         } = origin,
         tenant,
         group_id,
         uid
       )
       when actor_type in ["agent", "system"] and is_binary(tenant) and tenant != "" and
              is_binary(group_id) and group_id != "" and is_binary(cid) and cid != "" and
              is_binary(uid) and uid != "" do
    origin_group_id == group_id and
      is_nil(Principal.from_origin(origin)) and
      PersonalIMSendPort.owner_agent_task?(
        tenant,
        group_id,
        cid,
        Principal.encode!({:comma_user, uid})
      )
  end

  defp same_group_agent_task_origin?(_origin, _tenant, _group_id, _uid), do: false

  defp build_surface_ref(router_conv_id, acting_origin, all_origins, uid) do
    acting_msg_id =
      if is_map(acting_origin) and
           (direct_owner_origin?(acting_origin, uid, router_conv_id) or
              owner_task_schedule_origin?(acting_origin, uid, router_conv_id)) do
        blank_to_nil(acting_origin["source_message_id"])
      end

    direct_msg_id =
      acting_msg_id ||
        all_origins
        |> Enum.reverse()
        |> Enum.find_value(fn origin ->
          if direct_owner_origin?(origin, uid, router_conv_id) or
               owner_task_schedule_origin?(origin, uid, router_conv_id) do
            blank_to_nil(origin["source_message_id"])
          end
        end)

    %{"conversation_id" => router_conv_id}
    |> then(fn ref ->
      if is_binary(direct_msg_id), do: Map.put(ref, "message_id", direct_msg_id), else: ref
    end)
  end

  defp resolve_agent_context(ctx) do
    agent_id = ctx[:agent_id] || ctx["agent_id"]

    with true <- is_binary(agent_id) and agent_id != "",
         {:ok, %{tenant: tenant, group_id: group_id}}
         when is_binary(tenant) and tenant != "" and is_binary(group_id) and group_id != "" <-
           OAuthStore.agent_oauth_context(agent_id) do
      {:ok, %{tenant: tenant, group_id: group_id}}
    else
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

  defp execute_direct(
         tenant,
         group_id,
         actor_principal,
         prepared,
         session_id,
         tool_call_id,
         args,
         approval_mode
       ) do
    scoped_key = "#{group_id}:#{session_id}:#{tool_call_id}"

    send_spec =
      prepared
      |> Map.put("approval_mode", approval_mode)
      |> Map.put("idempotency_key", scoped_key)

    case PersonalIMSendPort.execute_send(tenant, group_id, actor_principal, send_spec) do
      {:ok, sent} ->
        Jason.encode!(%{
          "status" => "sent",
          "approval_mode" => approval_mode,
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
