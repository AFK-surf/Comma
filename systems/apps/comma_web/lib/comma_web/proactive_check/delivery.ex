defmodule CommaWeb.ProactiveCheck.Delivery do
  @moduledoc """
  Cross-mailbox handoff deduplication, pool-ordered routing, repeat detection,
  full-mail merging, bounded live link re-checking, item view construction,
  and meeting-prep reconciliation for `CommaWeb.ProactiveCheck`.
  """

  require Logger

  import Ecto.Query, only: [from: 2]
  import Comma.MemberSourceItems, only: [json_int: 2]

  alias Comma.Data.MemberSourceItem
  alias Comma.{MemberSourceItems, Repo}

  alias CommaWeb.{
    HomeMail,
    ProactiveAttentionSource,
    ProactiveDirectHome,
    ProactiveImage,
    ProactiveMoment,
    ProactiveOtpFastPath,
    ProactiveOwnerContext,
    ProactiveRoutine,
    ProactiveTrust
  }

  alias CommaWeb.ProactiveCheck.{Closure, Cooldowns, QuietHours, Screening}
  alias SalixIM.{ConversationServer, Conversations, MailInteraction}

  @judged_limit 24
  @handoffs_per_check 3
  @recheck_timeout_ms 4_000
  @late_evidence_timeout_ms 15_000
  # The part of the job's time (`:job_deadline_ms`) that a handoff's reads and
  # briefing leave free, and the least a Home commit starts with. A commit or
  # settlement that started keeps the call's own timeout.
  @commit_reserve_ms 10_000
  @min_commit_ms 5_000
  @min_read_ms 1_000
  @retry_after_ms 60 * 60 * 1000
  @repeat_ms 24 * 60 * 60 * 1000
  @handled_repeat_ms 7 * 24 * 60 * 60 * 1000
  @cross_mailbox_dedup_ms 10 * 60 * 1000
  @desktop_dismiss_ms 24 * 60 * 60 * 1000
  @desktop_proposal_defer_ms 10 * 60 * 1000
  @levels_by_rank ~w(low normal ask high critical)

  @doc false
  def settle_routed_earlier(_workspace, _home, _owner, _routed, []), do: []

  def settle_routed_earlier(workspace, home, owner, routed, earlier) do
    {to_settle_rev, failed_rev} =
      Enum.reduce(earlier, {[], []}, fn item, {ok_acc, err_acc} ->
        case ensure_routed_earlier_fallback(workspace, home, owner, routed, item) do
          :ok ->
            {[item | ok_acc], err_acc}

          {:error, key, reason} ->
            {ok_acc, [{key, {:unread_fallback_enqueue_failed, reason}} | err_acc]}
        end
      end)

    Closure.settle_if_pending(Enum.reverse(to_settle_rev), "routed_earlier")
    Enum.reverse(failed_rev)
  end

  @doc false
  def ensure_routed_earlier_fallback(workspace, home, owner, routed, item) do
    {key, expected_obs, entry} = resolve_existing_entry(routed, item, owner)

    case entry do
      %{
        "owner_id" => ^owner,
        "message_id" => ^expected_obs,
        "home_message_id" => home_msg_id
      }
      when is_binary(home_msg_id) and home_msg_id != "" ->
        case ProactiveDirectHome.enqueue_unread_fallback(
               workspace,
               owner,
               home,
               key,
               entry,
               "direct:" <> home_msg_id,
               Comma.Accounts.present?(owner)
             ) do
          {:error, reason} ->
            Logger.warning(
              "proactive_check routed_earlier_fallback_enqueue_failed key=#{key} reason=#{inspect(reason)}"
            )

            {:error, key, reason}

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  end

  @doc false
  def fatal_dispose_error?({:error, reason}), do: reason != :mail_operation_pending
  def fatal_dispose_error?(_), do: false

  @doc false
  def finalize_dispose_outcomes(outcomes, screened) do
    case Enum.find(outcomes, &fatal_dispose_error?/1) do
      nil ->
        case Enum.find(outcomes, &match?({:error, :mail_operation_pending}, &1)) do
          nil -> {:ok, summary(outcomes, screened)}
          pending -> pending
        end

      fatal ->
        fatal
    end
  end

  @doc false
  def with_evidence(workspace, ctx, profile, matter) do
    matter =
      case full_mail(ctx, matter) do
        {:ok, read} -> read
        :error -> matter
      end

    # An empty read is kept: the screening saw that no link said anything.
    Map.put(
      matter,
      "linked",
      CommaWeb.ProactiveEvidence.linked(
        workspace,
        profile.user_id,
        profile.sources,
        matter
      )
    )
  end

  # Settles each screened matter by its decision and hands over up to
  # `handoff_limit` (sharing #{@handoffs_per_check} per check with OTP
  # fast-pass) `interrupt`, `ask`, or meeting prep matters, ordered by pool
  # priority, earliest due time, then oldest arrival. Matters beyond the limit
  # or the job's time stay pending for the follow-up check. A single-item `:mail_operation_pending`
  # conflict retries later without blocking healthy sibling matters.
  @doc false
  def route_screened(
        workspace,
        ctx,
        home,
        profile,
        conversation,
        screened,
        now,
        handoff_limit \\ @handoffs_per_check,
        opts \\ []
      ) do
    fatal = Cooldowns.pass_batch_fatal(screened)

    cond do
      fatal != nil ->
        fatal

      screened != [] and
          Enum.all?(screened, &match?({_matter, {:error, :dependency_saturated}}, &1)) ->
        {:error, :dependency_saturated}

      true ->
        {handoffs, errors} =
          Enum.flat_map_reduce(screened, [], fn {matter, result}, errors ->
            case Closure.settle_screened(ctx, home, profile, conversation, matter, result, now) do
              {:error, _} = error -> {[], [error | errors]}
              items -> {items, errors}
            end
          end)

        # Refresh Home conversation after settling batch items so same-batch
        # `resolved` -> `handled`/`close_advice` transitions are visible to Gate 3.
        conversation = refresh_home(ctx, home, conversation)
        now_dt = DateTime.from_unix!(now, :millisecond)

        ordered =
          Enum.sort_by(handoffs, fn {item, _message} ->
            pool = QuietHours.pool_for(item, now_dt)

            {handoff_pool_rank(pool), handoff_deadline_ms(item), Screening.arrived(item)}
          end)

        meeting_busy =
          if ordered == [],
            do: :free,
            else:
              SalixStore.ProactiveKernel.active_meeting_end_ms(calendar_events(profile.id), now)

        deliver = fn conv, item, message ->
          if optional_ms(opts) > 0 do
            dispose(workspace, ctx, home, profile, conv, item, message, now, meeting_busy, opts)
          else
            disposed(out_of_time(), item, :out_of_time)
          end
        end

        candidates = for {item, _} <- ordered, do: {copy_signature(item), item}
        entries = MailInteraction.entries(conversation)

        {covered, failures, prior} =
          probe_copies({ctx, home, profile.user_id}, entries, candidates, candidates)

        settled = settle_coverage(covered, candidates, prior)
        errors = Enum.map(failures, fn {_, reason} -> {:error, reason} end) ++ errors

        initial =
          {[], conversation, handoff_limit, prior ++ delivered_copies(opts[:recovered] || [])}

        {outcomes, _, _, delivered} =
          Enum.reduce_while(ordered, initial, fn {item, message}, state ->
            {acc, conv, left, delivered} = state
            signature = copy_signature(item)
            copy = duplicate_of(signature, delivered)

            cond do
              item in settled or copy == :blocked ->
                {:cont, state}

              copy ->
                settle_copy(item, copy)
                {:cont, state}

              left <= 0 ->
                {:cont, state}

              true ->
                result = deliver.(conv, item, message)
                acc = [{item, result} | acc]

                case result do
                  {:ok, :routed} ->
                    delivered = [{signature, Closure.item_key(item)} | delivered]
                    {:cont, {acc, refresh_home(ctx, home, conv), left - 1, delivered}}

                  {:ok, :quiet} ->
                    delivered =
                      if signature && committed_copy?(conv, item, profile.user_id),
                        do: [{signature, Closure.item_key(item)} | delivered],
                        else: delivered

                    {:cont, {acc, conv, left, delivered}}

                  {:ok, :withdrawn} ->
                    {:cont, {acc, refresh_home(ctx, home, conv), left, delivered}}

                  _ ->
                    action = if fatal_dispose_error?(result), do: :halt, else: :cont
                    {action, {acc, conv, left, delivered}}
                end
            end
          end)

        outcomes
        |> Enum.reverse()
        |> Enum.map(fn
          {item, {:error, :mail_operation_pending} = pending} ->
            if key = duplicate_of(copy_signature(item), delivered),
              do: settle_copy(item, key),
              else: pending

          {_, result} ->
            result
        end)
        |> Enum.concat(errors)
        |> finalize_dispose_outcomes(screened)
    end
  end

  defp refresh_home(%{group_id: group_id}, home, previous) when is_binary(group_id) do
    case Conversations.get_group_conversation_record(group_id, home) do
      {:ok, %{} = refreshed} -> refreshed
      _ -> previous
    end
  end

  defp refresh_home(_, _, previous), do: previous

  # What reads and the briefing may still take. `:infinity` sorts after every
  # integer.
  defp optional_ms(opts) do
    case Keyword.get(opts, :job_deadline_ms) do
      at when is_integer(at) ->
        max(at - @commit_reserve_ms - SystemsClock.monotonic_time(:millisecond), 0)

      nil ->
        :infinity
    end
  end

  defp commit_time_left?(opts) do
    case Keyword.get(opts, :job_deadline_ms) do
      at when is_integer(at) -> at - SystemsClock.monotonic_time(:millisecond) >= @min_commit_ms
      nil -> true
    end
  end

  # The matter stays pending untouched for the follow-up check.
  defp out_of_time do
    Logger.info("proactive_check handoff_out_of_time")
    {:ok, :deferred}
  end

  defp calendar_events(profile_id) do
    for item <- MemberSourceItems.current_events(profile_id, ~w(googlecalendar outlook)),
        event = ProactiveAttentionSource.calendar_event(item),
        do: event
  end

  @handoff_pool_ranks %{
    "code" => 0,
    "reserve" => 1,
    "prep" => 2,
    "ordinary" => 3
  }

  defp handoff_pool_rank(pool), do: Map.get(@handoff_pool_ranks, pool, 3)

  defp handoff_deadline_ms(item),
    do: QuietHours.due_ms(item) || item["prep_start_ms"] || :infinity

  @doc false
  def dedupe_cross_mailbox_handoffs(handoffs) when is_list(handoffs) do
    {kept, copies, _} =
      Enum.reduce(handoffs, {[], [], []}, fn {item, _} = entry, {kept, copies, seen} ->
        signature = copy_signature(item)

        if key = duplicate_of(signature, seen) do
          {kept, [{item, key} | copies], seen}
        else
          {[entry | kept], copies, [{signature, Closure.item_key(item)} | seen]}
        end
      end)

    {Enum.reverse(kept), Enum.reverse(copies)}
  end

  # Only competing observations need a read before the first handoff or replay.
  defp probe_copies({ctx, home, owner}, entries, candidates, rivals) do
    for {sig, item} = pair <- candidates,
        sig,
        duplicate_of(sig, List.delete(rivals, pair)),
        {key, obs, entry} = resolve_existing_entry(entries, item, owner),
        is_binary(obs) and entry["message_id"] != obs and is_nil(entry["pending"]),
        reduce: {[], [], []} do
      {done, errors, seen} = acc ->
        address = {ctx.group_id, home, owner, ctx.agent_id}

        case ConversationServer.probe_check(address, key, obs, check_request_id(key, obs)) do
          {:ok, false} ->
            acc

          {:ok, true} ->
            {[{item, item} | done], errors, [{sig, key} | seen]}

          {:error, reason} ->
            {done, [{key, reason} | errors], [{sig, :blocked} | seen]}
        end
    end
  end

  # Keep each witness in the retry queue until its copies have closed.
  defp settle_coverage(proofs, candidates, seen) do
    blocked = for {sig, :blocked} <- seen, do: {sig, :blocked}
    covered = Enum.map(proofs, &elem(&1, 0))
    copies = delivered_copies(covered)

    {settled, blocked} =
      for {sig, item} <- candidates,
          item not in covered,
          key = duplicate_of(sig, copies),
          !duplicate_of(sig, blocked),
          reduce: {covered, blocked} do
        {items, failed} ->
          case settle_copy(item, key) do
            {:ok, :quiet} -> {[item | items], failed}
            _ -> {[item | items], [{sig, :blocked} | failed]}
          end
      end

    for {item, cmd} <- proofs,
        !duplicate_of(copy_signature(item), blocked),
        do: settle_covered(item, cmd)

    settled
  end

  defp delivered_copies(items), do: Enum.map(items, &{copy_signature(&1), Closure.item_key(&1)})

  defp settle_copy(item, key) do
    count =
      Closure.settle_if_pending([item], "duplicate", item["urgency"], item["assessment"], of: key)

    if count > 0, do: {:ok, :quiet}, else: {:ok, :withdrawn}
  end

  defp committed_copy?(conv, item, owner) do
    {_, observation, entry} = resolve_existing_entry(MailInteraction.entries(conv), item, owner)

    exact_entry_match?(entry, item, observation, owner) and is_nil(entry["pending"])
  end

  defp duplicate_of(nil, _), do: nil

  defp duplicate_of({scope, event}, seen) do
    Enum.find_value(seen, fn
      {{^scope, previous}, key} -> if same_event?(event, previous), do: key
      _ -> nil
    end)
  end

  defp same_event?({:moment, a}, {:moment, b}), do: ProactiveMoment.same_moment?(a, b)

  defp same_event?({:github, event, source}, {:github, event, other}), do: source != other

  defp same_event?({:mail, body, at}, {:mail, body, previous}),
    do: abs(at - previous) <= @cross_mailbox_dedup_ms

  defp same_event?(_, _), do: false

  defp copy_signature(item) do
    # Settlement covers the whole matter. One member cannot identify the rest.
    cond do
      QuietHours.synthetic?(item) or QuietHours.code?(item) or item["synthetic"] == true or
        get_in(item, ["assessment", "code_expiry_guard"]) == true or
        item["pool"] == "code" or match?([_, _ | _], item["members"]) ->
        nil

      ProactiveMoment.moment?(item) ->
        profile = get_in(item, ["record", Access.key(:profile_id)])
        {{profile, :moment}, {:moment, ProactiveMoment.signature(item)}}

      item["trigger"] == "due_wakeup" or is_map(item["priorAttention"]) or
          is_map(item["due_thread"]) ->
        nil

      true ->
        with source when is_binary(source) and source != "" <- item["sourceId"],
             event when not is_nil(event) <- event_signature(item) do
          profile = get_in(item, ["record", Access.key(:profile_id)])
          {{profile, ProactiveTrust.level(item)}, event}
        else
          _ -> nil
        end
    end
  end

  defp event_signature(%{"toolkit" => "github", "url" => url} = item) do
    with false <- ProactiveTrust.untrusted?(item),
         resource when is_binary(resource) <- ProactiveOwnerContext.canonical_github_anchor(url),
         "issuecomment-" <> id <- URI.parse(url).fragment,
         {number, ""} when number > 0 <- Integer.parse(id) do
      {:github, {resource, number, get_in(item, ["facts", "updated_at"])}, item["sourceId"]}
    else
      _ -> nil
    end
  end

  @mail_meta_header_re ~r/^(?:sender|to|subject):\s*/i
  @mail_complete_body_label_re ~r/^(?:messageText|body):\s*/

  defp event_signature(%{"toolkit" => toolkit} = item) when toolkit in ~w(gmail outlook) do
    facts = item["facts"] || %{}
    ctx = item["context"] || %{}

    with false <- item["incompleteMail"] == true,
         %DateTime{} = at <- ProactiveAttentionSource.age_from(item) || item["arrivedAt"],
         sender when is_binary(sender) <- facts["sender"] || facts["from"],
         sender when sender != "" <- String.trim(sender),
         title when is_binary(title) <- item["title"],
         subject when subject != "" <- normalize_mail_subject(title),
         false <-
           ctx["truncated"] == true or ctx["attachments"] == "unread" or ctx["scope"] == "snippet",
         text when is_binary(text) <- ctx["text"],
         [first | rest] <-
           text
           |> String.split(~r/\r?\n/)
           |> Enum.drop_while(&Regex.match?(@mail_meta_header_re, &1)),
         true <- Regex.match?(@mail_complete_body_label_re, first),
         body = Regex.replace(@mail_complete_body_label_re, first, ""),
         body when body != "" <- String.trim(Enum.join([body | rest], "\n")),
         false <- normalize_mail_text(body) in [subject, normalize_mail_text(title)] do
      {:mail, {String.downcase(sender), subject, body}, DateTime.to_unix(at, :millisecond)}
    else
      _ -> nil
    end
  end

  defp event_signature(_), do: nil

  defp normalize_mail_text(text) do
    text |> String.downcase() |> String.replace(~r/\s+/u, " ") |> String.trim()
  end

  defp normalize_mail_subject(title) do
    title
    |> String.trim()
    |> String.replace(~r/^(?:(?:re|fwd?|回复|转发)\s*[:：]\s*)+/iu, "")
    |> normalize_mail_text()
  end

  @doc false
  def summary(outcomes, screened) do
    results = Enum.map(outcomes, &elem(&1, 1))

    cond do
      :routed in results -> :routed
      :off in results -> :off
      :deferred in results -> :deferred
      Enum.any?(screened, &match?({_, {:error, _}}, &1)) -> :deferred
      :withdrawn in results -> :withdrawn
      true -> :quiet
    end
  end

  # The items one check judges. Items a failed judgment returned are judged
  # apart from new arrivals, so an item the model cannot answer does not hold
  # back the rest: new arrivals and woken items every time; the returned
  # items once their backoff passed and nothing new waits, or they waited an
  # hour longer, fewest failures first, in a batch that halves with each
  # failure, so an item that keeps failing ends up judged alone.
  @doc false
  def batch(views, now) do
    at = &(get_in(&1, ["record", Access.key(:attention), "at"]) || 0)

    {new, retried} = Enum.split_with(views, &(Cooldowns.failures(&1) == 0))

    ready =
      Enum.filter(retried, &(at.(&1) + Cooldowns.failure_backoff(Cooldowns.failures(&1)) <= now))

    overdue =
      Enum.any?(
        ready,
        &(at.(&1) + Cooldowns.failure_backoff(Cooldowns.failures(&1)) + @retry_after_ms <= now)
      )

    retry_slice =
      if ready != [] and (new == [] or overdue) do
        ready = Enum.sort_by(ready, &Cooldowns.failures/1)
        least = Cooldowns.failures(hd(ready))
        Enum.take(ready, max(div(length(ready), Integer.pow(2, least)), 1))
      else
        []
      end

    fresh_slots = max(@judged_limit - length(retry_slice), 0)
    Enum.take(new, fresh_slots) ++ retry_slice
  end

  # What happens to a matter the screening decided to hand over: a handoff
  # only when it is routable, not a copy of one handed over, and both its
  # handoff and its notification could be spent now. Otherwise it settles
  # with why and when it can be judged again.
  @doc false
  def dispose(
        workspace,
        ctx,
        home,
        profile,
        conversation,
        item,
        message,
        now_ms,
        meeting_busy,
        opts \\ []
      ) do
    owner = profile.user_id
    now = DateTime.from_unix!(now_ms, :millisecond)
    key = Closure.item_key(item)

    pool = QuietHours.pool_for(item, now)
    item = Map.put(item, "pool", pool)

    busy_until_ms =
      if pool == "prep" do
        nil
      else
        SalixStore.ProactiveKernel.effective_busy_until(
          QuietHours.pool_atom(pool),
          case meeting_busy do
            {:busy, until_ms} -> until_ms
            _ -> nil
          end
        )
      end

    timezone = Map.get(profile, :timezone)
    routed_entries = MailInteraction.entries(conversation)
    desktop_tr_action = desktop_tr_disposition(conversation, owner, item, message, pool, now_ms)

    cond do
      is_map(item["due_thread"]) and not due_allowed?(conversation, profile, now_ms) ->
        disposed({:ok, :withdrawn}, item, :withdrawn)

      not QuietHours.routable?(item) ->
        # Someone else has the next move, or it only informs the owner. A
        # matter with a due time is looked at again as it comes near; a waiting
        # matter also gets up to two bounded silence rechecks.
        outcome = QuietHours.outcome(item["role"])
        due_at = QuietHours.due_wake_for(item, item["assessment"], now_ms, timezone)

        settle_opts =
          [due_at: due_at] ++
            Closure.waiting_schedule_opts(item, outcome, due_at, now_ms, timezone)

        {_updated, settled_ids} =
          Closure.settle_if_pending_with_ids(
            [item],
            outcome,
            item["urgency"],
            item["assessment"],
            settle_opts
          )

        if Closure.primary_record_settled?(item, settled_ids) do
          Closure.maybe_record_assigned_obligation(profile, item, item["assessment"], now_ms)
        end

        disposed({:ok, :quiet}, item, :not_routable)

      already_routed?(routed_entries, MapSet.new(), item) ->
        case ensure_routed_earlier_fallback(workspace, home, owner, routed_entries, item) do
          :ok ->
            {_, _, entry} = resolve_existing_entry(routed_entries, item, owner)

            if entry["covered_by"],
              do: settle_covered(item, item),
              else: Closure.settle_if_pending([item], "routed_earlier")

            {:ok, :quiet}

          {:error, _key, reason} ->
            {:error, {:unread_fallback_enqueue_failed, reason}}
        end
        |> disposed(item, :already_routed)

      repeat = repeated(conversation, owner, key, item, now_ms) ->
        Closure.settle_if_pending([item], "duplicate", item["urgency"], item["assessment"],
          of: repeat
        )

        disposed({:ok, :quiet}, item, :absorbed)

      ProactiveMoment.expired?(item, now_ms, timezone) ->
        Closure.settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
          pool: pool,
          decision: item["decision"],
          reason: "Human moment window expired"
        )

        disposed({:ok, :quiet}, item, :moment_expired)

      moment_dup = repeated_moment(conversation, owner, item, now_ms) ->
        Closure.settle_if_pending([item], "duplicate", item["urgency"], item["assessment"],
          of: moment_dup
        )

        disposed({:ok, :quiet}, item, :moment_duplicate)

      daily_capped_moment?(conversation, owner, item, now_ms, timezone) ->
        capped_assessment = ProactiveMoment.strip_moment(item["assessment"] || %{})

        Closure.settle_if_pending([item], "quiet", item["urgency"], capped_assessment,
          pool: pool,
          decision: "briefing",
          reason: "Human moment daily cap reached"
        )

        disposed({:ok, :quiet}, item, :moment_daily_cap)

      (pool == "code" or QuietHours.code?(item) or
         get_in(item, ["assessment", "code_expiry_guard"]) == true) and
          ProactiveOtpFastPath.freshness(
            item,
            max(now_ms, SystemsClock.system_time(:millisecond))
          ) == :expired ->
        Closure.settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
          pool: pool,
          decision: item["decision"],
          reason: "Verification code expired (> 10 minutes old)"
        )

        disposed({:ok, :quiet}, item, :code_expired)

      desktop_tr_action == :dismissed ->
        Closure.settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
          pool: pool,
          decision: item["decision"],
          reason: "Dismissed on desktop within 24h"
        )

        disposed({:ok, :quiet}, item, :desktop_dismissed)

      match?({:defer_until, _until_ms}, desktop_tr_action) ->
        {:defer_until, defer_until_ms} = desktop_tr_action

        defer_and_record_obligation(
          profile,
          item,
          pool,
          "desktop_proposed",
          defer_until_ms,
          busy_until_ms,
          now_ms,
          timezone
        )
        |> disposed(item, :desktop_proposed)

      is_integer(
        quiet_until_ms =
            QuietHours.quiet_hours_until_ms(timezone, item, pool, now_ms,
              conversation: conversation,
              owner_id: profile.user_id
            )
      ) ->
        defer_and_record_obligation(
          profile,
          item,
          pool,
          "quiet_hours",
          quiet_until_ms,
          busy_until_ms,
          now_ms,
          timezone,
          quiet_recheck: {ctx.group_id, home}
        )
        |> disposed(item, :quiet_hours)

      is_integer(busy_until_ms) ->
        defer_and_record_obligation(
          profile,
          item,
          pool,
          "in_meeting",
          now_ms,
          busy_until_ms,
          now_ms,
          timezone
        )
        |> disposed(item, :in_meeting)

      true ->
        result =
          route_judged(
            workspace,
            ctx,
            home,
            profile,
            conversation,
            item,
            message,
            now_ms,
            opts
          )

        if result == {:ok, :routed} do
          Closure.maybe_record_assigned_obligation(profile, item, item["assessment"], now_ms)
        end

        result
    end
  end

  defp desktop_tr_disposition(conversation, owner, item, message, pool, now_ms) do
    # Never intercept verification codes (`direct_code`), `interrupt` / high-urgency
    # alerts, imminent due items, or `code`/`reserve`/`prep` pools.
    members = CommaWeb.ProactiveMatters.items([item])

    if pool != "ordinary" or
         QuietHours.direct_code_eligible?(item, message, now_ms) or
         QuietHours.urgent_or_pierce?(item, pool, now_ms) or
         Enum.any?(members, &QuietHours.urgent_or_pierce?(&1, pool, now_ms)) do
      :pass
    else
      owner_tr_entries =
        conversation
        |> MailInteraction.tr_entries()
        |> Map.values()
        |> Enum.filter(&(&1["owner_id"] == owner))

      if owner_tr_entries == [] do
        :pass
      else
        # Every member in a grouped matter must match the same desktop disposition;
        # a mixed group containing any unmatched member passes through unsuppressed.
        dispositions =
          Enum.map(members, &member_desktop_tr_disposition(owner_tr_entries, owner, &1, now_ms))

        cond do
          dispositions != [] and Enum.all?(dispositions, &(&1 == :dismissed)) ->
            :dismissed

          dispositions != [] and Enum.all?(dispositions, &match?({:defer_until, _}, &1)) ->
            {:defer_until, dispositions |> Enum.map(&elem(&1, 1)) |> Enum.min()}

          true ->
            :pass
        end
      end
    end
  end

  defp member_desktop_tr_disposition(owner_tr_entries, owner, member, now_ms) do
    member_keys = SalixStore.ProactiveKernel.canonical_identity_keys(member)

    if MapSet.size(member_keys) == 0 do
      :pass
    else
      dismiss_since = now_ms - @desktop_dismiss_ms

      matching =
        Enum.filter(
          owner_tr_entries,
          &SalixStore.ProactiveKernel.canonical_identity_match?(member_keys, &1)
        )

      dismissed? =
        Enum.any?(matching, fn entry ->
          dismissed_at = entry["dismissed_at"] || entry["changed_at"]

          entry["state"] == "handled" and
            entry["resolution"] == "dismissed" and
            is_integer(dismissed_at) and
            dismissed_at >= dismiss_since
        end)

      if dismissed? do
        :dismissed
      else
        recent_delivered_at =
          matching
          |> Enum.filter(fn entry ->
            delivered_at = get_in(entry, ["tr", "delivered_at"])
            view = MailInteraction.tr_view(entry)

            entry["state"] == "active" and
              not (is_map(view) and view["accepted"] == true) and
              get_in(entry, ["tr", "delivered"]) == entry["message_id"] and
              is_integer(delivered_at) and
              delivered_at <= now_ms and
              now_ms - delivered_at < @desktop_proposal_defer_ms
          end)
          |> Enum.map(&get_in(&1, ["tr", "delivered_at"]))
          |> Enum.max(fn -> nil end)

        if is_integer(recent_delivered_at) and Comma.Accounts.present?(owner) do
          {:defer_until, recent_delivered_at + @desktop_proposal_defer_ms}
        else
          :pass
        end
      end
    end
  end

  # `reason` is a code from this module. An error may carry the matter's text
  # (a failed call names its arguments), so the log only says that it is one.
  defp disposed(result, item, reason) do
    outcome =
      case result do
        {:ok, value} -> inspect(value)
        {:error, _} -> ":error"
      end

    Logger.info(
      "proactive_check disposed decision=#{item["decision"]} role=#{item["role"]} " <>
        "outcome=#{outcome} reason=#{reason}"
    )

    result
  end

  defp defer_and_record_obligation(
         profile,
         item,
         pool,
         reason,
         opens_at,
         busy_until_ms,
         now_ms,
         timezone,
         opts \\ []
       ) do
    case defer_handoff_with_primary(item, pool, reason, opens_at, busy_until_ms, now_ms, timezone) do
      {:ok, :deferred, primary_settled?, next_at, settled_ids} ->
        if primary_settled? do
          Closure.maybe_record_assigned_obligation(profile, item, item["assessment"], now_ms)
        end

        reconcile_result =
          if reason == "quiet_hours" do
            case Keyword.get(opts, :quiet_recheck) do
              {group_id, home} when is_binary(group_id) and is_binary(home) ->
                reconcile_quiet_deferral(
                  profile,
                  item,
                  pool,
                  next_at,
                  busy_until_ms,
                  timezone,
                  group_id,
                  home,
                  settled_ids
                )

              _ ->
                :ok
            end
          else
            :ok
          end

        case reconcile_result do
          :ok -> {:ok, :deferred}
          {:error, _} = error -> error
        end

      {:ok, :withdrawn} ->
        {:ok, :withdrawn}
    end
  end

  defp reconcile_quiet_deferral(
         profile,
         item,
         pool,
         next_at,
         busy_until_ms,
         timezone,
         group_id,
         home,
         settled_ids
       ) do
    recheck_now_ms = SystemsClock.system_time(:millisecond)

    case Conversations.get_group_conversation_record(group_id, home) do
      {:ok, fresh_conv} ->
        latest_quiet_until_ms =
          QuietHours.quiet_hours_until_ms(timezone, item, pool, recheck_now_ms,
            conversation: fresh_conv,
            owner_id: profile.user_id
          )

        latest_target_ms =
          if is_integer(latest_quiet_until_ms) do
            QuietHours.quiet_defer_next_at(
              item,
              latest_quiet_until_ms,
              recheck_now_ms,
              busy_until_ms
            )
          else
            if is_integer(busy_until_ms) and busy_until_ms > recheck_now_ms,
              do: busy_until_ms,
              else: recheck_now_ms
          end

        # The owner may have ended the window sooner or later meanwhile. Prep only moves sooner.
        later? =
          latest_target_ms > next_at and is_integer(latest_quiet_until_ms) and
            item["meeting_prep"] != true

        if latest_target_ms < next_at or later? do
          move_quiet_deferral(item, settled_ids, latest_target_ms, next_at, later?)

          if latest_target_ms <= recheck_now_ms do
            CommaWeb.ProactiveCheck.maybe_enqueue_followup(profile.id,
              check_prep?: true,
              strict?: true
            )
          else
            CommaWeb.ProactiveCheck.schedule_wakeup(profile.id, recheck_now_ms, strict?: true)
          end
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  defp move_quiet_deferral(
         %{"meeting_prep" => true, "record" => %MemberSourceItem{id: record_id}},
         _settled_ids,
         target_ms,
         _next_at,
         _later?
       ) do
    from(i in MemberSourceItem,
      where:
        i.id == ^record_id and
          not is_nil(i.attention) and
          fragment("?->>'prep_deferred_reason' = 'quiet_hours'", i.attention) and
          json_int(i.attention, "prep_deferred_until") > ^target_ms,
      update: [
        set: [
          attention:
            fragment(
              "jsonb_set(?, '{prep_deferred_until}', to_jsonb(?::bigint), false)",
              i.attention,
              ^target_ms
            )
        ]
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  defp move_quiet_deferral(_item, settled_ids, target_ms, at, later?) do
    ids = Enum.to_list(settled_ids)

    # Only rows still due `at` the old end: the owner may have moved the others meanwhile.
    from(i in MemberSourceItem, where: i.id in ^ids and json_int(i.attention, "next_at") == ^at)
    |> MemberSourceItems.move_quiet_deferrals(
      target_ms,
      SystemsClock.system_time(:millisecond),
      QuietHours.pierce_due_ms(),
      allow_extend?: later?
    )
  end

  defp defer_handoff_with_primary(item, pool, reason, opens_at, busy_until_ms, now_ms, timezone) do
    next_at =
      if reason == "quiet_hours" do
        QuietHours.quiet_defer_next_at(item, opens_at, now_ms, busy_until_ms)
      else
        %{next_at: scheduled} =
          SalixStore.ProactiveKernel.schedule_deferral(
            %{
              opens_at: opens_at,
              busy_until_ms: busy_until_ms,
              role: item["role"],
              due_ms: QuietHours.due_ms(item),
              reserve_window_at:
                MailInteraction.reserve_window_at(item["assessment"] || %{}, now_ms)
            },
            now_ms
          )

        scheduled
      end

    Logger.info(
      "proactive_check deferred urgency=#{item["urgency"]} pool=#{pool} " <>
        "reason=#{reason} next_at=#{next_at}"
    )

    {updated, settled_ids} =
      Closure.settle_if_pending_with_ids([item], "deferred", item["urgency"], item["assessment"],
        reason: reason,
        # `reason` is the code that held the matter; this one is for people.
        judged_reason: item["reason"],
        next_at: next_at,
        # Keep the matter's own due time as a separate wake alongside `next_at`.
        due_at: QuietHours.due_wake_for(item, item["assessment"], now_ms, timezone),
        pool: pool
      )

    if updated == 0 do
      Logger.info("proactive_check defer_skipped_settled pool=#{pool} reason=#{reason}")
      {:ok, :withdrawn}
    else
      {:ok, :deferred, Closure.primary_record_settled?(item, settled_ids), next_at, settled_ids}
    end
  end

  defp route_judged(
         workspace,
         ctx,
         home,
         profile,
         conversation,
         item,
         message,
         now_ms,
         opts
       ) do
    # The judgment read the item before a model call. It is routed only if it
    # still waits unchanged: revocation, a source turned off or a newer
    # collection may have withdrawn it meanwhile.
    # Provider reads happen before the item rows are locked.
    # The links the screening read travel as `linked`, and GitHub/Slack links
    # are re-checked once right before handoff so mid-screening merges or
    # replies attach only changed/new entries as `linked_after_screening`.
    # A matter whose links were not read before the screening is read now as
    # `linked_after_screening`, evidence the screening did not have, for which
    # the Router may withhold the matter.
    live_now_ms = max(now_ms, SystemsClock.system_time(:millisecond))

    if (QuietHours.code?(item) or get_in(item, ["assessment", "code_expiry_guard"]) == true) and
         ProactiveOtpFastPath.freshness(item, live_now_ms) == :expired do
      Closure.settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
        pool: QuietHours.pool_for(item, DateTime.from_unix!(live_now_ms, :millisecond)),
        decision: item["decision"],
        reason: "Verification code expired (> 10 minutes old)"
      )

      disposed({:ok, :quiet}, item, :code_expired)
    else
      do_route_judged(
        workspace,
        ctx,
        home,
        profile,
        conversation,
        item,
        message,
        live_now_ms,
        opts
      )
    end
  end

  defp do_route_judged(
         workspace,
         ctx,
         home,
         profile,
         conversation,
         item,
         message,
         now_ms,
         opts
       ) do
    direct_code? = QuietHours.direct_code_eligible?(item, message, now_ms)

    evidence =
      cond do
        direct_code? or is_map(item["due_thread"]) ->
          %{}

        Map.has_key?(item, "linked") ->
          recheck_linked(workspace, profile, item, min(@recheck_timeout_ms, optional_ms(opts)))

        true ->
          timeout_ms = min(@late_evidence_timeout_ms, optional_ms(opts))

          %{
            "linked_after_screening" =>
              bounded_read(timeout_ms, fn deadline ->
                CommaWeb.ProactiveEvidence.linked(
                  workspace,
                  profile.user_id,
                  profile.sources,
                  item,
                  deadline: deadline
                )
              end)
          }
      end

    evidence =
      if not direct_code? and is_list(item["research"]) and item["research"] != [],
        do: Map.put(evidence, "research", item["research"]),
        else: evidence

    evidence =
      if direct_code? do
        evidence
      else
        case CommaWeb.ProactiveExecution.resolve(
               workspace,
               ctx.group_id,
               profile.user_id,
               item,
               evidence
             ) do
          %{} = execution -> Map.put(evidence, "execution", execution)
          nil -> evidence
        end
      end

    app_active? = if(direct_code?, do: false, else: Comma.Accounts.present?(profile.user_id))

    evidence =
      if direct_code? do
        evidence
      else
        delivery =
          %{
            "app_active" => app_active?,
            "personal_targets" =>
              CommaWeb.ProactiveDelivery.personal_targets(workspace, profile.user_id),
            "notebook" => CommaWeb.ProactiveNotebook.locate(workspace, profile.user_id)
          }
          |> then(fn map ->
            if ProactiveMoment.moment?(item) do
              Map.put(
                map,
                "proactive_image_allowed",
                match?({:ok, _}, ProactiveImage.approved_config(%{workspace: workspace}))
              )
            else
              map
            end
          end)

        Map.put(evidence, "delivery", delivery)
      end

    entries = MailInteraction.entries(conversation)
    {key, _obs, current} = resolve_route_entry(entries, item, profile.user_id)
    item_continues = continues(item, key)

    prior_target =
      resolve_withdrawable_prior_target(entries, profile.user_id, item_continues, key, current)

    snapshot_tail_seq = Keyword.get(opts, :snapshot_tail_seq)

    verification =
      if prior_target && not direct_code? && is_nil(item["due_thread"]) do
        CommaWeb.ProactiveBriefing.verify_prior(
          workspace,
          ctx,
          profile,
          item,
          message,
          evidence,
          Keyword.merge(opts,
            continues: item_continues,
            prior_target: prior_target,
            time_left_ms: fn -> optional_ms(opts) end
          )
        )
      else
        :keep
      end

    case verification do
      :unverified ->
        Closure.retry([item])
        disposed({:ok, :quiet}, item, :unverified)

      {:withdraw, reason, closes_prior?} ->
        Logger.info(
          "proactive_check briefing_withdrawn pool=#{item["pool"]} decision=#{item["decision"]}"
        )

        assessment =
          (item["assessment"] || %{})
          |> Map.merge(%{
            "role" => "reference",
            "link" => "subscribed",
            "cost" => "",
            "due" => nil,
            "reversible" => true,
            "repeats" => false,
            "code" => false,
            "veto" => "briefing_withdrawn"
          })

        if closes_prior? and is_map(prior_target) do
          locked_close =
            with_item_lock(workspace, profile, item, fn ->
              if not commit_time_left?(opts) do
                {:error, :out_of_time}
              else
                case Closure.reconcile_withdrawn_prior(
                       ctx,
                       home,
                       profile,
                       prior_target,
                       item,
                       reason
                     ) do
                  :ok -> {:ok, :withdrawn}
                  {:error, err} -> {:error, err}
                end
              end
            end)

          case locked_close do
            {:ok, :withdrawn} ->
              Closure.settle_if_pending([item], "quiet", "normal", assessment,
                pool: item["pool"],
                decision: "briefing",
                veto: "briefing_withdrawn",
                reason: reason
              )

              disposed({:ok, :withdrawn}, item, :briefing_withdrawn)

            {:error, :withdrawn} ->
              disposed({:ok, :withdrawn}, item, :withdrawn)

            {:error, :out_of_time} ->
              disposed(out_of_time(), item, :out_of_time)

            {:error, err} ->
              disposed({:error, err}, item, :briefing_withdrawn_prior_failed)
          end
        else
          Closure.settle_if_pending([item], "quiet", "normal", assessment,
            pool: item["pool"],
            decision: "briefing",
            veto: "briefing_withdrawn",
            reason: reason
          )

          disposed({:ok, :withdrawn}, item, :briefing_withdrawn)
        end

      :keep ->
        delivery_mode =
          ProactiveDirectHome.delivery_mode(%{
            direct_code?: direct_code?,
            item: item,
            message: message,
            evidence: evidence,
            conversation: conversation,
            current: current,
            continues: item_continues,
            group_id: ctx.group_id,
            home: home,
            snapshot_tail_seq: snapshot_tail_seq
          })

        evidence =
          if delivery_mode == :direct and not direct_code? and is_nil(item["due_thread"]),
            do: CommaWeb.ProactiveBriefing.with_reply(evidence, item, opts),
            else: evidence

        route_opts = [
          delivery_mode: delivery_mode,
          profile: profile,
          snapshot_tail_seq: snapshot_tail_seq,
          locale: Keyword.get(opts, :locale),
          history: Keyword.get(opts, :history),
          job_deadline_ms: opts[:job_deadline_ms]
        ]

        _ = CommaWeb.ProactiveUnreadFallback.ensure_read_baseline(workspace)

        # Count the wait for any source item lock against the delivery deadline.
        commit_route = fn ->
          commit_now_ms = max(now_ms, SystemsClock.system_time(:millisecond))

          fresh_conv =
            case Conversations.get_group_conversation_record(ctx.group_id, home) do
              {:ok, %{} = conv} -> conv
              _ when is_map_key(item, "due_thread") -> nil
              _ -> conversation
            end

          commit_pool =
            item["pool"] ||
              QuietHours.pool_for(item, DateTime.from_unix!(commit_now_ms, :millisecond))

          quiet_until_ms =
            QuietHours.quiet_hours_until_ms(
              Map.get(profile, :timezone),
              item,
              commit_pool,
              commit_now_ms,
              conversation: fresh_conv,
              owner_id: profile.user_id
            )

          cond do
            is_nil(fresh_conv) ->
              {:error, :home_unavailable}

            is_map(item["due_thread"]) and not due_allowed?(fresh_conv, profile, commit_now_ms) ->
              {:error, :withdrawn}

            is_integer(quiet_until_ms) ->
              {:error, {:quiet_deferred, quiet_until_ms, commit_pool, commit_now_ms}}

            not commit_time_left?(opts) ->
              {:error, :out_of_time}

            true ->
              route(ctx, home, profile.user_id, fresh_conv, item, message, evidence, route_opts)
          end
        end

        routed =
          with_item_lock(workspace, profile, item, fn ->
            if item["meeting_prep"] != true and
                 (QuietHours.code?(item) or
                    get_in(item, ["assessment", "code_expiry_guard"]) == true) and
                 ProactiveOtpFastPath.freshness(
                   item,
                   max(now_ms, SystemsClock.system_time(:millisecond))
                 ) == :expired do
              {:error, :expired_code}
            else
              commit_route.()
            end
          end)

        case routed do
          {:error, {:quiet_deferred, quiet_until_ms, commit_pool, commit_now_ms}} ->
            defer_and_record_obligation(
              profile,
              item,
              commit_pool,
              "quiet_hours",
              quiet_until_ms,
              nil,
              commit_now_ms,
              Map.get(profile, :timezone),
              quiet_recheck: {ctx.group_id, home}
            )
            |> disposed(item, :quiet_hours)

          {:error, {:already_presented, _}} ->
            settle_covered(item, item)
            disposed({:ok, :quiet}, item, :already_routed)

          {:ok, %{mode: mode, entry: committed, key: routed_key, request_id: routed_request_id}} ->
            fallback_result =
              if mode == :direct do
                ProactiveDirectHome.enqueue_unread_fallback(
                  workspace,
                  profile.user_id,
                  home,
                  routed_key,
                  committed,
                  routed_request_id,
                  app_active?
                )
              else
                :skipped
              end

            case fallback_result do
              {:error, reason} ->
                Logger.warning(
                  "proactive_check direct_unread_fallback_enqueue_failed pool=#{item["pool"]} reason=#{inspect(reason)}"
                )

                disposed(
                  {:error, {:unread_fallback_enqueue_failed, reason}},
                  item,
                  :fallback_enqueue_failed
                )

              _ ->
                Closure.settle([item], "routed", item["urgency"], item["assessment"],
                  pool: item["pool"],
                  decision: item["decision"],
                  reason: item["reason"]
                )

                disposed({:ok, :routed}, item, :routed)
            end

          {:ok, _} ->
            Closure.settle([item], "routed", item["urgency"], item["assessment"],
              pool: item["pool"],
              decision: item["decision"],
              reason: item["reason"]
            )

            disposed({:ok, :routed}, item, :routed)

          {:error, :expired_code} ->
            live_now_ms = max(now_ms, SystemsClock.system_time(:millisecond))

            Closure.settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
              pool: QuietHours.pool_for(item, DateTime.from_unix!(live_now_ms, :millisecond)),
              decision: item["decision"],
              reason: "Verification code expired (> 10 minutes old)"
            )

            disposed({:ok, :quiet}, item, :code_expired)

          {:error, :out_of_time} ->
            disposed(out_of_time(), item, :out_of_time)

          {:error, :withdrawn} ->
            # Nothing is sent. The other judged items wait for the next check.
            disposed({:ok, :withdrawn}, item, :withdrawn)

          {:error, :proactive_disabled} ->
            latest = refresh_home(ctx, home, conversation)

            if MailInteraction.enabled?(latest, profile.user_id) do
              Closure.settle_mixed_scope_matter(latest, profile, item, "briefing", nil, now_ms)
              disposed({:ok, :quiet}, item, :scope_rule)
            else
              Closure.settle([item], "off")
              disposed({:ok, :off}, item, :proactive_disabled)
            end

          {:error, reason} when reason in [:mail_source_handled, :mail_source_changed] ->
            Closure.settle_if_pending([item], "quiet", item["urgency"], item["assessment"],
              decision: item["decision"],
              reason: "mail_source_race:" <> Atom.to_string(reason)
            )

            disposed({:ok, :quiet}, item, reason)

          {:error, _} = error ->
            disposed(error, item, :route_failed)
        end
    end
  end

  defp due_allowed?(conv, profile, at) do
    MailInteraction.enabled?(conv, profile.user_id) and
      is_nil(
        QuietHours.quiet_hours_until_ms(profile.timezone, %{}, "ordinary", at,
          conversation: conv,
          owner_id: profile.user_id
        )
      )
  end

  defp with_item_lock(workspace, profile, %{"due_thread" => review} = item, fun) do
    CommaWeb.ProactiveMorningBrief.while_due(workspace, profile, review, fn ->
      if is_nil(review.source) or CommaWeb.ProactiveCheck.current_source?(item),
        do: fun.(),
        else: {:error, :withdrawn}
    end)
  end

  defp with_item_lock(
         _,
         _,
         %{"meeting_prep" => true, "record" => %MemberSourceItem{} = record},
         fun
       ),
       do: MemberSourceItems.while_current(record, fun)

  defp with_item_lock(_, _, %{"meeting_prep" => true}, fun), do: fun.()

  defp with_item_lock(_, _, item, fun),
    do: MemberSourceItems.while_pending(item["record"], fun)

  # The Home matter this one only repeats, when the judgment says so (`repeats`:
  # a copy, a resend, another alert of the same failure, with no new cost,
  # deadline, person waiting or change of state). Within a day (a week once
  # handled), the matching key or earlier handled/quiet `continues` matter
  # absorbs it, unless the new judgment rates it higher, gives an earlier due
  # time or makes it reserve-eligible. A later step after the owner handled or
  # quieted it (that is not a copy) reaches the Router with the earlier matter
  # (`continues`).
  defp repeated(conversation, owner, key, item, now) do
    entries = MailInteraction.entries(conversation)
    earlier = get_in(item, ["assessment", "continues", "key"])

    [{key, :same}, {earlier, :continues}]
    |> Enum.filter(fn {matter_key, _} -> is_binary(matter_key) end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.find_value(fn {matter_key, relation} ->
      value = entries[matter_key]

      with true <- get_in(item, ["assessment", "repeats"]) == true,
           %{"owner_id" => ^owner, "urgency" => urgency} when is_binary(urgency) <- value,
           changed when is_integer(changed) <- value["changed_at"],
           true <-
             now - changed <
               if(value["state"] == "handled", do: @handled_repeat_ms, else: @repeat_ms),
           true <- relation == :same or value["state"] in ~w(handled quiet),
           false <- escalates?(item, value) do
        matter_key
      else
        _ -> nil
      end
    end)
  end

  defp repeated_moment(conversation, owner, item, now_ms) do
    if ProactiveMoment.moment?(item) do
      conversation
      |> MailInteraction.entries()
      |> Enum.find_value(fn {entry_key, entry} ->
        if ProactiveMoment.same_moment_entry?(entry, owner, item, now_ms), do: entry_key
      end)
    end
  end

  defp daily_capped_moment?(conversation, owner, item, now_ms, timezone) do
    if ProactiveMoment.moment?(item) do
      conversation
      |> MailInteraction.entries()
      |> Enum.any?(fn {_entry_key, entry} ->
        ProactiveMoment.daily_capped_entry?(entry, owner, item, now_ms, timezone)
      end)
    else
      false
    end
  end

  defp escalates?(item, value) do
    rank(item["urgency"]) > rank(value["urgency"]) or
      (item["pool"] == "reserve" and value["pool"] != "reserve") or
      earlier?(get_in(item, ["assessment", "due"]), get_in(value, ["assessment", "due"]))
  end

  defp rank(level), do: Enum.find_index(@levels_by_rank, &(&1 == level)) || -1

  defp earlier?(due, previous) do
    with {:ok, due, _} <- DateTime.from_iso8601(due || ""),
         previous <- DateTime.from_iso8601(previous || "") do
      case previous do
        {:ok, previous, _} -> DateTime.compare(due, previous) == :lt
        _ -> true
      end
    else
      _ -> false
    end
  end

  @doc false
  def with_attachments(ctx, %{"context" => %{"attachments" => "unread"}} = item) do
    case full_mail(ctx, item) do
      {:ok, read} -> read
      :error -> item
    end
  end

  def with_attachments(_ctx, item), do: item

  # The full text of a mail item whose pooled excerpt was cut off or whose
  # attachments were not read, read once through the owner's consented mail
  # account, with the text of its small text attachments. Other items or a
  # failed read leave the item as it is.
  defp full_mail(ctx, %{"toolkit" => toolkit, "messageId" => id, "context" => context} = item)
       when is_binary(id) and is_map(context) do
    with true <- ProactiveAttentionSource.full_mail?(toolkit),
         true <- context["truncated"] == true or context["attachments"] == "unread",
         {:ok, mail} <-
           CommaWeb.ProactiveMail.read(
             %{"message_id" => id, "connection_id" => item["sourceId"]},
             ctx
           ) do
      merge_full_mail(item, mail)
    else
      _ -> :error
    end
  end

  defp full_mail(_ctx, _item), do: :error

  @doc false
  def merge_full_mail(%{"messageId" => id, "context" => context} = item, %{} = mail)
      when is_binary(id) and is_map(context) do
    with %{"body" => body} = message when is_binary(body) <-
           Enum.find(mail["messages"] || [], &(&1["message_id"] == id)),
         body = String.trim(body),
         attachments = List.wrap(mail["attachments"]),
         parts =
           [body | attachment_texts(attachments)]
           |> Enum.reject(&(&1 == "")),
         true <- parts != [] do
      body_text =
        parts
        |> Enum.join("\n")
        |> String.replace(~r/\s+/u, " ")

      header_prefix = preserve_mail_headers(context["text"], get_in(item, ["facts", "sender"]))
      body_line = "body: " <> body_text
      text = if header_prefix == "", do: body_line, else: header_prefix <> "\n" <> body_line

      truncated? =
        message["truncated"] == true or
          Enum.any?(attachments, &(&1["truncated"] == true))

      read =
        context
        |> Map.put("scope", "full_message")
        |> Map.put("text", text)
        |> Map.put("truncated", truncated?)

      read =
        if context["attachments"] do
          Map.put(read, "attachments", if(mail["attachments_read"], do: "read", else: "unread"))
        else
          read
        end

      # A successful attachment listing can still contain files with no readable text.
      incomplete =
        body == "" or Enum.any?(attachments, &(&1["text"] in [nil, ""]))

      {:ok, Map.merge(item, %{"context" => read, "incompleteMail" => incomplete})}
    else
      _ -> :error
    end
  end

  def merge_full_mail(_item, _mail), do: :error

  defp preserve_mail_headers(prior_text, fallback_sender) do
    lines =
      if is_binary(prior_text) do
        prior_text
        |> String.split(~r/\r?\n/)
        |> Enum.take_while(&Regex.match?(~r/^\s*(?:sender|from|to|subject)\s*:/iu, &1))
      else
        []
      end

    has_sender? = Enum.any?(lines, &Regex.match?(~r/^\s*(?:sender|from)\s*:/iu, &1))

    lines =
      if not has_sender? and is_binary(fallback_sender) and String.trim(fallback_sender) != "" do
        ["sender: #{String.trim(fallback_sender)}" | lines]
      else
        lines
      end

    Enum.join(lines, "\n")
  end

  # Each attachment by name; a file that was not read says so.
  defp attachment_texts(attachments) do
    for %{"name" => name} = file <- attachments do
      case file["text"] do
        text when is_binary(text) ->
          "attachment #{name}" <>
            if(file["truncated"], do: " (cut off)", else: "") <> ":\n" <> text

        _ ->
          "attachment #{name} (#{file["content_type"]}, #{file["size"]} bytes): not read"
      end
    end
  end

  @doc "The consumer's view of one pooled item, with a candidate ID for the model."
  def view(%MemberSourceItem{} = record, now_ms \\ SystemsClock.system_time(:millisecond)) do
    facts =
      case record.facts do
        %{} = map ->
          if get_in(record.attention || %{}, ["assessment", "junk"]) == true and
               map["trust"] != "untrusted",
             do: Map.put(map, "trust", "untrusted"),
             else: map

        other ->
          if get_in(record.attention || %{}, ["assessment", "junk"]) == true,
            do: %{"trust" => "untrusted"},
            else: other
      end

    %{
      "record" => record,
      "sourceVersion" => record.fingerprint,
      "id" => "i#{record.id}",
      "sourceId" => record.source_id,
      "app" => record.app,
      "title" => record.title,
      "url" => record.url,
      "excerpt" => record.excerpt,
      "context" => record.context,
      "promptContext" => record.prompt_context,
      "relationship" => record.relationship,
      "recipient" => record.recipient,
      "facts" => facts,
      "toolkit" => record.toolkit,
      "threadId" => record.provider_ids["threadId"],
      "messageId" => record.provider_ids["messageId"],
      "arrivedAt" =>
        if(record.toolkit == "open_web",
          do: record.changed_at || record.first_seen_at,
          else: record.first_seen_at
        )
    }
    |> then(fn map ->
      case prior_attention_view(record.attention, now_ms) do
        nil -> map
        prior -> Map.put(map, "priorAttention", prior)
      end
    end)
  end

  @doc false
  def view_dismissed?(profile, view) do
    urls =
      (List.wrap(view["url"]) ++ Comma.MemberSourceItems.item_urls(view["record"]))
      |> Enum.uniq()

    Comma.Recommendations.dismissed_any?(
      profile,
      view["sourceId"],
      urls,
      Comma.Recommendations.handled_item_version_ms(view["record"])
    )
  end

  defp prior_attention_view(%{} = att, now_ms) do
    outcome = att["outcome"]
    due_at = att["due_at"]
    next_at = att["next_at"]
    due_ms = QuietHours.due_ms(%{"assessment" => att["assessment"]})

    # Quiet hours wake a matter early when its deadline is near: a due wakeup too.
    due? =
      is_integer(due_at) and
        (due_at <= now_ms or
           (att["reason"] == "quiet_hours" and is_integer(due_ms) and
              due_ms <= now_ms + QuietHours.pierce_due_ms()))

    waiting_recheck? =
      (outcome == "waiting" and is_integer(next_at) and next_at <= now_ms) or
        (outcome == "retry" and is_integer(att["waiting_anchor"]) and
           att["waiting_anchor"] <= now_ms)

    wake_reason =
      cond do
        due? and outcome in ["quiet", "deferred", "waiting"] ->
          "due_wakeup"

        waiting_recheck? ->
          "waiting_recheck"

        is_integer(next_at) and outcome in ["deferred", "waiting"] ->
          "budget_recheck"

        true ->
          nil
      end

    if is_binary(wake_reason) do
      waiting_since = att["waiting_since"] || att["at"]

      silent_hours =
        if wake_reason == "waiting_recheck" and is_integer(waiting_since) and
             now_ms >= waiting_since do
          div(now_ms - waiting_since, 3_600_000)
        end

      prior_assessment = att["assessment"] || %{}

      moment_window_open? =
        wake_reason == "due_wakeup" and ProactiveMoment.moment?(prior_assessment)

      %{
        "wakeReason" => wake_reason,
        "previousOutcome" => outcome,
        "due" => prior_assessment["due"],
        "moment" => if(moment_window_open?, do: ProactiveMoment.kind(prior_assessment)),
        "momentWindowOpen" => if(moment_window_open?, do: true),
        "reason" => att["reason"],
        "waitingChecks" => if(wake_reason == "waiting_recheck", do: att["waiting_checks"] || 0),
        "silentHours" => silent_hours
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()
    end
  end

  defp prior_attention_view(_, _now_ms), do: nil

  @doc false
  def reconcile_fresh_and_prep(fresh, []), do: {fresh, [], []}
  def reconcile_fresh_and_prep([], prep_items), do: {[], prep_items, []}

  def reconcile_fresh_and_prep(fresh, prep_items) do
    prep_ids =
      for %{"record" => %MemberSourceItem{id: id}} <- prep_items,
          is_binary(id),
          into: MapSet.new(),
          do: id

    {covered_by_prep, kept_fresh} =
      Enum.split_with(fresh, fn
        %{"record" => %MemberSourceItem{id: id}} = item ->
          MapSet.member?(prep_ids, id) and
            ProactiveAttentionSource.confirmed_calendar_matter?(item)

        _ ->
          false
      end)

    kept_fresh_ids =
      for %{"record" => %MemberSourceItem{id: id}} <- kept_fresh,
          is_binary(id),
          into: MapSet.new(),
          do: id

    kept_prep =
      Enum.reject(prep_items, fn
        %{"record" => %MemberSourceItem{id: id}} -> MapSet.member?(kept_fresh_ids, id)
        _ -> false
      end)

    {kept_fresh, kept_prep, covered_by_prep}
  end

  @doc false
  def already_routed?(routed, watched, item) do
    ref = Closure.reference(item)
    key = MailInteraction.key(item["sourceId"], ref["source_ref"])
    {_matched_key, observation, entry} = resolve_existing_entry(routed, item, nil)

    watched? =
      MapSet.member?(watched, key) or
        (String.starts_with?(ref["source_ref"], "slack:") and
           MapSet.member?(
             watched,
             MailInteraction.key(
               item["sourceId"],
               ProactiveRoutine.legacy_slack_source_ref(item["sourceId"], item["url"])
             )
           ))

    # The owner's active watch follows this matter and wakes the Router itself.
    watched? or
      (is_map(entry) and entry["message_id"] == observation and is_nil(entry["pending"]))
  end

  @doc false
  def resolve_existing_entry(routed, item, owner) do
    ref = Closure.reference(item)
    obs = ref["observation_id"]
    key = MailInteraction.key(item["sourceId"], ref["source_ref"])
    entry = routed[key]

    cond do
      exact_entry_match?(entry, item, obs, owner) ->
        {key, entry["message_id"], entry}

      legacy_match = find_legacy_slack_entry(routed, ref, item, owner) ->
        legacy_match

      is_map(entry) ->
        {key, obs, entry}

      true ->
        {key, obs, nil}
    end
  end

  defp exact_entry_match?(
         %{"message_id" => mid} = entry,
         item,
         current_obs,
         owner
       )
       when is_binary(mid) do
    owner_ok? = is_nil(owner) or entry["owner_id"] == owner
    account_ok? = is_nil(entry["account_id"]) or entry["account_id"] == item["sourceId"]

    url_ok? = is_nil(entry["source_url"]) or entry["source_url"] == item["url"]

    owner_ok? and account_ok? and same_observation?(item, current_obs, mid, url_ok?)
  end

  defp exact_entry_match?(_entry, _item, _current_obs, _owner), do: false

  @doc false
  def same_observation?(item, current, previous, url_matches?) do
    is_binary(previous) and
      (previous == current or (url_matches? and previous in prior_fingerprints(item)))
  end

  defp find_legacy_slack_entry(routed, ref, item, owner) do
    source_id = item["sourceId"]
    item_url = item["url"]

    if String.starts_with?(ref["source_ref"], "slack:") and is_binary(source_id) and
         is_binary(item_url) do
      legacy_key =
        MailInteraction.key(
          source_id,
          ProactiveRoutine.legacy_slack_source_ref(source_id, item_url)
        )

      case routed[legacy_key] do
        %{"account_id" => ^source_id, "source_url" => ^item_url, "message_id" => mid} = legacy
        when is_binary(mid) ->
          owner_ok? = is_nil(owner) or legacy["owner_id"] == owner

          if owner_ok? and same_observation?(item, ref["observation_id"], mid, true) do
            {legacy_key, mid, legacy}
          end

        _ ->
          nil
      end
    end
  end

  defp resolve_route_entry(routed, item, owner) do
    {key, obs, entry} = resolve_existing_entry(routed, item, owner)
    {key, obs, entry}
  end

  defp resolve_route_reference(routed, item, owner) do
    ref = Closure.reference(item)
    {key, obs, entry} = resolve_existing_entry(routed, item, owner)

    resolved_ref =
      if is_map(entry) do
        ref
        |> then(fn r ->
          if is_binary(entry["thread_id"]) and entry["thread_id"] != r["source_ref"],
            do: Map.put(r, "source_ref", entry["thread_id"]),
            else: r
        end)
        |> Map.put("observation_id", obs)
      else
        ref
      end

    {resolved_ref, key, entry}
  end

  defp prior_fingerprints(%{"record" => %MemberSourceItem{provider_ids: %{"_prior_fps" => fps}}})
       when is_list(fps),
       do: Enum.filter(fps, &is_binary/1)

  defp prior_fingerprints(_item), do: []

  # Matter keys of the owner's active watches (at most 17 rows per agent).
  @doc false
  def watched_keys(ctx, owner) do
    case SalixStore.Loops.proactive_monitors(ctx.agent_id) do
      {:ok, rows} ->
        for %{
              "status" => "active",
              "config" => %{"comma_proactive" => %{"user_id" => ^owner}} = config
            } <-
              rows,
            is_binary(config["source_ref"]),
            into: MapSet.new(),
            do:
              MailInteraction.key(
                CommaWeb.Proactive.source_account(config["source"] || %{}),
                config["source_ref"]
              )

      _ ->
        MapSet.new()
    end
  end

  defp bounded_read(timeout_ms, fun) when timeout_ms >= @min_read_ms,
    do: run_bounded_recheck(fun, timeout_ms)

  defp bounded_read(_timeout_ms, _fun), do: []

  defp recheck_linked(workspace, profile, item, timeout_ms) do
    previous = item["linked"]

    fresh =
      if CommaWeb.ProactiveEvidence.has_provider_targets?(profile.sources, item) do
        bounded_read(
          timeout_ms,
          fn deadline ->
            CommaWeb.ProactiveEvidence.linked(
              workspace,
              profile.user_id,
              profile.sources,
              item,
              web: false,
              allow_mirror: false,
              retry: false,
              strict_channel_after: true,
              deadline: deadline
            )
          end
        )
      else
        []
      end

    case CommaWeb.ProactiveEvidence.changed_entries(previous, fresh) do
      [] -> %{"linked" => previous}
      changed -> %{"linked" => previous, "linked_after_screening" => changed}
    end
  end

  @doc false
  def run_bounded_recheck(fun, timeout_ms)
      when is_function(fun, 1) and is_integer(timeout_ms) and timeout_ms > 0 do
    case SystemsRuntime.Proc.whereis(CommaWeb.ProactiveEvidence.Tasks) do
      nil ->
        []

      _pid ->
        deadline = CommaWeb.RecommendationMemberRead.deadline(timeout_ms)

        task =
          SystemsRuntime.TaskSupervisor.async_nolink(CommaWeb.ProactiveEvidence.Tasks, fn ->
            fun.(deadline)
          end)

        case SystemsClock.yield(task, timeout_ms) || SystemsRuntime.Task.ignore(task) do
          {:ok, result} when is_list(result) -> result
          _ -> []
        end
    end
  end

  @doc false
  def pending_present?(entry, key, obs, owner) do
    cmd = entry["pending"]["command"]

    is_binary(obs) and entry["owner_id"] == owner and entry["message_id"] == obs and
      cmd["action"] == "present" and cmd["key"] == key and
      ((is_map(cmd["direct_home"]) and cmd["message_id"] in [nil, obs]) or
         (cmd["message_id"] == obs and cmd["automatic"] == true and is_nil(cmd["direct_home"]) and
            cmd["request_id"] == check_request_id(key, obs)))
  end

  @doc false
  def recover_pending_present(workspace, ctx, home, profile, conversation, views) do
    owner = profile.user_id
    address = {ctx.group_id, home, owner, ctx.agent_id}
    entries = MailInteraction.entries(conversation)

    candidates =
      for item <- views do
        {key, obs, entry} = resolve_existing_entry(entries, item, owner)
        att = get_in(item, ["record", Access.key(:attention)]) || %{}

        signature =
          unless att["close_targets"] || att["outcome"] == "resolved", do: copy_signature(item)

        {signature, %{item: item, key: key, obs: obs, entry: entry, att: att}}
      end

    {jobs, remaining} =
      Enum.split_with(candidates, fn {_, job} ->
        job.att["close_targets"] || pending_present?(job.entry, job.key, job.obs, owner)
      end)

    # A newer version can expose an older reservation. Only retire proven
    # history here. The newer version still needs its own decision.
    superseded =
      for {_, %{entry: entry, key: key, obs: obs}} <- remaining,
          old = entry["message_id"],
          old != obs and pending_present?(entry, key, old, owner),
          entry["request_id"] == check_request_id(key, old) do
        {key, ConversationServer.reconcile_pending_present(address, entry, :cover_only)}
      end

    blocked =
      for {key, {:error, reason}} <- superseded,
          not match?({:already_presented, _}, reason),
          into: %{},
          do: {key, reason}

    prior =
      for {signature, job} <- remaining,
          signature,
          job.entry["owner_id"] == owner,
          job.entry["message_id"] == job.obs,
          is_nil(job.entry["pending"]),
          job.entry["presented_seq"] || job.entry["home_message_id"] || job.entry["covered_by"],
          do: {signature, job}

    earlier = for {_, job} <- prior, job.entry["covered_by"], do: {job.item, job.item}

    candidates =
      for {sig, job} <- remaining -- prior, sig, is_nil(job.entry["pending"]), do: {sig, job.item}

    {covered, failures, seen} = probe_copies({ctx, home, owner}, entries, candidates, jobs)

    seen = seen ++ Enum.map(prior, fn {sig, job} -> {sig, job.key} end)
    initial = {covered ++ earlier, Map.to_list(blocked) ++ failures, seen}

    # Check competitors before replay. A failed commit leaves its copies pending.
    probes =
      for {signature, job} = candidate <- jobs,
          duplicate_of(signature, List.delete(jobs, candidate)),
          into: %{},
          do: {job.key, ConversationServer.reconcile_pending_present(address, job.entry, :probe)}

    ordered = Enum.sort_by(jobs, fn {_, job} -> probes[job.key] == {:ok, false} end)

    {done, errors, seen} =
      Enum.reduce(ordered, initial, fn {signature, job}, {done, errors, seen} = acc ->
        %{item: item, key: key, entry: entry, att: att} = job
        cmd = entry["pending"]["command"]
        copy = duplicate_of(signature, seen)
        resume = fn mode -> ConversationServer.reconcile_pending_present(address, entry, mode) end

        result =
          cond do
            att["close_targets"] ->
              result = {:ok, {:settle, "resolved", att}}
              now = SystemsClock.system_time(:millisecond)

              with [] <-
                     Closure.settle_screened(ctx, home, profile, conversation, item, result, now),
                   do: :closed

            att["outcome"] == "resolved" ->
              with {:ok, _} <- resume.(%{"kind" => "resolved"}), do: :closed

            match?({:error, _}, probes[key]) ->
              probes[key]

            copy == :blocked ->
              :blocked

            true ->
              # An optional flag would let older actors replay a muted reservation.
              mode = if copy, do: %{"kind" => "duplicate"}, else: :retry_with_quiet

              with_item_lock(nil, nil, item, fn -> resume.(mode) end)
          end

        case result do
          status when status in [:closed, :blocked] ->
            acc

          {:ok, _} when is_binary(copy) ->
            case settle_copy(item, copy) do
              {:ok, :quiet} -> acc
              _ -> {done, errors, [{signature, :blocked} | seen]}
            end

          {:error, {:already_presented, _}} ->
            {[{item, cmd} | done], errors, [{signature, key} | seen]}

          {:ok, %{"state" => "quiet"}} ->
            Closure.settle_if_pending([item], "quiet", entry["urgency"], entry["assessment"],
              decision: "quiet",
              reason: "scope_rule",
              due_at: Closure.future_due(item, SystemsClock.system_time(:millisecond))
            )

            acc

          {:ok, committed} ->
            seen = [{signature, key} | seen]

            case ensure_routed_earlier_fallback(workspace, home, owner, %{key => committed}, item) do
              {:error, ^key, reason} ->
                {[item | done], [{key, reason} | errors], seen}

              :ok ->
                decision = committed["decision"] || cmd

                Closure.settle_if_pending(
                  [item],
                  "routed",
                  committed["urgency"],
                  committed["assessment"],
                  pool: committed["pool"],
                  decision: decision["decision"],
                  reason: decision["reason"]
                )

                {[item | done], errors, seen}
            end

          {:error, reason} ->
            failure = if is_map(cmd["direct_home"]), do: {key, reason}, else: {:router, reason}
            {done, [failure | errors], [{signature, :blocked} | seen]}
        end
      end)

    {proofs, routed} = Enum.split_with(done, &is_tuple/1)
    settled = settle_coverage(proofs, candidates, seen)

    fresh =
      for {signature, job} <- remaining,
          job.att["outcome"] != "resolved" and job.item not in settled,
          not Map.has_key?(blocked, job.key),
          duplicate_of(signature, seen) != :blocked,
          do: job.item

    refreshed =
      if jobs == [] and superseded == [],
        do: conversation,
        else: refresh_home(ctx, home, conversation)

    {Enum.reverse(routed) ++ Enum.map(proofs, &elem(&1, 0)), Enum.reverse(errors), fresh,
     refreshed}
  end

  defp settle_covered(item, command) do
    Closure.settle_if_pending(
      [Map.delete(item, "members")],
      "routed_earlier",
      command["urgency"],
      command["assessment"],
      pool: command["pool"],
      decision: command["decision"],
      reason: command["reason"]
    )
  end

  defp check_request_id(key, observation),
    do: "check:" <> Base.encode16(:crypto.hash(:sha256, key <> observation), case: :lower)

  defp route(ctx, home, owner, conversation, item, message, evidence, opts) do
    entries = MailInteraction.entries(conversation)
    {ref, key, current} = resolve_route_reference(entries, item, owner)
    read_recipe = ref["live_read"] || ref["read"]
    item_continues = continues(item, key)

    request_id =
      if item["due_thread"] do
        item["sourceVersion"]
      else
        check_request_id(key, ref["observation_id"])
      end

    channel =
      case Comma.ProviderDisplay.channel_label(
             item["toolkit"],
             get_in(item, ["facts", "channelName"])
           ) do
        ch when is_binary(ch) -> ch
        _ -> nil
      end

    delivery_mode =
      Keyword.get_lazy(opts, :delivery_mode, fn ->
        if Keyword.get(opts, :direct_code?, false), do: :direct_code, else: {:router, :default}
      end)

    text =
      cond do
        delivery_mode == :direct_code ->
          payload = ProactiveOtpFastPath.verification_code_payload(item, message)

          CommaWeb.Proactive.inline_source_link(
            message,
            item["url"],
            Keyword.get(opts, :locale),
            payload["code"]
          )

        ProactiveMoment.celebration?(item) or
            (ProactiveMoment.moment?(item) and
               ProactiveAttentionSource.confirmed_calendar_matter?(item)) ->
          String.trim(message)

        true ->
          ProactiveDirectHome.source_message(item, message, Keyword.get(opts, :locale))
      end

    scope =
      if delivery_mode == :direct_code,
        do: nil,
        else: SalixIM.ProactiveScope.from_item(item)

    provider_ids =
      item
      |> Map.take(~w(threadId messageId))
      |> Enum.reject(fn {_k, v} -> not is_binary(v) or String.trim(v) == "" end)
      |> Map.new()

    base_command =
      %{
        "action" => "present",
        "automatic" => true,
        "urgency" => item["urgency"],
        # The screening's decision: the Router delivers it, and withholds it
        # only for evidence the screening did not have.
        "decision" => item["decision"],
        "reason" => item["reason"],
        # The pool the handoff and the Router's notification may spend: the
        # reserve only for a reserve-eligible matter.
        "pool" => item["pool"],
        # What happens if the owner does nothing: cost, due time, reversibility.
        "assessment" => Map.delete(item["assessment"] || %{}, "continues"),
        # The earlier matter this one continues: the Router sees its decision,
        # and the notebook shows them together.
        "continues" => item_continues,
        # How the item reached the owner, such as through the junk folder.
        "relationship" => item["relationship"],
        "key" => key,
        "request_id" => request_id,
        "generation" => if(is_map(current), do: current["generation"]),
        "account_id" => item["sourceId"],
        "thread_id" => ref["source_ref"],
        "message_id" => ref["observation_id"],
        "subject" => item["title"],
        "source_url" => item["url"],
        "read" => read_recipe,
        "text" => text,
        # What the matter's links said when it was screened, plus any changed or
        # newly read GitHub/Slack entries from the pre-handoff re-check (or the
        # full read for a matter whose links were not read before screening).
        "linked" => evidence["linked"],
        "linked_after_screening" => evidence["linked_after_screening"],
        "research" => evidence["research"],
        "execution" => evidence["execution"],
        "delivery" => evidence["delivery"]
      }
      |> then(fn map ->
        if item["due_thread"] do
          deadline =
            QuietHours.quiet_hours_from_ms(
              opts[:profile].timezone,
              SystemsClock.system_time(:millisecond),
              conversation: conversation,
              owner_id: owner
            )

          Map.put(map, "present_before_ms", deadline)
        else
          map
        end
      end)
      |> then(fn map ->
        if map_size(provider_ids) > 0, do: Map.put(map, "provider_ids", provider_ids), else: map
      end)
      |> then(fn map ->
        if is_binary(channel), do: Map.put(map, "channel", channel), else: map
      end)
      |> then(fn map ->
        if direct_message_item?(item), do: Map.put(map, "direct_message", true), else: map
      end)
      |> then(fn map ->
        if is_map(scope), do: Map.put(map, "scope", scope), else: map
      end)

    command =
      case delivery_mode do
        :direct_code ->
          direct_meta =
            %{
              "proactive_direct" => true,
              "proactive_pool" => "code",
              "proactive_locale" => opts[:locale],
              "source_url" => item["url"]
            }
            |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
            |> Map.new()

          verification_code = ProactiveOtpFastPath.verification_code_payload(item, text)

          text_block =
            %{"type" => "text", "text" => text}
            |> then(fn block ->
              if is_map(verification_code),
                do: Map.put(block, "verification_code", verification_code),
                else: block
            end)

          service =
            case verification_code do
              %{"service" => s} when is_binary(s) and s != "" -> s
              _ -> nil
            end

          router_ctx =
            %{
              "account_id" => item["sourceId"],
              "toolkit" => item["toolkit"],
              "service" => service,
              "locale" => opts[:locale],
              "url" => item["url"],
              "read" => read_recipe,
              "pool" => "code"
            }
            |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
            |> Map.new()

          Map.put(base_command, "direct_home", %{
            "content" => [text_block],
            "metadata" => direct_meta,
            "kind" => "code",
            "reason" => "direct_verification_code",
            "client_request_prefix" => "proactive-code:",
            "context_key_prefix" => "proactive-code-ctx:",
            "event_type" => "proactive_code_notified",
            "advise_router" => false,
            "router_context" => router_ctx
          })

        :direct ->
          profile = Keyword.get(opts, :profile, %{})
          snapshot_tail_seq = Keyword.get(opts, :snapshot_tail_seq)

          Map.put(
            base_command,
            "direct_home",
            ProactiveDirectHome.build(%{
              visible_text: text,
              home: home,
              item: item,
              message: message,
              evidence: evidence,
              profile: profile,
              locale: Keyword.get(opts, :locale),
              history: Keyword.get(opts, :history),
              read_recipe: read_recipe,
              channel: channel,
              continues: item_continues,
              snapshot_tail_seq: snapshot_tail_seq
            })
          )

        {:router, reason} ->
          Logger.info(
            "proactive_check route_mode=router reason=#{reason} pool=#{item["pool"] || "ordinary"}"
          )

          base_command
      end

    command =
      if match?("check:" <> _, request_id) and is_map(command["direct_home"]) do
        put_in(
          command,
          ["direct_home", "metadata", "generation"],
          (command["generation"] || 0) + 1
        )
      else
        command
      end

    with {:ok, command} <- HomeMail.retire_completed_task(command, ctx, home) do
      case ConversationServer.mail_interaction(ctx.group_id, home, owner, ctx.agent_id, command) do
        {:ok, committed} ->
          mode = if delivery_mode in [:direct, :direct_code], do: delivery_mode, else: :router
          {:ok, %{entry: committed, mode: mode, key: key, request_id: request_id}}

        {:error, reason}
        when reason in [
               :direct_home_owner_activity,
               :direct_home_precondition_failed,
               :direct_home_invalid_content
             ] and delivery_mode == :direct ->
          Logger.info(
            "proactive_check direct_home_escalated reason=#{reason} pool=#{item["pool"] || "ordinary"}"
          )

          router_command = Map.delete(command, "direct_home")

          # The refused direct delivery committed nothing, so the matter may
          # still wait for the next check.
          with true <- commit_time_left?(opts) || {:error, :out_of_time},
               {:ok, committed} <-
                 ConversationServer.mail_interaction(
                   ctx.group_id,
                   home,
                   owner,
                   ctx.agent_id,
                   router_command
                 ) do
            {:ok, %{entry: committed, mode: :router, key: key, request_id: request_id}}
          end

        error ->
          error
      end
    end
  end

  # The earlier matter the judgment linked, unless it is this matter itself.
  defp continues(item, key) do
    case get_in(item, ["assessment", "continues"]) do
      %{"key" => earlier} = matter when earlier != key -> matter
      _ -> nil
    end
  end

  defp resolve_withdrawable_prior_target(entries, owner, %{"key" => target_key}, _key, _current)
       when is_map(entries) and is_binary(owner) and is_binary(target_key) do
    case Map.get(entries, target_key) do
      entry when is_map(entry) ->
        if closable_prior_entry?(entry, owner),
          do: build_prior_target(target_key, entry),
          else: nil

      _ ->
        nil
    end
  end

  defp resolve_withdrawable_prior_target(_entries, owner, nil, key, current)
       when is_binary(owner) and is_binary(key) and is_map(current) do
    if closable_prior_entry?(current, owner), do: build_prior_target(key, current), else: nil
  end

  defp resolve_withdrawable_prior_target(_entries, _owner, _continues, _key, _current), do: nil

  defp closable_prior_entry?(
         %{
           "owner_id" => owner_id,
           "state" => "active",
           "automatic" => true,
           "decision" => %{"decision" => "notify"},
           "generation" => generation
         } = entry,
         owner
       )
       when owner_id == owner and is_integer(generation) do
    is_nil(entry["task_id"]) and is_nil(entry["schedule_id"])
  end

  defp closable_prior_entry?(_entry, _owner), do: false

  defp build_prior_target(target_key, entry) do
    %{
      key: target_key,
      generation: entry["generation"],
      summary:
        %{
          "subject" => entry["subject"],
          "state" => entry["state"],
          "decision" => get_in(entry, ["decision", "decision"]),
          "reason" => get_in(entry, ["decision", "reason"]),
          "advisedText" => entry["advised_text"]
        }
        |> Map.reject(fn {_k, v} -> v in [nil, ""] end)
    }
  end

  @doc false
  def direct_message_item?(item) when is_map(item) do
    facts = if is_map(item["facts"]), do: item["facts"], else: %{}
    chat_type = facts["chatType"] || facts["chat_type"]
    url = item["url"]

    item["relationship"] == "direct_message_to_you" or
      chat_type == "p2p" or
      (is_binary(url) and Regex.match?(~r{/archives/D[A-Z0-9]+(?:/|\?|$)}i, url))
  end

  def direct_message_item?(_item), do: false
end
