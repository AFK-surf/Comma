defmodule BridgeForTeams.OrgCommaAccounts do
  @moduledoc """
  Which Comma accounts belong to which member of an organization.

  A member reaches Comma through two independent links: their Team binding
  (`org_member_comma_bindings.comma_user_id`, `BridgeForTeams.TeamWorkspaceBindings`)
  and their personal link (`org_memberships.personal_comma_user_id`,
  `BridgeForTeams.PersonalBridge`). The two may name different accounts of
  the same person (a work and a private Comma account). One Comma account
  never belongs to two members of one organization: a binding of another
  member that is `pending_acceptance`, `provisioning` or `active` (the states
  of the binding table's partial unique index on `(org_id, comma_user_id)`),
  or another member's personal link, holds it. A `suspended` binding a removed
  member left behind keeps its account as history and holds nothing.
  `held_by_another_member?/3` keeps the chat identity check's stricter rule
  (`BridgeForTeams.ChatIdentity`): there every binding but an `unbound` one
  counts.

  Every write that gives a member a Comma account (a Team binding created,
  claimed or accepted; a personal link made) runs `claim/3` first, in its own
  transaction. `claim/3` takes the organization row lock
  (`SELECT id FROM organizations WHERE id = $1 FOR UPDATE`, the lock
  `BridgeForTeams.Memberships` takes) before it reads both tables, so two
  writes for one organization run one after the other and the second sees
  the first. The partial unique indexes of each table stay as the backstop.
  """

  import Ecto.Query

  alias BridgeForTeams.Repo
  alias BridgeForTeams.Schema.{OrgMemberCommaBinding, OrgMembership, Organization}

  # The states of `org_member_comma_bindings_org_comma_user_active_idx`.
  @claiming_statuses ~w(pending_acceptance provisioning active)

  @doc """
  Takes the organization row lock. Call it before any other row lock of the
  transaction, so every writer locks in the same order.
  """
  @spec lock_org(Ecto.UUID.t()) :: :ok | {:error, :org_not_found}
  def lock_org(org_id) do
    from(o in Organization, where: o.id == ^org_id, select: o.id, lock: "FOR UPDATE")
    |> Repo.one()
    |> case do
      nil -> {:error, :org_not_found}
      _id -> :ok
    end
  end

  @doc """
  Under the organization row lock, whether `comma_user_id` may become member
  `user_id`'s: `:ok`, or `{:error, :comma_account_in_use}` when another member
  holds it. Must run inside a transaction.
  """
  @spec claim(Ecto.UUID.t(), Ecto.UUID.t(), String.t()) ::
          :ok | {:error, :org_not_found | :comma_account_in_use}
  def claim(org_id, user_id, comma_user_id) when is_binary(comma_user_id) do
    true = Repo.in_transaction?()

    with :ok <- lock_org(org_id) do
      if claimed_by_another_member?(org_id, user_id, comma_user_id),
        do: {:error, :comma_account_in_use},
        else: :ok
    end
  end

  @doc """
  Whether another member than `user_id` holds `comma_user_id` for a write:
  by a binding in a state of the binding table's partial unique index, or by
  a personal link. `claim/3` reads it under the organization row lock.
  """
  @spec claimed_by_another_member?(Ecto.UUID.t(), Ecto.UUID.t(), String.t()) :: boolean()
  def claimed_by_another_member?(org_id, user_id, comma_user_id) do
    binding? =
      from(b in OrgMemberCommaBinding,
        where:
          b.org_id == ^org_id and b.comma_user_id == ^comma_user_id and b.user_id != ^user_id and
            b.status in ^@claiming_statuses
      )
      |> Repo.exists?()

    binding? or personal_link_of_another?(org_id, user_id, comma_user_id)
  end

  @doc """
  For the chat identity check: whether another member than `user_id` has
  `comma_user_id` by any binding that is not `unbound`, or by a personal link.
  """
  @spec held_by_another_member?(Ecto.UUID.t(), Ecto.UUID.t(), String.t()) :: boolean()
  def held_by_another_member?(org_id, user_id, comma_user_id) do
    binding? =
      from(b in OrgMemberCommaBinding,
        where:
          b.org_id == ^org_id and b.comma_user_id == ^comma_user_id and b.user_id != ^user_id and
            b.status != "unbound"
      )
      |> Repo.exists?()

    binding? or personal_link_of_another?(org_id, user_id, comma_user_id)
  end

  defp personal_link_of_another?(org_id, user_id, comma_user_id) do
    from(m in OrgMembership,
      where:
        m.org_id == ^org_id and m.personal_comma_user_id == ^comma_user_id and
          m.user_id != ^user_id
    )
    |> Repo.exists?()
  end
end
