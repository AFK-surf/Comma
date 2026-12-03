defmodule Comma.CftPersonalHandoff do
  @moduledoc """
  A Task Request from a Comma for Teams organization's Group to the asking
  member's own personal Comma (`kind: "personal_link"`), or to the personal
  Comma of a colleague in the same organization through the Task Request
  Grant that colleague gave the member's personal Comma account
  (`kind: "personal_link_grant"`, see below).

  The request is an own request of the member's personal Comma account in
  its standard Workspace (`org_id: nil`). Its `source` says where it was
  asked (`cft_origin: true`, the organization, the Agent Swarm and the chat
  message) and keeps the personal link snapshot of the recipient
  (`cft_recipient_membership_id`, `cft_recipient_personal_link_version`).

  Threat: company chat content reaching a Comma account that is no longer
  the member's (unlinked, member left, account deleted or stopped), a member
  who lost the Agent Swarm, or a reply going to a conversation that people
  outside the organization read. The authority is BridgeForTeams
  (`Comma.Ports.CftBridge`, read live, nothing cached) for the organization,
  the membership, the personal link, the project role and the audience; and
  Comma for its own account and the chat link. `verify_request/1` runs all
  checks when the request is sent, when the owner accepts it and when its
  reply is published; any failure refuses (fail closed):

    1. the organization allows it (`allow_cft_to_personal`);
    2. the snapshot `(org_id, membership_id, personal_link_version,
       comma_user_id)` still holds (`verify_personal_recipient/1`): the
       organization and the member's user are active and the link is the
       same;
    3. the Comma account is active;
    4. the member still has a role in the Agent Swarm (`personal_project_role/3`);
    5. the conversation is `:internal_only` (`personal_conversation_audience/2`;
       `:unknown` is `:audience_unknown`, which may be read again later);
    6. when the organization knew the asker only through their privately
       confirmed chat link (`cft_provider_link_id`), that link is still active
       and confirmed;
    7. the chat message has a thread to answer in (Slack `channel_id` with
       `thread_ts` or `message_ts`; Feishu and Lark `chat_id` with
       `root_message_id` or `message_id`): a reply never goes to a channel's
       top level.

  ## A colleague's personal Comma

  A colleague's personal Comma is a target only through an active
  personal-domain grant (`org_id: nil`, a `standard` Workspace) whose
  grantee is the asking member's personal Comma account and whose Workspace
  owner is the personal link of another active member of the same
  organization (`CftBridge.list_org_personal_link_members/2`, read from the
  organization: Comma never names an account of its own to it). A grant from anyone
  else (a private friend, a member of another organization, an unlinked
  colleague) is never listed in the organization's chat and never sent to.
  The organization's chat sees the colleague's name in the organization and
  an opaque `target_ref` (`personal_link_grant:<grant_id>`), never the
  personal account's email or Workspace name. The request is the grant's
  (`grant_id`), from the member's personal Comma account, with the
  snapshot also naming the asking member (`cft_sender_membership_id`), the
  colleague (`cft_recipient_*`) and the grant (`cft_grant_id`). The grant's
  `auto_accept` does not apply: the colleague reviews each one. The live
  checks are the ones above for the colleague as the recipient (the Agent
  Swarm role is the asking member's), plus:

    8. the asking member is still the same member (`cft_sender_membership_id`)
       with the same personal link (`cft_sender_personal_link_version`) to the
       sending Comma account, which is active (`:sender_inactive`);
    9. the grant is still active, the member's and the colleague's
       Workspace's (`:grant_revoked`): a revoked grant publishes nothing, and
       the owner's publish of a draft then suppresses it.

  New requests also need the release switch
  (`:comma_core, :cft_to_personal_handoff_enabled`, off in prod until every
  Comma node runs this release). A release from before would write such a
  request's first report to `task_reply`: roll back past this release only
  with the switch off and `rollback_check/0` answering `:ok`.

  What the owner's Router reports is a draft, never the request's
  `task_reply`: `cft_reply_draft` with `cft_reply_status`
  (`pending_review`, `publishing`, `publish_uncertain`, `published`,
  `published_confirmed`, `suppressed`). Only the owner publishes it to the chat message, or
  suppresses it while nothing has gone out.
  """

  import Ecto.Query

  alias Comma.Data.{TaskRequest, TaskRequestGrant, Workspace}
  alias Comma.Ports.CftBridge
  alias Comma.Repo

  @kind "personal_link"
  @colleague_kind "personal_link_grant"
  @kinds [@kind, @colleague_kind]
  # One page of grants (`Comma.TaskRequests`).
  @grant_limit 100
  # Pages of an organization's members with a personal link (200 each).
  @link_pages 10

  @refusals [
    :cft_to_personal_disabled,
    :sender_inactive,
    :grant_revoked,
    :stale_personal_link,
    :recipient_inactive,
    :swarm_access_revoked,
    :external_audience_forbidden,
    :audience_unknown,
    :chat_link_revoked,
    :origin_thread_unknown
  ]

  # Refusals a later read may lift; every other one is a decision.
  @transient [:audience_unknown, :bft_subsystem_unavailable]

  @doc "The target kind of a member's own personal Comma."
  def kind, do: @kind

  @doc "The target kind of a colleague's personal Comma, through their grant."
  def colleague_kind, do: @colleague_kind

  @doc "Reasons a live check refuses."
  def refusals, do: @refusals

  @doc "Whether a refusal may be lifted by reading again later."
  def transient?(reason), do: reason in @transient

  @doc "Whether new requests may be made (the release switch)."
  def enabled?,
    do: SystemsRuntime.get_env(:comma_core, :cft_to_personal_handoff_enabled, false) == true

  @doc """
  Whether new requests to a colleague's personal Comma may be made: the
  release switch and its own (`:comma_core,
  :cft_to_personal_colleague_handoff_enabled`, off in prod until every Comma
  node runs a release that knows them; a release with only the member's own
  personal Comma would take such a request for a plain grant's).
  """
  def colleague_enabled?,
    do:
      enabled?() and
        SystemsRuntime.get_env(:comma_core, :cft_to_personal_colleague_handoff_enabled, false) ==
          true

  @doc """
  Whether rolling back to a release without colleagues' personal Comma is
  safe: `:ok` only while their switch is off and no such request is
  unfinished or has a delivery queued or running (as `rollback_check/0`);
  else `{:error, :cft_to_personal_colleague_handoff_enabled}`,
  `{:error, {:unfinished_requests, count}}` or
  `{:error, {:in_flight_replies, count}}`. An operator check.
  """
  def colleague_rollback_check do
    if colleague_enabled?(),
      do: {:error, :cft_to_personal_colleague_handoff_enabled},
      else: open_requests([@colleague_kind])
  end

  @doc """
  Whether rolling back past this release is safe: `:ok` only while the
  release switch is off, no request to a personal Comma is unfinished
  (`pending`, or `accepted` with its reply not yet drafted, in review or
  waiting to go out) and no delivery of one is queued or running; else
  `{:error, :cft_to_personal_handoff_enabled}`,
  `{:error, {:unfinished_requests, count}}` or
  `{:error, {:in_flight_replies, count}}`. A reply left `publish_uncertain`
  does not hold a rollback: its `reported_at` keeps a release from before
  from writing `task_reply`, and nothing sends it again. An operator check:
  it reads the requests table and the queue once.
  """
  def rollback_check do
    if enabled?(),
      do: {:error, :cft_to_personal_handoff_enabled},
      else: open_requests(@kinds)
  end

  defp open_requests(kinds) do
    open =
      from(r in TaskRequest,
        where:
          fragment("?->>'cft_kind'", r.source) in ^kinds and
            fragment("?->>'cft_origin' = 'true'", r.source) and
            (r.status == "pending" or
               (r.status == "accepted" and
                  (is_nil(r.cft_reply_status) or
                     r.cft_reply_status in ["pending_review", "publishing"])))
      )

    unfinished = Repo.one(from(r in open, select: count()))

    in_flight =
      from(j in Oban.Job,
        join: r in TaskRequest,
        on: r.id == fragment("?->>'request_id'", j.args),
        where:
          j.worker == "CommaWeb.CftPersonalReplies" and
            fragment("?->>'cft_kind'", r.source) in ^kinds and
            (j.state in ["available", "scheduled", "retryable"] or
               (j.state == "executing" and j.attempted_at > ^orphaned_before())),
        select: count()
      )
      |> Repo.one()

    cond do
      unfinished > 0 -> {:error, {:unfinished_requests, unfinished}}
      in_flight > 0 -> {:error, {:in_flight_replies, in_flight}}
      true -> :ok
    end
  end

  defp orphaned_before,
    do: DateTime.add(SystemsClock.utc_now(), -5 * 60_000, :millisecond)

  @doc """
  Where a request's reply goes, for its owner to tell two chats apart:
  `provider`, the chat and the thread (provider ids, no content).
  """
  def destination(%{"provider" => provider} = source) do
    context = source["context"] || %{}

    case anchor(provider, context) do
      {:ok, chat, thread} -> %{"provider" => provider, "chat_id" => chat, "thread_id" => thread}
      :error -> %{"provider" => provider, "chat_id" => nil, "thread_id" => nil}
    end
  end

  def destination(_source), do: nil

  @doc "The chat and thread a reply answers in: `{:ok, chat, thread}` or `:error`."
  def anchor("slack", context),
    do: chat_thread(context["channel_id"], present(context["thread_ts"]) || context["message_ts"])

  def anchor(provider, context) when provider in ["feishu", "lark"],
    do:
      chat_thread(
        context["chat_id"],
        present(context["root_message_id"]) || context["message_id"]
      )

  def anchor(_provider, _context), do: :error

  defp chat_thread(chat, thread) do
    if present(chat) && present(thread), do: {:ok, chat, thread}, else: :error
  end

  defp present(value) when is_binary(value), do: if(String.trim(value) != "", do: value)
  defp present(_value), do: nil

  @doc "Whether a request (or its `source`) came from an organization to a personal Comma."
  def cft_personal?(%TaskRequest{source: source}), do: cft_personal?(source)
  def cft_personal?(%{"cft_origin" => true, "cft_kind" => kind}) when kind in @kinds, do: true
  def cft_personal?(_other), do: false

  @doc "Whether a request (or its `source`) went to a colleague's personal Comma."
  def colleague?(%TaskRequest{source: source}), do: colleague?(source)
  def colleague?(%{"cft_origin" => true, "cft_kind" => @colleague_kind}), do: true
  def colleague?(_other), do: false

  @doc """
  The `source` of a request from the chat message `source` (`group_id`,
  `provider`, `message_id`, `context`) by `sender`, the member
  `CftBridge.resolve_personal_sender/1` resolved.
  """
  def snapshot(source, sender, origin_ref, origin_thread_id, provider_link_id \\ nil)
      when is_map(source) do
    Map.merge(source, %{
      "cft_provider_link_id" => provider_link_id,
      "cft_origin" => true,
      "cft_kind" => @kind,
      "cft_org_id" => sender.org_id,
      "cft_org_name" => sender.org_name,
      "cft_project_id" => sender.project_id,
      "cft_swarm_name" => sender.swarm_name,
      "cft_sender_bft_user_id" => sender.bft_user_id,
      "cft_sender_membership_id" => sender.membership_id,
      "cft_sender_personal_link_version" => sender.personal_link_version,
      "cft_recipient_bft_user_id" => sender.bft_user_id,
      "cft_recipient_membership_id" => sender.membership_id,
      "cft_recipient_personal_link_version" => sender.personal_link_version,
      "cft_origin_message_ref" => origin_ref,
      "cft_origin_thread_id" => origin_thread_id,
      "cft_audience_scope" => "internal_only"
    })
  end

  @doc """
  The `source` of a request to the colleague `target` (`colleague_target/2`)
  through their grant, by the member `sender`.
  """
  def colleague_snapshot(source, sender, target, origin_ref, origin_thread_id, provider_link_id)
      when is_map(source) do
    source
    |> snapshot(sender, origin_ref, origin_thread_id, provider_link_id)
    |> Map.merge(%{
      "cft_kind" => @colleague_kind,
      "cft_recipient_bft_user_id" => target.bft_user_id,
      "cft_recipient_membership_id" => target.membership_id,
      "cft_recipient_personal_link_version" => target.personal_link_version,
      "cft_grant_id" => target.grant_id
    })
  end

  @doc """
  The colleagues' personal Comma the member `sender` (`resolve_personal_sender`)
  reaches from the organization's chat: each active personal grant to their
  personal Comma account whose Workspace owner is another active member's
  personal link in the same organization. The organization's members are
  read first (at most #{@link_pages} pages), then one read of their grants
  (at most #{@grant_limit}). `[]` when the organization cannot be read.
  """
  def colleague_targets(%{personal_comma_user_id: account} = sender) when is_binary(account) do
    with {:ok, members} when map_size(members) > 0 <- colleagues(sender) do
      owners = Map.keys(members)

      from(g in TaskRequestGrant,
        join: w in Workspace,
        on: w.id == g.workspace_id,
        where:
          g.grantee_user_id == ^account and g.status == "active" and is_nil(g.org_id) and
            w.kind == "standard" and w.status == "active" and is_nil(w.org_id) and
            w.owner_user_id in ^owners and w.owner_user_id != ^account,
        order_by: [desc: g.accepted_at, desc: g.id],
        limit: @grant_limit,
        select: {g, w}
      )
      |> Repo.all()
      |> Enum.map(fn {grant, workspace} ->
        target(grant, workspace, members[workspace.owner_user_id])
      end)
    else
      _none_or_unread -> []
    end
  end

  def colleague_targets(_sender), do: []

  @doc """
  The colleague target of the grant `grant_id` for the member `sender`, as
  `colleague_targets/1` lists it: `{:ok, target}` or `{:error, :not_found}`
  (or `:bft_subsystem_unavailable`).
  """
  def colleague_target(%{personal_comma_user_id: account} = sender, grant_id)
      when is_binary(account) and is_binary(grant_id) do
    with {:ok, grant, workspace} <- active_grant(grant_id, account),
         true <- workspace.owner_user_id != account || {:error, :not_found},
         {:ok, members} <- colleagues(sender),
         %{} = member <- members[workspace.owner_user_id] || {:error, :not_found} do
      {:ok, target(grant, workspace, member)}
    end
  end

  def colleague_target(_sender, _grant_id), do: {:error, :not_found}

  defp target(grant, workspace, member) do
    %{
      grant_id: grant.id,
      workspace_id: workspace.id,
      recipient_user_id: workspace.owner_user_id,
      bft_user_id: member.bft_user_id,
      membership_id: member.membership_id,
      personal_link_version: member.personal_link_version,
      name: member[:name]
    }
  end

  # The other members of the sender's organization who have a personal link,
  # by that account: read from the organization page by page (at most 10
  # pages, `@link_pages`), so that no account of Comma's own (a private
  # friend's) is ever named to BridgeForTeams. A colleague past the last page
  # is not found (fail closed).
  defp colleagues(sender), do: colleagues(sender, nil, @link_pages, %{})

  defp colleagues(sender, cursor, pages, found) do
    case CftBridge.list_org_personal_link_members(sender.org_id, cursor) do
      {:ok, %{members: members, next: next}} when is_list(members) ->
        found =
          for %{comma_user_id: account, membership_id: membership} = member <- members,
              is_binary(account) and membership != sender.membership_id,
              into: found,
              do: {account, member}

        if is_binary(next) and pages > 1,
          do: colleagues(sender, next, pages - 1, found),
          else: {:ok, found}

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :bft_subsystem_unavailable}
    end
  end

  # An active personal-domain grant to `account`, on an active standard
  # Workspace.
  defp active_grant(grant_id, account) do
    case Repo.get(TaskRequestGrant, grant_id) do
      %TaskRequestGrant{status: "active", org_id: nil, grantee_user_id: ^account} = grant ->
        case Repo.get(Workspace, grant.workspace_id) do
          %Workspace{kind: "standard", status: "active", org_id: nil} = workspace ->
            {:ok, grant, workspace}

          _other ->
            {:error, :not_found}
        end

      _other ->
        {:error, :not_found}
    end
  end

  @doc """
  The live checks for a request (`%TaskRequest{}`) to the active
  standard Workspace of its owner. `:ok` or `{:error, reason}`: one of
  `refusals/0`, `:bft_subsystem_unavailable` or `:not_found`.
  """
  def verify_request(%TaskRequest{workspace_id: workspace_id, source: source} = request) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{kind: "standard", status: "active", org_id: nil, owner_user_id: owner} ->
        verify(source, owner,
          sender: request.sender_user_id,
          grant_id: request.grant_id,
          workspace_id: workspace_id
        )

      _other ->
        {:error, :not_found}
    end
  end

  @doc """
  The live checks for a `source` snapshot and the recipient Comma account.
  For a colleague's personal Comma `opts` name the sending Comma account
  (`sender`), the grant (`grant_id`) and the Workspace (`workspace_id`).
  """
  def verify(source, comma_user_id, opts \\ [])

  def verify(%{"cft_origin" => true, "cft_kind" => @kind} = source, comma_user_id, _opts)
      when is_binary(comma_user_id) do
    org_id = source["cft_org_id"]

    with :ok <- thread(source),
         :ok <- chat_link(source["cft_provider_link_id"]),
         {:ok, member} <- recipient(source, org_id, comma_user_id),
         true <- member[:allow_cft_to_personal] == true || {:error, :cft_to_personal_disabled},
         :ok <- comma_account_active(comma_user_id),
         :ok <- swarm_role(org_id, source["cft_project_id"], member[:bft_user_id]),
         :ok <- audience(org_id, source) do
      :ok
    end
  end

  def verify(%{"cft_origin" => true, "cft_kind" => @colleague_kind} = source, comma_user_id, opts)
      when is_binary(comma_user_id) do
    org_id = source["cft_org_id"]
    sender_bft_user_id = source["cft_sender_bft_user_id"]

    with :ok <- thread(source),
         :ok <- chat_link(source["cft_provider_link_id"]),
         :ok <- grant(source, comma_user_id, opts),
         {:ok, member} <- recipient(source, org_id, comma_user_id),
         true <- member[:allow_cft_to_personal] == true || {:error, :cft_to_personal_disabled},
         :ok <- comma_account_active(comma_user_id),
         :ok <- sender(org_id, source, opts[:sender]),
         :ok <- swarm_role(org_id, source["cft_project_id"], sender_bft_user_id),
         :ok <- audience(org_id, source) do
      :ok
    end
  end

  def verify(_source, _comma_user_id, _opts), do: {:error, :not_found}

  # The grant the snapshot names is the request's, still active, from the
  # recipient's Workspace to the sending account.
  defp grant(source, recipient, opts) do
    grant_id = source["cft_grant_id"]
    sender = opts[:sender]

    with true <- is_binary(grant_id) and grant_id == opts[:grant_id] and is_binary(sender),
         {:ok, _grant, %Workspace{owner_user_id: ^recipient} = workspace} <-
           active_grant(grant_id, sender),
         true <- workspace.id == opts[:workspace_id] do
      :ok
    else
      _revoked_or_other -> {:error, :grant_revoked}
    end
  end

  # The asking member is still the member the request named, their personal
  # link still the sending account, and that account active.
  defp sender(org_id, source, account) when is_binary(account) do
    case CftBridge.personal_member_context(org_id, source["cft_sender_bft_user_id"]) do
      {:ok,
       %{membership_id: membership, personal_comma_user_id: ^account, personal_link_version: v}} ->
        if membership == source["cft_sender_membership_id"] and
             v == source["cft_sender_personal_link_version"] and
             comma_account_active(account) == :ok,
           do: :ok,
           else: {:error, :sender_inactive}

      {:error, :bft_subsystem_unavailable} = unavailable ->
        unavailable

      _gone_or_unlinked ->
        {:error, :sender_inactive}
    end
  end

  defp sender(_org_id, _source, _account), do: {:error, :sender_inactive}

  defp thread(source) do
    case anchor(source["provider"], source["context"] || %{}) do
      {:ok, _chat, _thread} -> :ok
      :error -> {:error, :origin_thread_unknown}
    end
  end

  # The organization knew the asker only through this chat link: it must
  # still be active and confirmed privately (`Comma.ProviderUserLinks`).
  defp chat_link(nil), do: :ok

  defp chat_link(id) do
    case Repo.get(Comma.Data.ProviderUserLink, id) do
      %{status: "active", confirmed_privately_at: %DateTime{}} -> :ok
      _gone_or_unconfirmed -> {:error, :chat_link_revoked}
    end
  end

  defp recipient(source, org_id, comma_user_id) do
    case CftBridge.verify_personal_recipient(%{
           org_id: org_id,
           membership_id: source["cft_recipient_membership_id"],
           personal_link_version: source["cft_recipient_personal_link_version"],
           comma_user_id: comma_user_id
         }) do
      {:ok, %{} = member} -> {:ok, member}
      {:error, :bft_subsystem_unavailable} = unavailable -> unavailable
      {:error, _stale_or_invalid} -> {:error, :stale_personal_link}
      _other -> {:error, :bft_subsystem_unavailable}
    end
  end

  # The account was deleted or stopped in Comma, possibly before the
  # organization heard of it.
  defp comma_account_active(comma_user_id) do
    case Repo.get(Comma.Accounts.User, comma_user_id) do
      %{status: "active", deleted_at: nil} -> :ok
      _other -> {:error, :recipient_inactive}
    end
  end

  defp swarm_role(org_id, project_id, bft_user_id)
       when is_binary(project_id) and is_binary(bft_user_id) do
    case CftBridge.personal_project_role(org_id, project_id, bft_user_id) do
      {:ok, role} when is_binary(role) -> :ok
      {:error, :bft_subsystem_unavailable} = unavailable -> unavailable
      _forbidden_or_gone -> {:error, :swarm_access_revoked}
    end
  end

  defp swarm_role(_org_id, _project_id, _bft_user_id), do: {:error, :swarm_access_revoked}

  defp audience(org_id, source) do
    case CftBridge.personal_conversation_audience(org_id, %{
           group_id: source["group_id"],
           connect_id: get_in(source, ["context", "connect_id"]),
           origin_message_ref: source["cft_origin_message_ref"],
           origin_thread_id: source["cft_origin_thread_id"]
         }) do
      :internal_only -> :ok
      :unknown -> {:error, :audience_unknown}
      {:error, :bft_subsystem_unavailable} = unavailable -> unavailable
      :external_or_mixed -> {:error, :external_audience_forbidden}
      _unreadable -> {:error, :audience_unknown}
    end
  end
end
