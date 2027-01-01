defmodule CommaWeb.ProactiveFirstAudit do
  @moduledoc """
  Day-1 first-5-minute inbox audit for newly connected core sources
  (`gmail`, `outlook`, `slack`, `googlecalendar`).

  When `CommaWeb.MemberSourceIngest` records a core source's very first
  baseline (`proactive: true`), it atomically enqueues this worker inside the
  same profile-locked transaction. The worker reads ONLY the already-pooled
  7-day items (zero extra provider API calls), asks the Router model once
  without tools to pick at most 3 genuinely actionable / blocking items waiting
  on the owner, strictly validates every ID and URL server-side against the
  pooled rows, and posts ONE concise Home-only message (no Telegram/iMessage
  unread fallback) with full structured context in `router_context`. If zero
  genuinely actionable items exist, it stays completely silent.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 2,
    unique: [
      period: 86_400,
      fields: [:worker, :args],
      keys: [:profile_id, :source_id],
      states: [
        :available,
        :scheduled,
        :executing,
        :retryable,
        :suspended,
        :completed,
        :cancelled,
        :discarded
      ]
    ]

  require Logger

  alias Comma.{Accounts, MemberSourceItems, ProviderDisplay, Repo}
  alias Comma.Data.{MemberSourceItem, RecommendationProfile}

  alias CommaWeb.{
    HomeMail,
    Proactive,
    ProactiveCheck,
    ProactiveNotebook,
    ProactiveOtpFastPath,
    ProactiveSourceError,
    ProactiveTrust,
    RecommendationRenderer
  }

  alias SalixAgent.ModelChoice

  alias SalixIM.{
    ConversationPGStore,
    ConversationServer,
    Conversations,
    MailInteraction,
    RouterConversationInput
  }

  @core_toolkits ~w(gmail outlook slack googlecalendar)
  @lookback_days 7
  @fetch_limit 80
  @max_candidates 20
  @max_selected 3
  @max_text_chars 900
  @max_url_bytes 512
  @llm_timeout_ms 20_000
  @llm_max_tokens 800

  @raw_slack_id_re ~r/(?<![A-Za-z0-9_])(?:<[#@][CGDWU][A-Z0-9]{7,}(?:\|[^>]+)?>|[#@][CGDWU][A-Z0-9]{7,}|[CDGWU](?=[A-Z0-9]*\d)[A-Z0-9]{7,})(?![A-Za-z0-9_])/
  @comma_marker_re ~r/\{comma:[^}]*(?:\}|$)/iu
  @markdown_link_re ~r/\[([^\]]*)\]\(([^)]+)\)/u
  @url_re ~r/https?:\/\/[^\s<>()\[\]"'）】，。；、]+/iu
  @otp_cue_re ~r/(?:\b(?:verification\s+code|verify\s+code|login\s+code|sign[- ]?in\s+code|security\s+code|authentication\s+code|one[- ]?time\s+(?:code|passcode|password)|passcode|2fa|mfa|otp)\b|验证码|校验码|动态码|登录码|安全码|一次性密码)/iu
  @otp_subject_re ~r/(?:\b(?:verification\s+code|verify\s+code|login\s+code|sign[- ]?in\s+code|security\s+code|authentication\s+code|one[- ]?time\s+(?:code|passcode|password)|passcode|(?:your|login|sign[- ]?in|verification|security|one[- ]?time)\s+otp)\b|验证码|校验码|动态码|登录码|安全码|一次性密码)/iu
  @otp_token_re ~r/(?<![0-9A-Za-z])(?:\d{4,8}|\d{3}[-\s]\d{3}|\d{2}[-\s]\d{2}[-\s]\d{2})(?![0-9A-Za-z])/

  @doc "Core toolkits eligible for the Day-1 first-5-minute audit."
  def core_toolkits, do: @core_toolkits

  @doc "Enqueues a deduplicated Day-1 audit job for one newly baselined core source."
  def enqueue(profile, source_id, opts \\ [])

  def enqueue(%RecommendationProfile{id: profile_id}, source_id, opts)
      when is_binary(profile_id) and is_binary(source_id) and source_id != "" do
    args =
      %{"profile_id" => profile_id, "source_id" => source_id}
      |> then(fn map ->
        if Keyword.get(opts, :bypass_billing_cooldown, false) == true,
          do: Map.put(map, "bypass_billing_cooldown", true),
          else: map
      end)

    args
    |> new()
    |> then(&Oban.insert(Comma.Oban, &1))
  end

  def enqueue(_profile, _source_id, _opts), do: {:ok, :skipped}

  @impl Oban.Worker
  def timeout(_job), do: 45_000

  @impl Oban.Worker
  def backoff(_job), do: 60

  @impl Oban.Worker
  def perform(
        %Oban.Job{args: %{"profile_id" => profile_id, "source_id" => source_id} = args} = job
      ) do
    Logger.metadata(profile_id: profile_id, source_id: source_id)
    bypass_billing? = args["bypass_billing_cooldown"] == true

    case run(profile_id, source_id,
           bypass_billing_cooldown: bypass_billing?,
           include_defer_ctx: true
         ) do
      {:ok, {:deferred, until_ms, defer_ctx}} when is_integer(until_ms) ->
        now_ms = SystemsClock.system_time(:millisecond)
        Logger.info("proactive_first_audit outcome={:deferred, #{until_ms}}")

        ProactiveCheck.QuietHours.snooze_job(job, until_ms, now_ms, fn ->
          case Conversations.get_group_conversation_record(
                 defer_ctx.group_id,
                 defer_ctx.home_id
               ) do
            {:ok, fresh_conv} ->
              case MailInteraction.quiet_window(fresh_conv, defer_ctx.owner_id, now_ms) do
                %{"until_ms" => latest_until_ms} when is_integer(latest_until_ms) ->
                  latest_until_ms

                _ ->
                  nil
              end

            {:error, reason} ->
              {:error, reason}
          end
        end)

      {:ok, outcome} ->
        Logger.info("proactive_first_audit outcome=#{inspect(outcome)}")
        :ok

      {:cancel, reason} ->
        Logger.info("proactive_first_audit cancelled reason=#{inspect(reason)}")
        {:cancel, reason}

      {:error, reason} ->
        Logger.warning("proactive_first_audit failed reason=#{inspect(reason, limit: 3)}")
        {:error, reason}
    end
  end

  @doc """
  Runs the Day-1 first-5-minute audit for `(profile_id, source_id)`.
  Options:
    * `:now` — override `DateTime` (default `SystemsClock.utc_now()`)
    * `:bypass_billing_cooldown` — bypass active billing cooldown check
    * `:llm_fn` — test override `(messages, opts) -> {:ok, map()} | {:error, term()}`
    * `:ctx_fn` — test override `(group_id, req_id, payload, meta) -> {:ok, map()} | {:error, term()}`
  """
  def run(profile_id, source_id, opts \\ [])
      when is_binary(profile_id) and is_binary(source_id) and source_id != "" do
    now = Keyword.get_lazy(opts, :now, &SystemsClock.utc_now/0)
    bypass_billing? = Keyword.get(opts, :bypass_billing_cooldown, false) == true
    automatic_fn = Keyword.get(opts, :automatic_fn, &Proactive.automatic?/2)

    with %RecommendationProfile{} = profile <- Repo.get(RecommendationProfile, profile_id),
         {:ok, %{"status" => "active"} = user} <- Accounts.get_user(profile.user_id),
         {:ok, workspace} <- Comma.Workspaces.authorize(user, %{}, profile.workspace_id),
         true <- workspace["owner_user_id"] == profile.user_id,
         true <- ProactiveNotebook.private?(workspace, profile.user_id),
         group when is_binary(group) and group != "" <- workspace["default_group_id"],
         {:ok, true} <- automatic_fn.(group, profile.user_id),
         true <- source_id in MemberSourceItems.enabled_source_ids(profile),
         %{} = state <-
           Enum.find(MemberSourceItems.states(profile.id), &(&1.source_id == source_id)),
         true <- state.toolkit in @core_toolkits and not is_nil(state.baseline_at),
         {:ok, fresh_ws, ctx, home} <- HomeMail.context(user, %{}, group),
         true <- fresh_ws["owner_user_id"] == profile.user_id,
         true <- ProactiveNotebook.private?(fresh_ws, profile.user_id) do
      client_request_id = bounded_request_id("proactive-first-audit:", source_id)
      ctx_request_id = bounded_request_id("proactive-first-audit-ctx:", source_id)
      req_identity = "client_request:" <> client_request_id
      pg_scope = ConversationPGStore.new(group, home)

      case check_existing_delivery(
             user,
             pg_scope,
             group,
             home,
             profile,
             source_id,
             req_identity,
             ctx_request_id,
             opts
           ) do
        :proceed ->
          now_ms = DateTime.to_unix(now, :millisecond)

          case Conversations.get_group_conversation_record(group, home) do
            {:ok, conv} ->
              case MailInteraction.quiet_window(conv, profile.user_id, now_ms) do
                %{"until_ms" => until_ms} when is_integer(until_ms) ->
                  wrap_audit_defer(
                    until_ms,
                    %{group_id: group, home_id: home, owner_id: profile.user_id},
                    opts
                  )

                _ ->
                  if not bypass_billing? and
                       ProactiveCheck.billing_cooldown_active?(profile.id, now) and
                       not ProactiveCheck.billing_recovered?(fresh_ws) do
                    {:cancel, :billing_cooldown}
                  else
                    since_dt = DateTime.add(now, -@lookback_days * 86_400, :second)

                    candidates =
                      profile.id
                      |> MemberSourceItems.recent_source_items(source_id, since_dt, @fetch_limit)
                      |> build_candidates()
                      |> Enum.take(@max_candidates)

                    if candidates == [] do
                      {:ok, :empty}
                    else
                      locale =
                        CommaWeb.ProactiveOwnerContext.resolve_home_locale(
                          ctx.group_id,
                          home,
                          [],
                          Accounts.locale(profile.user_id)
                        )

                      select_and_deliver(
                        user,
                        fresh_ws,
                        ctx,
                        home,
                        pg_scope,
                        profile,
                        state,
                        candidates,
                        client_request_id,
                        ctx_request_id,
                        req_identity,
                        locale,
                        now,
                        opts
                      )
                    end
                  end
              end

            {:error, reason} ->
              classify_precondition_error({:error, reason})
          end

        other ->
          other
      end
    else
      other -> classify_precondition_error(other)
    end
  end

  defp check_existing_delivery(
         user,
         pg_scope,
         group,
         home,
         profile,
         source_id,
         req_identity,
         ctx_request_id,
         opts
       ) do
    case ConversationPGStore.identity_by_request_identity(pg_scope, req_identity) do
      {:ok, %{"seq" => seq, "tombstone" => true}} when is_integer(seq) ->
        {:ok, :already_delivered}

      {:ok, %{"seq" => seq}} when is_integer(seq) ->
        repair_committed_delivery(
          user,
          pg_scope,
          group,
          home,
          profile,
          source_id,
          req_identity,
          ctx_request_id,
          opts
        )

      {:ok, %{"seq" => nil}} ->
        {:error, :delivery_reservation_pending}

      {:error, :not_found} ->
        :proceed

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp repair_committed_delivery(
         user,
         pg_scope,
         group,
         home,
         profile,
         source_id,
         req_identity,
         ctx_request_id,
         opts
       ) do
    case ConversationPGStore.identity_by_request_identity(pg_scope, req_identity) do
      {:ok, %{"seq" => seq, "tombstone" => true}} when is_integer(seq) ->
        {:ok, :already_delivered}

      {:ok, %{"seq" => seq}} when is_integer(seq) ->
        case ConversationPGStore.message_by_request_identity(pg_scope, req_identity) do
          {:ok,
           %{
             "seq" => ^seq,
             "metadata" =>
               %{
                 "proactive_first_audit" => true,
                 "proactive_owner" => owner_id,
                 "proactive_source_id" => ^source_id
               } = meta
           } = home_msg}
          when owner_id == profile.user_id ->
            used_sources =
              case meta["proactive_used_source_ids"] do
                ids when is_list(ids) and ids != [] -> ids
                _ -> [source_id]
              end

            if Enum.all?(used_sources, &is_binary/1) do
              case still_deliverable?(
                     user,
                     group,
                     profile,
                     used_sources,
                     Keyword.put(opts, :check_quiet_window?, false)
                   ) do
                :ok ->
                  case ensure_router_context(
                         pg_scope,
                         group,
                         home,
                         profile,
                         home_msg,
                         ctx_request_id,
                         opts
                       ) do
                    :ok -> {:ok, :already_delivered}
                    {:error, reason} -> {:error, {:router_context_failed, reason}}
                  end

                :skip ->
                  {:ok, :skipped}

                {:error, reason} ->
                  {:error, reason}
              end
            else
              {:ok, :skipped}
            end

          {:error, :not_found} ->
            {:ok, :already_delivered}

          {:ok, _other} ->
            {:error, :idempotency_conflict}

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, %{"seq" => nil}} ->
        {:error, :delivery_reservation_pending}

      {:error, :not_found} ->
        {:error, :delivery_state_unknown}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp select_and_deliver(
         user,
         workspace,
         ctx,
         home,
         pg_scope,
         profile,
         state,
         candidates,
         client_request_id,
         ctx_request_id,
         req_identity,
         locale,
         now,
         opts
       ) do
    messages = audit_messages(candidates, state, locale, profile.timezone, now)

    selection_result =
      case Keyword.get(opts, :llm_fn) do
        fun when is_function(fun, 2) ->
          fun.(messages, max_tokens: @llm_max_tokens, timeout_ms: @llm_timeout_ms)

        _ ->
          CommaWeb.ProactiveModel.run_with_fallback(
            workspace,
            @llm_timeout_ms,
            fn model, remaining_ms ->
              if ModelChoice.value?(model) do
                RecommendationRenderer.run_json_judgment(
                  workspace,
                  model,
                  messages,
                  @llm_max_tokens,
                  remaining_ms,
                  "first_audit"
                )
              else
                {:error, :recommendation_model_unavailable}
              end
            end,
            caller: "proactive_first_audit"
          )
      end

    case selection_result do
      {:ok, %{} = answer} ->
        selected = validate_selected(answer, candidates)

        if selected == [] do
          {:ok, :empty}
        else
          deliver_home(
            user,
            ctx,
            home,
            pg_scope,
            profile,
            state,
            selected,
            client_request_id,
            ctx_request_id,
            req_identity,
            locale,
            opts
          )
        end

      {:ok, _other} ->
        {:ok, :empty}

      {:error, reason} ->
        if ProactiveSourceError.billing_denied?(reason) or
             ProactiveSourceError.permanent_provider_error?(reason) do
          {:cancel, reason}
        else
          {:error, reason}
        end
    end
  end

  defp deliver_home(
         user,
         ctx,
         home,
         pg_scope,
         profile,
         state,
         selected,
         client_request_id,
         ctx_request_id,
         req_identity,
         locale,
         opts
       ) do
    zh? = zh_locale?(locale)
    app_name = app_display_name(state)
    allowed_urls = MapSet.new(selected, & &1["url"])

    with {:ok, text, kept_selected} <- render_message(app_name, selected, zh?),
         :ok <- verify_rendered_text(text, allowed_urls),
         :ok <- still_deliverable?(user, ctx.group_id, profile, [state.source_id], opts) do
      bounded_ctx = build_stored_router_context(profile, state, app_name, locale, kept_selected)

      case ConversationServer.append_group_conversation_agent_message(
             ctx.group_id,
             home,
             ctx.agent_id,
             %{
               "content" => [%{"type" => "text", "text" => text}],
               "client_request_id" => client_request_id,
               "delivery_filter" => %{"participant_ids" => []},
               "metadata" => %{
                 "proactive_direct" => true,
                 "proactive_first_audit" => true,
                 "proactive_owner" => profile.user_id,
                 "proactive_source_id" => state.source_id,
                 "proactive_toolkit" => state.toolkit,
                 "proactive_used_source_ids" => [state.source_id],
                 "proactive_router_context" => bounded_ctx
               }
             }
           ) do
        {:ok, home_msg} ->
          case ensure_router_context(
                 pg_scope,
                 ctx.group_id,
                 home,
                 profile,
                 home_msg,
                 ctx_request_id,
                 opts,
                 bounded_ctx,
                 text
               ) do
            :ok -> {:ok, {:delivered, length(kept_selected)}}
            {:error, reason} -> {:error, {:router_context_failed, reason}}
          end

        {:error, :idempotency_conflict} ->
          repair_committed_delivery(
            user,
            pg_scope,
            ctx.group_id,
            home,
            profile,
            state.source_id,
            req_identity,
            ctx_request_id,
            opts
          )

        {:error, {:conflict, _}} ->
          repair_committed_delivery(
            user,
            pg_scope,
            ctx.group_id,
            home,
            profile,
            state.source_id,
            req_identity,
            ctx_request_id,
            opts
          )

        {:error, reason} ->
          {:error, reason}
      end
    else
      :empty ->
        {:ok, :empty}

      :skip ->
        {:ok, :skipped}

      {:quiet_window, until_ms} ->
        wrap_audit_defer(
          until_ms,
          %{group_id: ctx.group_id, home_id: home, owner_id: profile.user_id},
          opts
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_stored_router_context(profile, state, app_name, locale, selected) do
    %{
      "source_id" => state.source_id,
      "toolkit" => state.toolkit,
      "app" => app_name,
      "locale" => locale,
      "timezone" => profile.timezone,
      "items" =>
        Enum.map(selected, fn item ->
          %{
            "title" => item["title"],
            "url" => item["url"],
            "summary" => item["summary"],
            "next_step" => item["next_step"],
            "sender" => item["sender"],
            "channel" => item["channel"]
          }
          |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
          |> Map.new()
        end)
    }
  end

  defp ensure_router_context(
         pg_scope,
         group_id,
         home,
         profile,
         home_msg,
         ctx_request_id,
         opts,
         bounded_ctx \\ nil,
         rendered_text \\ nil
       ) do
    msg_id = home_msg["message_id"]

    if router_context_committed?(pg_scope, ctx_request_id, msg_id) do
      :ok
    else
      stored =
        if is_map(bounded_ctx) and map_size(bounded_ctx) > 0,
          do: bounded_ctx,
          else: get_in(home_msg, ["metadata", "proactive_router_context"]) || %{}

      text =
        if is_binary(rendered_text) and rendered_text != "",
          do: rendered_text,
          else: extract_message_text(home_msg)

      router_ctx = %{
        "event" => "proactive_first_audit_posted",
        "home_conversation_id" => home,
        "msg_id" => msg_id,
        "source_id" =>
          stored["source_id"] || get_in(home_msg, ["metadata", "proactive_source_id"]),
        "toolkit" => stored["toolkit"] || get_in(home_msg, ["metadata", "proactive_toolkit"]),
        "app" => stored["app"],
        "locale" => stored["locale"],
        "timezone" => stored["timezone"] || profile.timezone,
        "items" => List.wrap(stored["items"]),
        "text" => text,
        "instruction" =>
          "This Day-1 first-audit summary is already posted in Home. If the owner replies about any item above, continue directly using these verified URLs and details without repeating the list."
      }

      ctx_fn = Keyword.get(opts, :ctx_fn, &RouterConversationInput.append_provider_input/4)

      case ctx_fn.(
             group_id,
             ctx_request_id,
             %{
               content: Jason.encode!(router_ctx),
               name: "Comma",
               role: "user",
               no_wake: true
             },
             %{
               "provider" => "comma",
               "event_type" => "proactive_first_audit_posted",
               "context_only" => true,
               "proactive_owner" => profile.user_id,
               "home_message_id" => msg_id
             }
           ) do
        {:ok, _} ->
          :ok

        {:error, reason} when reason == :idempotency_conflict ->
          if router_context_committed?(pg_scope, ctx_request_id, msg_id),
            do: :ok,
            else: {:error, :router_context_conflict}

        {:error, {:conflict, _}} ->
          if router_context_committed?(pg_scope, ctx_request_id, msg_id),
            do: :ok,
            else: {:error, :router_context_conflict}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp router_context_committed?(pg_scope, _ctx_request_id, home_msg_id) do
    case ConversationPGStore.recent_hot_messages(pg_scope, 50) do
      {:ok, msgs} ->
        Enum.any?(msgs, fn m ->
          is_integer(m["seq"]) and
            get_in(m, ["metadata", "event_type"]) == "proactive_first_audit_posted" and
            get_in(m, ["metadata", "home_message_id"]) == home_msg_id
        end)

      _ ->
        false
    end
  end

  defp extract_message_text(%{"content" => blocks}) when is_list(blocks) do
    case Enum.find(blocks, &(is_map(&1) and &1["type"] == "text")) do
      %{"text" => text} when is_binary(text) -> text
      _ -> ""
    end
  end

  defp extract_message_text(_), do: ""

  defp still_deliverable?(user, group_id, profile, source_ids, opts) when is_list(source_ids) do
    automatic_fn = Keyword.get(opts, :automatic_fn, &Proactive.automatic?/2)
    check_qw? = Keyword.get(opts, :check_quiet_window?, true) == true

    with {:ok, true} <- automatic_fn.(group_id, profile.user_id),
         %RecommendationProfile{} = latest <- Repo.get(RecommendationProfile, profile.id),
         enabled_set = MapSet.new(MemberSourceItems.enabled_source_ids(latest)),
         true <- Enum.all?(source_ids, &MapSet.member?(enabled_set, &1)),
         {:ok, latest_ws, _ctx, latest_home} <- HomeMail.context(user, %{}, group_id),
         true <- latest_ws["owner_user_id"] == profile.user_id,
         true <- ProactiveNotebook.private?(latest_ws, profile.user_id) do
      if check_qw? do
        now_ms =
          opts
          |> Keyword.get_lazy(:now, &SystemsClock.utc_now/0)
          |> DateTime.to_unix(:millisecond)

        case Conversations.get_group_conversation_record(group_id, latest_home) do
          {:ok, latest_conv} ->
            case MailInteraction.quiet_window(latest_conv, profile.user_id, now_ms) do
              %{"until_ms" => until_ms} when is_integer(until_ms) ->
                {:quiet_window, until_ms}

              _ ->
                :ok
            end

          {:error, reason} ->
            case classify_precondition_error({:error, reason}) do
              {:ok, :skipped} -> :skip
              {:error, err} -> {:error, err}
            end
        end
      else
        :ok
      end
    else
      other ->
        case classify_precondition_error(other) do
          {:ok, :skipped} -> :skip
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp wrap_audit_defer(until_ms, defer_ctx, opts) do
    if Keyword.get(opts, :include_defer_ctx, false) == true do
      {:ok, {:deferred, until_ms, defer_ctx}}
    else
      {:ok, {:deferred, until_ms}}
    end
  end

  defp classify_precondition_error({:error, reason})
       when reason not in [:not_found, :forbidden, :unauthorized, :invalid_workspace],
       do: {:error, reason}

  defp classify_precondition_error(_), do: {:ok, :skipped}

  @doc false
  def build_candidates(rows) when is_list(rows) do
    rows
    |> Enum.sort_by(fn %MemberSourceItem{} = row -> {-item_recency_us(row), row.id} end)
    |> Enum.reduce([], fn %MemberSourceItem{} = row, acc ->
      cond do
        not valid_https_url?(row.url) ->
          acc

        ProactiveTrust.untrusted?(row) ->
          acc

        terminal_attention?(row.attention) ->
          acc

        otp_or_code_item?(row) ->
          acc

        true ->
          facts = if is_map(row.facts), do: row.facts, else: %{}
          title = row.title |> ProviderDisplay.humanize_text(facts) |> clean_plain_text(140)
          excerpt = row.excerpt |> ProviderDisplay.humanize_text(facts) |> clean_plain_text(280)

          if title == "" and excerpt == "" do
            acc
          else
            sender = clean_plain_text(facts["from"] || facts["sender"] || facts["author"], 80)
            channel = clean_plain_text(facts["channelName"], 48)
            arrived = item_recency_iso(row)

            entry = %{
              "id" => row.id,
              "app" => if(row.app != "", do: row.app, else: row.toolkit),
              "toolkit" => row.toolkit,
              "url" => row.url,
              "title" => if(title != "", do: title, else: excerpt |> String.slice(0, 60)),
              "excerpt" => excerpt,
              "relationship" => row.relationship,
              "sender" => if(sender != "", do: sender, else: nil),
              "channel" => if(channel != "", do: channel, else: nil),
              "arrivedAt" => arrived
            }

            [entry | acc]
          end
      end
    end)
    |> Enum.reverse()
  end

  defp item_recency_us(%MemberSourceItem{} = row) do
    case parse_source_timestamp(row.facts) do
      %DateTime{} = dt ->
        DateTime.to_unix(dt, :microsecond)

      nil ->
        if(is_struct(row.changed_at, DateTime),
          do: DateTime.to_unix(row.changed_at, :microsecond),
          else: 0
        )
    end
  end

  defp item_recency_iso(%MemberSourceItem{} = row) do
    case parse_source_timestamp(row.facts) || row.changed_at do
      %DateTime{} = dt -> DateTime.to_iso8601(dt)
      _ -> nil
    end
  end

  defp parse_source_timestamp(%{} = facts) do
    Enum.find_value(~w(messageTimestamp occurredAt), fn key ->
      case facts[key] do
        iso when is_binary(iso) and iso != "" ->
          case DateTime.from_iso8601(iso) do
            {:ok, dt, _} -> dt
            _ -> nil
          end

        _ ->
          nil
      end
    end)
  end

  defp parse_source_timestamp(_), do: nil

  @doc false
  def validate_selected(%{"items" => items}, candidates) when is_list(items) do
    by_id = Map.new(candidates, &{&1["id"], &1})

    items
    |> Enum.reduce({[], MapSet.new()}, fn raw, {acc, seen} ->
      id = is_map(raw) && raw["id"]

      with true <- is_binary(id) and not MapSet.member?(seen, id),
           %{} = cand <- Map.get(by_id, id),
           summary when summary != "" <- clean_model_phrase(raw["summary"], 140) do
        next_step = clean_model_phrase(raw["nextStep"] || raw["next_step"], 90)

        entry =
          cand
          |> Map.put("summary", summary)
          |> Map.put("next_step", if(next_step == "", do: nil, else: next_step))

        {[entry | acc], MapSet.put(seen, id)}
      else
        _ -> {acc, seen}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.take(@max_selected)
  end

  def validate_selected(_, _), do: []

  @doc false
  def render_message(app_name, selected, zh?) when is_list(selected) and selected != [] do
    footer =
      if zh?,
        do: "直接回复编号或想法，我可以帮你起草回复或继续跟进。",
        else: "Reply with a number or what you want to do, and I can draft a reply or follow up."

    case fit_items(app_name, selected, zh?, footer, false) do
      {:ok, text, kept} ->
        {:ok, text, kept}

      :empty ->
        fit_items(app_name, selected, zh?, nil, true)
    end
  end

  defp fit_items(app_name, selected, zh?, footer, compact?) do
    selected
    |> Enum.with_index(1)
    |> Enum.reduce_while([], fn {item, idx}, acc ->
      line = format_item_line(item, idx, app_name, compact?)
      candidate_pairs = Enum.reverse([{item, line} | acc])
      text = compose_audit_text(app_name, candidate_pairs, zh?, footer)

      if String.length(text) <= @max_text_chars do
        {:cont, [{item, line} | acc]}
      else
        {:halt, acc}
      end
    end)
    |> Enum.reverse()
    |> case do
      [] ->
        :empty

      kept_pairs ->
        kept_items = Enum.map(kept_pairs, &elem(&1, 0))
        {:ok, compose_audit_text(app_name, kept_pairs, zh?, footer), kept_items}
    end
  end

  defp format_item_line(item, idx, app_name, false) do
    label = shorten_link_label(item["title"], app_name)
    next_part = if is_binary(item["next_step"]), do: " → #{item["next_step"]}", else: ""
    "#{idx}. [#{label}](#{item["url"]}) — #{item["summary"]}#{next_part}"
  end

  defp format_item_line(item, idx, app_name, true) do
    label = shorten_link_label(item["title"], app_name)
    summary = String.slice(item["summary"], 0, 80)
    "#{idx}. [#{label}](#{item["url"]}) — #{summary}"
  end

  defp compose_audit_text(app_name, kept_pairs, zh?, footer) do
    count = length(kept_pairs)

    header =
      if zh?,
        do: "刚帮你扫完最近 7 天的 #{app_name}，挑出 #{count} 件值得先拍板的事：",
        else:
          "Scanned your last 7 days of #{app_name} — #{count} item#{if(count == 1, do: "", else: "s")} worth acting on first:"

    lines_block = kept_pairs |> Enum.map(&elem(&1, 1)) |> Enum.join("\n")

    if is_binary(footer),
      do: Enum.join([header, "", lines_block, "", footer], "\n"),
      else: Enum.join([header, "", lines_block], "\n")
  end

  @doc false
  def verify_rendered_text(text, allowed_urls) when is_binary(text) do
    non_url_text =
      text
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.replace(@url_re, &1, ""))

    cond do
      String.trim(text) == "" ->
        {:error, :empty_audit_message}

      String.length(text) > @max_text_chars ->
        {:error, :audit_message_too_long}

      Regex.match?(@comma_marker_re, text) or Regex.match?(@raw_slack_id_re, non_url_text) ->
        {:error, :invalid_audit_message}

      not urls_verified?(text, allowed_urls) ->
        {:error, :unverified_audit_url}

      true ->
        :ok
    end
  end

  defp urls_verified?(text, allowed_urls) do
    md_ok? =
      Regex.scan(@markdown_link_re, text)
      |> Enum.all?(fn [_full, label, target] ->
        MapSet.member?(allowed_urls, target) and
          Regex.scan(@url_re, label)
          |> Enum.all?(fn [u] -> MapSet.member?(allowed_urls, u) end)
      end)

    bare_ok? =
      text
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
      |> then(&Regex.scan(@url_re, &1))
      |> Enum.all?(fn [u] -> MapSet.member?(allowed_urls, u) end)

    md_ok? and bare_ok?
  end

  defp audit_messages(candidates, state, locale, timezone, now) do
    lang = if zh_locale?(locale), do: "Simplified Chinese", else: "English"

    system = """
    Output language: #{lang}. Write every summary and nextStep in #{lang}.
    You are scanning a newly connected source (#{app_display_name(state)}) from the last 7 days to surface ONLY genuinely actionable, high-value items waiting on the owner's decision or reply (direct asks, pending reviews/approvals, open blockers, upcoming deadlines).
    Skip newsletters, automated CI/build noise, FYI recaps, marketing, receipts, and already-settled threads.
    Pick at most #{@max_selected} items. If nothing truly needs the owner's attention, return {"items": []}.
    Return ONLY a JSON object matching:
    {"items": [{"id": "<exact candidate id>", "summary": "<one concise plain sentence, no URLs>", "nextStep": "<optional concrete decision/reply needed, no URLs>"}]}
    Never invent IDs or URLs.
    """

    payload = %{
      "outputLanguage" => if(zh_locale?(locale), do: "zh-CN", else: "en"),
      "currentTime" => DateTime.to_iso8601(now),
      "timezone" => timezone || "Etc/UTC",
      "source" => app_display_name(state),
      "candidates" =>
        Enum.map(candidates, fn c ->
          Map.take(c, ~w(id app title excerpt relationship sender channel arrivedAt))
          |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
          |> Map.new()
        end)
    }

    [
      %{role: "system", content: system},
      %{role: "user", content: Jason.encode!(payload)}
    ]
  end

  defp row_to_map(%MemberSourceItem{} = row) do
    %{
      "id" => row.id,
      "sourceId" => row.source_id,
      "toolkit" => row.toolkit,
      "app" => row.app,
      "url" => row.url,
      "title" => row.title,
      "excerpt" => row.excerpt,
      "context" => row.context,
      "relationship" => row.relationship,
      "facts" => row.facts || %{},
      "arrivedAt" => row.changed_at && DateTime.to_iso8601(row.changed_at)
    }
  end

  defp terminal_attention?(%{"outcome" => outcome})
       when outcome in ~w(resolved dismissed duplicate),
       do: true

  defp terminal_attention?(_), do: false

  defp otp_or_code_item?(%MemberSourceItem{} = row) do
    context_text = get_in(row.context || %{}, ["text"]) || ""
    text = "#{row.title || ""}\n#{row.excerpt || ""}\n#{String.slice(context_text, 0, 1_200)}"

    get_in(row.attention || %{}, ["assessment", "code"]) == true or
      ProactiveOtpFastPath.extract_unique_code(row_to_map(row)) != :none or
      (Regex.match?(@otp_cue_re, text) and Regex.match?(@otp_token_re, text)) or
      (row.toolkit in ~w(gmail outlook) and is_binary(row.title) and
         Regex.match?(@otp_subject_re, row.title))
  end

  defp valid_https_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        byte_size(url) <= @max_url_bytes and
          not String.contains?(url, [" ", "\n", "\r", ")", "]"])

      _ ->
        false
    end
  end

  defp valid_https_url?(_), do: false

  defp clean_plain_text(nil, _max), do: ""

  defp clean_plain_text(text, max) when is_binary(text) do
    text
    |> String.replace(~r/<https?:\/\/[^|>\s]+\|([^>]+)>/iu, "\\1")
    |> String.replace(~r/<https?:\/\/[^>]+>/iu, "")
    |> String.replace(~r/<#[CG][A-Z0-9]+\|([^>]+)>/u, "#\\1")
    |> String.replace(~r/<@[UW][A-Z0-9]+\|([^>]+)>/u, "@\\1")
    |> String.replace(~r/\p{Co}+/u, "")
    |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
    |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
    |> then(&Regex.replace(@url_re, &1, ""))
    |> then(&Regex.replace(@comma_marker_re, &1, ""))
    |> then(&Regex.replace(@raw_slack_id_re, &1, ""))
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, max)
  end

  defp clean_plain_text(_, _), do: ""

  defp clean_model_phrase(nil, _max), do: ""

  defp clean_model_phrase(text, max) when is_binary(text) do
    text
    |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
    |> then(&Regex.replace(@markdown_link_re, &1, "\\1"))
    |> then(&Regex.replace(@url_re, &1, ""))
    |> clean_plain_text(max)
  end

  defp clean_model_phrase(_, _), do: ""

  defp shorten_link_label(title, fallback) do
    clean =
      (title || "")
      |> String.replace(~r/[\[\]\(\)\n\r]+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    base = if clean == "", do: fallback || "Link", else: clean

    if String.length(base) > 40,
      do: String.slice(base, 0, 39) <> "…",
      else: base
  end

  defp app_display_name(%{app: app}) when is_binary(app) and app != "", do: app
  defp app_display_name(%{toolkit: "gmail"}), do: "Gmail"
  defp app_display_name(%{toolkit: "outlook"}), do: "Outlook"
  defp app_display_name(%{toolkit: "slack"}), do: "Slack"
  defp app_display_name(%{toolkit: "googlecalendar"}), do: "Google Calendar"
  defp app_display_name(%{toolkit: tk}) when is_binary(tk), do: tk
  defp app_display_name(_), do: "Source"

  defp bounded_request_id(prefix, id) do
    candidate = prefix <> id

    if byte_size(candidate) <= 128 do
      candidate
    else
      hash = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower) |> binary_part(0, 32)
      prefix <> hash
    end
  end

  defp zh_locale?(locale) when is_binary(locale),
    do: String.starts_with?(String.downcase(String.trim(locale)), "zh")

  defp zh_locale?(_), do: false
end
