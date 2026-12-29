defmodule SalixIM.SlackOnboarding do
  @moduledoc """
  Slack onboarding primitives for Comma for Teams:

    * Bounded public channel listing (`list_public_channels/1`, at most 2 pages / 200 channels).
    * Bounded batch channel join (`join_channels/1`, hard cap 10 channels per call)
      with non-blocking mirror backfill kick, verified internal-only safe triage
      enablement through `SalixIM.GroupTriage.Admin` as the sole authority
      (explicitly checking `is_shared`, `is_ext_shared`, `is_org_shared`,
      `is_pending_ext_shared` with `conversations.info` fallback and generation
      fencing), and cross-replica `op_id`-fenced greeting suppression written
      before joining.
    * Async, strictly idempotent Viktor-style OAuth completion welcome DM
      (`dispatch_oauth_welcome_async/2` and `dispatch_oauth_welcome/2`) with
      full workspace-member human guardrails, `claim_id`-fenced CAS state machine
      (`in_flight` lease, non-overwritable `sent`, `failed_definite` bounded retry,
      `ambiguous` truncation-safe reconciliation), bounded automatic retries, and
      dual-persona (IT installer + business lead) routing.
  """

  require Logger

  alias SalixIM.{GroupTriage, ProviderConnects}
  alias SalixIM.Provider.Slack, as: SlackProvider
  alias SalixIM.Provider.Slack.API, as: SlackAPI
  alias SalixIM.Provider.Slack.{PersonalMessages, WorkspaceMember}
  alias SalixIM.SlackMessageMirror.BackfillRunner
  alias SalixStore.ULID

  @max_public_channel_pages 2
  @public_channel_page_size 100
  @max_public_channels 200
  @max_join_channels 10
  @channel_id_regex ~r/\A[CG][A-Z0-9]{2,30}\z/
  @channel_shared_flags ~w(is_shared is_ext_shared is_org_shared is_pending_ext_shared)

  @welcome_receipt_version "onboarding_welcome_v1"
  @welcome_reconcile_page_limit 20
  @welcome_reconcile_max_pages 3
  @welcome_max_auto_retries 3
  @welcome_default_retry_delay_ms 2_000
  @welcome_max_retry_delay_ms 300_000

  @ambiguous_join_errors ~w(
    internal_error
    fatal_error
    timeout
    request_timeout
    service_unavailable
    temporarily_unavailable
  )

  # ---------------------------------------------------------------------------
  # 1. Bounded public channel listing
  # ---------------------------------------------------------------------------

  @doc """
  Lists non-archived public channels in the connect's Slack workspace, bounded
  to at most #{@max_public_channel_pages} pages / #{@max_public_channels} channels.
  """
  @spec list_public_channels(map()) :: {:ok, map()} | {:error, term()}
  def list_public_channels(params) when is_map(params) do
    tenant_id = trim(get(params, "tenant_id"))
    group_id = trim(get(params, "group_id"))
    connect_id = trim(get(params, "connect_id"))

    with true <-
           (tenant_id != "" and group_id != "" and connect_id != "") ||
             {:error, :invalid_request},
         {:ok, connect} <- resolve_slack_connect(tenant_id, group_id, connect_id),
         :ok <- require_oauth_complete(connect) do
      inst = SlackAPI.installation(connect)

      {channels, truncated?} =
        walk_public_channels(inst, nil, @max_public_channel_pages, [])

      {:ok,
       %{
         "connect_id" => connect_id,
         "channels" => Enum.take(channels, @max_public_channels),
         "truncated" => truncated?
       }}
    end
  rescue
    e in SlackAPI.Error ->
      {:error, {:slack_api_error, SlackAPI.error_message(e)}}

    ArgumentError ->
      {:error, :oauth_incomplete}
  end

  def list_public_channels(_params), do: {:error, :invalid_request}

  defp walk_public_channels(_inst, _cursor, 0, acc), do: {acc, true}

  defp walk_public_channels(inst, cursor, pages_left, acc) do
    opts =
      [
        types: ["public_channel"],
        exclude_archived: true,
        limit: @public_channel_page_size
      ]
      |> maybe_put_kw(:cursor, cursor)

    page = SlackAPI.list_conversation_page(inst, opts)

    batch =
      page
      |> Map.get("channels", [])
      |> List.wrap()
      |> Enum.reject(&(&1["is_archived"] == true))
      |> Enum.map(&project_public_channel/1)

    next_acc = acc ++ batch
    next_cursor = trim(page["next_cursor"])

    cond do
      length(next_acc) >= @max_public_channels ->
        {Enum.take(next_acc, @max_public_channels),
         next_cursor != "" or length(next_acc) > @max_public_channels}

      next_cursor == "" ->
        {next_acc, false}

      pages_left == 1 ->
        {next_acc, true}

      true ->
        walk_public_channels(inst, next_cursor, pages_left - 1, next_acc)
    end
  end

  defp project_public_channel(channel) when is_map(channel) do
    %{
      "id" => trim(channel["id"]),
      "name" => trim(channel["name"]),
      "is_member" => channel["is_member"] == true,
      "num_members" => parse_non_neg_int(channel["num_members"]),
      "is_ext_shared" => Enum.any?(@channel_shared_flags, &(channel[&1] == true))
    }
  end

  # ---------------------------------------------------------------------------
  # 2. Batch join channels + backfill kick + optional safe triage enablement
  # ---------------------------------------------------------------------------

  @doc """
  Joins up to #{@max_join_channels} Slack public channels in one call, writes a
  cross-replica `op_id`-tagged greeting suppression marker before joining
  (refusing to join if the marker cannot be persisted and rolling back only on
  definite join failure), kicks mirror backfill, and optionally enables group
  triage only when at least one joined channel is verified internal.
  """
  @spec join_channels(map()) :: {:ok, map()} | {:error, term()}
  def join_channels(params) when is_map(params) do
    tenant_id = trim(get(params, "tenant_id"))
    group_id = trim(get(params, "group_id"))
    connect_id = trim(get(params, "connect_id"))
    enable_triage? = get(params, "enable_triage") == true
    updated_by = trim(get(params, "updated_by"))
    raw_ids = get(params, "channel_ids")

    with true <-
           (tenant_id != "" and group_id != "" and connect_id != "") ||
             {:error, :invalid_request},
         {:ok, channel_ids} <- validate_join_channel_ids(raw_ids),
         {:ok, connect} <- resolve_slack_connect(tenant_id, group_id, connect_id),
         :ok <- require_oauth_complete(connect) do
      inst = SlackAPI.installation(connect)
      generation = trim(connect["connect_generation"])

      joined_results =
        Enum.map(channel_ids, fn channel_id ->
          join_one_channel(inst, group_id, connect_id, generation, channel_id, enable_triage?)
        end)

      any_joined? = Enum.any?(joined_results, & &1["ok"])

      if any_joined? do
        _ = BackfillRunner.kick(connect)
      end

      {triage_enabled?, final_results} =
        if enable_triage? and any_joined? do
          enable_triage_for_joined(
            tenant_id,
            group_id,
            connect_id,
            generation,
            updated_by,
            joined_results
          )
        else
          {read_group_triage_enabled(tenant_id, group_id, connect_id),
           strip_internal_fields(joined_results)}
        end

      {:ok,
       %{
         "connect_id" => connect_id,
         "triage_enabled" => triage_enabled?,
         "results" => final_results
       }}
    end
  end

  def join_channels(_params), do: {:error, :invalid_request}

  defp validate_join_channel_ids(ids) when is_list(ids) do
    cleaned =
      ids
      |> Enum.map(&trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    cond do
      cleaned == [] ->
        {:error, :invalid_channel_ids}

      length(cleaned) > @max_join_channels ->
        {:error, :too_many_channels}

      not Enum.all?(cleaned, &Regex.match?(@channel_id_regex, &1)) ->
        {:error, :invalid_channel_ids}

      true ->
        {:ok, cleaned}
    end
  end

  defp validate_join_channel_ids(_other), do: {:error, :invalid_channel_ids}

  defp join_one_channel(inst, group_id, connect_id, generation, channel_id, verify_sharing?) do
    op_id = ULID.generate()

    case ProviderConnects.put_slack_onboarding_join_suppression(
           group_id,
           connect_id,
           channel_id,
           generation,
           op_id
         ) do
      :ok ->
        execute_channel_join(
          inst,
          group_id,
          connect_id,
          channel_id,
          op_id,
          verify_sharing?
        )

      {:error, reason} ->
        %{
          "channel_id" => channel_id,
          "ok" => false,
          "name" => "",
          "is_ext_shared" => false,
          "triage_enabled" => false,
          "triage_skipped_reason" => nil,
          "error" => "suppression_persist_failed: #{inspect(reason)}",
          :__sharing_status__ => :unknown
        }
    end
  end

  defp execute_channel_join(inst, group_id, connect_id, channel_id, op_id, verify_sharing?) do
    response = SlackAPI.request_form(inst, "conversations.join", channel: channel_id)
    channel = if is_map(response["channel"]), do: response["channel"], else: %{}

    sharing_status =
      if verify_sharing?,
        do: classify_channel_sharing(inst, channel_id, channel),
        else: sharing_from_map(channel)

    %{
      "channel_id" => channel_id,
      "ok" => true,
      "name" => trim(channel["name"]),
      "is_ext_shared" => sharing_status == :external_shared,
      "triage_enabled" => false,
      "triage_skipped_reason" => nil,
      "error" => nil,
      :__sharing_status__ => sharing_status
    }
  rescue
    e in SlackAPI.Error ->
      # Only revoke suppression on definite join failures; keep suppression on
      # ambiguous transport/5xx/timeout errors in case Slack completed the join.
      if not ambiguous_join_error?(e) do
        _ =
          ProviderConnects.delete_slack_onboarding_join_suppression(
            group_id,
            connect_id,
            channel_id,
            op_id
          )
      end

      %{
        "channel_id" => channel_id,
        "ok" => false,
        "name" => "",
        "is_ext_shared" => false,
        "triage_enabled" => false,
        "triage_skipped_reason" => nil,
        "error" => SlackAPI.error_message(e),
        :__sharing_status__ => :unknown
      }
  end

  defp ambiguous_join_error?(%SlackAPI.Error{status: status})
       when status == 408 or (is_integer(status) and status >= 500),
       do: true

  defp ambiguous_join_error?(%SlackAPI.Error{message: msg}) when is_binary(msg) do
    down = String.downcase(msg)

    msg in @ambiguous_join_errors or
      String.starts_with?(down, "slack api request failed:") or
      String.contains?(down, "timeout") or
      String.contains?(down, "closed")
  end

  defp ambiguous_join_error?(_error), do: false

  # Strictly requires ALL 4 sharing flags (`is_shared`, `is_ext_shared`,
  # `is_org_shared`, `is_pending_ext_shared`) to be explicitly `false`.
  # If any flag is absent/nil on `conversations.join`, performs one bounded
  # `conversations.info` lookup; if still missing/unavailable, returns `:unknown`.
  defp classify_channel_sharing(inst, channel_id, join_channel) do
    case sharing_from_map(join_channel) do
      :unknown ->
        case fetch_channel_info_safe(inst, channel_id) do
          %{} = info -> sharing_from_map(info)
          nil -> :unknown
        end

      settled ->
        settled
    end
  end

  defp sharing_from_map(channel) when is_map(channel) do
    cond do
      Enum.any?(@channel_shared_flags, &(channel[&1] == true)) ->
        :external_shared

      Enum.all?(@channel_shared_flags, &(channel[&1] == false)) ->
        :internal

      true ->
        :unknown
    end
  end

  defp sharing_from_map(_other), do: :unknown

  defp fetch_channel_info_safe(inst, channel_id) do
    SlackAPI.conversation_info(inst, channel_id)
  rescue
    _error in [SlackAPI.Error, ArgumentError] -> nil
  end

  defp enable_triage_for_joined(
         tenant_id,
         group_id,
         connect_id,
         generation,
         updated_by,
         joined_results
       ) do
    eligible_internal? =
      Enum.any?(joined_results, &(&1["ok"] and &1[:__sharing_status__] == :internal))

    if not eligible_internal? do
      annotated =
        Enum.map(joined_results, fn result ->
          result
          |> annotate_non_internal_skip()
          |> Map.delete(:__sharing_status__)
        end)

      {read_group_triage_enabled(tenant_id, group_id, connect_id), annotated}
    else
      # `SalixIM.GroupTriage.Admin` is the sole active Slack group triage authority
      # (the legacy `connect["triage_enabled"]` / `SalixIM.Triage.*` engine is retired).
      case GroupTriage.Admin.set_source(%{
             tenant_id: tenant_id,
             group_id: group_id,
             connect_id: connect_id,
             enabled: true,
             updated_by: updated_by,
             expected_generation: generation
           }) do
        {:error, _reason} ->
          annotated =
            Enum.map(joined_results, fn result ->
              result
              |> annotate_triage_failure("triage_source_unavailable")
              |> Map.delete(:__sharing_status__)
            end)

          {read_group_triage_enabled(tenant_id, group_id, connect_id), annotated}

        {:ok, source} ->
          updated_results =
            Enum.map(joined_results, fn result ->
              result
              |> enable_triage_for_channel(
                tenant_id,
                group_id,
                connect_id,
                generation,
                updated_by
              )
              |> Map.delete(:__sharing_status__)
            end)

          {source.enabled == true, updated_results}
      end
    end
  end

  defp read_group_triage_enabled(tenant_id, group_id, connect_id) do
    case GroupTriage.store("slack").list_group_sources(tenant_id, group_id) do
      {:ok, sources} ->
        case Enum.find(sources, &(&1.provider == "slack" and &1.connect_id == connect_id)) do
          nil -> false
          source -> source.enabled == true
        end

      {:error, _reason} ->
        nil
    end
  end

  defp annotate_non_internal_skip(%{"ok" => false} = result), do: result

  defp annotate_non_internal_skip(%{__sharing_status__: :external_shared} = result),
    do: Map.put(result, "triage_skipped_reason", "external_shared_channel")

  defp annotate_non_internal_skip(result),
    do: Map.put(result, "triage_skipped_reason", "channel_sharing_unknown")

  defp annotate_triage_failure(%{"ok" => false} = result, _reason), do: result

  defp annotate_triage_failure(%{__sharing_status__: :internal} = result, reason),
    do: Map.put(result, "triage_skipped_reason", reason)

  defp annotate_triage_failure(result, _reason), do: annotate_non_internal_skip(result)

  defp enable_triage_for_channel(%{"ok" => false} = result, _t, _g, _c, _gen, _u), do: result

  defp enable_triage_for_channel(
         %{__sharing_status__: :internal} = result,
         tenant_id,
         group_id,
         connect_id,
         generation,
         updated_by
       ) do
    case GroupTriage.Admin.add_or_enable_chat(%{
           tenant_id: tenant_id,
           group_id: group_id,
           connect_id: connect_id,
           chat_id: result["channel_id"],
           chat_name: result["name"],
           updated_by: updated_by,
           expected_generation: generation
         }) do
      {:ok, _chat} ->
        Map.put(result, "triage_enabled", true)

      {:error, {:chat_already_claimed, _owner}} ->
        Map.put(result, "triage_skipped_reason", "chat_already_claimed")

      {:error, reason} ->
        Map.put(result, "triage_skipped_reason", to_string(reason))
    end
  end

  defp enable_triage_for_channel(result, _t, _g, _c, _gen, _u),
    do: annotate_non_internal_skip(result)

  defp strip_internal_fields(results) do
    Enum.map(results, &Map.delete(&1, :__sharing_status__))
  end

  # ---------------------------------------------------------------------------
  # 3. Async idempotent Viktor-style OAuth completion welcome DM
  # ---------------------------------------------------------------------------

  @doc """
  Triggers the OAuth completion welcome DM asynchronously on a supervised
  background task with bounded automatic retries so the Slack OAuth HTTP
  callback never blocks.
  """
  @spec dispatch_oauth_welcome_async(map(), keyword()) :: :ok
  def dispatch_oauth_welcome_async(connect, opts \\ []) when is_map(connect) do
    group_id = trim(connect["group_id"])
    connect_id = trim(connect["connect_id"])

    if group_id != "" and connect_id != "" do
      case SystemsRuntime.TaskSupervisor.start_child(SalixIM.OnboardingTasks, fn ->
             run_welcome_with_bounded_retries(
               %{"group_id" => group_id, "connect_id" => connect_id},
               opts,
               Keyword.get(opts, :max_retries, @welcome_max_auto_retries)
             )
           end) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.warning("slack_onboarding_welcome_spawn_failed reason=#{inspect(reason)}")
          :ok
      end
    end

    :ok
  catch
    _kind, _reason -> :ok
  end

  @doc """
  Runs `dispatch_oauth_welcome/2` with bounded automatic retries (respecting
  `Retry-After` up to #{@welcome_max_retry_delay_ms}ms). Accepts injectable
  `retry_delay_fn:` for deterministic zero-wait testing.
  """
  @spec run_welcome_with_bounded_retries(map(), keyword(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def run_welcome_with_bounded_retries(
        connect_ref,
        opts \\ [],
        rounds_left \\ @welcome_max_auto_retries
      ) do
    case dispatch_oauth_welcome(connect_ref, opts) do
      {:ok, %{failed: []} = outcome} ->
        {:ok, outcome}

      {:ok, %{failed: failed} = outcome} when rounds_left > 1 ->
        delay_ms = retry_delay_for_failures(failed)
        max_inline_wait_ms = Keyword.get(opts, :max_inline_wait_ms, @welcome_max_retry_delay_ms)

        if delay_ms > max_inline_wait_ms do
          # Honor server Retry-After without sleeping past the inline task budget:
          # leave `next_retry_at` persisted for a later retry rather than retrying early.
          Logger.warning(
            "slack_onboarding_welcome_retry_deferred delay_ms=#{delay_ms} max_inline_wait_ms=#{max_inline_wait_ms}"
          )

          {:ok, outcome}
        else
          wait_fn = Keyword.get(opts, :retry_delay_fn, &SystemsClock.sleep/1)
          wait_fn.(delay_ms)
          run_welcome_with_bounded_retries(connect_ref, opts, rounds_left - 1)
        end

      {:ok, %{failed: failed} = outcome} ->
        Logger.warning(
          "slack_onboarding_welcome_retries_exhausted failed_count=#{length(failed)}"
        )

        {:ok, outcome}

      {:error, reason} ->
        Logger.warning("slack_onboarding_welcome_failed reason=#{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Synchronous core of the OAuth completion welcome DM, directly callable in tests.
  """
  @spec dispatch_oauth_welcome(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def dispatch_oauth_welcome(connect_or_ref, opts \\ []) when is_map(connect_or_ref) do
    with {:ok, connect} <- load_full_slack_connect(connect_or_ref),
         :ok <- require_oauth_complete(connect) do
      bot_user_id = trim(connect["bot_user_id"])
      workspace_id = trim(connect["workspace_id"])
      generation = trim(connect["connect_generation"])
      installer_id = trim(connect["owner_user_id"])
      initiator_email = trim(Keyword.get(opts, :initiator_email) || connect["initiator_email"])

      case resolve_initiator_user_id(connect, initiator_email, opts) do
        {:error, lookup_reason} ->
          # Transient email lookup failure: do NOT silently fall back to sending
          # business welcome to the IT installer; surface as retryable failure.
          {:ok, %{sent: [], skipped: [], failed: [{initiator_email, lookup_reason}]}}

        {:ok, initiator_id} ->
          dispatch_welcome_for_resolved_users(
            connect,
            workspace_id,
            generation,
            bot_user_id,
            installer_id,
            initiator_id,
            opts
          )
      end
    end
  end

  defp dispatch_welcome_for_resolved_users(
         connect,
         workspace_id,
         generation,
         bot_user_id,
         installer_id,
         initiator_id,
         opts
       ) do
    installer_check = classify_human_recipient(connect, installer_id, bot_user_id, opts)
    initiator_check = classify_human_recipient(connect, initiator_id, bot_user_id, opts)

    unknown_failures =
      []
      |> maybe_append_unknown(installer_id, installer_check)
      |> maybe_append_unknown(initiator_id, initiator_check)
      |> Enum.uniq_by(&elem(&1, 0))

    installer_eligible? = installer_check == {:ok, :eligible}
    initiator_eligible? = initiator_check == {:ok, :eligible}
    initiator_unknown? = initiator_id != "" and match?({:error, _}, initiator_check)

    targets =
      cond do
        initiator_unknown? ->
          # Do not degrade to sending business welcome to IT installer when the
          # business lead's `users.info` check failed transiently.
          []

        initiator_eligible? and installer_eligible? and initiator_id != installer_id ->
          [
            {installer_id, :installer_confirmation},
            {initiator_id, :business_lead_welcome}
          ]

        initiator_eligible? ->
          [{initiator_id, :business_lead_welcome}]

        installer_eligible? ->
          [{installer_id, :business_lead_welcome}]

        true ->
          []
      end

    initial = %{sent: [], skipped: [], failed: unknown_failures}

    outcome =
      Enum.reduce(targets, initial, fn {user_id, kind}, acc ->
        case send_welcome_once(connect, workspace_id, generation, user_id, kind, opts) do
          {:ok, :sent} -> %{acc | sent: acc.sent ++ [{user_id, kind}]}
          {:ok, :reconciled_sent} -> %{acc | skipped: acc.skipped ++ [{user_id, :already_sent}]}
          {:ok, {:skipped, reason}} -> %{acc | skipped: acc.skipped ++ [{user_id, reason}]}
          {:error, reason} -> %{acc | failed: acc.failed ++ [{user_id, reason}]}
        end
      end)

    {:ok, outcome}
  end

  defp maybe_append_unknown(list, user_id, {:error, reason}) when user_id != "",
    do: list ++ [{user_id, {:identity_unknown, reason}}]

  defp maybe_append_unknown(list, _user_id, _check), do: list

  defp load_full_slack_connect(%{"bot_token" => token} = connect)
       when is_binary(token) and token != "",
       do: {:ok, connect}

  defp load_full_slack_connect(ref) do
    group_id = trim(ref["group_id"])
    connect_id = trim(ref["connect_id"])

    if group_id != "" and connect_id != "" do
      ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack")
    else
      {:error, :invalid_request}
    end
  end

  defp resolve_initiator_user_id(_connect, "", _opts), do: {:ok, ""}

  defp resolve_initiator_user_id(connect, email, opts) do
    resolver = Keyword.get(opts, :email_lookup_fn, &default_email_lookup/2)

    case resolver.(connect, email) do
      {:ok, user_id} when is_binary(user_id) -> {:ok, trim(user_id)}
      :not_found -> {:ok, ""}
      {:error, reason} -> {:error, {:email_lookup_failed, reason}}
      :error -> {:ok, ""}
    end
  end

  defp default_email_lookup(connect, email) do
    case SlackAPI.request_form(SlackAPI.installation(connect), "users.lookupByEmail",
           email: email
         ) do
      %{"user" => %{"id" => id}} when is_binary(id) and id != "" -> {:ok, id}
      _other -> :not_found
    end
  rescue
    e in SlackAPI.Error ->
      cond do
        e.message in ["users_not_found", "user_not_found"] ->
          :not_found

        is_integer(e.retry_after) and e.retry_after > 0 ->
          {:error, {:retry_after, e.retry_after * 1_000, e.message}}

        true ->
          {:error, e.message}
      end

    ArgumentError ->
      {:error, :oauth_incomplete}
  end

  defp classify_human_recipient(_connect, "", _bot_user_id, _opts), do: {:ok, :ineligible}

  defp classify_human_recipient(_connect, user_id, bot_user_id, _opts)
       when user_id == bot_user_id,
       do: {:ok, :ineligible}

  defp classify_human_recipient(connect, user_id, _bot_user_id, opts) do
    checker = Keyword.get(opts, :recipient_check_fn, &default_recipient_check/2)
    checker.(connect, user_id)
  end

  defp default_recipient_check(connect, user_id) do
    case SlackAPI.user_info(SlackAPI.installation(connect), user_id) do
      %{"id" => ^user_id} = user ->
        if WorkspaceMember.full_member?(connect, user),
          do: {:ok, :eligible},
          else: {:ok, :ineligible}

      %{} ->
        {:ok, :ineligible}
    end
  rescue
    e in SlackAPI.Error ->
      cond do
        e.message in ["user_not_found", "user_not_visible"] ->
          {:ok, :ineligible}

        is_integer(e.retry_after) and e.retry_after > 0 ->
          {:error, {:retry_after, e.retry_after * 1_000, e.message}}

        true ->
          {:error, e.message}
      end

    ArgumentError ->
      {:error, :oauth_incomplete}
  end

  defp send_welcome_once(connect, workspace_id, generation, user_id, kind, opts) do
    group_id = trim(connect["group_id"])
    connect_id = trim(connect["connect_id"])
    tenant_id = trim(connect["tenant_id"])

    receipt_key = "#{workspace_id}:#{user_id}:#{@welcome_receipt_version}"

    op_ref =
      PersonalMessages.operation_ref(
        "#{@welcome_receipt_version}:#{connect_id}:#{workspace_id}:#{user_id}"
      )

    oldest_ts = PersonalMessages.reconcile_oldest_ts()

    claim_opts =
      opts
      |> Keyword.take([:lease_ms, :max_attempts])
      |> Keyword.put(:oldest_ts, oldest_ts)
      |> maybe_put_kw(:now_ms, resolve_now_ms_opt(opts, :now_ms))

    case ProviderConnects.claim_slack_onboarding_welcome_receipt(
           group_id,
           connect_id,
           generation,
           receipt_key,
           op_ref,
           claim_opts
         ) do
      {:ok, {:reconcile, entry}} ->
        reconcile_and_maybe_send(
          tenant_id,
          connect,
          group_id,
          connect_id,
          generation,
          receipt_key,
          entry["claim_id"],
          user_id,
          kind,
          entry,
          opts
        )

      {:ok, {:send, entry}} ->
        perform_welcome_send(
          tenant_id,
          connect,
          group_id,
          connect_id,
          generation,
          receipt_key,
          entry["claim_id"],
          user_id,
          kind,
          entry["operation_ref"] || op_ref,
          opts
        )

      {:error, {:retry_not_due, next_retry_at}} ->
        {:ok, {:skipped, {:retry_not_due, next_retry_at}}}

      {:error, reason}
      when reason in [:already_sent, :in_flight, :max_attempts_reached, :stale_connect_generation] ->
        {:ok, {:skipped, reason}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reconcile_and_maybe_send(
         tenant_id,
         connect,
         group_id,
         connect_id,
         generation,
         receipt_key,
         claim_id,
         user_id,
         kind,
         entry,
         opts
       ) do
    op_ref = entry["operation_ref"]
    reconciler = Keyword.get(opts, :reconcile_fn, &default_reconcile_dm/4)

    case reconciler.(connect, user_id, op_ref, entry) do
      {:ok, %{"ts" => ts} = msg} ->
        channel_id = msg["channel"] || entry["channel_id"]

        case settle_receipt!(
               group_id,
               connect_id,
               generation,
               receipt_key,
               claim_id,
               {:sent, ts, channel_id}
             ) do
          :ok -> {:ok, :reconciled_sent}
          {:error, :stale_claim} -> {:ok, {:skipped, :stale_claim}}
          {:error, reason} -> {:error, {:receipt_persist_failed, reason}}
        end

      :not_found ->
        if entry["reconcile_only"] == true do
          # An expired `"sending"` receipt may have already dispatched an HTTP
          # POST; keep it `ambiguous` instead of blind-resending on empty history.
          next_retry_at = current_now_ms(opts) + @welcome_default_retry_delay_ms

          _ =
            settle_receipt!(
              group_id,
              connect_id,
              generation,
              receipt_key,
              claim_id,
              {:ambiguous, entry["channel_id"], "sending_lease_expired_unconfirmed",
               next_retry_at}
            )

          {:error, {:ambiguous, :sending_lease_expired_unconfirmed}}
        else
          # History was completely scanned with zero remaining pages and prior
          # worker never crossed the pre-POST fence: count resend against attempts.
          case ProviderConnects.reserve_slack_onboarding_welcome_retry_send(
                 group_id,
                 connect_id,
                 generation,
                 receipt_key,
                 claim_id,
                 Keyword.take(opts, [:max_attempts])
               ) do
            {:ok, _reserved} ->
              perform_welcome_send(
                tenant_id,
                connect,
                group_id,
                connect_id,
                generation,
                receipt_key,
                claim_id,
                user_id,
                kind,
                op_ref,
                opts
              )

            {:error, :max_attempts_reached} ->
              _ =
                settle_receipt!(
                  group_id,
                  connect_id,
                  generation,
                  receipt_key,
                  claim_id,
                  {:failed_definite, "max_attempts_reached", nil}
                )

              {:ok, {:skipped, :max_attempts_reached}}

            {:error, :stale_claim} ->
              {:ok, {:skipped, :stale_claim}}

            {:error, reason} ->
              {:error, reason}
          end
        end

      {:uncertain, reason} ->
        next_retry_at = current_now_ms(opts) + @welcome_default_retry_delay_ms

        _ =
          settle_receipt!(
            group_id,
            connect_id,
            generation,
            receipt_key,
            claim_id,
            {:ambiguous, entry["channel_id"], to_string(reason), next_retry_at}
          )

        {:error, {:ambiguous, reason}}

      {:error, reason} ->
        next_retry_at = current_now_ms(opts) + @welcome_default_retry_delay_ms

        _ =
          settle_receipt!(
            group_id,
            connect_id,
            generation,
            receipt_key,
            claim_id,
            {:ambiguous, entry["channel_id"], inspect(reason), next_retry_at}
          )

        {:error, {:ambiguous, reason}}
    end
  end

  # Walks DM history with `include_all_metadata: true` up to 3 pages of 20 messages.
  # Crucially distinguishes complete exhaustion (`:not_found`, `next_cursor == ""`)
  # from truncated pagination (`{:uncertain, :history_truncated}`, `next_cursor != ""`)
  # so a busy DM never causes a blind duplicate welcome post.
  defp default_reconcile_dm(connect, user_id, op_ref, entry) do
    token = trim(connect["bot_token"])
    channel_id = trim(entry["channel_id"])

    with {:ok, dm_channel} <- resolve_dm_channel(connect, user_id, channel_id) do
      base_opts =
        [include_all_metadata: true, limit: @welcome_reconcile_page_limit]
        |> maybe_put_kw(:oldest, entry["oldest_ts"])

      walk_dm_history_for_op_ref(
        token,
        dm_channel,
        op_ref,
        base_opts,
        nil,
        @welcome_reconcile_max_pages
      )
    end
  end

  defp walk_dm_history_for_op_ref(_token, _channel, _op_ref, _base_opts, _cursor, 0),
    do: {:uncertain, :history_truncated}

  defp walk_dm_history_for_op_ref(token, channel, op_ref, base_opts, cursor, pages_left) do
    query_opts = maybe_put_kw(base_opts, :cursor, cursor)
    {messages, next_cursor} = SlackAPI.conversation_history(token, channel, query_opts)

    case Enum.find(List.wrap(messages), &matching_delivery_message?(&1, op_ref)) do
      %{} = msg ->
        {:ok, Map.put_new(msg, "channel", channel)}

      nil ->
        next = trim(next_cursor)

        cond do
          next == "" ->
            :not_found

          pages_left == 1 ->
            {:uncertain, :history_truncated}

          true ->
            walk_dm_history_for_op_ref(token, channel, op_ref, base_opts, next, pages_left - 1)
        end
    end
  rescue
    e in SlackAPI.Error -> {:error, e.message}
  end

  defp matching_delivery_message?(
         %{
           "metadata" => %{
             "event_type" => "comma_delivery",
             "event_payload" => %{"operation_ref" => op_ref}
           }
         },
         op_ref
       ),
       do: true

  defp matching_delivery_message?(_msg, _op_ref), do: false

  defp resolve_dm_channel(_connect, _user_id, channel_id) when channel_id != "",
    do: {:ok, channel_id}

  defp resolve_dm_channel(connect, user_id, _empty) do
    case SlackAPI.request_form(SlackAPI.installation(connect), "conversations.open",
           users: user_id
         ) do
      %{"channel" => %{"id" => id}} when is_binary(id) and id != "" -> {:ok, id}
      _other -> {:error, :dm_channel_unavailable}
    end
  rescue
    e in SlackAPI.Error -> {:error, e.message}
    ArgumentError -> {:error, :oauth_incomplete}
  end

  defp perform_welcome_send(
         tenant_id,
         connect,
         group_id,
         connect_id,
         generation,
         receipt_key,
         claim_id,
         user_id,
         kind,
         op_ref,
         opts
       ) do
    {text, blocks} = welcome_copy(connect, kind)
    metadata = PersonalMessages.delivery_metadata(op_ref)
    sender = Keyword.get(opts, :send_dm_fn, &default_send_dm/6)

    # Sink the pre-POST CAS `sending` fence into `post_direct_surface` so it runs
    # AFTER `verify_direct_surface_user` and `conversations.open` and IMMEDIATELY
    # BEFORE `write_slack_message` (`chat.postMessage`).
    before_write_fn = fn channel_id ->
      if hook = Keyword.get(opts, :before_post_fn) do
        hook.(%{
          claim_id: claim_id,
          receipt_key: receipt_key,
          user_id: user_id,
          channel_id: channel_id
        })
      end

      confirm_now = resolve_now_ms_opt(opts, :confirm_now_ms) || current_now_ms(opts)

      confirm_opts =
        opts
        |> Keyword.take([:lease_ms])
        |> Keyword.put(:now_ms, confirm_now)
        |> maybe_put_kw(:channel_id, channel_id)

      ProviderConnects.confirm_slack_onboarding_welcome_sending(
        group_id,
        connect_id,
        generation,
        receipt_key,
        claim_id,
        confirm_opts
      )
    end

    case sender.(tenant_id, connect, user_id, text, blocks,
           metadata: metadata,
           ambiguous_write?: true,
           verify_internal_user?: true,
           before_write_fn: before_write_fn
         ) do
      {:ok, resp} ->
        case settle_receipt!(
               group_id,
               connect_id,
               generation,
               receipt_key,
               claim_id,
               {:sent, resp["ts"], resp["channel"]}
             ) do
          :ok -> {:ok, :sent}
          {:error, :stale_claim} -> {:ok, {:skipped, :stale_claim}}
          {:error, reason} -> {:error, {:receipt_persist_failed, reason}}
        end

      {:error, :stale_claim} ->
        {:ok, {:skipped, :stale_claim}}

      {:error, {:ambiguous, reason}} ->
        # Compute `next_retry_at` AFTER the response completes.
        next_retry_at = current_now_ms(opts) + @welcome_default_retry_delay_ms

        _ =
          settle_receipt!(
            group_id,
            connect_id,
            generation,
            receipt_key,
            claim_id,
            {:ambiguous, nil, to_string(reason), next_retry_at}
          )

        {:error, {:ambiguous, reason}}

      {:error, {:retry_after, retry_ms, reason}} ->
        # Persist the full server-requested Retry-After anchored to response time.
        delay = max(retry_ms, 100)
        next_retry_at = current_now_ms(opts) + delay

        _ =
          settle_receipt!(
            group_id,
            connect_id,
            generation,
            receipt_key,
            claim_id,
            {:failed_definite, to_string(reason), next_retry_at}
          )

        {:error, {:retry_after, delay, reason}}

      {:error, reason} ->
        next_retry_at = current_now_ms(opts) + @welcome_default_retry_delay_ms

        _ =
          settle_receipt!(
            group_id,
            connect_id,
            generation,
            receipt_key,
            claim_id,
            {:failed_definite, inspect(reason), next_retry_at}
          )

        {:error, reason}
    end
  end

  defp settle_receipt!(group_id, connect_id, generation, receipt_key, claim_id, settlement) do
    case ProviderConnects.settle_slack_onboarding_welcome_receipt(
           group_id,
           connect_id,
           generation,
           receipt_key,
           claim_id,
           settlement
         ) do
      :ok ->
        :ok

      {:error, :stale_claim} ->
        {:error, :stale_claim}

      {:error, reason} ->
        Logger.warning("slack_onboarding_welcome_receipt_settle_failed reason=#{inspect(reason)}")
        {:error, reason}
    end
  end

  defp retry_delay_for_failures(failed) do
    failed
    |> Enum.map(fn
      {_id, {:retry_after, ms, _reason}} when is_integer(ms) ->
        max(ms, 100)

      {_id, {:identity_unknown, {:retry_after, ms, _reason}}} when is_integer(ms) ->
        max(ms, 100)

      {_id, {:email_lookup_failed, {:retry_after, ms, _reason}}} when is_integer(ms) ->
        max(ms, 100)

      _other ->
        @welcome_default_retry_delay_ms
    end)
    |> Enum.max(fn -> @welcome_default_retry_delay_ms end)
  end

  defp default_send_dm(tenant_id, connect, user_id, text, blocks, opts) do
    SlackProvider.post_direct_surface(tenant_id, connect, user_id, text, blocks, opts)
  end

  defp welcome_copy(connect, :installer_confirmation) do
    workspace = nonblank(connect["workspace_name"], "your Slack workspace")
    text = "Comma is now connected to #{workspace}."
    blocks = [%{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => text}}]
    {text, blocks}
  end

  defp welcome_copy(connect, :business_lead_welcome) do
    bot_name = nonblank(connect["app_name"], "Comma")

    text =
      "#{bot_name} is online in Slack.\n" <>
        "• Drop an error, doc, or task right here to start.\n" <>
        "• For private channels, run `/invite @#{bot_name}`.\n" <>
        "• If a task needs an external tool, I'll share an authorization link right in the chat."

    blocks = [%{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => text}}]
    {text, blocks}
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp resolve_slack_connect(tenant_id, group_id, connect_id) do
    case ProviderConnects.get_active_connect_by_id(group_id, connect_id, "slack") do
      {:ok, %{"tenant_id" => ^tenant_id} = connect} ->
        if connect["disabled_at"] in [nil, ""] do
          {:ok, connect}
        else
          {:error, :connect_inactive}
        end

      {:ok, _other_tenant} ->
        {:error, :connect_not_found}

      {:error, :not_found} ->
        {:error, :connect_not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp require_oauth_complete(connect) do
    if trim(connect["bot_token"]) != "" and trim(connect["workspace_id"]) != "" and
         (connect["oauth_completed_at"] || 0) > 0 do
      :ok
    else
      {:error, :oauth_incomplete}
    end
  end

  defp current_now_ms(opts) do
    resolve_now_ms_opt(opts, :now_ms) || SystemsClock.system_time(:millisecond)
  end

  defp resolve_now_ms_opt(opts, key) do
    case Keyword.get(opts, key) do
      fun when is_function(fun, 0) -> fun.()
      n when is_integer(n) -> n
      _other -> nil
    end
  end

  defp maybe_put_kw(opts, _key, nil), do: opts
  defp maybe_put_kw(opts, _key, ""), do: opts
  defp maybe_put_kw(opts, key, value), do: Keyword.put(opts, key, value)

  defp parse_non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp parse_non_neg_int(_other), do: 0

  defp get(params, key), do: Map.get(params, key) || Map.get(params, String.to_atom(key))

  defp nonblank(value, default) do
    case trim(value) do
      "" -> default
      text -> text
    end
  end

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
