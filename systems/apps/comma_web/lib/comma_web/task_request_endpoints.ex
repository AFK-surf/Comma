defmodule CommaWeb.TaskRequestEndpoints do
  @moduledoc """
  HTTP surface for Task Requests (`Comma.TaskRequests`). Every route needs a
  signed-in session.

  The receiving Workspace's owner:

    * `GET|POST /v1/comma/workspaces/:ws/task-request-grants`: the open
      invites and active grants; a new invite `{mode?, daily_limit?,
      pending_limit?}`, answered with its `invite_url`.
    * `PATCH|DELETE …/task-request-grants/:id`: change a grant's mode or
      limits; revoke it.
    * `GET|PATCH /v1/comma/workspaces/:ws/task-request-own` `{mode}`: how the
      owner's own requests (from a chat app linked to them) are taken.
    * `GET /v1/comma/workspaces/:ws/task-requests?status=pending|all&cursor=` returns
      `{data, next_cursor}`. `GET …/task-requests/:id` reads a received request.
    * `POST …/task-requests/:id/accept` `{title?, content?, runs_on?, model?}`
      creates the Task; `POST …/task-requests/:id/decline` `{reason?}`;
      `POST …/task-requests/:id/archive` archives an ended incoming request.

  The sender:

    * `GET /v1/comma/task-request-invites/:token?workspace_id=`: whose invite
      it is and what accepting it there gives the inviter (`back`);
      `POST …/:token/accept` `{workspace_id?}` makes its grant the caller's;
      with `workspace_id`, the caller's own Workspace, the inviter may send
      back to it (`reciprocal`).
    * `GET /v1/comma/task-request-targets`: where the caller may send;
      `POST …/task-request-targets/:grant_id/requests` `{content, title?,
      client_request_id}` sends one.
    * `GET /v1/comma/sent-task-requests[/:id]`, `PATCH …/:id` (`complete` /
      `cancel` / `archive` / `unarchive`), `POST …/:id/withdraw`,
      `DELETE …/:id` (hide).

  A chat app's user linking their Comma account (`Comma.ProviderUserLinks`):

    * `GET /v1/comma/provider-link-requests/:token`: which chat account a link
      names; `POST …/:token/accept` links it to the caller
      (`CommaWeb.PrivateProviderLinks.accept/3`; `409 identity_conflict` when
      the chat user's organization knows them as a member with another
      account).
    * `GET /v1/comma/provider-links`, `DELETE …/:id`: the caller's links.
  """

  import Plug.Conn

  alias Comma.TaskRequests

  # The invite opens Settings › Task requests with the token filled in.
  @invite_path "/#/settings?category=task-requests&invite="

  def list_grants(conn, workspace_id),
    do:
      run(
        conn,
        200,
        &TaskRequests.list_grants(&1, &2, workspace_id),
        &Enum.map(&1, fn g -> grant_json(g) end)
      )

  def create_invite(conn, workspace_id),
    do:
      run(conn, 201, &TaskRequests.create_invite(&1, &2, workspace_id, body(conn)), &grant_json/1)

  def update_grant(conn, workspace_id, grant_id),
    do:
      run(
        conn,
        200,
        &TaskRequests.update_grant(&1, &2, workspace_id, grant_id, body(conn)),
        &grant_json/1
      )

  def revoke_grant(conn, workspace_id, grant_id) do
    run(conn, 200, fn user, session ->
      with :ok <- TaskRequests.revoke_grant(user, session, workspace_id, grant_id),
           do: {:ok, %{"revoked" => true}}
    end)
  end

  def list_blocked(conn, workspace_id) do
    run(conn, 200, fn user, session ->
      with {:ok, people} <- TaskRequests.list_blocked(user, session, workspace_id),
           do: {:ok, %{"data" => people}}
    end)
  end

  def block_colleague(conn, workspace_id),
    do:
      run(
        conn,
        200,
        &TaskRequests.block_colleague(&1, &2, workspace_id, body(conn)["user_id"])
      )

  def unblock_colleague(conn, workspace_id, user_id),
    do: run(conn, 200, &TaskRequests.unblock_colleague(&1, &2, workspace_id, user_id))

  def own_mode(conn, workspace_id),
    do: run(conn, 200, &TaskRequests.own_mode(&1, &2, workspace_id))

  def set_own_mode(conn, workspace_id),
    do: run(conn, 200, &TaskRequests.set_own_mode(&1, &2, workspace_id, body(conn)))

  def list_incoming(conn, workspace_id) do
    run(conn, 200, fn user, session ->
      with {:ok, page} <-
             TaskRequests.list_incoming(user, session, workspace_id,
               status: conn.query_params["status"],
               cursor: conn.query_params["cursor"],
               archive: conn.query_params["archive"]
             ) do
        _ = CommaWeb.TaskRequestReceipts.backfill_missing(page.data)
        {:ok, page}
      end
    end)
  end

  def incoming_detail(conn, workspace_id, request_id),
    do: run(conn, 200, &TaskRequests.incoming_detail(&1, &2, workspace_id, request_id))

  def accept(conn, workspace_id, request_id),
    do: run(conn, 200, &TaskRequests.accept_request(&1, &2, workspace_id, request_id, body(conn)))

  def decline(conn, workspace_id, request_id),
    do:
      run(conn, 200, &TaskRequests.decline_request(&1, &2, workspace_id, request_id, body(conn)))

  def archive_incoming(conn, workspace_id, request_id),
    do: run(conn, 200, &TaskRequests.archive_incoming(&1, &2, workspace_id, request_id))

  @doc "The owner publishes the reply draft of a request from their organization's chat."
  def publish_cft_reply(conn, workspace_id, request_id),
    do:
      run(
        conn,
        200,
        &CommaWeb.CftPersonalReplies.publish(&1, &2, workspace_id, request_id, body(conn))
      )

  @doc "The owner keeps the reply draft of a request from their organization's chat."
  def suppress_cft_reply(conn, workspace_id, request_id),
    do: run(conn, 200, &CommaWeb.CftPersonalReplies.suppress(&1, &2, workspace_id, request_id))

  def sender_avatar(conn, workspace_id, request_id, avatar_id),
    do:
      avatar(
        conn,
        &TaskRequests.sender_avatar(&1, &2, workspace_id, request_id, avatar_id)
      )

  def recipient_avatar(conn, request_id, avatar_id),
    do:
      avatar(
        conn,
        &TaskRequests.recipient_avatar(&1, &2, request_id, avatar_id, workspace_opts(conn))
      )

  def target_avatar(conn, grant_id, avatar_id),
    do:
      avatar(
        conn,
        &TaskRequests.target_avatar(&1, &2, grant_id, avatar_id, workspace_opts(conn))
      )

  def grant_avatar(conn, workspace_id, grant_id, avatar_id),
    do: avatar(conn, &TaskRequests.grant_avatar(&1, &2, workspace_id, grant_id, avatar_id))

  def colleague_avatar(conn, workspace_id, colleague_workspace_id, avatar_id),
    do:
      avatar(
        conn,
        &Comma.TeamWorkspaces.colleague_avatar(
          &1,
          &2,
          workspace_id,
          colleague_workspace_id,
          avatar_id
        )
      )

  defp avatar(conn, read) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case read.(user, session) do
          {:ok, content_type, body} ->
            conn
            |> put_resp_header("cache-control", "private, max-age=31536000, immutable")
            |> put_resp_content_type(content_type)
            |> send_resp(200, body)

          {:error, reason} ->
            error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  def invite(conn, token),
    do: run(conn, 200, &TaskRequests.invite_preview(&1, &2, token, conn.query_params))

  def accept_invite(conn, token),
    do: run(conn, 200, &TaskRequests.accept_invite(&1, &2, token, body(conn)))

  def targets(conn) do
    run(conn, 200, fn user, session ->
      with {:ok, targets} <- TaskRequests.list_targets(user, session, workspace_opts(conn)),
           do: {:ok, %{"data" => targets}}
    end)
  end

  def send_request(conn, grant_id),
    do:
      run(
        conn,
        201,
        &TaskRequests.send_request(&1, &2, grant_id, body(conn), workspace_opts(conn))
      )

  def sent(conn) do
    run(conn, 200, fn user, session ->
      opts =
        workspace_opts(conn) ++
          if(is_binary(conn.query_params["archive"]),
            do: [archive: conn.query_params["archive"]],
            else: []
          )

      with {:ok, requests} <- TaskRequests.list_sent(user, session, opts) do
        {:ok, %{"data" => requests}}
      end
    end)
  end

  def get_sent(conn, request_id) do
    run(conn, 200, fn user, session ->
      TaskRequests.get_sent(user, session, request_id, workspace_opts(conn))
    end)
  end

  def update_sent(conn, request_id) do
    run(
      conn,
      200,
      &TaskRequests.update_sent_status(
        &1,
        &2,
        request_id,
        body(conn)["action"],
        workspace_opts(conn)
      )
    )
  end

  def withdraw(conn, request_id),
    do: run(conn, 200, &TaskRequests.withdraw(&1, &2, request_id, workspace_opts(conn)))

  def hide_sent(conn, request_id) do
    run(conn, 200, fn user, session ->
      with :ok <- TaskRequests.hide_sent(user, session, request_id, workspace_opts(conn)),
           do: {:ok, %{"hidden" => true}}
    end)
  end

  def link_preview(conn, token),
    do: run(conn, 200, &Comma.ProviderUserLinks.preview(&1, &2, token))

  def accept_link(conn, token),
    do: run(conn, 200, &CommaWeb.PrivateProviderLinks.accept(&1, &2, token))

  def links(conn) do
    run(conn, 200, fn user, session ->
      with {:ok, links} <- Comma.ProviderUserLinks.list(user, session),
           do: {:ok, %{"data" => links}}
    end)
  end

  def remove_link(conn, link_id) do
    run(conn, 200, fn user, session ->
      with :ok <- Comma.ProviderUserLinks.remove(user, session, link_id),
           do: {:ok, %{"removed" => true}}
    end)
  end

  @doc "The web URL that opens an invite token."
  def invite_url(token) do
    String.trim_trailing(SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin), "/") <>
      @invite_path <> token
  end

  defp workspace_opts(conn) do
    case conn.query_params["workspace_id"] do
      ws_id when is_binary(ws_id) and ws_id != "" -> [workspace_id: ws_id]
      _ -> []
    end
  end

  @cft_refusals Comma.CftPersonalHandoff.refusals()

  defp grant_json(grant) do
    case Map.pop(grant, "invite_token") do
      {token, grant} when is_binary(token) -> Map.put(grant, "invite_url", invite_url(token))
      {_none, grant} -> grant
    end
  end

  defp run(conn, status, fun, present \\ & &1) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case fun.(user, session) do
          {:ok, value} -> json(conn, status, present.(value))
          {:error, reason} -> error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp error(conn, {:bad_request, message}), do: json(conn, 400, %{error: message})
  defp error(conn, :forbidden), do: json(conn, 403, %{error: "forbidden"})

  # The Router chat Message is billed like any the owner writes there.
  defp error(conn, {:billing_unavailable, decision}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    json(conn, status, body)
  end

  defp error(conn, {:runs_on, {:billing_unavailable, decision}, _source}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    json(conn, status, body)
  end

  defp error(conn, {:task_model_selection_failed, message}) do
    {status, body} = CommaWeb.BillingErrors.task_model_selection_response(message)
    json(conn, status, body)
  end

  defp error(conn, :own_workspace), do: json(conn, 409, %{error: "own_workspace"})

  # The Team Workspace's owner blocked the sender.
  defp error(conn, :task_request_blocked),
    do: json(conn, 403, %{error: "task_request_blocked"})

  # The chat user is an organization member whose own account this is not.
  defp error(conn, :identity_conflict), do: json(conn, 409, %{error: "identity_conflict"})

  defp error(conn, reason)
       when reason in [
              :task_request_closed,
              :task_request_expired,
              :task_request_grant_limit,
              :task_request_pending,
              :task_request_has_task,
              :task_request_active
            ],
       do: json(conn, 409, %{error: Atom.to_string(reason)})

  defp error(conn, reason)
       when reason in [
              :cft_reply_not_pending,
              :cft_reply_frozen,
              :cft_reply_uncertain,
              :cft_reply_in_flight,
              :cft_reply_not_uncertain
            ],
       do: json(conn, 409, %{error: Atom.to_string(reason)})

  # A live check of a request from an organization refused (`Comma.CftPersonalHandoff`).
  defp error(conn, reason) when reason in @cft_refusals,
    do: json(conn, 403, %{error: Atom.to_string(reason)})

  defp error(conn, reason)
       when reason in [:task_request_daily_limit, :task_request_pending_limit],
       do: json(conn, 429, %{error: Atom.to_string(reason)})

  defp error(conn, :task_request_edit_not_allowed),
    do:
      json(conn, 422, %{
        error: "task_request_edit_not_allowed",
        code: "task_request_edit_not_allowed",
        message: "Request title and content cannot be edited before accepting."
      })

  # The place or model the owner chose for the Task cannot be used.
  defp error(conn, {kind, _reason, _source} = refusal) when kind == :runs_on,
    do: json(conn, 422, task_run_refused_body(conn, refusal))

  defp error(conn, {:model, _reason} = refusal),
    do: json(conn, 422, task_run_refused_body(conn, refusal))

  defp error(conn, reason) when reason in [:not_found, :workspace_not_found],
    do: json(conn, 404, %{error: "not_found"})

  # The Workspace is still being set up (a new member's Team Workspace): the
  # client waits and asks again, as for any Workspace route.
  defp error(conn, :workspace_provisioning) do
    retry_after = Comma.WorkspaceBootstrap.retry_after_seconds()

    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> json(202, %{error: "workspace_provisioning", retry_after_seconds: retry_after})
  end

  defp error(conn, _reason), do: json(conn, 503, %{error: "task_requests_unavailable"})

  defp task_run_refused_body(conn, refusal) do
    locale = Comma.Locale.resolve(conn.assigns[:comma_user], conn)

    base = %{
      error: "task_run_refused",
      code: "task_run_refused",
      message: SalixIM.TaskPlacement.user_message(refusal, locale: locale)
    }

    case refusal_reason(refusal) do
      nil -> base
      reason -> Map.put(base, :reason, reason)
    end
  end

  defp refusal_reason({:runs_on, {reason, _info}, _source}) when is_atom(reason),
    do: Atom.to_string(reason)

  defp refusal_reason({:runs_on, reason, _source}) when is_atom(reason),
    do: Atom.to_string(reason)

  defp refusal_reason({:model, {reason, _info}}) when is_atom(reason),
    do: Atom.to_string(reason)

  defp refusal_reason({:model, reason}) when is_atom(reason),
    do: Atom.to_string(reason)

  defp refusal_reason(_refusal), do: nil

  defp body(conn) do
    case conn.body_params do
      %Plug.Conn.Unfetched{} -> %{}
      params when is_map(params) -> params
      _ -> %{}
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
