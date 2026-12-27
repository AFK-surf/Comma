defmodule Comma.Collaborations do
  @moduledoc """
  Collaborative Tasks: a Task one person hosts in their Workspace and shares
  with people they work with.

  The host starts it with people of their People list (those they hold an
  active Task Request grant with, either way) and its first message. Salix
  makes the Task with a Worker of its own that reaches nothing of the host's
  Group (`Comma.Salix.Client.create_collaborative_task/2`), and each person is
  invited (`invited`). An invited person joins (`active`) or declines
  (`declined`). An active member reads and writes that one Task through
  `/v1/comma/collaborations/...`; no other Task, chat, file or setting of the
  host's Workspace. A member leaves (`left`), or the host removes them
  (`removed`), and their access ends at once.

  A personal Workspace's Task, and a Team Workspace's Task started before
  `open_membership` existed, keep the members named when it started: no row
  is added afterwards, so no one reads what was written before they could be
  named. A Team Workspace's Task started since (`open_membership: true` on
  each of its rows) takes more people afterwards (`add_members/5`): its
  host adds colleagues of their People, an earlier answer (`declined`,
  `left`, `removed`) is invited again on the same row, and whoever joins
  reads the whole Task, what was written before they joined included. Its
  people hear in the Task who left or was taken out; who joined is not said
  there yet (clients that know such a line come first).

  A Task holds at most `member_limit/1` invited and active people besides its
  host: 7 with fixed members, 50 with open membership; one add names at most
  20. The host is never a row: owning the Workspace is the host's authority.
  The Task's usage is the host Workspace's.
  See `docs/architecture/DOMAIN_CONCEPTS.md` (Collaborative Task).
  """

  import Ecto.Query

  alias Comma.Data.{
    CollaborationInviteSend,
    TaskCollaborator,
    TaskRequestGrant,
    Workspace
  }

  alias Comma.{CollaborationGuests, Repo, Workspaces}

  # How many invited and active people a Task holds besides its host, by
  # whether it takes people after it starts; and how many one add names.
  @fixed_member_limit 7
  @open_member_limit 50
  @max_added_people 20
  @seated ~w(invited active)
  @answered ~w(declined left removed)
  # The line its people read in the Task when one joins, leaves or is taken out.
  @member_event "collaboration.member_changed"
  @title_bytes 200
  @content_bytes 16_000
  @invite_ttl_seconds 7 * 86_400
  @max_daily_email_invites 20
  @daily_window_seconds 86_400
  @closed_invite_statuses ~w(cancelled archived deleted)
  @request_id_pattern ~r/\A[A-Za-z0-9_-]{1,128}\z/

  ## Host

  @doc """
  Start a Collaborative Task in the host's Workspace with `attrs["people"]`
  (user ids of their People) and its first message `attrs["content"]`. A
  start asked again with the same `client_request_id` answers the same Task.
  """
  def start(user, session, workspace_id, attrs) when is_map(attrs) do
    with {:ok, workspace} <- authorize_host(user, session, workspace_id),
         open? = team_host?(workspace),
         limit = member_limit(open?),
         {:ok, emails} <- emails(attrs["emails"], user["email"]),
         :ok <- authorize_external_emails(workspace, emails),
         {:ok, people} <- people_ids(attrs["people"], user["id"], limit),
         emails = emails -- people_emails(people),
         :ok <- check_recipient_count(people, emails, limit),
         {:ok, content} <- text(attrs["content"], @content_bytes, "content"),
         {:ok, request_id} <- request_id(attrs["client_request_id"]),
         salix_request_id = "comma-collaboration:" <> user["id"] <> ":" <> request_id,
         :ok <- all_contacts(workspace, user["id"], people),
         title = title(attrs["title"], content),
         task_attrs =
           %{
             "title" => title,
             "content" => content,
             "client_request_id" => salix_request_id,
             "owner_user_id" => workspace["owner_user_id"],
             "collaboration" => %{"host_user_id" => user["id"], "members" => people}
           }
           |> then(fn map ->
             case user["name"] do
               name when is_binary(name) ->
                 case String.trim(name) do
                   "" -> map
                   trimmed -> Map.put(map, "owner_user_name", trimmed)
                 end

               _ ->
                 map
             end
           end)
           |> then(fn map ->
             if attrs["carry_uploads"] == true, do: Map.put(map, "carry_uploads", true), else: map
           end) do
      case create_and_seat_started(
             workspace,
             user["id"],
             workspace_id,
             salix_request_id,
             task_attrs,
             title,
             people,
             emails,
             open?
           ) do
        {:ok, {:inserted, task, rows}} ->
          # Each person hears of it by email and native push too, not only when they open Comma.
          Comma.Workers.CollaborationInvite.enqueue(Enum.map(rows, & &1.id))

          rows
          |> Enum.filter(&is_binary(&1[:user_id]))
          |> Enum.map(& &1.id)
          |> Comma.Workers.CollaborationPush.enqueue_collaboration_invites()

          Enum.each(people, &changed/1)
          {:ok, %{"task" => %{"id" => task["conversation_id"], "group_id" => task["group_id"]}}}

        {:ok, {:retried, task}} ->
          {:ok, %{"task" => %{"id" => task["conversation_id"], "group_id" => task["group_id"]}}}

        {:error, :members_fixed} ->
          {:error, :conflict}

        {:error, {:conflict, _reason}} ->
          {:error, :conflict}

        {:error, _reason} = error ->
          error
      end
    else
      # The same start asked again with other people: Salix holds the first
      # Task under this request id, and its members were fixed then.
      {:error, {:conflict, _reason}} -> {:error, :conflict}
      other -> other
    end
  end

  def start(_user, _session, _workspace_id, _attrs),
    do: {:error, {:bad_request, "invalid collaboration"}}

  defp create_and_seat_started(
         workspace,
         host_id,
         workspace_id,
         _salix_request_id,
         task_attrs,
         title,
         people,
         [],
         open?
       ) do
    with {:ok, task} <- Comma.Salix.Client.impl().create_collaborative_task(workspace, task_attrs) do
      Repo.transaction(fn ->
        seat_started_in_tx!(task, host_id, workspace_id, title, people, [], open?)
      end)
    end
  end

  # External email invites serialize per host before creating the Salix Task so
  # concurrent starts competing for the last daily quota slot never leave an
  # orphan Salix group/worker/conversation on a 429 rejection, while retrying an
  # already-created client_request_id still succeeds idempotently.
  defp create_and_seat_started(
         workspace,
         host_id,
         workspace_id,
         salix_request_id,
         task_attrs,
         title,
         people,
         emails,
         open?
       ) do
    Repo.transaction(fn ->
      lock_invite_quota!(host_id)

      with {:error, reason} <-
             precheck_email_daily_quota(workspace, host_id, salix_request_id, length(emails)),
           do: Repo.rollback(reason)

      task =
        case Comma.Salix.Client.impl().create_collaborative_task(workspace, task_attrs) do
          {:ok, task} -> task
          {:error, reason} -> Repo.rollback(reason)
        end

      seat_started_in_tx!(task, host_id, workspace_id, title, people, emails, open?)
    end)
  end

  defp seat_started_in_tx!(task, host_id, workspace_id, title, people, emails, open?) do
    now = now()

    # Serialize concurrent retries of the same Task with a transaction-scoped
    # advisory lock so rows and invite notifications are created at most once.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "comma_task_collaborators:" <> task["conversation_id"]
    ])

    existing =
      from(c in TaskCollaborator,
        where: c.conversation_id == ^task["conversation_id"],
        select: {c.user_id, c.invited_email}
      )
      |> Repo.all()

    cond do
      existing == [] ->
        if emails != [] do
          # Re-check under the already-held host quota lock for the crash-recovery
          # case where Salix created the Task earlier before local rows committed.
          with {:error, reason} <- email_daily_quota(host_id, length(emails)),
               do: Repo.rollback(reason)
        end

        rows =
          for person <- people do
            %{
              id: new_id("tcb_"),
              workspace_id: workspace_id,
              group_id: task["group_id"],
              conversation_id: task["conversation_id"],
              title: title,
              host_user_id: host_id,
              user_id: person,
              status: "invited",
              open_membership: open?,
              inserted_at: now,
              updated_at: now
            }
          end ++
            for email <- emails do
              # A seat for someone not yet on Comma: gets a 7-day direct guest link
              # and whoever signs in with this address also takes the seat (`claim/1`).
              %{
                id: new_id("tcb_"),
                workspace_id: workspace_id,
                group_id: task["group_id"],
                conversation_id: task["conversation_id"],
                title: title,
                host_user_id: host_id,
                invited_email: email,
                invite_token: new_invite_token(),
                invite_expires_at: DateTime.add(now, @invite_ttl_seconds, :second),
                status: "invited",
                open_membership: open?,
                inserted_at: now,
                updated_at: now
              }
            end

        Repo.insert_all(TaskCollaborator, rows)

        email_sends =
          for row <- rows, is_nil(row[:user_id]) do
            %{
              id: new_id("cis_"),
              host_user_id: host_id,
              collaborator_id: row.id,
              inserted_at: now
            }
          end

        if email_sends != [], do: Repo.insert_all(CollaborationInviteSend, email_sends)
        {:inserted, task, rows}

      retried?(existing, people ++ emails, open?) ->
        {:retried, task}

      true ->
        Repo.rollback(:members_fixed)
    end
  end

  defp retried?(existing, named, open?) do
    held = MapSet.new(existing, fn {id, email} -> email || id end)
    named = MapSet.new(named)
    held == named or (open? and MapSet.subset?(named, held))
  end

  @doc """
  How many invited and active people a Task holds besides its host: 7 when
  its members are fixed, 50 when it takes people after it starts.
  """
  def member_limit(true), do: @open_member_limit
  def member_limit(_open?), do: @fixed_member_limit

  @doc """
  The members of one of the host's Collaborative Tasks, as the host sees them
  (`data`), and its `membership`: whether it takes people after it starts
  (`open`), its `limit` and its invited and active people (`count`).
  """
  def members(user, session, workspace_id, conversation_id) do
    with {:ok, _workspace} <- authorize_host(user, session, workspace_id) do
      {:ok, roster(workspace_id, conversation_id)}
    end
  end

  defp roster(workspace_id, conversation_id) do
    rows = task_rows(workspace_id, conversation_id)
    users = users(Enum.map(rows, & &1.user_id))
    open? = Enum.any?(rows, & &1.open_membership)

    %{
      "data" => Enum.map(rows, &host_member_view(&1, users)),
      "membership" => %{
        "open" => open?,
        "limit" => member_limit(open?),
        "count" => Enum.count(rows, &(&1.status in @seated))
      }
    }
  end

  defp task_rows(workspace_id, conversation_id),
    do:
      from(c in TaskCollaborator,
        where: c.workspace_id == ^workspace_id and c.conversation_id == ^conversation_id,
        order_by: [asc: c.inserted_at, asc: c.id]
      )
      |> Repo.all()

  @doc """
  The host adds people of their People (`attrs["people"]`, user ids, at most
  20) to a Team Workspace's Collaborative Task after it started. Each is
  invited as at the start: a new row, or the same row again after an earlier
  answer (`declined`, `left`, `removed`), counted toward the host's invite
  sends. Someone already invited or in it stays as they are. All of them or
  none: a Task with fixed members (`:members_fixed`), a cancelled, archived
  or deleted Task (`:task_closed`), a Task that would hold more than
  `member_limit/1` (`:member_limit_reached`) or anyone who may not be invited
  refuses the whole add. Answers as `members/4`.
  """
  def add_members(user, session, workspace_id, conversation_id, attrs) when is_map(attrs) do
    with {:ok, _workspace} <- authorize_host(user, session, workspace_id),
         %TaskCollaborator{} = first <-
           List.first(task_rows(workspace_id, conversation_id)) || {:error, :not_found},
         {:ok, people} <- added_people(attrs["people"], user["id"]),
         true <- first.open_membership || {:error, {:conflict, "members_fixed"}},
         {:ok, workspace} <- Workspaces.collaboration_host(workspace_id),
         {:ok, task_title} <- task_takes_people(workspace, first),
         :ok <- all_contacts(workspace, user["id"], people),
         {:ok, {invited, at}} <- seat(first, user["id"], people, task_title) do
      if invited != [] do
        nonce = Integer.to_string(DateTime.to_unix(at, :microsecond))
        Comma.Workers.CollaborationInvite.enqueue(invited, nonce)
        Comma.Workers.CollaborationPush.enqueue_collaboration_invites(invited, nonce)
      end

      # Whoever was added hears of their invite, and everyone in it of the
      # new names.
      from(c in TaskCollaborator,
        where: c.conversation_id == ^first.conversation_id and c.status in @seated,
        select: c.user_id
      )
      |> Repo.all()
      |> Enum.each(&changed/1)

      {:ok, roster(workspace_id, conversation_id)}
    end
  end

  def add_members(_user, _session, _workspace_id, _conversation_id, _attrs),
    do: {:error, {:bad_request, "people is required"}}

  defp added_people(people, host_id) when is_list(people) do
    people = Enum.uniq(people)

    cond do
      people == [] ->
        {:error, {:bad_request, "people is required"}}

      length(people) > @max_added_people ->
        {:error, {:bad_request, "at most #{@max_added_people} people at once"}}

      Enum.any?(people, &(not is_binary(&1) or &1 == "" or &1 == host_id)) ->
        {:error, {:bad_request, "people are other people's user ids"}}

      true ->
        {:ok, people}
    end
  end

  defp added_people(_people, _host_id), do: {:error, {:bad_request, "people is required"}}

  # People are added only while the Task is open or done; a Task that cannot
  # be read now adds no one.
  defp task_takes_people(workspace, row) do
    client = Comma.Salix.Client.impl()
    scoped = Workspaces.scope_collaboration_group(workspace, row.group_id)

    with {:ok, resolved} <- client.resolve_workspace_scope(scoped),
         {:ok, task} <- client.get_group_conversation(resolved, row.conversation_id) do
      if task["status"] in @closed_invite_statuses do
        {:error, {:conflict, "task_closed"}}
      else
        current_title =
          case nonblank(task["title"]) do
            nil -> row.title
            t -> truncate(t, @title_bytes)
          end

        {:ok, current_title}
      end
    else
      {:error, reason} when reason in [:not_found, :workspace_not_found] -> {:error, :not_found}
      {:error, _reason} = error -> error
      _other -> {:error, :unavailable}
    end
  end

  # One add at a time per Task (a transaction-scoped advisory lock), so two
  # adds cannot together pass the limit. Answers the rows invited and when.
  defp seat(%TaskCollaborator{} = first, host_id, people, task_title) do
    now = now()
    limit = member_limit(true)

    Repo.transaction(fn ->
      # Acquire host quota lock before conversation lock (global lock order).
      lock_invite_quota!(host_id)

      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
        "comma_task_collaborators:" <> first.conversation_id
      ])

      rows = task_rows(first.workspace_id, first.conversation_id)

      held =
        for %TaskCollaborator{user_id: id} = row <- rows, is_binary(id), into: %{}, do: {id, row}

      fresh = Enum.reject(people, &Map.has_key?(held, &1))

      again =
        for id <- people,
            %TaskCollaborator{status: s} = row <- [held[id]],
            s in @answered,
            do: row

      if Enum.count(rows, &(&1.status in @seated)) + length(fresh) + length(again) > limit,
        do: Repo.rollback({:member_limit_reached, limit})

      # Inviting someone again sends them the invite again: it counts toward
      # the host's daily invite sends.
      if again != [] do
        with {:error, reason} <- email_daily_quota(host_id, length(again)),
             do: Repo.rollback(reason)
      end

      inserted =
        for person <- fresh do
          %{
            id: new_id("tcb_"),
            workspace_id: first.workspace_id,
            group_id: first.group_id,
            conversation_id: first.conversation_id,
            title: task_title,
            host_user_id: host_id,
            user_id: person,
            status: "invited",
            open_membership: true,
            inserted_at: now,
            updated_at: now
          }
        end

      if inserted != [], do: Repo.insert_all(TaskCollaborator, inserted)
      again_ids = Enum.map(again, & &1.id)

      if again_ids != [] do
        from(c in TaskCollaborator, where: c.id in ^again_ids and c.status in @answered)
        |> Repo.update_all(
          set: [status: "invited", title: task_title, decided_at: nil, updated_at: now]
        )

        Repo.insert_all(
          CollaborationInviteSend,
          for id <- again_ids do
            %{id: new_id("cis_"), host_user_id: host_id, collaborator_id: id, inserted_at: now}
          end
        )
      end

      {Enum.map(inserted, & &1.id) ++ again_ids, now}
    end)
  end

  @doc "The host takes a member (or an invite not yet answered) out of the Task."
  def remove(user, session, workspace_id, conversation_id, member_user_id) do
    with {:ok, _workspace} <- authorize_host(user, session, workspace_id),
         %TaskCollaborator{} = row <-
           Repo.one(
             from(c in TaskCollaborator,
               where:
                 c.workspace_id == ^workspace_id and c.conversation_id == ^conversation_id and
                   (c.user_id == ^member_user_id or c.id == ^member_user_id or
                      (is_nil(c.user_id) and c.invited_email == ^member_user_id))
             )
           ) || {:error, :not_found},
         {:ok, _row} <- settle(row, ~w(invited active), "removed") do
      CollaborationGuests.revoke_sessions(row.id)
      :ok
    end
  end

  @doc """
  Host manually resends an invitation email for an unclaimed external email seat
  (`user_id: nil`, `status in ["invited", "active"]`): rotates `invite_token`,
  resets `invite_expires_at` to `now + 7 days`, counts toward the 20/24h host
  cap, and enqueues a fresh invitation email.
  """
  def resend_invite(user, session, workspace_id, conversation_id, member_id) do
    with {:ok, _workspace} <- authorize_host(user, session, workspace_id),
         %TaskCollaborator{user_id: nil, status: status} = row
         when status in ["invited", "active"] <-
           Repo.one(
             from(c in TaskCollaborator,
               where:
                 c.workspace_id == ^workspace_id and c.conversation_id == ^conversation_id and
                   is_nil(c.user_id) and
                   (c.id == ^member_id or c.invited_email == ^member_id)
             )
           ) || {:error, :not_found} do
      now = now()
      new_token = new_invite_token()
      expires_at = DateTime.add(now, @invite_ttl_seconds, :second)

      case Repo.transaction(fn ->
             lock_invite_quota!(user["id"])

             with {:error, reason} <- email_daily_quota(user["id"], 1),
                  do: Repo.rollback(reason)

             case from(c in TaskCollaborator,
                    where:
                      c.id == ^row.id and is_nil(c.user_id) and c.status in ["invited", "active"]
                  )
                  |> Repo.update_all(
                    set: [
                      invite_token: new_token,
                      invite_expires_at: expires_at,
                      updated_at: now
                    ]
                  ) do
               {1, _} ->
                 Repo.insert_all(CollaborationInviteSend, [
                   %{
                     id: new_id("cis_"),
                     host_user_id: user["id"],
                     collaborator_id: row.id,
                     inserted_at: now
                   }
                 ])

                 :ok

               _ ->
                 Repo.rollback(:not_found)
             end
           end) do
        {:ok, :ok} ->
          Comma.Workers.CollaborationInvite.enqueue_resend(row.id, new_token)

          {:ok,
           %{
             "id" => row.id,
             "invited_email" => row.invited_email,
             "status" => row.status,
             "invite_expires_at" => DateTime.to_iso8601(expires_at)
           }}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :not_found}
    end
  end

  ## Members

  @doc "The person's invites and the Tasks they are a member of, newest first."
  def list(user, session, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, domain} <- resolve_list_domain(user, session, opts) do
      if domain == :personal, do: claim(user)
      {:ok, list_rows(user, domain, Keyword.get(opts, :status))}
    end
  end

  @router_list_limit 50

  @doc """
  The Tasks together of `user_id` as the Router of their own Workspace Group
  `group_id` may know them: those they host from that Workspace and those they
  were invited to or are a member of in the same domain (`list/3`), newest
  first, at most #{@router_list_limit}. Metadata only — ids, role, membership,
  status, how many people and when — never a title or anything said in it: a
  title may be the first line of a forwarded message. Anyone but the
  Workspace's owner, or a Group of no active Workspace, gets `[]`.
  """
  def router_list(group_id, user_id)
      when is_binary(group_id) and group_id != "" and is_binary(user_id) and user_id != "" do
    case Repo.get_by(Workspace,
           salix_group_id: group_id,
           owner_user_id: user_id,
           status: "active"
         ) do
      %Workspace{} = workspace ->
        domain =
          case workspace do
            %Workspace{kind: "team", org_id: org_id} when is_binary(org_id) -> {:org, org_id}
            _ -> :personal
          end

        (hosted_router_entries(workspace.id, user_id) ++
           member_router_entries(user_id, domain))
        |> Enum.sort_by(&{&1["started_at"] || 0, &1["conversation_id"]}, :desc)
        |> Enum.uniq_by(&{&1["group_id"], &1["conversation_id"]})
        |> Enum.take(@router_list_limit)
        |> put_router_task_status()

      _ ->
        []
    end
  end

  def router_list(_group_id, _user_id), do: []

  # The host is never a row: each Task they host is its seats' conversation.
  defp hosted_router_entries(workspace_id, user_id) do
    from(c in TaskCollaborator,
      where: c.host_user_id == ^user_id and c.workspace_id == ^workspace_id,
      group_by: [c.group_id, c.conversation_id],
      select: %{
        group_id: c.group_id,
        conversation_id: c.conversation_id,
        started_at: min(c.inserted_at),
        seated: filter(count(c.id), c.status in @seated)
      },
      order_by: [desc: min(c.inserted_at)],
      limit: @router_list_limit
    )
    |> Repo.all()
    |> Enum.map(fn row ->
      %{
        "conversation_id" => row.conversation_id,
        "group_id" => row.group_id,
        "role" => "host",
        "member_count" => row.seated,
        "started_at" => unix(row.started_at)
      }
    end)
  end

  # Its own seat rows only, with each Task's seated count in one more read:
  # no titles, names or member lists (`list/3` builds those for its window).
  # A closed Task's unanswered invite is dropped with the status read in
  # `put_router_task_status/1`.
  defp member_router_entries(user_id, domain) do
    rows =
      from(c in TaskCollaborator,
        join: w in Workspace,
        on: w.id == c.workspace_id and w.status == "active",
        where: c.user_id == ^user_id and c.status in @seated,
        order_by: [desc: c.inserted_at, desc: c.id],
        limit: @router_list_limit,
        select: %{
          group_id: c.group_id,
          conversation_id: c.conversation_id,
          status: c.status,
          inserted_at: c.inserted_at
        }
      )
      |> then(fn base ->
        case domain do
          {:org, org_id} -> where(base, [_c, w], w.kind == "team" and w.org_id == ^org_id)
          :personal -> where(base, [_c, w], w.kind != "team")
        end
      end)
      |> Repo.all()

    counts = seated_counts(Enum.map(rows, & &1.conversation_id))

    Enum.map(rows, fn row ->
      %{
        "conversation_id" => row.conversation_id,
        "group_id" => row.group_id,
        "role" => "member",
        "membership" => row.status,
        "member_count" => Map.get(counts, row.conversation_id, 0),
        "started_at" => unix(row.inserted_at)
      }
    end)
  end

  defp seated_counts([]), do: %{}

  defp seated_counts(conversation_ids) do
    from(c in TaskCollaborator,
      where: c.conversation_id in ^Enum.uniq(conversation_ids) and c.status in @seated,
      group_by: c.conversation_id,
      select: {c.conversation_id, count(c.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  # Each Task's own status (running, completed, ...), in one read; a Task the
  # read misses keeps no status rather than failing the list. An unanswered
  # invite to a closed Task leaves the list, as in `list/3`.
  defp put_router_task_status([]), do: []

  defp put_router_task_status(entries) do
    group_ids = entries |> Enum.map(& &1["group_id"]) |> Enum.uniq()
    conversation_ids = Enum.map(entries, & &1["conversation_id"])

    statuses =
      case Comma.Salix.Client.list_groups_conversations(
             %{},
             group_ids,
             kind: "agent_task",
             archive: "include",
             limit: length(conversation_ids),
             conversation_ids: conversation_ids
           ) do
        {:ok, %{"data" => conversations}} when is_list(conversations) ->
          Map.new(conversations, &{{&1["group_id"], &1["conversation_id"]}, &1["status"]})

        _ ->
          %{}
      end

    entries
    |> Enum.map(fn entry ->
      case statuses[{entry["group_id"], entry["conversation_id"]}] do
        status when is_binary(status) -> Map.put(entry, "status", status)
        _ -> entry
      end
    end)
    |> Enum.reject(&(&1["membership"] == "invited" and &1["status"] in @closed_invite_statuses))
  end

  defp resolve_list_domain(user, session, opts) do
    case Keyword.get(opts, :workspace_id) do
      ws_id when is_binary(ws_id) and ws_id != "" ->
        case Workspaces.authorize(user, session, ws_id) do
          {:ok, %{"kind" => "team", "org_id" => org_id}} when is_binary(org_id) ->
            {:ok, {:org, org_id}}

          {:ok, _personal} ->
            {:ok, :personal}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        case Keyword.get(opts, :org_id) do
          org_id when is_binary(org_id) and org_id != "" -> {:ok, {:org, org_id}}
          _ -> {:ok, :personal}
        end
    end
  end

  @doc """
  The avatar of a person in a Collaborative Task (its host or a member), at
  revision `avatar_id`, for the Task's host or an invited/active member:
  `{:ok, content_type, body}`.
  """
  def member_avatar(user, session, group_id, conversation_id, target_user_id, avatar_id) do
    with :ok <- full_session(session),
         true <- is_binary(group_id) and is_binary(conversation_id) and is_binary(target_user_id) do
      rows =
        from(c in TaskCollaborator,
          join: w in Workspace,
          on: w.id == c.workspace_id and w.status == "active",
          where: c.group_id == ^group_id and c.conversation_id == ^conversation_id,
          select: {c.host_user_id, c.user_id, c.status, w.kind, w.org_id}
        )
        |> Repo.all()

      caller_is_host? = Enum.any?(rows, fn {host_id, _, _, _, _} -> host_id == user["id"] end)

      caller_is_member? =
        Enum.any?(rows, fn {_, member_id, status, _, _} ->
          member_id == user["id"] and status in ["invited", "active"]
        end)

      caller_allowed? =
        cond do
          caller_is_host? ->
            true

          caller_is_member? ->
            case rows do
              [{_, _, _, "team", org_id} | _] when is_binary(org_id) ->
                Repo.exists?(
                  from(w in Workspace,
                    where:
                      w.owner_user_id == ^user["id"] and w.kind == "team" and w.org_id == ^org_id and
                        w.status == "active"
                  )
                )

              _ ->
                true
            end

          true ->
            false
        end

      target_in_task? =
        Enum.any?(rows, fn {host_id, member_id, _status, _kind, _org_id} ->
          host_id == target_user_id or member_id == target_user_id
        end)

      if caller_allowed? and target_in_task?,
        do: Comma.ProfileAvatar.fetch(target_user_id, avatar_id),
        else: {:error, :not_found}
    else
      false -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc false
  def claim_and_retire_for_email_change!(user_id, email)
      when is_binary(user_id) and is_binary(email) do
    email = String.downcase(email)
    now = now()

    taken =
      from(c in TaskCollaborator, where: c.user_id == ^user_id, select: c.conversation_id)

    active_personal_workspaces =
      from(w in Workspace, where: w.kind != "team" and w.status == "active", select: w.id)

    {_claimed_count, claimed_ids} =
      from(c in TaskCollaborator,
        where:
          is_nil(c.user_id) and c.invited_email == ^email and
            (c.status == "active" or
               (c.status == "invited" and
                  (is_nil(c.invite_expires_at) or c.invite_expires_at > ^now))) and
            c.host_user_id != ^user_id and c.conversation_id not in subquery(taken) and
            c.workspace_id in subquery(active_personal_workspaces),
        select: c.id
      )
      |> Repo.update_all(set: [user_id: user_id, invite_token: nil, updated_at: now])

    # Retire any remaining unclaimed seats tied to the released email so a future
    # account registering that address can never inherit them.
    {_retired_count, retired_ids} =
      from(c in TaskCollaborator,
        where:
          is_nil(c.user_id) and c.invited_email == ^email and
            c.status in ["invited", "active"],
        select: c.id
      )
      |> Repo.update_all(
        set: [status: "declined", invite_token: nil, decided_at: now, updated_at: now]
      )

    %{claimed_ids: claimed_ids, retired_ids: retired_ids}
  end

  # The seats invited by the account's own (signed-in, so confirmed) address
  # become its own: their invites then show as any invite does. A seat for a
  # Task the account is already in stays unclaimed.
  defp claim(%{"id" => id, "email" => email}) when is_binary(id) and is_binary(email) do
    if Comma.GuestMode.guest_email?(email), do: :ok, else: claim(id, String.downcase(email))
  end

  defp claim(_user), do: :ok

  defp claim(id, email) do
    # Almost no one has a seat waiting by email: one read of the partial
    # index first, and the write only when there is one.
    waiting =
      Repo.exists?(
        from(c in TaskCollaborator, where: is_nil(c.user_id) and c.invited_email == ^email)
      )

    if waiting, do: take_seats(id, email), else: :ok
  end

  defp take_seats(id, email) do
    now = now()

    taken =
      from(c in TaskCollaborator, where: c.user_id == ^id, select: c.conversation_id)

    active_personal_workspaces =
      from(w in Workspace, where: w.kind != "team" and w.status == "active", select: w.id)

    {_count, claimed_ids} =
      from(c in TaskCollaborator,
        where:
          is_nil(c.user_id) and c.invited_email == ^email and
            (c.status == "active" or
               (c.status == "invited" and
                  (is_nil(c.invite_expires_at) or c.invite_expires_at > ^now))) and
            c.host_user_id != ^id and c.conversation_id not in subquery(taken) and
            c.workspace_id in subquery(active_personal_workspaces),
        select: c.id
      )
      |> Repo.update_all(set: [user_id: id, updated_at: now])

    Enum.each(claimed_ids, &CollaborationGuests.revoke_sessions/1)
    :ok
  end

  defp authorize_external_emails(_workspace, []), do: :ok

  defp authorize_external_emails(workspace, _emails),
    do: Workspaces.Capabilities.check(workspace["kind"], :external_collaboration)

  defp list_rows(user, domain, status) do
    domain_scoped =
      from(c in TaskCollaborator,
        join: w in Workspace,
        on: w.id == c.workspace_id and w.status == "active",
        where: c.user_id == ^user["id"],
        order_by: [desc: c.inserted_at, desc: c.id],
        limit: 100
      )
      |> then(fn base ->
        case domain do
          {:org, org_id} ->
            where(base, [_c, w], w.kind == "team" and w.org_id == ^org_id)

          :personal ->
            where(base, [_c, w], w.kind != "team")
        end
      end)

    {rows, statuses} =
      case status do
        "active" ->
          rows =
            domain_scoped
            |> where([c, _w], c.status == "active")
            |> Repo.all()

          {rows, fetch_task_statuses(rows)}

        "invited" ->
          rows =
            domain_scoped
            |> where([c, _w], c.status == "invited")
            |> Repo.all()

          statuses = fetch_task_statuses(rows)
          {reject_closed_invites(rows, statuses), statuses}

        _all ->
          active_rows =
            domain_scoped
            |> where([c, _w], c.status == "active")
            |> Repo.all()

          invited_rows =
            domain_scoped
            |> where([c, _w], c.status == "invited")
            |> Repo.all()

          statuses = fetch_task_statuses(active_rows ++ invited_rows)
          invited_rows = reject_closed_invites(invited_rows, statuses)

          rows =
            (active_rows ++ invited_rows)
            |> Enum.sort_by(&{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}, :desc)
            |> Enum.take(100)

          {rows, statuses}
      end

    list_view(rows, statuses)
  end

  # Each Task's own status in one batch read; a missing or failed read returns
  # an empty map rather than failing the list.
  defp fetch_task_statuses([]), do: %{}

  defp fetch_task_statuses(rows) do
    group_ids = rows |> Enum.map(& &1.group_id) |> Enum.uniq()
    conversation_ids = rows |> Enum.map(& &1.conversation_id) |> Enum.uniq()

    case Comma.Salix.Client.list_groups_conversations(
           %{},
           group_ids,
           kind: "agent_task",
           archive: "include",
           limit: length(conversation_ids),
           conversation_ids: conversation_ids
         ) do
      {:ok, %{"data" => conversations}} when is_list(conversations) ->
        Map.new(conversations, &{{&1["group_id"], &1["conversation_id"]}, &1["status"]})

      _ ->
        %{}
    end
  end

  # An unanswered invite whose Task was cancelled, archived or deleted stays out
  # of the invitee's list; already-active members keep their Task history.
  defp reject_closed_invites(rows, statuses) when map_size(statuses) == 0, do: rows

  defp reject_closed_invites(rows, statuses) do
    Enum.reject(rows, fn row ->
      row.status == "invited" and
        statuses[{row.group_id, row.conversation_id}] in @closed_invite_statuses
    end)
  end

  defp list_view([], _statuses), do: []

  defp list_view(rows, statuses) do
    others =
      from(c in TaskCollaborator,
        where:
          c.conversation_id in ^Enum.map(rows, & &1.conversation_id) and
            c.status in ["invited", "active"]
      )
      |> Repo.all()
      |> Enum.group_by(& &1.conversation_id)

    # Hosts and members, in one read.
    named =
      users(
        Enum.map(rows, & &1.host_user_id) ++
          Enum.flat_map(Map.values(others), fn list -> Enum.map(list, & &1.user_id) end)
      )

    Enum.map(rows, fn row ->
      entry = %{
        "id" => row.id,
        "status" => row.status,
        "title" => row.title,
        "task" => %{
          "id" => row.conversation_id,
          "group_id" => row.group_id,
          "workspace_id" => row.workspace_id
        },
        "host" => person(named[row.host_user_id]),
        "members" =>
          others
          |> Map.get(row.conversation_id, [])
          |> Enum.map(&member_view(&1, named)),
        # Its invited and active people besides its host.
        "member_count" => others |> Map.get(row.conversation_id, []) |> length(),
        "invited_at" => unix(row.inserted_at)
      }

      case statuses[{row.group_id, row.conversation_id}] do
        task_status when is_binary(task_status) -> Map.put(entry, "task_status", task_status)
        _ -> entry
      end
    end)
  end

  @doc "An invited person joins the Task."
  def accept(user, session, id, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, %TaskCollaborator{} = row} <- get_member_row(user, session, id, opts),
         :ok <- ensure_invite_task_open(row),
         :ok <- ensure_colleague_active(row),
         {:ok, row} <- settle(row, ~w(invited), "active") do
      {:ok, %{"id" => row.id, "status" => row.status}}
    end
  end

  # A Team Workspace's Task is joined only by a colleague whose Team Workspace
  # of the same org is active now: an invite kept from before they left the
  # org gives them nothing.
  defp ensure_colleague_active(%TaskCollaborator{workspace_id: workspace_id, user_id: user_id}) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{kind: "team", org_id: org_id} when is_binary(org_id) ->
        active? =
          Repo.exists?(
            from(w in Workspace,
              where:
                w.owner_user_id == ^user_id and w.kind == "team" and w.org_id == ^org_id and
                  w.status == "active"
            )
          )

        if active?, do: :ok, else: {:error, :forbidden}

      _personal ->
        :ok
    end
  end

  defp ensure_invite_task_open(%TaskCollaborator{status: "invited"} = row) do
    with {:ok, workspace} <- Workspaces.collaboration_host(row.workspace_id),
         scoped = Workspaces.scope_collaboration_group(workspace, row.group_id),
         {:ok, resolved} <- Comma.Salix.Client.impl().resolve_workspace_scope(scoped),
         {:ok, task} <-
           Comma.Salix.Client.impl().get_group_conversation(resolved, row.conversation_id) do
      if task["status"] in @closed_invite_statuses do
        changed(row.user_id)
        {:error, :conflict}
      else
        :ok
      end
    else
      {:error, reason} when reason in [:not_found, :workspace_not_found] ->
        changed(row.user_id)
        {:error, :not_found}

      _ ->
        :ok
    end
  end

  defp ensure_invite_task_open(_row), do: :ok

  @doc "An invited person declines: they never join this Task."
  def decline(user, session, id, opts \\ []),
    do: decide(user, session, id, ~w(invited), "declined", opts)

  @doc "A member leaves the Task: they read and write it no more."
  def leave(user, session, id), do: decide(user, session, id, ~w(active), "left")

  defp decide(user, session, id, from, to, opts \\ []) do
    with :ok <- full_session(session),
         {:ok, %TaskCollaborator{} = row} <- get_member_row(user, session, id, opts),
         {:ok, row} <- settle(row, from, to) do
      {:ok, %{"id" => row.id, "status" => row.status}}
    end
  end

  defp get_member_row(_user, _session, id, _opts) when not is_binary(id) or id == "",
    do: {:error, :not_found}

  defp get_member_row(user, session, id, opts) do
    if Keyword.has_key?(opts, :workspace_id) or Keyword.has_key?(opts, :org_id) do
      with {:ok, domain} <- resolve_list_domain(user, session, opts) do
        if domain == :personal, do: claim(user)

        base =
          from(c in TaskCollaborator,
            join: w in Workspace,
            on: w.id == c.workspace_id and w.status == "active",
            where: c.id == ^id and c.user_id == ^user["id"]
          )

        scoped =
          case domain do
            {:org, org_id} ->
              where(base, [_c, w], w.kind == "team" and w.org_id == ^org_id)

            :personal ->
              where(base, [_c, w], w.kind != "team")
          end

        case Repo.one(scoped) do
          %TaskCollaborator{} = row -> {:ok, row}
          nil -> {:error, :not_found}
        end
      end
    else
      case Repo.get_by(TaskCollaborator, id: id, user_id: user["id"]) do
        %TaskCollaborator{} = row -> {:ok, row}
        nil -> {:error, :not_found}
      end
    end
  end

  @doc """
  The host Workspace of a Task `user` is an active member of, for the
  `/v1/comma/collaborations/...` routes: the only authority a member has. A
  restricted session (a Mini App's, a channel panel's) has none.
  Anything else, the host's other Tasks included, is `:not_found`.
  """
  def authorize_member(user, session, group_id, conversation_id)
      when is_binary(group_id) and is_binary(conversation_id) do
    with :ok <- full_session(session),
         %TaskCollaborator{status: "active", workspace_id: workspace_id} <-
           Repo.get_by(TaskCollaborator,
             group_id: group_id,
             conversation_id: conversation_id,
             user_id: user["id"]
           ),
         {:ok, workspace} <- Workspaces.collaboration_host(workspace_id) do
      {:ok, Workspaces.scope_collaboration_group(workspace, group_id)}
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :not_found}
    end
  end

  def authorize_member(_user, _session, _group_id, _conversation_id), do: {:error, :not_found}

  @doc "Whether a Task together in `status` is closed: cancelled, archived or deleted."
  def closed_status?(status), do: status in @closed_invite_statuses

  @doc """
  The host Workspace of a Task together that `user` may reach the files of:
  its host (who owns the Group) or one of its active members.
  """
  def task_scope(user, session, group_id, conversation_id) do
    case authorize_member(user, session, group_id, conversation_id) do
      {:ok, workspace} ->
        {:ok, workspace}

      _not_member ->
        with :ok <- full_session(session),
             {:ok, workspace} <- Workspaces.authorize_group(user, session, group_id),
             true <- hosted?(workspace["id"], conversation_id) do
          {:ok, workspace}
        else
          _ -> {:error, :not_found}
        end
    end
  end

  @doc """
  Who imports a snapshot (a GitHub repository, a Feishu or Lark document) into
  a Team Workspace's Task together, and with which account: the Task's host or
  one of its active members (`task_scope/4`), and that person's own active
  Team Workspace of the same organization, whose Group's connection is the one
  used. Never the host's or another member's. With `require_open: true` (the
  default, for an import) the Task is still open (`open_task/2`); a removal
  passes `require_open: false`, so the snapshot of a closed Task can still be
  taken back.

  `{:ok, %{workspace: host, importer: own, host?: boolean}}`; `:not_found`
  for anyone who cannot reach the Task, `:forbidden` for a personal
  Workspace's Task or a person with no active Team Workspace in its
  organization, and `{:conflict, "task_closed"}` for a Task that is
  `cancelled`, `archived` or `deleted` when it must be open.
  """
  def team_import_scope(user, session, group_id, conversation_id, opts \\ []) do
    with {:ok, workspace} <- task_scope(user, session, group_id, conversation_id),
         {:ok, org_id} <- team_org(workspace),
         %Workspace{} = own <- own_team_workspace(user["id"], org_id),
         :ok <-
           if(Keyword.get(opts, :require_open, true),
             do: open_task(workspace, conversation_id),
             else: :ok
           ) do
      {:ok,
       %{
         workspace: workspace,
         importer: %{
           "id" => own.id,
           "salix_tenant_id" => own.salix_tenant_id,
           "salix_group_id" => own.salix_group_id
         },
         host?: workspace["owner_user_id"] == user["id"]
       }}
    else
      nil -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  `:ok` while Task `task_id` of Workspace `scope` is not `cancelled`,
  `archived` or `deleted`; `{:error, {:conflict, "task_closed"}}` once it is.
  """
  def open_task(scope, task_id) do
    client = Comma.Salix.Client.impl()

    with {:ok, resolved} <- client.resolve_workspace_scope(scope),
         {:ok, task} <- client.get_group_conversation(resolved, task_id) do
      if closed_status?(task["status"]),
        do: {:error, {:conflict, "task_closed"}},
        else: :ok
    else
      {:error, reason} when reason in [:not_found, :workspace_not_found] -> {:error, :not_found}
      {:error, _reason} = error -> error
      _other -> {:error, :unavailable}
    end
  end

  @doc """
  `:ok` while Task `task_id` of Workspace `scope` exists and is not `deleted`
  (`cancelled`, `archived`, and `completed` remain readable); `{:error, :not_found}`
  when the Task is deleted or missing.
  """
  def readable_task(scope, task_id) do
    client = Comma.Salix.Client.impl()

    with {:ok, resolved} <- client.resolve_workspace_scope(scope),
         {:ok, task} <- client.get_group_conversation(resolved, task_id) do
      if task["status"] == "deleted",
        do: {:error, :not_found},
        else: :ok
    else
      {:error, reason} when reason in [:not_found, :workspace_not_found] -> {:error, :not_found}
      {:error, _reason} = error -> error
      _other -> {:error, :unavailable}
    end
  end

  defp team_org(%{"kind" => "team", "org_id" => org_id}) when is_binary(org_id) and org_id != "",
    do: {:ok, org_id}

  defp team_org(_workspace), do: {:error, :forbidden}

  defp own_team_workspace(user_id, org_id) when is_binary(user_id) do
    Repo.one(
      from(w in Workspace,
        where:
          w.owner_user_id == ^user_id and w.kind == "team" and w.org_id == ^org_id and
            w.status == "active" and not is_nil(w.salix_group_id),
        order_by: [asc: w.inserted_at, asc: w.id],
        limit: 1
      )
    )
  end

  defp own_team_workspace(_user_id, _org_id), do: nil

  defp hosted?(workspace_id, conversation_id),
    do:
      Repo.exists?(
        from(c in TaskCollaborator,
          where: c.workspace_id == ^workspace_id and c.conversation_id == ^conversation_id
        )
      )

  ## Change notices

  @doc "Subscribe to changes of the person's invites and memberships."
  def subscribe(%{"id" => user_id}) when is_binary(user_id),
    do: Phoenix.PubSub.subscribe(pubsub(), topic(user_id))

  def subscribe(_user), do: {:error, :not_found}

  @doc false
  def broadcast_changed(user_id), do: changed(user_id)

  @doc "Notifies invited and active members of `conversation_id` that their collaborations list changed."
  def notify_participants_changed(conversation_id) when is_binary(conversation_id) do
    from(c in TaskCollaborator,
      where:
        c.conversation_id == ^conversation_id and c.status in @seated and
          not is_nil(c.user_id),
      select: c.user_id
    )
    |> Repo.all()
    |> Enum.uniq()
    |> Enum.each(&changed/1)

    :ok
  end

  def notify_participants_changed(_conversation_id), do: :ok

  defp changed(nil), do: :ok

  defp changed(user_id),
    do: Phoenix.PubSub.broadcast(pubsub(), topic(user_id), :collaborations_changed)

  defp broadcast_whiteboard_revoked(%TaskCollaborator{} = row) do
    if SystemsRuntime.Proc.whereis(SalixWeb.PubSub) != nil do
      Phoenix.PubSub.broadcast(
        SalixWeb.PubSub,
        Comma.Whiteboards.revocation_topic(
          row.group_id,
          Comma.Whiteboards.canonical_task_board_id(row.conversation_id)
        ),
        {:collaboration_revoked,
         %{user_id: row.user_id || "guest:" <> row.id, collaborator_id: row.id}}
      )
    end

    :ok
  end

  defp topic(user_id), do: "collaborations:" <> user_id
  defp pubsub, do: SystemsRuntime.get_env(:comma_core, :pubsub_server, CommaWeb.PubSub)

  ## Internal

  # A row moves forward once: two answers race for one change.
  defp settle(%TaskCollaborator{} = row, from, to) do
    now = now()

    case from(c in TaskCollaborator, where: c.id == ^row.id and c.status in ^from, select: c)
         |> Repo.update_all(set: [status: to, decided_at: now, updated_at: now]) do
      {1, [row]} ->
        changed(row.user_id)
        if to in ~w(removed left), do: broadcast_whiteboard_revoked(row)
        announce(row)
        {:ok, row}

      _ ->
        {:error, :conflict}
    end
  end

  # Who left or was taken out is said in the Task, for its people only (no
  # Agent reads a product event). The line is a courtesy: the membership has
  # already changed, so a failure to write it changes nothing.
  defp announce(%TaskCollaborator{user_id: nil}), do: :ok

  defp announce(%TaskCollaborator{status: status} = row) when status in ~w(left removed),
    do: announce(row, status)

  defp announce(_row), do: :ok

  defp announce(row, status) do
    client = Comma.Salix.Client.impl()

    with true <-
           Code.ensure_loaded?(client) and function_exported?(client, :append_product_event, 5),
         {:ok, workspace} <- Workspaces.collaboration_host(row.workspace_id),
         scoped = Map.put(workspace, "default_group_id", row.group_id),
         {:ok, workspace} <- client.resolve_workspace_scope(scoped) do
      client.append_product_event(
        workspace,
        row.conversation_id,
        @member_event,
        %{"member" => %{"user_id" => row.user_id, "status" => status}},
        announce_key(row, status)
      )
    end

    :ok
  end

  # A row with open membership may be invited again, and so join or leave
  # again: each answer is its own line.
  defp announce_key(
         %TaskCollaborator{open_membership: true, decided_at: %DateTime{} = at} = row,
         status
       ),
       do:
         "collaboration:" <>
           row.id <> ":" <> status <> ":" <> Integer.to_string(DateTime.to_unix(at, :microsecond))

  defp announce_key(row, status), do: "collaboration:" <> row.id <> ":" <> status

  defp authorize_host(user, session, workspace_id) do
    with :ok <- full_session(session),
         {:ok, %{"kind" => kind} = workspace} when kind in ["standard", "team"] <-
           Workspaces.authorize(user, session, workspace_id),
         true <- workspace["owner_user_id"] == user["id"] do
      {:ok, workspace}
    else
      {:ok, _guest} -> {:error, :forbidden}
      false -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  defp full_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_session(_session), do: :ok

  # The host's Workspace is a Team Workspace: its Tasks started now take
  # people after they start.
  defp team_host?(%{"kind" => "team", "org_id" => org_id}) when is_binary(org_id), do: true
  defp team_host?(_workspace), do: false

  defp people_ids(people, host_id, limit) when is_list(people) do
    people = Enum.uniq(people)

    cond do
      length(people) > limit ->
        {:error, {:bad_request, "at most #{limit} people"}}

      Enum.any?(people, &(not is_binary(&1) or &1 == "" or &1 == host_id)) ->
        {:error, {:bad_request, "people are other people's user ids"}}

      true ->
        {:ok, people}
    end
  end

  defp people_ids(nil, _host_id, _limit), do: {:ok, []}

  defp people_ids(_people, _host_id, _limit),
    do: {:error, {:bad_request, "people is required"}}

  defp check_recipient_count([], [], _limit),
    do: {:error, {:bad_request, "people is required"}}

  defp check_recipient_count(people, emails, limit) do
    if length(people) + length(emails) > limit,
      do: {:error, {:bad_request, "at most #{limit} people"}},
      else: :ok
  end

  # An address of someone already picked from People is that person's seat.
  defp people_emails([]), do: []

  defp people_emails(people),
    do:
      from(u in Comma.Accounts.User,
        where: u.id in ^people,
        select: fragment("lower(?)", u.email)
      )
      |> Repo.all()

  # Host daily invite limit: at most 20 sends per 24-hour rolling window, of
  # external email invites (initial and resends) and of people invited again.
  # Lock ordering across this module: host quota lock -> conversation lock.
  defp lock_invite_quota!(host_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "comma_collaboration_invite_quota:" <> host_id
    ])
  end

  defp precheck_email_daily_quota(_workspace, _host_id, _salix_request_id, 0), do: :ok

  defp precheck_email_daily_quota(workspace, host_id, salix_request_id, incoming_count)
       when incoming_count > 0 do
    case lookup_existing_collaborative_task(workspace, salix_request_id) do
      {:ok, _task} -> :ok
      _ -> email_daily_quota(host_id, incoming_count)
    end
  end

  defp lookup_existing_collaborative_task(workspace, salix_request_id) do
    client = Comma.Salix.Client.impl()

    if function_exported?(client, :lookup_collaborative_task, 2) do
      client.lookup_collaborative_task(workspace, salix_request_id)
    else
      :not_found
    end
  end

  defp email_daily_quota(_host_id, 0), do: :ok

  defp email_daily_quota(host_id, incoming_count) when incoming_count > 0 do
    current = now()
    cutoff = DateTime.add(current, -@daily_window_seconds, :second)

    {sent_count, oldest} =
      from(s in CollaborationInviteSend,
        where: s.host_user_id == ^host_id and s.inserted_at > ^cutoff,
        select: {count(s.id), min(s.inserted_at)}
      )
      |> Repo.one()

    if sent_count + incoming_count > @max_daily_email_invites do
      retry_after =
        case oldest do
          %DateTime{} ->
            max(
              DateTime.diff(
                DateTime.add(oldest, @daily_window_seconds, :second),
                current,
                :second
              ),
              1
            )

          _ ->
            @daily_window_seconds
        end

      {:error, {:rate_limited, :invite_daily_limit_reached, retry_after}}
    else
      :ok
    end
  end

  # People not yet on Comma, by the address they will sign in with: at most a
  # few, never the host's own.
  @max_emails 5
  @email ~r/^[^@\s]{1,64}@[^@\s]+\.[^@\s]+$/

  defp emails(nil, _host_email), do: {:ok, []}

  defp emails(emails, host_email) when is_list(emails) do
    emails =
      emails
      |> Enum.map(&(is_binary(&1) && &1 |> String.trim() |> String.downcase()))
      |> Enum.uniq()

    cond do
      length(emails) > @max_emails ->
        {:error, {:bad_request, "at most #{@max_emails} emails"}}

      Enum.any?(emails, &(not is_binary(&1) or byte_size(&1) > 254 or not (&1 =~ @email))) ->
        {:error, {:bad_request, "emails are addresses"}}

      is_binary(host_email) and String.downcase(host_email) in emails ->
        {:error, {:bad_request, "emails are other people's addresses"}}

      Enum.any?(emails, &Comma.GuestMode.guest_email?/1) ->
        {:error, {:bad_request, "emails are addresses"}}

      true ->
        {:ok, emails}
    end
  end

  defp emails(_emails, _host_email), do: {:error, {:bad_request, "emails are addresses"}}

  # Everyone named is in the host's People within the same domain:
  # - In a Team Workspace: each person has an active Team Workspace in the same
  #   organization and neither side has blocked the other in that organization.
  # - In a Personal Workspace: they hold an active personal Task Request grant
  #   with the host in either direction (`org_id IS NULL`).
  defp all_contacts(_host_workspace, _host_id, []), do: :ok

  defp all_contacts(%{"kind" => "team", "org_id" => org_id, "id" => host_ws_id}, host_id, people)
       when is_binary(org_id) do
    colleague_workspaces =
      from(w in Workspace,
        where:
          w.kind == "team" and w.org_id == ^org_id and w.owner_user_id in ^people and
            w.status == "active",
        select: {w.id, w.owner_user_id}
      )
      |> Repo.all()

    active_owners = colleague_workspaces |> Enum.map(&elem(&1, 1)) |> MapSet.new()

    if Enum.all?(people, &MapSet.member?(active_owners, &1)) do
      colleague_ws_ids = Enum.map(colleague_workspaces, &elem(&1, 0))

      blocked? =
        Repo.exists?(
          from(g in TaskRequestGrant,
            where:
              g.org_id == ^org_id and g.status == "blocked" and
                ((g.workspace_id == ^host_ws_id and g.grantee_user_id in ^people) or
                   (g.workspace_id in ^colleague_ws_ids and g.grantee_user_id == ^host_id))
          )
        )

      if blocked?,
        do: {:error, {:bad_request, "everyone must be among your People"}},
        else: :ok
    else
      {:error, {:bad_request, "everyone must be among your People"}}
    end
  end

  defp all_contacts(_personal_workspace, host_id, people) do
    owned =
      from(w in Workspace,
        where:
          w.owner_user_id in ^[host_id | people] and w.kind == "standard" and
            w.status != "deleted",
        select: {w.id, w.owner_user_id}
      )
      |> Repo.all()
      |> Map.new()

    linked =
      from(g in TaskRequestGrant,
        where:
          g.status == "active" and is_nil(g.org_id) and g.workspace_id in ^Map.keys(owned) and
            g.grantee_user_id in ^[host_id | people],
        select: {g.workspace_id, g.grantee_user_id}
      )
      |> Repo.all()
      |> Enum.flat_map(fn {workspace_id, grantee} ->
        owner = owned[workspace_id]

        cond do
          owner == host_id -> [grantee]
          grantee == host_id -> [owner]
          true -> []
        end
      end)
      |> MapSet.new()

    if Enum.all?(people, &MapSet.member?(linked, &1)),
      do: :ok,
      else: {:error, {:bad_request, "everyone must be among your People"}}
  end

  defp text(value, bytes, name) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" -> {:error, {:bad_request, "#{name} is required"}}
      byte_size(value) > bytes -> {:error, {:bad_request, "#{name} is too long"}}
      true -> {:ok, value}
    end
  end

  defp text(_value, _bytes, name), do: {:error, {:bad_request, "#{name} is required"}}

  defp request_id(value) when is_binary(value) do
    if Regex.match?(@request_id_pattern, value),
      do: {:ok, value},
      else: {:error, {:bad_request, "invalid client_request_id"}}
  end

  defp request_id(_value), do: {:error, {:bad_request, "client_request_id is required"}}

  # The given title, else the message's first line (falling back to the first
  # attached file name when the message carries only workspace attachments).
  defp title(title, content) do
    raw =
      if is_binary(title) and String.trim(title) != "" do
        title
      else
        first_line = content |> String.split("\n", parts: 2) |> hd() |> String.trim()

        if first_line in ["Attached files in your workspace:", "I've attached some files:"] do
          case Regex.run(
                 ~r/^- (.+?) \(workspace file: \/(?:uploads|task)\/[^)\n]+\)$/m,
                 content
               ) do
            [_whole, name] -> name
            nil -> first_line
          end
        else
          first_line
        end
      end

    raw
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.trim()
    |> truncate(@title_bytes)
  end

  defp truncate(value, bytes) when byte_size(value) <= bytes, do: value

  defp truncate(value, bytes),
    do: value |> String.slice(0, div(bytes, 4)) |> String.trim()

  # Members may not know each other: another member's name and avatar, never
  # their email. An unclaimed external guest exposes only their optional guest
  # display name, never their email.
  defp member_view(%TaskCollaborator{user_id: nil} = row, _users),
    do: %{
      "person" => nil,
      "guest_name" => nonblank(row.guest_name),
      "is_guest" => true,
      "status" => row.status
    }

  defp member_view(%TaskCollaborator{} = row, users),
    do: %{"person" => public_person(users[row.user_id]), "status" => row.status}

  # The host's own view also names a seat no account has taken yet, by the
  # address the host typed, plus its id and invite expiry for manual resend.
  defp host_member_view(%TaskCollaborator{user_id: nil} = row, _users),
    do: %{
      "id" => row.id,
      "person" => nil,
      "invited_email" => row.invited_email,
      "guest_name" => nonblank(row.guest_name),
      "invite_expires_at" => iso8601(row.invite_expires_at),
      "is_guest" => true,
      "status" => row.status
    }

  defp host_member_view(row, users), do: member_view(row, users)

  defp public_person(nil), do: nil

  defp public_person(user),
    do: %{"id" => user.id, "name" => user.name, "avatar_id" => user.avatar_id}

  defp users(ids) do
    ids = ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if ids == [],
      do: %{},
      else:
        from(u in Comma.Accounts.User, where: u.id in ^ids)
        |> Repo.all()
        |> Map.new(&{&1.id, &1})
  end

  defp person(nil), do: nil

  defp person(user),
    do: %{
      "id" => user.id,
      "name" => user.name,
      "email" => user.email,
      "avatar_id" => user.avatar_id
    }

  defp new_id(prefix),
    do: prefix <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

  defp new_invite_token,
    do: Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

  defp nonblank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp nonblank(_), do: nil

  defp iso8601(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp iso8601(_), do: nil

  defp now, do: SystemsClock.utc_now()
  defp unix(%DateTime{} = value), do: DateTime.to_unix(value)
  defp unix(_value), do: nil
end
