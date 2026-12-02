defmodule Comma.CftPersonalHandoff do
  @moduledoc """
  A Task Request from a Comma for Teams organization's Group to the asking
  member's own personal Comma (`kind: "personal_link"`).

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

  alias Comma.Data.{TaskRequest, Workspace}
  alias Comma.Ports.CftBridge
  alias Comma.Repo

  @kind "personal_link"

  @refusals [
    :cft_to_personal_disabled,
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

  @doc "Reasons a live check refuses."
  def refusals, do: @refusals

  @doc "Whether a refusal may be lifted by reading again later."
  def transient?(reason), do: reason in @transient

  @doc "Whether new requests may be made (the release switch)."
  def enabled?,
    do: SystemsRuntime.get_env(:comma_core, :cft_to_personal_handoff_enabled, false) == true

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
    if enabled?() do
      {:error, :cft_to_personal_handoff_enabled}
    else
      unfinished =
        from(r in TaskRequest,
          where:
            fragment("?->>'cft_kind' = ?", r.source, @kind) and
              fragment("?->>'cft_origin' = 'true'", r.source) and
              (r.status == "pending" or
                 (r.status == "accepted" and
                    (is_nil(r.cft_reply_status) or
                       r.cft_reply_status in ["pending_review", "publishing"]))),
          select: count()
        )
        |> Repo.one()

      in_flight =
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.CftPersonalReplies" and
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
  def cft_personal?(%{"cft_origin" => true, "cft_kind" => @kind}), do: true
  def cft_personal?(_other), do: false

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
      "cft_recipient_bft_user_id" => sender.bft_user_id,
      "cft_recipient_membership_id" => sender.membership_id,
      "cft_recipient_personal_link_version" => sender.personal_link_version,
      "cft_origin_message_ref" => origin_ref,
      "cft_origin_thread_id" => origin_thread_id,
      "cft_audience_scope" => "internal_only"
    })
  end

  @doc """
  The five live checks for a request (`%TaskRequest{}`) to the active
  standard Workspace of its owner. `:ok` or `{:error, reason}`: one of
  `refusals/0`, `:bft_subsystem_unavailable` or `:not_found`.
  """
  def verify_request(%TaskRequest{workspace_id: workspace_id, source: source}) do
    case Repo.get(Workspace, workspace_id) do
      %Workspace{kind: "standard", status: "active", org_id: nil, owner_user_id: owner} ->
        verify(source, owner)

      _other ->
        {:error, :not_found}
    end
  end

  @doc "The live checks for a `source` snapshot and the recipient Comma account."
  def verify(%{"cft_origin" => true, "cft_kind" => @kind} = source, comma_user_id)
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

  def verify(_source, _comma_user_id), do: {:error, :not_found}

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
