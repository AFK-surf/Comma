defmodule SalixAgent.Tools.TaskRequests do
  @moduledoc """
  A Router asks a Comma Workspace for a Task on behalf of the person it serves
  (Comma Task Requests): another person's, or, for a chat user, their own. The requester is the sender of the
  message the turn answers, from its server-sealed principal, never from the
  model: a Comma user, or a chat user (Slack, ...) linked to a Comma account.
  A chat user without a link is sent one by the product, privately (a message
  from the bot only they see); the model never sees it and never posts it. The call
  waits until they open it and sign in to Comma; then it returns, and the
  Router goes on with their request without asking again. The product
  adapter (`:task_request_adapter_mod`) owns accounts, grants and limits.
  """

  alias SalixAgent.{CapabilityRequestStore, Waits}
  alias SalixAgent.Tools.AsyncPolicy

  @user_interaction_auto_wait_seconds AsyncPolicy.user_interaction_tool_auto_wait_seconds()
  @normal_auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()

  def defs do
    [
      {"task_request.targets",
       "List the Comma Workspaces the requester (the person who sent the message you are answering) may send Task requests to: their own (own: true, a workspace_id), which is their Comma, and other people's (a grant_id), with how many they may still send today. " <>
         "In a Comma for Teams organization's chat their own targets also have a kind and a target_ref: team_workspace (their Team Comma, the organization pays) or personal_link (their personal Comma, they pay; it waits for their review, and its result comes back to this chat only once they publish it). A colleague who gave their personal Comma a grant is kind personal_link_grant, by the colleague's name (that colleague pays; it waits for the colleague's review, and its result comes back here only once the colleague publishes it). When they have more than one own target, ask them which one, naming where it goes and who pays; never choose for them. " <>
         "For a Workspace owner's direct Comma conversation, kind cft_swarm lists the allowed Swarms, their organization, and the payer. " <>
         "A requester from a chat app who has not linked a Comma account gets status link_required: the link was sent to them privately, never to you. Tell them briefly to open it in the private message from this bot and confirm; never ask them for a link, account or email in the chat. The call then waits until they confirm, and returns linked: go on with what they asked, without asking them again. With delivery unavailable, give them the instructions instead.",
       targets_schema(), &__MODULE__.targets/2, @user_interaction_auto_wait_seconds,
       [safety: "read", roles: ["router"], runtimes: [:internal]]},
      {"task_request.send",
       "Send one Task request from the requester to one Workspace from task_request.targets: their own by its workspace_id, or by its target_ref with its kind when it has one, another person's by its grant_id. It waits in that Workspace's Inbox; its owner decides whether and how it runs, and nothing runs until they accept, unless they set that person's requests to accept automatically. " <>
         "To send to a Swarm, use kind cft_swarm, the target_ref from task_request.targets, a title, and the content the owner approved. Confirm the organization, Swarm and organization payer with the owner before sending. " <>
         "Write content as the requester's ask addressed to the recipient's workspace, complete enough to act on without this chat; resolve ambiguous third-person pronouns (like he/she/they or 他/她) referring to the recipient into \"you\" or the recipient's name. Tell the requester it was sent and that the receiver decides. Returns request_id so you can later inspect or update it with task_request.list and task_request.update. A link_required status is answered as in task_request.targets.",
       send_schema(), &__MODULE__.send_request/2, @user_interaction_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]},
      {"task_request.list",
       "List Task requests the requester sent in this domain (active by default; set include_archived to include archived ones). Shows each request's request_id, title, recipient, sender-owned status (pending, accepted, replied, completed, cancelled, declined, expired, archived), and whether a reply arrived, without exposing the recipient's internal Task status or raw reply words. Use this before task_request.update when you need a request_id.",
       list_schema(), &__MODULE__.list_sent/2, @user_interaction_auto_wait_seconds,
       [safety: "read", roles: ["router"], runtimes: [:internal]]},
      {"task_request.update",
       "Update the requester's own status on a Task request they sent (by request_id): complete (mark accepted request done on sender's side), cancel (withdraw a pending request or cancel an accepted one on sender's side, even if the recipient already finished), archive (move a non-pending request out of active lists), or unarchive. Never modifies the recipient's own Task.",
       update_schema(), &__MODULE__.update_sent/2, @user_interaction_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]},
      {"task_request.report",
       "Send back the result of a Task request made to the person you serve, once its Task has finished: you were given its request_id with the request. content is all the requester gets: write what answers them and leave out what they need not see. The Task's own words go nowhere unless you put them here. It goes once: a different report later is refused. A request answers through its own finished Task only, the one made with its task_request_id; open one if you have none. For a CFT Swarm request, use the Task and request IDs in the current Swarm status notice.",
       report_schema(), &__MODULE__.report/2, @normal_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  def targets(%{"kind" => "cft_swarm"}, ctx),
    do:
      answer(
        adapter().targets(Map.put(ctx, :task_request_target_kind, "cft_swarm")),
        "task_request.targets",
        ctx
      )

  def targets(_args, ctx), do: answer(adapter().targets(ctx), "task_request.targets", ctx)

  def send_request(args, ctx),
    do: answer(adapter().send_request(args, ctx), "task_request.send", ctx)

  def list_sent(args, ctx),
    do: answer(adapter().list_sent(args, ctx), "task_request.list", ctx)

  def update_sent(args, ctx),
    do: answer(adapter().update_sent(args, ctx), "task_request.update", ctx)

  def report(args, ctx), do: answer(adapter().report(args, ctx), "task_request.report", ctx)

  defp answer({:ok, result}, _tool, _ctx), do: Jason.encode!(result)

  defp answer({:link_required, link}, tool, ctx), do: await_link(link, tool, ctx)

  defp answer({:error, reason}, _tool, _ctx),
    do: raise("task request rejected: #{inspect(reason)}")

  # The requester has no linked account yet, and the product sent them a
  # link privately: the link itself never reaches the model, this result, the
  # capability request or a log. The call stays open as a capability request
  # until they link it (the product completes it,
  # `SalixAgent.CapabilityRequests.complete_account_link/3`) or it expires.
  defp await_link(%{"link_id" => link_id, "expires_at" => expires_at}, tool, ctx) do
    {:ok, %{tenant: tenant, group_id: group_id}} =
      SalixAgent.OAuthStore.agent_oauth_context(ctx.agent_id)

    session_id = ctx.session_id
    tool_call_id = ctx[:tool_call_id] || random_id()

    {:ok, request} =
      CapabilityRequestStore.create_capability_request(%{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "source_agent_id" => ctx.agent_id,
        "source_session_id" => session_id,
        "tool_call_id" => tool_call_id,
        "request_type" => "account_link",
        "request_payload" => %{
          "account_link" => %{"tool_name" => tool, "delivery" => "private_message"}
        },
        "expires_at" => expires_at
      })

    :ok =
      adapter().await_link(link_id, %{
        "tenant_id" => tenant,
        "group_id" => group_id,
        "request_id" => request["request_id"]
      })

    content =
      Jason.encode!(%{
        "status" => "link_required",
        "tool_call_id" => tool_call_id,
        "delivery" => "private_message",
        "instructions" =>
          "The requester has not linked a Comma account. A link was sent to them privately, in a message from this bot only they see; you do not have it. " <>
            "Tell them briefly to open it there and confirm; never post or ask for a link, account or email in this chat. " <>
            "This call returns status linked once they confirm; then go on with what they asked."
      })

    wait =
      Waits.build(
        "account link",
        @user_interaction_auto_wait_seconds,
        "auto_wait",
        %{"tool_call_id" => tool_call_id, "tool_name" => tool}
      )

    {content,
     [
       %{
         "type" => "async_tool_call_started",
         "session_id" => session_id,
         "tool_call_id" => tool_call_id,
         "tool_name" => tool,
         "input" => "{}",
         "status" => "running",
         "completion_mode" => "external_callback",
         "started_at" => SystemsClock.system_time(:millisecond),
         "auto_wait_seconds" => @user_interaction_auto_wait_seconds
       }
       |> Map.merge(CapabilityRequestStore.execution_fields(request)),
       Waits.event(session_id, wait)
     ]}
  end

  defp random_id, do: SystemsRuntime.Proc.random_bytes(8) |> Base.encode16(case: :lower)

  defp adapter do
    case SystemsRuntime.get_env(:salix_agent, :task_request_adapter_mod) do
      nil -> raise "Task requests are not available here"
      module -> module
    end
  end

  defp targets_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{"kind" => %{"type" => "string", "enum" => ["cft_swarm"]}}
    }
  end

  defp list_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "include_archived" => %{"type" => "boolean"},
        "status" => %{
          "type" => "string",
          "enum" => [
            "pending",
            "accepted",
            "replied",
            "completed",
            "cancelled",
            "declined",
            "expired",
            "archived"
          ]
        },
        "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 50}
      }
    }
  end

  defp update_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["request_id", "action"],
      "properties" => %{
        "request_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 64},
        "action" => %{
          "type" => "string",
          "enum" => ["complete", "cancel", "archive", "unarchive"]
        }
      }
    }
  end

  defp report_schema do
    %{
      "type" => "object",
      "properties" => %{
        "request_id" => %{"type" => "string"},
        "task_id" => %{"type" => "string", "description" => "The request's finished Task."},
        "content" => %{"type" => "string"}
      },
      "required" => ["request_id", "task_id", "content"]
    }
  end

  defp send_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["content"],
      "properties" => %{
        "kind" => %{
          "type" => "string",
          "enum" => ["team_workspace", "personal_link", "personal_link_grant", "cft_swarm"]
        },
        "target_ref" => %{"type" => "string", "minLength" => 1, "maxLength" => 512},
        "grant_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 64},
        "workspace_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 64},
        "title" => %{"type" => "string", "minLength" => 1, "maxLength" => 200},
        "content" => %{"type" => "string", "minLength" => 1, "maxLength" => 16_000}
      }
    }
  end
end
