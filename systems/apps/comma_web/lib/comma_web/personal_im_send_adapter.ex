defmodule CommaWeb.PersonalIMSendAdapter do
  @moduledoc """
  `SalixAgent.PersonalIMSendPort` implementation wired by `CommaWeb.Application`.

  Bridges `salix_agent` to `Comma.PersonalIM`, `Comma.Workspaces`,
  `Salix.Bindings.IMUserAccounts`, and `SalixIM.Provider.LarkSuite.Messages`
  while keeping `salix_agent` free of compile-time dependencies on `comma_*`
  and `salix_im`.
  """

  @behaviour SalixAgent.PersonalIMSendPort

  require Logger

  alias Comma.Data.Workspace
  alias Comma.{PersonalIM, Repo, Workspaces}
  alias Salix.Bindings.IMUserAccounts
  alias Salix.Control.{Groups, OAuthBindings}
  alias SalixIM.Conversations
  alias SalixIM.Provider.LarkSuite.{Messages, Region, TargetVerification}
  alias SalixIM.Provider.Slack.PersonalMessages, as: SlackPersonalMessages
  alias SalixStore.OAuth.EgressPolicy
  alias SalixStore.OAuth.LarkSuite.ScopeCatalog

  @providers ~w(feishu lark slack)
  @target_types ~w(chat_id open_id)

  @impl true
  def sole_owner_principal(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    with {:ok, owner_user_id} when is_binary(owner_user_id) and owner_user_id != "" <-
           Workspaces.sole_owner_user_id(group_id),
         %Workspace{salix_tenant_id: ^tenant_id} <-
           Repo.get_by(Workspace, salix_group_id: group_id) do
      {:ok, "comma_user|" <> owner_user_id}
    else
      _ -> :none
    end
  end

  def sole_owner_principal(_tenant_id, _group_id), do: :none

  @impl true
  def sole_owner_workspace?(tenant_id, group_id),
    do: match?({:ok, _}, sole_owner_principal(tenant_id, group_id))

  @impl true
  def workspace_policy_mode(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    with :ok <- reject_privacy_group(group_id),
         {:ok, owner_user_id} when is_binary(owner_user_id) and owner_user_id != "" <-
           Workspaces.sole_owner_user_id(group_id),
         %Workspace{salix_tenant_id: ^tenant_id} = workspace <-
           Repo.get_by(Workspace, salix_group_id: group_id) do
      if active_personal_workspace?(workspace) do
        :personal
      else
        :team
      end
    else
      _ -> :not_sole_owner
    end
  rescue
    _ -> :not_sole_owner
  end

  def workspace_policy_mode(_tenant_id, _group_id), do: :not_sole_owner

  @impl true
  def personal_provider_user_owner?(group_id, connect_id, subject_id, owner_user_id)
      when is_binary(group_id) and group_id != "" and is_binary(connect_id) and
             connect_id != "" and is_binary(subject_id) and subject_id != "" and
             is_binary(owner_user_id) and owner_user_id != "" do
    with :ok <- reject_privacy_group(group_id),
         {:ok, ^owner_user_id} <- Workspaces.sole_owner_user_id(group_id),
         %Workspace{} = workspace <- Repo.get_by(Workspace, salix_group_id: group_id),
         true <- active_personal_workspace?(workspace) do
      product_owner_match?(group_id, connect_id, subject_id, owner_user_id) or
        connect_owner_match?(group_id, connect_id, subject_id, owner_user_id)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def personal_provider_user_owner?(_group_id, _connect_id, _subject_id, _owner_user_id),
    do: false

  defp product_owner_match?(group_id, connect_id, subject_id, owner_user_id) do
    CommaWeb.ProactiveDelivery.principal_owner(group_id, connect_id, subject_id) ==
      {:ok, owner_user_id}
  end

  defp connect_owner_match?(group_id, connect_id, subject_id, owner_user_id) do
    case SalixIM.ProviderConnects.get_active_connect_by_id(group_id, connect_id) do
      {:ok, connect} ->
        Comma.ProviderUserLinks.resolve(connect_id, subject_id) == {:ok, owner_user_id} or
          (connect["provider"] in ["feishu", "lark"] and connect["owner_only"] == true and
             blank_to_nil(connect["owner_open_id"]) == subject_id) or
          (connect["provider"] == "slack" and
             blank_to_nil(connect["owner_user_id"]) == subject_id)

      _ ->
        false
    end
  end

  @impl true
  def personal_task_allowed?(tenant_id, group_id, conversation_id, owner_principal)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(conversation_id) and conversation_id != "" and
             is_binary(owner_principal) and owner_principal != "" do
    with :personal <- workspace_policy_mode(tenant_id, group_id),
         {:ok, user_id} <- parse_comma_user_principal(owner_principal),
         {:ok, ^owner_principal} <- sole_owner_principal(tenant_id, group_id),
         {:ok, %{"kind" => "agent_task"} = task} <-
           Conversations.get_group_conversation_record(group_id, conversation_id) do
      source_refs = if is_map(task["source_refs"]), do: task["source_refs"], else: %{}
      requester = source_refs["ifc_requester"]

      requester_allowed? =
        case SalixAgent.Principal.decode(requester) do
          {:ok, {:comma_user, ^user_id}} ->
            true

          {:ok, {:provider_user, connect_id, subject_id}} ->
            SalixAgent.Principal.direct_dm_origin?(source_refs) and
              personal_provider_user_owner?(group_id, connect_id, subject_id, user_id)

          _ ->
            false
        end

      requester_allowed? and not restricted_task?(task, source_refs)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def personal_task_allowed?(_tenant_id, _group_id, _conversation_id, _owner_principal),
    do: false

  @impl true
  def owner_agent_task?(tenant_id, group_id, conversation_id, owner_principal)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" and
             is_binary(conversation_id) and conversation_id != "" and
             is_binary(owner_principal) and owner_principal != "" do
    with {:ok, _user_id} <- parse_comma_user_principal(owner_principal),
         {:ok, ^owner_principal} <- sole_owner_principal(tenant_id, group_id),
         {:ok, %{"kind" => "agent_task"} = task} <-
           Conversations.get_group_conversation_record(group_id, conversation_id) do
      source_refs = if is_map(task["source_refs"]), do: task["source_refs"], else: %{}

      source_refs["ifc_requester"] == owner_principal and not restricted_task?(task, source_refs)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def owner_agent_task?(_tenant_id, _group_id, _conversation_id, _owner_principal), do: false

  defp restricted_task?(task, source_refs) do
    Conversations.collaboration_task?(task) or
      Conversations.privacy_task?(task) or
      Conversations.cross_swarm_ask_task?(task) or
      Conversations.cxo_dreaming_task?(task) or
      Conversations.group_triage_task?(task) or
      Conversations.task_request_task?(task) or
      not is_nil(source_refs["triage_investigation"]) or
      not is_nil(source_refs["meeting_preparation"]) or
      not is_nil(source_refs["task_request_id"])
  end

  @impl true
  def disclosed?(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    with :ok <- reject_privacy_group(group_id),
         {:ok, owner_user_id} <- Workspaces.sole_owner_user_id(group_id),
         {:ok, workspace} <- require_sole_owner_workspace(tenant_id, group_id, owner_user_id),
         {:ok, org_policy} <- PersonalIM.fetch_org_policy(workspace.kind, workspace.org_id),
         :ok <- require_im_speak_enabled(workspace, org_policy) do
      actor_principal = "comma_user|" <> owner_user_id

      Enum.any?(@providers, fn provider ->
        match?(
          {:ok, _conn, _binding},
          require_verified_member_account(
            group_id,
            workspace,
            actor_principal,
            owner_user_id,
            provider,
            org_policy
          )
        )
      end)
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def disclosed?(_tenant_id, _group_id), do: false

  @impl true
  def prepare_send(tenant_id, group_id, actor_principal, params)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(actor_principal) and
             is_map(params) do
    with {:ok, user_id} <- parse_comma_user_principal(actor_principal),
         :ok <- reject_privacy_group(group_id),
         {:ok, workspace} <- require_sole_owner_workspace(tenant_id, group_id, user_id),
         {:ok, provider} <- require_provider(params["provider"]),
         {:ok, target_type} <- require_target_type(params["target_type"]),
         {:ok, target_id} <- require_nonblank(params["target_id"], "target_id"),
         {:ok, text} <- require_nonblank(params["text"], "text"),
         {:ok, org_policy} <- PersonalIM.fetch_org_policy(workspace.kind, workspace.org_id),
         :ok <- require_im_speak_enabled(workspace, org_policy),
         {:ok, connection, binding} <-
           require_verified_member_account(
             group_id,
             workspace,
             actor_principal,
             user_id,
             provider,
             org_policy
           ),
         :ok <- require_im_speak_scopes(provider, connection),
         {:ok, settings} <- PersonalIM.get_settings_strict(workspace) do
      reply_to = blank_to_nil(params["reply_to_message_id"])
      reply_in_thread? = params["reply_in_thread"] == true
      recipient = blank_to_nil(params["recipient"])
      binding_alias = binding["alias"]

      with {:ok, _resolved_reply_to} <-
             verify_reply_target(
               reply_to,
               target_type,
               target_id,
               provider,
               group_id,
               workspace.salix_router_agent_id,
               user_id,
               binding_alias
             ),
           {:ok, %{label: target_label, verified: target_label_verified?}} <-
             verify_target(
               target_type,
               target_id,
               provider,
               recipient,
               group_id,
               workspace.salix_router_agent_id,
               user_id,
               binding_alias
             ) do
        sender_open_id =
          blank_to_nil(connection["provider_account_id"]) ||
            blank_to_nil(binding["provider_account_id"])

        sender_name =
          blank_to_nil(connection["provider_account_name"]) ||
            blank_to_nil(binding["provider_account_name"])

        personal_workspace? = active_personal_workspace?(workspace)

        attribution_applied? =
          if personal_workspace?,
            do: false,
            else: settings["effective_attribution_suffix"] == true

        attribution_text =
          if attribution_applied?,
            do: PersonalIM.attribution_text(settings["attribution_locale"]),
            else: nil

        digest =
          PersonalIM.content_sha256(%{
            "provider" => provider,
            "sender_open_id" => sender_open_id,
            "target_type" => target_type,
            "target_id" => target_id,
            "reply_to_message_id" => reply_to,
            "reply_in_thread" => reply_in_thread?,
            "text" => text,
            "attribution_applied" => attribution_applied?,
            "attribution_text" => attribution_text
          })

        allowlisted? =
          if personal_workspace?,
            do: true,
            else: PersonalIM.trusted_target?(workspace, provider, target_type, target_id)

        {:ok,
         %{
           "provider" => provider,
           "owner_principal" => actor_principal,
           "sender_open_id" => sender_open_id,
           "sender_name" => sender_name,
           "target_type" => target_type,
           "target_id" => target_id,
           "target_label" => target_label,
           "target_label_verified" => target_label_verified?,
           "recipient" => recipient,
           "reply_to_message_id" => reply_to,
           "reply_in_thread" => reply_in_thread?,
           "text" => text,
           "content_sha256" => digest,
           "attribution_applied" => attribution_applied?,
           "attribution_text" => attribution_text,
           "allowlisted" => allowlisted?,
           "workspace_id" => workspace.id,
           "workspace_kind" => workspace.kind,
           "workspace_binding_version" => workspace.binding_version,
           "org_id" => workspace.org_id
         }}
      end
    end
  end

  def prepare_send(_tenant_id, _group_id, _actor_principal, _params),
    do: {:error, :invalid_send_params}

  @impl true
  def execute_send(tenant_id, group_id, actor_principal, send_spec)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(actor_principal) and
             is_map(send_spec) do
    with {:ok, user_id} <- parse_comma_user_principal(actor_principal),
         :ok <- reject_privacy_group(group_id),
         {:ok, workspace} <- require_sole_owner_workspace_record(tenant_id, group_id, user_id),
         {:ok, provider} <- require_provider(send_spec["provider"]),
         {:ok, target_type} <- require_target_type(send_spec["target_type"]),
         {:ok, target_id} <- require_nonblank(send_spec["target_id"], "target_id"),
         {:ok, text} <- require_nonblank(send_spec["text"], "text"),
         :ok <- verify_content_sha256(send_spec) do
      reply_to = blank_to_nil(send_spec["reply_to_message_id"])

      result =
        with :ok <- require_workspace_active(workspace),
             :ok <- verify_workspace_binding_version(workspace, send_spec),
             {:ok, org_policy} <- PersonalIM.fetch_org_policy(workspace.kind, workspace.org_id),
             :ok <- require_im_speak_enabled(workspace, org_policy),
             {:ok, connection, binding} <-
               require_verified_member_account(
                 group_id,
                 workspace,
                 actor_principal,
                 user_id,
                 provider,
                 org_policy
               ),
             :ok <- require_im_speak_scopes(provider, connection),
             :ok <- verify_sender_unchanged(connection, binding, send_spec["sender_open_id"]),
             {:ok, token} <-
               resolve_user_token(
                 provider,
                 group_id,
                 workspace.salix_router_agent_id,
                 user_id,
                 binding["alias"]
               ),
             {:ok, _verified_target} <-
               maybe_reverify_target_on_card(
                 send_spec["approval_mode"],
                 provider,
                 target_type,
                 target_id,
                 blank_to_nil(send_spec["recipient"]),
                 token
               ),
             {:ok, resolved_reply_to} <-
               verify_reply_target_with_token(provider, reply_to, target_type, target_id, token),
             {:ok, sent} <-
               dispatch_send_as_user(provider, token, %{
                 "target_type" => target_type,
                 "target_id" => target_id,
                 "reply_to_message_id" => resolved_reply_to,
                 "reply_in_thread" => send_spec["reply_in_thread"] == true,
                 "text" => text,
                 "attribution_applied" => send_spec["attribution_applied"] == true,
                 "attribution_text" => send_spec["attribution_text"],
                 "idempotency_key" => send_spec["idempotency_key"]
               }) do
          {:ok, sent}
        end

      case result do
        {:ok, sent} ->
          record_audit_logged(tenant_id, workspace, group_id, user_id, send_spec, %{
            status: "sent",
            provider_message_id: blank_to_nil(sent["message_id"]),
            error_code: nil
          })

          {:ok, sent}

        {:error, reason} ->
          record_audit_logged(tenant_id, workspace, group_id, user_id, send_spec, %{
            status: "failed",
            provider_message_id: nil,
            error_code: error_code(reason)
          })

          {:error, reason}
      end
    end
  end

  def execute_send(_tenant_id, _group_id, _actor_principal, _send_spec),
    do: {:error, :invalid_send_params}

  @impl true
  def record_declined(tenant_id, group_id, actor_principal, send_spec)
      when is_binary(tenant_id) and is_binary(group_id) and is_binary(actor_principal) and
             is_map(send_spec) do
    with {:ok, user_id} <- parse_comma_user_principal(actor_principal),
         %Workspace{} = workspace <- Repo.get_by(Workspace, salix_group_id: group_id) do
      case record_audit_logged(tenant_id, workspace, group_id, user_id, send_spec, %{
             approval_mode: "card",
             status: "declined",
             provider_message_id: nil,
             error_code: nil
           }) do
        {:ok, _row} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      nil -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  def record_declined(_tenant_id, _group_id, _actor_principal, _send_spec),
    do: {:error, :invalid_send_params}

  defp parse_comma_user_principal("comma_user|" <> user_id) when byte_size(user_id) > 0,
    do: {:ok, user_id}

  defp parse_comma_user_principal(_other), do: {:error, :not_sole_owner}

  defp reject_privacy_group(group_id) do
    case Groups.get(group_id) do
      {:ok, %{"project_kind" => "privacy"}} -> {:error, :privacy_group_forbidden}
      _ -> :ok
    end
  end

  defp require_sole_owner_workspace(tenant_id, group_id, user_id) do
    with {:ok, workspace} <- require_sole_owner_workspace_record(tenant_id, group_id, user_id),
         :ok <- require_workspace_active(workspace) do
      {:ok, workspace}
    end
  end

  defp require_sole_owner_workspace_record(tenant_id, group_id, user_id) do
    with {:ok, ^user_id} <- Workspaces.sole_owner_user_id(group_id),
         %Workspace{salix_tenant_id: ^tenant_id} = workspace <-
           Repo.get_by(Workspace, salix_group_id: group_id) do
      {:ok, workspace}
    else
      _ -> {:error, :not_sole_owner}
    end
  end

  defp active_personal_workspace?(%Workspace{status: "active", kind: kind})
       when kind in ["standard", "guest"],
       do: true

  defp active_personal_workspace?(_workspace), do: false

  defp require_workspace_active(%Workspace{status: "active"}), do: :ok
  defp require_workspace_active(%Workspace{}), do: {:error, :workspace_inactive}

  defp verify_workspace_binding_version(%Workspace{kind: "team"} = workspace, send_spec) do
    case send_spec["workspace_binding_version"] do
      expected when is_integer(expected) ->
        if workspace.binding_version == expected,
          do: :ok,
          else: {:error, :workspace_binding_changed}

      _ ->
        :ok
    end
  end

  defp verify_workspace_binding_version(_workspace, _send_spec), do: :ok

  defp require_verified_member_account(
         group_id,
         workspace,
         actor_principal,
         user_id,
         "slack",
         _org_policy
       ) do
    bindings =
      group_id
      |> OAuthBindings.list()
      |> Enum.filter(fn b ->
        b["provider"] == "slack" and b["enabled"] != false and
          b["alias"] in ["slack-member", "slack"] and
          blank_to_nil(b["owner"]) in [nil, actor_principal]
      end)

    candidates =
      Enum.filter(bindings, &(&1["alias"] == "slack-member")) ++
        Enum.filter(bindings, &(&1["alias"] == "slack"))

    Enum.find_value(candidates, {:error, :member_account_not_connected}, fn binding ->
      with %{"connection_id" => conn_id} when is_binary(conn_id) and conn_id != "" <- binding,
           {:ok, connection} <- SalixStore.OAuth.get(conn_id),
           true <- connection["tenant"] == workspace.salix_tenant_id,
           true <- connection["provider"] == "slack",
           true <- slack_connection_owned_by?(connection, actor_principal, user_id, workspace.id) do
        if connection["status"] not in [nil, "active"] do
          {:error, :account_reauthorization_required}
        else
          {:ok, connection, binding}
        end
      else
        _ -> nil
      end
    end)
  end

  defp require_verified_member_account(
         group_id,
         workspace,
         actor_principal,
         user_id,
         provider,
         org_policy
       ) do
    alias_name = "#{provider}-member"

    binding =
      group_id
      |> OAuthBindings.list()
      |> Enum.find(fn b ->
        b["provider"] == provider and b["alias"] == alias_name and b["enabled"] != false and
          b["owner"] == actor_principal
      end)

    with %{"connection_id" => conn_id} when is_binary(conn_id) and conn_id != "" <- binding,
         {:ok, connection} <- SalixStore.OAuth.get(conn_id),
         %{"user_id" => ^user_id, "workspace_id" => wid} when wid == workspace.id <-
           connection["comma_member"] do
      cond do
        connection["status"] not in [nil, "active"] ->
          {:error, :account_reauthorization_required}

        workspace.kind == "team" and org_policy.require_directory_email_match == true and
            connection["verification_method"] != "device_directory_email" ->
          {:error, :directory_email_verification_required}

        true ->
          {:ok, connection, binding}
      end
    else
      _ -> {:error, :member_account_not_connected}
    end
  end

  defp slack_connection_owned_by?(connection, actor_principal, user_id, workspace_id) do
    owner = blank_to_nil(connection["owner"])

    if not is_nil(owner) and owner != actor_principal do
      false
    else
      case connection["comma_member"] do
        %{"user_id" => uid, "workspace_id" => wid} ->
          uid == user_id and wid == workspace_id

        nil ->
          owner == actor_principal

        _other ->
          false
      end
    end
  end

  defp require_im_speak_enabled(%Workspace{kind: "team"}, %{
         disabled_personal_im_capabilities: disabled
       })
       when is_list(disabled) do
    if "im_speak" in disabled,
      do: {:error, :capability_disabled_by_org_policy},
      else: :ok
  end

  defp require_im_speak_enabled(_workspace, _org_policy), do: :ok

  defp require_im_speak_scopes("slack", connection) do
    if "chat:write" in EgressPolicy.normalized_scopes(connection),
      do: :ok,
      else: {:error, {:missing_scope, "slack", ["chat:write"]}}
  end

  defp require_im_speak_scopes(provider, connection) do
    {:ok, required} = ScopeCatalog.capability_scopes("im_speak")
    granted = List.wrap(connection["scopes"])
    missing = required -- granted

    if missing == [],
      do: :ok,
      else: {:error, {:missing_scope, provider, missing}}
  end

  defp verify_sender_unchanged(_connection, _binding, nil), do: :ok
  defp verify_sender_unchanged(_connection, _binding, ""), do: :ok

  defp verify_sender_unchanged(connection, binding, expected_open_id)
       when is_binary(expected_open_id) do
    actual =
      blank_to_nil(connection["provider_account_id"]) ||
        blank_to_nil(binding["provider_account_id"])

    if actual == expected_open_id,
      do: :ok,
      else: {:error, :sender_account_changed}
  end

  defp resolve_user_token(provider, group_id, agent_id, user_id, alias_name) do
    env_var =
      if provider == "slack",
        do: "SLACK_USER_TOKEN",
        else: "#{String.upcase(provider)}_USER_ACCESS_TOKEN"

    acting = %{
      "group_id" => group_id,
      "personal_im" => true,
      "trusted_origin" => %{
        "principal_ref" => %{"kind" => "comma_user", "subject_id" => user_id}
      }
    }

    IMUserAccounts.access_token(provider, env_var, agent_id, alias_name, acting)
  end

  defp dispatch_send_as_user("slack", token, payload),
    do: SlackPersonalMessages.send_as_user(token, payload)

  defp dispatch_send_as_user(provider, token, payload),
    do: Messages.send_as_user(%{"user_access_token" => token}, payload, region_for(provider))

  defp verify_reply_target(
         nil,
         _target_type,
         _target_id,
         _provider,
         _group,
         _agent,
         _uid,
         _alias
       ),
       do: {:ok, nil}

  defp verify_reply_target(
         _reply_to,
         target_type,
         _target_id,
         _provider,
         _group,
         _agent,
         _uid,
         _alias
       )
       when target_type != "chat_id",
       do: {:error, :reply_requires_chat_id}

  defp verify_reply_target(
         reply_to,
         target_type,
         target_id,
         provider,
         group_id,
         agent_id,
         uid,
         alias_name
       ) do
    case resolve_user_token(provider, group_id, agent_id, uid, alias_name) do
      {:ok, token} ->
        verify_reply_target_with_token(provider, reply_to, target_type, target_id, token)

      {:error, _} ->
        {:error, :reply_message_not_found}
    end
  end

  defp verify_reply_target_with_token(_provider, nil, _target_type, _target_id, _token),
    do: {:ok, nil}

  defp verify_reply_target_with_token(_provider, _reply_to, target_type, _target_id, _token)
       when target_type != "chat_id",
       do: {:error, :reply_requires_chat_id}

  defp verify_reply_target_with_token("slack", reply_to, "chat_id", target_id, token) do
    SlackPersonalMessages.verify_reply_message(token, target_id, reply_to)
  end

  defp verify_reply_target_with_token(provider, reply_to, "chat_id", target_id, token) do
    connect = %{
      "user_access_token" => token,
      "member_only" => true,
      "status" => "connected"
    }

    case Messages.message_address(connect, reply_to, region_for(provider)) do
      {:ok, %{"chat_id" => ^target_id}} ->
        {:ok, reply_to}

      {:ok, %{"chat_id" => actual_chat_id}} when is_binary(actual_chat_id) ->
        {:error, :reply_target_mismatch}

      _other ->
        {:error, :reply_message_not_found}
    end
  end

  defp verify_target(
         target_type,
         target_id,
         provider,
         recipient,
         group_id,
         agent_id,
         user_id,
         alias_name
       ) do
    case resolve_user_token(provider, group_id, agent_id, user_id, alias_name) do
      {:ok, token} ->
        verify_target_with_token(provider, target_type, target_id, recipient, token)

      {:error, _} ->
        if is_binary(recipient),
          do: {:error, :target_verification_unavailable},
          else: {:ok, %{label: nil, verified: false}}
    end
  rescue
    _ ->
      if is_binary(recipient),
        do: {:error, :target_verification_unavailable},
        else: {:ok, %{label: nil, verified: false}}
  end

  defp maybe_reverify_target_on_card("card", provider, target_type, target_id, recipient, token) do
    verify_target_with_token(provider, target_type, target_id, recipient, token)
  end

  defp maybe_reverify_target_on_card(_mode, _provider, _type, _id, _recipient, _token),
    do: {:ok, %{label: nil, verified: false}}

  defp verify_target_with_token("slack", target_type, target_id, recipient, token) do
    SlackPersonalMessages.verify_target(token, target_type, target_id, recipient)
  end

  defp verify_target_with_token(provider, target_type, target_id, recipient, token) do
    connect = %{"user_access_token" => token, "member_only" => true}

    TargetVerification.verify_target(
      connect,
      target_type,
      target_id,
      recipient,
      region_for(provider)
    )
  end

  defp verify_content_sha256(send_spec) do
    expected = send_spec["content_sha256"]

    if is_binary(expected) and expected != "" and
         PersonalIM.content_sha256(send_spec) == expected do
      :ok
    else
      {:error, :content_digest_mismatch}
    end
  end

  defp record_audit_logged(tenant_id, workspace, group_id, user_id, send_spec, outcome) do
    approval_mode =
      Map.get(outcome, :approval_mode) ||
        case send_spec["approval_mode"] do
          mode when mode in ["card", "allowlist", "direct"] -> mode
          _ -> "card"
        end

    result =
      PersonalIM.record_send_audit(%{
        tenant_id: tenant_id,
        workspace_id: workspace.id,
        group_id: group_id,
        org_id: workspace.org_id,
        actor_user_id: user_id,
        sender_open_id: blank_to_nil(send_spec["sender_open_id"]),
        provider: send_spec["provider"],
        target_type: send_spec["target_type"],
        target_id: send_spec["target_id"],
        reply_to_message_id: blank_to_nil(send_spec["reply_to_message_id"]),
        content_sha256: send_spec["content_sha256"] || PersonalIM.content_sha256(send_spec),
        attribution_applied: send_spec["attribution_applied"] == true,
        approval_mode: approval_mode,
        request_id: blank_to_nil(send_spec["request_id"]),
        status: outcome.status,
        provider_message_id: outcome.provider_message_id,
        error_code: outcome.error_code
      })

    case result do
      {:ok, row} ->
        {:ok, row}

      {:error, reason} ->
        Logger.error(
          "personal_im_send_audit insert failed status=#{outcome.status} provider=#{send_spec["provider"]}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp region_for("feishu"), do: Region.feishu()
  defp region_for("lark"), do: Region.lark()

  defp require_provider(provider) when provider in @providers, do: {:ok, provider}
  defp require_provider(_), do: {:error, :invalid_provider}

  defp require_target_type(type) when type in @target_types, do: {:ok, type}
  defp require_target_type(_), do: {:error, :invalid_target_type}

  defp require_nonblank(val, field) when is_binary(val) do
    if String.trim(val) == "", do: {:error, {:missing_field, field}}, else: {:ok, val}
  end

  defp require_nonblank(_val, field), do: {:error, {:missing_field, field}}

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp error_code(:delivery_outcome_unknown), do: "unknown_delivery_outcome_do_not_retry"
  defp error_code({:target_recipient_mismatch, _details}), do: "target_recipient_mismatch"
  defp error_code(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp error_code(reason) when is_binary(reason) do
    cond do
      String.contains?(reason, "99991679") -> "missing_user_scope_99991679"
      String.contains?(reason, "99991672") -> "missing_app_scope_99991672"
      true -> String.slice(reason, 0, 120)
    end
  end

  defp error_code(reason), do: reason |> inspect() |> String.slice(0, 120)
end
