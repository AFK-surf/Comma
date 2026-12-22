defmodule Comma.TaskRequests do
  @moduledoc """
  Task Requests: one person asks another person's Workspace for a Task.

  A Task Request Grant is the receiving Workspace owner's permission for one
  person to send requests. The owner creates it as an invite; its token is the
  only authority until a signed-in person accepts it, and that person alone
  holds the grant from then on. The owner sets its mode (`review`: each request
  waits for the owner; `auto_accept`: a request becomes a Task at once), a
  daily limit and a pending limit, and can revoke it. Nobody can ask for a
  grant: without an active one a send is refused and the owner sees nothing.

  A Task Request runs nothing and costs nothing until it is accepted. The
  owner accepts it with its original words (and may choose its place and model),
  which creates an ordinary Task in the Workspace, or declines it. Only the owner's own session
  accepts: no Agent can. An `auto_accept` request becomes a Task only where the
  Workspace would run it inside Comma or on its Cloud VM; one that would run on
  the owner's own station waits for the owner like a `review` one. A pending
  request expires after seven days (`expired`, a projection, not a stored
  status). The sender sees each request's sender-owned lifecycle status
  (`sender_status`) and any published reply, never the recipient's internal
  Task status or the rest of the Task.

  A person also sends requests to their own Workspace, from a chat app linked
  to their account (a Comma for Teams Router): owning it is the authority, so
  such a request names no grant and counts against the default limits. It
  waits for them, or becomes a Task at once when they set their own requests to
  accept automatically (`own_request_mode`, the same rule as an `auto_accept`
  grant). It is only incoming, never among their sent ones.
  See `docs/architecture/DOMAIN_CONCEPTS.md` (Task Request).
  """

  import Ecto.Query
  require Logger

  alias Comma.Data.{TaskRequest, TaskRequestGrant, Workspace}
  alias Comma.{CftPersonalHandoff, Repo, Workspaces}

  @invite_ttl_seconds 7 * 24 * 3600
  @request_ttl_seconds 7 * 24 * 3600
  @token_bytes 32
  @token_pattern ~r/\A[A-Za-z0-9_-]{43}\z/
  @modes ~w(review auto_accept)
  @default_daily_limit 20
  @default_pending_limit 10
  @max_daily_limit 200
  @max_pending_limit 50
  # A Workspace lists at most this many grants; an owner revokes one to add more.
  @grant_limit 100
  # The colleagues of an org a Team Workspace lists as targets (as `Comma.TeamWorkspaces.list_colleagues/3`).
  @colleague_limit 200
  # A colleague's Team Workspace as a target before any request made its grant.
  @colleague_target "colleague:"
  @page_limit 50
  @title_bytes 200
  @content_bytes 16_000
  @reason_bytes 1_000
  # What a Router reports for a request, in characters.
  @reply_chars 4_000

  ## Owner: grants

  @doc "The Workspace's invites that are still open and its active grants, newest first."
  def list_grants(user, session, workspace_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id) do
      now = now()
      grant_limit = if workspace["kind"] == "team", do: @colleague_limit, else: @grant_limit

      grants =
        from(grant in TaskRequestGrant,
          where:
            grant.workspace_id == ^workspace["id"] and
              (grant.status == "active" or
                 (grant.status == "invited" and grant.invite_expires_at > ^now)),
          order_by: [desc: grant.inserted_at, desc: grant.id],
          limit: ^grant_limit
        )
        |> Repo.all()

      users = users(Enum.map(grants, & &1.grantee_user_id))
      {:ok, Enum.map(grants, &owner_grant_view(&1, users))}
    end
  end

  @doc """
  Creates an invite. Its token is in the answer and in the owner's list until
  someone accepts it or it expires.
  """
  def create_invite(user, session, workspace_id, attrs) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         :ok <- Workspaces.Capabilities.check(workspace["kind"], :external_task_requests),
         {:ok, settings} <- settings(attrs, %{}),
         :ok <- below_grant_limit(workspace["id"]) do
      now = now()

      %TaskRequestGrant{
        id: new_id("trg_"),
        workspace_id: workspace["id"],
        created_by: user["id"],
        invite_token: new_token(),
        invite_expires_at: DateTime.add(now, @invite_ttl_seconds, :second),
        status: "invited",
        mode: settings.mode,
        daily_limit: settings.daily_limit,
        pending_limit: settings.pending_limit
      }
      |> Repo.insert()
      |> case do
        {:ok, grant} -> {:ok, owner_grant_view(grant, %{})}
        {:error, _changeset} -> {:error, :task_requests_unavailable}
      end
    end
  end

  @doc "Changes a grant's mode or limits."
  def update_grant(user, session, workspace_id, grant_id, attrs) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         %TaskRequestGrant{status: status} = grant when status in ~w(invited active) <-
           get_grant(workspace["id"], grant_id),
         {:ok, settings} <-
           settings(attrs, %{
             mode: grant.mode,
             daily_limit: grant.daily_limit,
             pending_limit: grant.pending_limit
           }),
         :ok <- disallow_org_grant_auto_accept(grant, settings) do
      {:ok, grant} = grant |> Ecto.Changeset.change(Map.to_list(settings)) |> Repo.update()
      {:ok, owner_grant_view(grant, users([grant.grantee_user_id]))}
    else
      nil -> {:error, :not_found}
      %TaskRequestGrant{} -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp disallow_org_grant_auto_accept(%TaskRequestGrant{org_id: org_id}, %{mode: mode})
       when is_binary(org_id) and mode != "review",
       do: {:error, :forbidden}

  defp disallow_org_grant_auto_accept(_grant, _settings), do: :ok

  @doc """
  Revokes a grant or an open invite. Its pending requests are declined, so a
  revoked sender leaves nothing waiting.
  """
  def revoke_grant(user, session, workspace_id, grant_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         %TaskRequestGrant{} = grant <- get_grant(workspace["id"], grant_id) do
      revoke!(grant)
      :ok
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp revoke!(%TaskRequestGrant{} = grant) do
    Repo.transaction(fn -> revoke_in_transaction!(grant) end)
    |> tap(fn
      # The grantee and whoever had requests waiting hear of the change in the grant's domain.
      {:ok, senders} ->
        [grant.grantee_user_id | senders]
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()
        |> Enum.each(&sent_changed(&1, grant.org_id))

      _error ->
        :ok
    end)
  end

  # Revokes the grant and declines its waiting requests; the senders of those.
  defp revoke_in_transaction!(%TaskRequestGrant{} = grant) do
    now = now()

    from(g in TaskRequestGrant,
      where: g.id == ^grant.id and g.status not in ["revoked", "blocked"]
    )
    |> Repo.update_all(
      set: [status: "revoked", invite_token: nil, revoked_at: now, updated_at: now]
    )

    {_count, senders} =
      from(r in TaskRequest,
        where: r.grant_id == ^grant.id and r.status == "pending",
        select: r.sender_user_id
      )
      |> Repo.update_all(set: [status: "declined", decided_at: now, updated_at: now])

    senders
  end

  ## Owner: requests

  @doc """
  A page of the Workspace's requests. `pending` (the default) lists requests
  still waiting, newest first. `all` lists open reply drafts first, then
  unexpired pending requests, then history. Each group is ordered by update time.
  Pass the returned cursor to continue the same list.
  """
  def list_incoming(user, session, workspace_id, opts \\ []) do
    now = now()

    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         {:ok, filter} <- incoming_filter(Keyword.get(opts, :status)),
         {:ok, archive_mode} <- incoming_archive_filter(Keyword.get(opts, :archive)),
         scope =
           if(archive_mode == :include,
             do: [workspace["id"], Atom.to_string(filter), "include"],
             else: [workspace["id"], Atom.to_string(filter)]
           ),
         {:ok, as_of, cursor} <- incoming_cursor(Keyword.get(opts, :cursor), scope, now) do
      ranked =
        TaskRequest
        |> where([r], r.workspace_id == ^workspace["id"])
        |> then(fn q ->
          if archive_mode == :include,
            do: q,
            else: where(q, [r], is_nil(r.recipient_archived_at))
        end)
        |> rank_incoming(filter, as_of)

      page =
        from(r in subquery(ranked),
          order_by: [desc: r.tier, desc: r.updated_at, desc: r.inserted_at, desc: r.id],
          limit: @page_limit + 1
        )
        |> after_incoming(cursor)

      {rows, rest} =
        from(p in subquery(page),
          join: r in TaskRequest,
          on: r.id == p.id,
          order_by: [desc: p.tier, desc: p.updated_at, desc: p.inserted_at, desc: p.id],
          select: {r, p.tier, p.updated_at}
        )
        |> Repo.all()
        |> Enum.split(@page_limit)

      users = users(Enum.map(rows, fn {r, _, _} -> r.sender_user_id end))
      data = Enum.map(rows, fn {r, _, _} -> incoming_view(r, users, now) end)
      next_cursor = if rest != [], do: encode_incoming_cursor(List.last(rows), scope, as_of)
      {:ok, %{data: data, next_cursor: next_cursor}}
    end
  end

  @doc "Reads one received request for its Workspace owner."
  def incoming_detail(user, session, workspace_id, request_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         %TaskRequest{} = request <- get_incoming(workspace["id"], request_id) do
      {:ok, incoming_view(request, users([request.sender_user_id]), now())}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp rank_incoming(query, :pending, as_of) do
    from(r in query,
      where: r.status == "pending" and r.expires_at > ^as_of,
      select: %{tier: 1, updated_at: r.inserted_at, inserted_at: r.inserted_at, id: r.id}
    )
  end

  defp rank_incoming(query, :all, as_of) do
    from(r in query,
      select: %{
        tier:
          type(
            fragment(
              """
              CASE
                WHEN ? IN ('pending_review', 'publishing', 'publish_uncertain') THEN 2
                WHEN ? = 'pending' AND (? IS NULL OR ? > ?) THEN 1
                ELSE 0
              END
              """,
              r.cft_reply_status,
              r.status,
              r.expires_at,
              r.expires_at,
              type(^as_of, :utc_datetime_usec)
            ),
            :integer
          ),
        updated_at: r.updated_at,
        inserted_at: r.inserted_at,
        id: r.id
      }
    )
  end

  defp after_incoming(query, nil), do: query

  defp after_incoming(query, {tier, updated_at, inserted_at, id}) do
    from(r in query,
      where:
        fragment(
          "(?, ?, ?, ?) < (?, ?, ?, ?)",
          r.tier,
          r.updated_at,
          r.inserted_at,
          r.id,
          ^tier,
          type(^updated_at, :utc_datetime_usec),
          type(^inserted_at, :utc_datetime_usec),
          ^id
        )
    )
  end

  defp incoming_cursor(nil, _scope, now), do: {:ok, now, nil}

  defp incoming_cursor(cursor, scope, now) when is_binary(cursor) and byte_size(cursor) <= 1024 do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, [^scope, as_of, tier, updated, inserted, id]} <- Jason.decode(json),
         true <- tier in 0..2 and is_binary(id) and is_integer(as_of),
         true <- is_integer(updated) and is_integer(inserted),
         {:ok, as_of} <- DateTime.from_unix(as_of, :microsecond),
         true <- DateTime.compare(as_of, now) != :gt,
         {:ok, updated_at} <- DateTime.from_unix(updated, :microsecond),
         {:ok, inserted_at} <- DateTime.from_unix(inserted, :microsecond) do
      {:ok, as_of, {tier, updated_at, inserted_at, id}}
    else
      _ -> {:error, {:bad_request, "invalid cursor"}}
    end
  end

  defp incoming_cursor(_cursor, _scope, _now), do: {:error, {:bad_request, "invalid cursor"}}

  defp encode_incoming_cursor({request, tier, updated_at}, scope, as_of) do
    [
      scope,
      DateTime.to_unix(as_of, :microsecond),
      tier,
      DateTime.to_unix(updated_at, :microsecond),
      DateTime.to_unix(request.inserted_at, :microsecond),
      request.id
    ]
    |> Jason.encode!()
    |> Base.url_encode64(padding: false)
  end

  @doc """
  Accepts a pending request. By default (`to: "task"`) it creates its Task in
  the Workspace with the request's immutable words and an optional place
  (`runs_on`) and model (`model`), checked as any Task's are. Modifying `title`
  or `content` on accept is refused (`:task_request_edit_not_allowed`). With
  `to: "router"` the owner sends it to their Router's chat as their own
  Message, and the Router decides what to do.
  Accepting again answers the first acceptance.
  """
  def accept_request(user, session, workspace_id, request_id, attrs \\ %{}) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         {:ok, edit} <- accept_edit(attrs),
         %TaskRequest{} = request <- get_incoming(workspace["id"], request_id) do
      users = users([request.sender_user_id])

      case request.status do
        # `accepted` is the decision; what it starts may have been cut short.
        # Making the Task and sending the Router Message are both idempotent
        # (`client_request_id`), so accepting again finishes what is left: a
        # Task acceptance until it has its Task, a Router one every time.
        "accepted" when request.accepted_as == "task" and is_nil(request.task_id) ->
          with :ok <- ensure_request_unchanged(request, edit) do
            cft_checked(request, fn -> start_task(workspace, request, edit, users, :owner) end)
          end

        "accepted" when request.accepted_as == "router" ->
          with :ok <- ensure_request_unchanged(request, edit) do
            cft_checked(request, fn ->
              to_router(user, session, workspace, request, edit, users)
            end)
          end

        "accepted" ->
          {:ok, incoming_view(request, users, now())}

        "pending" ->
          cond do
            expired?(request, now()) ->
              {:error, :task_request_expired}

            true ->
              with :ok <- ensure_request_unchanged(request, edit) do
                if edit["to"] == "router" do
                  cft_checked(request, fn ->
                    to_router(user, session, workspace, request, edit, users)
                  end)
                else
                  cft_checked(request, fn ->
                    start_task(workspace, request, edit, users, :owner)
                  end)
                end
              end
          end

        _other ->
          {:error, :task_request_closed}
      end
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  # A request from an organization starts nothing unless its live checks pass
  # now (`Comma.CftPersonalHandoff`).
  defp cft_checked(request, run) do
    if CftPersonalHandoff.cft_personal?(request) do
      with :ok <- CftPersonalHandoff.verify_request(request), do: run.()
    else
      run.()
    end
  end

  @doc """
  The avatar of a request's sender at `avatar_id`, for the Workspace owner who
  received the request: `{:ok, content_type, body}`.
  """
  def sender_avatar(user, session, workspace_id, request_id, avatar_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         %TaskRequest{} = request <- get_incoming(workspace["id"], request_id) do
      Comma.ProfileAvatar.fetch(request.sender_user_id, avatar_id)
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc "Declines a pending request, with an optional reason the sender sees."
  def decline_request(user, session, workspace_id, request_id, attrs \\ %{}) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         {:ok, reason} <- optional_text(attrs["reason"], @reason_bytes),
         %TaskRequest{} = request <- get_incoming(workspace["id"], request_id) do
      now = now()

      case close_pending(request, "declined", now, decline_reason: reason) do
        {1, _} ->
          users = users([request.sender_user_id])

          {:ok,
           incoming_view(
             %{request | status: "declined", decline_reason: reason, decided_at: now},
             users,
             now
           )}

        {0, _} ->
          {:error, :task_request_closed}
      end
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @active_cft_reply_statuses ~w(pending_review publishing publish_uncertain)

  @doc """
  Archives an ended incoming request (`declined`, `withdrawn`, or `expired`,
  with no in-progress CFT reply) from the recipient's lists
  (`recipient_archived_at`). A pending request must be declined first; an
  accepted request is managed through its Task or Router conversation, not
  tombstoned via `recipient_archived_at`.
  """
  def archive_incoming(user, session, workspace_id, request_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         %TaskRequest{} = request <- get_incoming(workspace["id"], request_id) do
      now = now()

      case incoming_archive_refusal(request, now) do
        {:error, _reason} = error ->
          error

        :ok when not is_nil(request.recipient_archived_at) ->
          {:ok, incoming_view(request, users([request.sender_user_id]), now)}

        :ok ->
          {updated, rows} =
            from(r in TaskRequest,
              where:
                r.id == ^request.id and is_nil(r.recipient_archived_at) and
                  (r.status in ["declined", "withdrawn"] or
                     (r.status == "pending" and not is_nil(r.expires_at) and
                        r.expires_at <= ^now)) and
                  (is_nil(r.cft_reply_status) or
                     r.cft_reply_status not in ^@active_cft_reply_statuses),
              select: r
            )
            |> Repo.update_all(set: [recipient_archived_at: now, updated_at: now])

          case rows do
            [archived] ->
              if updated == 1, do: incoming_changed(workspace["id"])
              {:ok, incoming_view(archived, users([archived.sender_user_id]), now)}

            [] ->
              case Repo.get(TaskRequest, request.id) do
                %TaskRequest{recipient_archived_at: archived_at} = fresh
                when not is_nil(archived_at) ->
                  {:ok, incoming_view(fresh, users([fresh.sender_user_id]), now)}

                %TaskRequest{} = fresh ->
                  case incoming_archive_refusal(fresh, now) do
                    {:error, _reason} = error -> error
                    :ok -> {:error, :task_request_closed}
                  end

                nil ->
                  {:error, :not_found}
              end
          end
      end
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp incoming_archive_refusal(%TaskRequest{} = request, now) do
    current = status(request, now)

    cond do
      request.cft_reply_status in @active_cft_reply_statuses ->
        {:error, :cft_reply_in_flight}

      current == "pending" ->
        {:error, :task_request_pending}

      current == "accepted" and is_binary(request.task_id) ->
        {:error, :task_request_has_task}

      current == "accepted" ->
        {:error, :task_request_active}

      true ->
        :ok
    end
  end

  ## Sender: invites

  @doc """
  Who an invite is from, for the person about to accept it. With `workspace_id`,
  `back` says what accepting there would give the inviter: that Workspace and
  the mode their requests would run in, or nil when they could not send back.
  """
  def invite_preview(user, session, token, attrs \\ %{}) do
    with :ok <- full_session(session),
         {:ok, own} <- reciprocal_workspace(user, session, attrs),
         {:ok, grant, workspace} <- open_invite(token) do
      inviter = workspace.owner_user_id
      owner = users([inviter])[inviter]
      own_invite? = inviter == user["id"]

      back =
        case !own_invite? && back_grant(own, inviter) do
          {_held_or_new, mode} -> %{"workspace" => Map.take(own, ~w(id name)), "mode" => mode}
          _nothing -> nil
        end

      {:ok,
       %{
         "workspace" => workspace_view(workspace, owner),
         "mode" => grant.mode,
         "own" => own_invite?,
         "back" => back,
         "expires_at" => unix(grant.invite_expires_at)
       }}
    end
  end

  @doc """
  Accepts an invite: its grant becomes the signed-in person's. A grant they
  already held for the Workspace is revoked first, so the newest settings win.
  The owner cannot accept their own invite.

  With `workspace_id`, a `standard` Workspace the person owns, accepting also
  lets the inviter send requests back to it: the person grants the inviter
  that Workspace in `review` mode with the default limits, unless the inviter
  already holds an active grant there (its settings stay) or the Workspace is
  at its grant limit. A Workspace they cannot grant from grants nothing; the
  answer's `reciprocal` says whether the inviter can send back. One invite so
  connects two people both ways; each owner revokes their own side alone.
  """
  def accept_invite(user, session, token, attrs \\ %{}) do
    with :ok <- full_session(session),
         {:ok, own} <- reciprocal_workspace(user, session, attrs),
         {:ok, grant, workspace} <- open_invite(token),
         false <- workspace.owner_user_id == user["id"] do
      now = now()

      Repo.transaction(fn ->
        from(g in TaskRequestGrant,
          where:
            g.workspace_id == ^workspace.id and g.grantee_user_id == ^user["id"] and
              g.status == "active"
        )
        |> Repo.all()
        |> Enum.each(&revoke!/1)

        from(g in TaskRequestGrant, where: g.id == ^grant.id and g.status == "invited")
        |> Repo.update_all(
          set: [
            status: "active",
            grantee_user_id: user["id"],
            invite_token: nil,
            accepted_at: now,
            updated_at: now
          ]
        )
        |> case do
          {1, _} -> grant_back!(own, user, workspace, now)
          {0, _} -> Repo.rollback(:not_found)
        end
      end)
      |> case do
        {:ok, back} ->
          # The inviter's clients read again: their invite is now a person,
          # and the person's Workspace may be among their targets.
          incoming_changed(workspace.id)
          sent_changed(workspace.owner_user_id, workspace.org_id)
          if back, do: incoming_changed(own["id"])

          grant = Repo.get!(TaskRequestGrant, grant.id)

          {:ok,
           target_view(grant, workspace, users([workspace.owner_user_id]), %{}, now)
           |> Map.put("reciprocal", back)}

        {:error, _reason} = error ->
          error
      end
    else
      true -> {:error, :own_workspace}
      {:error, _reason} = error -> error
    end
  end

  defp reciprocal_workspace(user, session, attrs) when is_map(attrs) do
    case attrs["workspace_id"] do
      nil ->
        {:ok, nil}

      # A Workspace the person cannot grant from (a guest's, a team's, one not ready)
      # leaves the invite one way (`reciprocal: false`).
      id when is_binary(id) ->
        case Workspaces.authorize_capability(user, session, id, :external_task_requests) do
          {:ok, %{"kind" => "standard"} = workspace} -> {:ok, workspace}
          _ -> {:ok, nil}
        end

      _ ->
        {:error, {:bad_request, "workspace_id must be a string"}}
    end
  end

  defp reciprocal_workspace(_user, _session, _attrs), do: {:ok, nil}

  # What the inviter would have in the person's own Workspace: the grant they
  # hold there, a new one, or nothing.
  defp back_grant(nil, _inviter), do: nil

  defp back_grant(own, inviter) do
    held =
      Repo.one(
        from(g in TaskRequestGrant,
          where:
            g.workspace_id == ^own["id"] and g.grantee_user_id == ^inviter and
              g.status == "active",
          select: g.mode
        )
      )

    cond do
      held -> {:held, held}
      below_grant_limit(own["id"]) == :ok -> {:new, "review"}
      true -> nil
    end
  end

  # Answers whether the inviter can send to the person's own Workspace now.
  defp grant_back!(own, user, %Workspace{owner_user_id: inviter}, now) do
    case back_grant(own, inviter) do
      {:held, _mode} ->
        true

      {:new, mode} ->
        Repo.insert!(%TaskRequestGrant{
          id: new_id("trg_"),
          workspace_id: own["id"],
          created_by: user["id"],
          grantee_user_id: inviter,
          status: "active",
          mode: mode,
          daily_limit: @default_daily_limit,
          pending_limit: @default_pending_limit,
          accepted_at: now
        })

        true

      nil ->
        false
    end
  end

  @doc """
  Idempotently ensures an active org-scoped `mode: "review"` Task Request grant
  from `target_workspace` (a `kind: "team"` Workspace) to `grantee_user_id`.
  """
  def ensure_org_colleague_grant(
        %Workspace{kind: "team", org_id: org_id, status: "active"} = target_ws,
        grantee_user_id
      )
      when is_binary(org_id) and is_binary(grantee_user_id) do
    # The owner's block and this grant take the Workspace row first, one after the other.
    Repo.transaction(fn ->
      lock_workspace!(target_ws.id)

      if blocked?(org_id, target_ws.id, grantee_user_id) do
        Repo.rollback(:task_request_blocked)
      else
        case insert_org_colleague_grant(target_ws, grantee_user_id) do
          {:ok, view} -> view
          {:error, reason} -> Repo.rollback(reason)
        end
      end
    end)
  end

  def ensure_org_colleague_grant(_target_ws, _grantee_user_id), do: {:error, :forbidden}

  defp lock_workspace!(workspace_id) do
    Repo.one!(
      from(w in Workspace, where: w.id == ^workspace_id, lock: "FOR UPDATE", select: w.id)
    )
  end

  defp blocked?(org_id, workspace_id, user_id) do
    Repo.exists?(
      from(g in TaskRequestGrant,
        where:
          g.org_id == ^org_id and g.workspace_id == ^workspace_id and
            g.grantee_user_id == ^user_id and g.status == "blocked"
      )
    )
  end

  defp insert_org_colleague_grant(%Workspace{org_id: org_id} = target_ws, grantee_user_id) do
    now = now()

    case find_active_org_grant(org_id, target_ws.id, grantee_user_id) do
      %TaskRequestGrant{} = existing ->
        {:ok, owner_grant_view(existing, users([grantee_user_id]))}

      nil ->
        %TaskRequestGrant{
          id: new_id("trg_"),
          workspace_id: target_ws.id,
          org_id: org_id,
          created_by: grantee_user_id,
          grantee_user_id: grantee_user_id,
          status: "active",
          mode: "review",
          daily_limit: @default_daily_limit,
          pending_limit: @default_pending_limit,
          accepted_at: now
        }
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.unique_constraint([:org_id, :workspace_id, :grantee_user_id],
          name: :comma_task_request_grants_org_ws_grantee_uidx
        )
        |> Ecto.Changeset.unique_constraint([:workspace_id, :grantee_user_id],
          name: :comma_task_request_grants_active_grantee_index
        )
        |> then(fn cs ->
          try do
            Repo.insert(cs)
          rescue
            Ecto.ConstraintError -> {:error, :constraint_conflict}
          end
        end)
        |> case do
          {:ok, grant} ->
            {:ok, owner_grant_view(grant, users([grantee_user_id]))}

          {:error, _conflict_or_cs} ->
            case find_active_org_grant(org_id, target_ws.id, grantee_user_id) do
              %TaskRequestGrant{} = existing ->
                {:ok, owner_grant_view(existing, users([grantee_user_id]))}

              nil ->
                {:error, :task_requests_unavailable}
            end
        end
    end
  end

  @doc """
  The owner of a Team Workspace blocks a colleague of its org: the colleague's
  grant to the Workspace is revoked (their waiting requests declined), and no
  grant to it is made again (`ensure_org_colleague_grant/2`) until the owner
  unblocks them. The block is a grant row in status `blocked`.
  """
  def block_colleague(user, session, workspace_id, colleague_user_id) do
    with {:ok, workspace, colleague} <-
           colleague_of(user, session, workspace_id, colleague_user_id) do
      org_id = workspace.org_id

      Repo.transaction(fn ->
        lock_workspace!(workspace.id)

        senders =
          from(g in TaskRequestGrant,
            where:
              g.workspace_id == ^workspace.id and g.grantee_user_id == ^colleague.id and
                g.status == "active"
          )
          |> Repo.all()
          |> Enum.flat_map(&revoke_in_transaction!/1)

        unless blocked?(org_id, workspace.id, colleague.id) do
          Repo.insert!(%TaskRequestGrant{
            id: new_id("trg_"),
            workspace_id: workspace.id,
            org_id: org_id,
            created_by: user["id"],
            grantee_user_id: colleague.id,
            status: "blocked",
            mode: "review",
            daily_limit: @default_daily_limit,
            pending_limit: @default_pending_limit
          })
        end

        senders
      end)
      |> case do
        {:ok, senders} ->
          [colleague.id | senders] |> Enum.uniq() |> Enum.each(&sent_changed(&1, org_id))
          incoming_changed(workspace.id)
          audit_block(workspace, colleague, "blocked")
          {:ok, %{"blocked" => true, "user_id" => colleague.id}}

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc "The owner unblocks a colleague: they reach the Workspace again as any colleague does."
  def unblock_colleague(user, session, workspace_id, colleague_user_id)
      when is_binary(colleague_user_id) and colleague_user_id != "" do
    with {:ok, %{"kind" => "team"} = view} <- authorize_owner(user, session, workspace_id),
         %Workspace{org_id: org_id} = workspace when is_binary(org_id) <-
           Repo.get(Workspace, view["id"]),
         false <- colleague_user_id == user["id"] do
      now = now()

      case from(g in TaskRequestGrant,
             where:
               g.org_id == ^org_id and g.workspace_id == ^workspace.id and
                 g.grantee_user_id == ^colleague_user_id and g.status == "blocked"
           )
           |> Repo.update_all(set: [status: "revoked", revoked_at: now, updated_at: now]) do
        {count, _} when count > 0 ->
          sent_changed(colleague_user_id, org_id)
          incoming_changed(workspace.id)
          audit_block(workspace, %{id: colleague_user_id}, "unblocked")
          {:ok, %{"blocked" => false, "user_id" => colleague_user_id}}

        {0, _} ->
          case colleague_of(user, session, workspace_id, colleague_user_id) do
            {:ok, _ws, _colleague} ->
              {:ok, %{"blocked" => false, "user_id" => colleague_user_id}}

            {:error, _reason} = error ->
              error
          end
      end
    else
      {:ok, _not_team} -> {:error, :forbidden}
      {:error, _reason} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def unblock_colleague(_user, _session, _workspace_id, _colleague_user_id),
    do: {:error, {:bad_request, "user_id is required"}}

  @doc "The colleagues the owner of a Team Workspace blocked, as people (at most `@colleague_limit`)."
  def list_blocked(user, session, workspace_id) do
    with {:ok, %{"kind" => "team"} = workspace} <- authorize_owner(user, session, workspace_id) do
      ids =
        Repo.all(
          from(g in TaskRequestGrant,
            where: g.workspace_id == ^workspace["id"] and g.status == "blocked",
            order_by: [desc: g.inserted_at],
            limit: @colleague_limit,
            select: g.grantee_user_id
          )
        )

      people = users(ids)
      {:ok, ids |> Enum.map(&person(people[&1])) |> Enum.reject(&is_nil/1)}
    else
      {:ok, _not_team} -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  # The owner's Team Workspace and a person who is another member of its org
  # (an active Team Workspace of theirs in the org, as `list_colleagues/3` lists).
  defp colleague_of(user, session, workspace_id, colleague_user_id)
       when is_binary(colleague_user_id) and colleague_user_id != "" do
    with {:ok, %{"kind" => "team"} = view} <- authorize_owner(user, session, workspace_id),
         %Workspace{org_id: org_id} = workspace when is_binary(org_id) <-
           Repo.get(Workspace, view["id"]),
         false <- colleague_user_id == user["id"],
         true <-
           Repo.exists?(
             from(w in Workspace,
               where:
                 w.kind == "team" and w.org_id == ^org_id and
                   w.owner_user_id == ^colleague_user_id and
                   w.status in ["active", "suspended"]
             )
           ),
         %Comma.Accounts.User{} = colleague <- user(colleague_user_id) do
      {:ok, workspace, colleague}
    else
      {:ok, _not_team} -> {:error, :forbidden}
      {:error, _reason} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp colleague_of(_user, _session, _workspace_id, _colleague_user_id),
    do: {:error, {:bad_request, "user_id is required"}}

  # The org's audit log (CFT) says who blocked or unblocked whom. Written after
  # the block commits; a failed write is logged and does not undo the block.
  defp audit_block(%Workspace{} = workspace, colleague, action) do
    colleague_bft_user_id =
      Repo.one(
        from(w in Workspace,
          where:
            w.kind == "team" and w.org_id == ^workspace.org_id and
              w.owner_user_id == ^colleague.id and not is_nil(w.bft_user_id),
          order_by: [desc: w.updated_at],
          limit: 1,
          select: w.bft_user_id
        )
      )

    case Comma.Ports.CftBridge.record_colleague_block(%{
           org_id: workspace.org_id,
           actor_bft_user_id: workspace.bft_user_id,
           colleague_bft_user_id: colleague_bft_user_id,
           action: action,
           comma_user_id: workspace.owner_user_id,
           workspace_id: workspace.id
         }) do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("task_request_block_audit_failed reason=#{inspect(reason)}")
        :ok
    end
  end

  defp find_active_org_grant(org_id, workspace_id, grantee_user_id) do
    Repo.one(
      from(g in TaskRequestGrant,
        where:
          g.org_id == ^org_id and g.workspace_id == ^workspace_id and
            g.grantee_user_id == ^grantee_user_id and g.status == "active",
        limit: 1
      )
    )
  end

  ## Sender: requests

  @doc "The Workspaces the signed-in person may send requests to, with what they have left today."
  def list_targets(user, session, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_domain(user, session, opts) do
      now = now()

      target_limit = if match?({:org, _}, domain), do: @colleague_limit, else: @grant_limit

      query =
        from(grant in TaskRequestGrant,
          join: workspace in Workspace,
          on: workspace.id == grant.workspace_id,
          where:
            grant.grantee_user_id == ^user["id"] and grant.status == "active" and
              workspace.status == "active",
          order_by: [desc: grant.accepted_at, desc: grant.id],
          limit: ^target_limit,
          select: {grant, workspace}
        )
        |> scope_grants_domain(domain)

      rows = Repo.all(query)

      colleagues = colleague_workspaces(user, domain)

      owners =
        users(
          Enum.map(rows, fn {_grant, workspace} -> workspace.owner_user_id end) ++
            Enum.map(colleagues, & &1.owner_user_id)
        )

      counts = usage(Enum.map(rows, fn {grant, _workspace} -> grant.id end), now)

      {:ok,
       Enum.map(rows, fn {grant, workspace} ->
         target_view(grant, workspace, owners, counts, now)
       end) ++ Enum.map(colleagues, &colleague_target_view(&1, owners, now))}
    end
  end

  # In a Team Workspace every colleague of the org is a target without a grant
  # (`colleague:<workspace_id>`): the first request to one makes its `review`
  # grant (`ensure_org_colleague_grant/2`). Only the active Team Workspaces of
  # active members, at most `@colleague_limit`, by the org index; none whose
  # owner blocked the person, and none already reached through a grant.
  defp colleague_workspaces(_user, :personal), do: []

  defp colleague_workspaces(user, {:org, org_id}) do
    user_id = user["id"]

    Repo.all(
      from(w in Workspace,
        as: :w,
        join: u in Comma.Accounts.User,
        on: u.id == w.owner_user_id,
        join: m in Comma.Data.WorkspaceMembership,
        on:
          m.workspace_id == w.id and m.user_id == w.owner_user_id and m.role == "owner" and
            m.status == "active",
        where:
          w.kind == "team" and w.org_id == ^org_id and w.status == "active" and
            not is_nil(w.bft_user_id) and w.owner_user_id != ^user_id and
            u.status == "active" and
            not exists(
              from(g in TaskRequestGrant,
                where:
                  g.org_id == ^org_id and g.workspace_id == parent_as(:w).id and
                    g.grantee_user_id == ^user_id and g.status in ["active", "blocked"]
              )
            ),
        order_by: [asc: u.name, asc: u.email, asc: w.id],
        limit: @colleague_limit
      )
    )
  end

  defp colleague_target_view(%Workspace{} = workspace, owners, now) do
    %{
      "grant_id" => @colleague_target <> workspace.id,
      "workspace" => workspace_view(workspace, owners[workspace.owner_user_id]),
      "mode" => "review",
      "daily_limit" => @default_daily_limit,
      "pending_limit" => @default_pending_limit,
      "sent_today" => 0,
      "pending" => 0,
      "accepted_at" => unix(now)
    }
  end

  @doc "How the owner's own requests to their Workspace are taken: `%{\"mode\" => \"review\" | \"auto_accept\"}`."
  def own_mode(user, session, workspace_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id) do
      {:ok, %{"mode" => Repo.get!(Workspace, workspace["id"]).own_request_mode}}
    end
  end

  @doc "Sets how the owner's own requests to their Workspace are taken (`mode`)."
  def set_own_mode(user, session, workspace_id, attrs) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         mode when mode in @modes <- (is_map(attrs) && attrs["mode"]) || nil do
      {1, _} =
        from(w in Workspace, where: w.id == ^workspace["id"])
        |> Repo.update_all(set: [own_request_mode: mode, updated_at: now()])

      {:ok, %{"mode" => mode}}
    else
      {:error, _reason} = error -> error
      _ -> {:error, {:bad_request, "mode must be review or auto_accept"}}
    end
  end

  @doc "The person's own Workspaces, which they send requests to without a grant."
  def own_targets(user, opts \\ []) do
    query =
      case Keyword.get(opts, :org_id) do
        org_id when is_binary(org_id) and org_id != "" ->
          from(workspace in Workspace,
            where:
              workspace.owner_user_id == ^user["id"] and workspace.kind == "team" and
                workspace.org_id == ^org_id and workspace.status == "active",
            order_by: [asc: workspace.inserted_at, asc: workspace.id],
            limit: @grant_limit
          )

        _personal ->
          from(workspace in Workspace,
            where:
              workspace.owner_user_id == ^user["id"] and workspace.kind == "standard" and
                workspace.status == "active",
            order_by: [asc: workspace.inserted_at, asc: workspace.id],
            limit: @grant_limit
          )
      end

    {:ok,
     query
     |> Repo.all()
     |> Enum.map(&%{"workspace_id" => &1.id, "workspace" => &1.name})}
  end

  @doc """
  Sends a request to the person's own Workspace `workspace_id`, as
  `send_request/5` does through a grant; `client_request_id` makes a retry
  answer the first send. `opts[:source]` is the chat message it was asked in,
  as for `send_request/5`.
  """
  def send_own_request(user, workspace_id, attrs, opts \\ []) do
    with {:ok, content} <- required_text(attrs["content"], @content_bytes),
         {:ok, title} <- optional_text(attrs["title"], @title_bytes),
         {:ok, client_request_id} <- client_request_id(attrs["client_request_id"]) do
      expected_org_id = Keyword.get(opts, :org_id)

      case find_replay_request(user["id"], client_request_id, expected_org_id) do
        %TaskRequest{} = sent ->
          {:ok, sent_view(sent, sent_workspaces([sent]), now(), %{})}

        nil ->
          create_own_request(
            user,
            workspace_id,
            client_request_id,
            title || title_of(content),
            content,
            opts[:source],
            expected_org_id
          )
      end
    end
  end

  defp create_own_request(
         user,
         workspace_id,
         client_request_id,
         title,
         content,
         source,
         expected_org_id
       ) do
    now = now()

    Repo.transaction(fn ->
      ws_query =
        if is_binary(expected_org_id) and expected_org_id != "" do
          from(w in Workspace,
            where:
              w.id == ^to_string(workspace_id) and w.owner_user_id == ^user["id"] and
                w.kind == "team" and w.org_id == ^expected_org_id and w.status == "active",
            lock: "FOR UPDATE"
          )
        else
          from(w in Workspace,
            where:
              w.id == ^to_string(workspace_id) and w.owner_user_id == ^user["id"] and
                w.kind == "standard" and w.status == "active",
            lock: "FOR UPDATE"
          )
        end

      with %Workspace{} = workspace <- Repo.one(ws_query),
           :ok <- within_own_limits(workspace.id, user["id"], now) do
        request =
          Repo.insert!(%TaskRequest{
            id: new_id("trq_"),
            workspace_id: workspace.id,
            org_id: workspace.org_id,
            sender_user_id: user["id"],
            client_request_id: client_request_id,
            title: title,
            content: content,
            status: "pending",
            source: snapshot_team_recipient(source, workspace),
            expires_at: DateTime.add(now, @request_ttl_seconds, :second)
          })

        {workspace, request}
      else
        {:error, reason} -> Repo.rollback(reason)
        _ -> Repo.rollback(:not_found)
      end
    end)
    |> case do
      {:ok, {%Workspace{own_request_mode: "auto_accept"} = workspace, request}} ->
        # An organization's request always waits for the owner's review.
        request =
          if CftPersonalHandoff.cft_personal?(request),
            do: request,
            else: auto_accept(workspace, request)

        if request.status == "pending" do
          incoming_changed(workspace.id)
          Comma.Workers.CollaborationPush.enqueue_task_request(request.id)
        end

        {:ok, sent_view(request, %{workspace.id => workspace}, now(), %{})}

      {:ok, {workspace, request}} ->
        incoming_changed(workspace.id)
        Comma.Workers.CollaborationPush.enqueue_task_request(request.id)
        {:ok, sent_view(request, %{workspace.id => workspace}, now, %{})}

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Sends a request through the person's grant `grant_id`. `content` says what
  to do; `title` is optional; `client_request_id` makes a retry answer the
  first send. `sender_workspace_id` names the person's Workspace it was
  written in, whose Router is told how it went; Salix names that Group itself
  (`opts[:sender_group_id]`) for a request from the Router chat.
  `opts[:source]` is the chat message a Comma for Teams Router was asked in;
  that Router replies there with the result (`CommaWeb.TaskRequestReceipts`).
  """
  def send_request(user, session, grant_id, attrs, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, content} <- required_text(attrs["content"], @content_bytes),
         {:ok, title} <- optional_text(attrs["title"], @title_bytes),
         {:ok, client_request_id} <- client_request_id(attrs["client_request_id"]),
         {:ok, sender_group_id} <-
           sender_group(user, session, attrs["sender_workspace_id"], opts),
         {:ok, domain} <-
           resolve_send_domain(user, session, attrs["sender_workspace_id"], sender_group_id, opts) do
      expected_org_id = domain_org_id(domain)

      colleague? = is_binary(grant_id) and String.starts_with?(grant_id, @colleague_target)

      with nil <- find_replay_request(user["id"], client_request_id, expected_org_id),
           {:ok, resolved_grant_id} <- colleague_grant(user, grant_id, expected_org_id) do
        create_request(
          user,
          resolved_grant_id,
          client_request_id,
          title || title_of(content),
          content,
          sender_group_id,
          opts[:source],
          expected_org_id,
          colleague?
        )
      else
        %TaskRequest{} = sent -> {:ok, sent_view(sent, sent_workspaces([sent]), now(), %{})}
        {:error, _reason} = error -> error
      end
    end
  end

  # A `colleague:<workspace_id>` target: the grant the first request makes.
  defp colleague_grant(user, @colleague_target <> workspace_id, org_id)
       when is_binary(org_id) do
    with %Workspace{kind: "team", org_id: ^org_id, status: "active"} = workspace <-
           Repo.get(Workspace, workspace_id),
         true <- workspace.owner_user_id != user["id"],
         {:ok, %{"id" => grant_id}} <- ensure_org_colleague_grant(workspace, user["id"]) do
      {:ok, grant_id}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp colleague_grant(_user, @colleague_target <> _workspace_id, _org_id),
    do: {:error, :not_found}

  defp colleague_grant(_user, grant_id, _org_id), do: {:ok, grant_id}

  # The sender's own Group a request was written in: a Workspace they own, or
  # the Group Salix names. None when neither is given.
  defp sender_group(user, session, workspace_id, opts) do
    case opts[:sender_group_id] do
      group when is_binary(group) -> {:ok, group}
      _none -> workspace_group(user, session, workspace_id)
    end
  end

  defp workspace_group(user, session, workspace_id)
       when is_binary(workspace_id) and workspace_id != "" do
    case Workspaces.authorize(user, session, workspace_id) do
      {:ok, workspace} -> {:ok, workspace["default_group_id"]}
      {:error, _reason} = error -> error
    end
  end

  defp workspace_group(_user, _session, _workspace_id), do: {:ok, nil}

  defp create_request(
         user,
         grant_id,
         client_request_id,
         title,
         content,
         sender_group_id,
         source,
         expected_org_id,
         colleague?
       ) do
    now = now()

    Repo.transaction(fn ->
      with %TaskRequestGrant{} = grant <-
             from(g in TaskRequestGrant,
               where:
                 g.id == ^to_string(grant_id) and g.grantee_user_id == ^user["id"] and
                   g.status == "active",
               lock: "FOR UPDATE"
             )
             |> Repo.one(),
           true <- grant.org_id == expected_org_id,
           %Workspace{status: "active"} = workspace <- Repo.get(Workspace, grant.workspace_id),
           true <- workspace.org_id == expected_org_id,
           :ok <- within_limits(grant, now) do
        request =
          Repo.insert!(%TaskRequest{
            id: new_id("trq_"),
            grant_id: grant.id,
            workspace_id: grant.workspace_id,
            org_id: grant.org_id,
            sender_user_id: user["id"],
            client_request_id: client_request_id,
            title: title,
            content: content,
            status: "pending",
            sender_group_id: sender_group_id,
            source: snapshot_team_recipient(source, workspace),
            expires_at: DateTime.add(now, @request_ttl_seconds, :second)
          })

        {grant, workspace, request}
      else
        {:error, reason} ->
          Repo.rollback(reason)

        nil when colleague? and is_binary(expected_org_id) ->
          case Repo.get(TaskRequestGrant, to_string(grant_id)) do
            %TaskRequestGrant{org_id: ^expected_org_id, workspace_id: ws_id} ->
              if blocked?(expected_org_id, ws_id, user["id"]),
                do: Repo.rollback(:task_request_blocked),
                else: Repo.rollback(:not_found)

            _ ->
              Repo.rollback(:not_found)
          end

        _ ->
          Repo.rollback(:not_found)
      end
    end)
    |> case do
      {:ok, {%TaskRequestGrant{mode: "auto_accept", org_id: nil}, workspace, request}} ->
        # An organization's request always waits for the owner's review.
        request =
          if CftPersonalHandoff.cft_personal?(request),
            do: request,
            else: auto_accept(workspace, request)

        if request.status == "pending" do
          incoming_changed(workspace.id)
          Comma.Workers.CollaborationPush.enqueue_task_request(request.id)
        end

        {:ok, sent_view(request, %{workspace.id => workspace}, now(), %{})}

      {:ok, {_grant, workspace, request}} ->
        incoming_changed(workspace.id)
        Comma.Workers.CollaborationPush.enqueue_task_request(request.id)
        {:ok, sent_view(request, %{workspace.id => workspace}, now, %{})}

      {:error, _reason} = error ->
        error
    end
  end

  defp snapshot_team_recipient(source, %Workspace{kind: "team"} = workspace)
       when is_map(source) do
    Map.merge(source, %{
      "cft_recipient_bft_user_id" => workspace.bft_user_id,
      "cft_recipient_binding_id" => workspace.binding_id,
      "cft_recipient_binding_version" => workspace.binding_version
    })
  end

  defp snapshot_team_recipient(source, _workspace), do: source

  # An auto-accepted request becomes a Task only where the Workspace runs it
  # inside Comma or on its Cloud VM; otherwise, and when the Task cannot be
  # made now, it waits for the owner.
  defp auto_accept(workspace, request) do
    case Workspaces.get(workspace.id) do
      {:ok, view} ->
        case start_task(view, request, %{}, %{}, :auto) do
          {:ok, _accepted} -> Repo.get!(TaskRequest, request.id)
          {:error, _reason} -> request
        end

      {:error, _reason} ->
        request
    end
  end

  @sender_update_actions ~w(complete cancel archive unarchive)

  @doc """
  The person's sent requests, newest first, with their own sender-side status.
  Excludes archived requests by default (`archive: "include" | "only"` overrides).
  """
  def list_sent(user, session, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_domain(user, session, opts),
         {:ok, status_filter} <- sent_status_filter(Keyword.get(opts, :status)),
         {:ok, archive_filter} <-
           sent_archive_filter(Keyword.get(opts, :archive), status_filter),
         limit = sent_limit(Keyword.get(opts, :limit)) do
      now = now()

      requests =
        from(request in TaskRequest,
          where:
            request.sender_user_id == ^user["id"] and not is_nil(request.grant_id) and
              is_nil(request.sender_hidden_at),
          order_by: [desc: request.inserted_at, desc: request.id],
          limit: @page_limit
        )
        |> scope_requests_domain(domain)
        |> scope_sent_archive(archive_filter)
        |> scope_sent_status(status_filter, now)
        |> Repo.all()

      workspaces = sent_workspaces(requests)
      owners = users(workspaces |> Map.values() |> Enum.map(& &1.owner_user_id))

      views =
        requests
        |> Enum.map(fn request ->
          sent_view(request, workspaces, now, task_state(request), owners)
        end)
        |> then(fn rows ->
          if status_filter,
            do: Enum.filter(rows, &(&1["sender_status"] == status_filter)),
            else: rows
        end)
        |> Enum.take(limit)

      {:ok, views}
    end
  end

  @doc "One sent request, with its sender-side status and any reported reply."
  def get_sent(user, session, request_id, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_domain(user, session, opts),
         %TaskRequest{sender_hidden_at: nil} = request <-
           Repo.get_by(TaskRequest, id: to_string(request_id), sender_user_id: user["id"]),
         true <- request.org_id == domain_org_id(domain) do
      workspaces = sent_workspaces([request])
      {:ok, sent_view(request, workspaces, now(), task_state(request))}
    else
      false -> {:error, :not_found}
      %TaskRequest{} -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Updates the sender's own lifecycle state on a sent request: `complete`,
  `cancel`, `archive`, or `unarchive`.

  - `cancel` withdraws a pending request from the recipient's Inbox, or marks
    an accepted request cancelled on the sender's side (even after the
    recipient completed or reported on their Task) without mutating the
    recipient's Task.
  - `complete` marks an accepted request completed on the sender's side.
  - `archive` / `unarchive` moves a non-pending request out of or back into the
    sender's active lists without touching the recipient's Task.
  """
  def update_sent_status(user, session, request_id, action, opts \\ []) do
    with :ok <- full_session(session),
         true <-
           action in @sender_update_actions ||
             {:error, {:bad_request, "action must be complete, cancel, archive, or unarchive"}},
         {:ok, domain} <- resolve_domain(user, session, opts),
         %TaskRequest{sender_hidden_at: nil} = request <-
           Repo.get_by(TaskRequest, id: to_string(request_id), sender_user_id: user["id"]),
         true <- request.org_id == domain_org_id(domain) do
      apply_sender_action(request, user["id"], action, now())
    else
      false -> {:error, :not_found}
      %TaskRequest{} -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  defp apply_sender_action(request, user_id, "cancel", now) do
    case status(request, now) do
      "pending" ->
        case close_pending(request, "withdrawn", now,
               sender_status: "cancelled",
               sender_status_updated_at: now
             ) do
          {1, _} ->
            incoming_changed(request.workspace_id)
            sent_changed(user_id, request.org_id)

            updated = %{
              request
              | status: "withdrawn",
                decided_at: now,
                sender_status: "cancelled",
                sender_status_updated_at: now
            }

            {:ok, sent_view(updated, sent_workspaces([updated]), now, task_state(updated))}

          {0, _} ->
            case Repo.get(TaskRequest, request.id) do
              %TaskRequest{status: "accepted"} = accepted ->
                cancel_accepted_sent(accepted, user_id, now)

              %TaskRequest{status: "withdrawn"} = withdrawn ->
                {:ok,
                 sent_view(withdrawn, sent_workspaces([withdrawn]), now, task_state(withdrawn))}

              _other ->
                {:error, :task_request_closed}
            end
        end

      "accepted" ->
        cancel_accepted_sent(request, user_id, now)

      "withdrawn" ->
        updated =
          if request.sender_status == "cancelled" do
            request
          else
            from(r in TaskRequest, where: r.id == ^request.id, select: r)
            |> Repo.update_all(
              set: [sender_status: "cancelled", sender_status_updated_at: now, updated_at: now]
            )
            |> case do
              {1, [row]} -> row
              _ -> %{request | sender_status: "cancelled", sender_status_updated_at: now}
            end
          end

        {:ok, sent_view(updated, sent_workspaces([updated]), now, task_state(updated))}

      _declined_or_expired ->
        {:error, :task_request_closed}
    end
  end

  defp apply_sender_action(request, user_id, "complete", now) do
    case status(request, now) do
      "accepted" ->
        if request.sender_status == "completed" and is_nil(request.sender_archived_at) do
          {:ok, sent_view(request, sent_workspaces([request]), now, task_state(request))}
        else
          {updated_count, rows} =
            from(r in TaskRequest,
              where:
                r.id == ^request.id and r.status == "accepted" and is_nil(r.sender_hidden_at),
              select: r
            )
            |> Repo.update_all(
              set: [
                sender_status: "completed",
                sender_archived_at: nil,
                sender_status_updated_at: now,
                updated_at: now
              ]
            )

          case rows do
            [row] ->
              if updated_count == 1, do: sent_changed(user_id, request.org_id)
              {:ok, sent_view(row, sent_workspaces([row]), now, task_state(row))}

            _ ->
              {:error, :not_found}
          end
        end

      "pending" ->
        {:error, :task_request_pending}

      _other ->
        {:error, :task_request_closed}
    end
  end

  defp apply_sender_action(request, user_id, "archive", now) do
    if status(request, now) == "pending" do
      {:error, :task_request_pending}
    else
      if not is_nil(request.sender_archived_at) do
        {:ok, sent_view(request, sent_workspaces([request]), now, task_state(request))}
      else
        {updated_count, rows} =
          from(r in TaskRequest,
            where: r.id == ^request.id and is_nil(r.sender_archived_at),
            select: r
          )
          |> Repo.update_all(
            set: [sender_archived_at: now, sender_status_updated_at: now, updated_at: now]
          )

        updated =
          case rows do
            [row] ->
              row

            _ ->
              Repo.get(TaskRequest, request.id) ||
                %{request | sender_archived_at: now, sender_status_updated_at: now}
          end

        if updated_count == 1, do: sent_changed(user_id, request.org_id)
        {:ok, sent_view(updated, sent_workspaces([updated]), now, task_state(updated))}
      end
    end
  end

  defp apply_sender_action(request, user_id, "unarchive", now) do
    if is_nil(request.sender_archived_at) do
      {:ok, sent_view(request, sent_workspaces([request]), now, task_state(request))}
    else
      {updated_count, rows} =
        from(r in TaskRequest,
          where: r.id == ^request.id and not is_nil(r.sender_archived_at),
          select: r
        )
        |> Repo.update_all(
          set: [sender_archived_at: nil, sender_status_updated_at: now, updated_at: now]
        )

      updated =
        case rows do
          [row] ->
            row

          _ ->
            Repo.get(TaskRequest, request.id) ||
              %{request | sender_archived_at: nil, sender_status_updated_at: now}
        end

      if updated_count == 1, do: sent_changed(user_id, request.org_id)
      {:ok, sent_view(updated, sent_workspaces([updated]), now, task_state(updated))}
    end
  end

  defp cancel_accepted_sent(request, user_id, now) do
    if request.sender_status == "cancelled" and is_nil(request.sender_archived_at) do
      {:ok, sent_view(request, sent_workspaces([request]), now, task_state(request))}
    else
      {updated_count, rows} =
        from(r in TaskRequest,
          where: r.id == ^request.id and r.status == "accepted" and is_nil(r.sender_hidden_at),
          select: r
        )
        |> Repo.update_all(
          set: [
            sender_status: "cancelled",
            sender_archived_at: nil,
            sender_status_updated_at: now,
            updated_at: now
          ]
        )

      case rows do
        [row] ->
          if updated_count == 1 do
            sent_changed(user_id, request.org_id)
            incoming_changed(request.workspace_id)
          end

          {:ok, sent_view(row, sent_workspaces([row]), now, task_state(row))}

        _ ->
          {:error, :not_found}
      end
    end
  end

  defp incoming_archive_filter(nil), do: {:ok, :exclude}
  defp incoming_archive_filter(""), do: {:ok, :exclude}
  defp incoming_archive_filter("exclude"), do: {:ok, :exclude}
  defp incoming_archive_filter("include"), do: {:ok, :include}

  defp incoming_archive_filter(_),
    do: {:error, {:bad_request, "archive must be exclude or include"}}

  defp sent_archive_filter(nil, "archived"), do: {:ok, :only}
  defp sent_archive_filter("", "archived"), do: {:ok, :only}
  defp sent_archive_filter(nil, _status), do: {:ok, :exclude}
  defp sent_archive_filter("", _status), do: {:ok, :exclude}
  defp sent_archive_filter("exclude", _status), do: {:ok, :exclude}
  defp sent_archive_filter("include", _status), do: {:ok, :include}
  defp sent_archive_filter("only", _status), do: {:ok, :only}

  defp sent_archive_filter(_, _status),
    do: {:error, {:bad_request, "archive must be exclude, include, or only"}}

  defp scope_sent_archive(query, :exclude),
    do: where(query, [r], is_nil(r.sender_archived_at))

  defp scope_sent_archive(query, :only),
    do: where(query, [r], not is_nil(r.sender_archived_at))

  defp scope_sent_archive(query, :include), do: query

  defp scope_sent_status(query, nil, _now), do: query

  defp scope_sent_status(query, "archived", _now),
    do: where(query, [r], not is_nil(r.sender_archived_at))

  defp scope_sent_status(query, "cancelled", _now) do
    where(
      query,
      [r],
      is_nil(r.sender_archived_at) and
        (r.sender_status == "cancelled" or
           ((is_nil(r.sender_status) or r.sender_status != "completed") and
              r.status == "withdrawn"))
    )
  end

  defp scope_sent_status(query, "completed", _now) do
    where(query, [r], is_nil(r.sender_archived_at) and r.sender_status == "completed")
  end

  defp scope_sent_status(query, "pending", now) do
    where(
      query,
      [r],
      is_nil(r.sender_archived_at) and
        (is_nil(r.sender_status) or r.sender_status not in ["cancelled", "completed"]) and
        r.status == "pending" and (is_nil(r.expires_at) or r.expires_at > ^now)
    )
  end

  defp scope_sent_status(query, "expired", now) do
    where(
      query,
      [r],
      is_nil(r.sender_archived_at) and
        (is_nil(r.sender_status) or r.sender_status not in ["cancelled", "completed"]) and
        r.status == "pending" and not is_nil(r.expires_at) and r.expires_at <= ^now
    )
  end

  defp scope_sent_status(query, "declined", _now) do
    where(
      query,
      [r],
      is_nil(r.sender_archived_at) and
        (is_nil(r.sender_status) or r.sender_status not in ["cancelled", "completed"]) and
        r.status == "declined"
    )
  end

  defp scope_sent_status(query, "replied", _now) do
    where(
      query,
      [r],
      is_nil(r.sender_archived_at) and
        (is_nil(r.sender_status) or r.sender_status not in ["cancelled", "completed"]) and
        r.status == "accepted" and
        (not is_nil(r.reported_at) or not is_nil(r.task_reply) or
           r.cft_reply_status in ["published", "published_confirmed"])
    )
  end

  defp scope_sent_status(query, "accepted", _now) do
    where(
      query,
      [r],
      is_nil(r.sender_archived_at) and
        (is_nil(r.sender_status) or r.sender_status not in ["cancelled", "completed"]) and
        r.status == "accepted" and
        ((is_nil(r.reported_at) and is_nil(r.task_reply)) or
           (not is_nil(r.cft_reply_status) and
              r.cft_reply_status not in ["published", "published_confirmed"]))
    )
  end

  @valid_sender_statuses ~w(pending accepted replied completed cancelled declined expired archived)

  defp sent_status_filter(nil), do: {:ok, nil}
  defp sent_status_filter(""), do: {:ok, nil}

  defp sent_status_filter(value) when value in @valid_sender_statuses, do: {:ok, value}

  defp sent_status_filter(_),
    do: {:error, {:bad_request, "invalid sender status filter"}}

  defp sent_limit(limit) when is_integer(limit) and limit >= 1, do: min(limit, @page_limit)
  defp sent_limit(_), do: @page_limit

  @doc """
  Hides a decided sent request from the sender's lists (`sender_hidden_at`).
  A pending request must be withdrawn instead. The recipient's Task and
  rate-limit accounting are unchanged.
  """
  def hide_sent(user, session, request_id, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_domain(user, session, opts),
         %TaskRequest{} = request <-
           Repo.get_by(TaskRequest, id: to_string(request_id), sender_user_id: user["id"]),
         true <- request.org_id == domain_org_id(domain) do
      now = now()

      if status(request, now) == "pending" do
        {:error, :task_request_pending}
      else
        {updated, _} =
          from(r in TaskRequest,
            where: r.id == ^request.id and is_nil(r.sender_hidden_at)
          )
          |> Repo.update_all(set: [sender_hidden_at: now, updated_at: now])

        if updated == 1, do: sent_changed(user["id"], request.org_id)
        :ok
      end
    else
      false -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The avatar of a person who holds an active grant on the owner's Workspace, at
  revision `avatar_id`, for the Workspace's owner: `{:ok, content_type, body}`.
  """
  def grant_avatar(user, session, workspace_id, grant_id, avatar_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         %TaskRequestGrant{status: "active", grantee_user_id: grantee}
         when is_binary(grantee) <- get_grant(workspace["id"], grant_id) do
      Comma.ProfileAvatar.fetch(grantee, avatar_id)
    else
      %TaskRequestGrant{} -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  `(group_id, task_id)` pairs of the given accepted requests that already name a
  Task but have not recorded its status yet (for bounded receipt backfill).
  """
  def task_refs_for_backfill([]), do: []

  def task_refs_for_backfill(request_ids) when is_list(request_ids) do
    from(r in TaskRequest,
      where:
        r.id in ^request_ids and r.status == "accepted" and not is_nil(r.group_id) and
          not is_nil(r.task_id) and is_nil(r.task_status),
      select: {r.group_id, r.task_id}
    )
    |> Repo.all()
  end

  @doc """
  The avatar of the person a sent request went to (its Workspace's owner), at
  revision `avatar_id`, for the request's sender: `{:ok, content_type, body}`.
  """
  def recipient_avatar(user, session, request_id, avatar_id, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_domain(user, session, opts),
         %TaskRequest{} = request <-
           Repo.get_by(TaskRequest, id: to_string(request_id), sender_user_id: user["id"]),
         true <- request.org_id == domain_org_id(domain),
         %Workspace{owner_user_id: owner} <- Repo.get(Workspace, request.workspace_id) do
      Comma.ProfileAvatar.fetch(owner, avatar_id)
    else
      false -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  The avatar of a Workspace the person may send requests to (its owner), at
  revision `avatar_id`, through their active grant `grant_id`:
  `{:ok, content_type, body}`.
  """
  def target_avatar(user, session, grant_id, avatar_id, opts \\ [])

  def target_avatar(user, session, @colleague_target <> workspace_id, avatar_id, opts) do
    # A colleague's Team Workspace before any grant: any member of the org sees its owner's avatar.
    with :ok <- full_session(session),
         {:ok, {:org, org_id}} <- resolve_domain(user, session, opts),
         %Workspace{kind: "team", org_id: ^org_id, status: "active", owner_user_id: owner} <-
           Repo.get(Workspace, workspace_id) do
      Comma.ProfileAvatar.fetch(owner, avatar_id)
    else
      {:error, _reason} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def target_avatar(user, session, grant_id, avatar_id, opts) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_domain(user, session, opts),
         %TaskRequestGrant{} = grant <-
           Repo.get_by(TaskRequestGrant,
             id: to_string(grant_id),
             grantee_user_id: user["id"],
             status: "active"
           ),
         true <- grant.org_id == domain_org_id(domain),
         %Workspace{owner_user_id: owner} <- Repo.get(Workspace, grant.workspace_id) do
      Comma.ProfileAvatar.fetch(owner, avatar_id)
    else
      false -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc "Withdraws a pending request the person sent."
  def withdraw(user, session, request_id, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_domain(user, session, opts),
         %TaskRequest{} = request <-
           Repo.get_by(TaskRequest, id: to_string(request_id), sender_user_id: user["id"]),
         true <- request.org_id == domain_org_id(domain) do
      now = now()

      case close_pending(request, "withdrawn", now,
             sender_status: "cancelled",
             sender_status_updated_at: now
           ) do
        {1, _} ->
          incoming_changed(request.workspace_id)
          sent_changed(user["id"], request.org_id)

          {:ok,
           sent_view(
             %{
               request
               | status: "withdrawn",
                 decided_at: now,
                 sender_status: "cancelled",
                 sender_status_updated_at: now
             },
             sent_workspaces([request]),
             now,
             %{}
           )}

        {0, _} ->
          {:error, :task_request_closed}
      end
    else
      false -> {:error, :not_found}
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Sends the calling process `{:task_requests_changed, workspace_id}` each time
  a request to the Workspace comes or its sender withdraws it. The caller has
  already authorized the Workspace's owner (the Group's task list stream).
  """
  def subscribe_incoming(%{"id" => workspace_id}) when is_binary(workspace_id),
    do: Phoenix.PubSub.subscribe(pubsub(), incoming_topic(workspace_id))

  def subscribe_incoming(_workspace), do: {:error, :not_found}

  @doc false
  def broadcast_incoming_changed(workspace_id) when is_binary(workspace_id),
    do: incoming_changed(workspace_id)

  def broadcast_incoming_changed(_workspace_id), do: :ok

  # The owner's clients read their requests again (their task stream says so).
  defp incoming_changed(workspace_id),
    do:
      Phoenix.PubSub.broadcast(
        pubsub(),
        incoming_topic(workspace_id),
        {:task_requests_changed, workspace_id}
      )

  defp incoming_topic(workspace_id), do: "task_requests:" <> workspace_id

  @doc """
  Sends the calling process `{:sent_task_requests_changed, user_id}` (for the
  personal domain) or `{:sent_task_requests_changed, user_id, {:org, org_id}}`
  (for a team workspace's org domain) each time a request the person sent in
  that domain is decided or its Task reports a new status.
  The caller has already authorized the person (their task list stream).
  """
  def subscribe_sent(user, workspace \\ nil)

  def subscribe_sent(%{"id" => user_id}, workspace) when is_binary(user_id) do
    domain = sent_domain_for_workspace(workspace)
    Phoenix.PubSub.subscribe(pubsub(), sent_topic(user_id, domain))
  end

  def subscribe_sent(_user, _workspace), do: {:error, :not_found}

  @doc false
  def broadcast_sent_changed(user_id, org_id \\ nil)

  def broadcast_sent_changed(user_id, org_id) when is_binary(user_id),
    do: sent_changed(user_id, org_id)

  def broadcast_sent_changed(_user_id, _org_id), do: :ok

  # The sender's clients read their sent requests again (scoped to the request's domain).
  defp sent_changed(user_id, org_id) do
    domain = sent_domain_for_org(org_id)

    message =
      case domain do
        :personal -> {:sent_task_requests_changed, user_id}
        {:org, _org_id} = org_domain -> {:sent_task_requests_changed, user_id, org_domain}
      end

    Phoenix.PubSub.broadcast(pubsub(), sent_topic(user_id, domain), message)
  end

  defp sent_domain_for_workspace(%{"kind" => "team", "org_id" => org_id})
       when is_binary(org_id) and org_id != "",
       do: {:org, org_id}

  defp sent_domain_for_workspace(_workspace), do: :personal

  defp sent_domain_for_org(org_id) when is_binary(org_id) and org_id != "", do: {:org, org_id}
  defp sent_domain_for_org(_org_id), do: :personal

  defp sent_topic(user_id, :personal), do: "sent_task_requests:" <> user_id

  defp sent_topic(user_id, {:org, org_id}),
    do: "sent_task_requests:" <> user_id <> ":org:" <> org_id

  ## Receipts: what an accepted request's Task tells its sender

  # A Task in one of these has something for its sender to read: the words of
  # its latest Agent Message are kept with the request.
  @result_statuses ~w(ready_for_review escalated failed completed cancelled)

  @doc "The accepted request a Task was made from, if any (`group_id`, `task_id`)."
  def for_task(group_id, task_id) when is_binary(group_id) and is_binary(task_id),
    do: Repo.get_by(TaskRequest, group_id: group_id, task_id: task_id, status: "accepted")

  def for_task(_group_id, _task_id), do: nil

  @doc """
  Binds a Task created by the owner's Router (`task_request_id` on
  `internal.task.create`) to its accepted request when the request has no Task
  yet, so subsequent status updates reach the sender and wake the Router.
  """
  def attach_router_task(request_id, group_id, task_id, status \\ nil)
      when is_binary(request_id) and is_binary(group_id) and is_binary(task_id) do
    with {:ok, %TaskRequest{task_id: nil} = request} <- accepted_in_group(request_id, group_id) do
      now = now()

      updates =
        [group_id: group_id, task_id: task_id, updated_at: now] ++
          if(is_binary(status) and is_nil(request.task_status),
            do: [task_status: status, task_updated_at: now],
            else: []
          )

      {updated, _} =
        from(r in TaskRequest,
          where: r.id == ^request.id and r.status == "accepted" and is_nil(r.task_id)
        )
        |> Repo.update_all(set: updates)

      if updated == 1, do: incoming_changed(request.workspace_id)
      :ok
    else
      {:ok, %TaskRequest{}} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Finds the accepted request for `(group_id, task_id)`, or binds and returns
  the accepted request named by `task_request_id` (a Router-created Task).
  """
  def for_task_or_request(group_id, task_id, task_request_id \\ nil)

  def for_task_or_request(group_id, task_id, task_request_id)
      when is_binary(group_id) and is_binary(task_id) do
    case for_task(group_id, task_id) do
      %TaskRequest{} = request ->
        request

      nil when is_binary(task_request_id) and task_request_id != "" ->
        _ = attach_router_task(task_request_id, group_id, task_id)
        for_task(group_id, task_id)

      nil ->
        nil
    end
  end

  def for_task_or_request(_group_id, _task_id, _task_request_id), do: nil

  @doc """
  Keeps the recipient's internal status of the request's Task (its Salix
  record) for recipient-side views and report deduplication. Does not notify or
  expose internal Task transitions to the sender; only explicit reports
  (`record_report/4`) reach the sender. `{:ok, request, previous_status}`.
  """
  def record_task(%TaskRequest{} = request, %{"status" => status}) when is_binary(status) do
    if status == request.task_status do
      {:ok, request, request.task_status}
    else
      now = now()

      {1, [updated]} =
        from(r in TaskRequest, where: r.id == ^request.id, select: r)
        |> Repo.update_all(set: [task_status: status, task_updated_at: now, updated_at: now])

      incoming_changed(request.workspace_id)
      {:ok, updated, request.task_status}
    end
  end

  @doc """
  Fills in a historical accepted request's missing recipient-side `task_status`
  from its Task without clobbering a status recorded meanwhile or leaking
  internal Task status to the sender.
  """
  def backfill_task(%TaskRequest{} = request, %{"status" => status} = task)
      when is_binary(status) do
    if not is_nil(request.task_status) do
      {:ok, request, request.task_status}
    else
      now = now()
      task_at = historical_task_updated_at(task, request)

      from(r in TaskRequest, where: r.id == ^request.id and is_nil(r.task_status), select: r)
      |> Repo.update_all(set: [task_status: status, task_updated_at: task_at, updated_at: now])
      |> case do
        {1, [updated]} ->
          incoming_changed(request.workspace_id)
          {:ok, updated, nil}

        {0, _} ->
          current = Repo.get(TaskRequest, request.id) || request
          {:ok, current, current.task_status}
      end
    end
  end

  defp historical_task_updated_at(task, request) do
    case task["updated_at"] || task["created_at"] do
      ms when is_integer(ms) and ms > 0 ->
        DateTime.from_unix!(ms * 1_000, :microsecond)

      _other ->
        request.decided_at || request.inserted_at
    end
  end

  @doc "The accepted request `id` of the Workspace whose Group `group_id` is."
  def accepted_in_group(id, group_id) do
    with %TaskRequest{status: "accepted"} = request <- Repo.get(TaskRequest, id),
         {:ok, %{"default_group_id" => ^group_id}} <- router_scope(request) do
      {:ok, request}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  What the owner's Router chose to send back for the request's finished Task, once:
  the first report is what the sender gets, and the same report again changes
  nothing. `{:ok, request, :new | :repeated}`; run it with what must follow a new
  one in one transaction. The caller has checked the Task is the request's.
  """
  def record_report(
        %TaskRequest{} = request,
        group_id,
        %{"conversation_id" => task, "status" => status},
        content,
        opts \\ []
      ) do
    content = String.slice(content, 0, @reply_chars)
    check_status = Keyword.get(opts, :result_status) || status

    cond do
      check_status not in @result_statuses ->
        {:error, :task_not_finished}

      true ->
        now = now()

        # The database decides which report is the first; another reads what won.
        # A request its sender cancelled takes no reply; one sent before stays.
        from(r in TaskRequest,
          where:
            r.id == ^request.id and is_nil(r.reported_at) and
              (is_nil(r.sender_status) or r.sender_status != "cancelled"),
          select: r
        )
        |> Repo.update_all(
          set: [
            group_id: group_id,
            task_id: task,
            task_status: status,
            task_reply: content,
            reported_at: now,
            task_updated_at: now,
            updated_at: now
          ]
        )
        |> case do
          {1, [updated]} ->
            sent_changed(request.sender_user_id, request.org_id)
            {:ok, updated, :new}

          {0, _} ->
            case Repo.get!(TaskRequest, request.id) do
              %TaskRequest{sender_status: "cancelled", reported_at: nil} ->
                {:error, :cancelled}

              %TaskRequest{task_reply: ^content, task_id: ^task} = first ->
                {:ok, first, :repeated}

              _other ->
                {:error, :already_reported}
            end
        end
    end
  end

  @doc """
  What the owner's Router reported for a request from an organization
  (`Comma.CftPersonalHandoff`): a draft for the Workspace owner to review,
  never `task_reply`. Written once (`cft_reply_status IS NULL`); the same
  draft again changes nothing, another is `{:error, :already_reported}`, and
  a request its sender cancelled first `{:error, :cancelled}`.
  `reported_at` is set with it, so the Router is not asked again and a
  release from before reports nothing for it. `{:ok, request, :new | :repeated}`.
  """
  def record_cft_draft(
        %TaskRequest{} = request,
        group_id,
        %{"conversation_id" => task, "status" => status},
        content,
        opts \\ []
      ) do
    content = String.slice(content, 0, @reply_chars)
    check_status = Keyword.get(opts, :result_status) || status

    if check_status in @result_statuses do
      now = now()

      from(r in TaskRequest,
        where:
          r.id == ^request.id and is_nil(r.cft_reply_status) and
            (is_nil(r.sender_status) or r.sender_status != "cancelled"),
        select: r
      )
      |> Repo.update_all(
        set: [
          group_id: group_id,
          task_id: task,
          task_status: status,
          cft_reply_draft: content,
          cft_reply_status: "pending_review",
          reported_at: now,
          task_updated_at: now,
          updated_at: now
        ]
      )
      |> case do
        {1, [updated]} ->
          incoming_changed(updated.workspace_id)
          {:ok, updated, :new}

        {0, _} ->
          case Repo.get!(TaskRequest, request.id) do
            %TaskRequest{sender_status: "cancelled", cft_reply_status: nil} ->
              {:error, :cancelled}

            %TaskRequest{
              cft_reply_status: "pending_review",
              cft_reply_draft: ^content,
              task_id: ^task
            } =
                first ->
              {:ok, first, :repeated}

            _other ->
              {:error, :already_reported}
          end
      end
    else
      {:error, :task_not_finished}
    end
  end

  @doc """
  The Workspace owner publishes the draft of a request from an organization
  to the chat message it was asked in, as is or edited (`content`). The live
  checks run first (`Comma.CftPersonalHandoff.verify_request/1`); then
  `claim_cft_reply/5` freezes the words and queues the delivery. Once frozen
  the words never change: other words are `{:error, :cft_reply_frozen}`, in
  every state after the first publish, since they may have reached the chat.
  Publishing while it waits to go out queues the same delivery again (one
  still queued or running is not doubled); once out, it answers the request
  as it is.

  A delivery whose outcome is unknown (`publish_uncertain`) may have reached
  the chat, and Comma never sends it again. The owner, having looked, closes
  it with `confirm_posted: true` (`published_confirmed`, nothing sent, nothing
  told to the organization), once no delivery of it may still be writing
  (`in_flight?`, given the request id; else `{:error, :cft_reply_in_flight}`).
  `confirm_posted` on any other reply is `{:error, :cft_reply_not_uncertain}`,
  and a plain publish of an uncertain one `{:error, :cft_reply_uncertain}`.
  """
  def publish_cft_reply(user, session, workspace_id, request_id, attrs, enqueue, in_flight?)
      when is_function(enqueue, 1) and is_function(in_flight?, 1) and is_map(attrs) do
    with {:ok, mode} <- reply_mode(attrs),
         {:ok, workspace, request} <- cft_reply_request(user, session, workspace_id, request_id) do
      frozen = request.cft_reply_published_content

      same_words =
        if attrs["content"] in [nil, frozen], do: :ok, else: {:error, :cft_reply_frozen}

      case {mode, request.cft_reply_status} do
        {:confirm_posted, "publish_uncertain"} ->
          with :ok <- same_words,
               :ok <- if(in_flight?.(request.id), do: {:error, :cft_reply_in_flight}, else: :ok),
               do: confirm_cft_reply_posted(request, workspace["id"])

        {:confirm_posted, _other} ->
          {:error, :cft_reply_not_uncertain}

        {:publish, status} when status in ["published", "published_confirmed"] ->
          with :ok <- same_words,
               do: {:ok, incoming_view(request, users([request.sender_user_id]), now())}

        {:publish, "publishing"} ->
          with :ok <- same_words,
               {:ok, _job} <- enqueue.(request),
               do: {:ok, incoming_view(request, users([request.sender_user_id]), now())}

        {:publish, "publish_uncertain"} ->
          {:error, :cft_reply_uncertain}

        {:publish, "pending_review"} ->
          with {:ok, content} <- reply_text(attrs, frozen || request.cft_reply_draft),
               :ok <- verify_or_suppress(request) do
            claim_cft_reply(request, workspace["id"], content, "pending_review", enqueue)
          end

        _other ->
          {:error, :cft_reply_not_pending}
      end
    end
  end

  # A revoked grant no longer lets a colleague's reply out: the draft is
  # suppressed, and nothing goes to the organization.
  defp verify_or_suppress(request) do
    case CftPersonalHandoff.verify_request(request) do
      {:error, :grant_revoked} = revoked ->
        _ = settle_cft_reply(request, "pending_review", "suppressed")
        revoked

      checked ->
        checked
    end
  end

  # What the owner asks for, read before the reply's state. The owner may
  # close an uncertain reply as posted; Comma never sends one again.
  defp reply_mode(attrs) do
    cond do
      Map.has_key?(attrs, "confirm_not_posted") ->
        {:error,
         {:bad_request, "an uncertain reply is never sent again; close it with confirm_posted"}}

      true ->
        case Map.fetch(attrs, "confirm_posted") do
          :error -> {:ok, :publish}
          {:ok, false} -> {:ok, :publish}
          {:ok, true} -> {:ok, :confirm_posted}
          # An explicit null too: the ask must be said.
          {:ok, _other} -> {:error, {:bad_request, "confirm_posted must be a boolean"}}
        end
    end
  end

  # The owner saw the words in the chat: closed without sending or telling
  # anything.
  defp confirm_cft_reply_posted(request, workspace_id) do
    now = now()

    from(r in TaskRequest,
      where:
        r.id == ^request.id and r.workspace_id == ^workspace_id and
          r.cft_reply_status == "publish_uncertain",
      select: r
    )
    |> Repo.update_all(
      set: [cft_reply_status: "published_confirmed", cft_reply_published_at: now, updated_at: now]
    )
    |> case do
      {1, [confirmed]} ->
        incoming_changed(confirmed.workspace_id)

        if not is_nil(confirmed.grant_id),
          do: sent_changed(confirmed.sender_user_id, confirmed.org_id)

        {:ok, incoming_view(confirmed, users([confirmed.sender_user_id]), now)}

      {0, _} ->
        {:error, :cft_reply_not_pending}
    end
  end

  @doc """
  Freezes `content` as the words of the request's reply and moves it from
  `from` to `publishing`, queueing the delivery (`enqueue`) in the same
  transaction. The database decides: only a reply still in `from` whose
  words are not yet frozen or are these words moves; else
  `{:error, :cft_reply_frozen}` or `{:error, :cft_reply_not_pending}`.
  """
  def claim_cft_reply(%TaskRequest{} = request, workspace_id, content, from, enqueue)
      when is_binary(content) and from == "pending_review" do
    Repo.transaction(fn ->
      from(r in TaskRequest,
        where:
          r.id == ^request.id and r.workspace_id == ^workspace_id and
            r.cft_reply_status == ^from and
            (is_nil(r.cft_reply_published_content) or r.cft_reply_published_content == ^content),
        select: r
      )
      |> Repo.update_all(
        set: [
          cft_reply_status: "publishing",
          cft_reply_published_content: content,
          updated_at: now()
        ]
      )
      |> case do
        {1, [claimed]} ->
          case enqueue.(claimed) do
            {:ok, _job} -> claimed
            {:error, reason} -> Repo.rollback(reason)
          end

        {0, _} ->
          case Repo.get(TaskRequest, request.id) do
            %TaskRequest{cft_reply_status: ^from, cft_reply_published_content: frozen}
            when is_binary(frozen) and frozen != content ->
              Repo.rollback(:cft_reply_frozen)

            _other ->
              Repo.rollback(:cft_reply_not_pending)
          end
      end
    end)
    |> case do
      {:ok, claimed} ->
        incoming_changed(claimed.workspace_id)
        {:ok, incoming_view(claimed, users([claimed.sender_user_id]), now())}

      {:error, _reason} = error ->
        error
    end
  end

  def claim_cft_reply(_request, _workspace_id, _content, _from, _enqueue),
    do: {:error, :cft_reply_not_pending}

  @doc """
  The Workspace owner keeps the draft of a request from an organization to
  themselves: nothing goes to the organization. Suppressing again answers
  the request as it is.
  """
  def suppress_cft_reply(user, session, workspace_id, request_id) do
    with {:ok, _workspace, request} <- cft_reply_request(user, session, workspace_id, request_id) do
      case request.cft_reply_status do
        "suppressed" ->
          {:ok, incoming_view(request, users([request.sender_user_id]), now())}

        "pending_review" ->
          case settle_cft_reply(request, "pending_review", "suppressed") do
            {:ok, settled} ->
              {:ok, incoming_view(settled, users([settled.sender_user_id]), now())}

            {:error, _reason} = error ->
              error
          end

        _other ->
          {:error, :cft_reply_not_pending}
      end
    end
  end

  @doc """
  Moves a request's reply from `from` to `to` (`published` records the
  time; the words were frozen when the owner published). `{:error,
  :cft_reply_not_pending}` when it is no longer in `from`.
  """
  def settle_cft_reply(%TaskRequest{} = request, from, to)
      when to in ["pending_review", "publish_uncertain", "published", "suppressed"] do
    case move_cft_reply(request, from, to) do
      {:ok, settled} ->
        incoming_changed(settled.workspace_id)

        if to == "published" and not is_nil(settled.grant_id),
          do: sent_changed(settled.sender_user_id, settled.org_id)

        {:ok, settled}

      {:error, _reason} = error ->
        error
    end
  end

  defp move_cft_reply(request, from, to) do
    now = now()
    published = if to == "published", do: [cft_reply_published_at: now], else: []

    from(r in TaskRequest,
      where: r.id == ^request.id and r.cft_reply_status == ^from,
      select: r
    )
    |> Repo.update_all(set: [cft_reply_status: to, updated_at: now] ++ published)
    |> case do
      {1, [settled]} -> {:ok, settled}
      {0, _} -> {:error, :cft_reply_not_pending}
    end
  end

  @doc """
  The write of a `publishing` reply begins: `publishing` becomes
  `publish_uncertain` (`{:ok, request}`), after which the delivery writes once.
  For a request through a colleague's grant it holds the grant row, as
  revoking it does (`revoke_grant/4`), and moves only while the grant is the
  request's and active: a grant revoked meanwhile suppresses the reply
  instead (`{:error, :grant_revoked}`), and nothing is written.
  """
  def begin_cft_reply_write(%TaskRequest{} = request) do
    if CftPersonalHandoff.colleague?(request) do
      Repo.transaction(fn ->
        grant =
          from(g in TaskRequestGrant,
            where: g.id == ^to_string(request.grant_id),
            lock: "FOR UPDATE"
          )
          |> Repo.one()

        if granted?(grant, request) do
          move_cft_reply(request, "publishing", "publish_uncertain")
        else
          with {:ok, _suppressed} <- move_cft_reply(request, "publishing", "suppressed"),
               do: {:error, :grant_revoked}
        end
      end)
      |> case do
        {:ok, result} ->
          incoming_changed(request.workspace_id)
          result

        {:error, _reason} = error ->
          error
      end
    else
      settle_cft_reply(request, "publishing", "publish_uncertain")
    end
  end

  defp granted?(%TaskRequestGrant{status: "active", org_id: nil} = grant, request),
    do:
      grant.workspace_id == request.workspace_id and
        grant.grantee_user_id == request.sender_user_id

  defp granted?(_grant, _request), do: false

  defp cft_reply_request(user, session, workspace_id, request_id) do
    with {:ok, workspace} <- authorize_owner(user, session, workspace_id),
         %TaskRequest{status: "accepted"} = request <- get_incoming(workspace["id"], request_id),
         true <- CftPersonalHandoff.cft_personal?(request) do
      {:ok, workspace, request}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :not_found}
    end
  end

  defp reply_text(attrs, default) when is_map(attrs) do
    case attrs["content"] || default do
      content when is_binary(content) ->
        content = String.trim(content)

        cond do
          content == "" ->
            {:error, {:bad_request, "content is required"}}

          not String.valid?(content) ->
            {:error, {:bad_request, "text must be a string"}}

          # Characters, as a draft is cut (`record_cft_draft/4`).
          String.length(content) > @reply_chars ->
            {:error, {:bad_request, "text is too long"}}

          String.contains?(content, <<0>>) ->
            {:error, {:bad_request, "text contains a null character"}}

          true ->
            {:ok, content}
        end

      nil ->
        {:error, {:bad_request, "content is required"}}

      _other ->
        {:error, {:bad_request, "text must be a string"}}
    end
  end

  @doc "Who sent the request, by name."
  def sent_by(%TaskRequest{sender_user_id: sender}), do: sender_name(user(sender))

  @doc """
  The latest Agent Message of the request's Task: `{:ok, %{content: words,
  seq: seq}}` (`content: nil` when it has no words, a reply of files alone),
  `{:ok, nil}` when the Task has none (or is gone), or `{:error, reason}` when
  it could not be read now (to try again). A Worker's report that it stopped
  without a result (`worker_task_failure`) is no reply.
  """
  def latest_task_reply(%TaskRequest{} = request, task, opts \\ []) do
    case router_scope(request) do
      {:ok, scope} -> latest_reply(scope, request.task_id, task, opts)
      {:error, :not_found} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  @doc "The Router's scope of the Workspace a request was sent to."
  def router_scope(%TaskRequest{workspace_id: workspace_id}) do
    with %Workspace{status: "active"} = workspace <- Repo.get(Workspace, workspace_id),
         {:ok, view} <- Workspaces.get(workspace.id) do
      Comma.Salix.Client.impl().resolve_workspace_scope(view)
    else
      _ -> {:error, :not_found}
    end
  end

  defp record_current_task(workspace, %TaskRequest{task_id: task_id} = request)
       when is_binary(task_id) do
    client = Comma.Salix.Client.impl()

    with {:ok, scope} <- client.resolve_workspace_scope(workspace),
         {:ok, %{"kind" => "agent_task"} = task} <- client.get_group_conversation(scope, task_id),
         :ok <- observe_finished(request, task) do
      record_task(request, task)
    end
  end

  defp record_current_task(_workspace, _request), do: :ok

  # A Task that already has its result before it was named here published
  # that status to no request: its result is taken now, as the status
  # observer would (`:task_status_observer`, which queues the check once per
  # status version), so it goes back to the sender all the same.
  defp observe_finished(%TaskRequest{accepted_as: "task"}, %{"status" => status} = task) do
    first_result_seq = get_in(task, ["metadata", "task_request", "first_result_seq"])
    has_first_result? = is_integer(first_result_seq) and first_result_seq > 0

    if status in ["ready_for_review", "completed"] or has_first_result? do
      case SystemsRuntime.get_env(:salix_im, :task_status_observer) do
        nil ->
          :ok

        observer ->
          effective_status =
            if status in ["ready_for_review", "completed"],
              do: status,
              else: "ready_for_review"

          # Without its owner: only the request's receipt reads it, never the
          # owner's attention or the ended-Task analytics, which had it already.
          task
          |> Map.take(~w(agent_group_id conversation_id message_tail_seq provider_status_version))
          |> Map.put("status", effective_status)
          |> Map.put("task_request_task", true)
          |> then(fn snapshot ->
            if has_first_result?,
              do: Map.put(snapshot, "result_seq", first_result_seq),
              else: snapshot
          end)
          |> observer.task_status_changed()
      end
    else
      :ok
    end
  end

  defp observe_finished(_request, _task), do: :ok

  @doc "Whether a Task status gives the sender a result to read."
  def result_status?(status), do: status in @result_statuses

  @doc "Who received the request, as the sender knows them: the Workspace owner's name."
  def recipient_name(%TaskRequest{workspace_id: workspace_id}) do
    with %Workspace{owner_user_id: owner} <- Repo.get(Workspace, workspace_id),
         %{} = user <- users([owner])[owner] do
      sender_name(user)
    else
      _ -> nil
    end
  end

  defp pubsub, do: SystemsRuntime.get_env(:comma_core, :pubsub_server, CommaWeb.PubSub)

  @doc "Whether a string has the shape of an invite token. Grants nothing."
  def valid_token?(token) when is_binary(token), do: Regex.match?(@token_pattern, token)
  def valid_token?(_token), do: false

  ## Accepting

  # The owner's own Message in their Router chat, sent with the owner's
  # session as any Message they write there; a retry is the same Message. It
  # names the request, whose result the Router reports (`task_request.report`).
  defp to_router(user, session, workspace, request, _edit, users) do
    sender = sender_name(users[request.sender_user_id] || user(request.sender_user_id))
    content = request.content

    text =
      "Task request from #{sender || "another person"}" <>
        "\n\n" <>
        content <>
        "\n\nThe request_id is #{request.id}. Open a Task for this with task_request_id set to it. Nothing goes back to #{sender || "them"} unless you call task_request.report once it has finished, with what they should get; your replies here stay in this chat."

    decided(request, "router", fn ->
      with {:ok, scope} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
           # A Workspace whose owner has not opened Home yet has no Router chat.
           {:ok, _router} <- Comma.Salix.Client.impl().ensure_group_router_conversation(scope),
           {:ok, _conversation} <-
             Comma.Conversations.send_message(
               user,
               session,
               scope["default_group_id"],
               scope["router_conversation_id"],
               %{"content" => text, "client_request_id" => "comma-task-request:" <> request.id}
             ) do
        {:ok, incoming_view(Repo.get!(TaskRequest, request.id), users, now())}
      end
    end)
  end

  defp start_task(workspace, request, edit, users, by) do
    sender = users[request.sender_user_id] || user(request.sender_user_id)

    attrs =
      %{
        "title" => request.title,
        "content" => request.content,
        "client_request_id" => "comma-task-request:" <> request.id,
        "owner_user_id" => workspace["owner_user_id"],
        "task_request" => %{
          "id" => request.id,
          "sender_user_id" => request.sender_user_id,
          "sender_name" => sender_name(sender),
          # The Task shows the sender's avatar at this revision (`sender_avatar/5`).
          "sender_avatar_id" => sender && sender.avatar_id,
          "workspace_id" => request.workspace_id,
          "content_edited" => false,
          # How the Task's result goes back (`SalixIM.TaskRequestTask`): to the
          # person's own chat, as a draft for an organization's chat, or to the sender.
          "own_request" => is_nil(request.grant_id),
          "cft_personal" => CftPersonalHandoff.cft_personal?(request)
        }
      }
      |> put_present("runs_on", edit["runs_on"])
      |> put_present("model", edit["model"])
      |> put_present("repo", edit["repo"])
      |> put_present("account_id", edit["account_id"])

    decided(request, "task", fn ->
      with {:ok, task} <-
             Comma.Salix.Client.impl().create_requested_task(workspace, attrs,
               stations: by == :owner
             ) do
        now = now()

        from(r in TaskRequest, where: r.id == ^request.id and r.status == "accepted")
        |> Repo.update_all(
          set: [group_id: task["group_id"], task_id: task["conversation_id"], updated_at: now]
        )

        # The status observer found no request for what the Task published
        # before it was named here: keep what the Task says now.
        _ = record_current_task(workspace, Repo.get!(TaskRequest, request.id))
        {:ok, incoming_view(Repo.get!(TaskRequest, request.id), users, now)}
      end
    end)
  end

  # Accepting, declining, withdrawing and revoking the grant race for one
  # decision: each moves the request out of `pending` only if it is still
  # there. Acceptance takes the decision before it starts anything, so a
  # request withdrawn first never runs, and one accepted first can no longer
  # be withdrawn. When what it starts fails, the request goes back to
  # `pending` for the owner to try again.
  defp decided(%TaskRequest{status: "accepted"}, _as, run), do: run.()

  defp decided(request, as, run) do
    now = now()

    case close_pending(request, "accepted", now, accepted_as: as) do
      {1, _} ->
        case run.() do
          {:ok, _view} = ok ->
            ok

          error ->
            undecide(request)
            error
        end

      {0, _} ->
        {:error, :task_request_closed}
    end
  end

  # What an acceptance started failed: the request waits for the owner again,
  # unless its grant was revoked meanwhile, which declines what waits.
  # The grant's row is locked as revoking it locks it, so a revocation either
  # sees the request back in `pending` and declines it, or is seen here.
  defp undecide(request) do
    Repo.transaction(fn ->
      status =
        if is_nil(request.grant_id) do
          # An owner's own request has no grant to revoke.
          "pending"
        else
          from(g in TaskRequestGrant, where: g.id == ^request.grant_id, lock: "FOR UPDATE")
          |> Repo.one()
          |> case do
            %TaskRequestGrant{status: "active"} -> "pending"
            _revoked -> "declined"
          end
        end

      now = now()

      from(r in TaskRequest,
        where: r.id == ^request.id and r.status == "accepted" and is_nil(r.task_id)
      )
      |> Repo.update_all(
        set: [
          status: status,
          accepted_as: nil,
          decided_at: if(status == "declined", do: now),
          updated_at: now
        ]
      )
    end)
    |> tap(fn
      # The acceptance its sender heard of is undone: they read it again.
      {:ok, {1, _}} -> sent_changed(request.sender_user_id, request.org_id)
      _ -> :ok
    end)
  end

  ## Reads and views

  # What the request's Task last told its sender (`record_task/2`): nothing
  # before it is accepted, or before the Task first reports.
  defp task_state(%TaskRequest{status: "accepted"} = request),
    do: %{"task_status" => request.task_status, "reply" => request.task_reply}

  defp task_state(_request), do: %{}

  # The words of the Task's last Agent Message, as a public link shows them.
  # The Task's latest Messages are read back from its tail a page at a time,
  # at most `@reply_pages` pages: a result followed by many milestones is
  # still found, and a Task of any length costs a bounded read.
  @reply_page 50
  @reply_pages 10

  defp latest_reply(scope, task_id, task, opts) do
    through_seq = Keyword.get(opts, :through_seq)
    task_result_seq = get_in(task, ["metadata", "task_request", "first_result_seq"])

    result_seq =
      cond do
        is_integer(opts[:result_seq]) and opts[:result_seq] > 0 ->
          opts[:result_seq]

        is_integer(task_result_seq) and task_result_seq > 0 and
            (not is_integer(through_seq) or task_result_seq <= through_seq) ->
          task_result_seq

        true ->
          nil
      end

    cond do
      is_integer(result_seq) and result_seq > 0 ->
        latest_reply_at(scope, task_id, result_seq)

      SalixIM.TaskRequestTask.tracked?(task) ->
        {:ok, nil}

      true ->
        tail =
          case through_seq || task["message_tail_seq"] || task["message_count"] do
            seq when is_integer(seq) and seq > 0 -> seq
            _ -> 0
          end

        latest_reply_pages(scope, task_id, tail, @reply_pages)
    end
  end

  defp latest_reply_at(scope, task_id, result_seq) do
    case Comma.Salix.Client.impl().get_group_conversation_with_messages(scope, task_id,
           after_seq: result_seq - 1,
           limit: 1
         ) do
      {:ok, %{"messages" => messages}} when is_list(messages) ->
        case Enum.find(messages, &(&1["seq"] == result_seq)) do
          nil ->
            {:ok, nil}

          message ->
            case latest_words([message]) do
              :more -> {:ok, nil}
              found -> {:ok, found}
            end
        end

      {:error, :not_found} ->
        {:ok, nil}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:task_messages_unreadable, other}}
    end
  end

  defp latest_reply_pages(_scope, _task_id, cursor, pages) when cursor <= 0 or pages == 0,
    do: {:ok, nil}

  defp latest_reply_pages(scope, task_id, cursor, pages) do
    from = max(cursor - @reply_page, 0)
    limit = cursor - from

    case Comma.Salix.Client.impl().get_group_conversation_with_messages(scope, task_id,
           after_seq: from,
           limit: limit
         ) do
      {:ok, %{"messages" => messages}} when is_list(messages) ->
        bounded = Enum.filter(messages, &(is_integer(&1["seq"]) and &1["seq"] <= cursor))

        case latest_words(bounded) do
          :more -> latest_reply_pages(scope, task_id, from, pages - 1)
          found -> {:ok, found}
        end

      {:error, :not_found} ->
        {:ok, nil}

      {:error, _reason} = error ->
        error

      other ->
        {:error, {:task_messages_unreadable, other}}
    end
  end

  # Runtime notices of a sandbox or Cloud VM in the Task: never the Worker's reply.
  @notice_kinds ~w(sandbox_notice cloud_vm_notice)

  # The latest Agent Message of a page with its words (`nil` for a reply of
  # files alone) and its seq, from the newest back, past notices and milestones. A Worker's report that it
  # stopped without a result ends the search: what the Worker wrote before it
  # (progress on the way) is no result either. `:more` when the page has none.
  defp latest_words(messages) do
    messages
    |> Enum.sort_by(&(&1["seq"] || 0), :desc)
    |> Enum.reduce_while(:more, fn raw, :more ->
      cond do
        # The Worker's report that it stopped, or Salix's that the sandbox
        # ended the Task's work, or a station turn failure / stop / run block:
        # what came before is no result.
        get_in(raw, ["metadata", "worker_task_failure"]) == true or
          get_in(raw, ["metadata", "message_type"]) in [
            "task_turn_failed",
            "task_run_blocked",
            "task_turn_stopped"
          ] or
          get_in(raw, ["metadata", "station_notice"]) == "stopped" or
            (get_in(raw, ["metadata", "kind"]) == "sandbox_notice" and
               is_binary(get_in(raw, ["metadata", "sandbox_interruption"]))) ->
          {:halt, nil}

        # A notice, a Worker's milestones on the way, or a station post that
        # explicitly answered no delegation (`answered_through_seq: 0`): no reply.
        get_in(raw, ["metadata", "kind"]) in @notice_kinds or
          get_in(raw, ["metadata", "station_notice"]) == true or
          get_in(raw, ["metadata", "answered_through_seq"]) == 0 or
            SalixIM.ConversationMilestone.only_milestones?(raw["content"]) ->
          {:cont, :more}

        true ->
          case Enum.filter(Comma.TaskShares.public_message(raw), &(&1["role"] == "assistant")) do
            [] -> {:cont, :more}
            reply -> {:halt, words(List.last(reply), raw["seq"])}
          end
      end
    end)
  end

  defp words(message, seq) do
    text = for %{"type" => "text", "text" => text} <- message["content"], into: "", do: text

    if text == "",
      do: %{content: nil, seq: seq},
      else: %{content: String.slice(text, 0, 4_000), seq: seq}
  end

  defp owner_grant_view(%TaskRequestGrant{} = grant, users) do
    %{
      "id" => grant.id,
      "status" => grant.status,
      "mode" => grant.mode,
      "daily_limit" => grant.daily_limit,
      "pending_limit" => grant.pending_limit,
      "grantee" => person(users[grant.grantee_user_id]),
      "created_at" => unix(grant.inserted_at),
      "accepted_at" => unix(grant.accepted_at),
      # Taken from the owner's invite link (a grant made back when someone
      # takes the other's link had none): the owner's Inbox tells them who joined.
      "from_invite" => not is_nil(grant.invite_expires_at)
    }
    |> Map.merge(
      if grant.status == "invited",
        do: %{
          "invite_token" => grant.invite_token,
          "invite_expires_at" => unix(grant.invite_expires_at)
        },
        else: %{}
    )
  end

  defp target_view(grant, workspace, owners, counts, now) do
    {sent_today, pending} = Map.get(counts, grant.id, {0, 0})

    %{
      "grant_id" => grant.id,
      "workspace" => workspace_view(workspace, owners[workspace.owner_user_id]),
      "mode" => grant.mode,
      "daily_limit" => grant.daily_limit,
      "pending_limit" => grant.pending_limit,
      "sent_today" => sent_today,
      "pending" => pending,
      "accepted_at" => unix(grant.accepted_at || now)
    }
  end

  defp incoming_view(request, users, now) do
    %{
      "id" => request.id,
      "grant_id" => request.grant_id,
      "sender" => person(users[request.sender_user_id] || user(request.sender_user_id)),
      "title" => request.title,
      "content" => request.content,
      "status" => status(request, now),
      "accepted_as" => request.accepted_as,
      "decline_reason" => request.decline_reason,
      "task" => task_ref(request),
      "task_status" => request.task_status,
      "sender_cancelled" => request.sender_status == "cancelled",
      "recipient_archived_at" => unix(request.recipient_archived_at),
      "created_at" => unix(request.inserted_at),
      "expires_at" => unix(request.expires_at),
      "decided_at" => unix(request.decided_at)
    }
    |> put_present("cft", cft_view(request))
  end

  # Where an organization's request was asked, and its reply: only for the
  # Workspace owner, whose own view this is.
  defp cft_view(%TaskRequest{source: source} = request) do
    if CftPersonalHandoff.cft_personal?(request) do
      %{
        "kind" => source["cft_kind"],
        "org_name" => source["cft_org_name"],
        "swarm_name" => source["cft_swarm_name"],
        "destination" => CftPersonalHandoff.destination(source),
        "reply" =>
          if(request.cft_reply_status,
            do: %{
              "status" => request.cft_reply_status,
              "draft" => request.cft_reply_draft,
              "published_content" => request.cft_reply_published_content,
              "published_at" => unix(request.cft_reply_published_at)
            }
          )
      }
    end
  end

  # Sender-side lifecycle state: owned by the sender and the cross-boundary
  # handoff contract, never the recipient's private Task Conversation.status.
  defp effective_sender_status(request, now) do
    cond do
      not is_nil(request.sender_archived_at) ->
        "archived"

      request.sender_status == "cancelled" ->
        "cancelled"

      request.sender_status == "completed" ->
        "completed"

      true ->
        case status(request, now) do
          "pending" -> "pending"
          "expired" -> "expired"
          "declined" -> "declined"
          "withdrawn" -> "cancelled"
          "accepted" -> if(sender_replied?(request), do: "replied", else: "accepted")
          other -> other
        end
    end
  end

  # Backwards-compatible `task_status` projection for clients that still read
  # it on sent requests: derived solely from `effective_sender_status/2`, never
  # exposing recipient-internal states like `ready_for_review` or recipient
  # `archived`.
  defp compat_sender_task_status(request, now) do
    case effective_sender_status(request, now) do
      "archived" -> "archived"
      "cancelled" -> "cancelled"
      "completed" -> "completed"
      "replied" -> "completed"
      "accepted" -> "active"
      _ -> nil
    end
  end

  defp sender_replied?(%TaskRequest{} = request) do
    if CftPersonalHandoff.cft_personal?(request) do
      request.cft_reply_status in ["published", "published_confirmed"]
    else
      not is_nil(request.reported_at) or not is_nil(request.task_reply)
    end
  end

  defp sender_updated_at(%TaskRequest{} = request) do
    reply_at =
      if CftPersonalHandoff.cft_personal?(request) do
        if(request.cft_reply_status in ["published", "published_confirmed"],
          do: request.cft_reply_published_at
        )
      else
        request.reported_at
      end

    [request.sender_status_updated_at, reply_at, request.decided_at]
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  defp sent_view(request, workspaces, now, task_state, owners \\ nil) do
    workspace = workspaces[request.workspace_id]

    owner =
      cond do
        is_nil(workspace) -> nil
        is_map(owners) -> owners[workspace.owner_user_id]
        true -> users([workspace.owner_user_id])[workspace.owner_user_id]
      end

    %{
      "id" => request.id,
      "grant_id" => request.grant_id,
      "workspace" => if(workspace, do: workspace_view(workspace, owner)),
      "title" => request.title,
      "content" => request.content,
      "status" => status(request, now),
      "sender_status" => effective_sender_status(request, now),
      "sender_archived_at" => unix(request.sender_archived_at),
      "accepted_as" => request.accepted_as,
      "decline_reason" => request.decline_reason,
      "task_status" => compat_sender_task_status(request, now),
      "reply" => task_state["reply"],
      "task_updated_at" => unix(sender_updated_at(request)),
      "created_at" => unix(request.inserted_at),
      "expires_at" => unix(request.expires_at),
      "decided_at" => unix(request.decided_at)
    }
  end

  defp task_ref(%TaskRequest{task_id: task_id, group_id: group_id}) when is_binary(task_id),
    do: %{"group_id" => group_id, "id" => task_id}

  defp task_ref(_request), do: nil

  defp workspace_view(%Workspace{} = workspace, owner),
    do: %{"id" => workspace.id, "name" => workspace.name, "owner" => person(owner)}

  defp person(nil), do: nil

  defp person(user),
    do: %{
      "id" => user.id,
      "name" => user.name,
      "email" => user.email,
      "avatar_id" => user.avatar_id
    }

  defp sender_name(nil), do: nil
  defp sender_name(user), do: user.name || user.email

  defp status(%TaskRequest{status: "pending"} = request, now),
    do: if(expired?(request, now), do: "expired", else: "pending")

  defp status(%TaskRequest{status: status}, _now), do: status

  defp expired?(%TaskRequest{expires_at: expires_at}, now),
    do: DateTime.compare(expires_at, now) != :gt

  defp users(ids) do
    ids = ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if ids == [],
      do: %{},
      else:
        from(u in Comma.Accounts.User, where: u.id in ^ids)
        |> Repo.all()
        |> Map.new(&{&1.id, &1})
  end

  defp user(id) when is_binary(id), do: Repo.get(Comma.Accounts.User, id)
  defp user(_id), do: nil

  defp sent_workspaces(requests) do
    ids = requests |> Enum.map(& &1.workspace_id) |> Enum.uniq()

    from(w in Workspace, where: w.id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  # Today's sends (a sliding 24 hours) and pending requests per grant.
  defp usage([], _now), do: %{}

  defp usage(grant_ids, now) do
    since = DateTime.add(now, -86_400, :second)

    from(r in TaskRequest,
      where: r.grant_id in ^grant_ids and r.inserted_at > ^since,
      group_by: r.grant_id,
      select:
        {r.grant_id, count(r.id),
         fragment("count(*) FILTER (WHERE ? = 'pending' AND ? > ?)", r.status, r.expires_at, ^now)}
    )
    |> Repo.all()
    |> Map.new(fn {id, sent, pending} -> {id, {sent, pending}} end)
  end

  # An owner's own requests count per Workspace against the default limits.
  defp within_own_limits(workspace_id, user_id, now) do
    since = DateTime.add(now, -86_400, :second)

    own =
      from(r in TaskRequest,
        where:
          r.workspace_id == ^workspace_id and r.sender_user_id == ^user_id and
            is_nil(r.grant_id)
      )

    sent = Repo.one(from(r in own, where: r.inserted_at > ^since, select: count(r.id)))

    pending =
      Repo.one(
        from(r in own,
          where: r.status == "pending" and r.expires_at > ^now,
          select: count(r.id)
        )
      )

    cond do
      sent >= @default_daily_limit -> {:error, :task_request_daily_limit}
      pending >= @default_pending_limit -> {:error, :task_request_pending_limit}
      true -> :ok
    end
  end

  defp within_limits(grant, now) do
    since = DateTime.add(now, -86_400, :second)

    sent =
      Repo.one(
        from(r in TaskRequest,
          where: r.grant_id == ^grant.id and r.inserted_at > ^since,
          select: count(r.id)
        )
      )

    pending =
      Repo.one(
        from(r in TaskRequest,
          where: r.grant_id == ^grant.id and r.status == "pending" and r.expires_at > ^now,
          select: count(r.id)
        )
      )

    cond do
      sent >= grant.daily_limit -> {:error, :task_request_daily_limit}
      pending >= grant.pending_limit -> {:error, :task_request_pending_limit}
      true -> :ok
    end
  end

  # A decision the sender did not make reaches their clients.
  defp close_pending(request, status, now, extra) do
    closed =
      from(r in TaskRequest,
        where: r.id == ^request.id and r.status == "pending" and r.expires_at > ^now
      )
      |> Repo.update_all(set: [status: status, decided_at: now, updated_at: now] ++ extra)

    if match?({1, _}, closed) and status != "withdrawn",
      do: sent_changed(request.sender_user_id, request.org_id)

    closed
  end

  defp open_invite(token) do
    with true <- valid_token?(token),
         %TaskRequestGrant{status: "invited", org_id: nil} = grant <-
           Repo.get_by(TaskRequestGrant, invite_token: token),
         :gt <- DateTime.compare(grant.invite_expires_at, now()),
         %Workspace{status: "active", kind: "standard"} = workspace <-
           Repo.get(Workspace, grant.workspace_id) do
      {:ok, grant, workspace}
    else
      _ -> {:error, :not_found}
    end
  end

  defp resolve_domain(user, session, opts) do
    cond do
      is_binary(opts[:org_id]) and opts[:org_id] != "" ->
        {:ok, {:org, opts[:org_id]}}

      is_binary(opts[:workspace_id]) and opts[:workspace_id] != "" ->
        with {:ok, workspace} <- Workspaces.authorize(user, session, opts[:workspace_id]) do
          if workspace["kind"] == "team" and is_binary(workspace["org_id"]) do
            {:ok, {:org, workspace["org_id"]}}
          else
            {:ok, :personal}
          end
        end

      true ->
        {:ok, :personal}
    end
  end

  defp resolve_send_domain(user, session, sender_workspace_id, sender_group_id, opts) do
    cond do
      is_binary(opts[:org_id]) and opts[:org_id] != "" ->
        {:ok, {:org, opts[:org_id]}}

      is_binary(sender_workspace_id) and sender_workspace_id != "" ->
        resolve_domain(user, session, workspace_id: sender_workspace_id)

      is_binary(opts[:workspace_id]) and opts[:workspace_id] != "" ->
        resolve_domain(user, session, workspace_id: opts[:workspace_id])

      is_binary(sender_group_id) and sender_group_id != "" ->
        case Workspaces.get_by_group(sender_group_id) do
          {:ok, %{"kind" => "team", "org_id" => org_id}} when is_binary(org_id) ->
            {:ok, {:org, org_id}}

          _ ->
            {:ok, :personal}
        end

      true ->
        {:ok, :personal}
    end
  end

  defp domain_org_id(:personal), do: nil
  defp domain_org_id({:org, org_id}), do: org_id

  defp scope_grants_domain(query, :personal) do
    from([grant, workspace] in query,
      where: is_nil(grant.org_id) and workspace.kind == "standard"
    )
  end

  defp scope_grants_domain(query, {:org, org_id}) do
    from([grant, workspace] in query,
      where: grant.org_id == ^org_id and workspace.kind == "team" and workspace.org_id == ^org_id
    )
  end

  defp scope_requests_domain(query, :personal),
    do: from(request in query, where: is_nil(request.org_id))

  defp scope_requests_domain(query, {:org, org_id}),
    do: from(request in query, where: request.org_id == ^org_id)

  defp find_replay_request(sender_user_id, client_request_id, nil) do
    Repo.one(
      from(r in TaskRequest,
        where:
          r.sender_user_id == ^sender_user_id and r.client_request_id == ^client_request_id and
            is_nil(r.org_id),
        limit: 1
      )
    )
  end

  defp find_replay_request(sender_user_id, client_request_id, org_id) do
    Repo.one(
      from(r in TaskRequest,
        where:
          r.sender_user_id == ^sender_user_id and r.client_request_id == ^client_request_id and
            r.org_id == ^org_id,
        limit: 1
      )
    )
  end

  defp get_grant(workspace_id, grant_id) when is_binary(grant_id),
    do: Repo.get_by(TaskRequestGrant, id: grant_id, workspace_id: workspace_id)

  defp get_grant(_workspace_id, _grant_id), do: nil

  defp get_incoming(workspace_id, request_id) when is_binary(request_id),
    do: Repo.get_by(TaskRequest, id: request_id, workspace_id: workspace_id)

  defp get_incoming(_workspace_id, _request_id), do: nil

  defp below_grant_limit(workspace_id) do
    now = now()

    count =
      Repo.one(
        from(g in TaskRequestGrant,
          where:
            g.workspace_id == ^workspace_id and
              (g.status == "active" or
                 (g.status == "invited" and
                    (is_nil(g.invite_expires_at) or g.invite_expires_at > ^now))),
          select: count(g.id)
        )
      )

    if count < @grant_limit, do: :ok, else: {:error, :task_request_grant_limit}
  end

  ## Authorization and input

  # The Workspace owner's own full session. A restricted session (a channel
  # panel cookie) manages nothing here.
  defp authorize_owner(user, session, workspace_id) do
    with :ok <- full_session(session),
         {:ok, %{"kind" => kind} = workspace} when kind in ["standard", "team"] <-
           Workspaces.authorize(user, session, workspace_id) do
      {:ok, workspace}
    else
      {:ok, _guest} -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  defp full_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_session(_session), do: :ok

  defp settings(attrs, defaults) when is_map(attrs) do
    mode = Map.get(attrs, "mode", defaults[:mode] || "review")
    daily = Map.get(attrs, "daily_limit", defaults[:daily_limit] || @default_daily_limit)
    pending = Map.get(attrs, "pending_limit", defaults[:pending_limit] || @default_pending_limit)

    cond do
      mode not in @modes ->
        {:error, {:bad_request, "mode must be review or auto_accept"}}

      not (is_integer(daily) and daily in 1..@max_daily_limit) ->
        {:error, {:bad_request, "daily_limit must be between 1 and #{@max_daily_limit}"}}

      not (is_integer(pending) and pending in 1..@max_pending_limit) ->
        {:error, {:bad_request, "pending_limit must be between 1 and #{@max_pending_limit}"}}

      true ->
        {:ok, %{mode: mode, daily_limit: daily, pending_limit: pending}}
    end
  end

  defp settings(_attrs, _defaults), do: {:error, {:bad_request, "invalid task request grant"}}

  defp accept_edit(attrs) when is_map(attrs) do
    with {:ok, title} <- optional_accept_text(attrs["title"]),
         {:ok, content} <- optional_accept_text(attrs["content"]),
         true <- is_nil(attrs["runs_on"]) or is_map(attrs["runs_on"]),
         true <- is_nil(attrs["model"]) or is_map(attrs["model"]),
         true <- is_nil(attrs["repo"]) or is_map(attrs["repo"]),
         true <- is_nil(attrs["account_id"]) or is_binary(attrs["account_id"]),
         true <- attrs["to"] in [nil, "task", "router"],
         true <- attrs["to"] != "router" or (is_nil(attrs["runs_on"]) and is_nil(attrs["model"])) do
      {:ok,
       %{}
       |> put_present("to", attrs["to"])
       |> put_present("title", title)
       |> put_present("content", content)
       |> put_present("runs_on", attrs["runs_on"])
       |> put_present("model", attrs["model"])
       |> put_present("repo", attrs["repo"])
       |> put_present("account_id", attrs["account_id"])}
    else
      false -> {:error, {:bad_request, "invalid task request acceptance"}}
      {:error, _reason} = error -> error
    end
  end

  defp accept_edit(_attrs), do: {:error, {:bad_request, "invalid task request acceptance"}}

  defp ensure_request_unchanged(%TaskRequest{} = request, edit) do
    title_changed? = is_binary(edit["title"]) and edit["title"] != request.title
    content_changed? = is_binary(edit["content"]) and edit["content"] != request.content

    if title_changed? or content_changed?,
      do: {:error, :task_request_edit_not_allowed},
      else: :ok
  end

  defp optional_accept_text(nil), do: {:ok, nil}

  defp optional_accept_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp optional_accept_text(_value), do: {:error, {:bad_request, "text must be a string"}}

  defp incoming_filter(nil), do: {:ok, :pending}
  defp incoming_filter("pending"), do: {:ok, :pending}
  defp incoming_filter("all"), do: {:ok, :all}
  defp incoming_filter(_), do: {:error, {:bad_request, "status must be pending or all"}}

  defp required_text(value, max) do
    case optional_text(value, max) do
      {:ok, nil} -> {:error, {:bad_request, "content is required"}}
      other -> other
    end
  end

  defp optional_text(nil, _max), do: {:ok, nil}

  defp optional_text(value, max) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" ->
        {:ok, nil}

      not String.valid?(value) or byte_size(value) > max ->
        {:error, {:bad_request, "text is too long"}}

      String.contains?(value, <<0>>) ->
        {:error, {:bad_request, "text contains a null character"}}

      true ->
        {:ok, value}
    end
  end

  defp optional_text(_value, _max), do: {:error, {:bad_request, "text must be a string"}}

  defp client_request_id(value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z0-9_.:-]{1,128}\z/, value),
      do: {:ok, value},
      else: {:error, {:bad_request, "invalid client_request_id"}}
  end

  defp client_request_id(_value), do: {:error, {:bad_request, "client_request_id is required"}}

  defp title_of(content) do
    content
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.trim()
    |> String.slice(0, 80)
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp new_id(prefix),
    do: prefix <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

  defp new_token,
    do: @token_bytes |> SystemsRuntime.Proc.random_bytes() |> Base.url_encode64(padding: false)

  defp now, do: SystemsClock.utc_now()

  defp unix(%DateTime{} = value), do: DateTime.to_unix(value)
  defp unix(_value), do: nil
end
