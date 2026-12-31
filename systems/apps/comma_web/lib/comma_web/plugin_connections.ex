defmodule CommaWeb.PluginConnections do
  @moduledoc false

  import Ecto.Query
  require Logger

  alias Comma.{PluginInstallAttempts, PluginInstallations, Plugins, Repo, Workspaces}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Salix.Control.OAuthApps
  alias Salix.Control.OAuthBindings
  alias Salix.Control.PluginSetup
  alias Salix.Control.Plugins, as: SalixPlugins
  alias SalixAgent.PluginStore
  alias SalixStore.OAuth.LarkSuite.{OrgPolicy, ScopeCatalog}

  @legacy_connection_kinds ~w(managed_oauth native_mcp_oauth)
  @member_toolkits ~w(slack gmail googlecalendar googledrive outlook)
  @colab_plugin_id "google-colab"
  @asc_plugin_id "app-store-connect"

  # Installation and personal use are separate facts. This owner-only status
  # projects current connection metadata and the exact Comma member receipt.
  def personal_sources(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- maybe_reconcile_plugin(user, session, workspace, plugin_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         {:ok, accounts} <- personal_accounts(workspace, definition) do
      bindings = Comma.MemberSourceConsents.bindings(workspace_id, user["id"])
      subjects = Comma.MemberSourceConsents.subjects(workspace_id, user["id"])

      resolved =
        [definition]
        |> PluginSetup.resolve_statuses(
          workspace["salix_tenant_id"],
          workspace["default_group_id"]
        )
        |> List.first()
        |> get_in(["setup_status", "connections"])
        |> List.wrap()
        |> Map.new(&{&1["id"], &1["state"]})

      mcps = get_in(definition, ["setup", "mcps"]) || []
      required_connections = get_in(definition, ["setup", "required_connections"])

      sources =
        definition
        |> get_in(["setup", "connections"])
        |> List.wrap()
        |> Enum.flat_map(
          &personal_source(
            &1,
            workspace,
            user["id"],
            accounts,
            bindings,
            subjects,
            resolved,
            mcps,
            required_connections
          )
        )

      {:ok, %{"pluginId" => plugin_id, "sources" => sources}}
    end
  end

  @doc "Active Composio accounts of one member toolkit in the Workspace's default group."
  def active_member_accounts(workspace, toolkit) when toolkit in @member_toolkits do
    case Salix.Composio.list_all_group_connected_accounts(
           workspace["salix_tenant_id"],
           workspace["default_group_id"]
         ) do
      {:ok, accounts} ->
        {:ok,
         Enum.filter(accounts, fn account ->
           account["user_id"] == workspace["default_group_id"] and
             account_toolkit(account) == toolkit and active_account?(account)
         end)}

      {:error, _} ->
        {:error, :plugins_unavailable}
    end
  end

  def active_member_accounts(_workspace, _toolkit), do: {:error, :member_source_unsupported}

  defp personal_accounts(workspace, definition) do
    if Enum.any?(get_in(definition, ["setup", "connections"]) || [], &(&1["kind"] == "composio")) do
      case Salix.Composio.list_all_group_connected_accounts(
             workspace["salix_tenant_id"],
             workspace["default_group_id"]
           ) do
        {:ok, accounts} ->
          {:ok, Enum.filter(accounts, &(&1["user_id"] == workspace["default_group_id"]))}

        {:error, _} ->
          {:error, :plugins_unavailable}
      end
    else
      {:ok, []}
    end
  end

  defp personal_source(
         %{"kind" => "composio", "toolkit" => toolkit} = connection,
         workspace,
         user_id,
         accounts,
         bindings,
         subjects,
         _resolved,
         _mcps,
         _required_connections
       )
       when toolkit in @member_toolkits do
    candidates =
      accounts
      |> Enum.filter(&(account_toolkit(&1) == toolkit and active_account?(&1)))
      |> Enum.map(&%{"id" => &1["id"]})
      |> Enum.filter(&(is_binary(&1["id"]) and byte_size(&1["id"]) in 1..256))

    active_candidate_ids = MapSet.new(candidates, & &1["id"])
    excluded = Comma.Recommendations.excluded_composio_accounts(workspace["id"], user_id)

    # Every consented account is read; the source is ready while one of them
    # is still active. A sole owner's active accounts (except explicitly
    # excluded ones kept alive for a Loop) are all adopted. In a shared
    # Workspace, unconsented active accounts stay available to confirm/add.
    selected = bindings[toolkit] || []
    active = Enum.filter(selected, &MapSet.member?(active_candidate_ids, &1))
    adopted? = CommaWeb.MemberSourceAdoption.adopts?(workspace, user_id, toolkit)

    unadopted_active =
      if adopted? do
        candidates
        |> Enum.map(& &1["id"])
        |> Enum.reject(&(&1 in selected or MapSet.member?(excluded, &1)))
      else
        []
      end

    choices =
      if adopted? do
        Enum.filter(candidates, &MapSet.member?(excluded, &1["id"]))
      else
        Enum.reject(candidates, &(&1["id"] in selected))
      end

    projected_ids = Enum.uniq(selected ++ unadopted_active)

    projected_accounts =
      Enum.map(projected_ids, fn id ->
        %{
          "id" => id,
          "label" => Comma.MemberSourceConsents.label(subjects[id]),
          "state" =>
            if(MapSet.member?(active_candidate_ids, id),
              do: "ready",
              else: "needs_reauthorization"
            )
        }
      end)

    account_labels =
      active
      |> Enum.map(&Comma.MemberSourceConsents.label(subjects[&1]))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    state =
      cond do
        active != [] -> "ready"
        adopted? and unadopted_active != [] -> "ready"
        choices != [] -> "needs_confirmation"
        selected != [] -> "needs_reauthorization"
        true -> "needs_authorization"
      end

    [
      %{
        "connectionId" => connection["id"],
        "toolkit" => toolkit,
        "kind" => "composio",
        "state" => state,
        "selectedAccountId" => List.first(active) || List.first(selected),
        "selectedAccountIds" => selected,
        "accountLabels" => account_labels,
        "accounts" => projected_accounts,
        "candidates" => choices
      }
    ]
  end

  defp personal_source(
         %{"kind" => "managed_oauth", "provider" => provider} = connection,
         workspace,
         user_id,
         _accounts,
         _bindings,
         _subjects,
         resolved,
         _mcps,
         _required_connections
       )
       when provider in ~w(github linear notion slack) do
    binding =
      workspace["default_group_id"]
      |> OAuthBindings.list()
      |> Enum.find(&(&1["provider"] == provider and &1["alias"] == provider))

    source = %{
      "kind" => "managed_oauth",
      "appId" => provider,
      "connectionId" => binding && binding["binding_id"]
    }

    state =
      cond do
        is_nil(binding) ->
          "needs_authorization"

        # The member's grant exists but lacks a scope this plugin now requires,
        # or the provider revoked it. Only a reconnect can widen or renew it.
        # Checked before identity, which rejects any grant that is not active.
        resolved[connection["id"]] in ~w(missing_scopes reauthorization_required) ->
          "needs_reauthorization"

        not match?(
          {:ok, _},
          CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source)
        ) ->
          "needs_authorization"

        true ->
          "ready"
      end

    [
      %{
        "connectionId" => connection["id"],
        "toolkit" => provider,
        "kind" => "managed_oauth",
        "state" => state,
        "candidates" => []
      }
    ]
  end

  defp personal_source(
         %{"kind" => "native_mcp_oauth", "id" => id},
         _workspace,
         _user_id,
         _accounts,
         _bindings,
         _subjects,
         resolved,
         mcps,
         required_connections
       ) do
    if optional_unused_native_mcp?(id, resolved, mcps, required_connections) do
      []
    else
      state = if resolved[id] == "connected", do: "ready", else: "needs_authorization"

      [
        %{
          "connectionId" => id,
          "toolkit" => id,
          "kind" => "native_mcp_oauth",
          "state" => state,
          "candidates" => [],
          # An MCP grant is not a personal source. Plugins offers it beside the
          # MCPs it authorizes.
          "mcpIds" => for(mcp <- mcps, id in List.wrap(mcp["auth_refs"]), do: mcp["mcp_id"])
        }
      ]
    end
  end

  # A member's own Lark or Feishu bot is a source only while its app lacks a
  # scope a connect needs now: Reconnect is a new scan that updates the app.
  # Beside it, the owner's own sign-in with that app (`<plugin>-member`) is
  # what their Routine reads; Connect is its code to confirm. A Team
  # Workspace's sign-in uses the organization's app, with or without a bot.
  defp personal_source(
         %{"kind" => "im_connect", "provider" => provider} = connection,
         workspace,
         user_id,
         _accounts,
         _bindings,
         _subjects,
         _resolved,
         _mcps,
         _required_connections
       )
       when provider in ~w(lark feishu) do
    case owner_connect(workspace, provider) do
      {:ok, %{"missing_scopes" => [_ | _] = scopes}} ->
        [
          %{
            "connectionId" => connection["id"],
            "toolkit" => provider,
            "kind" => "im_connect",
            "state" => "needs_reauthorization",
            "missingScopes" => scopes,
            "candidates" => []
          }
        ] ++ member_sign_in_source(workspace, user_id, provider)

      {:ok, %{}} ->
        member_sign_in_source(workspace, user_id, provider)

      {:ok, nil} ->
        if team?(workspace), do: member_sign_in_source(workspace, user_id, provider), else: []

      _none ->
        []
    end
  end

  defp personal_source(
         %{"kind" => "oauth_code_paste", "provider" => "google_colab"} = connection,
         workspace,
         _user_id,
         _accounts,
         _bindings,
         _subjects,
         _resolved,
         _mcps,
         _required_connections
       ) do
    case SalixAgent.Colab.Account.list_group_accounts_with_stats(
           workspace["salix_tenant_id"],
           workspace["default_group_id"]
         ) do
      {:ok, colab_accounts} when is_list(colab_accounts) ->
        Enum.map(colab_accounts, fn account ->
          state =
            if account["status"] == "reauthorization_required",
              do: "needs_reauthorization",
              else: "ready"

          %{
            "bindingId" => account["binding_id"],
            "connectionId" => connection["id"],
            "toolkit" => @colab_plugin_id,
            "kind" => "oauth_code_paste",
            "state" => state,
            "selectedAccountId" => account["email"],
            "candidates" => [],
            "metadata" => %{
              "ccuBalance" => account["ccu_balance"],
              "consumptionRateHourly" => account["ccu_rate_hourly"],
              "activeVmCount" => account["active_vm_count"] || 0
            }
          }
        end)

      _ ->
        []
    end
  end

  defp personal_source(_, _, _, _, _, _, _, _, _), do: []

  # A fallback MCP OAuth connection (such as `linear-native`, when `linear-managed`
  # is required and already authorizes the same MCP) stays hidden unless this
  # workspace has actually authorized it.
  defp optional_unused_native_mcp?(id, resolved, mcps, required_connections)
       when is_list(required_connections) do
    matching_mcps = Enum.filter(mcps, &(id in List.wrap(&1["auth_refs"])))

    resolved[id] in [nil, "not_connected"] and
      id not in required_connections and
      matching_mcps != [] and
      Enum.all?(matching_mcps, fn mcp ->
        Enum.any?(List.wrap(mcp["auth_refs"]), &(&1 != id and &1 in required_connections))
      end)
  end

  defp optional_unused_native_mcp?(_id, _resolved, _mcps, _required_connections), do: false

  @doc false
  def member_sign_in_source(workspace, user_id, provider) do
    if workspace["owner_user_id"] == user_id do
      {state, account} = member_sign_in_details(workspace, user_id, provider)

      entry = %{
        "connectionId" => member_connection_id(provider),
        "toolkit" => provider,
        "kind" => "managed_oauth",
        "state" => state,
        "candidates" => []
      }

      [if(account, do: Map.put(entry, "account", account), else: entry)]
    else
      []
    end
  end

  @doc """
  Whether the Workspace owner's own Feishu or Lark sign-in can serve their
  Routine and the bot's reads for them: `"ready"`, `"needs_authorization"`
  (none yet) or `"needs_reauthorization"` (expired, revoked, another
  member's, or without a scope the sign-in asks for now). A grant without a
  newer scope still reads what its scopes allow until the owner reconnects.
  """
  def member_sign_in_state(workspace, user_id, provider) when provider in ~w(lark feishu) do
    {state, _account} = member_sign_in_details(workspace, user_id, provider)
    state
  end

  defp member_sign_in_details(workspace, user_id, provider) when provider in ~w(lark feishu) do
    binding = member_binding(workspace, provider)

    source = %{
      "kind" => "managed_oauth",
      "appId" => provider,
      "connectionId" => binding && binding["binding_id"]
    }

    with %{} <- binding,
         {:ok, _identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, connection} <- SalixStore.OAuth.get(binding["connection_id"]) do
      account = %{
        "name" =>
          blank_to_nil(connection["provider_account_name"]) ||
            blank_to_nil(binding["provider_account_name"]),
        "openId" =>
          blank_to_nil(connection["provider_account_id"]) ||
            blank_to_nil(binding["provider_account_id"]),
        "verificationMethod" => blank_to_nil(connection["verification_method"]),
        "workspaceName" => blank_to_nil(workspace["name"])
      }

      state =
        if missing_scopes(workspace, ScopeCatalog.member_baseline_scopes(), connection) == [],
          do: "ready",
          else: "needs_reauthorization"

      {state, account}
    else
      nil -> {"needs_authorization", nil}
      _ -> {"needs_reauthorization", nil}
    end
  end

  # The scopes a grant lacks, less those a Team Workspace's organization turned
  # off and those confirmed unavailable as user scopes on the Feishu/Lark app
  # during live OAuth negotiation (`SalixWeb.OAuthFlow`). Strictly local (zero
  # outbound HTTP, zero extra PG/S3 reads, deterministic across replicas).
  defp missing_scopes(workspace, wanted, connection) do
    case wanted -- List.wrap(connection["scopes"]) do
      [] ->
        []

      missing ->
        missing =
          case connection["app_unavailable_scopes"] do
            [_ | _] = unavailable ->
              allowed = MapSet.new(ScopeCatalog.member_baseline_scopes())
              missing -- Enum.filter(unavailable, &MapSet.member?(allowed, &1))

            _ ->
              missing
          end

        case missing do
          [] ->
            []

          _ ->
            case OrgPolicy.for_group(workspace["default_group_id"]) do
              {:ok, {:team, policy}} ->
                missing --
                  ScopeCatalog.disabled_only_scopes(policy.disabled_personal_im_capabilities)

              _none_or_unreadable ->
                missing
            end
        end
    end
  end

  defp member_binding(workspace, provider) do
    workspace["default_group_id"]
    |> OAuthBindings.list()
    |> Enum.find(
      &(&1["provider"] == provider and
          &1["alias"] == CommaWeb.RecommendationPreviewCatalog.binding_alias(provider))
    )
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp member_connection_id(provider), do: provider <> "-member"

  # The initial request reserves a durable generation before the remote self
  # identity read. A later uninstall, authorization, or prepare supersedes it.
  def prepare_existing(
        user,
        session,
        workspace_id,
        plugin_id,
        toolkit,
        connection_id,
        opts \\ %{}
      )

  def prepare_existing(user, session, workspace_id, plugin_id, toolkit, connection_id, opts)
      when toolkit in @member_toolkits and is_binary(connection_id) and
             byte_size(connection_id) in 1..256 and is_map(opts) do
    mode =
      case opts["mode"] do
        value when value in ~w(add switch) -> value
        _ -> nil
      end

    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         :ok <- require_composio_toolkit(definition, toolkit),
         {:ok, accounts} <- personal_accounts(workspace, definition),
         true <-
           Enum.any?(accounts, fn account ->
             account["id"] == connection_id and account_toolkit(account) == toolkit and
               active_account?(account)
           end),
         prior =
           Comma.MemberSourceConsents.binding(workspace_id, user["id"], toolkit, connection_id),
         {:ok, reserved} <-
           PluginInstallAttempts.with_lock(workspace_id, plugin_id, fn attempt ->
             PluginInstallAttempts.reserve_confirmation_locked(
               attempt,
               user["id"],
               toolkit,
               connection_id,
               prior && prior["consent_revision"],
               mode
             )
           end),
         {:ok, identity} <-
           CommaWeb.RecommendationComposioMemberSource.identify(
             workspace,
             toolkit,
             connection_id
           ),
         {:ok, recorded} <-
           PluginInstallAttempts.with_lock_rollback(workspace_id, plugin_id, fn attempt ->
             with :ok <- lock_current_owner(user, session, workspace_id, workspace),
                  true <-
                    attempt.initiator_user_id == user["id"] and
                      attempt.operation_data["connection_id"] == connection_id do
               PluginInstallAttempts.record_confirmation_locked(
                 attempt,
                 reserved.generation,
                 identity
               )
             else
               false -> {:error, :stale_plugin_operation}
               {:error, _} = error -> error
             end
           end) do
      {:ok,
       %{
         "state" => recorded.authorization_state,
         "toolkit" => toolkit,
         "connectionId" => connection_id,
         "identity" => identity["display"]
       }}
    else
      false -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
      {:error, :stale_plugin_operation} -> {:error, {:conflict, "account confirmation changed"}}
      {:error, :member_identity_or_source_unavailable} -> {:error, :plugins_unavailable}
      {:error, _} = error -> error
    end
  end

  def prepare_existing(_, _, _, _, _, _, _), do: {:error, {:bad_request, "invalid account"}}

  def confirm_existing(user, session, workspace_id, plugin_id, state)
      when is_binary(state) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         %Comma.Data.PluginInstallAttempt{} = attempt <-
           Repo.get_by(Comma.Data.PluginInstallAttempt,
             workspace_id: workspace_id,
             plugin_id: plugin_id
           ),
         true <- confirmation_active?(attempt, user["id"], state),
         %{"toolkit" => toolkit, "connection_id" => id, "identity" => expected} <-
           attempt.operation_data,
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         :ok <- require_composio_toolkit(definition, toolkit),
         {:ok, actual} <-
           CommaWeb.RecommendationComposioMemberSource.identify(workspace, toolkit, id),
         true <-
           Comma.MemberSourceConsents.identity_key(expected["subject"]) ==
             Comma.MemberSourceConsents.identity_key(actual["subject"]) do
      subject =
        Comma.MemberSourceConsents.with_display(
          actual["subject"],
          actual["display"] || expected["display"]
        )

      PluginInstallAttempts.with_lock_rollback(workspace_id, plugin_id, fn locked ->
        with true <- confirmation_active?(locked, user["id"], state),
             :ok <- lock_current_owner(user, session, workspace_id, workspace),
             true <- locked.operation_data == attempt.operation_data,
             current =
               Comma.MemberSourceConsents.binding(workspace_id, user["id"], toolkit, id),
             true <-
               (current && current["consent_revision"]) ==
                 locked.operation_data["prior_revision"],
             # Explicit `mode: "add"` (or a sole owner's Workspace) adds this
             # account alongside existing consents; legacy shared-Workspace
             # confirmation without `mode` preserves single-account `switch`.
             add? =
               locked.operation_data["mode"] == "add" or
                 (locked.operation_data["mode"] != "switch" and
                    CommaWeb.MemberSourceAdoption.adopts?(workspace, user["id"], toolkit)),
             {:ok, :ok} <-
               if(add?,
                 do:
                   Comma.MemberSourceConsents.record(
                     user,
                     session,
                     workspace_id,
                     toolkit,
                     id,
                     subject
                   ),
                 else:
                   Comma.MemberSourceConsents.switch(
                     user,
                     session,
                     workspace_id,
                     toolkit,
                     id,
                     subject
                   )
               ),
             :ok <- Comma.Recommendations.include_composio_account(workspace_id, user["id"], id),
             {:ok, _} <- PluginInstallAttempts.complete_locked(locked),
             :ok <-
               enqueue_recommendation_discovery(
                 user,
                 workspace_id,
                 "#{plugin_id}:#{locked.generation}"
               ) do
          {:ok, %{"toolkit" => toolkit, "connectionId" => id, "state" => "ready"}}
        else
          false -> {:error, {:conflict, "account confirmation changed"}}
          {:error, _} = error -> error
        end
      end)
    else
      false -> {:error, {:conflict, "account confirmation changed"}}
      nil -> {:error, {:conflict, "account confirmation changed"}}
      {:error, :member_identity_or_source_unavailable} -> {:error, :plugins_unavailable}
      {:error, _} = error -> error
      _ -> {:error, {:conflict, "account confirmation changed"}}
    end
  end

  def confirm_existing(_, _, _, _, _), do: {:error, {:bad_request, "invalid confirmation"}}

  @doc """
  Removes one Composio account from the caller's Personal Sources.

  In a shared Workspace, or whenever another member or an active/paused Loop
  still depends on the connected account, only the caller's own consent receipt
  and pooled items are removed (and the account is recorded in the member's
  opt-out list so solo adoption / Routine discovery do not resurrect it); the
  group's remote Composio account stays intact, and any remote trigger is
  deleted only once zero source states and zero Loops still reference it.

  In a sole-owner Workspace with no Loop dependency, the remote trigger (when
  unshared) and remote Composio connected account are deleted as well so
  `MemberSourceAdoption` cannot re-adopt it.
  """
  def remove_personal_source_account(
        user,
        session,
        workspace_id,
        plugin_id,
        account_id,
        opts \\ %{}
      )

  def remove_personal_source_account(user, session, workspace_id, plugin_id, account_id, opts)
      when is_binary(account_id) and byte_size(account_id) in 1..256 and is_map(opts) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         {:ok, accounts} <- personal_accounts(workspace, definition),
         {:ok, toolkit} <-
           resolve_removable_account_toolkit(
             workspace,
             user["id"],
             definition,
             accounts,
             account_id,
             opts["toolkit"]
           ) do
      trigger_ids =
        Comma.MemberSourceItems.source_trigger_ids(workspace_id, user["id"], account_id)

      adopted? = CommaWeb.MemberSourceAdoption.adopts?(workspace, user["id"], toolkit)

      mutation =
        PluginInstallAttempts.with_lock_rollback(workspace_id, plugin_id, fn attempt ->
          with :ok <- lock_current_owner(user, session, workspace_id, workspace) do
            Comma.MemberSourceConsents.forget(workspace_id, user["id"], toolkit, account_id)

            case PluginInstallAttempts.reserve_locked(attempt) do
              {:ok, updated} -> {:ok, updated.generation}
              {:error, reason} -> {:error, reason}
            end
          end
        end)

      case mutation do
        {:ok, generation} ->
          group_id = workspace["default_group_id"]
          tenant_id = workspace["salix_tenant_id"]

          can_delete_remote? =
            adopted? and
              not Comma.MemberSourceConsents.other_member_consented?(
                workspace_id,
                user["id"],
                account_id
              ) and
              not SalixStore.Loops.composio_account_in_use?(group_id, account_id)

          cleanup_unreferenced_triggers(workspace, trigger_ids)

          remote_deleted? =
            if can_delete_remote? do
              case Salix.Composio.delete_group_connected_account(tenant_id, group_id, account_id) do
                :ok ->
                  Comma.Recommendations.clear_excluded_composio_account(workspace_id, account_id)
                  true

                {:error, :not_found} ->
                  Comma.Recommendations.clear_excluded_composio_account(workspace_id, account_id)
                  true

                {:error, reason} ->
                  Logger.warning(
                    "personal source remote delete failed, keeping opt-out: " <>
                      "tenant=#{tenant_id} group=#{group_id} account=#{account_id} #{inspect(reason)}"
                  )

                  Comma.Recommendations.exclude_composio_account(
                    workspace_id,
                    user["id"],
                    account_id
                  )

                  false
              end
            else
              Comma.Recommendations.exclude_composio_account(workspace_id, user["id"], account_id)
              false
            end

          :ok =
            enqueue_recommendation_discovery(
              user,
              workspace_id,
              "#{plugin_id}:remove:#{generation}"
            )

          {:ok,
           %{
             "removed" => true,
             "toolkit" => toolkit,
             "accountId" => account_id,
             "remoteDeleted" => remote_deleted?
           }}

        {:error, _} = error ->
          error
      end
    end
  end

  def remove_personal_source_account(_, _, _, _, _, _),
    do: {:error, {:bad_request, "invalid account"}}

  @doc """
  Observer called after an agent deletes a Composio connected account via
  `composio.delete_connection`, clearing local consents and pooled items so
  Routine/Personal Sources do not retain a ghost source.
  """
  def on_composio_connection_deleted(group_id, connected_account_id)
      when is_binary(group_id) and is_binary(connected_account_id) and connected_account_id != "" do
    from(w in Workspace, where: w.salix_group_id == ^group_id)
    |> Repo.all()
    |> Enum.each(fn workspace ->
      Comma.MemberSourceConsents.forget_connection(workspace.id, connected_account_id)
      Comma.Recommendations.clear_excluded_composio_account(workspace.id, connected_account_id)

      if is_binary(workspace.owner_user_id) do
        enqueue_recommendation_discovery(
          %{"id" => workspace.owner_user_id},
          workspace.id,
          "composio-delete:#{connected_account_id}"
        )
      end
    end)

    :ok
  end

  def on_composio_connection_deleted(_group_id, _connected_account_id), do: :ok

  defp resolve_removable_account_toolkit(
         workspace,
         user_id,
         definition,
         accounts,
         account_id,
         requested_toolkit
       ) do
    plugin_toolkits =
      definition
      |> get_in(["setup", "connections"])
      |> List.wrap()
      |> Enum.filter(&(&1["kind"] == "composio" and &1["toolkit"] in @member_toolkits))
      |> Enum.map(& &1["toolkit"])
      |> Enum.uniq()

    candidate_toolkits =
      if is_binary(requested_toolkit) and requested_toolkit != "" do
        if requested_toolkit in plugin_toolkits, do: [requested_toolkit], else: []
      else
        plugin_toolkits
      end

    consented_toolkit =
      Enum.find(candidate_toolkits, fn toolkit ->
        Comma.MemberSourceConsents.binding(workspace["id"], user_id, toolkit, account_id) != nil
      end)

    adopted_toolkit =
      if is_nil(consented_toolkit) do
        Enum.find_value(accounts, fn account ->
          toolkit = account_toolkit(account)

          if account["id"] == account_id and toolkit in candidate_toolkits and
               active_account?(account) and
               CommaWeb.MemberSourceAdoption.adopts?(workspace, user_id, toolkit) do
            toolkit
          end
        end)
      end

    case consented_toolkit || adopted_toolkit do
      nil -> {:error, :not_found}
      toolkit -> {:ok, toolkit}
    end
  end

  defp cleanup_unreferenced_triggers(workspace, trigger_ids) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    Enum.each(trigger_ids, fn trigger_id ->
      still_used? =
        Comma.MemberSourceItems.trigger_referenced?(workspace["id"], trigger_id) or
          SalixStore.Loops.composio_trigger_in_use?(group_id, trigger_id)

      unless still_used? do
        case Salix.Composio.delete_group_trigger(tenant_id, group_id, trigger_id) do
          :ok ->
            :ok

          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "personal source trigger cleanup skipped: tenant=#{tenant_id} group=#{group_id} " <>
                "trigger=#{trigger_id} #{inspect(reason)}"
            )
        end
      end
    end)
  end

  defp confirmation_active?(attempt, user_id, state) do
    attempt.operation_kind == "confirm_existing" and attempt.initiator_user_id == user_id and
      PluginInstallAttempts.active?(attempt, state)
  end

  defp lock_current_owner(user, session, workspace_id, original) do
    user_id = user["id"]
    workspace = Repo.one(from(w in Workspace, where: w.id == ^workspace_id, lock: "FOR UPDATE"))

    membership =
      Repo.one(
        from(m in WorkspaceMembership,
          where:
            m.workspace_id == ^workspace_id and m.user_id == ^user_id and
              m.role == "owner" and m.status == "active",
          lock: "FOR UPDATE"
        )
      )

    if (workspace && membership && workspace.owner_user_id == user["id"]) and
         workspace.salix_group_id == original["default_group_id"] and
         workspace.salix_tenant_id == original["salix_tenant_id"] and
         match?({:ok, _}, Workspaces.authorize(user, session, workspace_id)),
       do: :ok,
       else: {:error, :forbidden}
  end

  defp plugin_definition(workspace, plugin_id) do
    SalixPlugins.get_definition(
      workspace["salix_tenant_id"],
      workspace["default_group_id"],
      plugin_id
    )
  end

  defp require_composio_toolkit(definition, toolkit) do
    if Enum.any?(get_in(definition, ["setup", "connections"]) || [], fn connection ->
         connection["kind"] == "composio" and connection["toolkit"] == toolkit
       end),
       do: :ok,
       else: {:error, :not_found}
  end

  def reauthorize(user, session, workspace_id, @colab_plugin_id, opts) when is_map(opts) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- maybe_reconcile_colab_state(user, session, workspace),
         :ok <- require_installed(user, session, workspace_id, @colab_plugin_id) do
      reauthorize_colab(user, session, workspace, opts)
    end
  end

  def reauthorize(user, session, workspace_id, plugin_id, opts) when is_map(opts) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id) do
      cond do
        plugin_id in ["lark", "feishu"] and is_binary(opts["registration"]) and
            match?({:ok, ^plugin_id, _, _, _}, unseal_member_sign_in(opts["registration"])) ->
          {:ok, ^plugin_id, connect_id, code, meta} = unseal_member_sign_in(opts["registration"])
          ask_member_sign_in(user, session, workspace, plugin_id, connect_id, code, meta)

        plugin_id in ["lark", "feishu"] and opts["connection_id"] == "#{plugin_id}-im" ->
          rescan(user, session, workspace, plugin_id, opts["registration"])

        # A sign-in the app refused goes through a scan that updates the app
        # first; asked again with that scan's registration, it is the scan.
        plugin_id in ["lark", "feishu"] and
          opts["connection_id"] == member_connection_id(plugin_id) and
            is_binary(opts["registration"]) ->
          rescan(user, session, workspace, plugin_id, opts["registration"])

        opts["verify_only"] == true ->
          verify_reauthorization(
            user,
            session,
            workspace,
            plugin_id,
            definition,
            opts["authorization_state"]
          )

        plugin_id in ["lark", "feishu"] and
            opts["connection_id"] == member_connection_id(plugin_id) ->
          with {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
            # Asked for by the member, it signs in again even when the grant
            # looks ready here: the platform may refuse it all the same.
            member_sign_in(user, workspace, plugin_id, plugin,
              rescan_on_refusal: true,
              again: true
            )
          end

        true ->
          begin_reauthorization(
            user,
            session,
            workspace,
            plugin_id,
            definition,
            opts["connection_id"],
            opts
          )
      end
    end
  end

  defp begin_reauthorization(user, session, workspace, plugin_id, definition, connection_id, opts)
       when is_binary(connection_id) and is_map(opts) do
    extra =
      %{}
      |> then(fn map ->
        if opts["mode"] in ~w(add repair), do: Map.put(map, "mode", opts["mode"]), else: map
      end)
      |> then(fn map ->
        if is_binary(opts["account_id"]) and byte_size(opts["account_id"]) in 1..256,
          do: Map.put(map, "target_account_id", opts["account_id"]),
          else: map
      end)

    with {:ok, connection} <- reauthorization_connection(definition, connection_id),
         {:ok, reserved} <-
           PluginInstallAttempts.with_lock(workspace["id"], plugin_id, fn attempt ->
             PluginInstallAttempts.reserve_reauthorization_locked(
               attempt,
               user["id"],
               connection_id,
               extra
             )
           end),
         {:ok, authorization} <-
           authorize_connection(workspace, plugin_id, connection,
             comma_operation: %{
               "workspace_id" => workspace["id"],
               "plugin_id" => plugin_id,
               "generation" => reserved.generation,
               "user_id" => user["id"]
             },
             expires_at: DateTime.to_unix(reserved.expires_at, :millisecond)
           ),
         {:ok, recorded} <-
           PluginInstallAttempts.with_lock(workspace["id"], plugin_id, fn attempt ->
             if attempt.initiator_user_id == user["id"] and
                  attempt.operation_data["connection_id"] == connection_id do
               PluginInstallAttempts.record_reauthorization_locked(
                 attempt,
                 reserved.generation,
                 authorization["state"]
               )
             else
               {:error, :stale_plugin_operation}
             end
           end),
         {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
      {:ok,
       install_result(
         plugin,
         %{
           "state" => recorded.authorization_state,
           "authorizationUrl" => authorization["authorization_url"]
         }
       )}
    else
      {:error, :stale_plugin_operation} ->
        {:error, {:conflict, "authorization changed"}}

      {:error, :authorization_callback_in_progress} ->
        {:error, {:conflict, "authorization callback in progress"}}

      {:error, _} = error ->
        error
    end
  end

  defp begin_reauthorization(_, _, _, _, _, _, _),
    do: {:error, {:bad_request, "connection is required"}}

  defp verify_reauthorization(user, session, workspace, plugin_id, definition, state) do
    attempt =
      Repo.get_by(Comma.Data.PluginInstallAttempt,
        workspace_id: workspace["id"],
        plugin_id: plugin_id
      )

    with true <- reauthorization_active?(attempt, user["id"], state),
         {:ok, connection} <-
           reauthorization_connection(definition, attempt.operation_data["connection_id"]) do
      result = reauthorization_status(workspace, definition, connection, attempt.provider_state)

      case result do
        {:completed, account} ->
          with {:ok, identity} <-
                 CommaWeb.RecommendationComposioMemberSource.identify(
                   workspace,
                   account_toolkit(account),
                   account["id"]
                 ) do
            # Provider reads happen before the lock: the consented account of
            # the same provider identity is the one this reconnection replaces.
            replaced =
              same_identity_account(user, workspace, account, identity) ||
                repair_fallback_account(user, workspace, attempt, account)

            stored_subject =
              Comma.MemberSourceConsents.with_display(identity["subject"], identity["display"])

            finish_reauthorization(
              user,
              session,
              workspace,
              plugin_id,
              definition,
              attempt,
              account,
              replaced,
              stored_subject
            )
          end

        :completed ->
          finish_reauthorization(
            user,
            session,
            workspace,
            plugin_id,
            definition,
            attempt,
            nil,
            nil,
            nil
          )

        :missing ->
          stale_install_result(user, session, workspace["id"], plugin_id)

        _ ->
          with {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
            {:ok, install_result(plugin, %{"state" => state})}
          end
      end
    else
      _ ->
        with {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
          result = install_result(plugin, nil)

          result =
            if reauthorization_completed?(attempt, user["id"], state),
              do: Map.put(result, "reauthorized", true),
              else: result

          {:ok, result}
        end
    end
  end

  defp finish_reauthorization(
         user,
         session,
         workspace,
         plugin_id,
         definition,
         snapshot,
         account,
         replaced,
         subject
       ) do
    result =
      PluginInstallAttempts.with_lock_rollback(workspace["id"], plugin_id, fn attempt ->
        cond do
          reauthorization_completed?(attempt, user["id"], snapshot.authorization_state) and
              attempt.generation == snapshot.generation ->
            with {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
              {:ok, {Map.put(install_result(plugin, nil), "reauthorized", true), nil}}
            end

          reauthorization_active?(attempt, user["id"], snapshot.authorization_state) and
              attempt.generation == snapshot.generation ->
            # Read under the lock that writes the new receipt: the account it
            # replaces is the only one this reconnection may retire, and only
            # while its receipt still exists.
            replaced = still_consented(user, workspace, account, replaced)

            with :ok <- lock_current_owner(user, session, workspace["id"], workspace),
                 :ok <-
                   record_reauthorized_account(
                     user,
                     session,
                     workspace,
                     account,
                     replaced,
                     subject
                   ),
                 {:ok, _} <- PluginInstallAttempts.complete_reauthorization_locked(attempt),
                 :ok <-
                   enqueue_recommendation_discovery(
                     user,
                     workspace["id"],
                     "#{plugin_id}:#{attempt.generation}"
                   ),
                 {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
              {:ok, {Map.put(install_result(plugin, nil), "reauthorized", true), replaced}}
            end

          true ->
            {:error, {:conflict, "authorization changed"}}
        end
      end)

    case result do
      {:ok, {finished, replaced}} ->
        _ = Comma.HomeOnboarding.seed_for_plugin(workspace, plugin_id, nil, user: user)

        if is_binary(replaced),
          do:
            retire_replaced_composio_account(
              workspace,
              user["id"],
              definition,
              account["id"],
              replaced
            )

        if plugin_id in ["lark", "feishu"],
          do: Plugins.settle_install_requests(workspace["id"], plugin_id, user)

        {:ok, finished}

      error ->
        error
    end
  end

  # The other consented account of the toolkit whose provider identity is the
  # reconnected account's, or nil when the owner connected another account.
  # Stored `provider_subject` is checked first so an expired or revoked grant
  # (the common reason for reconnecting) is still matched and replaced without
  # relying on a live provider call against the broken grant.
  defp same_identity_account(user, workspace, account, %{"subject" => subject})
       when is_map(subject) and map_size(subject) > 0 do
    toolkit = account_toolkit(account)
    expected_key = Comma.MemberSourceConsents.identity_key(subject)

    workspace["id"]
    |> Comma.MemberSourceConsents.toolkit_subjects(user["id"], toolkit)
    |> Enum.reject(fn {id, _stored} -> id == account["id"] end)
    |> Enum.find_value(fn
      {id, stored} when is_map(stored) ->
        if Comma.MemberSourceConsents.identity_key(stored) == expected_key, do: id

      {id, nil} ->
        case CommaWeb.RecommendationComposioMemberSource.identify(workspace, toolkit, id) do
          {:ok, %{"subject" => identified}} ->
            if Comma.MemberSourceConsents.identity_key(identified) == expected_key, do: id

          _ ->
            nil
        end

      {_id, _other_subject} ->
        nil
    end)
  end

  defp same_identity_account(_user, _workspace, _account, _identity), do: nil

  # When explicitly repairing a specific broken/unidentified consent whose
  # stored subject was nil and whose remote grant can no longer identify itself,
  # retire that target consent once the new grant completes. Never retire an
  # active account with a different known identity.
  defp repair_fallback_account(user, workspace, attempt, account) do
    data = attempt.operation_data || %{}
    account_id = account["id"]

    with "repair" <- data["mode"],
         target when is_binary(target) and target != account_id <- data["target_account_id"],
         toolkit = account_toolkit(account),
         {^target, nil} <-
           Enum.find(
             Comma.MemberSourceConsents.toolkit_subjects(workspace["id"], user["id"], toolkit),
             &(elem(&1, 0) == target)
           ),
         {:error, _} <-
           CommaWeb.RecommendationComposioMemberSource.identify(workspace, toolkit, target) do
      target
    else
      _ -> nil
    end
  end

  defp still_consented(_user, _workspace, _account, nil), do: nil

  defp still_consented(user, workspace, account, replaced) do
    if Comma.MemberSourceConsents.binding(
         workspace["id"],
         user["id"],
         account_toolkit(account),
         replaced
       ),
       do: replaced
  end

  defp record_reauthorized_account(_user, _session, _workspace, nil, _replaced, _subject), do: :ok

  defp record_reauthorized_account(user, session, workspace, account, replaced, subject) do
    toolkit = account_toolkit(account)

    if toolkit in @member_toolkits do
      with {:ok, :ok} <-
             Comma.MemberSourceConsents.replace(
               user,
               session,
               workspace["id"],
               toolkit,
               replaced,
               account["id"],
               subject
             ),
           :ok <-
             Comma.Recommendations.include_composio_account(
               workspace["id"],
               user["id"],
               account["id"]
             ),
           do: :ok
    else
      :ok
    end
  end

  defp reauthorization_status(workspace, definition, %{"kind" => "composio"} = connection, state) do
    case authorization_status(workspace, definition, state) do
      {:completed, account} = result ->
        if account_toolkit(account) == connection["toolkit"], do: result, else: :missing

      other ->
        other
    end
  end

  defp reauthorization_status(workspace, definition, connection, state) do
    scoped =
      put_in(definition, ["setup", "connections"], [connection])
      |> put_in(
        ["setup", "mcps"],
        Enum.filter(get_in(definition, ["setup", "mcps"]) || [], fn mcp ->
          connection["id"] in List.wrap(mcp["auth_refs"])
        end)
      )

    authorization_status(workspace, scoped, state)
  end

  defp reauthorization_connection(%{"plugin_id" => plugin_id} = definition, connection_id)
       when plugin_id in ["lark", "feishu"] do
    if connection_id == member_connection_id(plugin_id) do
      {:ok,
       %{
         "id" => connection_id,
         "kind" => "managed_oauth",
         "provider" => plugin_id,
         "alias" => CommaWeb.RecommendationPreviewCatalog.binding_alias(plugin_id)
       }}
    else
      find_reauthorization_connection(definition, connection_id)
    end
  end

  defp reauthorization_connection(definition, connection_id),
    do: find_reauthorization_connection(definition, connection_id)

  defp find_reauthorization_connection(definition, connection_id) do
    case Enum.find(get_in(definition, ["setup", "connections"]) || [], fn connection ->
           connection["id"] == connection_id and
             connection["kind"] in ["composio" | @legacy_connection_kinds]
         end) do
      nil -> {:error, :not_found}
      connection -> {:ok, connection}
    end
  end

  defp reauthorization_active?(%Comma.Data.PluginInstallAttempt{} = attempt, user_id, state) do
    attempt.operation_kind == "reauthorize" and attempt.initiator_user_id == user_id and
      PluginInstallAttempts.active?(attempt, state)
  end

  defp reauthorization_active?(_, _, _), do: false

  defp reauthorization_completed?(%Comma.Data.PluginInstallAttempt{} = attempt, user_id, state) do
    attempt.operation_kind == "reauthorize_completed" and attempt.initiator_user_id == user_id and
      PluginInstallAttempts.active?(attempt, state)
  end

  defp reauthorization_completed?(_, _, _), do: false

  def cancel_operation(user, session, workspace_id, plugin_id, state)
      when is_binary(state) do
    with {:ok, _workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id) do
      PluginInstallAttempts.with_lock_rollback(workspace_id, plugin_id, fn attempt ->
        if attempt.initiator_user_id == user["id"] and
             attempt.operation_kind in ~w(confirm_existing reauthorize) and
             PluginInstallAttempts.active?(attempt, state) and
             is_nil(get_in(attempt.operation_data || %{}, ["callback_phase"])) do
          with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt), do: {:ok, :ok}
        else
          {:error, {:conflict, "authorization changed"}}
        end
      end)
    end
  end

  def cancel_operation(_, _, _, _, _), do: {:error, {:bad_request, "invalid authorization"}}

  # Product installation is a two-phase command. Salix enablement remains a separate
  # domain fact: Comma only enables after observing that the selected data source
  # is connected (or that the plugin has no data source to authorize).
  def install(user, session, workspace_id, plugin_id, opts \\ %{})

  def install(user, session, workspace_id, @colab_plugin_id, opts) when is_map(opts) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      install_colab(user, session, workspace, opts)
    end
  end

  def install(user, session, workspace_id, plugin_id, opts) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      cond do
        plugin_id in ["lark", "feishu"] and is_binary(opts["registration"]) ->
          case unseal_member_sign_in(opts["registration"]) do
            {:ok, ^plugin_id, connect_id, code, meta} ->
              ask_member_sign_in(user, session, workspace, plugin_id, connect_id, code, meta)

            _scan ->
              finish_by_scan(user, session, workspace, plugin_id, opts["registration"])
          end

        plugin_id in ["lark", "feishu"] and opts["verify_only"] == true and
            is_binary(opts["authorization_state"]) ->
          with {:ok, definition} <- plugin_definition(workspace, plugin_id) do
            verify_reauthorization(
              user,
              session,
              workspace,
              plugin_id,
              definition,
              opts["authorization_state"]
            )
          end

        opts["verify_only"] == true ->
          verify_install_attempt(user, session, workspace, plugin_id, opts["authorization_state"])

        plugin_id == "stillfail" ->
          with_stillfail_install_compensation(workspace, plugin_id, fn ->
            PluginInstallAttempts.with_lock_rollback(workspace_id, plugin_id, fn attempt ->
              install_locked(user, session, workspace_id, plugin_id, opts, attempt)
            end)
          end)

        true ->
          case unsigned_plugin(user, session, workspace, plugin_id) do
            {:unsigned, plugin} ->
              sign_in_installed(user, workspace, plugin_id, plugin)

            _none ->
              PluginInstallAttempts.with_lock(workspace_id, plugin_id, fn attempt ->
                install_locked(user, session, workspace_id, plugin_id, opts, attempt)
              end)
          end
      end
    end
  end

  # Feishu or Lark, installed, whose owner's own account is not signed in.
  defp unsigned_plugin(user, session, workspace, plugin_id)
       when plugin_id in ["lark", "feishu"] do
    with {:ok, %{"installed" => true} = plugin} <-
           installed_plugin(user, session, workspace["id"], plugin_id),
         true <- sign_in_needed?(workspace, user["id"], plugin_id) do
      {:unsigned, plugin}
    end
  end

  defp unsigned_plugin(_user, _session, _workspace, _plugin_id), do: :none

  @doc """
  Whether adding the installed plugin again asks for a sign-in: Feishu or
  Lark, for the Workspace owner whose own account is not signed in (never,
  expired, or without a scope the sign-in asks for now).
  """
  def sign_in_needed?(workspace, user_id, plugin_id) when plugin_id in ["lark", "feishu"],
    do:
      workspace["owner_user_id"] == user_id and
        member_sign_in_state(workspace, user_id, plugin_id) != "ready"

  def sign_in_needed?(_workspace, _user_id, _plugin_id), do: false

  # The install card of a plugin that is installed already goes on with what
  # is missing: the scan that makes the member's bot, then their own sign-in.
  defp sign_in_installed(user, workspace, plugin_id, plugin) do
    with {:ok, connected?} <- owner_bot?(workspace, plugin_id),
         {:ok, org_app?} <- org_app?(workspace, plugin_id) do
      if connected? or org_app?,
        do:
          member_sign_in(user, workspace, plugin_id, plugin,
            rescan_on_refusal: true,
            say_failure: true
          ),
        else: scan_link(plugin, plugin_id, user, [])
    end
  end

  defp install_locked(user, session, workspace_id, plugin_id, opts, attempt) do
    with {:ok, status} <- get(user, session, workspace_id, plugin_id),
         {:ok, installed} <- installed_plugin(user, session, workspace_id, plugin_id) do
      cond do
        plugin_id == "x-twitter" ->
          with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt) do
            install_with_credentials(user, session, workspace_id, plugin_id, installed, opts)
          end

        plugin_id in ["lark", "feishu"] and installed["installed"] != true ->
          with {:ok, invalidated} <- PluginInstallAttempts.invalidate_locked(attempt) do
            begin_scan(user, session, workspace_id, plugin_id, installed, invalidated)
          end

        device_client_plugin?(user, session, workspace_id, plugin_id) ->
          with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt) do
            install_on_device(user, session, workspace_id, plugin_id, opts["device_id"])
          end

        get_in(status, ["connection", "kind"]) == "mcp_api_key" ->
          install_with_credentials(user, session, workspace_id, plugin_id, installed, opts)

        get_in(status, ["connection", "kind"]) == "stillfail_connect" ->
          install_stillfail(user, session, workspace_id, plugin_id)

        installed["installed"] == true and
            (status["connection"] == nil or
               get_in(status, ["connection", "state"]) == "connected") ->
          {:ok, install_result(installed, nil)}

        status["connection"] == nil ->
          continue_install(user, session, workspace_id, plugin_id, status)

        true ->
          begin_fresh_install(user, session, workspace_id, plugin_id, status, attempt)
      end
    end
  end

  defp credential_setup(definition, user) do
    definition
    |> PluginSetup.credential_setup()
    |> Comma.Plugins.Localization.project_credential_setup(
      definition,
      Comma.Locale.resolve(user, nil)
    )
  end

  defp install_with_credentials(user, session, workspace_id, plugin_id, plugin, opts) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id) do
      if Map.has_key?(opts, "config_values") do
        with :ok <-
               PluginSetup.configure_credentials(
                 workspace["salix_tenant_id"],
                 workspace["default_group_id"],
                 definition,
                 opts["config_values"],
                 if(plugin_id == "x-twitter", do: "x-api-key"),
                 app_only: plugin_id == "x-twitter"
               ),
             {:ok, installed} <- Plugins.install(user, session, workspace_id, plugin_id) do
          {:ok, install_result(installed, nil)}
        end
      else
        {:ok,
         plugin
         |> install_result(nil)
         |> Map.put("configuration", credential_setup(definition, user))}
      end
    end
  end

  # still.fail: a station of it is a computer of the Group (a device with a
  # connector credential) whose agents take Tasks. Each install makes one and
  # answers the line its station connects with, `comma <server> <token>`,
  # which the member pastes into the station's connects; the token is shown
  # this once and is never kept here.
  @stillfail_install_state_key {__MODULE__, :stillfail_install_state}

  defp with_stillfail_install_compensation(workspace, plugin_id, fun) when is_function(fun, 0) do
    prev_state = Process.get(@stillfail_install_state_key)

    Process.put(@stillfail_install_state_key, %{
      was_installed?: nil,
      attempted_enable?: false,
      device_id: nil
    })

    try do
      case fun.() do
        {:ok, _} = ok ->
          ok

        {:error, _} = err ->
          compensate_failed_stillfail_install(workspace, plugin_id)
          err
      end
    rescue
      error ->
        compensate_failed_stillfail_install(workspace, plugin_id)
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        compensate_failed_stillfail_install(workspace, plugin_id)
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      if is_nil(prev_state),
        do: Process.delete(@stillfail_install_state_key),
        else: Process.put(@stillfail_install_state_key, prev_state)
    end
  end

  defp install_stillfail(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize_standard(user, session, workspace_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         {:ok, ids} <- Comma.PluginInstallations.installed_plugin_ids(workspace_id) do
      put_stillfail_install_state(:was_installed?, MapSet.member?(ids, plugin_id))
      plugins_mod = SystemsRuntime.get_env(:comma_web, :plugins_mod, Plugins)
      put_stillfail_install_state(:attempted_enable?, true)

      with {:ok, installed} <- plugins_mod.install(user, session, workspace_id, plugin_id),
           {:ok, line, device_id} <- mint_stillfail_connect_line(workspace, user, session) do
        put_stillfail_install_state(:device_id, device_id)

        {:ok,
         installed
         |> install_result(nil)
         |> Map.put(
           "configuration",
           Map.put(credential_setup(definition, user), "value", line)
         )}
      end
    else
      {:error, :not_found} -> {:error, :not_found}
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, :unauthorized} -> {:error, :unauthorized}
      {:error, :workspace_suspended} -> {:error, :workspace_suspended}
      {:error, _reason} -> {:error, :plugins_unavailable}
    end
  end

  defp put_stillfail_install_state(key, value) do
    case Process.get(@stillfail_install_state_key) do
      %{} = state -> Process.put(@stillfail_install_state_key, Map.put(state, key, value))
      _ -> :ok
    end
  end

  defp compensate_failed_stillfail_install(workspace, plugin_id) do
    state = Process.get(@stillfail_install_state_key) || %{}

    case Map.get(state, :device_id) do
      device_id when is_binary(device_id) and device_id != "" ->
        _ = SalixEnv.StillfailDevices.remove(workspace["default_group_id"], device_id)

      _ ->
        :ok
    end

    if Map.get(state, :was_installed?) == false and Map.get(state, :attempted_enable?) == true do
      _ =
        PluginInstallAttempts.with_lock(workspace["id"], plugin_id, fn _attempt ->
          case Comma.PluginInstallations.installed_plugin_ids(workspace["id"]) do
            {:ok, ids} ->
              if not MapSet.member?(ids, plugin_id) do
                _ =
                  SalixAgent.PluginStore.disable_group(
                    workspace["salix_tenant_id"],
                    workspace["default_group_id"],
                    plugin_id
                  )
              end

              :ok

            _ ->
              :ok
          end
        end)
    end

    :ok
  end

  defp mint_stillfail_connect_line(%{"kind" => "team"} = workspace, user, session) do
    Comma.TeamWorkspaces.with_active_team_connector_lock(
      workspace["default_group_id"],
      workspace["id"],
      user["id"],
      fn locked_ws ->
        SalixEnv.StillfailDevices.connect_line_with_device(
          workspace["default_group_id"],
          workspace["salix_tenant_id"],
          %{
            "owner_user_id" => user["id"],
            "workspace_id" => workspace["id"],
            "workspace_binding_version" => locked_ws.binding_version
          }
        )
      end,
      session: session
    )
  end

  defp mint_stillfail_connect_line(workspace, user, _session) do
    SalixEnv.StillfailDevices.connect_line_with_device(
      workspace["default_group_id"],
      workspace["salix_tenant_id"],
      %{"owner_user_id" => user["id"], "workspace_id" => workspace["id"]}
    )
  end

  @registration_salt "comma/lark/registration/v1"
  @registration_max_age_s 3_600

  # Lark and Feishu: the member scans a code with Lark or Feishu, which makes
  # a bot app in their tenant (`SalixIM.Provider.Lark.Registration`). Each install call
  # without `registration` begins one and answers the link to show; a call
  # with it asks once whether the app was made, and installs the plugin when
  # it was. The app's bot is the member's own: only their messages reach the
  # Router. The device code goes to the client sealed. A scan that connected
  # its bot but did not get to install the plugin is finished here, not made
  # again.
  # A Team Workspace whose organization has its own app of the provider
  # needs no bot: the plugin installs and the member signs in with that app.
  defp begin_scan(user, session, workspace_id, plugin_id, plugin, attempt) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, connected?} <- owner_bot?(workspace, plugin_id),
         {:ok, org_app?} <- org_app?(workspace, plugin_id) do
      if connected? or org_app? do
        with {:ok, installed} <- Plugins.install(user, session, workspace_id, plugin_id) do
          member_sign_in(user, workspace, plugin_id, installed, attempt: attempt)
        end
      else
        scan_link(plugin, plugin_id, user, [])
      end
    end
  end

  defp scan_link(plugin, plugin_id, user, opts) do
    case begin_registration(plugin_id, user["name"] || "Comma", opts) do
      {:ok, begun} ->
        {:ok,
         registration_result(plugin, %{
           "state" => "waiting",
           "url" => begun.url,
           "intervalS" => begun.interval_s,
           "expiresInS" => begun.expires_in_s,
           "token" => seal_registration(begun.domain, begun.device_code)
         })}

      {:error, _reason} ->
        {:error, :plugins_unavailable}
    end
  end

  defp owner_bot?(workspace, plugin_id) do
    with {:ok, connect} <- owner_connect(workspace, plugin_id), do: {:ok, connect != nil}
  end

  defp team?(workspace), do: workspace["kind"] == "team"

  defp present?(value), do: is_binary(value) and value != ""

  # Whether a Team Workspace's organization configured its own Feishu or Lark
  # OAuth app (`BridgeForTeams.OrgOAuthApps`, kept as the org tenant's
  # provider app). The deployment's default app never counts, and a
  # Workspace whose tenant is not its organization's has none.
  defp org_app?(workspace, plugin_id) do
    if team?(workspace) and present?(workspace["salix_tenant_id"]) and
         workspace["salix_tenant_id"] == workspace["org_salix_tenant_id"] do
      case OAuthApps.get_own(workspace["salix_tenant_id"], plugin_id) do
        {:ok, _app} -> {:ok, true}
        {:error, :not_configured} -> {:ok, false}
        {:error, _reason} -> {:error, :plugins_unavailable}
      end
    else
      {:ok, false}
    end
  end

  defp owner_connect(workspace, plugin_id) do
    case SalixIM.ProviderConnects.list_group_im_connects(
           workspace["default_group_id"],
           plugin_id
         ) do
      {:ok, connects} -> {:ok, Enum.find(connects, &(&1["owner_only"] == true))}
      {:error, _reason} -> {:error, :plugins_unavailable}
    end
  end

  # Reconnecting a member's own bot whose app lacks a scope: a scan that
  # updates the same app (`SalixIM.Provider.Lark.Registration`), asked as
  # an install by a scan is. Its finish refreshes the connect.
  defp rescan(user, session, workspace, plugin_id, sealed) do
    with {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
      if is_binary(sealed) do
        ask_scan(workspace, plugin_id, plugin, sealed, fn ->
          member_sign_in(user, workspace, plugin_id, plugin)
        end)
      else
        case owner_connect(workspace, plugin_id) do
          {:ok, %{"app_id" => app_id}} -> scan_link(plugin, plugin_id, user, app_id: app_id)
          {:ok, nil} -> {:error, :not_found}
          error -> error
        end
      end
    end
  end

  # Runs outside the install lock: asking the platform and checking the app
  # against every connect can outlast the database transaction the lock is,
  # and a transaction killed there leaves a connected bot with no installed
  # plugin. Only the install takes the lock.
  defp finish_by_scan(user, session, workspace, plugin_id, sealed) do
    with {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id) do
      cond do
        plugin["installed"] != true ->
          ask_scan(workspace, plugin_id, plugin, sealed, fn ->
            install_scanned(user, session, workspace["id"], plugin_id)
          end)

        # A scan begun for an installed plugin (`sign_in_installed/4`).
        sign_in_needed?(workspace, user["id"], plugin_id) ->
          ask_scan(workspace, plugin_id, plugin, sealed, fn ->
            member_sign_in(user, workspace, plugin_id, plugin, say_failure: true)
          end)

        true ->
          {:ok, install_result(plugin, nil)}
      end
    end
  end

  defp install_scanned(user, session, workspace_id, plugin_id) do
    with {:ok, %{"plugin" => installed}} <-
           PluginInstallAttempts.with_lock(workspace_id, plugin_id, fn attempt ->
             with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt),
                  {:ok, installed} <- Plugins.install(user, session, workspace_id, plugin_id) do
               {:ok, install_result(installed, nil)}
             end
           end),
         {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      member_sign_in(user, workspace, plugin_id, installed)
    end
  end

  @member_salt "comma/lark/member-sign-in/v1"

  # After the scan that made the member's bot, the same dialog asks for their
  # own sign-in with that app: a device code they confirm in Lark or Feishu
  # (`SalixWeb.OAuthFlow.begin_member_device/4`), sent as a registration of
  # step `member`. Their Routine reads with it, and so do the bot's own reads
  # of documents and meetings for them (`Salix.Bindings.IMUserAccounts`). The
  # plugin is installed already; a sign-in left unconfirmed only leaves Lark
  # or Feishu out of the Routine. Only the Workspace owner signs in: the
  # Routine reads for them. With `rescan_on_refusal`, an app made before it
  # asked for the user scopes is updated by a new scan first, which then asks
  # for the sign-in.
  #
  # A Team Workspace signs its member in with the organization's own app when
  # it has one (`member_app/2`), with the Workspace's own bot app when it has
  # none, and fails closed and says so without either: never with a default
  # app or another organization's.
  @doc false
  def member_sign_in(user, workspace, plugin_id, plugin, opts \\ []) do
    with true <- workspace["owner_user_id"] == user["id"],
         true <-
           opts[:again] == true or
             member_sign_in_state(workspace, user["id"], plugin_id) != "ready",
         {:ok, app} <- member_app(workspace, plugin_id) do
      case SalixWeb.OAuthFlow.begin_member_device(
             workspace["salix_tenant_id"],
             plugin_id,
             SalixIM.Provider.Lark.Registration.desired_member_scopes(plugin_id),
             member_app_source(workspace, user, app),
             group_id: workspace["default_group_id"]
           ) do
        {:ok, begun} ->
          meta = %{
            "s" => Map.get(begun, :requested_scopes, []),
            "u" => Map.get(begun, :app_unavailable_scopes, []),
            "c" => Map.get(begun, :app_client_id)
          }

          {:ok,
           registration_result(plugin, %{
             "state" => "waiting",
             "step" => "member",
             "url" => begun.url,
             "intervalS" => begun.interval_s,
             "expiresInS" => begun.expires_in_s,
             "token" =>
               seal_member_sign_in(plugin_id, sealed_app(workspace, app), begun.device_code, meta)
           })}

        {:error, reason} ->
          cond do
            app == :organization and member_oauth_fallback?(reason) ->
              case check_browser_oauth_fallback_policy(workspace) do
                :allow ->
                  begin_member_oauth_sign_in(user, workspace, plugin_id, plugin, opts[:attempt])

                {:deny, code} ->
                  failed_member_sign_in(plugin, plugin_id, {:device_refused, code})
              end

            app == :organization ->
              failed_member_sign_in(plugin, plugin_id, reason)

            match?({:device_refused, _}, reason) and opts[:rescan_on_refusal] ->
              {:bot, connect} = app
              scan_link(plugin, plugin_id, user, app_id: connect["app_id"])

            opts[:say_failure] ->
              failed_member_sign_in(plugin, plugin_id, reason)

            true ->
              Logger.warning("#{plugin_id} member sign-in not begun: #{inspect(reason)}")
              {:ok, install_result(plugin, nil)}
          end
      end
    else
      {:error, :no_member_app} ->
        failed_member_sign_in(
          plugin,
          plugin_id,
          {:precondition_failed, "#{plugin_id} organization app is not configured"}
        )

      _not_asked ->
        {:ok, install_result(plugin, nil)}
    end
  end

  # When the organization's Feishu or Lark directory cannot identify the member
  # by email (e.g. a phone-only directory with blank emails, missing Comma email,
  # or unavailable Contacts lookup), require the member to sign in directly to
  # Feishu or Lark through the organization's own OAuth app (Authorization Code
  # + PKCE) instead of refusing the connection.
  defp member_oauth_fallback?({:device_refused, code})
       when code in ["member_not_in_directory", "member_email_missing", "directory_unavailable"],
       do: true

  defp member_oauth_fallback?(_reason), do: false

  defp check_browser_oauth_fallback_policy(%{"kind" => "team", "org_id" => org_id})
       when is_binary(org_id) and org_id != "" do
    case Comma.Ports.CftBridge.member_im_policy(org_id) do
      {:ok, %{require_directory_email_match: false}} -> :allow
      {:ok, %{require_directory_email_match: true}} -> {:deny, "directory_email_match_required"}
      _error -> {:deny, "directory_policy_unavailable"}
    end
  end

  defp check_browser_oauth_fallback_policy(_workspace), do: :allow

  defp begin_member_oauth_sign_in(user, workspace, plugin_id, plugin, attempt) do
    connection_id = member_connection_id(plugin_id)

    result =
      if attempt do
        begin_member_oauth_locked(user, workspace, plugin_id, connection_id, attempt)
      else
        begin_member_oauth_unlocked(user, workspace, plugin_id, connection_id)
      end

    case result do
      {:ok, recorded, authorization} ->
        {:ok,
         install_result(
           plugin,
           %{
             "state" => recorded.authorization_state,
             "authorizationUrl" => authorization["authorization_url"]
           }
         )}

      {:error, :stale_plugin_operation} ->
        {:error, {:conflict, "authorization changed"}}

      {:error, :authorization_callback_in_progress} ->
        {:error, {:conflict, "authorization callback in progress"}}

      {:error, reason} ->
        failed_member_sign_in(plugin, plugin_id, reason)
    end
  end

  defp begin_member_oauth_locked(user, workspace, plugin_id, connection_id, attempt) do
    with {:ok, reserved} <-
           PluginInstallAttempts.reserve_reauthorization_locked(
             attempt,
             user["id"],
             connection_id
           ),
         {:ok, authorization} <-
           start_member_oauth_authorization(user, workspace, plugin_id, reserved),
         {:ok, recorded} <-
           PluginInstallAttempts.record_reauthorization_locked(
             reserved,
             reserved.generation,
             authorization["state"]
           ) do
      {:ok, recorded, authorization}
    end
  end

  defp begin_member_oauth_unlocked(user, workspace, plugin_id, connection_id) do
    with {:ok, reserved} <-
           PluginInstallAttempts.with_lock(workspace["id"], plugin_id, fn attempt ->
             PluginInstallAttempts.reserve_reauthorization_locked(
               attempt,
               user["id"],
               connection_id
             )
           end),
         {:ok, authorization} <-
           start_member_oauth_authorization(user, workspace, plugin_id, reserved),
         {:ok, recorded} <-
           PluginInstallAttempts.with_lock(workspace["id"], plugin_id, fn attempt ->
             if attempt.initiator_user_id == user["id"] and
                  attempt.operation_data["connection_id"] == connection_id do
               PluginInstallAttempts.record_reauthorization_locked(
                 attempt,
                 reserved.generation,
                 authorization["state"]
               )
             else
               {:error, :stale_plugin_operation}
             end
           end) do
      {:ok, recorded, authorization}
    end
  end

  defp start_member_oauth_authorization(user, workspace, plugin_id, reserved) do
    owner = "comma_user|" <> user["id"]

    SalixWeb.OAuthFlow.start_authorization(
      workspace["salix_tenant_id"],
      workspace["default_group_id"],
      plugin_id,
      %{
        "alias" => CommaWeb.RecommendationPreviewCatalog.binding_alias(plugin_id)
      },
      app_source: %{"kind" => "tenant_oauth_app"},
      baseline: ScopeCatalog.member_baseline_scopes(),
      desired_default: SalixIM.Provider.Lark.Registration.desired_member_scopes(plugin_id),
      fallback_mode: :baseline_cap,
      comma_member: %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
      workspace_name: workspace["name"],
      owner: owner,
      authorized_by: owner,
      comma_operation: %{
        "workspace_id" => workspace["id"],
        "plugin_id" => plugin_id,
        "generation" => reserved.generation,
        "user_id" => user["id"]
      },
      expires_at: DateTime.to_unix(reserved.expires_at, :millisecond)
    )
  end

  defp failed_member_sign_in(plugin, plugin_id, reason) do
    Logger.warning("#{plugin_id} member sign-in not begun: #{inspect(reason)}")

    {:ok,
     registration_result(plugin, %{
       "state" => "failed",
       "step" => "member",
       "error" => member_sign_in_error(reason)
     })}
  end

  # A registration with the organization's app seals its Team Workspace in
  # place of a bot's connect: only that Workspace asks it, with that app.
  # One with a bot's connect is asked with that bot's app, which must still
  # be this Workspace's (`SalixWeb.OAuthFlow`).
  defp ask_member_sign_in(user, session, workspace, plugin_id, sealed, code, meta) do
    with {:ok, plugin} <- installed_plugin(user, session, workspace["id"], plugin_id),
         true <- workspace["owner_user_id"] == user["id"] || {:error, :not_found} do
      app = if team?(workspace) and sealed == workspace["id"], do: :organization, else: sealed
      poll_member_sign_in(user, workspace, plugin_id, plugin, app, code, meta)
    end
  end

  defp poll_member_sign_in(user, workspace, plugin_id, plugin, app, code, meta) do
    poll_opts = [
      requested_scopes: List.wrap(meta["s"]),
      app_unavailable_scopes: List.wrap(meta["u"]),
      app_client_id: meta["c"]
    ]

    answer =
      SalixWeb.OAuthFlow.poll_member_device(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        plugin_id,
        code,
        member_app_source(workspace, user, app),
        %{"user_id" => user["id"], "workspace_id" => workspace["id"]},
        CommaWeb.RecommendationPreviewCatalog.binding_alias(plugin_id),
        poll_opts
      )

    case answer do
      # The Routine finds the new source by its discovery, as after an install.
      {:ok, _completion} ->
        with :ok <- enqueue_recommendation_discovery(user, workspace["id"]) do
          Plugins.settle_install_requests(workspace["id"], plugin_id, user)
          {:ok, install_result(plugin, nil)}
        end

      kind when kind in [:pending, :slow_down] ->
        {:ok,
         registration_result(plugin, %{
           "state" => "waiting",
           "step" => "member",
           "slowDown" => kind == :slow_down,
           "token" => seal_member_sign_in(plugin_id, sealed_app(workspace, app), code, meta)
         })}

      {:error, state} when state in [:denied, :expired] ->
        {:ok,
         registration_result(plugin, %{"state" => Atom.to_string(state), "step" => "member"})}

      {:error, reason} ->
        Logger.warning("#{plugin_id} member sign-in failed: #{inspect(reason)}")

        {:ok,
         registration_result(plugin, %{
           "state" => "failed",
           "step" => "member",
           "error" => member_sign_in_error(reason)
         })}
    end
  end

  defp member_sign_in_error({:device_refused, code}), do: code
  defp member_sign_in_error({_kind, message}) when is_binary(message), do: message
  defp member_sign_in_error(message) when is_binary(message), do: message
  defp member_sign_in_error(_reason), do: "sign_in_unavailable"

  # The app a member signs in with: `:organization` for a Team Workspace whose
  # organization has its own app, else `{:bot, connect}` for the Workspace's
  # own bot. A Team Workspace with neither has none (`:no_member_app`).
  defp member_app(workspace, plugin_id) do
    with {:ok, org_app?} <- org_app?(workspace, plugin_id) do
      if org_app? do
        {:ok, :organization}
      else
        case owner_connect(workspace, plugin_id) do
          {:ok, %{"connect_id" => _} = connect} -> {:ok, {:bot, connect}}
          {:ok, nil} -> if team?(workspace), do: {:error, :no_member_app}, else: :none
          error -> error
        end
      end
    end
  end

  defp sealed_app(workspace, :organization), do: workspace["id"]
  defp sealed_app(_workspace, {:bot, %{"connect_id" => connect_id}}), do: connect_id
  defp sealed_app(_workspace, connect_id) when is_binary(connect_id), do: connect_id

  # The organization's app confirms only the member's own account: the one
  # its directory names for the member's verified email, which their Team
  # binding was claimed with (`SalixWeb.OAuthFlow`).
  defp member_app_source(_workspace, user, :organization),
    do: %{"kind" => "tenant_oauth_app", "member_email" => user["email"]}

  defp member_app_source(workspace, user, {:bot, %{"connect_id" => connect_id}}),
    do: member_app_source(workspace, user, connect_id)

  defp member_app_source(workspace, _user, connect_id),
    do: %{
      "kind" => "lark_im_connect",
      "group_id" => workspace["default_group_id"],
      "connect_id" => connect_id
    }

  defp seal_member_sign_in(plugin_id, connect_id, code, meta),
    do:
      Plug.Crypto.encrypt(registration_secret(), @member_salt, [plugin_id, connect_id, code, meta])

  defp unseal_member_sign_in(sealed) when is_binary(sealed) do
    case Plug.Crypto.decrypt(registration_secret(), @member_salt, sealed,
           max_age: @registration_max_age_s
         ) do
      {:ok, [plugin_id, connect_id, code, meta]}
      when is_binary(plugin_id) and is_binary(connect_id) and is_binary(code) and is_map(meta) ->
        {:ok, plugin_id, connect_id, code, meta}

      {:ok, [plugin_id, connect_id, code]}
      when is_binary(plugin_id) and is_binary(connect_id) and is_binary(code) ->
        {:ok, plugin_id, connect_id, code, %{}}

      _ ->
        :error
    end
  end

  defp ask_scan(workspace, plugin_id, plugin, sealed, connected) do
    with {:ok, domain, code} <- unseal_registration(sealed),
         answer =
           finish_registration(
             plugin_id,
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             domain,
             code,
             owner: true
           ) do
      case answer do
        {:ok, _connect} ->
          connected.()

        {kind, next} when kind in [:pending, :slow_down] ->
          {:ok,
           registration_result(plugin, %{
             "state" => "waiting",
             "slowDown" => kind == :slow_down,
             "token" => seal_registration(next, code)
           })}

        {:error, :denied} ->
          {:ok, registration_result(plugin, %{"state" => "denied"})}

        {:error, :expired} ->
          {:ok, registration_result(plugin, %{"state" => "expired"})}

        {:error, reason} when is_binary(reason) ->
          {:ok, registration_result(plugin, %{"state" => "failed", "error" => reason})}

        {:error, {:bad_request, reason}} ->
          {:ok, registration_result(plugin, %{"state" => "failed", "error" => reason})}

        {:error, _reason} ->
          {:error, :plugins_unavailable}
      end
    else
      :error -> {:ok, registration_result(plugin, %{"state" => "expired"})}
    end
  end

  defp begin_registration("feishu", name, opts),
    do: SalixIM.ProviderConnects.begin_feishu_registration(name, opts)

  defp begin_registration("lark", name, opts),
    do: SalixIM.ProviderConnects.begin_lark_registration(name, opts)

  defp finish_registration("feishu", tenant_id, group_id, domain, code, opts),
    do:
      SalixIM.ProviderConnects.finish_feishu_registration(tenant_id, group_id, domain, code, opts)

  defp finish_registration("lark", tenant_id, group_id, domain, code, opts),
    do: SalixIM.ProviderConnects.finish_lark_registration(tenant_id, group_id, domain, code, opts)

  defp registration_result(plugin, registration),
    do: plugin |> install_result(nil) |> Map.put("registration", registration)

  defp seal_registration(domain, code),
    do: Plug.Crypto.encrypt(registration_secret(), @registration_salt, [domain, code])

  defp unseal_registration(sealed) when is_binary(sealed) do
    case Plug.Crypto.decrypt(registration_secret(), @registration_salt, sealed,
           max_age: @registration_max_age_s
         ) do
      {:ok, [domain, code]} when is_binary(domain) and is_binary(code) -> {:ok, domain, code}
      _ -> :error
    end
  end

  defp unseal_registration(_sealed), do: :error

  defp registration_secret,
    do: Keyword.fetch!(SystemsRuntime.get_env(:comma_core, :auth, []), :secret)

  # A pending check only reads. Provider I/O may outlive a cancellation or a
  # second install, so fence every terminal result before applying it.
  defp verify_install_attempt(user, session, workspace, plugin_id, state) do
    workspace_id = workspace["id"]

    snapshot =
      Repo.get_by(Comma.Data.PluginInstallAttempt,
        workspace_id: workspace_id,
        plugin_id: plugin_id
      )

    if current_install?(snapshot, state) do
      with {:ok, definition} <- plugin_definition(workspace, plugin_id) do
        case authorization_status(workspace, definition, snapshot.provider_state) do
          :pending ->
            pending_install_result(user, session, workspace_id, plugin_id, snapshot)

          {:error, _} ->
            pending_install_result(user, session, workspace_id, plugin_id, snapshot)

          result ->
            PluginInstallAttempts.with_lock(workspace_id, plugin_id, fn attempt ->
              if attempt.generation == snapshot.generation and current_install?(attempt, state) do
                with :ok <- lock_current_owner(user, session, workspace_id, workspace) do
                  finish_install_attempt(
                    user,
                    session,
                    workspace,
                    plugin_id,
                    definition,
                    attempt,
                    result
                  )
                end
              else
                stale_install_result(user, session, workspace_id, plugin_id)
              end
            end)
        end
      end
    else
      stale_install_result(user, session, workspace_id, plugin_id)
    end
  end

  defp current_install?(%{operation_kind: nil} = attempt, state),
    do: PluginInstallAttempts.active?(attempt, state)

  defp current_install?(_, _), do: false

  defp finish_install_attempt(user, session, workspace, plugin_id, definition, attempt, result) do
    workspace_id = workspace["id"]

    case result do
      {:completed, account} ->
        # The opaque install attempt selects this exact account. The
        # provider's group identifier is not a Google or Slack user ID.
        with {:ok, :ok} <-
               record_member_consent(user, session, workspace_id, account) do
          retire_superseded_composio_accounts(workspace, definition, attempt.provider_state)

          with {:ok, refreshed_status} <- get(user, session, workspace_id, plugin_id) do
            continue_install(
              user,
              session,
              workspace_id,
              plugin_id,
              refreshed_status,
              attempt
            )
          end
        end

      :completed ->
        # The consent that just completed is the app's one connection.
        retire_superseded_composio_accounts(workspace, definition, attempt.provider_state)

        with {:ok, refreshed_status} <- get(user, session, workspace_id, plugin_id) do
          continue_install(user, session, workspace_id, plugin_id, refreshed_status, attempt)
        end

      :missing ->
        cancel_install(
          user,
          session,
          workspace_id,
          plugin_id,
          attempt.provider_state,
          attempt
        )
    end
  end

  defp record_member_consent(user, session, workspace_id, account) do
    toolkit = account_toolkit(account)

    if toolkit in ~w(gmail googlecalendar googledrive outlook slack github linear) do
      Comma.MemberSourceConsents.record(user, session, workspace_id, toolkit, account["id"])
    else
      {:ok, :ok}
    end
  end

  defp pending_install_result(user, session, workspace_id, plugin_id, attempt) do
    with {:ok, plugin} <- installed_plugin(user, session, workspace_id, plugin_id) do
      {:ok, install_result(plugin, %{"state" => attempt.authorization_state})}
    end
  end

  defp stale_install_result(user, session, workspace_id, plugin_id) do
    with {:ok, plugin} <- installed_plugin(user, session, workspace_id, plugin_id) do
      {:ok, install_result(plugin, nil)}
    end
  end

  defp cancel_install(
         user,
         session,
         workspace_id,
         plugin_id,
         authorization_state,
         attempt
       ) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, definition} <-
           SalixPlugins.get_definition(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             plugin_id
           ),
         :ok <- cancel_authorization(workspace, definition, authorization_state),
         {:ok, _invalidated} <- PluginInstallAttempts.invalidate_locked(attempt),
         {:ok, plugin} <- Plugins.uninstall(user, session, workspace_id, plugin_id) do
      {:ok, install_result(plugin, nil)}
    end
  end

  defp begin_tracked_authorization(
         user,
         session,
         workspace_id,
         plugin_id,
         attempt
       ) do
    with {:ok, reserved} <- PluginInstallAttempts.reserve_locked(attempt),
         {:ok, authorization} <-
           begin_authorization(user, session, workspace_id, plugin_id),
         {:ok, recorded} <-
           PluginInstallAttempts.record_authorization_locked(
             reserved,
             authorization["state"]
           ) do
      {:ok, Map.put(authorization, "state", recorded.authorization_state)}
    end
  end

  defp cancel_authorization(_workspace, _definition, state)
       when not is_binary(state) or state == "",
       do: :ok

  defp cancel_authorization(workspace, definition, state) do
    composio? =
      definition
      |> get_in(["setup", "connections"])
      |> List.wrap()
      |> Enum.any?(&(&1["kind"] == "composio"))

    # Verification is a read, not a disconnect command. An account can become
    # ACTIVE between provider reads, so even failed attempts leave it intact.
    # Provider accounts are deleted by three owners only: a verified install
    # retires the toolkit's older active accounts
    # (`retire_superseded_composio_accounts/3`), a completed reconnection retires
    # the account its receipt named (`retire_replaced_composio_account/4`), and
    # explicit uninstall deletes every account of the plugin's toolkits.
    if composio?, do: :ok, else: cancel_oauth_state(workspace, definition, state)
  end

  # A Plugin is one connection per app. A fresh Add always obtains fresh
  # consent, and the provider keeps every account that finished it, so the
  # toolkit's earlier active accounts are retired once the new one is verified
  # complete. Only accounts created before the completed one qualify: two
  # completions that share a toolkit then each retire what predates their own
  # account and never each other's. The read is bounded to the group's
  # accounts and the delete verifies ownership. A provider failure here is
  # logged; the install still completes, and the duplicate stays until
  # uninstall deletes the toolkit's accounts. The scope is the completed
  # account's toolkit alone. `connection_to_authorize/2` prefers a toolkit
  # without an active account, but selects the first Composio toolkit when all
  # are active. Google's Gmail-first order keeps already-active googlecalendar
  # accounts out of that fallback. Preserve this ordering: Meet pins those
  # accounts by id.
  # An installation replaces the older connections of the same provider
  # account. Another account of the toolkit, such as a second mailbox, is its
  # own member source and stays.
  defp retire_superseded_composio_accounts(workspace, definition, completed_id) do
    retire_composio_accounts(workspace, definition, completed_id, fn account ->
      toolkit = account_toolkit(account)

      if toolkit in @member_toolkits do
        subject = provider_subject(workspace, toolkit, completed_id)
        subject != nil and provider_subject(workspace, toolkit, account["id"]) == subject
      else
        true
      end
    end)
  end

  defp provider_subject(workspace, toolkit, id) do
    case CommaWeb.RecommendationComposioMemberSource.identify(workspace, toolkit, id) do
      {:ok, %{"subject" => subject}} when is_map(subject) and map_size(subject) > 0 -> subject
      _ -> nil
    end
  end

  # Reconnecting a personal source replaces the one account its receipt named.
  # The toolkit's other active accounts can serve meeting detection (several
  # Calendar accounts by design) or agent-requested connections, so they stay.
  # Never delete a remote account that another member or an active/paused Loop
  # still depends on.
  defp retire_replaced_composio_account(workspace, user_id, definition, completed_id, replaced_id) do
    group_id = workspace["default_group_id"]

    if Comma.MemberSourceConsents.other_member_consented?(workspace["id"], user_id, replaced_id) or
         SalixStore.Loops.composio_account_in_use?(group_id, replaced_id) do
      :ok
    else
      retire_composio_accounts(workspace, definition, completed_id, &(&1["id"] == replaced_id))
    end
  end

  defp retire_composio_accounts(workspace, definition, completed_id, retirable?) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    toolkits =
      definition
      |> get_in(["setup", "connections"])
      |> List.wrap()
      |> Enum.filter(&(&1["kind"] == "composio"))
      |> MapSet.new(& &1["toolkit"])

    if MapSet.size(toolkits) > 0 do
      case Salix.Composio.list_all_group_connected_accounts(tenant_id, group_id) do
        {:ok, accounts} ->
          completed = Enum.find(accounts, &(&1["id"] == completed_id))
          toolkit = completed && account_toolkit(completed)
          completed_at = completed && account_created_at(completed)

          accounts
          |> Enum.filter(fn account ->
            toolkit != nil and completed_at != nil and account["id"] != completed_id and
              account_toolkit(account) == toolkit and active_account?(account) and
              created_before?(account, completed_at) and retirable?.(account)
          end)
          |> Enum.each(fn account ->
            case Salix.Composio.delete_group_connected_account(tenant_id, group_id, account["id"]) do
              :ok ->
                # A retired connection no longer authorizes its items.
                Comma.MemberSourceConsents.forget_connection(workspace["id"], account["id"])

              {:error, reason} ->
                Logger.warning(
                  "plugin connection retire failed: tenant=#{tenant_id} group=#{group_id} " <>
                    "toolkit=#{toolkit} completed=#{completed_id} account=#{account["id"]} " <>
                    inspect(reason)
                )
            end
          end)

        {:error, reason} ->
          Logger.warning(
            "plugin connection retire skipped: tenant=#{tenant_id} group=#{group_id} " <>
              "completed=#{completed_id} #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  defp account_created_at(account) do
    case account["created_at"] do
      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, _offset} -> datetime
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp created_before?(account, %DateTime{} = completed_at) do
    case account_created_at(account) do
      %DateTime{} = created_at -> DateTime.compare(created_at, completed_at) == :lt
      nil -> false
    end
  end

  defp authorization_status(_workspace, _definition, state)
       when not is_binary(state) or state == "",
       do: :missing

  defp authorization_status(workspace, definition, state) do
    allowed_toolkits =
      definition
      |> get_in(["setup", "connections"])
      |> List.wrap()
      |> Enum.filter(&(&1["kind"] == "composio"))
      |> MapSet.new(& &1["toolkit"])

    if MapSet.size(allowed_toolkits) == 0 do
      oauth_authorization_status(workspace, definition, state)
    else
      case Salix.Composio.list_all_group_connected_accounts(
             workspace["salix_tenant_id"],
             workspace["default_group_id"]
           ) do
        {:ok, accounts} ->
          case Enum.find(accounts, &(&1["id"] == state)) do
            nil ->
              :missing

            account ->
              cond do
                not MapSet.member?(allowed_toolkits, account_toolkit(account)) ->
                  :missing

                account["user_id"] != workspace["default_group_id"] ->
                  :missing

                active_account?(account) ->
                  {:completed, account}

                String.upcase(to_string(account["status"])) in SalixStore.Composio.pending_statuses() ->
                  :pending

                true ->
                  :missing
              end
          end

        {:error, _} = error ->
          error
      end
    end
  end

  defp oauth_authorization_status(workspace, definition, state) do
    case SalixStore.OAuth.AuthState.get(state) do
      {:ok, auth} ->
        if auth["tenant"] == workspace["salix_tenant_id"] and
             auth["group_id"] == workspace["default_group_id"] and
             plugin_auth_state?(definition, auth) do
          case auth["status"] do
            "completed" -> :completed
            "failed" -> :missing
            _ -> :pending
          end
        else
          :missing
        end

      {:error, :not_found} ->
        :missing

      {:error, _} = error ->
        error
    end
  end

  defp cancel_oauth_state(workspace, definition, state) do
    case SalixStore.OAuth.AuthState.get(state) do
      {:ok, auth} ->
        if auth["tenant"] == workspace["salix_tenant_id"] and
             auth["group_id"] == workspace["default_group_id"] and
             plugin_auth_state?(definition, auth) do
          SalixStore.OAuth.AuthState.record_failure(state, "cancelled by user")
        else
          {:error, :not_found}
        end

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp plugin_auth_state?(%{"plugin_id" => "x-twitter"}, _auth), do: false

  defp plugin_auth_state?(%{"plugin_id" => plugin_id} = definition, auth)
       when plugin_id in ["lark", "feishu"] do
    (auth["provider"] == plugin_id and
       auth["alias"] == CommaWeb.RecommendationPreviewCatalog.binding_alias(plugin_id)) or
      plugin_connection_auth_state?(definition, auth)
  end

  defp plugin_auth_state?(definition, auth),
    do: plugin_connection_auth_state?(definition, auth)

  defp plugin_connection_auth_state?(definition, auth) do
    connections = get_in(definition, ["setup", "connections"]) |> List.wrap()

    Enum.any?(connections, fn
      %{"kind" => "managed_oauth"} = connection ->
        auth["provider"] == connection["provider"] and
          auth["alias"] == connection["alias"]

      %{"kind" => "native_mcp_oauth"} ->
        auth["provider"] == "mcp" and
          Enum.any?(get_in(definition, ["setup", "mcps"]) || [], fn mcp ->
            case SalixMCP.Store.get_binding(
                   auth["tenant"],
                   auth["group_id"],
                   auth["mcp_binding_id"]
                 ) do
              {:ok, binding} -> binding["mcp_id"] == mcp["mcp_id"]
              _ -> false
            end
          end)

      _connection ->
        false
    end)
  end

  def uninstall(user, session, workspace_id, @colab_plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- maybe_reconcile_colab_state(user, session, workspace),
         :ok <- require_installed(user, session, workspace_id, @colab_plugin_id),
         {:ok, _result} <-
           SalixAgent.Colab.Account.disconnect_all_for_group(
             workspace["salix_tenant_id"],
             workspace["default_group_id"]
           ),
         {:ok, plugin} <- reconcile_group_plugin_state(user, session, workspace) do
      case plugin do
        %{} -> {:ok, plugin}
        nil -> installed_plugin(user, session, workspace_id, @colab_plugin_id)
      end
    end
  end

  def uninstall(user, session, workspace_id, @asc_plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      PluginInstallAttempts.with_lock(workspace_id, @asc_plugin_id, fn attempt ->
        with :ok <- require_installed(user, session, workspace_id, @asc_plugin_id),
             {:ok, _invalidated} <- PluginInstallAttempts.invalidate_locked(attempt),
             {:ok, definition} <-
               SalixPlugins.get_definition(
                 workspace["salix_tenant_id"],
                 workspace["default_group_id"],
                 @asc_plugin_id
               ),
             # Disable plugin FIRST so any in-flight Account.connect racing inside
             # lock_group_exclusive sees PluginStore.enabled? == false and fails closed.
             {:ok, plugin} <- Plugins.uninstall(user, session, workspace_id, @asc_plugin_id),
             :ok <- disconnect_plugin_connections(workspace, definition),
             :ok <- enqueue_recommendation_discovery(user, workspace_id) do
          {:ok, plugin}
        end
      end)
    end
  end

  def uninstall(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      PluginInstallAttempts.with_lock(workspace_id, plugin_id, fn attempt ->
        with :ok <- require_installed(user, session, workspace_id, plugin_id),
             {:ok, _invalidated} <- PluginInstallAttempts.invalidate_locked(attempt),
             {:ok, definition} <-
               SalixPlugins.get_definition(
                 workspace["salix_tenant_id"],
                 workspace["default_group_id"],
                 plugin_id
               ),
             :ok <- disconnect_plugin_connections(workspace, definition),
             {:ok, plugin} <- Plugins.uninstall(user, session, workspace_id, plugin_id),
             :ok <- enqueue_recommendation_discovery(user, workspace_id) do
          {:ok, plugin}
        end
      end)
    end
  end

  @doc """
  The still.fail stations the still.fail plugin connected (one each time it
  was installed and its line pasted into a station's connects), as
  `SalixEnv.StillfailDevices.list/1` says them.
  """
  def stillfail_stations(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- stillfail_workspace(user, session, workspace_id, plugin_id),
         {:ok, stations} <- SalixEnv.StillfailDevices.list(workspace["default_group_id"]) do
      {:ok, %{"stations" => stations}}
    end
  end

  @doc """
  Disconnects one still.fail station: its device and credential go, the
  plugin and the Workspace's other stations stay. Answers those left.
  """
  def disconnect_stillfail_station(user, session, workspace_id, plugin_id, device_id) do
    with {:ok, workspace} <- stillfail_workspace(user, session, workspace_id, plugin_id),
         :ok <- SalixEnv.StillfailDevices.remove(workspace["default_group_id"], device_id) do
      # `SalixStore.StillfailStations.remove_in_group/3` notifies
      # `CommaWeb.HomeMonoidObserver.stillfail_stations_removed/1` after commit,
      # which invalidates the station cache and archives or refreshes `app:monoid`.
      stillfail_stations(user, session, workspace_id, plugin_id)
    end
  end

  defp stillfail_workspace(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id) do
      if Enum.any?(
           get_in(definition, ["setup", "connections"]) || [],
           &(&1["kind"] == "stillfail_connect")
         ),
         do: {:ok, workspace},
         else: {:error, :not_found}
    end
  end

  @doc "An installed plugin's tool groups, each with whether the workspace has it on."
  def tool_groups(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         {:ok, groups} <-
           PluginSetup.tool_groups(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             definition
           ) do
      {:ok, %{"pluginId" => plugin_id, "groups" => groups}}
    end
  end

  @doc """
  Turns one tool group of an installed plugin on or off for the workspace. One
  change at a time per plugin; the MCP's tools are then discovered again.
  """
  def set_tool_group(user, session, workspace_id, plugin_id, tool_group, enabled) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- require_installed(user, session, workspace_id, plugin_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         tenant_id = workspace["salix_tenant_id"],
         group_id = workspace["default_group_id"],
         {:ok, binding_id} <-
           PluginInstallAttempts.with_lock(workspace_id, plugin_id, fn _attempt ->
             PluginSetup.set_tool_group(tenant_id, group_id, definition, tool_group, enabled)
           end) do
      # A failed discovery is the binding's own status; the choice is kept.
      _ = SalixMCP.Gateway.refresh_binding(tenant_id, group_id, binding_id)
      tool_groups(user, session, workspace_id, plugin_id)
    end
  end

  def get(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         :ok <- maybe_reconcile_plugin(user, session, workspace, plugin_id),
         {:ok, definition} <-
           SalixPlugins.get_definition(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             plugin_id
           ) do
      resolved =
        [definition]
        |> PluginSetup.resolve_statuses(
          workspace["salix_tenant_id"],
          workspace["default_group_id"]
        )
        |> List.first()

      {:ok,
       public_status(
         plugin_id,
         definition,
         resolved["setup_status"],
         workspace["salix_tenant_id"],
         workspace["default_group_id"]
       )}
    end
  end

  # Compatibility endpoint for clients that shipped before Install owned the
  # complete setup sequence. New clients never expose this as a separate action.
  def authorize_legacy(user, session, workspace_id, plugin_id) do
    with :ok <- require_installed(user, session, workspace_id, plugin_id) do
      begin_authorization(user, session, workspace_id, plugin_id)
    end
  end

  defp begin_authorization(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, definition} <-
           SalixPlugins.get_definition(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             plugin_id
           ),
         {:ok, connection} <- connection_to_authorize(workspace, definition),
         {:ok, authorization} <- authorize_connection(workspace, plugin_id, connection) do
      {:ok,
       %{
         "authorizationUrl" => authorization["authorization_url"],
         "state" => authorization["state"]
       }}
    end
  end

  defp begin_fresh_install(user, session, workspace_id, plugin_id, status, attempt) do
    with {:ok, plugin} <- Plugins.uninstall(user, session, workspace_id, plugin_id),
         :ok <- require_install_configuration(status),
         {:ok, authorization} <-
           begin_tracked_authorization(user, session, workspace_id, plugin_id, attempt) do
      {:ok, install_result(plugin, authorization)}
    end
  end

  defp continue_install(user, session, workspace_id, plugin_id, status, attempt \\ nil)

  defp continue_install(
         user,
         session,
         workspace_id,
         plugin_id,
         %{"connection" => nil},
         _attempt
       ) do
    with {:ok, plugin} <- Plugins.install(user, session, workspace_id, plugin_id) do
      {:ok, install_result(plugin, nil)}
    end
  end

  defp continue_install(
         user,
         session,
         workspace_id,
         plugin_id,
         %{"connection" => %{"state" => "connected"}},
         attempt
       ) do
    with {:ok, _completed} <- PluginInstallAttempts.complete_locked(attempt),
         {:ok, plugin} <- Plugins.install(user, session, workspace_id, plugin_id),
         :ok <- enqueue_recommendation_discovery(user, workspace_id) do
      {:ok, install_result(plugin, nil)}
    end
  end

  defp continue_install(
         user,
         session,
         workspace_id,
         plugin_id,
         %{"connection" => %{"state" => "unknown"}},
         attempt
       )
       when not is_nil(attempt) do
    pending_install_result(user, session, workspace_id, plugin_id, attempt)
  end

  defp continue_install(user, session, workspace_id, plugin_id, status, attempt) do
    # A previous client may have enabled the plugin before authorization. Make
    # the product state fail closed before starting or retrying authorization.
    with {:ok, plugin} <- Plugins.uninstall(user, session, workspace_id, plugin_id),
         :ok <- require_install_configuration(status),
         {:ok, authorization} <-
           begin_tracked_authorization(user, session, workspace_id, plugin_id, attempt) do
      {:ok, install_result(plugin, authorization)}
    end
  end

  defp enqueue_recommendation_discovery(user, workspace_id, refresh_token \\ nil) do
    case discovery_profile_for_connection(workspace_id, user["id"]) do
      {:ok, profile} ->
        # An actual connection mutation must not reuse a completed periodic
        # discovery job. The install attempt lock admits this completion once.
        %{profile_id: profile.id}
        |> maybe_add_refresh_token(refresh_token)
        |> Comma.Workers.RecommendationSourceSync.new()
        |> then(&Oban.insert(Comma.Oban, &1))
        |> case do
          {:ok, _} -> :ok
        end

      {:error, :not_found} ->
        :ok
    end
  end

  defp discovery_profile_for_connection(workspace_id, user_id) do
    case Comma.Recommendations.get_runtime_profile(workspace_id, user_id) do
      {:ok, profile} ->
        {:ok, profile}

      {:error, :not_found} ->
        if calendar_binding_present?(workspace_id, user_id) do
          Comma.Recommendations.ensure_runtime_profile(workspace_id, user_id)
        else
          {:error, :not_found}
        end
    end
  end

  defp calendar_binding_present?(workspace_id, user_id)
       when is_binary(workspace_id) and is_binary(user_id) do
    Enum.any?(~w(googlecalendar outlook), fn toolkit ->
      Comma.MemberSourceConsents.toolkit_bindings(workspace_id, user_id, toolkit) != []
    end)
  end

  defp calendar_binding_present?(_workspace_id, _user_id), do: false

  defp maybe_add_refresh_token(args, nil), do: args
  defp maybe_add_refresh_token(args, token), do: Map.put(args, :refresh_token, token)

  defp require_install_configuration(%{"configuration" => %{"status" => "required"}}),
    do: {:error, {:precondition_failed, "plugin installation is not configured"}}

  defp require_install_configuration(_status), do: :ok

  defp require_installed(user, session, workspace_id, plugin_id) do
    with {:ok, plugins} <- Plugins.list(user, session, workspace_id),
         %{"installed" => true} <- Enum.find(plugins, &(&1["id"] == plugin_id)) do
      :ok
    else
      nil -> {:error, :not_found}
      %{} -> {:error, {:bad_request, "install the plugin before connecting it"}}
      {:error, _} = error -> error
    end
  end

  defp installed_plugin(user, session, workspace_id, plugin_id) do
    with {:ok, plugins} <- Plugins.list(user, session, workspace_id),
         plugin when not is_nil(plugin) <- Enum.find(plugins, &(&1["id"] == plugin_id)) do
      {:ok, plugin}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp install_result(plugin, authorization) do
    %{"plugin" => plugin, "authorization" => authorization}
  end

  # A device_client plugin (the Mac apps) runs in the Comma desktop app on the
  # installing member's own Mac: the app installs it with its device id, and the
  # binding answers only that member. Installing again moves it to the device the
  # request names, and rediscovers the tools after the user changed the switches.
  defp device_client_plugin?(user, session, workspace_id, plugin_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, definition} <- plugin_definition(workspace, plugin_id) do
      definition
      |> get_in(["setup", "connections"])
      |> List.wrap()
      |> Enum.any?(&(&1["kind"] == "device_client"))
    else
      _ -> false
    end
  end

  # Installing a device-local plugin requires `:local_computers`; removing stays open.
  defp install_on_device(user, session, workspace_id, plugin_id, device_id) do
    with {:ok, workspace} <-
           Workspaces.authorize_capability(user, session, workspace_id, :local_computers),
         {:ok, definition} <- plugin_definition(workspace, plugin_id),
         {:ok, runtime_id} <- owned_device_runtime(workspace, device_id, user["id"]),
         {:ok, %{"bindings" => bindings}} <-
           PluginSetup.connect_device(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             definition,
             runtime_id,
             user["id"]
           ),
         {:ok, installed} <- Plugins.install(user, session, workspace_id, plugin_id) do
      # A Mac that is asleep shows as offline in the binding's status; the
      # install itself stands.
      Enum.each(bindings, fn binding ->
        SalixMCP.Gateway.refresh_binding(
          workspace["salix_tenant_id"],
          workspace["default_group_id"],
          binding["binding_id"]
        )
      end)

      {:ok, install_result(installed, nil)}
    end
  end

  # The device's own Connector is its runtime for MCPs the desktop app serves.
  defp owned_device_runtime(workspace, device_id, user_id) when is_binary(device_id) do
    case SalixEnv.Registry.get_device(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           String.trim(device_id)
         ) do
      {:ok, device} ->
        owner = device["owner_user_id"] || get_in(device, ["meta", "owner_user_id"])

        if is_binary(owner) and owner == user_id,
          do:
            {:ok,
             SalixStore.RuntimeIds.device_runtime_id(device["device_id"], "connector", "default")},
          else: {:error, :forbidden}

      _ ->
        {:error, {:bad_request, "this device is not connected to the workspace"}}
    end
  end

  defp owned_device_runtime(_workspace, _device_id, _user_id),
    do: {:error, {:bad_request, "install this plugin from the Comma desktop app on your Mac"}}

  defp disconnect_plugin_connections(workspace, definition) do
    connections = get_in(definition, ["setup", "connections"]) |> List.wrap()

    with :ok <- disconnect_lark_connects(workspace, definition),
         :ok <- disconnect_asc_account(workspace, definition),
         :ok <- disconnect_composio_connections(workspace, connections),
         :ok <- disconnect_managed_oauth_connections(workspace, connections),
         :ok <- disconnect_api_key_connections(workspace, definition, connections),
         :ok <- disconnect_stillfail(workspace, connections),
         :ok <- disconnect_device_client_connections(workspace, definition, connections),
         :ok <- disconnect_native_mcp_connections(workspace, definition, connections) do
      # A disconnected grant keeps no pooled member items: Composio accounts by
      # toolkit, managed OAuth grants by provider (the Routine toolkit name).
      Comma.MemberSourceConsents.forget_toolkits(
        workspace["id"],
        Enum.flat_map(connections, fn
          %{"kind" => "composio", "toolkit" => toolkit} when is_binary(toolkit) ->
            [toolkit]

          %{"kind" => "managed_oauth", "provider" => provider} when is_binary(provider) ->
            [provider]

          # The member's own Lark or Feishu sign-in goes with its bot.
          %{"kind" => "im_connect", "provider" => provider} when provider in ~w(lark feishu) ->
            [provider]

          _ ->
            []
        end)
      )
    end
  end

  # Removing Lark or Feishu retires the bots its scans connected to the
  # Workspace. The apps stay in the member's tenant for them to delete there.
  # A scanned Feishu connect owns its App Secret; one made before that kept it
  # as the Workspace's tenant Feishu app, which goes with its connect.
  defp disconnect_lark_connects(workspace, %{"plugin_id" => provider})
       when provider in ["lark", "feishu"] do
    with {:ok, connects} <-
           SalixIM.ProviderConnects.list_group_im_connects(
             workspace["default_group_id"],
             provider
           ),
         :ok <- retire_connects(workspace, connects),
         :ok <- delete_member_sign_ins(workspace, provider) do
      if provider == "feishu",
        do: delete_scanned_tenant_app(workspace["salix_tenant_id"], connects),
        else: :ok
    end
  end

  defp disconnect_lark_connects(_workspace, _definition), do: :ok

  defp disconnect_asc_account(workspace, %{"plugin_id" => @asc_plugin_id}) do
    case asc_account_mod().disconnect(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           []
         ) do
      :ok -> :ok
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp disconnect_asc_account(_workspace, _definition), do: :ok

  defp asc_account_mod,
    do: SystemsRuntime.get_env(:salix_agent, :asc_account_mod, SalixAgent.AppStoreConnect.Account)

  # The member's sign-in made with the bot's app ends with the app's connect.
  defp delete_member_sign_ins(workspace, provider) do
    alias_name = CommaWeb.RecommendationPreviewCatalog.binding_alias(provider)

    workspace["default_group_id"]
    |> OAuthBindings.list()
    |> Enum.filter(&(&1["provider"] == provider and &1["alias"] == alias_name))
    |> Enum.reduce_while(:ok, fn binding, :ok ->
      case SalixWeb.OAuthFlow.delete_binding(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             binding["binding_id"]
           ) do
        result when result in [:ok, {:error, :not_found}] -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, :plugins_unavailable}}
      end
    end)
  end

  # Only the scanned connects' own apps go: the tenant's other Feishu apps
  # (a Workspace's or a department's) stay.
  defp delete_scanned_tenant_app(tenant_id, connects) do
    connects
    |> Enum.map(& &1["app_id"])
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
    |> Enum.reduce_while(:ok, fn app_id, :ok ->
      case SalixIM.Ports.ProviderAppStore.delete_feishu_tenant_app(tenant_id, app_id) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp retire_connects(workspace, connects) do
    Enum.reduce_while(connects, :ok, fn connect, :ok ->
      case SalixIM.ProviderConnects.delete_im_connect(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             connect["connect_id"]
           ) do
        result when result in [:ok, {:error, :not_found}] -> {:cont, :ok}
        {:ok, _retired} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Removing a device_client plugin disconnects the Mac: its binding goes. The
  # switches stay on the Mac for the next install.
  defp disconnect_device_client_connections(workspace, definition, connections) do
    ids = for %{"kind" => "device_client", "id" => id} <- connections, do: id

    definition
    |> get_in(["setup", "mcps"])
    |> List.wrap()
    |> Enum.filter(fn mcp -> Enum.any?(mcp["auth_refs"] || [], &(&1 in ids)) end)
    |> Enum.reduce_while(:ok, fn mcp, :ok ->
      mcp_id = mcp["mcp_id"]

      case SalixMCP.Store.find_binding_by_alias(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             mcp["alias"]
           ) do
        {:ok, %{"mcp_id" => ^mcp_id, "binding_id" => binding_id}} ->
          case SalixMCP.Gateway.delete_binding(
                 workspace["salix_tenant_id"],
                 workspace["default_group_id"],
                 binding_id
               ) do
            :ok -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  # Uninstalling still.fail removes the Group's still.fail stations (the
  # devices its installs made), and with them their credentials.
  defp disconnect_stillfail(workspace, connections) do
    if Enum.any?(connections, &(&1["kind"] == "stillfail_connect")) do
      case SalixEnv.StillfailDevices.remove_all(workspace["default_group_id"]) do
        :ok ->
          # Synchronous fallback for environments where `HomeMonoidObserver` is
          # disabled (e.g. test nodes); no-op if the removal observer already archived it.
          group_id = workspace["default_group_id"]
          _ = Comma.HomeOnboarding.cleanup_monoid_if_disconnected(group_id)
          :ok

        other ->
          other
      end
    else
      :ok
    end
  end

  # A key's binding goes with the plugin; so does a binding each person signs
  # in to themselves, with every person's sign-in (SalixMCP.Gateway.delete_binding/3).
  defp disconnect_api_key_connections(workspace, definition, connections) do
    ids =
      for %{"kind" => kind, "id" => id} <- connections,
          kind in ~w(mcp_api_key requester_mcp_oauth),
          do: id

    mcps = get_in(definition, ["setup", "mcps"]) || []

    mcps
    |> Enum.filter(fn mcp -> Enum.any?(mcp["auth_refs"] || [], &(&1 in ids)) end)
    |> Enum.reduce_while(:ok, fn mcp, :ok ->
      case SalixMCP.Store.find_binding_by_alias(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             mcp["alias"]
           ) do
        {:ok, binding} ->
          if binding["mcp_id"] == mcp["mcp_id"] and
               binding["target_ref"] == mcp["target_ref"] do
            case SalixMCP.Gateway.delete_binding(
                   workspace["salix_tenant_id"],
                   workspace["default_group_id"],
                   binding["binding_id"]
                 ) do
              :ok -> {:cont, :ok}
              {:error, _} = error -> {:halt, error}
            end
          else
            {:cont, :ok}
          end

        {:error, :not_found} ->
          {:cont, :ok}
      end
    end)
  end

  defp disconnect_composio_connections(workspace, connections) do
    toolkits =
      connections
      |> Enum.filter(&(&1["kind"] == "composio"))
      |> MapSet.new(& &1["toolkit"])

    if MapSet.size(toolkits) == 0 do
      :ok
    else
      with {:ok, accounts} <-
             Salix.Composio.list_all_group_connected_accounts(
               workspace["salix_tenant_id"],
               workspace["default_group_id"]
             ) do
        accounts
        |> Enum.filter(&(account_toolkit(&1) in toolkits))
        |> Enum.reduce_while(:ok, fn account, :ok ->
          case Salix.Composio.delete_group_connected_account(
                 workspace["salix_tenant_id"],
                 workspace["default_group_id"],
                 account["id"]
               ) do
            :ok ->
              :ok = Comma.MemberSourceConsents.forget_connection(workspace["id"], account["id"])
              {:cont, :ok}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
        end)
      end
    end
  end

  defp disconnect_managed_oauth_connections(workspace, connections) do
    managed =
      Enum.filter(
        connections,
        &(&1["kind"] == "managed_oauth" and &1["disconnect_on_uninstall"] != false)
      )

    workspace["default_group_id"]
    |> OAuthBindings.list()
    |> Enum.filter(fn binding ->
      Enum.any?(managed, fn connection ->
        binding["provider"] == connection["provider"] and
          binding["alias"] == connection["alias"]
      end)
    end)
    |> Enum.reduce_while(:ok, fn binding, :ok ->
      case SalixWeb.OAuthFlow.delete_binding(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             binding["binding_id"]
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp disconnect_native_mcp_connections(workspace, definition, connections) do
    native_ids =
      connections
      |> Enum.filter(&(&1["kind"] == "native_mcp_oauth"))
      |> MapSet.new(& &1["id"])

    aliases =
      definition
      |> get_in(["setup", "mcps"])
      |> List.wrap()
      |> Enum.filter(fn mcp ->
        mcp
        |> Map.get("auth_refs", [])
        |> List.wrap()
        |> Enum.any?(&MapSet.member?(native_ids, &1))
      end)
      |> MapSet.new(& &1["alias"])

    workspace["salix_tenant_id"]
    |> SalixMCP.Store.list_group_bindings(
      workspace["default_group_id"],
      include_disabled: true
    )
    |> Enum.filter(&MapSet.member?(aliases, &1["alias"]))
    |> Enum.reduce_while(:ok, fn binding, :ok ->
      case Salix.Control.RemoteMCPOAuth.disconnect(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             binding["binding_id"]
           ) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp connection_to_authorize(
         workspace,
         %{"setup" => %{"required_connections" => ids}} = definition
       )
       when is_list(ids) and ids != [] do
    resolved =
      [definition]
      |> PluginSetup.resolve_statuses(workspace["salix_tenant_id"], workspace["default_group_id"])
      |> List.first()

    states = get_in(resolved, ["setup_status", "connections"])
    connections = get_in(definition, ["setup", "connections"])

    id =
      Enum.find(ids, fn id ->
        not Enum.any?(states, &(&1["id"] == id and &1["state"] == "connected"))
      end) || hd(ids)

    {:ok, Enum.find(connections, &(&1["id"] == id))}
  end

  defp connection_to_authorize(workspace, %{"setup" => setup} = definition)
       when is_map(setup) do
    composio = Enum.filter(setup["connections"] || [], &(&1["kind"] == "composio"))

    if composio == [] do
      preferred_connection(definition, workspace["default_group_id"])
    else
      case Salix.Composio.list_all_group_connected_accounts(
             workspace["salix_tenant_id"],
             workspace["default_group_id"]
           ) do
        {:ok, accounts} ->
          case Enum.find(composio, fn connection ->
                 not Enum.any?(accounts, fn account ->
                   account_toolkit(account) == connection["toolkit"] and
                     active_account?(account)
                 end)
               end) do
            nil -> {:ok, hd(composio)}
            connection -> {:ok, connection}
          end

        {:error, :not_configured} ->
          {:ok, hd(composio)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp connection_to_authorize(_workspace, definition), do: preferred_connection(definition)

  defp authorize_connection(workspace, plugin_id, connection, opts \\ [])

  defp authorize_connection(workspace, _plugin_id, %{"kind" => "composio"} = connection, _opts) do
    case Salix.Composio.create_group_connect_link(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           connection["toolkit"],
           %{}
         ) do
      {:ok, link} ->
        {:ok,
         %{
           "authorization_url" => link["redirect_url"],
           "state" => link["connected_account_id"] || connection["id"]
         }}

      {:error, :not_configured} ->
        {:error, {:precondition_failed, "Composio must be configured by an administrator"}}

      other ->
        other
    end
  end

  defp authorize_connection(workspace, plugin_id, connection, opts) do
    with {:ok, %{"connection" => prepared, "bindings" => bindings}} <-
           SalixPlugins.prepare_group_setup(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             plugin_id,
             connection["id"]
           ) do
      start_authorization(workspace, prepared, bindings, opts)
    end
  end

  defp start_authorization(workspace, %{"kind" => "managed_oauth"} = connection, bindings, opts) do
    SalixWeb.OAuthFlow.start_authorization(
      workspace["salix_tenant_id"],
      workspace["default_group_id"],
      connection["provider"],
      %{
        "alias" => connection["alias"],
        "scopes" => connection["scopes"] || []
      },
      comma_member: %{
        "user_id" => workspace["owner_user_id"],
        "workspace_id" => workspace["id"]
      },
      comma_operation: Keyword.get(opts, :comma_operation),
      mcp_binding_ids: Enum.map(bindings, & &1["binding_id"]),
      expires_at: Keyword.get(opts, :expires_at)
    )
  end

  defp start_authorization(
         workspace,
         %{"kind" => "native_mcp_oauth"},
         [%{"binding_id" => binding_id} | _rest],
         opts
       ) do
    case Salix.Control.RemoteMCPOAuth.start_authorization(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           binding_id,
           %{
             "comma_operation" => Keyword.get(opts, :comma_operation),
             "expires_at" => Keyword.get(opts, :expires_at)
           }
         ) do
      {:error, {:missing_oauth_client, message}} ->
        {:error, {:precondition_failed, message}}

      result ->
        result
    end
  end

  defp start_authorization(_workspace, %{"kind" => "native_mcp_oauth"}, _bindings, _opts),
    do: {:error, {:bad_request, "the plugin has no MCP binding to authorize"}}

  defp start_authorization(_workspace, _connection, _bindings, _opts),
    do: {:error, {:bad_request, "this plugin connection is not available in Comma yet"}}

  defp preferred_connection(%{"setup" => setup}) when is_map(setup) do
    connections = setup["connections"] || []
    referenced_ids = referenced_oauth_connection_ids(setup)

    connection =
      Enum.find(connections, &(&1["kind"] == "composio")) ||
        Enum.find(connections, &legacy_connection?(&1, referenced_ids)) ||
        Enum.find(
          connections,
          &(&1["id"] == setup["default_connection"] and
              &1["kind"] in @legacy_connection_kinds)
        ) ||
        Enum.find(connections, &(&1["kind"] in @legacy_connection_kinds))

    if connection,
      do: {:ok, connection},
      else: {:error, {:bad_request, "this plugin has no connectable data source"}}
  end

  defp preferred_connection(_definition),
    do: {:error, {:bad_request, "this plugin has no connectable data source"}}

  defp preferred_connection(%{"plugin_id" => "x-twitter"} = definition, _group_id),
    do: {:ok, Enum.find(get_in(definition, ["setup", "connections"]), &(&1["id"] == "x-api-key"))}

  # A plugin whose default connection is a user key connects with that key.
  defp preferred_connection(%{"setup" => %{"default_connection" => id} = setup}, _group_id)
       when is_binary(id) and id != "" do
    case Enum.find(setup["connections"] || [], &(&1["id"] == id)) do
      %{"kind" => kind} = connection
      when kind in ~w(mcp_api_key stillfail_connect oauth_code_paste) ->
        {:ok, connection}

      _other ->
        preferred_connection(%{"setup" => setup})
    end
  end

  defp preferred_connection(definition, _group_id), do: preferred_connection(definition)

  defp legacy_connection?(connection, referenced_ids) do
    connection["kind"] in @legacy_connection_kinds and connection["id"] in referenced_ids
  end

  defp referenced_oauth_connection_ids(setup) do
    setup
    |> Map.get("mcps", [])
    |> Enum.flat_map(&List.wrap(&1["auth_refs"]))
    |> Enum.uniq()
  end

  defp public_status(
         plugin_id,
         %{"setup" => %{"required_connections" => ids}} = definition,
         %{"connections" => states},
         tenant_id,
         _group_id
       )
       when is_list(ids) and ids != [] do
    required = Enum.map(ids, fn id -> Enum.find(states, &(&1["id"] == id)) end)
    next = Enum.find(required, &(&1["state"] != "connected")) || hd(required)
    definitions = get_in(definition, ["setup", "connections"])

    configurations =
      Enum.map(ids, fn id ->
        public_configuration(tenant_id, Enum.find(definitions, &(&1["id"] == id)))
      end)

    configuration =
      Enum.find(configurations, &(&1["status"] == "required")) ||
        Enum.find(configurations, &(&1["status"] == "unknown")) ||
        public_configuration(tenant_id, Enum.find(definitions, &(&1["id"] == next["id"])))

    %{
      "pluginId" => plugin_id,
      "connection" => public_connection(next),
      "configuration" => configuration
    }
  end

  defp public_status(
         plugin_id,
         definition,
         %{"connections" => connections},
         tenant_id,
         group_id
       ) do
    {connection, configuration} =
      case preferred_connection(definition, group_id) do
        {:ok, %{"kind" => "composio"} = preferred} ->
          composio =
            definition
            |> get_in(["setup", "connections"])
            |> List.wrap()
            |> Enum.filter(&(&1["kind"] == "composio" and &1["personal_optional"] != true))

          composio_public_status(tenant_id, group_id, definition, preferred, composio)

        {:ok, preferred} ->
          resolved = Enum.find(connections, &(&1["id"] == preferred["id"]))
          {resolved, public_configuration(tenant_id, preferred)}

        {:error, _reason} ->
          {nil, nil}
      end

    %{
      "pluginId" => plugin_id,
      "connection" => public_connection(connection),
      "configuration" => configuration
    }
  end

  defp public_status(plugin_id, _definition, _setup, _tenant_id, _group_id),
    do: %{"pluginId" => plugin_id, "connection" => nil, "configuration" => nil}

  defp composio_public_status(tenant_id, group_id, definition, connection, connections) do
    case Salix.Composio.list_all_group_connected_accounts(tenant_id, group_id) do
      {:ok, accounts} ->
        connected_toolkits =
          accounts
          |> Enum.filter(&active_account?/1)
          |> MapSet.new(&account_toolkit/1)

        expected_toolkits = MapSet.new(connections, & &1["toolkit"])

        state =
          if MapSet.subset?(expected_toolkits, connected_toolkits),
            do: "connected",
            else: "not_connected"

        {connection
         |> Map.put("label", composio_label(definition, connections, connection))
         |> Map.put("state", state), composio_configuration("ready")}

      {:error, :not_configured} ->
        {connection
         |> Map.put("label", composio_label(definition, connections, connection))
         |> Map.put("state", "not_connected"), composio_configuration("required")}

      {:error, _reason} ->
        {connection
         |> Map.put("label", composio_label(definition, connections, connection))
         |> Map.put("state", "unknown"), composio_configuration("unknown")}
    end
  end

  defp composio_label(definition, [_first, _second | _rest], _connection),
    do: "#{definition["name"]} via Composio"

  defp composio_label(_definition, _connections, connection), do: connection["label"]

  defp account_toolkit(account),
    do: get_in(account, ["toolkit", "slug"]) || account["toolkit_slug"] || account["toolkit"]

  defp active_account?(account) when is_map(account),
    do: String.upcase(to_string(account["status"] || "")) == SalixStore.Composio.active_status()

  defp active_account?(_account), do: false

  defp composio_configuration(status) do
    %{
      "status" => status,
      "provider" => "composio",
      "requiredFields" => ["apiKey"],
      "url" => composio_settings_url()
    }
  end

  defp public_configuration(tenant_id, %{
         "kind" => "managed_oauth",
         "provider" => provider
       }) do
    status =
      case OAuthApps.get(tenant_id, provider) do
        {:ok, _app} -> "ready"
        {:error, :not_configured} -> "required"
        {:error, _reason} -> "unknown"
      end

    %{
      "status" => status,
      "provider" => provider,
      "requiredFields" => ["clientId", "clientSecret"],
      "url" => oauth_settings_url()
    }
  end

  defp public_configuration(_tenant_id, %{"kind" => "native_mcp_oauth"}) do
    %{
      "status" => "automatic",
      "provider" => "remote_mcp",
      "requiredFields" => [],
      "url" => oauth_settings_url()
    }
  end

  defp public_configuration(_tenant_id, _connection), do: nil

  defp composio_settings_url do
    String.trim_trailing(SalixWeb.Application.public_base_url(), "/") <> "/dash/composio"
  end

  defp oauth_settings_url do
    String.trim_trailing(SalixWeb.Application.public_base_url(), "/") <> "/dash/oauth"
  end

  defp public_connection(connection) when is_map(connection) do
    Map.take(connection, ~w(id kind label state))
  end

  defp public_connection(_connection), do: nil

  # ---- Google Colab (oauth_code_paste, lock-outside-HTTP, two-phase commit-ordered reconciler) ----

  @doc false
  def maybe_reconcile_workspace_colab(user, session, workspace_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      maybe_reconcile_colab_state(user, session, workspace)
    end
  end

  @doc false
  def install_legacy_colab(user, session, workspace_id) do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      tenant_id = workspace["salix_tenant_id"]
      group_id = workspace["default_group_id"]

      phase_a =
        PluginInstallAttempts.with_lock_rollback(workspace_id, @colab_plugin_id, fn attempt ->
          with true <- SalixAgent.Colab.Account.has_active_account?(tenant_id, group_id),
               {:ok,
                %{
                  generation: generation,
                  desired_state: "installed",
                  plugin_synced_generation: synced
                }} <- SalixAgent.Colab.Account.get_group_install_state(tenant_id, group_id) do
            if synced >= generation do
              with {:ok, plugin} <-
                     installed_plugin(user, session, workspace_id, @colab_plugin_id) do
                {:ok, {:already_synced, plugin}}
              end
            else
              with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt),
                   {:ok, plugin} <-
                     Plugins.install_record_only(user, session, workspace_id, @colab_plugin_id) do
                {:ok, {:needs_phase_b, generation, plugin}}
              end
            end
          else
            false ->
              {:error, {:precondition_failed, "Connect a Google Colab account first."}}

            {:ok, _other} ->
              {:error, {:precondition_failed, "Connect a Google Colab account first."}}

            {:error, reason} ->
              {:error, reason}
          end
        end)

      case phase_a do
        {:ok, {:already_synced, plugin}} ->
          {:ok, plugin}

        {:ok, {:needs_phase_b, generation, plugin}} ->
          with :ok <-
                 SalixAgent.Colab.Account.settle_install_cards_if_generation_current(
                   tenant_id,
                   group_id,
                   generation
                 ),
               :ok <-
                 SalixAgent.Colab.Account.mark_plugin_synced(
                   tenant_id,
                   group_id,
                   generation,
                   "installed"
                 ) do
            {:ok, plugin}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc false
  def reconcile_workspace_colab_state_system(workspace) when is_map(workspace) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    workspace_id = workspace["id"]

    phase_a =
      PluginInstallAttempts.with_lock_rollback(workspace_id, @colab_plugin_id, fn attempt ->
        case SalixAgent.Colab.Account.get_group_install_state(tenant_id, group_id) do
          {:ok, nil} ->
            {:ok, :no_state}

          {:ok,
           %{
             generation: generation,
             desired_state: desired_state,
             plugin_synced_generation: synced
           }}
          when synced >= generation ->
            {:ok, {:already_synced, desired_state}}

          {:ok, %{generation: generation, desired_state: "installed"}} ->
            with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt),
                 {:ok, _enablement} <-
                   PluginStore.enable_group(tenant_id, group_id, @colab_plugin_id),
                 :ok <- PluginInstallations.mark_installed(workspace_id, @colab_plugin_id) do
              {:ok, {:needs_phase_b, generation, "installed"}}
            end

          {:ok, %{generation: generation, desired_state: "uninstalled"}} ->
            with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt),
                 {:ok, _enablement} <-
                   PluginStore.disable_group(tenant_id, group_id, @colab_plugin_id),
                 :ok <- PluginInstallations.mark_uninstalled(workspace_id, @colab_plugin_id) do
              {:ok, {:needs_phase_b, generation, "uninstalled"}}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)

    case phase_a do
      {:ok, :no_state} ->
        {:ok, :no_state}

      {:ok, {:already_synced, desired_state}} ->
        {:ok, {:already_synced, desired_state}}

      {:ok, {:needs_phase_b, generation, "installed"}} ->
        with :ok <-
               SalixAgent.Colab.Account.settle_install_cards_if_generation_current(
                 tenant_id,
                 group_id,
                 generation
               ),
             :ok <-
               SalixAgent.Colab.Account.mark_plugin_synced(
                 tenant_id,
                 group_id,
                 generation,
                 "installed"
               ) do
          {:ok, {:reconciled, generation, "installed"}}
        end

      {:ok, {:needs_phase_b, generation, "uninstalled"}} ->
        with :ok <- maybe_enqueue_recommendation_discovery_for_owner(workspace),
             :ok <-
               SalixAgent.Colab.Account.mark_plugin_synced(
                 tenant_id,
                 group_id,
                 generation,
                 "uninstalled"
               ) do
          {:ok, {:reconciled, generation, "uninstalled"}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_enqueue_recommendation_discovery_for_owner(%{
         "id" => workspace_id,
         "owner_user_id" => owner_user_id
       })
       when is_binary(owner_user_id) and owner_user_id != "" do
    enqueue_recommendation_discovery(%{"id" => owner_user_id}, workspace_id)
  end

  defp maybe_enqueue_recommendation_discovery_for_owner(_workspace), do: :ok

  @doc false
  def reconcile_group_plugin_state(user, session, workspace) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    workspace_id = workspace["id"]

    phase_a =
      PluginInstallAttempts.with_lock_rollback(workspace_id, @colab_plugin_id, fn attempt ->
        case SalixAgent.Colab.Account.get_group_install_state(tenant_id, group_id) do
          {:ok, nil} ->
            {:ok, :no_state}

          {:ok,
           %{
             generation: generation,
             desired_state: desired_state,
             plugin_synced_generation: synced
           }}
          when synced >= generation ->
            with {:ok, plugin} <- installed_plugin(user, session, workspace_id, @colab_plugin_id) do
              {:ok, {:already_synced, desired_state, plugin}}
            end

          {:ok, %{generation: generation, desired_state: "installed"}} ->
            with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt),
                 {:ok, plugin} <-
                   Plugins.install_record_only(user, session, workspace_id, @colab_plugin_id) do
              {:ok, {:needs_phase_b, generation, "installed", plugin}}
            end

          {:ok, %{generation: generation, desired_state: "uninstalled"}} ->
            with {:ok, _} <- PluginInstallAttempts.invalidate_locked(attempt),
                 {:ok, plugin} <-
                   Plugins.uninstall_record_only(user, session, workspace_id, @colab_plugin_id) do
              {:ok, {:needs_phase_b, generation, "uninstalled", plugin}}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end)

    case phase_a do
      {:ok, :no_state} ->
        {:ok, nil}

      {:ok, {:already_synced, _desired_state, plugin}} ->
        {:ok, plugin}

      {:ok, {:needs_phase_b, generation, "installed", plugin}} ->
        with :ok <-
               SalixAgent.Colab.Account.settle_install_cards_if_generation_current(
                 tenant_id,
                 group_id,
                 generation
               ),
             :ok <-
               SalixAgent.Colab.Account.mark_plugin_synced(
                 tenant_id,
                 group_id,
                 generation,
                 "installed"
               ) do
          {:ok, plugin}
        end

      {:ok, {:needs_phase_b, generation, "uninstalled", plugin}} ->
        with :ok <- enqueue_recommendation_discovery(user, workspace_id),
             :ok <-
               SalixAgent.Colab.Account.mark_plugin_synced(
                 tenant_id,
                 group_id,
                 generation,
                 "uninstalled"
               ) do
          {:ok, plugin}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_reconcile_plugin(user, session, workspace, @colab_plugin_id),
    do: maybe_reconcile_colab_state(user, session, workspace)

  defp maybe_reconcile_plugin(_user, _session, _workspace, _plugin_id), do: :ok

  defp maybe_reconcile_colab_state(user, session, workspace) do
    case SalixAgent.Colab.Account.get_group_install_state(
           workspace["salix_tenant_id"],
           workspace["default_group_id"]
         ) do
      {:ok, %{generation: generation, plugin_synced_generation: synced}}
      when synced < generation ->
        case reconcile_group_plugin_state(user, session, workspace) do
          {:ok, _plugin} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp install_colab(user, session, workspace, opts) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    workspace_id = workspace["id"]

    with :ok <- maybe_reconcile_colab_state(user, session, workspace) do
      if Map.has_key?(opts, "config_values") do
        pasted_input = get_in(opts, ["config_values", "GOOGLE_COLAB_AUTH_CODE"])
        attempt_id = opts["attempt_id"]

        case SalixAgent.Colab.Account.complete_oauth_attempt(
               tenant_id,
               group_id,
               user["id"],
               attempt_id,
               pasted_input,
               operation: :install
             ) do
          {:ok, _receipt} ->
            with {:ok, plugin} <- reconcile_group_plugin_state(user, session, workspace),
                 {:ok, plugin} <-
                   if(is_map(plugin),
                     do: {:ok, plugin},
                     else: installed_plugin(user, session, workspace_id, @colab_plugin_id)
                   ) do
              {:ok, install_result(plugin, nil)}
            end

          {:retry_with_fresh_attempt, fresh, reason} ->
            with {:ok, plugin} <- installed_plugin(user, session, workspace_id, @colab_plugin_id) do
              {:ok, colab_configuration_result(user, plugin, fresh, reason)}
            end

          {:error, reason} ->
            {:error, reason}
        end
      else
        with {:ok, plugin} <- installed_plugin(user, session, workspace_id, @colab_plugin_id) do
          if opts["mode"] != "add_account" and plugin["installed"] == true and
               SalixAgent.Colab.Account.connection_state(tenant_id, group_id) == "connected" do
            {:ok, install_result(plugin, nil)}
          else
            case SalixAgent.Colab.Account.start_oauth_attempt(
                   tenant_id,
                   group_id,
                   user["id"],
                   operation: :install,
                   mode: opts["mode"]
                 ) do
              {:ok, attempt} ->
                {:ok, colab_configuration_result(user, plugin, attempt, nil)}

              {:error, reason} ->
                {:error, reason}
            end
          end
        end
      end
    end
  end

  defp reauthorize_colab(user, session, workspace, opts) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    workspace_id = workspace["id"]
    binding_id = opts["binding_id"]

    if Map.has_key?(opts, "config_values") do
      pasted_input = get_in(opts, ["config_values", "GOOGLE_COLAB_AUTH_CODE"])
      attempt_id = opts["attempt_id"]

      case SalixAgent.Colab.Account.complete_oauth_attempt(
             tenant_id,
             group_id,
             user["id"],
             attempt_id,
             pasted_input,
             operation: :reconnect,
             binding_id: binding_id
           ) do
        {:ok, _receipt} ->
          with {:ok, plugin} <- installed_plugin(user, session, workspace_id, @colab_plugin_id) do
            {:ok, Map.put(install_result(plugin, nil), "reauthorized", true)}
          end

        {:retry_with_fresh_attempt, fresh, reason} ->
          with {:ok, plugin} <- installed_plugin(user, session, workspace_id, @colab_plugin_id) do
            {:ok, colab_configuration_result(user, plugin, fresh, reason)}
          end

        {:error, {:wrong_google_account, expected_email}} ->
          case SalixAgent.Colab.Account.start_oauth_attempt(
                 tenant_id,
                 group_id,
                 user["id"],
                 operation: :reconnect,
                 binding_id: binding_id
               ) do
            {:ok, fresh} ->
              with {:ok, plugin} <-
                     installed_plugin(user, session, workspace_id, @colab_plugin_id) do
                {:ok,
                 colab_configuration_result(
                   user,
                   plugin,
                   fresh,
                   {:wrong_google_account, expected_email}
                 )}
              end

            {:error, _retry_error} ->
              {:error, {:wrong_google_account, expected_email}}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      with {:ok, plugin} <- installed_plugin(user, session, workspace_id, @colab_plugin_id),
           {:ok, attempt} <-
             SalixAgent.Colab.Account.start_oauth_attempt(
               tenant_id,
               group_id,
               user["id"],
               operation: :reconnect,
               binding_id: binding_id
             ) do
        {:ok, colab_configuration_result(user, plugin, attempt, nil)}
      end
    end
  end

  defp colab_configuration_result(user, plugin, attempt, retry_reason) do
    locale = Comma.Locale.resolve(user, nil)

    config =
      %{
        "key" => attempt.key,
        "label" => attempt.label,
        "helpUrl" => attempt.authorize_url,
        "format" => attempt.format,
        "attemptId" => attempt.attempt_id
      }
      |> Comma.Plugins.Localization.project_credential_setup(
        %{"owner_scope" => "system", "plugin_id" => @colab_plugin_id},
        locale
      )
      |> then(fn map ->
        if is_nil(retry_reason),
          do: map,
          else: Map.put(map, "error", colab_retry_error_message(retry_reason, locale))
      end)

    plugin
    |> install_result(nil)
    |> Map.put("configuration", config)
  end

  defp colab_retry_error_message(:attempt_expired, locale) do
    if Comma.Locale.zh?(locale),
      do: "该次授权已过期，请使用新链接重新登录。",
      else: "That authorization attempt expired. Sign in again with the new link."
  end

  defp colab_retry_error_message(:exchange_timed_out, locale) do
    if Comma.Locale.zh?(locale),
      do: "上次授权已超时，请使用新链接重新登录。",
      else: "The previous authorization timed out. Sign in again with the new link."
  end

  defp colab_retry_error_message(:colab_not_eligible, locale) do
    if Comma.Locale.zh?(locale),
      do: "当前 Google 账号不具备 Google Colab 使用资格，请改用符合条件的账号登录。",
      else:
        "This Google account is not eligible for Google Colab. Sign in with an eligible account."
  end

  defp colab_retry_error_message(:missing_refresh_token, locale) do
    if Comma.Locale.zh?(locale),
      do: "Google 未返回刷新令牌，请重新登录并同意全部请求的权限。",
      else:
        "Google did not return a refresh token. Sign in again and approve all requested permissions."
  end

  defp colab_retry_error_message(:missing_colaboratory_scope, locale) do
    if Comma.Locale.zh?(locale),
      do: "未授予 Google Colab 权限，请重新登录并同意请求的权限。",
      else:
        "Google Colab permission was not granted. Sign in again and approve the requested permissions."
  end

  defp colab_retry_error_message({:wrong_google_account, email}, locale) do
    email = if is_binary(email), do: String.trim(email), else: ""

    if email == "" do
      if Comma.Locale.zh?(locale),
        do: "请使用已连接的 Google 账号重新连接 Google Colab，或先移除该插件后再切换账号。",
        else:
          "Sign in with the connected Google account to reconnect Google Colab, or remove the plugin first to switch accounts."
    else
      if Comma.Locale.zh?(locale),
        do: "请使用 #{email} 登录以重新连接此 Google Colab 账号，或先移除该插件后再切换账号。",
        else:
          "Sign in with #{email} to reconnect this Google Colab account, or remove the plugin first to switch accounts."
    end
  end

  defp colab_retry_error_message(_reason, locale) do
    if Comma.Locale.zh?(locale),
      do: "Google 拒绝了该授权码，请使用新链接重新登录。",
      else: "Google rejected that authorization code. Sign in again with the new link."
  end
end
