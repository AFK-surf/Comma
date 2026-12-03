defmodule BridgeForTeams.DreamingSkillProposals do
  @moduledoc """
  Dreaming Skill proposals: a Skill that the CXO proposes for some of the
  Organization's `"standard"` Agent Swarms, an Organization owner's decision
  on it, and its delivery into those Swarms' Salix Groups
  (`BridgeForTeams.Schema.DreamingSkillProposal`).

  Only an Organization `owner` creates, reads, approves, rejects or revokes a
  proposal. Every call reads the actor's membership and user rows when it
  runs; nothing caches a role. A decision holds `FOR SHARE` on the membership
  row and `FOR UPDATE` on the proposal row in one transaction, so a demotion
  waits for it or wins before it. Anyone else gets `:org_owner_required` and
  reads nothing.

  Lifecycle: `"pending"` → `"approved"` | `"rejected"`; `"approved"` →
  `"revoked"`. A pending proposal is in no Group, so no Agent sees it. A
  proposal is delivered only after an owner approves it, by one of two ways
  that share this state machine:

    * the API (`approve/4`, `reject/4`, `revoke/4`), and
    * an approval card in the private chat of an owner with the bot of the
      `"cxo"` Swarm's Feishu or Lark connect (`send_cards/1`,
      `decide_from_card/1`). The press counts only when the presser's open_id
      is the recipient the card was sent to and that recipient's user is an
      owner now.

  Delivery: for each target the store gets the Skill as a read-only Group
  skill with `source: "cxo_dreaming"` and this proposal's id
  (`Client.publish_dreaming_skill/2`). Approving writes a
  `"deliver_dreaming_skill"` outbox row in the same transaction. An approve
  through the API delivers at once and the row then finds nothing left to
  do. A press on a card only moves the proposal and answers the platform at
  once; `BridgeForTeams.Salix.Reconciler` delivers from the row
  (`deliver_from_outbox/1`) and then changes the cards to show the result.
  A Group skill of the same id or name that this proposal did not publish
  is, at publish time, never replaced: the target is
  `"skipped_conflict"`. A target is delivered while holding the proposal row,
  and only while the proposal is `"approved"`, so a revoke cannot pass a
  delivery. A target that failed is `"error"` and is tried again by the next
  approve. A target that is no longer an active `"standard"` Swarm of the
  Organization is `"error"` with reason `"target_not_eligible"`.

  Revoke removes from each target only the skill this proposal published
  (`Client.retract_dreaming_skill/3`), which drops the session skill cache,
  so the next round of the Swarm's Agents does not see it. A
  `"skipped_conflict"` target is not touched.

  `evidence_refs` keeps only references to hits (ids and small metadata,
  `@evidence_keys`), never message text.
  """

  require Logger

  import Ecto.Query

  alias BridgeForTeams.{Observability, Outbox, Repo}
  alias BridgeForTeams.Salix.Client
  alias BridgeForTeams.Schema.{DreamingSkillProposal, Organization, OrgMembership, Project, User}

  @source "cxo_dreaming"
  @name ~r/\A[a-z0-9][a-z0-9-]{0,63}\z/
  @max_description 1_000
  @max_body_bytes 50_000
  @max_targets 20
  @max_evidence 50
  @max_evidence_value 200
  @max_window_key 200
  @max_recipients 10
  # A card shows at most this many characters of the Skill text: the card
  # view carries it as `"body_limit"`, so `SalixIM.DreamingSkillCards` cuts
  # the text where this module decides what a card may approve. A longer
  # Skill is approved only through the API, where the owner reads all of it.
  @card_body_limit 1_500
  @delivery_op "deliver_dreaming_skill"
  # A target whose Salix write failed is tried again by the outbox row at
  # most this many times in all.
  @max_delivery_attempts 5
  # An evidence reference is an id or a time: no spaces, no free text.
  @evidence_id ~r/\A[A-Za-z0-9._:@\/-]{1,200}\z/
  @default_limit 50
  @max_limit 100
  # Each target holds the proposal row across one Salix write.
  @delivery_timeout 60_000
  @evidence_keys ~w(kind id ref project_id group_id session_id conversation_id message_id task_id
                    hit_id score occurred_at)
  @lark_suite ~w(feishu lark)

  @type error ::
          :org_owner_required
          | :not_found
          | :invalid_state
          | :invalid_skill_name
          | :invalid_skill_description
          | :invalid_skill_body
          | :invalid_targets
          | :invalid_evidence_refs
          | :invalid_source_window_key

  # ---------------------------------------------------------------------------
  # Owner API
  # ---------------------------------------------------------------------------

  @doc """
  Create a pending proposal as `user_id`, then ask the owners on the `"cxo"`
  Swarm's Feishu and Lark connects (best effort). `attrs`: `skill_name` (a
  Skill name: lowercase letters, digits and `-`, at most 64), optional
  `skill_description`, `skill_body` (Markdown, no frontmatter),
  `target_project_ids` (1 to 20 active `"standard"` Swarms of the
  Organization), optional `evidence_refs` and optional `source_window_key`.

  A second proposal with the same `source_window_key` in the Organization
  returns the first: `{:ok, proposal, :existing}`. Options: `:request_id`.
  """
  @spec create(Organization.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, map(), :created | :existing} | {:error, error()}
  def create(%Organization{} = org, user_id, attrs, opts \\ []) when is_map(attrs) do
    result =
      Repo.transaction(fn ->
        with {:ok, user} <- live_owner(org.id, user_id, true),
             {:ok, fields} <- validate(org.id, attrs) do
          insert(org, user, fields, opts)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, {proposal, :created}} ->
        # The proposal is committed: a card that fails must not fail the
        # create, or a retry would make a second proposal.
        ask_owners(proposal.id)
        {:ok, dto(reload(proposal)), :created}

      {:ok, {proposal, :existing}} ->
        {:ok, dto(proposal), :existing}

      {:error, :org_owner_required} = error ->
        denied(org, user_id, "create", nil, opts)
        error

      {:error, _reason} = error ->
        error
    end
  end

  @doc "One page of the Organization's proposals, newest first. `params`: `status`, `limit`, `offset`."
  @spec list(Organization.t(), Ecto.UUID.t(), map()) :: {:ok, map()} | {:error, error()}
  def list(%Organization{} = org, user_id, params \\ %{}) do
    with {:ok, _user} <- live_owner(org.id, user_id, false) do
      limit = bounded_int(params["limit"], @default_limit, 1, @max_limit)
      offset = bounded_int(params["offset"], 0, 0, 100_000)

      query =
        from(p in DreamingSkillProposal, where: p.org_id == ^org.id)
        |> then(fn query ->
          case params["status"] do
            status when is_binary(status) ->
              if status in DreamingSkillProposal.statuses(),
                do: where(query, [p], p.status == ^status),
                else: where(query, [p], false)

            _none ->
              query
          end
        end)

      proposals =
        query
        |> order_by([p], desc: p.created_at, desc: p.id)
        |> limit(^limit)
        |> offset(^offset)
        |> Repo.all()

      names = target_names(org.id, Enum.flat_map(proposals, & &1.target_project_ids))

      {:ok,
       %{
         "proposals" => Enum.map(proposals, &dto(&1, names)),
         "limit" => limit,
         "offset" => offset
       }}
    end
  end

  @doc "One proposal of the Organization."
  @spec get(Organization.t(), Ecto.UUID.t(), term()) :: {:ok, map()} | {:error, error()}
  def get(%Organization{} = org, user_id, proposal_id) do
    with {:ok, _user} <- live_owner(org.id, user_id, false),
         {:ok, proposal} <- fetch(org.id, proposal_id) do
      {:ok, dto(proposal)}
    end
  end

  @doc """
  Approve a pending proposal and deliver it. Approving an approved proposal
  delivers the targets that are not delivered yet. Options: `:request_id`.
  """
  @spec approve(Organization.t(), Ecto.UUID.t(), term(), keyword()) ::
          {:ok, map()} | {:error, error()}
  def approve(%Organization{} = org, user_id, proposal_id, opts \\ []),
    do: api_decision(org, user_id, proposal_id, "approve", opts)

  @doc "Reject a pending proposal. Options: `:request_id`."
  @spec reject(Organization.t(), Ecto.UUID.t(), term(), keyword()) ::
          {:ok, map()} | {:error, error()}
  def reject(%Organization{} = org, user_id, proposal_id, opts \\ []),
    do: api_decision(org, user_id, proposal_id, "reject", opts)

  @doc """
  Revoke an approved proposal: remove from each target the skill this
  proposal published. Revoking a revoked proposal retries the targets whose
  removal failed. Options: `:request_id`.
  """
  @spec revoke(Organization.t(), Ecto.UUID.t(), term(), keyword()) ::
          {:ok, map()} | {:error, error()}
  def revoke(%Organization{} = org, user_id, proposal_id, opts \\ []),
    do: api_decision(org, user_id, proposal_id, "revoke", opts)

  defp api_decision(org, user_id, proposal_id, decision, opts) do
    with {:ok, proposal} <- fetch(org.id, proposal_id) do
      case decide(proposal, user_id, decision, Keyword.put(opts, :via, "api")) do
        {:ok, proposal} ->
          refresh_cards(proposal)
          {:ok, dto(proposal)}

        {:error, {:not_pending, _proposal}} ->
          {:error, :invalid_state}

        {:error, :org_owner_required} = error ->
          denied(org, user_id, decision, proposal.id, opts)
          error

        {:error, _reason} = error ->
          error
      end
    else
      # A non-owner learns nothing, not even whether the proposal exists.
      {:error, :not_found} = error ->
        case live_owner(org.id, user_id, false) do
          {:ok, _user} -> error
          {:error, _reason} = denied -> denied
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Approval cards
  # ---------------------------------------------------------------------------

  @doc """
  Ask the Organization owners about a pending proposal on each Feishu and
  Lark connect of the active `"cxo"` Swarm. A recipient is an owner whose
  email names an open_id on the connect and whose key is in the `"cxo"`
  Swarm's inbound whitelist (`BridgeForTeams.InboundPrincipals` syncs it from
  the owners). The recipients are stored before any card goes out, so a
  press can be decided even when the sent cards are never written back. Best
  effort: `:ok`, or `{:skip, reason}` when there is nobody to ask.
  """
  @spec send_cards(Ecto.UUID.t()) :: :ok | {:skip, atom()}
  def send_cards(proposal_id) do
    with %DreamingSkillProposal{status: "pending"} = proposal <-
           Repo.get(DreamingSkillProposal, proposal_id),
         {:ok, cxo, tenant_id} <- cxo_swarm(proposal.org_id),
         {:ok, recipients} <- recipients(proposal.org_id, cxo, tenant_id),
         :ok <- store_recipients(proposal, recipients) do
      view = card_view(proposal)

      sent =
        Enum.flat_map(recipients, fn recipient ->
          case Client.call_optional(:send_dreaming_skill_card, [
                 tenant_id,
                 cxo.salix_group_id,
                 recipient["connect_id"],
                 recipient["open_id"],
                 view
               ]) do
            {:ok, message_id} when is_binary(message_id) ->
              [
                {card_key(recipient),
                 %{"connect_id" => recipient["connect_id"], "message_id" => message_id}}
              ]

            other ->
              Logger.warning("dreaming skill card not sent", reason: inspect(other))
              []
          end
        end)

      if sent != [] do
        Repo.query!(
          "UPDATE dreaming_skill_proposals SET card_messages = card_messages || $1::jsonb WHERE id = $2",
          [Map.new(sent), Ecto.UUID.dump!(proposal.id)]
        )
      end

      :ok
    else
      nil ->
        {:skip, :not_pending}

      %DreamingSkillProposal{} ->
        {:skip, :not_pending}

      {:skip, _reason} = skip ->
        skip

      {:error, reason} ->
        Logger.warning("dreaming skill cards not sent", reason: inspect(reason))
        {:skip, :unavailable}
    end
  end

  defp ask_owners(proposal_id) do
    _ = send_cards(proposal_id)
    :ok
  rescue
    exception ->
      Logger.warning("dreaming skill cards not sent", reason: Exception.message(exception))
      :ok
  catch
    kind, reason ->
      Logger.warning("dreaming skill cards not sent", reason: inspect({kind, reason}))
      :ok
  end

  @doc """
  Decide a press on an approval card (`SalixIM.Ports.DreamingSkillProposals`).
  The press counts only when the connect is one of the Organization's
  `"cxo"` Swarm, the presser's open_id on that connect is a stored recipient
  (and, once the cards are written back, pressed the card sent to them), and
  that recipient's user is an Organization owner now.

  `{:ok, %{"view" => view, "cards" => cards}}`: the proposal as the card
  shows it now (a decided proposal answers its decision, so a repeated press
  changes nothing) and the other cards to change. `{:refused, reason}` or
  `{:error, reason}`.
  """
  @spec decide_from_card(map()) :: {:ok, map()} | {:refused, atom()} | {:error, term()}
  def decide_from_card(%{} = request) do
    connect_id = text(request["connect_id"])
    operator = text(request["operator_open_id"])
    decision = text(request["decision"])

    with {:ok, proposal_id} <- cast_id(request["proposal_id"]),
         %DreamingSkillProposal{} = proposal <- Repo.get(DreamingSkillProposal, proposal_id),
         {:ok, cxo, tenant_id} <- cxo_swarm(proposal.org_id),
         true <-
           cxo.salix_group_id == text(request["group_id"]) and
             tenant_id == text(request["tenant_id"]),
         {:ok, recipient} <- recipient(proposal, connect_id, operator),
         :ok <- pressed_card(proposal, recipient, text(request["message_id"])),
         true <- decision in ["approve", "reject"],
         :ok <- approvable_on_card(proposal, decision) do
      case decide(proposal, recipient["user_id"], decision, via: "cxo_card") do
        {:ok, decided} ->
          {:ok, %{"view" => card_view(decided, connect_id), "cards" => cards(decided)}}

        {:error, {:not_pending, current}} ->
          {:ok, %{"view" => card_view(current, connect_id), "cards" => []}}

        {:error, :org_owner_required} ->
          {:refused, :not_owner}

        {:error, :not_found} ->
          {:refused, :expired}

        {:error, _reason} = error ->
          error
      end
    else
      {:refused, _reason} = refused -> refused
      {:error, :not_found} -> {:refused, :expired}
      {:skip, _reason} -> {:refused, :expired}
      {:error, _reason} = error -> error
      _other -> {:refused, :expired}
    end
  end

  def decide_from_card(_request), do: {:refused, :expired}

  # A card shows the Skill text only up to `@card_body_limit`: a longer one
  # is approved through the API, never on a card, so nobody approves text
  # they could not read. A forged press is refused here too.
  defp approvable_on_card(proposal, "approve") do
    if card_approvable?(proposal), do: :ok, else: {:refused, :too_long}
  end

  defp approvable_on_card(_proposal, _decision), do: :ok

  defp card_approvable?(proposal), do: String.length(proposal.skill_body) <= @card_body_limit

  defp recipient(proposal, connect_id, operator) do
    case Enum.find(
           proposal.card_recipients,
           &(&1["connect_id"] == connect_id and &1["open_id"] == operator)
         ) do
      %{"user_id" => user_id} = recipient when is_binary(user_id) -> {:ok, recipient}
      _none -> {:refused, :not_yours}
    end
  end

  # Once the sent cards are written back, the press must be on the card sent
  # to this recipient: a forwarded card is refused.
  defp pressed_card(proposal, recipient, message_id) do
    case Map.get(proposal.card_messages, card_key(recipient)) do
      nil -> :ok
      %{"message_id" => ^message_id} -> :ok
      _other -> {:refused, :not_yours}
    end
  end

  # Every sent card, with the decider's open_id on that card's connect.
  defp cards(proposal) do
    for {_key, %{"connect_id" => connect_id, "message_id" => message_id}} <-
          proposal.card_messages,
        do: %{
          "connect_id" => connect_id,
          "message_id" => message_id,
          "decided_by_open_id" => decider_open_id(proposal, connect_id)
        }
  end

  # A decision taken through the API changes the cards too, best effort.
  defp refresh_cards(%DreamingSkillProposal{card_messages: messages} = proposal)
       when map_size(messages) > 0 do
    with {:ok, cxo, tenant_id} <- cxo_swarm(proposal.org_id) do
      for card <- cards(proposal) do
        view = card_view(proposal, card["connect_id"])

        case Client.call_optional(:update_dreaming_skill_card, [
               tenant_id,
               cxo.salix_group_id,
               card["connect_id"],
               card["message_id"],
               view
             ]) do
          :ok -> :ok
          other -> Logger.info("dreaming skill card not updated", reason: inspect(other))
        end
      end
    end

    :ok
  end

  defp refresh_cards(_proposal), do: :ok

  defp store_recipients(proposal, recipients) do
    {count, _} =
      from(p in DreamingSkillProposal, where: p.id == ^proposal.id and p.status == "pending")
      |> Repo.update_all(
        set: [
          card_recipients: recipients,
          updated_at: SystemsClock.timestamp(:utc_datetime_usec)
        ]
      )

    if count == 1, do: :ok, else: {:skip, :not_pending}
  end

  # The owners on each Feishu and Lark connect of the `"cxo"` Swarm whose key
  # is in its inbound whitelist.
  defp recipients(org_id, cxo, tenant_id) do
    with {:ok, overview} <-
           Client.call_optional(:memory_writers_overview, [tenant_id, cxo.salix_group_id]) do
      members = MapSet.new(get_in(overview, ["inbound_whitelist", "members"]) || [])
      owners = active_owners(org_id)

      recipients =
        for %{"connect_id" => connect_id, "provider" => provider} <- overview["connects"] || [],
            provider in @lark_suite,
            is_binary(connect_id) and connect_id != "",
            {user_id, email} <- owners,
            open_id <- open_ids(tenant_id, cxo.salix_group_id, connect_id, email),
            MapSet.member?(members, "provider_user|#{connect_id}|#{open_id}"),
            do: %{"user_id" => user_id, "connect_id" => connect_id, "open_id" => open_id}

      case recipients |> Enum.uniq() |> Enum.take(@max_recipients) do
        [] -> {:skip, :no_recipient}
        recipients -> {:ok, recipients}
      end
    end
  end

  defp open_ids(tenant_id, group_id, connect_id, email) do
    case Client.call_optional(:data_policy_people, [tenant_id, group_id, connect_id, email]) do
      {:ok, people} when is_list(people) ->
        for %{"id" => "ou_" <> _ = open_id} <- people, do: open_id

      _unresolved ->
        []
    end
  end

  defp active_owners(org_id) do
    from(m in OrgMembership,
      join: u in User,
      on: u.id == m.user_id,
      where: m.org_id == ^org_id and m.role == "owner" and u.status == "active",
      order_by: [asc: u.id],
      select: {u.id, u.email}
    )
    |> Repo.all()
    |> Enum.flat_map(fn
      {id, email} when is_binary(email) ->
        email = email |> String.trim() |> String.downcase()

        if Regex.match?(~r/\A[^@\s|,;]+@[^@\s|,;]+\.[^@\s|,;]+\z/, email),
          do: [{id, email}],
          else: []

      _no_email ->
        []
    end)
  end

  defp card_key(recipient), do: recipient["connect_id"] <> "|" <> recipient["open_id"]

  defp decider_open_id(proposal, connect_id) do
    decider = proposal.revoked_by_user_id || proposal.decided_by_user_id

    Enum.find_value(proposal.card_recipients, "", fn recipient ->
      if recipient["user_id"] == decider and recipient["connect_id"] == connect_id,
        do: recipient["open_id"]
    end)
  end

  # What a card shows: the Skill, the target Swarm names and the outcome.
  # Never the evidence.
  defp card_view(proposal, connect_id \\ nil) do
    names = target_names(proposal.org_id, proposal.target_project_ids)

    %{
      "proposal_id" => proposal.id,
      "skill_name" => proposal.skill_name,
      "skill_description" => proposal.skill_description,
      "skill_body" => proposal.skill_body,
      "targets" => Enum.map(proposal.target_project_ids, &Map.get(names, &1, "Swarm")),
      "status" => proposal.status,
      "body_limit" => @card_body_limit,
      "card_approvable" => card_approvable?(proposal),
      "delivery" => delivery_counts(proposal),
      "delivery_pending" => delivery_pending?(proposal),
      "decided_by_open_id" => if(connect_id, do: decider_open_id(proposal, connect_id), else: "")
    }
  end

  # Approved, and some target has no result yet.
  defp delivery_pending?(%DreamingSkillProposal{status: "approved"} = proposal),
    do: Enum.any?(proposal.target_project_ids, &is_nil(proposal.delivery_results[&1]))

  defp delivery_pending?(_proposal), do: false

  defp delivery_counts(proposal) do
    proposal.delivery_results
    |> Map.values()
    |> Enum.frequencies_by(&(&1["status"] || "error"))
  end

  # ---------------------------------------------------------------------------
  # The state machine
  # ---------------------------------------------------------------------------

  defp decide(proposal, user_id, decision, opts) do
    result =
      Repo.transaction(fn ->
        with {:ok, user} <- live_owner(proposal.org_id, user_id, true),
             {:ok, current} <- lock(proposal.id) do
          move(current, user, decision, opts)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      # A card press answers the platform at once: the outbox row delivers.
      {:ok, %DreamingSkillProposal{status: "approved"} = approved} ->
        if Keyword.get(opts, :via) == "cxo_card",
          do: {:ok, approved},
          else: {:ok, deliver(approved)}

      {:ok, %DreamingSkillProposal{status: "revoked"} = revoked} ->
        {:ok, retract(revoked)}

      {:ok, %DreamingSkillProposal{} = decided} ->
        {:ok, decided}

      {:error, _reason} = error ->
        error
    end
  end

  defp move(%{status: "pending"} = proposal, user, "approve", opts),
    do: transition(proposal, user, "approved", opts)

  defp move(%{status: "pending"} = proposal, user, "reject", opts),
    do: transition(proposal, user, "rejected", opts)

  defp move(%{status: "approved"} = proposal, user, "revoke", opts),
    do: transition(proposal, user, "revoked", opts)

  # The same decision again: nothing changes; an approve resumes delivery and
  # a revoke resumes removal.
  defp move(%{status: "approved"} = proposal, _user, "approve", _opts), do: proposal
  defp move(%{status: "rejected"} = proposal, _user, "reject", _opts), do: proposal
  defp move(%{status: "revoked"} = proposal, _user, "revoke", _opts), do: proposal
  defp move(proposal, _user, _decision, _opts), do: Repo.rollback({:not_pending, proposal})

  defp transition(proposal, user, status, opts) do
    now = SystemsClock.timestamp(:utc_datetime_usec)

    changes =
      if status == "revoked",
        do: [status: status, revoked_by_user_id: user.id, revoked_at: now, updated_at: now],
        else: [status: status, decided_by_user_id: user.id, decided_at: now, updated_at: now]

    {1, [updated]} =
      from(p in DreamingSkillProposal, where: p.id == ^proposal.id, select: p)
      |> Repo.update_all(set: changes)

    if status == "approved" do
      {:ok, _row} =
        Outbox.enqueue("dreaming_skill_proposal", updated.id, @delivery_op, %{
          "proposal_id" => updated.id
        })
    end

    audit(updated, user, status_action(status), opts)
    updated
  end

  @doc "The outbox op that `deliver_from_outbox/1` applies."
  @spec delivery_op() :: String.t()
  def delivery_op, do: @delivery_op

  @doc """
  Deliver an approved proposal from its outbox row
  (`BridgeForTeams.Salix.Reconciler`), then change its cards to show the
  result. Each target is delivered under the proposal row and only while the
  proposal is `"approved"`, as an API approve does, so a revoke that commits
  first stops it. `{:ok, _}` when nothing is left to try, or
  `{:error, {:transient, :delivery_incomplete}}` while a target whose write
  failed has tries left.
  """
  @spec deliver_from_outbox(term()) :: {:ok, atom()} | {:error, term()}
  def deliver_from_outbox(proposal_id) do
    with {:ok, id} <- cast_id(proposal_id),
         %DreamingSkillProposal{status: "approved"} = proposal <-
           Repo.get(DreamingSkillProposal, id) do
      delivered = deliver(proposal)
      refresh_cards(delivered)

      if Enum.any?(Map.values(delivered.delivery_results), &retry_delivery?/1) or
           Enum.any?(delivered.target_project_ids, &is_nil(delivered.delivery_results[&1])),
         do: {:error, {:transient, :delivery_incomplete}},
         else: {:ok, :delivered}
    else
      _not_approved -> {:ok, :not_approved}
    end
  end

  defp retry_delivery?(%{"status" => "error", "reason" => "delivery_failed"} = result),
    do: Map.get(result, "attempts", 1) < @max_delivery_attempts

  defp retry_delivery?(_result), do: false

  defp status_action("approved"), do: "approve"
  defp status_action("rejected"), do: "reject"
  defp status_action("revoked"), do: "revoke"

  defp deliver(%DreamingSkillProposal{} = proposal) do
    Enum.each(proposal.target_project_ids, fn target_id ->
      unless settled?(proposal.delivery_results[target_id]),
        do: deliver_target(proposal.id, target_id)
    end)

    reload(proposal)
  end

  defp settled?(%{"status" => status}), do: status in ["distributed", "skipped_conflict"]
  defp settled?(_result), do: false

  # Holds the proposal row across the Salix write: a revoke that commits
  # first stops the delivery, and one that comes later waits and removes it.
  defp deliver_target(proposal_id, target_id) do
    Repo.transaction(
      fn ->
        with {:ok, %{status: "approved"} = proposal} <- lock(proposal_id),
             false <- settled?(proposal.delivery_results[target_id]) do
          outcome =
            case eligible_target(proposal.org_id, target_id) do
              {:ok, project} -> publish(proposal, project)
              :error -> %{"status" => "error", "reason" => "target_not_eligible"}
            end
            |> count_attempt(proposal.delivery_results[target_id])

          put_result(proposal, target_id, outcome)
        end
      end,
      timeout: @delivery_timeout
    )
  end

  defp count_attempt(%{"status" => "error"} = outcome, previous),
    do: Map.put(outcome, "attempts", attempts(previous) + 1)

  defp count_attempt(outcome, _previous), do: outcome

  defp attempts(%{"attempts" => attempts}) when is_integer(attempts), do: attempts
  defp attempts(%{"status" => "error"}), do: 1
  defp attempts(_previous), do: 0

  defp publish(proposal, project) do
    case Client.call_optional(:publish_dreaming_skill, [
           project.salix_group_id,
           %{
             "proposal_id" => proposal.id,
             "tenant_id" => project_tenant_id(proposal.org_id),
             "skill_id" => proposal.skill_name,
             "name" => proposal.skill_name,
             "description" => proposal.skill_description,
             "body" => proposal.skill_body
           }
         ]) do
      {:ok, status} when status in ["distributed", "skipped_conflict"] ->
        %{"status" => status}

      other ->
        Logger.warning("dreaming skill not delivered", reason: inspect(other))
        %{"status" => "error", "reason" => "delivery_failed"}
    end
  end

  defp retract(%DreamingSkillProposal{} = proposal) do
    Enum.each(proposal.target_project_ids, fn target_id ->
      case proposal.delivery_results[target_id] do
        %{"status" => status} when status in ["skipped_conflict", "revoked"] -> :ok
        _other -> retract_target(proposal.id, target_id)
      end
    end)

    reload(proposal)
  end

  # A target is retracted even when its delivery was never recorded: a Salix
  # write may have landed before its result was. Only this proposal's skill
  # is removed, so that is safe.
  defp retract_target(proposal_id, target_id) do
    Repo.transaction(
      fn ->
        with {:ok, %{status: "revoked"} = proposal} <- lock(proposal_id) do
          previous = proposal.delivery_results[target_id] || %{}

          outcome =
            case Repo.get(Project, target_id) do
              %Project{org_id: org_id, salix_group_id: group_id}
              when org_id == proposal.org_id and is_binary(group_id) and group_id != "" ->
                case Client.call_optional(:retract_dreaming_skill, [
                       group_id,
                       proposal.skill_name,
                       proposal.id
                     ]) do
                  {:ok, "revoked"} ->
                    %{"status" => "revoked"}

                  other ->
                    Logger.warning("dreaming skill not retracted", reason: inspect(other))
                    Map.put(previous, "reason", "revoke_failed")
                end

              _gone ->
                %{"status" => "revoked"}
            end

          put_result(proposal, target_id, Map.put_new(outcome, "status", "error"))
        end
      end,
      timeout: @delivery_timeout
    )
  end

  defp put_result(proposal, target_id, outcome) do
    outcome = Map.put(outcome, "at", DateTime.to_iso8601(SystemsClock.utc_now()))

    {1, _} =
      from(p in DreamingSkillProposal, where: p.id == ^proposal.id)
      |> Repo.update_all(
        set: [
          delivery_results: Map.put(proposal.delivery_results, target_id, outcome),
          updated_at: SystemsClock.timestamp(:utc_datetime_usec)
        ]
      )

    :ok
  end

  # ---------------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------------

  defp validate(org_id, attrs) do
    with {:ok, name} <- skill_name(attrs["skill_name"]),
         {:ok, description} <- description(attrs["skill_description"]),
         {:ok, body} <- body(attrs["skill_body"]),
         {:ok, targets} <- targets(org_id, attrs["target_project_ids"]),
         {:ok, evidence} <- evidence(attrs["evidence_refs"]),
         {:ok, window_key} <- window_key(attrs["source_window_key"]) do
      {:ok,
       %{
         skill_name: name,
         skill_description: description,
         skill_body: body,
         target_project_ids: targets,
         evidence_refs: evidence,
         source_window_key: window_key
       }}
    end
  end

  defp skill_name(name) when is_binary(name) do
    name = String.trim(name)
    if Regex.match?(@name, name), do: {:ok, name}, else: {:error, :invalid_skill_name}
  end

  defp skill_name(_name), do: {:error, :invalid_skill_name}

  defp description(nil), do: {:ok, ""}

  defp description(text) when is_binary(text) do
    text = String.trim(text)

    if String.valid?(text) and String.length(text) <= @max_description,
      do: {:ok, text},
      else: {:error, :invalid_skill_description}
  end

  defp description(_text), do: {:error, :invalid_skill_description}

  # The body is the Skill's Markdown text only. Its frontmatter is built in
  # Salix from the name and description, so a proposal cannot set any other
  # Skill field.
  defp body(text) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" or not String.valid?(trimmed) -> {:error, :invalid_skill_body}
      byte_size(trimmed) > @max_body_bytes -> {:error, :invalid_skill_body}
      String.starts_with?(trimmed, "---") -> {:error, :invalid_skill_body}
      true -> {:ok, trimmed}
    end
  end

  defp body(_text), do: {:error, :invalid_skill_body}

  # Each target must be an active `"standard"` Swarm of the Organization.
  defp targets(org_id, ids) when is_list(ids) and ids != [] and length(ids) <= @max_targets do
    with {:ok, ids} <- cast_ids(ids) do
      ids = Enum.uniq(ids)

      eligible =
        from(p in Project,
          where:
            p.id in ^ids and p.org_id == ^org_id and p.kind == "standard" and
              is_nil(p.archived_at),
          select: p.id
        )
        |> Repo.all()
        |> MapSet.new()

      if Enum.all?(ids, &MapSet.member?(eligible, &1)),
        do: {:ok, ids},
        else: {:error, :invalid_targets}
    end
  end

  defp targets(_org_id, _ids), do: {:error, :invalid_targets}

  defp cast_ids(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case cast_id(id) do
        {:ok, uuid} -> {:cont, {:ok, acc ++ [uuid]}}
        {:error, _reason} -> {:halt, {:error, :invalid_targets}}
      end
    end)
  end

  defp eligible_target(org_id, target_id) do
    case Repo.get(Project, target_id) do
      %Project{org_id: ^org_id, kind: "standard", archived_at: nil, salix_group_id: group_id} =
          project
      when is_binary(group_id) and group_id != "" ->
        {:ok, project}

      _other ->
        :error
    end
  end

  # Only references to the hits: a small set of keys with short scalar values.
  defp evidence(nil), do: {:ok, []}

  defp evidence(refs) when is_list(refs) and length(refs) <= @max_evidence do
    if Enum.all?(refs, &evidence_ref?/1),
      do: {:ok, Enum.map(refs, &Map.new(&1, fn {key, value} -> {to_string(key), value} end))},
      else: {:error, :invalid_evidence_refs}
  end

  defp evidence(_refs), do: {:error, :invalid_evidence_refs}

  defp evidence_ref?(ref) when is_map(ref) and map_size(ref) > 0 do
    Enum.all?(ref, fn {key, value} ->
      key = to_string(key)
      key in @evidence_keys and evidence_value?(key, value)
    end)
  end

  defp evidence_ref?(_ref), do: false

  # `occurred_at` is a time: an ISO 8601 timestamp or a Unix time.
  defp evidence_value?("occurred_at", value) when is_integer(value), do: value >= 0

  defp evidence_value?("occurred_at", value) when is_binary(value),
    do: match?({:ok, _datetime, _offset}, DateTime.from_iso8601(value))

  defp evidence_value?("occurred_at", _value), do: false
  defp evidence_value?("score", value), do: is_number(value)
  defp evidence_value?(_key, value) when is_integer(value), do: true

  defp evidence_value?(_key, value) when is_binary(value),
    do: byte_size(value) <= @max_evidence_value and Regex.match?(@evidence_id, value)

  defp evidence_value?(_key, _value), do: false

  defp window_key(nil), do: {:ok, nil}

  defp window_key(key) when is_binary(key) do
    case String.trim(key) do
      "" -> {:ok, nil}
      key when byte_size(key) <= @max_window_key -> {:ok, key}
      _long -> {:error, :invalid_source_window_key}
    end
  end

  defp window_key(_key), do: {:error, :invalid_source_window_key}

  # ---------------------------------------------------------------------------
  # Rows
  # ---------------------------------------------------------------------------

  # One proposal per `source_window_key` in an Organization: a second insert
  # with the same key returns the first.
  defp insert(org, user, fields, opts) do
    attrs = Map.merge(fields, %{org_id: org.id, created_by_user_id: user.id})

    insert_opts =
      if fields.source_window_key,
        do: [
          on_conflict: :nothing,
          conflict_target:
            {:unsafe_fragment, "(org_id, source_window_key) WHERE source_window_key IS NOT NULL"}
        ],
        else: []

    case attrs |> DreamingSkillProposal.create_changeset() |> Repo.insert(insert_opts) do
      {:ok, proposal} ->
        # On a conflict nothing was inserted: the row with the key is the first.
        case fields.source_window_key &&
               Repo.get_by!(DreamingSkillProposal,
                 org_id: org.id,
                 source_window_key: fields.source_window_key
               ) do
          %DreamingSkillProposal{id: id} = existing when id != proposal.id ->
            {existing, :existing}

          _inserted ->
            audit(proposal, user, "create", opts)
            {proposal, :created}
        end

      {:error, changeset} ->
        Repo.rollback({:invalid, changeset})
    end
  end

  defp fetch(org_id, proposal_id) do
    with {:ok, id} <- cast_id(proposal_id),
         %DreamingSkillProposal{} = proposal <-
           Repo.get_by(DreamingSkillProposal, id: id, org_id: org_id) do
      {:ok, proposal}
    else
      _ -> {:error, :not_found}
    end
  end

  defp lock(proposal_id) do
    from(p in DreamingSkillProposal, where: p.id == ^proposal_id, lock: "FOR UPDATE")
    |> Repo.one()
    |> case do
      %DreamingSkillProposal{} = proposal -> {:ok, proposal}
      nil -> {:error, :not_found}
    end
  end

  defp reload(proposal), do: Repo.get!(DreamingSkillProposal, proposal.id)

  # The actor must be an owner of an active Organization and an active user,
  # read now. `lock?` holds `FOR SHARE` on the membership until the
  # transaction ends.
  defp live_owner(org_id, user_id, lock?) do
    with {:ok, user_id} <- cast_id(user_id) do
      from(m in OrgMembership,
        join: u in User,
        on: u.id == m.user_id,
        join: o in Organization,
        on: o.id == m.org_id,
        where:
          m.org_id == ^org_id and m.user_id == ^user_id and m.role == "owner" and
            u.status == "active" and o.status == "active",
        select: u
      )
      |> then(&if(lock?, do: lock(&1, "FOR SHARE"), else: &1))
      |> Repo.one()
      |> case do
        %User{} = user -> {:ok, user}
        nil -> {:error, :org_owner_required}
      end
    else
      _invalid -> {:error, :org_owner_required}
    end
  end

  defp project_tenant_id(org_id) do
    case Repo.get(Organization, org_id) do
      %Organization{salix_tenant_id: tenant_id} when is_binary(tenant_id) -> tenant_id
      _none -> ""
    end
  end

  defp cxo_swarm(org_id) do
    with %Organization{salix_tenant_id: tenant_id} when is_binary(tenant_id) and tenant_id != "" <-
           Repo.get(Organization, org_id),
         %Project{salix_group_id: group_id} = project when is_binary(group_id) and group_id != "" <-
           Repo.one(
             from(p in Project,
               where: p.org_id == ^org_id and p.kind == "cxo" and is_nil(p.archived_at)
             )
           ) do
      {:ok, project, tenant_id}
    else
      _none -> {:skip, :no_cxo_swarm}
    end
  end

  defp target_names(_org_id, []), do: %{}

  defp target_names(org_id, ids) do
    from(p in Project,
      where: p.org_id == ^org_id and p.id in ^Enum.uniq(ids),
      select: {p.id, p.name}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp dto(proposal, names \\ nil) do
    names = names || target_names(proposal.org_id, proposal.target_project_ids)

    %{
      "id" => proposal.id,
      "status" => proposal.status,
      "skill_name" => proposal.skill_name,
      "skill_description" => proposal.skill_description,
      "skill_body" => proposal.skill_body,
      "source" => @source,
      "targets" =>
        Enum.map(proposal.target_project_ids, fn id ->
          %{
            "project_id" => id,
            "name" => Map.get(names, id),
            "delivery" => proposal.delivery_results[id]
          }
        end),
      "evidence_refs" => proposal.evidence_refs,
      "source_window_key" => proposal.source_window_key,
      "created_by_user_id" => proposal.created_by_user_id,
      "decided_by_user_id" => proposal.decided_by_user_id,
      "decided_at" => proposal.decided_at,
      "revoked_by_user_id" => proposal.revoked_by_user_id,
      "revoked_at" => proposal.revoked_at,
      "created_at" => proposal.created_at
    }
  end

  # ---------------------------------------------------------------------------
  # Audit
  # ---------------------------------------------------------------------------

  # The rows name the proposal and nothing of its Skill or evidence. When the
  # Organization has a `"cxo"` Swarm, the rows carry its id, so the audit
  # trail hides them from everyone who cannot see that Swarm.
  defp audit(proposal, user, action, opts) do
    _ =
      Observability.record_audit(%{
        org_id: proposal.org_id,
        actor_type: "user",
        actor_user_id: user.id,
        actor_label: user.email,
        action: "dreaming_skill_proposal." <> action,
        resource_type: "dreaming_skill_proposal",
        resource_id: proposal.id,
        result: "ok",
        request_id: Keyword.get(opts, :request_id),
        metadata: audit_metadata(proposal.org_id, opts)
      })

    :ok
  end

  defp denied(org, user_id, action, proposal_id, opts) do
    with {:ok, user_id} <- cast_id(user_id),
         {:ok, _role} <- BridgeForTeams.Memberships.org_role(org.id, user_id) do
      _ =
        Observability.record_write_attempt(%{
          org_id: org.id,
          actor_type: "user",
          actor_user_id: user_id,
          action: "dreaming_skill_proposal." <> action,
          resource_type: "dreaming_skill_proposal",
          resource_id: proposal_id,
          result: "denied",
          reason: :org_owner_required,
          request_id: Keyword.get(opts, :request_id),
          metadata: audit_metadata(org.id, opts)
        })
    end

    :ok
  end

  defp audit_metadata(org_id, opts) do
    base = %{"via" => Keyword.get(opts, :via, "api")}

    case cxo_swarm(org_id) do
      {:ok, cxo, _tenant_id} -> Map.put(base, "project_id", cxo.id)
      _none -> base
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp cast_id(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :not_found}
    end
  end

  defp cast_id(_value), do: {:error, :not_found}

  defp bounded_int(value, default, min, max) do
    case value do
      value when is_integer(value) ->
        value |> max(min) |> min(max)

      value when is_binary(value) ->
        case Integer.parse(value) do
          {int, ""} -> int |> max(min) |> min(max)
          _ -> default
        end

      _ ->
        default
    end
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
