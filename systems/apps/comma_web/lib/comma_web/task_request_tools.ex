defmodule CommaWeb.TaskRequestTools do
  @moduledoc """
  The Comma side of the `task_request.*` Router tools (`SalixAgent.Tools.TaskRequests`).

  The requester is the sender of the message the turn answers, from its
  server-sealed principal (`CommaWeb.TrustedPrincipal.from_origin/1`):

    * a chat user of a provider connect (Slack, ...): the Comma account linked
      to them (`Comma.ProviderUserLinks`); without one the tools answer
      `link_required` with a link for the Router to post them, and wait
      until they link it;
    * a Comma user, only in their own Workspace's Group: the Workspace owner
      asking their own Router.

  Everything else (who may receive, limits, what runs) is `Comma.TaskRequests`
  with the requester as the signed-in sender. A chat user's own Workspaces are
  targets too, without a grant: the Router is how they reach their own Comma.

  It is also Salix IM's way to send one a person asked for by naming the
  recipient in their Router chat (`SalixIM.Ports.TaskRequests`,
  `SalixIM.RequestMention`): there the requester is the message's author,
  only in their own Workspace's Group.
  """

  @behaviour SalixIM.Ports.TaskRequests

  alias Comma.Ports.CftBridge
  alias Comma.{ProviderUserLinks, TaskRequests}

  @link_path "/#/settings?category=task-requests&link="
  @source_fields ~w(
    connect_id workspace_id channel_id channel_type thread_ts message_ts chat_id chat_type
    conversation_id message_thread_id message_id root_message_id tenant_key
    is_external external has_external_members has_external_participants is_ext_shared is_shared shared is_org_shared audience_scope
  )

  def targets(ctx) do
    with {:ok, resolved} <- resolve_requester(ctx),
         {:ok, own} <- own_targets(resolved, ctx),
         {:ok, targets} <- list_targets_for(resolved) do
      {:ok,
       %{
         "status" => "ok",
         "targets" =>
           Enum.map(own, &Map.put(&1, "own", true)) ++
             Enum.map(targets, fn target ->
               owner = get_in(target, ["workspace", "owner"]) || %{}

               %{
                 "grant_id" => target["grant_id"],
                 "person" => owner["name"] || owner["email"],
                 "email" => owner["email"],
                 "workspace" => get_in(target, ["workspace", "name"]),
                 "left_today" => max(target["daily_limit"] - target["sent_today"], 0),
                 "accepts_automatically" => target["mode"] == "auto_accept"
               }
             end)
       }}
    else
      {:link_required, _} = link -> link
      other -> other
    end
  end

  def send_request(%{"workspace_id" => workspace_id} = args, ctx)
      when is_binary(workspace_id) and not is_map_key(args, "grant_id") do
    with {:ok, resolved} <- resolve_requester(ctx),
         {:ok, own} <- own_targets(resolved, ctx),
         true <- Enum.any?(own, &(&1["workspace_id"] == workspace_id)) || {:error, :not_found},
         {:ok, sent} <-
           TaskRequests.send_own_request(
             resolved_user(resolved),
             workspace_id,
             %{
               "content" => args["content"],
               "title" => args["title"],
               "client_request_id" => request_key(ctx, args)
             },
             send_own_opts(resolved, ctx)
           ) do
      {:ok, %{"status" => "sent", "request_status" => sent["status"], "to" => "own_workspace"}}
    end
  end

  def send_request(%{"grant_id" => _grant_id} = args, ctx) do
    with {:ok, resolved} <- resolve_requester(ctx),
         {:ok, sent} <-
           TaskRequests.send_request(
             resolved_user(resolved),
             %{},
             args["grant_id"],
             %{
               "content" => args["content"],
               "title" => args["title"],
               "client_request_id" => request_key(ctx, args)
             },
             send_grant_opts(resolved, ctx)
           ) do
      {:ok,
       %{
         "status" => "sent",
         "request_status" => sent["status"],
         "to" => get_in(sent, ["workspace", "owner", "name"])
       }}
    else
      {:link_required, _} = link -> link
      {:error, :not_found} -> {:error, :no_grant_for_this_requester}
      other -> other
    end
  end

  def send_request(_args, _ctx), do: {:error, :invalid_task_request}

  @doc "The Router of the Workspace a request was sent to reports what its sender gets."
  def report(%{"request_id" => id, "task_id" => task, "content" => content}, %{group_id: group})
      when is_binary(id) and is_binary(task) and is_binary(content) and content != "" do
    with {:ok, %{"kind" => "agent_task"} = record} <-
           SalixIM.Conversations.get_group_conversation_record(group, task),
         {:ok, _request} <- CommaWeb.TaskRequestReceipts.report(id, group, record, content) do
      {:ok, %{"status" => "reported"}}
    else
      {:ok, _other_kind} -> {:error, :not_a_task}
      other -> other
    end
  end

  def report(_args, _ctx), do: {:error, :invalid_task_request}

  @doc "Whether a Task of this Group may name the request (`internal.task.create`)."
  def request_accepted?(id, group),
    do: match?({:ok, _request}, TaskRequests.accepted_in_group(id, group))

  @doc "Binds a Task created by the owner's Router (`task_request_id`) to its accepted request."
  def attach_task(id, group, task_id, status \\ nil),
    do: TaskRequests.attach_router_task(id, group, task_id, status)

  defp resolved_user({:cft, binding, _ref, _thread}), do: %{"id" => binding.comma_user_id}
  defp resolved_user({:comma, user, _ws}), do: user
  defp resolved_user({:personal, user}), do: user

  defp list_targets_for({:cft, binding, _ref, _thread}),
    do: TaskRequests.list_targets(%{"id" => binding.comma_user_id}, %{}, org_id: binding.org_id)

  defp list_targets_for({:comma, user, %{"kind" => "team", "org_id" => org_id}})
       when is_binary(org_id),
       do: TaskRequests.list_targets(user, %{}, org_id: org_id)

  defp list_targets_for({:comma, user, _ws}), do: TaskRequests.list_targets(user, %{})
  defp list_targets_for({:personal, user}), do: TaskRequests.list_targets(user, %{})

  # A chat user's own Workspaces. A Comma user is already in theirs.
  defp own_targets({:cft, binding, _ref, _thread}, _ctx) do
    with {:ok, own} <-
           TaskRequests.own_targets(%{"id" => binding.comma_user_id}, org_id: binding.org_id) do
      {:ok, Enum.filter(own, &(&1["workspace_id"] == binding.team_workspace_id))}
    end
  end

  defp own_targets({:personal, user}, ctx) do
    case CommaWeb.TrustedPrincipal.from_origin(ctx[:trusted_origin] || %{}) do
      {:provider_user, _connect, _subject} -> TaskRequests.own_targets(user)
      _other -> {:ok, []}
    end
  end

  defp own_targets({:comma, _user, _ws}, _ctx), do: {:ok, []}

  defp send_own_opts({:cft, binding, origin_ref, origin_thread_id}, ctx) do
    [org_id: binding.org_id] ++ cft_source(ctx, binding, origin_ref, origin_thread_id)
  end

  defp send_own_opts(_resolved, ctx), do: source(ctx)

  defp send_grant_opts({:cft, binding, origin_ref, origin_thread_id}, ctx) do
    [org_id: binding.org_id] ++ cft_source(ctx, binding, origin_ref, origin_thread_id)
  end

  defp send_grant_opts({:comma, _user, %{"kind" => "team", "org_id" => org_id}}, ctx)
       when is_binary(org_id) do
    [sender_group_id: ctx[:group_id], org_id: org_id]
  end

  defp send_grant_opts(_resolved, ctx), do: sender_group(ctx)

  defp cft_source(ctx, binding, origin_ref, origin_thread_id) do
    case source(ctx) do
      [source: src] ->
        [
          source:
            Map.merge(src, %{
              "cft_org_id" => binding.org_id,
              "cft_sender_bft_user_id" => binding.bft_user_id,
              "cft_sender_binding_id" => binding.binding_id,
              "cft_sender_binding_version" => binding.binding_version,
              "cft_binding_id" => binding.binding_id,
              "cft_binding_version" => binding.binding_version,
              "cft_origin_thread_id" => origin_thread_id,
              "cft_origin_message_ref" => origin_ref,
              "cft_audience_scope" => Atom.to_string(binding.audience_scope)
            })
        ]

      [] ->
        []
    end
  end

  defp resolve_requester(ctx) do
    origin = ctx[:trusted_origin] || %{}

    case CommaWeb.TrustedPrincipal.from_origin(origin) do
      {:provider_user, connect, subject} ->
        case maybe_resolve_cft_binding(ctx, origin, connect, subject) do
          {:cft, result} ->
            result

          :not_cft ->
            case requester(ctx) do
              {:ok, user} -> {:ok, {:personal, user}}
              other -> other
            end
        end

      {:comma_user, subject} ->
        case Comma.Workspaces.get_by_group(ctx[:group_id]) do
          {:ok, %{"owner_user_id" => ^subject} = ws} -> {:ok, {:comma, %{"id" => subject}, ws}}
          _ -> {:error, :requester_unknown}
        end

      _ ->
        {:error, :requester_unknown}
    end
  end

  defp maybe_resolve_cft_binding(ctx, origin, connect, subject) do
    group_id = ctx[:group_id]

    if CftBridge.impl() != nil and is_binary(group_id) and
         match?({:error, :not_found}, Comma.Workspaces.get_by_group(group_id)) do
      tenant_id = cft_tenant_id(ctx, origin)

      if is_binary(tenant_id) and tenant_id != "" do
        provider_ctx = origin["provider_context"] || %{}

        origin_message_ref = %{
          "source_message_id" => origin["source_message_id"],
          "provider" => origin["provider"],
          "provider_context" => Map.take(provider_ctx, @source_fields)
        }

        origin_thread_id =
          provider_ctx["thread_ts"] || provider_ctx["message_thread_id"] ||
            provider_ctx["root_message_id"]

        comma_user_id =
          case ProviderUserLinks.resolve(connect, subject) do
            {:ok, uid} -> uid
            _ -> nil
          end

        case CftBridge.resolve_member_binding(%{
               org_salix_tenant_id: tenant_id,
               comma_user_id: comma_user_id,
               connect_id: connect,
               provider: origin["provider"],
               provider_subject_type:
                 resolve_provider_subject_type(origin, provider_ctx, subject),
               subject: subject,
               group_id: group_id,
               origin_message_ref: origin_message_ref,
               origin_thread_id: origin_thread_id
             }) do
          {:ok, %{audience_scope: scope}} when scope != :internal_only ->
            {:cft, {:error, :external_audience_forbidden}}

          {:ok, %{can_access_group: false}} ->
            {:cft, {:error, :forbidden}}

          {:ok, binding} ->
            {:cft, {:ok, {:cft, binding, origin_message_ref, origin_thread_id}}}

          {:error, :not_cft_org} ->
            :not_cft

          {:error, :bft_subsystem_unavailable} ->
            # Fail closed: never downgrade an org/CFT group into the personal domain when BFT is unreachable.
            {:cft, {:error, :bft_subsystem_unavailable}}

          {:error, reason} ->
            {:cft, {:error, reason}}
        end
      else
        :not_cft
      end
    else
      :not_cft
    end
  end

  defp resolve_provider_subject_type(origin, provider_ctx, subject) do
    case Map.fetch(origin, "provider_subject_type") do
      :error ->
        infer_provider_subject_type(origin, provider_ctx, subject)

      {:ok, nil} ->
        infer_provider_subject_type(origin, provider_ctx, subject)

      {:ok, type} when is_binary(type) ->
        # Preserve explicit values (including blank strings) so invalid types are
        # never normalized to `nil` and accidentally inferred downstream.
        String.trim(type)

      {:ok, other} ->
        # Preserve explicit non-string values as-is so downstream validation rejects them.
        other
    end
  end

  defp infer_provider_subject_type(origin, provider_ctx, subject) do
    cond do
      is_binary(subject) and subject != "" and provider_ctx["sender_open_id"] == subject ->
        "open_id"

      is_binary(subject) and subject != "" and provider_ctx["sender_union_id"] == subject ->
        "union_id"

      is_binary(subject) and subject != "" and provider_ctx["sender_user_id"] == subject ->
        "user_id"

      is_binary(subject) and subject != "" and provider_ctx["user_id"] == subject ->
        "user_id"

      is_binary(subject) and subject != "" and provider_ctx["from_user_id"] == subject ->
        "user_id"

      origin["provider"] == "slack" and is_binary(subject) and subject != "" ->
        "user_id"

      true ->
        nil
    end
  end

  defp cft_tenant_id(ctx, origin) do
    ctx[:tenant_id] || origin["tenant_id"] ||
      case ctx[:agent_id] && SalixAgent.OAuthStore.agent_oauth_context(ctx[:agent_id]) do
        {:ok, %{tenant: tenant}} -> tenant
        _ -> nil
      end
  end

  # A Comma user's own Router is told how their request went. A chat user's
  # Router serves a Group that is not theirs: it replies with the result in
  # the chat message the request was asked in.
  defp sender_group(ctx) do
    case CommaWeb.TrustedPrincipal.from_origin(ctx[:trusted_origin] || %{}) do
      {:comma_user, _subject} -> [sender_group_id: ctx[:group_id]]
      _other -> source(ctx)
    end
  end

  # The chat message the turn answers, from its server-sealed origin.
  defp source(ctx) do
    origin = ctx[:trusted_origin] || %{}

    with {:provider_user, _connect, _subject} <- CommaWeb.TrustedPrincipal.from_origin(origin),
         group when is_binary(group) and group != "" <- ctx[:group_id],
         true <- origin["agent_group_id"] == group,
         provider when is_binary(provider) and provider != "" <- origin["provider"],
         message when is_binary(message) and message != "" <- origin["source_message_id"],
         %{} = context <- origin["provider_context"] do
      [
        source: %{
          "group_id" => group,
          "provider" => provider,
          "message_id" => message,
          "context" => Map.take(context, @source_fields)
        }
      ]
    else
      _other -> []
    end
  end

  @impl SalixIM.Ports.TaskRequests
  def send_from_router(group_id, user_id, grant_id, content, key) do
    with {:ok, %{"owner_user_id" => ^user_id}} <- Comma.Workspaces.get_by_group(group_id),
         {:ok, sent} <-
           TaskRequests.send_request(
             %{"id" => user_id},
             %{},
             grant_id,
             %{"content" => content, "client_request_id" => key},
             sender_group_id: group_id
           ) do
      {:ok, %{"status" => sent["status"], "to" => get_in(sent, ["workspace", "owner", "name"])}}
    else
      {:ok, _workspace} -> {:error, :requester_unknown}
      {:error, _reason} = error -> error
    end
  end

  # `{:ok, user}`, `{:link_required, link}` for an unlinked chat user (the
  # tool waits for it, `SalixAgent.Tools.TaskRequests`), or an error.
  defp requester(ctx) do
    origin = ctx[:trusted_origin] || %{}

    case CommaWeb.TrustedPrincipal.from_origin(origin) do
      {:provider_user, connect, subject} ->
        case ProviderUserLinks.resolve(connect, subject) do
          {:ok, user_id} ->
            # A link from before it said which account it is learns it now.
            if ProviderUserLinks.unknown_account?(connect, subject),
              do:
                ProviderUserLinks.remember(
                  connect,
                  subject,
                  chat_account(ctx, origin, connect, subject)
                )

            {:ok, %{"id" => user_id}}

          :none ->
            about = chat_account(ctx, origin, connect, subject)

            with {:ok, pending} <-
                   ProviderUserLinks.start(
                     provider(origin),
                     connect,
                     subject,
                     get_in(origin, ["provider_context", "sender_name"]) || about["name"],
                     about
                   ),
                 do:
                   {:link_required,
                    %{
                      "link_id" => pending["id"],
                      "link_url" => link_url(pending["token"]),
                      "expires_at" => pending["expires_at"]
                    }}
        end

      {:comma_user, subject} ->
        case Comma.Workspaces.get_by_group(ctx[:group_id]) do
          {:ok, %{"owner_user_id" => ^subject}} -> {:ok, %{"id" => subject}}
          _ -> {:error, :requester_unknown}
        end

      _ ->
        {:error, :requester_unknown}
    end
  end

  # Which account the chat user is, as the chat app says it, for the person to
  # see with the link.
  defp chat_account(ctx, %{"provider" => provider}, connect_id, subject),
    do: SalixIM.ProviderAccounts.who(ctx[:group_id], connect_id, provider, subject)

  defp chat_account(_ctx, _origin, _connect_id, _subject), do: %{}

  @doc "The Agent tool call that waits for a pending link (`Comma.ProviderUserLinks.await/2`)."
  def await_link(link_id, waiting), do: ProviderUserLinks.await(link_id, waiting)

  # A retry of the same call is the same request.
  defp request_key(ctx, args) do
    origin = ctx[:trusted_origin] || %{}

    "agent:" <>
      (:crypto.hash(
         :sha256,
         Enum.join(
           [
             ctx[:group_id],
             origin["source_message_id"] || origin["message_id"],
             args["grant_id"] || args["workspace_id"],
             args["content"]
           ],
           "\n"
         )
       )
       |> Base.url_encode64(padding: false))
  end

  defp provider(origin), do: origin["provider"] || "chat"

  defp link_url(token),
    do:
      String.trim_trailing(SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin), "/") <>
        @link_path <> token
end
