defmodule Comma.ProviderUserLinks do
  @moduledoc """
  Which Comma account a chat app's user is: a Slack user of one connect (or a
  user of another provider's connect), linked to one Comma User.

  A Router serving that chat user asks for a link when it needs their account
  (`start/6`, from the user's server-sealed principal, never from the model).
  The link token goes to the chat user alone, privately, never to the model
  and never into the chat it was asked in; once sent, the link says how
  (`delivered/2`: `delivery_mode` and `delivered_at`). Whoever opens it signed
  in to Comma and confirms becomes the linked account (`accept/4`) once the
  caller's identity check passes, replacing any earlier link of that chat
  user; the link is then `confirmed_privately_at`.

  Such a link waits as `pending_private` for an hour. A `pending` link (made
  before links were sent privately) is never accepted, and a release from
  before reads only `pending`, so it neither gives out nor accepts a private
  link while releases are mixed.

  An active link without `confirmed_privately_at` (from before) still names
  the person's account in their own Comma (`resolve/2`), but Comma for Teams
  does not take it as their identity until they confirm a private link
  (`lookup/2`). The person sees and removes their links in Settings. Account
  deletion removes them. See `docs/architecture/DOMAIN_CONCEPTS.md` (Task
  Request).
  """

  import Ecto.Query

  alias Comma.Data.ProviderUserLink
  alias Comma.Repo

  @link_ttl_seconds 3600
  @token_bytes 32
  @token_pattern ~r/\A[A-Za-z0-9_-]{43}\z/
  @list_limit 50
  @delivery_modes ~w(direct_message ephemeral verified_direct_chat)
  @pending "pending_private"

  @doc "The Comma User a chat user is linked to, or `:none`."
  def resolve(connect_id, subject_id) when is_binary(connect_id) and is_binary(subject_id) do
    case Repo.one(
           from(l in ProviderUserLink,
             where:
               l.connect_id == ^connect_id and l.subject_id == ^subject_id and
                 l.status == "active",
             select: l.user_id
           )
         ) do
      user_id when is_binary(user_id) -> {:ok, user_id}
      nil -> :none
    end
  end

  @doc """
  The chat user's active link: its Comma User and whether it was confirmed
  through a privately sent link (`"confirmed"`), or `:none`.
  """
  def lookup(connect_id, subject_id) when is_binary(connect_id) and is_binary(subject_id) do
    case Repo.one(
           from(l in ProviderUserLink,
             where:
               l.connect_id == ^connect_id and l.subject_id == ^subject_id and
                 l.status == "active",
             select: {l.id, l.user_id, l.confirmed_privately_at}
           )
         ) do
      {id, user_id, confirmed_at} when is_binary(user_id) ->
        {:ok, %{"id" => id, "user_id" => user_id, "confirmed" => not is_nil(confirmed_at)}}

      nil ->
        :none
    end
  end

  @doc """
  A pending private link for a chat user (`token`, `id`, `expires_at` in
  Unix seconds, and `new`: whether it was made now). The caller sends the
  token to the chat user privately and records it (`delivered/2`), or
  `discard/1`s a link it could not send. A pending link still valid that was
  sent already for the same Group is given again (`new: false`). `about`:
  what the chat app says of them, `"email"`, `"workspace"` (its workspace's
  or tenant's name, else the organization's) and `"bot"` (the connect's),
  shown with the link.

  `opts`: `group_id`, the Group whose connect the chat user wrote through
  (required), and `subject_type`, the kind of chat user id the server sealed
  (Feishu and Lark `open_id`, `union_id` or `user_id`).
  """
  def start(provider, connect_id, subject_id, subject_name, about, opts)
      when is_binary(provider) and is_binary(connect_id) and is_binary(subject_id) and
             is_map(about) and is_list(opts) do
    group_id = opts[:group_id]

    if is_binary(group_id) and group_id != "" do
      start_pending(provider, connect_id, subject_id, subject_name, about, group_id, opts)
    else
      {:error, :invalid_link_delivery}
    end
  end

  defp start_pending(provider, connect_id, subject_id, subject_name, about, group_id, opts) do
    now = now()
    subject_type = short(opts[:subject_type])

    # Given again only to the same chat user, of the same kind of id.
    same_type =
      if is_nil(subject_type),
        do: dynamic([l], is_nil(l.subject_type)),
        else: dynamic([l], l.subject_type == ^subject_type)

    sent =
      Repo.one(
        from(l in ProviderUserLink,
          where:
            l.connect_id == ^connect_id and l.subject_id == ^subject_id and
              l.status == @pending and l.link_expires_at > ^now and not is_nil(l.link_token) and
              not is_nil(l.delivered_at) and l.subject_group_id == ^group_id,
          where: ^same_type,
          order_by: [desc: l.inserted_at],
          limit: 1
        )
      )

    case sent do
      %ProviderUserLink{} = link ->
        {:ok, Map.put(pending_view(link), "new", false)}

      nil ->
        %ProviderUserLink{
          id: new_id(),
          provider: provider,
          connect_id: connect_id,
          subject_id: subject_id,
          subject_type: subject_type,
          subject_name: short(subject_name),
          subject_email: short(about["email"]),
          subject_workspace: short(about["workspace"]),
          subject_bot: short(about["bot"]),
          subject_group_id: group_id,
          status: @pending,
          link_token: new_token(),
          link_expires_at: DateTime.add(now, @link_ttl_seconds, :second)
        }
        |> Repo.insert()
        |> case do
          {:ok, link} -> {:ok, Map.put(pending_view(link), "new", true)}
          {:error, _changeset} -> {:error, :provider_links_unavailable}
        end
    end
  end

  @doc "Records that a pending link's token reached the chat user privately, and how."
  def delivered(link_id, mode) when is_binary(link_id) and mode in @delivery_modes do
    now = now()

    from(l in ProviderUserLink,
      where: l.id == ^link_id and l.status == @pending and not is_nil(l.link_token)
    )
    |> Repo.update_all(set: [delivery_mode: mode, delivered_at: now, updated_at: now])
    |> case do
      {1, _} -> :ok
      {0, _} -> {:error, :not_found}
    end
  end

  def delivered(_link_id, _mode), do: {:error, :invalid_link_delivery}

  @doc "Ends a pending link whose token could not be sent: it opens nothing after."
  def discard(link_id) when is_binary(link_id) do
    from(l in ProviderUserLink, where: l.id == ^link_id and l.status == @pending)
    |> Repo.update_all(set: [link_token: nil, updated_at: now()])

    :ok
  end

  @doc "Whether the chat user's active link does not say yet which account it is (its name, email, workspace or bot)."
  def unknown_account?(connect_id, subject_id)
      when is_binary(connect_id) and is_binary(subject_id) do
    Repo.exists?(
      from(l in ProviderUserLink,
        where:
          l.connect_id == ^connect_id and l.subject_id == ^subject_id and l.status == "active" and
            (is_nil(l.subject_name) or is_nil(l.subject_email) or
               is_nil(l.subject_workspace) or is_nil(l.subject_bot))
      )
    )
  end

  @doc "Fills in what the chat user's active link does not say yet of its account (`about` as in `start/5`)."
  def remember(connect_id, subject_id, about) when is_map(about) do
    [
      subject_name: "name",
      subject_email: "email",
      subject_workspace: "workspace",
      subject_bot: "bot"
    ]
    |> Enum.each(fn {field, key} ->
      case short(about[key]) do
        nil ->
          :ok

        value ->
          from(l in ProviderUserLink,
            where:
              l.connect_id == ^connect_id and l.subject_id == ^subject_id and
                l.status == "active" and is_nil(field(l, ^field))
          )
          |> Repo.update_all(set: [{field, value}, updated_at: now()])
      end
    end)

    :ok
  end

  @doc """
  Records an Agent tool call that waits for a pending link (its capability
  request: `tenant_id`, `group_id`, `request_id`); linking ends every wait.
  The same chat user can wait in several conversations at once, all on the
  one link.
  """
  def await(link_id, waiting) when is_binary(link_id) and is_map(waiting) do
    from(l in ProviderUserLink, where: l.id == ^link_id and l.status == @pending)
    |> Repo.update_all(push: [waiting_requests: waiting], set: [updated_at: now()])
    |> case do
      {1, _} ->
        :ok

      # Linked between the call finding no link and recording its wait: the
      # wait is over already.
      {0, _} ->
        case Repo.get(ProviderUserLink, link_id) do
          %ProviderUserLink{status: "active"} -> end_wait(waiting)
          _expired_or_gone -> :ok
        end
    end
  end

  @doc "What a link would make, for the person about to confirm it."
  def preview(_user, session, token) do
    with :ok <- full_session(session),
         {:ok, link} <- open_link(token) do
      {:ok,
       %{
         "provider" => link.provider,
         "name" => link.subject_name,
         "email" => link.subject_email,
         "workspace" => link.subject_workspace,
         "bot" => link.subject_bot
       }}
    end
  end

  @doc """
  Links the chat user of a pending link to the signed-in User, confirmed
  privately. `verify` gets the link's facts (`facts/1`) and the User's id
  first and answers `:ok`, `{:ok, checked}`, or an error, which refuses the
  link (an identity check of Comma for Teams). An earlier link of that chat
  user ends.

  `{:ok, view, facts}`, where `facts` also has `"checked"` (what `verify`
  answered) and `"replaced_user_id"` (the other account an earlier link of
  the chat user named, now ended, or `nil`). The link turns active only if
  it is still the same unexpired, privately sent link when the confirmation
  commits: one discarded or expired while `verify` ran changes nothing.
  """
  def accept(user, session, token, verify) when is_function(verify, 2) do
    with :ok <- full_session(session),
         {:ok, link} <- open_link(token),
         {:ok, checked} <- checked(verify.(facts(link), user["id"])) do
      Repo.transaction(fn ->
        # The link's row first: a sending or discarding of it in flight
        # settles before this reads the time below.
        from(l in ProviderUserLink, where: l.id == ^link.id, lock: "FOR UPDATE")
        |> Repo.one()

        replaced =
          from(l in ProviderUserLink,
            where:
              l.connect_id == ^link.connect_id and l.subject_id == ^link.subject_id and
                l.id != ^link.id and l.status == "active" and l.user_id != ^user["id"],
            select: l.user_id,
            limit: 1
          )
          |> Repo.one()

        from(l in ProviderUserLink,
          where:
            l.connect_id == ^link.connect_id and l.subject_id == ^link.subject_id and
              l.id != ^link.id
        )
        |> Repo.delete_all()

        # What waits is read as the link turns active (RETURNING gives the
        # row as updated, so the waits stay on it): a wait recorded up to
        # that moment is ended too, and none can be recorded after it.
        # The same token, still sent privately and unexpired, as this
        # transaction commits: the time is read after any wait for a lock.
        now = now()

        from(l in ProviderUserLink,
          where:
            l.id == ^link.id and l.status == @pending and l.link_token == ^token and
              l.delivery_mode in @delivery_modes and not is_nil(l.delivered_at) and
              l.link_expires_at > ^now,
          select: l.waiting_requests
        )
        |> Repo.update_all(
          set: [
            status: "active",
            user_id: user["id"],
            link_token: nil,
            linked_at: now,
            confirmed_privately_at: now,
            updated_at: now
          ]
        )
        |> case do
          {1, [waiting]} -> {waiting, replaced}
          {0, _} -> Repo.rollback(:not_found)
        end
      end)
      |> case do
        {:ok, {waiting, replaced}} ->
          Enum.each(waiting, &end_wait/1)

          {:ok, view(Repo.get!(ProviderUserLink, link.id)),
           Map.merge(facts(link), %{"checked" => checked, "replaced_user_id" => replaced})}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp checked(:ok), do: {:ok, nil}
  defp checked({:ok, checked}), do: {:ok, checked}
  defp checked({:error, _reason} = error), do: error

  # Each Agent that waited for the link goes on with the person's request.
  defp end_wait(%{"tenant_id" => tenant, "group_id" => group, "request_id" => request})
       when is_binary(tenant) and is_binary(group) and is_binary(request) do
    case SalixAgent.CapabilityRequests.complete_account_link(group, request, tenant) do
      {:ok, _completed} -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp end_wait(_waiting), do: :ok

  defp pending_view(%ProviderUserLink{} = link),
    do: %{"id" => link.id, "token" => link.link_token, "expires_at" => unix(link.link_expires_at)}

  @doc "What a link says of the chat user it is for, for the caller's checks."
  def facts(%ProviderUserLink{} = link),
    do: %{
      "id" => link.id,
      "provider" => link.provider,
      "connect_id" => link.connect_id,
      "subject_id" => link.subject_id,
      "subject_type" => link.subject_type,
      "group_id" => link.subject_group_id,
      "delivery_mode" => link.delivery_mode
    }

  @doc "The signed-in User's chat accounts."
  def list(user, session) do
    with :ok <- full_session(session) do
      {:ok,
       from(l in ProviderUserLink,
         where: l.user_id == ^user["id"] and l.status == "active",
         order_by: [desc: l.linked_at, desc: l.id],
         limit: @list_limit
       )
       |> Repo.all()
       |> Enum.map(&view/1)}
    end
  end

  @doc "Removes one of the signed-in User's links."
  def remove(user, session, link_id) do
    with :ok <- full_session(session) do
      case from(l in ProviderUserLink,
             where: l.id == ^to_string(link_id) and l.user_id == ^user["id"]
           )
           |> Repo.delete_all() do
        {1, _} -> :ok
        {0, _} -> {:error, :not_found}
      end
    end
  end

  @doc "Whether a string has the shape of a link token. Grants nothing."
  def valid_token?(token) when is_binary(token), do: Regex.match?(@token_pattern, token)
  def valid_token?(_token), do: false

  defp open_link(token) do
    now = now()

    # Only a link sent privately opens: a `pending` one (from before) may
    # have been posted where anyone could open it.
    with true <- valid_token?(token),
         %ProviderUserLink{status: @pending, delivery_mode: mode, delivered_at: %DateTime{}} =
           link
         when mode in @delivery_modes <- Repo.get_by(ProviderUserLink, link_token: token),
         :gt <- DateTime.compare(link.link_expires_at, now) do
      {:ok, link}
    else
      _ -> {:error, :not_found}
    end
  end

  defp view(%ProviderUserLink{} = link),
    do: %{
      "id" => link.id,
      "provider" => link.provider,
      "name" => link.subject_name,
      "email" => link.subject_email,
      "workspace" => link.subject_workspace,
      "bot" => link.subject_bot,
      "linked_at" => unix(link.linked_at)
    }

  defp full_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp full_session(_session), do: :ok

  defp short(name) when is_binary(name) and name != "", do: String.slice(name, 0, 200)
  defp short(_name), do: nil

  defp new_id,
    do: "pul_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

  defp new_token,
    do: @token_bytes |> SystemsRuntime.Proc.random_bytes() |> Base.url_encode64(padding: false)

  defp now, do: SystemsClock.utc_now()

  defp unix(%DateTime{} = value), do: DateTime.to_unix(value)
  defp unix(_value), do: nil
end
