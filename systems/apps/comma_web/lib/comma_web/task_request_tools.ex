defmodule CommaWeb.TaskRequestTools do
  @moduledoc """
  The Comma side of the `task_request.*` Router tools (`SalixAgent.Tools.TaskRequests`).

  The requester is the sender of the message the turn answers, from its
  server-sealed principal (`CommaWeb.TrustedPrincipal.from_origin/1`):

    * a chat user of a provider connect (Slack, ...): the Comma account linked
      to them (`Comma.ProviderUserLinks`); without one a link is sent to them
      privately and the tools answer `link_required`, without the link, and
      wait until they confirm it (`CommaWeb.PrivateProviderLinks`);
    * in a Comma for Teams organization's Group, the member the organization
      knows the chat user as (`Comma.Ports.CftBridge.resolve_verified_member_binding/1`):
      a link only where it agrees with that identity, or, for a chat user the
      organization does not know, once confirmed privately;
      there the member also reaches their own personal Comma
      (`kind: "personal_link"`, `Comma.CftPersonalHandoff`), with or without a
      Team binding, and a colleague's personal Comma through the grant that
      colleague gave the member's personal Comma account
      (`kind: "personal_link_grant"`); a `grant_id` there names only a grant
      of the organization's domain, never a personal one;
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
  alias Comma.{CftPersonalHandoff, ProviderUserLinks, TaskRequests}
  alias CommaWeb.{PrivateProviderLinks, SwarmTaskRequestTools}
  @source_fields ~w(
    connect_id workspace_id channel_id channel_type thread_ts message_ts chat_id chat_type
    conversation_id message_thread_id message_id root_message_id tenant_key
    is_external external has_external_members has_external_participants is_ext_shared is_shared shared is_org_shared audience_scope
  )

  @doc """
  The targets the requester may send to. In an organization's Group a member
  whose organization allows it also reaches their own personal Comma
  (`kind: "personal_link"`, `Comma.CftPersonalHandoff`), with or without a
  Team binding, and each colleague in the organization who gave their personal
  Comma account a grant (`kind: "personal_link_grant"`); their Team Comma is
  `kind: "team_workspace"`.
  """
  def targets(%{task_request_target_kind: "cft_swarm"} = ctx) do
    with {:ok, targets} <- SwarmTaskRequestTools.targets(ctx),
         do: {:ok, %{"status" => "ok", "targets" => targets}}
  end

  def targets(ctx) do
    case personal_link_targets(ctx) do
      [] ->
        listed_targets(ctx)

      personal ->
        case listed_targets(ctx) do
          {:ok, %{"targets" => targets} = listed} ->
            {:ok, %{listed | "targets" => targets ++ personal}}

          # A member with no Team binding has only their personal Comma.
          _not_bound ->
            {:ok, %{"status" => "ok", "targets" => personal}}
        end
    end
  end

  defp listed_targets(ctx) do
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
             end) ++ swarm_targets(resolved, ctx)
       }}
    else
      {:link_required, _} = link -> link
      {:link_unavailable, guidance} -> {:ok, guidance}
      other -> other
    end
  end

  defp swarm_targets({:comma, _user, _workspace}, ctx) do
    case SwarmTaskRequestTools.targets(ctx) do
      {:ok, targets} -> targets
      {:error, _} -> []
    end
  end

  defp swarm_targets(_requester, _ctx), do: []

  @doc """
  Sends one request. The target is named one way only: a `target_ref` (with
  its `kind`, when given), a `workspace_id` or a `grant_id`. Anything mixed
  or unknown sends nothing (`invalid_task_request`). A `team_workspace`
  target_ref names only the requester's own Team Comma target in this
  organization's Group, never another own Workspace. `kind: "cft_swarm"`
  goes to `CommaWeb.SwarmTaskRequestTools`.
  """
  def send_request(%{"kind" => "cft_swarm"} = args, ctx),
    do: SwarmTaskRequestTools.send_request(args, ctx)

  def send_request(args, ctx) when is_map(args) do
    case {Enum.filter(~w(target_ref workspace_id grant_id), &Map.has_key?(args, &1)), args} do
      {["target_ref"], %{"target_ref" => ref}} when is_binary(ref) ->
        send_target_ref(ref, args, ctx)

      {["workspace_id"], %{"workspace_id" => id}}
      when is_binary(id) and not is_map_key(args, "kind") ->
        send_own(id, args, ctx, :any)

      {["grant_id"], %{"grant_id" => id}} when is_binary(id) and not is_map_key(args, "kind") ->
        send_grant(args, ctx)

      _mixed_or_none ->
        {:error, :invalid_task_request}
    end
  end

  def send_request(_args, _ctx), do: {:error, :invalid_task_request}

  defp send_target_ref(ref, args, ctx) do
    case {String.split(ref, ":", parts: 2), args["kind"]} do
      {["personal_link", workspace_id], kind} when kind in [nil, "personal_link"] ->
        send_personal_link(workspace_id, args, ctx)

      {["team_workspace", workspace_id], kind} when kind in [nil, "team_workspace"] ->
        send_own(workspace_id, args, ctx, :team_workspace)

      {["personal_link_grant", grant_id], kind} when kind in [nil, "personal_link_grant"] ->
        send_colleague(grant_id, args, ctx)

      _unknown_or_mismatched ->
        {:error, :invalid_task_request}
    end
  end

  # `:team_workspace`: only the Team Comma target of an organization's Group.
  defp send_own(workspace_id, args, ctx, named_as) do
    with {:ok, resolved} <- resolve_requester(ctx),
         true <-
           (named_as == :any or match?({:cft, _, _, _}, resolved)) ||
             {:error, :invalid_task_request},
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
      {:ok,
       %{
         "status" => "sent",
         "request_id" => sent["id"],
         "request_status" => sent["status"],
         "sender_status" => sent["sender_status"],
         "to" => "own_workspace"
       }}
    else
      {:link_unavailable, guidance} -> {:ok, guidance}
      other -> other
    end
  end

  defp send_grant(args, ctx) do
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
         "request_id" => sent["id"],
         "request_status" => sent["status"],
         "sender_status" => sent["sender_status"],
         "to" => get_in(sent, ["workspace", "owner", "name"])
       }}
    else
      {:link_required, _} = link -> link
      {:link_unavailable, guidance} -> {:ok, guidance}
      {:error, :not_found} -> {:error, :no_grant_for_this_requester}
      other -> other
    end
  end

  @doc "Lists the requester's sent Task requests in their current domain."
  def list_sent(args, ctx) when is_map(args) do
    archive =
      cond do
        args["include_archived"] == true -> "include"
        args["status"] == "archived" -> "only"
        true -> "exclude"
      end

    with {:ok, resolved} <- resolve_requester(ctx),
         {:ok, requests} <-
           TaskRequests.list_sent(
             resolved_user(resolved),
             %{},
             domain_opts(resolved) ++
               [archive: archive, status: args["status"], limit: args["limit"]]
           ) do
      {:ok,
       %{
         "status" => "ok",
         "requests" =>
           Enum.map(requests, fn req ->
             owner = get_in(req, ["workspace", "owner"]) || %{}

             %{
               "request_id" => req["id"],
               "title" => req["title"],
               "to" => owner["name"] || owner["email"] || get_in(req, ["workspace", "name"]),
               "status" => req["sender_status"],
               "has_reply" => is_binary(req["reply"]) and req["reply"] != "",
               "created_at" => req["created_at"],
               "updated_at" => req["task_updated_at"] || req["decided_at"] || req["created_at"]
             }
           end)
       }}
    else
      {:link_required, _} = link -> link
      {:link_unavailable, guidance} -> {:ok, guidance}
      other -> other
    end
  end

  def list_sent(_args, _ctx), do: {:error, :invalid_task_request}

  @doc "Updates the requester's own status on a sent Task request (complete, cancel, archive, unarchive)."
  def update_sent(%{"request_id" => id, "action" => action}, ctx)
      when is_binary(id) and id != "" and is_binary(action) do
    with {:ok, resolved} <- resolve_requester(ctx),
         {:ok, updated} <-
           TaskRequests.update_sent_status(
             resolved_user(resolved),
             %{},
             id,
             action,
             domain_opts(resolved)
           ) do
      {:ok,
       %{
         "status" => "ok",
         "request_id" => updated["id"],
         "request_status" => updated["sender_status"],
         "archived" => not is_nil(updated["sender_archived_at"])
       }}
    else
      {:link_required, _} = link -> link
      {:link_unavailable, guidance} -> {:ok, guidance}
      other -> other
    end
  end

  def update_sent(_args, _ctx), do: {:error, :invalid_task_request}

  @doc "The Router of the Workspace a request was sent to reports what its sender gets."
  def report(%{"request_id" => "srq_" <> _} = args, ctx),
    do: CommaWeb.SwarmTaskRequestReceipts.report(args, ctx)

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

  # A member's own personal Comma, from their organization's Group: its
  # standard Workspaces, while the organization allows it and the member has a
  # personal link, a role in the Agent Swarm and an internal conversation.
  defp personal_link_targets(ctx) do
    with true <- CftPersonalHandoff.enabled?(),
         {:ok, sender, _ref, _thread} <- resolve_personal_sender(ctx),
         true <-
           sender.allow_cft_to_personal == true and is_binary(sender.personal_comma_user_id) and
             is_binary(sender.project_role) and sender.audience_scope == :internal_only,
         {:ok, own} <- TaskRequests.own_targets(%{"id" => sender.personal_comma_user_id}) do
      Enum.map(own, fn target ->
        %{
          "kind" => CftPersonalHandoff.kind(),
          "target_ref" => CftPersonalHandoff.kind() <> ":" <> target["workspace_id"],
          # The organization's chat learns nothing of the personal account,
          # not even its Workspace's name.
          "workspace" => "Personal Comma",
          "own" => true,
          "pays" => "personal",
          "review" =>
            "waits for the person's review; its result returns here only once they publish it"
        }
      end) ++ colleague_targets(sender)
    else
      _none -> []
    end
  end

  # A colleague's personal Comma, by the grant they gave the member's
  # personal Comma account: their name in the organization and an opaque ref,
  # nothing of the personal account.
  defp colleague_targets(sender) do
    targets =
      if CftPersonalHandoff.colleague_enabled?(),
        do: CftPersonalHandoff.colleague_targets(sender),
        else: []

    for target <- targets do
      %{
        "kind" => CftPersonalHandoff.colleague_kind(),
        "target_ref" => CftPersonalHandoff.colleague_kind() <> ":" <> target.grant_id,
        "person" => target.name || "A colleague",
        "workspace" => "Personal Comma",
        "pays" => "personal",
        "review" =>
          "waits for that colleague's review; its result returns here only once they publish it"
      }
    end
  end

  # A colleague's personal Comma, through their grant: the same live checks
  # as the member's own, for the colleague, the member and the grant.
  defp send_colleague(grant_id, args, ctx) do
    with true <-
           CftPersonalHandoff.colleague_enabled?() || {:error, :cft_to_personal_unavailable},
         {:ok, sender, origin_ref, origin_thread_id} <- resolve_personal_sender(ctx),
         account when is_binary(account) <-
           sender.personal_comma_user_id || {:error, :personal_link_required},
         %{} = source <- Keyword.get(source(ctx), :source) || {:error, :requester_unknown},
         {:ok, chat_link} <- chat_link(sender),
         {:ok, target} <- CftPersonalHandoff.colleague_target(sender, grant_id),
         snapshot =
           CftPersonalHandoff.colleague_snapshot(
             source,
             sender,
             target,
             origin_ref,
             origin_thread_id,
             chat_link
           ),
         :ok <-
           CftPersonalHandoff.verify(snapshot, target.recipient_user_id,
             sender: account,
             grant_id: target.grant_id,
             workspace_id: target.workspace_id
           ),
         {:ok, sent} <-
           TaskRequests.send_request(
             %{"id" => account},
             %{},
             target.grant_id,
             %{
               "content" => args["content"],
               "title" => args["title"],
               "client_request_id" => request_key(ctx, args)
             },
             source: snapshot
           ) do
      {:ok,
       %{
         "status" => "sent",
         "request_id" => sent["id"],
         "request_status" => sent["status"],
         "sender_status" => sent["sender_status"],
         "to" => target.name || "A colleague",
         "review" => "It waits for that colleague's review in their personal Comma."
       }}
    end
  end

  defp send_personal_link(workspace_id, args, ctx) do
    with true <- CftPersonalHandoff.enabled?() || {:error, :cft_to_personal_unavailable},
         {:ok, sender, origin_ref, origin_thread_id} <- resolve_personal_sender(ctx),
         account when is_binary(account) <-
           sender.personal_comma_user_id || {:error, :personal_link_required},
         %{} = source <- Keyword.get(source(ctx), :source) || {:error, :requester_unknown},
         {:ok, chat_link} <- chat_link(sender),
         snapshot =
           CftPersonalHandoff.snapshot(source, sender, origin_ref, origin_thread_id, chat_link),
         :ok <- CftPersonalHandoff.verify(snapshot, account),
         {:ok, sent} <-
           TaskRequests.send_own_request(
             %{"id" => account},
             workspace_id,
             %{
               "content" => args["content"],
               "title" => args["title"],
               "client_request_id" => request_key(ctx, args)
             },
             source: snapshot
           ) do
      {:ok,
       %{
         "status" => "sent",
         "request_id" => sent["id"],
         "request_status" => sent["status"],
         "sender_status" => sent["sender_status"],
         "to" => "own_personal_comma",
         "review" => "It waits for the person's review in their personal Comma."
       }}
    end
  end

  # The organization knew the asker only through their privately confirmed
  # chat link: the request keeps which one, and stands only while it does.
  # (the one whose account the organization was asked about).
  defp chat_link(%{identity_source: :chat_link, chat_link_id: id}) when is_binary(id),
    do: {:ok, id}

  defp chat_link(%{identity_source: :chat_link}), do: {:error, :chat_link_revoked}
  defp chat_link(%{identity_source: :organization}), do: {:ok, nil}
  defp chat_link(_sender), do: {:error, :requester_unknown}

  # The member the chat user is in an organization's Group, for their own
  # personal Comma (`Comma.Ports.CftBridge.resolve_personal_sender/1`).
  defp resolve_personal_sender(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

    with {:provider_user, connect, subject} <- CommaWeb.TrustedPrincipal.from_origin(origin),
         {params, origin_ref, origin_thread_id, link_id} <-
           cft_identity(ctx, origin, connect, subject) do
      case CftBridge.resolve_personal_sender(params) do
        {:ok, sender} ->
          {:ok, Map.put(sender, :chat_link_id, link_id), origin_ref, origin_thread_id}

        {:error, _reason} = error ->
          error
      end
    else
      _not_cft -> {:error, :not_cft_org}
    end
  end

  defp resolved_user({:cft, binding, _ref, _thread}), do: %{"id" => binding.comma_user_id}
  defp resolved_user({:comma, user, _ws}), do: user
  defp resolved_user({:personal, user}), do: user

  defp domain_opts({:cft, binding, _ref, _thread}), do: [org_id: binding.org_id]

  defp domain_opts({:comma, _user, %{"kind" => "team", "org_id" => org_id}})
       when is_binary(org_id),
       do: [org_id: org_id]

  defp domain_opts(_resolved), do: []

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
      {:ok,
       own
       |> Enum.filter(&(&1["workspace_id"] == binding.team_workspace_id))
       |> Enum.map(
         &Map.merge(&1, %{
           "kind" => "team_workspace",
           "target_ref" => "team_workspace:" <> &1["workspace_id"],
           "pays" => "organization"
         })
       )}
    end
  end

  defp own_targets({:personal, user}, ctx) do
    case CommaWeb.TrustedPrincipal.from_origin(SalixStore.ActingPerson.origin(ctx) || %{}) do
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
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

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

  # What the organization is asked to know the chat user by, in a Group that
  # is no Comma Workspace's: `{params, origin_message_ref, origin_thread_id,
  # confirmed_link_id}` (the id of the privately confirmed link `params`
  # names, or `nil`), or `nil` outside an organization.
  defp cft_identity(ctx, origin, connect, subject) do
    group_id = ctx[:group_id]

    with true <- CftBridge.impl() != nil and is_binary(group_id),
         true <- match?({:error, :not_found}, Comma.Workspaces.get_by_group(group_id)),
         tenant_id when is_binary(tenant_id) and tenant_id != "" <- cft_tenant_id(ctx, origin) do
      provider_ctx = origin["provider_context"] || %{}

      origin_message_ref = %{
        "source_message_id" => origin["source_message_id"],
        "provider" => origin["provider"],
        "provider_context" => Map.take(provider_ctx, @source_fields)
      }

      origin_thread_id =
        provider_ctx["thread_ts"] || provider_ctx["message_thread_id"] ||
          provider_ctx["root_message_id"]

      # The organization's identity of the chat user decides; their link
      # only where it agrees (`BridgeForTeams.ChatIdentity`).
      # One read: the account the organization is asked about and the link
      # a request keeps are the same row's.
      {link_id, link_user, link_confirmed} =
        case ProviderUserLinks.lookup(connect, subject) do
          {:ok, %{"id" => id, "user_id" => uid, "confirmed" => confirmed}} -> {id, uid, confirmed}
          :none -> {nil, nil, false}
        end

      identity =
        PrivateProviderLinks.identity_params(group_id, connect, origin["provider"], subject)

      params =
        Map.merge(identity, %{
          org_salix_tenant_id: tenant_id,
          comma_user_id: link_user,
          link_confirmed: link_confirmed,
          connect_id: connect,
          provider: origin["provider"],
          provider_subject_type: resolve_provider_subject_type(origin, provider_ctx, subject),
          subject: subject,
          group_id: group_id,
          origin_message_ref: origin_message_ref,
          origin_thread_id: origin_thread_id
        })

      {params, origin_message_ref, origin_thread_id, if(link_confirmed, do: link_id)}
    else
      _not_cft -> nil
    end
  end

  defp maybe_resolve_cft_binding(ctx, origin, connect, subject) do
    case cft_identity(ctx, origin, connect, subject) do
      nil ->
        :not_cft

      {params, origin_message_ref, origin_thread_id, _link_id} ->
        subject_type = params.provider_subject_type

        case CftBridge.resolve_verified_member_binding(params) do
          {:ok, %{audience_scope: scope}} when scope != :internal_only ->
            {:cft, {:error, :external_audience_forbidden}}

          {:ok, %{can_access_group: false}} ->
            {:cft, {:error, :forbidden}}

          {:ok, binding} ->
            {:cft, {:ok, {:cft, binding, origin_message_ref, origin_thread_id}}}

          {:error, :not_cft_org} ->
            :not_cft

          # Not known to the organization, and no privately confirmed link:
          # confirm one (an older link is confirmed again).
          {:error, :link_required} ->
            {:cft,
             PrivateProviderLinks.request(ctx, origin, connect, subject,
               subject_type: sealed_subject_type(subject_type)
             )}

          {:error, :bft_subsystem_unavailable} ->
            # Fail closed: never downgrade an org/CFT group into the personal domain when BFT is unreachable.
            {:cft, {:error, :bft_subsystem_unavailable}}

          {:error, reason} ->
            {:cft, {:error, reason}}
        end
    end
  end

  # A subject type worth keeping on a link: one an organization identity has.
  defp sealed_subject_type(type) when type in ~w(open_id union_id user_id), do: type
  defp sealed_subject_type(_type), do: nil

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
    case CommaWeb.TrustedPrincipal.from_origin(SalixStore.ActingPerson.origin(ctx) || %{}) do
      {:comma_user, _subject} -> [sender_group_id: ctx[:group_id]]
      _other -> source(ctx)
    end
  end

  # The chat message the turn answers, from its server-sealed origin.
  defp source(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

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
      {:ok,
       %{
         "id" => sent["id"],
         "status" => sent["status"],
         "to" => get_in(sent, ["workspace", "owner", "name"])
       }}
    else
      {:ok, _workspace} -> {:error, :requester_unknown}
      {:error, _reason} = error -> error
    end
  end

  # `{:ok, user}`, `{:link_required, link}` for an unlinked chat user sent a
  # private link (the tool waits for it, `SalixAgent.Tools.TaskRequests`),
  # `{:link_unavailable, guidance}` when none can be sent, or an error.
  defp requester(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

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
            PrivateProviderLinks.request(ctx, origin, connect, subject,
              subject_type:
                sealed_subject_type(
                  resolve_provider_subject_type(
                    origin,
                    origin["provider_context"] || %{},
                    subject
                  )
                )
            )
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
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

    "agent:" <>
      (:crypto.hash(
         :sha256,
         Enum.join(
           [
             ctx[:group_id],
             origin["source_message_id"] || origin["message_id"],
             args["grant_id"] || args["workspace_id"] || args["target_ref"],
             args["content"]
           ],
           "\n"
         )
       )
       |> Base.url_encode64(padding: false))
  end
end
