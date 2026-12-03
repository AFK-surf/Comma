defmodule CommaWeb.CftPersonalReplies do
  @moduledoc """
  Publishes the reply the owner of a personal Comma approved for a Task
  Request their organization sent there (`Comma.CftPersonalHandoff`) to the
  chat message it was asked in.

  `publish/5` (the owner's full session) runs the live checks, freezes the
  words, moves the reply to `publishing` and queues one job per request in
  the same transaction. While it is `publishing` nothing has gone out: the
  job runs the live checks again (a decision, such as the organization, the
  link, the member or the chat, suppresses the reply; an unread audience or
  an unavailable BridgeForTeams or connect is retried, and after the last
  attempt the reply goes back to `pending_review`, same words).

  The write is at most once. The reply becomes `publish_uncertain` before
  it starts, and `published` only when the provider confirms it. A write
  that fails, raises, times out or dies with its node leaves it
  `publish_uncertain`: it may be in the chat, so Comma never sends it
  again, the owner cannot say it stayed private (no suppress), and a later
  refusal changes nothing. The owner, having looked, closes it as posted
  (`confirm_posted`: `published_confirmed`, nothing sent and nothing told to
  the organization), once no job of it may still be writing
  (`in_flight?/1`); words that never arrived they post themselves. Every
  write carries `cft-personal-reply:<id>` (Slack message metadata; Feishu
  and Lark derive their uuid from it).

  It posts the frozen words as they are, with no Agent between, as the
  connect's bot in the chat message's thread, never at a channel's top level
  (Slack, Feishu, Lark): no request text and no Comma link. Once
  `published`, and while the request still stands (the live checks run
  again), the Agent Swarm's Router gets it as context without a round
  (`no_wake`), from "the member who asked" (or, for a colleague's personal
  Comma, "the colleague a member asked"): nothing of the personal account
  (its name or email) goes into the organization's conversation. A lost
  append is made again by the next attempt.
  """
  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 5,
    unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]

  import Ecto.Query, only: [from: 2]

  # Five times `timeout/1`.
  @orphan_after_ms 5 * 60_000

  alias Comma.{CftPersonalHandoff, TaskRequests}
  alias Comma.Data.TaskRequest
  alias SalixIM.Ports.{FeishuDirectDelivery, LarkDirectDelivery, SlackConversationDelivery}
  alias SalixIM.ProviderConnects

  @doc "The owner publishes the draft (optionally edited, `content`) of their request."
  def publish(user, session, workspace_id, request_id, attrs) do
    TaskRequests.publish_cft_reply(
      user,
      session,
      workspace_id,
      request_id,
      attrs,
      fn request ->
        %{"request_id" => request.id} |> new() |> then(&Oban.insert(Comma.Oban, &1))
      end,
      &in_flight?/1
    )
  end

  @doc """
  Whether a delivery of the request may still be writing: a job of it queued
  to run (available, scheduled, retryable) or running (executing) for less
  than five minutes. Oban stops a run after `timeout/1` (one minute); a job
  left `executing` longer lost its node, and no plugin of this queue rescues
  it (`Comma.ObanPlugins.OperationLifeline` takes only durable operations),
  so it no longer holds the owner back. One read of the queue, for an
  owner's click.
  """
  def in_flight?(request_id) do
    worker = inspect(__MODULE__)
    stale = DateTime.add(SystemsClock.utc_now(), -@orphan_after_ms, :millisecond)

    from(j in Oban.Job,
      where:
        j.worker == ^worker and
          fragment("?->>'request_id' = ?", j.args, ^request_id) and
          (j.state in ["available", "scheduled", "retryable"] or
             (j.state == "executing" and j.attempted_at > ^stale))
    )
    |> Comma.Repo.exists?()
  end

  @doc "The owner keeps the draft to themselves."
  def suppress(user, session, workspace_id, request_id),
    do: TaskRequests.suppress_cft_reply(user, session, workspace_id, request_id)

  @impl Oban.Worker
  def timeout(_job), do: 60_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"request_id" => id}, attempt: attempt, max_attempts: max}) do
    case Comma.Repo.get(TaskRequest, id) do
      %TaskRequest{cft_reply_status: "publishing"} = request ->
        deliver(request, attempt >= max)

      # Posted and kept: the Router may still lack it (an append again is the
      # same input, by its source id), but only while the request still
      # stands. A refusal since keeps it `published` and tells the Router
      # nothing; an unread one is read again.
      %TaskRequest{cft_reply_status: "published"} = request ->
        tell_swarm_router_if_standing(request)

      # `publish_uncertain` (it may be in the chat: only the owner sends it
      # again), `pending_review`, `suppressed`, gone.
      _settled ->
        :ok
    end
  end

  # Nothing has gone out while the reply is `publishing`: a refusal or a
  # failure here leaves the chat untouched.
  defp deliver(request, last?) do
    with :ok <- CftPersonalHandoff.verify_request(request),
         {:ok, destination} <- destination(request.source) do
      send_once(request, destination)
    else
      {:error, reason} ->
        if CftPersonalHandoff.transient?(reason) or reason == :connect_unavailable do
          retry_or_give_back(request, last?, reason)
        else
          _ = TaskRequests.settle_cft_reply(request, "publishing", "suppressed")
          :ok
        end
    end
  end

  # At most once. The reply is `publish_uncertain` before the write starts,
  # so a write that fails, raises, times out or dies with its node leaves it
  # there, never retried by itself (a lost answer may be a posted message,
  # and Feishu and Lark forget an `operation_ref` after an hour). Only a
  # write the provider confirms makes it `published`.
  defp send_once(request, destination) do
    case TaskRequests.begin_cft_reply_write(request) do
      {:ok, sending} ->
        case safely(fn ->
               write(destination, sending.cft_reply_published_content, operation_ref(sending))
             end) do
          {:ok, _posted} ->
            case TaskRequests.settle_cft_reply(sending, "publish_uncertain", "published") do
              {:ok, published} -> tell_swarm_router_if_standing(published)
              {:error, _settled_meanwhile} -> :ok
            end

          {:error, reason} ->
            {:cancel, {:cft_personal_reply_uncertain, reason}}
        end

      {:error, _settled_meanwhile} ->
        :ok
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    exception -> {:error, {:raised, exception.__struct__}}
  catch
    kind, _reason -> {:error, {:caught, kind}}
  end

  # After the last attempt the owner decides again; nothing was sent.
  defp retry_or_give_back(request, true, reason) do
    _ = TaskRequests.settle_cft_reply(request, "publishing", "pending_review")
    {:error, reason}
  end

  defp retry_or_give_back(_request, false, reason), do: {:error, reason}

  defp operation_ref(%TaskRequest{id: id}), do: "cft-personal-reply:" <> id

  # The thread a reply answers in (never a channel's top level) and its live
  # connect, read before anything is written.
  defp destination(%{"group_id" => group, "provider" => provider} = source) do
    context = source["context"] || %{}

    with {:ok, chat, thread} <- anchor(provider, context) do
      case ProviderConnects.get_active_connect_by_id(group, context["connect_id"], provider) do
        {:ok, connect} -> {:ok, {provider, connect, context, chat, thread}}
        _gone -> {:error, :connect_unavailable}
      end
    end
  end

  defp destination(_source), do: {:error, :origin_thread_unknown}

  defp anchor(provider, context) do
    case CftPersonalHandoff.anchor(provider, context) do
      {:ok, _chat, _thread} = anchor -> anchor
      :error -> {:error, :origin_thread_unknown}
    end
  end

  # The words as they are, as the connect's bot, in the thread.
  defp write({"slack", connect, _context, channel, thread}, text, operation_ref) do
    SlackConversationDelivery.post_message(
      connect["tenant_id"],
      connect,
      %{
        "channel" => channel,
        "thread_ts" => thread,
        "text" => text,
        "metadata" => %{
          "event_type" => "salix_conversation_delivery",
          "event_payload" => %{"operation_ref" => operation_ref}
        }
      },
      nil
    )
  end

  defp write({provider, connect, context, chat, message}, text, operation_ref)
       when provider in ["feishu", "lark"] do
    target = %{
      "chat_id" => chat,
      "chat_type" => context["chat_type"],
      "root_message_id" => message,
      "message_thread_id" => context["message_thread_id"]
    }

    port = if provider == "feishu", do: FeishuDirectDelivery, else: LarkDirectDelivery
    port.post_text(connect, target, text, %{"mode" => "none", "users" => []}, operation_ref)
  end

  defp write(_destination, _text, _operation_ref), do: {:error, :unsupported_cft_reply_provider}

  # A published reply reaches the Agent Swarm's Router only while the request
  # still stands, read now: right after the provider confirmed it (a grant
  # revoked while the write was out) and on every later append. A refusal
  # keeps it `published` and tells the Router nothing; an unread one is read
  # again by the next attempt, which never writes to the chat again.
  defp tell_swarm_router_if_standing(request) do
    case CftPersonalHandoff.verify_request(request) do
      :ok ->
        tell_swarm_router(request)

      {:error, reason} ->
        if CftPersonalHandoff.transient?(reason), do: {:error, reason}, else: :ok
    end
  end

  defp published_by(request) do
    if CftPersonalHandoff.colleague?(request),
      do:
        "The colleague a member asked here published, from their personal Comma, " <>
          "the result of that member's Task request ",
      else:
        "The member who asked here published, from their personal Comma, " <>
          "the result of their Task request "
  end

  defp tell_swarm_router(%TaskRequest{source: %{"group_id" => group}} = request) do
    case SalixIM.RouterConversationInput.append_provider_input(
           group,
           "cft-personal-reply:#{request.id}",
           %{
             content:
               published_by(request) <>
                 "(request #{request.id}) to this conversation. " <>
                 "They wrote it:\n<published-reply>\n#{request.cft_reply_published_content}\n" <>
                 "</published-reply>\n\nThis is context only, not a request.",
             name: "Comma",
             role: "user",
             no_wake: true
           },
           %{"provider" => "comma", "event_type" => "task_request"}
         ) do
      {:ok, _appended} -> :ok
      {:error, reason} -> {:error, {:cft_personal_reply_context, reason}}
    end
  end
end
