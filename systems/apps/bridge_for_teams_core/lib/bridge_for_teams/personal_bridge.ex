defmodule BridgeForTeams.PersonalBridge do
  @moduledoc """
  A member's personal Comma account and the organization's task handoff
  switches: the link itself, its revocation, and live reads for the paths that
  move work between an organization and its members' personal Comma.

  ## The personal link

  `org_memberships.personal_comma_user_id` names the member's own personal
  Comma account. It is independent of the member's Team binding and may be
  another account of the same person; one Comma account never belongs to two
  members of one organization (`BridgeForTeams.OrgCommaAccounts`, which every
  link write runs under the organization row lock).

  A link is made only by a person signed in on both sides, in three steps:

    1. Comma (a full, registered session) asks for a link request with a PKCE
       `code_challenge` (`start_personal_link/1`) and sends the person to the
       dashboard with the sealed `request`.
    2. The dashboard (a member's session) shows the Comma account and the
       person approves one organization (`approve_personal_link/4`); the
       sealed `grant` names that membership and its current
       `personal_link_version`.
    3. Comma, with the same Comma account and the `code_verifier`, completes
       it (`complete_personal_link/1`).

  Threat: a grant or request that is forged, replayed, used by another Comma
  account or completed by another client would tie a Comma account to a
  member who did not approve it, and company work would reach that account.
  The authority is this BridgeForTeams: it seals both values with the
  dashboard `secret_key_base` (`:personal_link_secret`,
  `Plug.Crypto.encrypt/4`, ten minutes by `SystemsClock`) and is
  the only verifier. The grant fixes the Comma account (another one is
  `:forbidden`), the client that started (`code_verifier` against the
  challenge) and the membership's `(id, personal_link_version)`: completion
  advances the version, so the same grant is then `:stale_grant`, as is a
  grant of a member who left and came back (a new membership `id`). Every
  refusal links nothing. No chat link (`Comma.ProviderUserLinks`) and no
  matching email makes a personal link.

  Completion reads everything again under the organization row lock: the
  grant's expiry, the organization (`active`), the membership and the member's
  user (`active`).

  ## Rollout

  A BridgeForTeams from before writes Team bindings without the organization
  lock and without reading personal links, so while releases are mixed the
  making of links stays off: `:bridge_for_teams_core,
  :personal_link_writes_enabled` (config `bridge_for_teams.personal_link_writes_enabled`,
  off in prod unless set) gates steps 1-3 (`{:error, :personal_link_disabled}`).
  Turn it on once every BridgeForTeams node runs this release. Unlinking and
  erasure always run.

  Turning the switch off does not make a rollback safe: a release from before
  would bind an account that is already another member's personal link. Roll
  back past this release only after the switch is off, requests in flight have
  drained and `rollback_check/0` answers `:ok` (no personal link left). While
  personal links must be kept, this release is the rollback floor: turn the
  switch off and keep the code.

  Each change advances `personal_link_version`: a link, an unlink by the
  person on either side (`unlink_personal_link/1`,
  `unlink_member_personal_link/3`) and erasure with the Comma account
  (`erase_personal_links/1`). Removing the member deletes the row. A Team
  Workspace that stops does not touch the personal link.

  ## Live reads

  `resolve_personal_sender/1`, `personal_member_context/2`,
  `verify_personal_recipient/1`, `list_org_personal_link_members/2`, `personal_project_role/3`,
  `personal_conversation_audience/2`, `list_personal_links/1` and
  `list_personal_dispatch_targets/1` read the
  switches, the membership, the Team binding, the project role and the
  conversation audience at the time of the call. Nothing is cached.
  """

  import Ecto.Query

  alias BridgeForTeams.{
    Memberships,
    Observability,
    OrgCommaAccounts,
    Repo,
    TeamWorkspaceBridge
  }

  alias BridgeForTeams.Schema.{
    OrgMemberCommaBinding,
    OrgMembership,
    Organization,
    Project,
    ProjectMembership,
    User
  }

  @request_salt "bft/personal-link/request/v1"
  @grant_salt "bft/personal-link/grant/v1"
  @max_age_s 600
  # A member belongs to few organizations, and Comma lists one page.
  @max_orgs 50
  @max_swarms 200
  # A page of an organization's members with a personal link.
  @link_page 200

  @type link :: %{
          org_id: Ecto.UUID.t(),
          org_name: String.t(),
          org_slug: String.t(),
          bft_user_id: Ecto.UUID.t(),
          membership_id: Ecto.UUID.t(),
          personal_link_version: pos_integer(),
          linked_at: DateTime.t() | nil
        }

  # ---- Making the link ----

  @doc """
  Step 1, from Comma: a sealed link request for `comma_user_id` and its email
  (shown to the person when they approve), bound to a PKCE S256
  `code_challenge`.
  """
  @spec start_personal_link(map()) ::
          {:ok, %{request: String.t(), expires_in: pos_integer()}}
          | {:error, :invalid_params | :personal_link_disabled | :unavailable}
  def start_personal_link(%{
        comma_user_id: comma_user_id,
        comma_email: comma_email,
        code_challenge: challenge
      })
      when is_binary(comma_user_id) and comma_user_id != "" and is_binary(comma_email) and
             comma_email != "" and is_binary(challenge) do
    with :ok <- writes_enabled(),
         true <- pkce_value?(challenge, 43) || {:error, :invalid_params} do
      with {:ok, request} <-
             seal(@request_salt, %{"c" => comma_user_id, "e" => comma_email, "ch" => challenge}) do
        {:ok, %{request: request, expires_in: @max_age_s}}
      end
    end
  end

  def start_personal_link(_params), do: {:error, :invalid_params}

  @doc """
  For the dashboard: the Comma account a link request names and the signed-in
  user's organizations, each with whether this account is already its link.
  """
  @spec describe_personal_link_request(User.t(), term()) ::
          {:ok, %{comma_email: String.t(), orgs: [map()]}}
          | {:error, :invalid_request | :expired_request | :unavailable}
  def describe_personal_link_request(%User{} = user, request) do
    with {:ok, %{"c" => comma_user_id, "e" => email}} <- unseal(@request_salt, request, :request) do
      orgs =
        from(m in OrgMembership,
          join: o in Organization,
          on: o.id == m.org_id,
          join: u in User,
          on: u.id == m.user_id,
          where: m.user_id == ^user.id and o.status == "active" and u.status == "active",
          order_by: [asc: o.name, asc: o.id],
          limit: @max_orgs,
          select: {o, m}
        )
        |> Repo.all()
        |> Enum.map(fn {org, membership} ->
          %{
            org_id: org.id,
            org_name: org.name,
            org_slug: org.slug,
            linked: not is_nil(membership.personal_comma_user_id),
            linked_to_this_account: membership.personal_comma_user_id == comma_user_id
          }
        end)

      {:ok, %{comma_email: email, orgs: orgs}}
    end
  end

  @doc """
  Step 2, from the dashboard: the signed-in member approves the request for
  `org`. The sealed grant names their membership at its current
  `personal_link_version`. Audited.
  """
  @spec approve_personal_link(Organization.t(), User.t(), term(), keyword()) ::
          {:ok, %{grant: String.t(), expires_in: pos_integer()}}
          | {:error,
             :invalid_request
             | :expired_request
             | :not_member
             | :comma_account_in_use
             | :personal_link_disabled
             | :unavailable}
  def approve_personal_link(%Organization{} = org, %User{} = user, request, opts \\ []) do
    with :ok <- writes_enabled(),
         {:ok, %{"c" => comma_user_id, "ch" => challenge}} <-
           unseal(@request_salt, request, :request),
         {:ok, membership} <- active_membership(org.id, user.id),
         # A hint for the person now; completion decides under the org lock.
         :ok <- available(org.id, user.id, comma_user_id),
         {:ok, grant} <-
           seal(@grant_salt, %{
             "c" => comma_user_id,
             "ch" => challenge,
             "o" => org.id,
             "u" => user.id,
             "m" => membership.id,
             "v" => membership.personal_link_version
           }) do
      audit(org.id, user.id, "org_member.personal_link.approved", "ok", opts, %{
        "membership_id" => membership.id,
        "personal_link_version" => membership.personal_link_version
      })

      {:ok, %{grant: grant, expires_in: @max_age_s}}
    end
  end

  @doc """
  Step 3, from Comma: the Comma account the grant names (`comma_user_id`, from
  the Comma session) completes the link with the `code_verifier` of step 1.
  Under the organization row lock the membership must still be the approved
  one at the approved version. Audited.
  """
  @spec complete_personal_link(map()) ::
          {:ok, link()}
          | {:error,
             :invalid_params
             | :invalid_grant
             | :expired_grant
             | :forbidden
             | :invalid_verifier
             | :stale_grant
             | :not_member
             | :comma_account_in_use
             | :personal_link_disabled
             | :unavailable}
  def complete_personal_link(%{
        comma_user_id: comma_user_id,
        grant: grant,
        code_verifier: verifier
      })
      when is_binary(comma_user_id) and comma_user_id != "" and is_binary(verifier) do
    with :ok <- writes_enabled(),
         {:ok, %{"c" => granted, "ch" => challenge, "o" => org_id, "u" => user_id} = sealed} <-
           unseal(@grant_salt, grant, :grant),
         true <- Plug.Crypto.secure_compare(granted, comma_user_id) || {:error, :forbidden},
         true <- pkce_match?(verifier, challenge) || {:error, :invalid_verifier} do
      now = SystemsClock.utc_now()

      Repo.transaction(fn ->
        # Under the org lock, everything is read again: the wait for it may
        # have outlasted the grant, the organization or the member.
        with :ok <- OrgCommaAccounts.claim(org_id, user_id, comma_user_id),
             :ok <- unexpired(sealed),
             {:ok, _membership} <- active_membership(org_id, user_id),
             %OrgMembership{} = membership <- lock_membership(sealed["m"]),
             true <-
               (membership.org_id == org_id and membership.user_id == user_id and
                  membership.personal_link_version == sealed["v"]) || {:error, :stale_grant},
             {:ok, linked} <-
               membership
               |> OrgMembership.personal_link_changeset(comma_user_id, now)
               |> Repo.update(),
             {:ok, _audit} <-
               audit(org_id, user_id, "org_member.personal_link.linked", "ok", [], %{
                 "membership_id" => linked.id,
                 "personal_link_version" => linked.personal_link_version,
                 "replaced" => not is_nil(membership.personal_comma_user_id)
               }) do
          link_dto(Repo.get!(Organization, org_id), linked)
        else
          nil -> Repo.rollback(:stale_grant)
          {:error, %Ecto.Changeset{}} -> Repo.rollback(:comma_account_in_use)
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  def complete_personal_link(_params), do: {:error, :invalid_params}

  # ---- Ending the link ----

  @doc """
  From Comma: the Comma account ends its personal link to the organization
  `org_id`. `{:error, :not_found}` when it has none there. Audited.
  """
  @spec unlink_personal_link(map()) :: {:ok, link()} | {:error, :not_found | :invalid_params}
  def unlink_personal_link(%{comma_user_id: comma_user_id, org_id: org_id})
      when is_binary(comma_user_id) and comma_user_id != "" and is_binary(org_id) do
    with {:ok, org_id} <- cast_uuid(org_id) do
      locked_unlink(org_id, "comma", [], fn ->
        from(m in OrgMembership,
          where: m.org_id == ^org_id and m.personal_comma_user_id == ^comma_user_id,
          lock: "FOR UPDATE"
        )
        |> Repo.one()
      end)
    end
  end

  def unlink_personal_link(_params), do: {:error, :invalid_params}

  @doc """
  From the dashboard: the signed-in member ends their own personal link in
  `org`. `{:error, :not_found}` when they have none. Audited.
  """
  @spec unlink_member_personal_link(Organization.t(), User.t(), keyword()) ::
          {:ok, link()} | {:error, :not_found}
  def unlink_member_personal_link(%Organization{} = org, %User{} = user, opts \\ []) do
    locked_unlink(org.id, "dashboard", opts, fn ->
      from(m in OrgMembership,
        where:
          m.org_id == ^org.id and m.user_id == ^user.id and not is_nil(m.personal_comma_user_id),
        lock: "FOR UPDATE"
      )
      |> Repo.one()
    end)
  end

  defp locked_unlink(org_id, source, opts, find) do
    now = SystemsClock.utc_now()

    Repo.transaction(fn ->
      with :ok <- OrgCommaAccounts.lock_org(org_id),
           %OrgMembership{} = membership <- find.(),
           {:ok, unlinked} <-
             membership |> OrgMembership.personal_link_changeset(nil, now) |> Repo.update(),
           {:ok, _audit} <-
             audit(org_id, membership.user_id, "org_member.personal_link.unlinked", "ok", opts, %{
               "membership_id" => unlinked.id,
               "personal_link_version" => unlinked.personal_link_version,
               "source" => source
             }) do
        link_dto(Repo.get!(Organization, org_id), unlinked)
      else
        nil -> Repo.rollback(:not_found)
        {:error, :org_not_found} -> Repo.rollback(:not_found)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc """
  The Comma account was deleted: end its personal link in every
  organization, whether or not it had a Team Workspace. Idempotent: an
  account with no link left answers `{:ok, %{cleared: 0}}`.
  """
  @spec erase_personal_links(String.t()) ::
          {:ok, %{cleared: non_neg_integer()}} | {:error, term()}
  def erase_personal_links(comma_user_id) when is_binary(comma_user_id) and comma_user_id != "" do
    org_ids =
      from(m in OrgMembership,
        where: m.personal_comma_user_id == ^comma_user_id,
        select: m.org_id,
        order_by: m.org_id
      )
      |> Repo.all()
      |> Enum.uniq()

    # One transaction per organization: each takes only its own org lock.
    Enum.reduce_while(org_ids, {:ok, %{cleared: 0}}, fn org_id, {:ok, %{cleared: n}} ->
      case locked_unlink(org_id, "account_deleted", [actor_user_id: nil], fn ->
             from(m in OrgMembership,
               where: m.org_id == ^org_id and m.personal_comma_user_id == ^comma_user_id,
               lock: "FOR UPDATE"
             )
             |> Repo.one()
           end) do
        {:ok, _link} -> {:cont, {:ok, %{cleared: n + 1}}}
        {:error, :not_found} -> {:cont, {:ok, %{cleared: n}}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def erase_personal_links(_comma_user_id), do: {:error, :invalid_params}

  @doc """
  Whether rolling back to a release before personal links is safe: `:ok` only
  while making links is off and no membership has a personal link left;
  else `{:error, :personal_link_writes_enabled}` or
  `{:error, {:existing_personal_links, count}}`.
  """
  @spec rollback_check() ::
          :ok
          | {:error, :personal_link_writes_enabled}
          | {:error, {:existing_personal_links, pos_integer()}}
  def rollback_check do
    with {:error, :personal_link_disabled} <- writes_enabled() do
      case Repo.one(
             from(m in OrgMembership,
               where: not is_nil(m.personal_comma_user_id),
               select: count()
             )
           ) do
        0 -> :ok
        count -> {:error, {:existing_personal_links, count}}
      end
    else
      :ok -> {:error, :personal_link_writes_enabled}
    end
  end

  # ---- Organization switches ----

  @doc "The organization's task handoff switches (both `false` unless turned on)."
  @spec handoff_policy(Organization.t()) :: %{
          allow_cft_to_personal: boolean(),
          allow_personal_to_cft: boolean()
        }
  def handoff_policy(%Organization{} = org) do
    %{
      allow_cft_to_personal: org.allow_cft_to_personal == true,
      allow_personal_to_cft: org.allow_personal_to_cft == true
    }
  end

  @doc """
  Set the switches (`allow_cft_to_personal`, `allow_personal_to_cft`; an
  absent one keeps its value) as `opts[:actor_user_id]`. Under the
  organization row lock the actor must be an active user who is an owner or
  admin of the active organization, else `{:error, :forbidden}` and nothing
  changes: a demotion or removal that took the lock first wins. Audited with
  the values before and after.
  """
  @spec set_handoff_policy(Organization.t(), map(), keyword()) ::
          {:ok, %{allow_cft_to_personal: boolean(), allow_personal_to_cft: boolean()}}
          | {:error, :invalid_policy | :forbidden | :org_not_found | term()}
  def set_handoff_policy(%Organization{} = org, attrs, opts) when is_map(attrs) do
    actor_user_id = Keyword.get(opts, :actor_user_id)

    Repo.transaction(fn ->
      with :ok <- OrgCommaAccounts.lock_org(org.id),
           :ok <- policy_admin(org.id, actor_user_id),
           %Organization{} = current <- Repo.get(Organization, org.id),
           before = handoff_policy(current),
           {:ok, changes} <- policy_changes(attrs, before),
           {:ok, updated} <-
             current |> Organization.handoff_policy_changeset(changes) |> Repo.update(),
           after_policy = handoff_policy(updated),
           {:ok, _audit} <-
             audit(
               org.id,
               actor_user_id,
               "org.task_handoff.updated",
               "ok",
               opts,
               %{
                 "before" => Map.new(before, fn {k, v} -> {Atom.to_string(k), v} end),
                 "after" => Map.new(after_policy, fn {k, v} -> {Atom.to_string(k), v} end)
               },
               {"organization", org.id, org.name}
             ) do
        after_policy
      else
        nil -> Repo.rollback(:org_not_found)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp policy_admin(org_id, actor_user_id) do
    case active_membership(org_id, actor_user_id) do
      {:ok, %OrgMembership{role: role}} when role in ["owner", "admin"] -> :ok
      _ -> {:error, :forbidden}
    end
  end

  defp policy_changes(attrs, before) do
    Enum.reduce_while(
      [:allow_cft_to_personal, :allow_personal_to_cft],
      {:ok, %{}},
      fn key, {:ok, acc} ->
        case fetch_param(attrs, key) do
          :error -> {:cont, {:ok, Map.put(acc, key, Map.fetch!(before, key))}}
          {:ok, value} when is_boolean(value) -> {:cont, {:ok, Map.put(acc, key, value)}}
          {:ok, _other} -> {:halt, {:error, :invalid_policy}}
        end
      end
    )
  end

  # ---- Live reads for the handoff paths ----

  @doc """
  The member `bft_user_id` of `org_id` now: the switches, the role, the
  membership with its personal link, and the active Team binding (or `nil`).
  """
  @spec personal_member_context(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, map()} | {:error, :not_member | :invalid_params}
  def personal_member_context(org_id, bft_user_id) do
    with {:ok, org_id} <- cast_uuid(org_id),
         {:ok, bft_user_id} <- cast_uuid(bft_user_id),
         {%Organization{} = org, %OrgMembership{} = m} <-
           from(m in OrgMembership,
             join: o in Organization,
             on: o.id == m.org_id,
             join: u in User,
             on: u.id == m.user_id,
             where:
               m.org_id == ^org_id and m.user_id == ^bft_user_id and o.status == "active" and
                 u.status == "active",
             select: {o, m}
           )
           |> Repo.one() || {:error, :not_member} do
      {:ok, member_context(org, m)}
    end
  end

  @doc """
  Who asks in an organization's Group, for a request to their own personal
  Comma: the member the chat user is (`TeamWorkspaceBridge.resolve_chat_member/1`,
  the same params as `resolve_verified_member_binding/1`, no Team binding
  needed), with `personal_member_context/2`, the Agent Swarm of the Group
  (`project_id`, `swarm_name`), the member's live `project_role` there (or
  `nil`), how the chat user was known (`identity_source`: `:organization`,
  or `:chat_link` for their privately confirmed link alone) and the
  conversation's live `audience_scope`.
  """
  @spec resolve_personal_sender(map()) :: {:ok, map()} | {:error, term()}
  def resolve_personal_sender(params) when is_map(params) do
    with {:ok,
          %{
            org: org,
            project: project,
            member_user_id: user_id,
            identity_source: identity_source,
            audience_scope: scope
          }} <- TeamWorkspaceBridge.resolve_chat_member(params),
         {:ok, context} <- personal_member_context(org.id, user_id) do
      role =
        case Memberships.project_role(project.id, user_id) do
          {:ok, role} -> role
          {:error, _reason} -> nil
        end

      {:ok,
       Map.merge(context, %{
         project_id: project.id,
         swarm_name: project.name,
         project_role: role,
         identity_source: identity_source,
         audience_scope: scope
       })}
    end
  end

  def resolve_personal_sender(_params), do: {:error, :invalid_params}

  @doc """
  Whether the personal link snapshot `(membership_id, personal_link_version)`
  of a request still names `comma_user_id` in `org_id`: `{:ok, context}`
  (as `personal_member_context/2`), or `{:error, :stale_personal_link}` once
  the member left, the link changed or the account is another one.
  """
  @spec verify_personal_recipient(map()) ::
          {:ok, map()} | {:error, :stale_personal_link | :invalid_params}
  def verify_personal_recipient(%{
        org_id: org_id,
        membership_id: membership_id,
        personal_link_version: version,
        comma_user_id: comma_user_id
      })
      when is_integer(version) and is_binary(comma_user_id) and comma_user_id != "" do
    with {:ok, org_id} <- cast_uuid(org_id),
         {:ok, membership_id} <- cast_uuid(membership_id) do
      from(m in OrgMembership,
        join: o in Organization,
        on: o.id == m.org_id,
        join: u in User,
        on: u.id == m.user_id,
        where:
          m.id == ^membership_id and m.org_id == ^org_id and o.status == "active" and
            u.status == "active" and m.personal_link_version == ^version and
            m.personal_comma_user_id == ^comma_user_id,
        select: {o, m}
      )
      |> Repo.one()
      |> case do
        {org, membership} -> {:ok, member_context(org, membership)}
        nil -> {:error, :stale_personal_link}
      end
    end
  end

  def verify_personal_recipient(_params), do: {:error, :invalid_params}

  @doc """
  One page (#{@link_page}, by membership id) of the members of `org_id` who
  have a personal link, for a member's Task request to a colleague's personal
  Comma: `{:ok, %{members: [%{comma_user_id, bft_user_id, membership_id,
  personal_link_version, name}], next: cursor | nil}}`, only for an active
  organization, member and member user. `after` is the `next` of the page
  before. Comma asks for the organization's members, never about an account
  of its own: an account outside the organization never reaches here. `name`
  is the organization's own name of the member (or `nil`).
  """
  @spec list_org_personal_link_members(Ecto.UUID.t(), Ecto.UUID.t() | nil) ::
          {:ok, %{members: [map()], next: Ecto.UUID.t() | nil}} | {:error, :invalid_params}
  def list_org_personal_link_members(org_id, after_id \\ nil) do
    with {:ok, org_id} <- cast_uuid(org_id),
         {:ok, after_id} <- cast_cursor(after_id) do
      query =
        from(m in OrgMembership,
          join: o in Organization,
          on: o.id == m.org_id,
          join: u in User,
          on: u.id == m.user_id,
          where:
            m.org_id == ^org_id and not is_nil(m.personal_comma_user_id) and
              o.status == "active" and u.status == "active",
          order_by: [asc: m.id],
          limit: ^(@link_page + 1),
          select: %{
            comma_user_id: m.personal_comma_user_id,
            bft_user_id: m.user_id,
            membership_id: m.id,
            personal_link_version: m.personal_link_version,
            name: u.name
          }
        )

      query = if after_id, do: from(m in query, where: m.id > ^after_id), else: query
      {page, rest} = query |> Repo.all() |> Enum.split(@link_page)

      {:ok,
       %{
         members: page,
         next: if(rest != [], do: List.last(page).membership_id)
       }}
    end
  end

  defp cast_cursor(nil), do: {:ok, nil}
  defp cast_cursor(cursor), do: cast_uuid(cursor)

  @doc """
  The member's live role in an active Agent Swarm of the active organization:
  `{:error, :forbidden}` unless they are still a member with an active user.
  A `"privacy"` Swarm, and a `"cxo"` one for anyone but an org owner, answer
  `{:error, :project_not_found}`.
  """
  @spec personal_project_role(Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, String.t()} | {:error, :project_not_found | :forbidden | :invalid_params}
  def personal_project_role(org_id, project_id, bft_user_id) do
    with {:ok, org_id} <- cast_uuid(org_id),
         {:ok, project_id} <- cast_uuid(project_id),
         {:ok, bft_user_id} <- cast_uuid(bft_user_id),
         # A former member's leftover project grant gives nothing.
         true <- match?({:ok, _}, active_membership(org_id, bft_user_id)) || {:error, :forbidden},
         kind when is_binary(kind) <-
           Repo.one(
             from(p in Project,
               where:
                 p.id == ^project_id and p.org_id == ^org_id and p.status == "active" and
                   is_nil(p.archived_at),
               select: p.kind
             )
           ) || {:error, :project_not_found} do
      case Memberships.project_role(project_id, bft_user_id) do
        # Nobody hands work to or from a `"privacy"` Project, its owner included
        # (`Memberships.conversable_kinds/1`, as `swarms/2` lists).
        {:ok, _role} when kind == "privacy" ->
          {:error, :project_not_found}

        {:ok, role} ->
          {:ok, role}

        # A restricted Project the member cannot see does not exist for them.
        {:error, :not_found} ->
          if Memberships.restricted_kind?(kind),
            do: {:error, :project_not_found},
            else: {:error, :forbidden}
      end
    end
  end

  @doc """
  The live audience of an organization conversation (`group_id`,
  `connect_id`, `origin_message_ref`, `origin_thread_id`), by
  `TeamWorkspaceBridge.evaluate_audience_scope/6`. Only `:internal_only`
  allows a handoff; anything unread is `:unknown`.
  """
  @spec personal_conversation_audience(Ecto.UUID.t(), map()) ::
          :internal_only | :external_or_mixed | :unknown
  def personal_conversation_audience(org_id, %{group_id: group_id} = params)
      when is_binary(group_id) do
    with {:ok, org_id} <- cast_uuid(org_id),
         %Organization{status: "active", salix_tenant_id: tenant_id} when is_binary(tenant_id) <-
           Repo.get(Organization, org_id),
         true <-
           Repo.exists?(
             from(p in Project,
               where:
                 p.org_id == ^org_id and p.salix_group_id == ^group_id and is_nil(p.archived_at)
             )
           ) do
      TeamWorkspaceBridge.evaluate_audience_scope(
        tenant_id,
        group_id,
        Map.get(params, :connect_id),
        Map.get(params, :origin_message_ref),
        Map.get(params, :origin_thread_id)
      )
    else
      _ -> :unknown
    end
  end

  def personal_conversation_audience(_org_id, _params), do: :unknown

  @doc """
  The organizations where `comma_user_id` is a member's personal link, for
  Comma's Settings (at most #{@max_orgs}).
  """
  @spec list_personal_links(String.t()) :: {:ok, [link()]} | {:error, :invalid_params}
  def list_personal_links(comma_user_id) when is_binary(comma_user_id) and comma_user_id != "" do
    {:ok,
     from(m in OrgMembership,
       join: o in Organization,
       on: o.id == m.org_id,
       join: u in User,
       on: u.id == m.user_id,
       where:
         m.personal_comma_user_id == ^comma_user_id and o.status == "active" and
           u.status == "active",
       order_by: [asc: o.name, asc: o.id],
       limit: @max_orgs,
       select: {o, m}
     )
     |> Repo.all()
     |> Enum.map(fn {org, m} -> link_dto(org, m) end)}
  end

  def list_personal_links(_comma_user_id), do: {:error, :invalid_params}

  @doc """
  Where `comma_user_id` may send work to an organization's Agent Swarms: each
  organization where it is a member's personal link (only while
  `allow_personal_to_cft` is on) or a member's active Team binding, with the
  `sources` (`"personal_link"`, `"team_binding"`) and the active Agent Swarms
  the member reaches by live role (at most #{@max_orgs} organizations and
  #{@max_swarms} Agent Swarms each).
  """
  @spec list_personal_dispatch_targets(String.t()) :: {:ok, [map()]} | {:error, :invalid_params}
  def list_personal_dispatch_targets(comma_user_id)
      when is_binary(comma_user_id) and comma_user_id != "" do
    personal =
      from(m in OrgMembership,
        join: o in Organization,
        on: o.id == m.org_id,
        join: u in User,
        on: u.id == m.user_id,
        where:
          m.personal_comma_user_id == ^comma_user_id and o.status == "active" and
            u.status == "active" and o.allow_personal_to_cft == true,
        order_by: [asc: o.name, asc: o.id],
        limit: @max_orgs,
        select: {o, m, "personal_link", nil}
      )
      |> Repo.all()

    team =
      from(b in OrgMemberCommaBinding,
        join: m in OrgMembership,
        on: m.org_id == b.org_id and m.user_id == b.user_id,
        join: o in Organization,
        on: o.id == b.org_id,
        join: u in User,
        on: u.id == b.user_id,
        where:
          b.comma_user_id == ^comma_user_id and b.status == "active" and
            not is_nil(b.team_workspace_id) and o.status == "active" and u.status == "active",
        order_by: [asc: o.name, asc: o.id],
        limit: @max_orgs,
        select: {o, m, "team_binding", b.team_workspace_id}
      )
      |> Repo.all()

    targets =
      (personal ++ team)
      |> Enum.group_by(fn {org, m, _source, _team_workspace} -> {org.id, m.id} end)
      |> Enum.map(fn {_key, [{org, m, _, _} | _] = rows} ->
        %{
          org_id: org.id,
          org_name: org.name,
          org_slug: org.slug,
          bft_user_id: m.user_id,
          membership_id: m.id,
          personal_link_version: m.personal_link_version,
          sources: rows |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> Enum.sort(),
          team_workspace_id: Enum.find_value(rows, &elem(&1, 3)),
          swarms: swarms(org.id, m)
        }
      end)
      |> Enum.sort_by(&{&1.org_name, &1.org_id})
      |> Enum.take(@max_orgs)

    {:ok, targets}
  end

  def list_personal_dispatch_targets(_comma_user_id), do: {:error, :invalid_params}

  # ---- internal ----

  # Making a link may be turned off while releases are mixed (see moduledoc).
  defp writes_enabled do
    if SystemsRuntime.get_env(:bridge_for_teams_core, :personal_link_writes_enabled, false) ==
         true,
       do: :ok,
       else: {:error, :personal_link_disabled}
  end

  # An active organization, a member of it, and an active user.
  defp active_membership(org_id, user_id) when is_binary(user_id) do
    from(m in OrgMembership,
      join: o in Organization,
      on: o.id == m.org_id,
      join: u in User,
      on: u.id == m.user_id,
      where:
        m.org_id == ^org_id and m.user_id == ^user_id and o.status == "active" and
          u.status == "active"
    )
    |> Repo.one()
    |> case do
      %OrgMembership{} = membership -> {:ok, membership}
      nil -> {:error, :not_member}
    end
  end

  defp active_membership(_org_id, _user_id), do: {:error, :not_member}

  defp unexpired(%{"exp" => expires_at}) do
    if SystemsClock.system_time(:second) < expires_at, do: :ok, else: {:error, :expired_grant}
  end

  defp available(org_id, user_id, comma_user_id) do
    if OrgCommaAccounts.claimed_by_another_member?(org_id, user_id, comma_user_id),
      do: {:error, :comma_account_in_use},
      else: :ok
  end

  defp member_context(%Organization{} = org, %OrgMembership{} = m) do
    binding =
      from(b in OrgMemberCommaBinding,
        where:
          b.org_id == ^org.id and b.user_id == ^m.user_id and b.status == "active" and
            not is_nil(b.comma_user_id) and not is_nil(b.team_workspace_id)
      )
      |> Repo.one()

    org
    |> handoff_policy()
    |> Map.merge(%{
      org_id: org.id,
      org_name: org.name,
      org_slug: org.slug,
      bft_user_id: m.user_id,
      org_role: m.role,
      membership_id: m.id,
      personal_comma_user_id: m.personal_comma_user_id,
      personal_link_version: m.personal_link_version,
      team_binding:
        binding &&
          %{
            binding_id: binding.id,
            binding_version: binding.binding_version,
            comma_user_id: binding.comma_user_id,
            team_workspace_id: binding.team_workspace_id
          }
    })
  end

  defp swarms(org_id, %OrgMembership{role: role} = membership) do
    if BridgeForTeams.SwarmGovernance.org_derived_admin?(org_id, role),
      do: org_swarms(org_id, role),
      else: granted_swarms(org_id, membership)
  end

  # An org owner, and an org admin outside strict Swarm governance, is admin
  # of every Swarm (`Memberships.project_role/2`).
  defp org_swarms(org_id, role) do
    from(p in Project,
      where:
        p.org_id == ^org_id and p.status == "active" and is_nil(p.archived_at) and
          p.kind in ^Memberships.conversable_kinds(role),
      order_by: [asc: p.name, asc: p.id],
      limit: @max_swarms
    )
    |> Repo.all()
    |> Enum.map(&swarm_dto(&1, "admin"))
  end

  defp granted_swarms(org_id, %OrgMembership{user_id: user_id}) do
    from(p in Project,
      join: pm in ProjectMembership,
      on: pm.project_id == p.id,
      where:
        p.org_id == ^org_id and pm.user_id == ^user_id and p.status == "active" and
          is_nil(p.archived_at) and p.kind == "standard",
      order_by: [asc: p.name, asc: p.id],
      limit: @max_swarms,
      select: {p, pm.role}
    )
    |> Repo.all()
    |> Enum.map(fn {project, role} -> swarm_dto(project, role) end)
  end

  defp swarm_dto(%Project{} = p, role),
    do: %{
      swarm_id: p.id,
      name: p.name,
      slug: p.slug,
      salix_group_id: p.salix_group_id,
      role: role
    }

  defp link_dto(%Organization{} = org, %OrgMembership{} = m) do
    %{
      org_id: org.id,
      org_name: org.name,
      org_slug: org.slug,
      bft_user_id: m.user_id,
      membership_id: m.id,
      personal_link_version: m.personal_link_version,
      linked_at: m.personal_linked_at
    }
  end

  defp lock_membership(membership_id) do
    case Ecto.UUID.cast(membership_id) do
      {:ok, id} -> Repo.one(from(m in OrgMembership, where: m.id == ^id, lock: "FOR UPDATE"))
      :error -> nil
    end
  end

  defp audit(org_id, user_id, action, result, opts, metadata, resource \\ nil) do
    {resource_type, resource_id, resource_label} =
      resource || {"org_member", user_id, "Org member #{String.slice(user_id || "", 0, 8)}"}

    actor = Keyword.get(opts, :actor_user_id, user_id)

    Observability.record_audit(%{
      org_id: org_id,
      actor_type: if(actor, do: "user", else: "system"),
      actor_user_id: actor,
      actor_label: Keyword.get(opts, :actor_label),
      action: action,
      resource_type: resource_type,
      resource_id: resource_id,
      resource_label: resource_label,
      result: result,
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata: metadata
    })
  end

  # ---- sealing ----

  # The expiry is in the sealed payload, on `SystemsClock`.
  defp seal(salt, payload) do
    case secret() do
      nil ->
        {:error, :unavailable}

      secret ->
        expires_at = SystemsClock.system_time(:second) + @max_age_s
        {:ok, Plug.Crypto.encrypt(secret, salt, Map.put(payload, "exp", expires_at))}
    end
  end

  defp unseal(salt, sealed, kind) when is_binary(sealed) and sealed != "" do
    case secret() do
      nil ->
        {:error, :unavailable}

      secret ->
        case Plug.Crypto.decrypt(secret, salt, sealed, max_age: :infinity) do
          {:ok, %{"exp" => expires_at} = payload} when is_integer(expires_at) ->
            if SystemsClock.system_time(:second) < expires_at,
              do: {:ok, payload},
              else: {:error, expired(kind)}

          _ ->
            {:error, invalid(kind)}
        end
    end
  end

  defp unseal(_salt, _sealed, kind), do: {:error, invalid(kind)}

  defp invalid(:request), do: :invalid_request
  defp invalid(:grant), do: :invalid_grant
  defp expired(:request), do: :expired_request
  defp expired(:grant), do: :expired_grant

  # The dashboard's `secret_key_base` on every BridgeForTeams node
  # (config/runtime.exs), under a key of this app.
  defp secret do
    case SystemsRuntime.get_env(:bridge_for_teams_core, :personal_link_secret) do
      secret when is_binary(secret) and byte_size(secret) >= 32 -> secret
      _ -> nil
    end
  end

  # RFC 7636: S256 challenge = BASE64URL(SHA256(verifier)) without padding.
  defp pkce_match?(verifier, challenge) when is_binary(challenge) do
    pkce_value?(verifier, 43) and
      Plug.Crypto.secure_compare(
        Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false),
        challenge
      )
  end

  defp pkce_match?(_verifier, _challenge), do: false

  defp pkce_value?(value, min) when is_binary(value) do
    byte_size(value) >= min and byte_size(value) <= 128 and
      String.match?(value, ~r/\A[A-Za-z0-9\-._~]+\z/)
  end

  defp fetch_param(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(attrs, Atom.to_string(key))
    end
  end

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_params}
    end
  end
end
