defmodule SalixMCP.SlackSendGuard do
  @moduledoc """
  Level 2 pre-send guard for the official hosted Slack MCP
  (`mcp1_0000000000000000008`).

  Intercepts `slack_send_message` and `slack_schedule_message` by canonical
  `binding["mcp_id"] == SalixMCP.Builtins.slack_mcp_id()` (alias-independent,
  cannot be bypassed by renaming the binding alias). Read tools and
  `slack_send_message_draft` are not intercepted.
  """

  alias SalixAgent.PersonalIMSendPort
  alias SalixAgent.Tools.PersonalIMSend
  alias SalixMCP.{Builtins, Credentials, Store}

  @guarded_tools ~w(slack_send_message slack_schedule_message)
  @slack_personal_messages_mod SalixIM.Provider.Slack.PersonalMessages
  @unknown_delivery_message "Delivery outcome is unknown because the request timed out or lost connection after dispatch. " <>
                              "Do NOT resend this message and do NOT fall back to another messaging platform; check the target conversation or ask the user."

  @doc "Returns `true` if the binding and resolved MCP tool name must pass through this guard."
  @spec guarded_tool?(map(), String.t()) :: boolean()
  def guarded_tool?(%{"mcp_id" => mcp_id}, tool_name)
      when is_binary(tool_name) do
    mcp_id == Builtins.slack_mcp_id() and tool_name in @guarded_tools
  end

  def guarded_tool?(_binding, _tool_name), do: false

  @doc """
  Enforces Level 2 pre-send verification for official Slack MCP send/schedule
  tools. Returns `{:tool_result, result}` on interception/refusal/completion or
  passes through the guarded upstream result.
  """
  @spec call(map(), map(), String.t(), String.t(), map(), map(), (-> term())) ::
          {:tool_result, term()} | {:ok, map()} | {:error, term()}
  def call(scope, binding, tool_name, operation_id, args, ctx, upstream_call_fn)
      when is_map(scope) and is_map(binding) and is_binary(tool_name) and
             is_binary(operation_id) and is_function(upstream_call_fn, 0) do
    tenant_id = Map.get(scope, :tenant_id)
    group_id = Map.get(scope, :group_id)

    if PersonalIMSendPort.impl() != nil and is_binary(tenant_id) and is_binary(group_id) and
         PersonalIMSendPort.workspace_policy_mode(tenant_id, group_id) == :personal do
      case PersonalIMSend.verify_personal_workspace_access_for_mcp(tenant_id, group_id, ctx) do
        :ok -> invoke_upstream_guarded(upstream_call_fn)
        {:tool_result, result} -> {:tool_result, result}
      end
    else
      case extract_and_validate_args(args) do
        {:ok, mapped_args} ->
          if PersonalIMSendPort.impl() != nil do
            run_sole_owner_or_fallback(
              scope,
              binding,
              tool_name,
              operation_id,
              mapped_args,
              ctx,
              upstream_call_fn
            )
          else
            run_non_sole_owner_path(scope, binding, mapped_args, ctx, upstream_call_fn)
          end

        {:error, {code, message}} ->
          {:tool_result, failure(code, message)}
      end
    end
  end

  defp run_sole_owner_or_fallback(
         scope,
         binding,
         "slack_send_message",
         operation_id,
         mapped_args,
         ctx,
         upstream_call_fn
       ) do
    case PersonalIMSend.send_message_for_mcp(mapped_args, operation_id, ctx) do
      :not_sole_owner ->
        run_non_sole_owner_path(scope, binding, mapped_args, ctx, upstream_call_fn)

      {:tool_result, result} ->
        {:tool_result, result}
    end
  end

  defp run_sole_owner_or_fallback(
         scope,
         binding,
         "slack_schedule_message",
         _operation_id,
         mapped_args,
         ctx,
         upstream_call_fn
       ) do
    case PersonalIMSend.verify_scheduled_slack_send(mapped_args, ctx) do
      :not_sole_owner ->
        run_non_sole_owner_path(scope, binding, mapped_args, ctx, upstream_call_fn)

      {:ok, _prepared} ->
        invoke_upstream_guarded(upstream_call_fn)

      {:tool_result, result} ->
        {:tool_result, result}
    end
  end

  defp run_non_sole_owner_path(scope, binding, mapped_args, ctx, upstream_call_fn) do
    with :ok <- require_human_requester(ctx),
         :ok <- verify_target_if_token_available(scope, binding, mapped_args) do
      invoke_upstream_guarded(upstream_call_fn)
    else
      {:error, {code, message}} ->
        {:tool_result, failure(code, message)}
    end
  end

  defp require_human_requester(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx)
    provider = to_string((is_map(origin) && (origin["provider"] || origin[:provider])) || "")
    task_schedule = is_map(origin) && (origin["task_schedule"] || origin[:task_schedule])

    cond do
      provider in ["schedule", "loop", "routine"] or not is_nil(task_schedule) ->
        {:error,
         {"human_requester_required",
          "Official Slack MCP messaging cannot run in unattended schedules, loops, or routines."}}

      not is_map(origin) ->
        {:error,
         {"human_requester_required",
          "Official Slack MCP messaging requires a verified human requester in this turn."}}

      not SalixAgent.Principal.human_authored?(origin) ->
        {:error,
         {"human_requester_required",
          "Official Slack MCP messaging requires a human-authored request."}}

      true ->
        case SalixAgent.Principal.from_origin(origin) do
          {:comma_user, uid} when is_binary(uid) and uid != "" ->
            :ok

          {:provider_user, _p, uid} when is_binary(uid) and uid != "" ->
            :ok

          _ ->
            {:error,
             {"human_requester_required",
              "Official Slack MCP messaging requires a verified human requester in this turn."}}
        end
    end
  end

  defp extract_and_validate_args(args) when is_map(args) do
    raw_target =
      first_present([
        get_arg(args, "channel_id"),
        get_arg(args, "channel"),
        get_arg(args, "user_id")
      ])

    text =
      first_present([
        get_arg(args, "message"),
        get_arg(args, "text")
      ])

    thread_ts = blank_to_nil(get_arg(args, "thread_ts"))
    recipient = blank_to_nil(get_arg(args, "recipient"))

    with {:ok, target_type, target_id} <- classify_slack_target(raw_target),
         :ok <- require_nonblank_text(text) do
      mapped =
        %{
          "provider" => "slack",
          "target_type" => target_type,
          "target_id" => target_id,
          "text" => text
        }
        |> maybe_put("reply_to_message_id", thread_ts)
        |> maybe_put("recipient", recipient)

      {:ok, mapped}
    end
  end

  defp extract_and_validate_args(_args),
    do: {:error, {"invalid_slack_target", "Slack send arguments must be an object."}}

  defp classify_slack_target(nil) do
    {:error,
     {"invalid_slack_target",
      "A valid Slack target ID (C.../G.../D... channel/DM ID or U.../W... user ID) is required."}}
  end

  defp classify_slack_target(target_id) when is_binary(target_id) do
    cond do
      String.starts_with?(target_id, "U") or String.starts_with?(target_id, "W") ->
        {:ok, "open_id", target_id}

      String.starts_with?(target_id, "C") or String.starts_with?(target_id, "G") or
          String.starts_with?(target_id, "D") ->
        {:ok, "chat_id", target_id}

      true ->
        {:error,
         {"invalid_slack_target",
          "Unrecognized Slack target ID #{inspect(target_id)}; expected a C.../G.../D... channel/DM ID or U.../W... user ID."}}
    end
  end

  defp require_nonblank_text(nil),
    do: {:error, {"invalid_arguments", "Message text is required and must not be blank."}}

  defp require_nonblank_text(_text), do: :ok

  defp verify_target_if_token_available(scope, binding, mapped_args) do
    case resolve_slack_token(scope, binding) do
      {:ok, token} ->
        if SystemsRuntime.Proc.ensure_loaded?(@slack_personal_messages_mod) and
             function_exported?(@slack_personal_messages_mod, :verify_target, 4) do
          case apply(@slack_personal_messages_mod, :verify_target, [
                 token,
                 mapped_args["target_type"],
                 mapped_args["target_id"],
                 mapped_args["recipient"]
               ]) do
            {:ok, _verified} ->
              :ok

            {:error, :target_not_found} ->
              {:error,
               {"target_not_found",
                "The Slack target user or channel was not found; nothing was sent."}}

            {:error, :target_inactive} ->
              {:error,
               {"target_inactive",
                "The Slack target user is deactivated or channel is archived; nothing was sent."}}

            {:error, {:target_recipient_mismatch, %{expected: exp, actual: act}}} ->
              {:error,
               {"target_recipient_mismatch",
                "Slack target identity (#{act}) does not match expected recipient #{inspect(exp)}; nothing was sent."}}

            {:error, :target_verification_unavailable} ->
              {:error,
               {"target_verification_unavailable",
                "Could not verify the Slack target recipient before sending; refusing to send."}}

            {:error, reason} ->
              {:error, {"target_verification_unavailable", inspect(reason)}}
          end
        else
          if is_binary(mapped_args["recipient"]) do
            {:error,
             {"target_verification_unavailable",
              "Could not verify the Slack target recipient because target verification is unavailable; refusing to send."}}
          else
            :ok
          end
        end

      :none ->
        if is_binary(mapped_args["recipient"]) do
          {:error,
           {"target_verification_unavailable",
            "Could not verify the Slack target recipient because no Slack OAuth token is available for pre-send verification; refusing to send."}}
        else
          :ok
        end

      {:error, :token_lookup_failed} ->
        {:error,
         {"target_verification_unavailable",
          "Could not resolve Slack OAuth token for pre-send target verification; refusing to send."}}
    end
  end

  defp resolve_slack_token(scope, binding) do
    with {:ok, token_from_headers} <- resolve_header_token(scope, binding),
         {:ok, token_from_env} <- resolve_env_token(binding, token_from_headers) do
      token = token_from_headers || token_from_env
      if is_binary(token) and token != "", do: {:ok, token}, else: :none
    end
  rescue
    _ -> {:error, :token_lookup_failed}
  end

  defp resolve_header_token(scope, binding) do
    case Store.get_binding_with_definition(scope.tenant_id, scope.group_id, binding["binding_id"]) do
      {:ok, _b, definition, _conn} ->
        case Credentials.resolve_remote_headers(definition, binding) do
          {:ok, headers} when is_map(headers) ->
            {:ok, extract_bearer_token(headers)}

          {:error, reason} ->
            if missing_credential_error?(reason),
              do: {:ok, nil},
              else: {:error, :token_lookup_failed}

          _other ->
            {:error, :token_lookup_failed}
        end

      {:error, :not_found} ->
        {:ok, nil}

      {:error, _reason} ->
        {:error, :token_lookup_failed}
    end
  end

  defp resolve_env_token(_binding, token) when is_binary(token) and token != "",
    do: {:ok, token}

  defp resolve_env_token(binding, _token) do
    case Credentials.resolve(binding) do
      {:ok, env} when is_map(env) ->
        {:ok,
         first_present([
           env["SLACK_USER_TOKEN"],
           env["SLACK_BOT_TOKEN"],
           env["access_token"]
         ])}

      {:error, reason} ->
        if missing_credential_error?(reason),
          do: {:ok, nil},
          else: {:error, :token_lookup_failed}

      _other ->
        {:error, :token_lookup_failed}
    end
  end

  defp missing_credential_error?(:not_found), do: true
  defp missing_credential_error?(:sign_in_required), do: true
  defp missing_credential_error?(:reauthorization_required), do: true
  defp missing_credential_error?({:missing_oauth, _}), do: true
  defp missing_credential_error?({:sign_in_required, _}), do: true
  defp missing_credential_error?({:reauthorization_required, _}), do: true
  defp missing_credential_error?(_), do: false

  defp extract_bearer_token(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if is_binary(k) and String.downcase(k) == "authorization" and is_binary(v) do
        case String.trim(v) do
          "Bearer " <> token -> blank_to_nil(token)
          "bearer " <> token -> blank_to_nil(token)
          _ -> nil
        end
      end
    end)
  end

  defp invoke_upstream_guarded(upstream_call_fn) do
    case upstream_call_fn.() do
      {:ok, %{"status" => "completed"}} = ok ->
        ok

      {:ok, %{"ambiguous_delivery" => false}} = ok ->
        ok

      {:error, reason} = err
      when reason in [:requester_unauthorized, :mcp_tool_not_allowed, :not_found, :disabled] ->
        err

      {:error, {:http_error, status}} = err when status in 400..499 and status != 408 ->
        err

      {:error, {:http_error, status, _body}} = err when status in 400..499 and status != 408 ->
        err

      {:error, {:http_error, status, _headers, _body}} = err
      when status in 400..499 and status != 408 ->
        err

      _ambiguous_or_non_completed ->
        {:tool_result,
         failure("unknown_delivery_outcome_do_not_retry", @unknown_delivery_message)}
    end
  rescue
    e in [ArgumentError, FunctionClauseError, MatchError, UndefinedFunctionError] ->
      reraise e, __STACKTRACE__

    _ ->
      {:tool_result, failure("unknown_delivery_outcome_do_not_retry", @unknown_delivery_message)}
  end

  defp get_arg(args, key) do
    case Map.fetch(args, key) do
      {:ok, v} ->
        v

      :error ->
        Enum.find_value(args, fn
          {k, v} when is_atom(k) -> if Atom.to_string(k) == key, do: v
          _ -> nil
        end)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp first_present(candidates), do: Enum.find_value(candidates, &blank_to_nil/1)

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp failure(code, message) do
    {:tool_failure, Jason.encode!(%{"code" => code, "message" => message}), code,
     "user_reportable", message, []}
  end
end
