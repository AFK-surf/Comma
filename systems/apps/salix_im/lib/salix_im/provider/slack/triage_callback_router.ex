defmodule SalixIM.Provider.Slack.TriageCallbackRouter do
  @moduledoc """
  Routes explicit human commands and their continuations from verified Slack
  callbacks.

  Ambient channel messages are handed off to `SalixIM.GroupTriage.Slack` at the
  `ProviderHTTP` boundary. This router retains the explicit human command owner
  contract: a new command may establish the legacy owner, while a command
  addressed on a thread owned by another family uses a recipient-scoped command
  lane without rewriting that ambient owner.

  A thread this app already speaks in and a direct `@self` mention from another
  workspace app are the two exceptions for agent-authored callbacks. Group
  triage admits unmentioned bot roots but never a reply or a mention of this
  app, so without this lane another Slack app (a peer assistant, a relay)
  cannot reach the inbound agent by `@`-mentioning it or by replying in an
  ongoing thread. Both join a recipient-scoped `:command` lane without claiming
  `:legacy` or rewriting an existing ambient owner. They stay ordinary input:
  `ProviderHTTP` withholds command authority from every app-authored message,
  so relayed text cannot run a control command.

  A person can hand such a thread to another app (`settle_handoff/4`). Their
  message that addresses only that app's user records a pending handoff, and
  that app's next post that does not mention this app confirms it. From that
  post on, unmentioned replies reach neither the recipient lane nor group
  triage until a person mentions this app again.
  """

  alias SalixIM.Provider.Slack.{
    Addressee,
    API,
    InboundEvent,
    ThreadRouteOwner
  }

  alias SalixIM.SlackMessageMirror.Row
  alias SalixStore.SlackRouterThreadParticipations

  @bots_info_timeout_ms 2_000

  @doc "True only for an authoritative human app mention or App Home DM command callback."
  def human_command?(connect, envelope) when is_map(connect) and is_map(envelope) do
    event = envelope["event"] || %{}

    not InboundEvent.bot_authored?(event) and InboundEvent.admissible_human_message?(event) and
      (human_app_mention?(connect, event) or InboundEvent.direct_message?(event))
  end

  def human_command?(_connect, _envelope), do: false

  @doc "Selects and pins the command route without changing an existing ambient owner."
  def route_human_command(connect, envelope, deliver)
      when is_map(connect) and is_map(envelope) and is_function(deliver, 1) do
    if human_command?(connect, envelope) do
      case SystemsObservability.Trace.with_span(
             :salix_im_ingress,
             %{component: "salix_im", operation: "im_ingress_route"},
             fn -> select_human_command_route(connect, envelope) end
           ) do
        {:ok, route} -> deliver.(route)
        other -> other
      end
    else
      {:ok, {:ignored, :not_human_command}}
    end
  end

  def route_human_command(_connect, _envelope, _deliver),
    do: {:error, :slack_route_unavailable}

  @doc "Keeps ordinary human replies in a root command's recipient lane."
  def route_human_command_continuation(connect, envelope, continuation, ambient)
      when is_map(connect) and is_map(envelope) and is_function(continuation, 1) and
             is_function(ambient, 0) do
    if human_command_continuation_candidate?(connect, envelope) do
      continue_owned_thread(
        connect,
        envelope,
        continuation,
        ambient,
        &continue_legacy_command/2
      )
    else
      ambient.()
    end
  end

  def route_human_command_continuation(_connect, _envelope, _continuation, _ambient),
    do: {:error, :slack_route_unavailable}

  @doc """
  Routes another app's direct `@self` mention (top-level or thread reply) or
  unmentioned reply in a thread this app already speaks in.
  """
  def route_agent_thread_continuation(connect, envelope, continuation, ambient)
      when is_map(connect) and is_map(envelope) and is_function(continuation, 1) and
             is_function(ambient, 0) do
    cond do
      agent_direct_mention_candidate?(connect, envelope) ->
        route_agent_direct_mention(connect, envelope, continuation)

      agent_thread_continuation_candidate?(connect, envelope) ->
        continue_owned_thread(
          connect,
          envelope,
          continuation,
          ambient,
          &continue_pinned_command/2
        )

      true ->
        ambient.()
    end
  end

  def route_agent_thread_continuation(_connect, _envelope, _continuation, _ambient),
    do: {:error, :slack_route_unavailable}

  @doc """
  Read-only eligibility check for ambient group triage observation of a
  `:directed_elsewhere` Slack message.

  Skips thread replies where this Router participates, has left, or has yielded, and (when
  `check_owner?: true`, for provisioned connects) skips threads owned by another
  route family or whose owner lookup is unavailable.
  """
  def ambient_observation_eligible?(connect, envelope, opts \\ [])

  def ambient_observation_eligible?(connect, envelope, opts)
      when is_map(connect) and is_map(envelope) and is_list(opts) do
    event = envelope["event"] || %{}
    scope = command_scope(connect, envelope)
    check_owner? = Keyword.get(opts, :check_owner?, false)

    participation_ok? =
      not InboundEvent.thread_reply?(event) or
        match?(
          {:ok, %{status: status}} when status in [:not_participating, :unknown],
          SlackRouterThreadParticipations.lookup_state(participation_identity(connect, scope))
        )

    owner_ok? =
      if participation_ok? and check_owner? do
        ThreadRouteOwner.lookup(scope) in [:unbound, {:ok, :triage}]
      else
        participation_ok?
      end

    participation_ok? and owner_ok?
  end

  def ambient_observation_eligible?(_connect, _envelope, _opts), do: false

  @doc """
  Settles the handoff of a thread before any recipient or content rule drops
  the callback. A person's sole foreign addressee becomes the pending handoff
  of a thread this Router continues: one it participates in, or
  (`check_owner?`) one its legacy command owns. That addressee's app confirms
  the handoff with a later post that does not mention this app, whatever the
  post says and whomever it addresses. `task_thread` is the caller's Task
  binding answer, and a bound thread has no handoff. `{:ok, :yielded}` says
  this post confirmed the handoff, so the caller routes it no further;
  `{:ok, :continue}` leaves it to the rules below. A store, owner, or
  `bots.info` read that cannot answer is an error, so Slack retries the
  callback.
  """
  def settle_handoff(connect, envelope, task_thread, check_owner?) do
    event = envelope["event"] || %{}
    scope = command_scope(connect, envelope)
    identity = participation_identity(connect, scope)

    with true <- InboundEvent.thread_reply?(event),
         {:ok, ts_us} <- Row.slack_ts_micros(event["ts"]),
         step when step != :none <- handoff_step(connect, event),
         {:ok, false} <- task_thread,
         {:ok, state} <- SlackRouterThreadParticipations.lookup_state(identity) do
      case step do
        :reply -> confirm_reply(connect, event, identity, state, ts_us)
        {:address, id} -> record_address(scope, identity, state, id, ts_us, check_owner?)
      end
    end
    |> case do
      {:error, _reason} -> {:error, :slack_route_unavailable}
      {:ok, :yielded} -> {:ok, :yielded}
      _settled_or_no_handoff -> {:ok, :continue}
    end
  end

  # Only another app's own new post can confirm. A person who answers for
  # themselves takes nothing over, and a post that mentions this app asks it.
  defp handoff_step(connect, event) do
    case Addressee.sole_foreign_recipient(connect, event) do
      {:ok, recipient_id} ->
        {:address, recipient_id}

      :error ->
        reply? =
          InboundEvent.type(event) == "message" and InboundEvent.bot_authored?(event) and
            InboundEvent.subtype(event) not in ["message_changed", "message_deleted"] and
            not InboundEvent.from_own_connect?(connect, event) and
            not InboundEvent.from_own_triage_connect?(connect, event) and
            not mentions_bot?(connect, event)

        if reply?, do: :reply, else: :none
    end
  end

  defp record_address(scope, identity, %{status: status}, recipient_id, ts_us, check_owner?) do
    continues =
      cond do
        status == :participating -> {:ok, true}
        status in [:left, :yielded] or not check_owner? -> {:ok, false}
        true -> legacy_owner?(scope)
      end

    with {:ok, true} <- continues,
         do: SlackRouterThreadParticipations.record_pending_handoff(identity, recipient_id, ts_us)
  end

  defp legacy_owner?(scope) do
    case ThreadRouteOwner.lookup(scope) do
      :unavailable -> {:error, :slack_route_unavailable}
      owner -> {:ok, owner == {:ok, :legacy}}
    end
  end

  defp confirm_reply(
         connect,
         event,
         identity,
         %{status: :participating, pending_recipient_id: <<recipient_id::binary>>} = state,
         ts_us
       )
       when ts_us > state.address_ts_us do
    with {:ok, user_ids} <- sender_user_ids(connect, event),
         true <- recipient_id in user_ids,
         do: SlackRouterThreadParticipations.confirm_yield(identity, recipient_id, ts_us)
  end

  defp confirm_reply(_connect, _event, _identity, _state, _ts_us), do: :ok

  # The callback names the app's bot user, or only its bot ID. One bounded
  # `bots.info` read then resolves that ID.
  defp sender_user_ids(connect, event) do
    profile = if is_map(event["bot_profile"]), do: event["bot_profile"], else: %{}
    named = [InboundEvent.user_id(event), profile["user_id"]]
    bot_id = first_nonblank([event["bot_id"], profile["id"]])

    case Enum.filter(named, &Addressee.slack_user_id?/1) do
      [] when bot_id != "" -> bot_user_ids(connect, bot_id)
      user_ids -> {:ok, user_ids}
    end
  end

  defp bot_user_ids(connect, bot_id) do
    body =
      connect
      |> API.installation()
      |> API.request_form("bots.info", [bot: bot_id],
        timeout_ms: SystemsClock.timeout(@bots_info_timeout_ms),
        pool_retries: 0
      )

    {:ok, [get_in(body, ["bot", "user_id"])]}
  rescue
    # Slack answered, and named no such bot: it is not the recipient. Any other
    # failure may pass, so the callback is retried.
    error ->
      if match?(
           %API.Error{status: nil, body: %{"ok" => false, "error" => "bot_not_found"}},
           error
         ),
         do: {:ok, []},
         else: {:error, :slack_route_unavailable}
  catch
    _kind, _reason -> {:error, :slack_route_unavailable}
  end

  @doc """
  This Router's participation in the thread of `event`. A failed read is an
  error, never `:unknown`.
  """
  def thread_participation(connect, event) when is_map(connect) and is_map(event) do
    identity = participation_identity(connect, command_scope(connect, %{"event" => event}))

    with {:ok, state} <- SlackRouterThreadParticipations.lookup_state(identity),
         do: {:ok, state.status}
  end

  # Direct `@self` from another workspace app (top-level or thread reply) uses a
  # recipient-scoped `:command` lane pinned to the current owner without
  # claiming `:legacy` or altering an ambient owner. `:left` threads stay
  # ignored; `:yielded` threads still deliver and never restore participation
  # (app-authored messages bypass `restore_slack_human_mention/2`). Any store
  # failure fails closed so Slack retries.
  defp route_agent_direct_mention(connect, envelope, continuation) do
    event = envelope["event"] || %{}
    scope = command_scope(connect, envelope)
    reply? = InboundEvent.thread_reply?(event)

    with {:ok, participation} <- thread_participation(connect, event) do
      case participation do
        :left ->
          {:ok, {:ignored, :thread_left}}

        _other ->
          case ThreadRouteOwner.lookup(scope) do
            :unavailable ->
              {:error, :slack_route_unavailable}

            owner ->
              with {:ok, route} <- command_route(scope, reply?, owner),
                   do: continuation.(route)
          end
      end
    else
      {:error, _reason} -> {:error, :slack_route_unavailable}
    end
  end

  # Ambient ownership and recipient participation are different facts. A human
  # command can enlist this Router without replacing a Triage/other app owner.
  # Continue that recipient lane using the existing durable participation row;
  # never manufacture a Triage subscription from an inbound bot message.
  defp continue_owned_thread(connect, envelope, continuation, ambient, legacy_lane) do
    event = envelope["event"] || %{}
    scope = command_scope(connect, envelope)

    with {:ok, participation} <- thread_participation(connect, event) do
      owner = ThreadRouteOwner.lookup(scope)

      cond do
        participation == :left ->
          {:ok, {:ignored, :thread_left}}

        # A yield precedes the legacy owner. Another app's mention of this app
        # still arrives, and restores nothing.
        participation == :yielded and not mentions_bot?(connect, event) ->
          {:ok, {:ignored, :thread_yielded}}

        owner == :unavailable ->
          {:error, :slack_route_unavailable}

        owner == {:ok, :legacy} ->
          legacy_lane.(scope, continuation)

        participation in [:participating, :yielded] ->
          continue_command(scope, owner, continuation)

        true ->
          ambient.()
      end
    else
      {:error, _reason} -> {:error, :slack_route_unavailable}
    end
  end

  defp participation_identity(connect, scope) do
    [
      scope["group_id"],
      scope["connect_id"],
      scope["workspace_id"],
      connect["bot_user_id"],
      scope["channel_id"],
      scope["root_thread_ts"]
    ]
  end

  defp continue_command(scope, owner, continuation) do
    with {:ok, route} <- command_route(scope, true, owner), do: continuation.(route)
  end

  # An agent reply rides the recipient-scoped lane pinned to the legacy owner.
  # Only a person's own continuation asserts that command's claim identity.
  defp continue_pinned_command(scope, continuation) do
    with {:ok, route} <- command_route(scope, true, {:ok, :legacy}),
         do: continuation.(route)
  end

  defp continue_legacy_command(scope, continuation) do
    case ThreadRouteOwner.lookup_claim(scope) do
      {:ok, :legacy, claim_identity} ->
        continuation.(%{
          owner: :legacy,
          kind: :reply,
          scope: scope,
          claim_identity: claim_identity
        })

      :unavailable ->
        {:error, :slack_route_unavailable}
    end
  end

  defp select_human_command_route(connect, envelope) do
    event = envelope["event"] || %{}
    message_ts = trim(event["ts"])
    reply? = InboundEvent.thread_reply?(event)
    scope = command_scope(connect, envelope)

    case ThreadRouteOwner.lookup(scope) do
      :unavailable ->
        {:error, :slack_route_unavailable}

      :unbound ->
        claim_legacy_command(envelope, scope, message_ts, reply?)

      {:ok, :legacy} ->
        existing_legacy_command(scope, envelope, message_ts, reply?)

      owner_state ->
        command_route(scope, reply?, owner_state)
    end
  end

  defp claim_legacy_command(envelope, scope, message_ts, reply?) do
    kind = if(reply?, do: :mention_reply, else: :root)
    root_thread_ts = if(reply?, do: scope["root_thread_ts"], else: message_ts)

    with {:ok, claim_identity} <- verified_root_identity(scope, envelope, root_thread_ts) do
      case ThreadRouteOwner.claim_legacy(scope, claim_identity) do
        {:ok, :legacy} ->
          {:ok,
           %{
             owner: :legacy,
             kind: kind,
             scope: scope,
             claim_identity: claim_identity
           }}

        {:conflict, _winner} ->
          command_route_after_conflict(scope, reply?)

        _unavailable ->
          {:error, :slack_route_unavailable}
      end
    else
      _invalid -> {:error, :slack_route_unavailable}
    end
  end

  defp existing_legacy_command(scope, _envelope, _message_ts, true) do
    case ThreadRouteOwner.lookup_claim(scope) do
      {:ok, :legacy, claim_identity} ->
        {:ok,
         %{
           owner: :legacy,
           kind: :mention_reply,
           scope: scope,
           claim_identity: claim_identity
         }}

      _unavailable ->
        {:error, :slack_route_unavailable}
    end
  end

  defp existing_legacy_command(scope, envelope, message_ts, false) do
    with {:ok, claim_identity} <- verified_root_identity(scope, envelope, message_ts) do
      case ThreadRouteOwner.verify_claim(scope, :legacy, claim_identity) do
        {:ok, :legacy} ->
          {:ok,
           %{
             owner: :legacy,
             kind: :root,
             scope: scope,
             claim_identity: claim_identity
           }}

        {:conflict, _winner} ->
          command_route_after_conflict(scope, false)

        _unavailable ->
          {:error, :slack_route_unavailable}
      end
    else
      _invalid -> {:error, :slack_route_unavailable}
    end
  end

  defp command_route_after_conflict(scope, reply?) do
    command_route(scope, reply?, ThreadRouteOwner.lookup(scope))
  end

  defp command_route(scope, reply?, owner_pin)
       when owner_pin == :unbound or
              owner_pin in [{:ok, :triage}, {:ok, :assistant}, {:ok, :legacy}, {:ok, :task}] do
    {:ok,
     %{
       owner: :command,
       kind: if(reply?, do: :reply, else: :root),
       scope: scope,
       owner_pin: owner_pin
     }}
  end

  defp command_route(scope, reply?, {:owned_elsewhere, owner} = owner_pin)
       when owner in [:triage, :legacy, :assistant, :task] do
    {:ok,
     %{
       owner: :command,
       kind: if(reply?, do: :reply, else: :root),
       scope: scope,
       owner_pin: owner_pin
     }}
  end

  defp command_route(_scope, _reply?, _owner_state),
    do: {:error, :slack_route_unavailable}

  defp verified_root_identity(scope, envelope, root_thread_ts) do
    ThreadRouteOwner.verified_root_claim_identity(scope, %{
      "provider_event_id" => trim(envelope["event_id"]),
      "callback_app_id" => trim(envelope["api_app_id"]),
      "workspace_id" => trim(envelope["team_id"]),
      "channel_id" => scope["channel_id"],
      "root_thread_ts" => root_thread_ts
    })
  end

  defp human_command_continuation_candidate?(connect, envelope) do
    event = envelope["event"] || %{}

    InboundEvent.type(event) == "message" and InboundEvent.thread_reply?(event) and
      not InboundEvent.bot_authored?(event) and InboundEvent.admissible_human_message?(event) and
      not mentions_bot?(connect, event)
  end

  defp agent_direct_mention_candidate?(connect, envelope) do
    event = envelope["event"] || %{}

    InboundEvent.type(event) in ["message", "app_mention"] and
      InboundEvent.bot_authored?(event) and
      not InboundEvent.from_own_connect?(connect, event) and
      not InboundEvent.from_own_triage_connect?(connect, event) and
      not InboundEvent.direct_message?(event) and
      InboundEvent.admissible_agent_message?(event) and
      mentions_bot?(connect, event)
  end

  defp agent_thread_continuation_candidate?(connect, envelope) do
    event = envelope["event"] || %{}

    InboundEvent.type(event) in ["message", "app_mention"] and InboundEvent.thread_reply?(event) and
      InboundEvent.bot_authored?(event) and
      not InboundEvent.from_own_triage_connect?(connect, event) and
      InboundEvent.admissible_agent_message?(event)
  end

  defp command_scope(connect, envelope) do
    event = envelope["event"] || %{}
    message_ts = trim(event["ts"])

    %{
      "tenant_id" => trim(connect["tenant_id"]),
      "group_id" => trim(connect["group_id"]),
      "connect_id" => trim(connect["connect_id"]),
      "connect_generation" => trim(connect["connect_generation"]),
      "workspace_id" => trim(connect["workspace_id"]),
      "channel_id" => InboundEvent.channel_id(event),
      "root_thread_ts" => first_nonblank([InboundEvent.thread_ts(event), message_ts])
    }
  end

  # Slack delivers a broadcasted thread reply ("Also send to #channel") as a
  # `message` event with `subtype: "thread_broadcast"` and may omit a separate
  # `app_mention` callback (or carry the same subtype on it). Admit a human
  # `thread_broadcast` mentioning this bot as an explicit command in its parent
  # thread.
  defp human_app_mention?(connect, event) do
    (InboundEvent.type(event) == "app_mention" or
       (InboundEvent.type(event) == "message" and
          InboundEvent.subtype(event) == "thread_broadcast")) and
      mentions_bot?(connect, event)
  end

  defp mentions_bot?(connect, event), do: Addressee.mentions_self?(connect, event)

  defp first_nonblank(values), do: Enum.find_value(values, "", &(trim(&1) != "" && trim(&1)))
  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
