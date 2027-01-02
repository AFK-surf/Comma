defmodule CommaWeb.ProactiveCheck.Closure do
  @moduledoc """
  Post-screening settlement, mixed-scope settlement, resolved-interaction
  reconciliation, assigned-obligation tracking, and retry/failure write-back
  for `CommaWeb.ProactiveCheck`.
  """

  require Logger

  alias Comma.Data.{MemberSourceItem, RecommendationProfile}
  alias Comma.MemberSourceItems

  alias CommaWeb.{
    ProactiveAttentionSource,
    ProactiveMatters,
    ProactiveRoutine,
    ProactiveUnreadFallback
  }

  alias CommaWeb.ProactiveCheck.{Cooldowns, Delivery, QuietHours, Screening}
  alias SalixIM.{ConversationServer, Conversations, MailInteraction}

  @prep_min_lead_ms 5 * 60 * 1000
  @prep_retry_backoff_ms 180_000
  @assigned_obligation_min_lead_ms 24 * 3_600_000

  @doc false
  def reference(%{"meeting_prep" => true} = item) do
    ref =
      "meeting_prep:" <>
        Base.encode16(
          :crypto.hash(
            :sha256,
            "#{item["sourceId"]}:#{item["url"]}:#{item["prep_start_ms"]}"
          ),
          case: :lower
        )

    %{
      "source_ref" => ref,
      "observation_id" => item["sourceVersion"] || "prep:#{item["prep_start_ms"]}",
      "live_read" => nil,
      "read" => %{"tool" => "recommendation.read", "arguments" => %{}}
    }
  end

  def reference(%{"sourceId" => "internal:open_web", "url" => url} = item)
      when is_binary(url) and url != "" do
    canonical = SalixAgent.ProactiveHandoffGuard.normalize_open_web_url(url) || String.trim(url)

    supporting =
      for raw <- List.wrap(get_in(item, ["facts", "supportingUrls"])),
          {:ok, clean} <- [CommaWeb.ProactiveEvidence.sanitize_public_fetch_url(raw)],
          norm = SalixAgent.ProactiveHandoffGuard.normalize_open_web_url(clean) || clean,
          norm != canonical,
          uniq: true,
          do: norm

    read_urls = [canonical | Enum.take(supporting, 2)]

    %{
      "source_ref" => Base.encode16(:crypto.hash(:sha256, canonical), case: :lower),
      "observation_id" => item["sourceVersion"] || "open_web",
      "live_read" => %{"tool" => "web.read_pages", "arguments" => %{"urls" => read_urls}},
      "read" => %{"tool" => "web.read_pages", "arguments" => %{"urls" => read_urls}}
    }
  end

  def reference(item),
    do:
      ProactiveRoutine.reference(
        item["sourceId"],
        item["url"],
        item["promptContext"],
        item["threadId"],
        item["messageId"],
        item["sourceVersion"],
        item["toolkit"]
      )

  @doc false
  def item_key(item) do
    ref = reference(item)
    MailInteraction.key(item["sourceId"], ref["source_ref"])
  end

  # One screened matter: settled now, or a handoff to dispose.
  @doc false
  def settle_screened(
        _ctx,
        _home,
        _profile,
        _conversation,
        %{"due_thread" => review},
        result,
        _now
      ) do
    case result do
      {:ok, {:handoff, item, message}} ->
        [{item, message}]

      {:ok, {tag, _, _}} when tag in [:settle, :settle_local] ->
        defer_thread(review)
        []

      _ ->
        Comma.OpenThreads.retry_review(review.profile_id, [review.version], review.day)
        []
    end
  end

  def settle_screened(ctx, home, profile, conversation, matter, result, now) do
    case result do
      {:ok, {:handoff, item, message}} ->
        Logger.info("proactive_attention decision=#{item["decision"]} routed=true")
        [{item, message}]

      {:ok, {tag, decision, assessment}} when tag in [:settle, :settle_local] ->
        Logger.info("proactive_attention decision=#{decision} routed=false")

        veto = assessment["veto"]
        if is_binary(veto), do: Logger.info("proactive_attention_veto reason=#{veto}")

        cond do
          tag == :settle_local and decision == "resolved" and
              assessment["pregate_local_resolved"] == true ->
            settle_if_pending(
              [matter],
              "quiet",
              "normal",
              Map.delete(assessment, "reason"),
              decision: "resolved",
              reason: assessment["reason"],
              due_at: nil
            )

            []

          decision == "resolved" and match?([_, _ | _], matter["members"]) ->
            Enum.reduce(matter["members"], [], fn member, acc ->
              {item, judgment} =
                if member["id"] == matter["id"],
                  do: {Map.delete(matter, "members"), assessment},
                  else: {member, Map.delete(assessment, "continues")}

              result = {:ok, {tag, decision, judgment}}

              case settle_screened(ctx, home, profile, conversation, item, result, now) do
                [] -> acc
                error -> error
              end
            end)

          decision == "resolved" ->
            with :ok <- maybe_close(ctx, home, profile, conversation, matter, assessment) do
              settle(
                [matter],
                decision,
                QuietHours.urgency(decision),
                Map.delete(assessment, "reason"),
                decision: decision,
                reason: assessment["reason"],
                due_at:
                  QuietHours.due_wake_for(matter, assessment, now, Map.get(profile, :timezone))
              )

              if not QuietHours.synthetic?(matter) do
                _ =
                  Comma.OpenThreads.resolve_by_url(profile.id, matter["url"],
                    now: DateTime.from_unix!(now * 1_000, :microsecond),
                    source_id: matter["sourceId"]
                  )
              end

              []
            end

          true ->
            outcome =
              if decision == "signal", do: "quiet", else: QuietHours.outcome(assessment["role"])

            if Enum.any?(
                 ~w(scope_rule_mixed scope_muted scope_brief_only),
                 &(assessment[&1] == true)
               ) do
              settle_mixed_scope_matter(conversation, profile, matter, decision, assessment, now)
            else
              due_at =
                QuietHours.due_wake_for(matter, assessment, now, Map.get(profile, :timezone))

              settle_opts =
                [
                  decision: decision,
                  reason: assessment["reason"],
                  due_at: due_at
                ] ++
                  waiting_schedule_opts(
                    matter,
                    outcome,
                    due_at,
                    now,
                    Map.get(profile, :timezone)
                  )

              {_updated, settled_ids} =
                settle_if_pending_with_ids(
                  [matter],
                  outcome,
                  QuietHours.urgency(decision),
                  if(decision == "signal",
                    do: assessment,
                    else: Map.delete(assessment, "reason")
                  ),
                  settle_opts
                )

              if primary_record_settled?(matter, settled_ids) do
                maybe_record_assigned_obligation(profile, matter, assessment, now)
              end
            end

            []
        end

      {:ok, :unclear} ->
        # The evidence could not tell, so nothing settles. The matter is
        # screened again, a bounded number of times.
        retry([matter])
        []

      {:error, reason} when reason in [:invalid_attention_decision, :invalid_briefing_content] ->
        # An unusable answer decides nothing: the items keep waiting and are
        # screened again, a bounded number of times, instead of discarding other
        # matters in the batch.
        retry([matter], reason)
        []

      {:error, :dependency_saturated} ->
        # Leave saturated items pending untouched while other matters settle.
        Logger.warning(
          "proactive_check judgment_saturated items=#{length(ProactiveMatters.items([matter]))}"
        )

        []

      {:error, :batch_aborted} ->
        []

      {:error, {:provider_unavailable, provider_reason, _retry_after_ms}}
      when provider_reason in ["http_403", "http_404"] ->
        # Reached only when peer matters in the same batch succeeded, indicating
        # a content/item-specific 403/404 rather than an account-wide outage.
        Logger.warning(
          "proactive_check judgment_failed reason=#{provider_reason} " <>
            "items=#{length(ProactiveMatters.items([matter]))}"
        )

        failed([matter], {:model_error, "permanent_provider_error"})
        []

      {:error, reason} ->
        # The model could not finish (a timeout or an item-level permanent
        # provider error). The items stay pending with the failure counted and
        # are screened again after a backoff (`batch/2`).
        Logger.warning(
          "proactive_check judgment_failed reason=#{inspect(reason, limit: 3)} " <>
            "items=#{length(ProactiveMatters.items([matter]))}"
        )

        failed([matter], reason)
        []
    end
  end

  def settle_suppressed(items, conversation, profile, now, decision \\ "briefing") do
    rules = MailInteraction.active_scope_rules(conversation, profile.user_id, now)

    Enum.reject(items, fn item ->
      case Screening.matched_scope_rule(item, rules, now) do
        {:matched, mode, key, label} ->
          flag = "scope_" <> mode
          reason = if mode == "muted", do: "Muted", else: "Downgraded to daily brief"

          assessment = %{
            "role" => "reference",
            "link" => "subscribed",
            "cost" => "",
            "due" => nil,
            "reversible" => true,
            "repeats" => false,
            "code" => false,
            "quietReason" => flag,
            flag => true,
            "scope_key" => key,
            "scope_label" => label
          }

          settle_if_pending_with_ids(
            [item],
            QuietHours.outcome("reference"),
            QuietHours.urgency(decision),
            assessment,
            decision: decision,
            reason: "#{reason} by owner scope rule (#{label})",
            due_at: future_due(item, now)
          )

          true

        :none ->
          false
      end
    end)
  end

  def future_due(item, now) do
    due = get_in(item, ["record", Access.key(:attention), "due_at"])
    if is_integer(due) and due > now, do: due
  end

  @doc false
  def settle_mixed_scope_matter(conversation, profile, matter, decision, _assessment, now) do
    ProactiveMatters.items([matter])
    |> Enum.map(&Map.delete(&1, "members"))
    |> settle_suppressed(conversation, profile, now, decision)

    :ok
  end

  defp maybe_close(ctx, home, profile, conversation, matter, assessment) do
    if QuietHours.synthetic?(matter),
      do: :ok,
      else: reconcile_resolved_interaction(ctx, home, profile, conversation, matter, assessment)
  end

  defp reconcile_resolved_interaction(
         %{group_id: group_id, agent_id: agent_id},
         home,
         %RecommendationProfile{user_id: owner} = profile,
         conversation,
         matter,
         assessment
       )
       when is_binary(group_id) and is_binary(agent_id) and is_binary(home) and is_binary(owner) and
              is_map(conversation) do
    snapshot = MailInteraction.entries(conversation)

    {primary, obs, previous} =
      if is_binary(matter["sourceId"]),
        do: Delivery.resolve_existing_entry(snapshot, matter, owner),
        else: {nil, nil, nil}

    targets =
      get_in(matter, ["record", Access.key(:attention), "close_targets"]) ||
        for key <- Enum.uniq([primary, get_in(assessment, ["continues", "key"])]),
            is_binary(key) and is_map(snapshot[key]) do
          entry = snapshot[key]

          %{
            "key" => key,
            "generation" => entry["generation"],
            "command" => MailInteraction.command_witness(entry),
            "cancel" =>
              key == primary and Delivery.pending_present?(previous, primary, obs, owner)
          }
        end

    result =
      with [_ | _] <- targets do
        case Conversations.get_group_conversation_record(group_id, home) do
          {:ok, fresh} ->
            close_entries({group_id, home, agent_id}, profile, matter, assessment, fresh, targets)

          error ->
            {error, targets}
        end
      end

    case result do
      [] ->
        :ok

      {error, remaining} ->
        settle_if_pending([matter], "retry", nil, nil,
          decision: "resolved",
          reason: assessment["reason"],
          close_targets: remaining
        )

        error
    end
  end

  defp reconcile_resolved_interaction(_, _, _, _, _, _), do: :ok

  defp close_entries({group_id, home, agent_id}, profile, matter, assessment, fresh, targets) do
    owner = profile.user_id

    resolution =
      %{
        "kind" => "resolved",
        "title" => clip_resolution_text(matter["title"], 160),
        "url" => matter["url"],
        "summary" =>
          clip_resolution_text(
            assessment["reason"] || matter["excerpt"] || matter["title"],
            300
          )
      }
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

    entries = MailInteraction.entries(fresh)

    quiet_until_ms =
      QuietHours.quiet_hours_until_ms(
        profile.timezone,
        %{},
        "ordinary",
        SystemsClock.system_time(:millisecond),
        conversation: fresh,
        owner_id: owner
      )

    send_command = fn cmd ->
      case ConversationServer.mail_interaction(group_id, home, owner, agent_id, cmd) do
        {:error, reason} -> {:error, reason, MailInteraction.command_witness(cmd)}
        ok -> ok
      end
    end

    Enum.reduce_while(targets, targets, fn target, [_ | rest] = remaining ->
      key = target["key"]
      entry = entries[key]
      witness = MailInteraction.command_witness(entry)

      changed? =
        target["command"] != witness or target["generation"] != entry["generation"] or
          entry["owner_id"] != owner

      cancel? = target["cancel"] and not is_nil(entry["pending"])

      pending_close? =
        is_map(witness) and witness == target["close"] and entry["owner_id"] == owner and
          is_integer(target["generation"]) and entry["generation"] == target["generation"] + 1

      case entry do
        %{"pending" => %{"command" => cmd}} when pending_close? and is_map(cmd) ->
          send_command.(cmd)

        _ when changed? ->
          :ok

        _ when cancel? ->
          address = {group_id, home, owner, agent_id}
          ConversationServer.reconcile_pending_present(address, entry, resolution)

        %{"pending" => pending} when not is_nil(pending) ->
          {:error, :mail_operation_pending}

        %{
          "owner_id" => ^owner,
          "state" => "active",
          "automatic" => true,
          "generation" => generation
        } = entry
        when is_integer(generation) ->
          if is_nil(entry["task_id"]) and is_nil(entry["schedule_id"]) do
            obs =
              :crypto.hash(
                :sha256,
                "#{key}:#{generation}:#{matter["sourceVersion"] || matter["id"]}"
              )
              |> Base.encode16(case: :lower)
              |> binary_part(0, 24)

            handle = fn prefix, detail ->
              send_command.(%{
                "action" => "handled",
                "key" => key,
                "generation" => generation,
                "request_id" => prefix <> obs,
                "resolution" => detail
              })
            end

            case advised_owner_text(group_id, home, agent_id, key, entry) do
              {:ok, prior_advice} ->
                if owner_replied_in_evidence?(matter) do
                  handle.("resolved_owner_replied:", Map.put(resolution, "owner_replied", true))
                else
                  closure_text = closure_summary(matter, assessment, entry)

                  if is_integer(quiet_until_ms) do
                    # Overnight / quiet-window closure: close MailInteraction
                    # atomically right now (cancelling unread IM fallback and
                    # preventing stale follow-ups) and enqueue the pre-rendered
                    # closure note with post-enqueue quiet-window reconciliation.
                    detail = Map.put(resolution, "advice_closed", true)

                    case handle.("close_advice_quiet:", detail) do
                      {:ok, _} ->
                        payload =
                          %{
                            "workspace_id" => profile.workspace_id,
                            "group_id" => group_id,
                            "home_id" => home,
                            "owner_id" => owner,
                            "router_agent_id" => agent_id,
                            "key" => key,
                            "obs" => obs,
                            "subject" => entry["subject"] || matter["title"] || "",
                            "url" => matter["url"] || entry["source_url"],
                            "scope" => SalixIM.ProactiveScope.from_entry(entry),
                            "closure_text" => closure_text,
                            "prior_advice" => clip_resolution_text(prior_advice, 400),
                            "resolution" => resolution
                          }
                          |> Map.reject(fn {k, v} -> k == "prior_advice" and v in [nil, ""] end)

                        case CommaWeb.ProactiveDeferredDelivery.enqueue_close_advice(
                               payload,
                               quiet_until_ms
                             ) do
                          {:ok, _} ->
                            Logger.info(
                              "proactive_check closed_advice_deferred key=#{key} generation=#{generation} deliver_at=#{quiet_until_ms}"
                            )

                          {:error, reason} ->
                            Logger.warning(
                              "proactive_check close_advice_defer_enqueue_failed key=#{key} generation=#{generation} reason=#{inspect(reason)}"
                            )
                        end

                      error ->
                        error
                    end
                  else
                    close_cmd =
                      %{
                        "action" => "close_advice",
                        "key" => key,
                        "generation" => generation,
                        "request_id" => "close_advice:" <> obs,
                        "text" => closure_text,
                        "prior_advice" => clip_resolution_text(prior_advice, 400),
                        "resolution" => resolution
                      }
                      |> Map.reject(fn {k, v} -> k == "prior_advice" and v in [nil, ""] end)

                    case send_command.(close_cmd) do
                      {:ok, _} ->
                        Logger.info(
                          "proactive_check closed_advice key=#{key} generation=#{generation}"
                        )

                      {:error, :proactive_disabled, _} ->
                        handle.("resolved:", resolution)

                      error ->
                        error
                    end
                  end
                end

              :not_advised ->
                handle.("resolved:", resolution)
            end
          end

        _ ->
          :ok
      end
      |> case do
        {:error, reason, close} ->
          {:halt, {{:error, reason}, [Map.put(target, "close", close) | rest]}}

        {:error, _} = error ->
          {:halt, {error, remaining}}

        _ ->
          {:cont, rest}
      end
    end)
  end

  @doc false
  def reconcile_withdrawn_prior(
        %{group_id: group_id, agent_id: agent_id},
        home,
        %RecommendationProfile{user_id: owner},
        %{key: key, generation: generation},
        item,
        reason
      )
      when is_binary(group_id) and is_binary(agent_id) and is_binary(home) and is_binary(owner) and
             is_binary(key) and is_integer(generation) and is_map(item) and is_binary(reason) do
    resolution =
      %{
        "kind" => "resolved",
        "title" => clip_resolution_text(item["title"], 160),
        "url" => item["url"],
        "summary" => clip_resolution_text(reason, 300)
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()

    obs =
      :crypto.hash(
        :sha256,
        "#{key}:#{generation}:#{item["sourceVersion"] || item["id"]}:briefing_withdrawn"
      )
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)

    case ConversationServer.mail_interaction(group_id, home, owner, agent_id, %{
           "action" => "handled",
           "key" => key,
           "generation" => generation,
           "request_id" => "briefing_withdrawn:" <> obs,
           "require_unlinked" => true,
           "resolution" => resolution
         }) do
      {:ok, _} ->
        :ok

      {:error, stale}
      when stale in [
             :mail_source_changed,
             :mail_source_handled,
             :mail_close_advice_not_eligible,
             :mail_source_not_found
           ] ->
        Logger.info(
          "proactive_check briefing_withdrawn_prior_stale key=#{key} generation=#{generation} reason=#{stale}"
        )

        :ok

      {:error, :mail_operation_pending} = pending ->
        pending

      {:error, err} ->
        Logger.warning(
          "proactive_check briefing_withdrawn_prior_failed key=#{key} generation=#{generation} reason=#{inspect(err)}"
        )

        {:error, {:briefing_withdrawn_prior_failed, err}}
    end
  end

  def reconcile_withdrawn_prior(
        _ctx,
        _home,
        _profile,
        _prior_target,
        _item,
        _reason
      ),
      do: :ok

  @doc false
  def delivered_advice_text(group_id, home, agent_id, key, entry) do
    if get_in(entry, ["decision", "decision"]) == "notify" do
      cond do
        is_binary(entry["home_message_id"]) and entry["home_message_id"] != "" ->
          case lookup_home_message_text(group_id, home, entry["home_message_id"]) do
            text when is_binary(text) and text != "" -> {:ok, text}
            _ -> stored_advised_text(entry)
          end

        is_integer(entry["presented_seq"]) and entry["presented_seq"] > 0 ->
          case lookup_presented_reminder_text(
                 group_id,
                 home,
                 agent_id,
                 key,
                 entry["presented_seq"]
               ) do
            {:ok, text} when is_binary(text) and text != "" -> {:ok, text}
            _ -> stored_advised_text(entry)
          end

        true ->
          stored_advised_text(entry)
      end
    else
      :not_advised
    end
  end

  defp stored_advised_text(%{"advised_text" => text}) when is_binary(text) do
    trimmed = String.trim(text)
    if trimmed != "", do: {:ok, trimmed}, else: :not_advised
  end

  defp stored_advised_text(_entry), do: :not_advised

  defp lookup_presented_reminder_text(group_id, home, agent_id, key, presented_seq) do
    case Conversations.list_group_conversation_message_page(group_id, home,
           after: presented_seq,
           limit: 30
         ) do
      {:ok, %{"messages" => messages}} when is_list(messages) ->
        after_presented =
          Enum.filter(
            messages,
            &(is_integer(&1["seq"]) and &1["seq"] > presented_seq)
          )

        case ProactiveUnreadFallback.find_reminder_message(after_presented, agent_id, key) do
          {:ok, _seq, text} when is_binary(text) ->
            trimmed = String.trim(text)
            if trimmed != "", do: {:ok, trimmed}, else: :not_found

          _ ->
            :not_found
        end

      _ ->
        :not_found
    end
  end

  @doc false
  def advised_owner_text(group_id, home, agent_id, key, entry) do
    if get_in(entry, ["decision", "decision"]) == "notify" do
      cond do
        is_binary(entry["home_message_id"]) and entry["home_message_id"] != "" ->
          case delivered_advice_text(group_id, home, agent_id, key, entry) do
            {:ok, text} -> {:ok, text}
            :not_advised -> {:ok, nil}
          end

        is_integer(entry["presented_seq"]) and entry["presented_seq"] > 0 ->
          case lookup_presented_reminder_text(
                 group_id,
                 home,
                 agent_id,
                 key,
                 entry["presented_seq"]
               ) do
            {:ok, text} -> {:ok, text}
            :not_found -> :not_advised
          end

        true ->
          :not_advised
      end
    else
      :not_advised
    end
  end

  defp lookup_home_message_text(group_id, home, message_id) do
    case Conversations.get_group_conversation_message(group_id, home, message_id) do
      {:ok, %{"content" => blocks}} when is_list(blocks) ->
        blocks
        |> Enum.reject(&SalixIM.ConversationQuestion.fallback?/1)
        |> Enum.flat_map(fn
          %{"type" => "text", "text" => text} when is_binary(text) -> [String.trim(text)]
          _ -> []
        end)
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n\n")
        |> case do
          "" -> nil
          text -> text
        end

      _ ->
        nil
    end
  end

  defp owner_replied_in_evidence?(matter) when is_map(matter) do
    matter
    |> Map.get("linked")
    |> List.wrap()
    |> Enum.any?(fn
      %{"kind" => "slack_channel_after"} -> false
      %{"owner_replied" => true} -> true
      %{"ownerReplied" => true} -> true
      _ -> false
    end)
  end

  defp owner_replied_in_evidence?(_matter), do: false

  defp closure_summary(matter, assessment, entry) do
    summary =
      [assessment["reason"], matter["title"], matter["excerpt"], entry["subject"]]
      |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
      |> Kernel.||("Previously advised matter is now resolved.")
      |> String.trim()

    clip_resolution_text(summary, 1_000)
  end

  defp clip_resolution_text(text, max) when is_binary(text) do
    trimmed = String.trim(text)

    if String.length(trimmed) > max,
      do: String.slice(trimmed, 0, max - 1) <> "…",
      else: trimmed
  end

  defp clip_resolution_text(_other, _max), do: nil

  @doc false
  def maybe_record_assigned_obligation(_profile, %{"due_thread" => _}, _assessment, _now), do: :ok

  def maybe_record_assigned_obligation(
        %RecommendationProfile{id: profile_id} = profile,
        matter,
        assessment,
        now_ms
      )
      when is_binary(profile_id) and is_map(matter) and is_map(assessment) do
    role = assessment["role"] || matter["role"]
    link = assessment["link"] || matter["link"]
    due_iso = assessment["due"]

    with true <- not QuietHours.synthetic?(matter),
         true <- not QuietHours.junk_matter?(matter),
         true <- not CommaWeb.ProactiveMoment.moment?(assessment),
         true <- not ProactiveAttentionSource.confirmed_calendar_matter?(matter),
         true <- role == "act" and link not in ~w(subscribed none),
         true <- is_binary(due_iso) and due_iso != "",
         {:ok, due_dt, _offset} <- DateTime.from_iso8601(due_iso),
         true <-
           DateTime.to_unix(due_dt, :millisecond) - now_ms >= @assigned_obligation_min_lead_ms,
         source_id when is_binary(source_id) and source_id != "" <- matter["sourceId"],
         url when is_binary(url) and url != "" <- matter["url"] do
      tz = profile.timezone || "Etc/UTC"

      due_on =
        case DateTime.shift_zone(due_dt, tz) do
          {:ok, local_dt} -> DateTime.to_date(local_dt)
          _ -> DateTime.to_date(due_dt)
        end

      facts = matter["facts"] || %{}
      title = Comma.ProviderDisplay.humanize_text(matter["title"] || "", facts) |> String.trim()
      cost = (assessment["cost"] || "") |> String.trim()

      summary =
        cond do
          title != "" and cost != "" and byte_size(title) < 90 and
              not String.contains?(
                String.downcase(title),
                String.downcase(String.slice(cost, 0, 24))
              ) ->
            String.slice("#{title} (#{cost})", 0, 200)

          title != "" ->
            String.slice(title, 0, 200)

          cost != "" ->
            String.slice(cost, 0, 200)

          true ->
            "Action required"
        end

      quote_text =
        matter["excerpt"]
        |> Kernel.||("")
        |> Comma.ProviderDisplay.humanize_text(facts)
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()
        |> String.slice(0, 240)

      counterpart =
        case facts["sender"] do
          s when is_binary(s) and s != "" -> String.slice(String.trim(s), 0, 80)
          _ -> nil
        end

      thread_key = obligation_thread_key(matter)

      now_usec = DateTime.from_unix!(now_ms * 1_000, :microsecond)

      _ =
        Comma.OpenThreads.upsert_assigned(
          profile_id,
          %{
            source_id: source_id,
            toolkit: matter["toolkit"] || "mail",
            thread_key: thread_key,
            summary: summary,
            quote: quote_text,
            counterpart: counterpart,
            url: url,
            due_on: due_on,
            evidence_at: now_usec
          },
          now: now_usec
        )

      :ok
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  end

  def maybe_record_assigned_obligation(_profile, _matter, _assessment, _now_ms), do: :ok

  defp obligation_thread_key(matter) do
    case SalixStore.ProactiveKernel.strong_keys(matter) |> Enum.sort() do
      [key | _] ->
        String.slice(key, 0, 180)

      [] ->
        toolkit = matter["toolkit"] || "item"
        hash = :crypto.hash(:sha256, matter["url"] || "") |> Base.encode16(case: :lower)
        "#{toolkit}:#{binary_part(hash, 0, 24)}"
    end
  end

  # A failed screening of these items. A single item that hits an item-level
  # permanent provider error or fails repeatedly (`failures >= 2`) is marked
  # `isolated`: the model cannot answer it, and it keeps being retried at its
  # backoff, visible in the owner's notebook.
  @doc false
  def failed(items, reason) do
    now = SystemsClock.system_time(:millisecond)

    {synth, records} =
      items
      |> ProactiveMatters.items()
      |> Enum.split_with(&QuietHours.synthetic?/1)

    defer_synthetic_retry(synth, now)

    single_item? = length(records) == 1

    Enum.each(records, fn item ->
      MemberSourceItems.settle_if_pending(
        [item["record"]],
        Cooldowns.next_failure_attention(item["record"].attention, reason, single_item?, now)
      )
    end)
  end

  @doc false
  def defer_synthetic_retry(items, now_ms) do
    Enum.each(items, fn
      %{"meeting_prep" => true} = item ->
        next_at = now_ms + @prep_retry_backoff_ms
        prep_cutoff = prep_window_cutoff(item)

        if is_integer(prep_cutoff) and next_at > prep_cutoff do
          CommaWeb.ProactiveMeetingPrep.mark_checked(item, now_ms)
        else
          CommaWeb.ProactiveMeetingPrep.mark_deferred(item, next_at, now_ms)
        end

      _other ->
        :ok
    end)
  end

  @doc false
  def waiting_schedule_opts(item, "waiting", due_at, now_ms, timezone)
      when is_map(item) and is_integer(now_ms) do
    if QuietHours.synthetic?(item) or QuietHours.junk_matter?(item) do
      []
    else
      prev_att =
        case item["record"] do
          %MemberSourceItem{attention: %{} = att} -> att
          _ -> %{}
        end

      prev_checks =
        if is_integer(prev_att["waiting_checks"]) and prev_att["waiting_checks"] >= 0,
          do: prev_att["waiting_checks"],
          else: 0

      was_waiting_recheck? =
        get_in(item, ["priorAttention", "wakeReason"]) == "waiting_recheck" or
          (prev_att["outcome"] == "waiting" and is_integer(prev_att["next_at"]) and
             prev_att["next_at"] <= now_ms) or
          (prev_att["outcome"] == "retry" and is_integer(prev_att["waiting_anchor"]) and
             prev_att["waiting_anchor"] <= now_ms)

      next_checks =
        cond do
          was_waiting_recheck? -> prev_checks + 1
          prev_att["outcome"] == "waiting" -> prev_checks
          prev_att["outcome"] == "retry" and is_integer(prev_att["waiting_checks"]) -> prev_checks
          true -> 0
        end

      waiting_since =
        cond do
          is_integer(prev_att["waiting_since"]) -> prev_att["waiting_since"]
          prev_att["outcome"] == "waiting" and is_integer(prev_att["at"]) -> prev_att["at"]
          true -> now_ms
        end

      withdrawn? =
        prev_att["quiet_hold_until"] == 0 or
          MemberSourceItems.quiet_withdrawn_item?(item["record"])

      next_at =
        if withdrawn? do
          nil
        else
          QuietHours.waiting_next_at(next_checks, due_at, now_ms, timezone)
        end

      [waiting_checks: next_checks, waiting_since: waiting_since, next_at: next_at]
    end
  end

  def waiting_schedule_opts(_item, _outcome, _due_at, _now_ms, _timezone), do: []

  @doc false
  def settle(items, outcome, urgency \\ nil, assessment \\ nil, opts \\ []) do
    {updated, _ids} =
      do_settle(items, outcome, urgency, assessment, opts, &MemberSourceItems.settle/2)

    updated
  end

  @doc false
  def settle_if_pending(items, outcome, urgency \\ nil, assessment \\ nil, opts \\ []) do
    {updated, _ids} =
      do_settle(items, outcome, urgency, assessment, opts, &MemberSourceItems.settle_if_pending/2)

    updated
  end

  @doc false
  def settle_if_pending_with_ids(items, outcome, urgency, assessment, opts) do
    do_settle(
      items,
      outcome,
      urgency,
      assessment,
      opts,
      &MemberSourceItems.settle_if_pending_ids/2
    )
  end

  @doc false
  def primary_record_settled?(%{"record" => %MemberSourceItem{id: id}}, settled_ids),
    do: MapSet.member?(settled_ids, id)

  def primary_record_settled?(item, _settled_ids), do: QuietHours.synthetic?(item)

  defp defer_thread(%{profile_id: id, version: version, day: day}) do
    Comma.OpenThreads.defer_reviewed(id, [version], day, SystemsClock.utc_now())
  end

  defp do_settle([%{"due_thread" => review}], "deferred", _, _, opts, _) do
    Comma.OpenThreads.defer_reviewed(
      review.profile_id,
      [review.version],
      review.day,
      SystemsClock.utc_now(),
      DateTime.from_unix!(Keyword.fetch!(opts, :next_at), :millisecond)
    )

    {1, MapSet.new()}
  end

  defp do_settle([%{"due_thread" => review}], outcome, _, _, _, _) do
    if outcome != "off", do: defer_thread(review)
    {1, MapSet.new()}
  end

  defp do_settle(items, outcome, urgency, assessment, opts, writer) do
    now_ms = SystemsClock.system_time(:millisecond)
    {synth, pool_items} = Enum.split_with(items, &QuietHours.synthetic?/1)

    Enum.each(synth, fn
      %{"meeting_prep" => true} = item ->
        if outcome == "deferred" do
          next_at = opts[:next_at] || now_ms + 300_000
          prep_cutoff = prep_window_cutoff(item)

          cond do
            opts[:reason] == "quiet_hours" ->
              CommaWeb.ProactiveMeetingPrep.mark_deferred(
                item,
                next_at,
                now_ms,
                reason: "quiet_hours"
              )

            is_integer(prep_cutoff) and next_at > prep_cutoff ->
              CommaWeb.ProactiveMeetingPrep.mark_checked(item, now_ms)

            true ->
              CommaWeb.ProactiveMeetingPrep.mark_deferred(item, next_at, now_ms)
          end
        else
          CommaWeb.ProactiveMeetingPrep.mark_checked(item, now_ms)
        end

      _other ->
        :ok
    end)

    {pool_updated, settled_ids} =
      if pool_items != [] do
        attention =
          %{"outcome" => outcome, "at" => now_ms}
          |> then(&if(urgency, do: Map.put(&1, "urgency", urgency), else: &1))
          |> then(
            &if(role = (assessment || %{})["role"], do: Map.put(&1, "role", role), else: &1)
          )
          |> Map.merge(
            opts
            |> Enum.reject(fn {_key, value} -> is_nil(value) end)
            |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
          )

        {judged, others} =
          case assessment do
            %{"id" => id} -> Enum.split_with(pool_items, &(&1["id"] == id))
            %{"cost" => _} -> {pool_items, []}
            _ -> {[], pool_items}
          end

        Enum.reduce(
          [
            {judged, Map.put(attention, "assessment", Map.drop(assessment || %{}, ~w(id role)))},
            {others, attention}
          ],
          {0, MapSet.new()},
          fn {matters, att}, {count_acc, id_acc} ->
            records = Enum.map(ProactiveMatters.items(matters), & &1["record"])

            if records == [] do
              {count_acc, id_acc}
            else
              case writer.(records, att) do
                ids when is_list(ids) ->
                  {count_acc + length(ids), MapSet.union(id_acc, MapSet.new(ids))}

                count when is_integer(count) ->
                  {count_acc + count, id_acc}

                _ ->
                  {count_acc, id_acc}
              end
            end
          end
        )
      else
        {0, MapSet.new()}
      end

    {pool_updated + length(synth), settled_ids}
  end

  @doc false
  def prep_window_cutoff(%{"prep_start_ms" => start_ms}) when is_integer(start_ms),
    do: start_ms - @prep_min_lead_ms

  def prep_window_cutoff(_item), do: nil

  @doc false
  def retry(items, reason \\ :unclear) do
    now = SystemsClock.system_time(:millisecond)

    {synth, records} =
      items
      |> ProactiveMatters.items()
      |> Enum.split_with(&QuietHours.synthetic?/1)

    defer_synthetic_retry(synth, now)

    Enum.each(records, fn item ->
      next_att = Cooldowns.next_retry_attention(item["record"].attention, now)

      updated = MemberSourceItems.settle_if_pending([item["record"]], next_att)

      if updated > 0 and next_att["outcome"] == "invalid" do
        Logger.warning(
          "proactive_check settled_invalid item_id=#{item["record"].id} toolkit=#{item["toolkit"]} " <>
            "attempts=#{((item["record"].attention || %{})["attempts"] || 0) + 1} " <>
            "failures=#{next_att["failures"] || 0} reason=#{reason}"
        )
      end
    end)
  end
end
