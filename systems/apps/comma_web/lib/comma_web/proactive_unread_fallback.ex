defmodule CommaWeb.ProactiveUnreadFallback do
  @moduledoc """
  Zero-LLM unread fallback for proactive Home reminders.

  When the owner is considered desktop-active (`app_active: true`), the Router
  sends automatic non-code, non-signal reminders only in Home. If the owner has
  ready bound personal IM targets, `HomeMail` schedules one delayed check
  (3 minutes). When the job runs, if the Router's committed Home reminder is
  still unread (`read_seq < msg.seq`), unanswered in Home, and the matter has
  not been handled/quieted/snoozed or superseded, the server forwards that
  exact Router-authored text to each currently ready personal target.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 2

  require Logger

  alias Comma.{RouterNotifications, Workspaces}
  alias CommaWeb.{Proactive, ProactiveCheck, ProactiveDelivery}
  alias SalixIM.{Conversations, MailInteraction}
  alias SalixIM.Provider.OperationRegistry

  @delay_seconds 180
  @unique_period_seconds 600
  @dedup_ttl_s 86_400
  @dedup_redis Comma.MiniApps.RateLimit.Redis
  @page_limit 30
  @max_text_chars 4_000
  @release_claim_script """
  if redis.call("GET", KEYS[1]) == ARGV[1] then
    return redis.call("DEL", KEYS[1])
  else
    return 0
  end
  """

  @doc "The fallback delay in seconds."
  def delay_seconds, do: @delay_seconds

  @doc "Whether a committed `MailInteraction` entry qualifies for unread personal IM fallback."
  def eligible?(%{} = entry) do
    entry["automatic"] == true and
      entry["account_id"] not in ~w(station_task task internal:open_web) and
      entry["pool"] not in ~w(code agent_code prep signal) and
      get_in(entry, ["assessment", "code"]) != true and
      get_in(entry, ["assessment", "prep"]) != true and
      get_in(entry, ["assessment", "signal"]) != true and
      get_in(entry, ["assessment", "junk"]) != true and
      get_in(entry, ["decision", "decision"]) == "notify" and
      entry["state"] not in ~w(handled quiet snoozed failed)
  end

  def eligible?(_entry), do: false

  @doc """
  Schedules a delayed unread fallback check after `HomeMail` commits `notify`
  for an automatic non-code, non-signal reminder while the owner is active on
  the desktop App and has at least one ready personal IM target.

  Best-effort: never raises or blocks the `notify` action.
  """
  def maybe_enqueue(workspace, owner_id, home_id, key, entry, request_id, opts \\ [])

  def maybe_enqueue(
        %{"id" => workspace_id, "default_group_id" => group_id} = workspace,
        owner_id,
        home_id,
        key,
        %{"generation" => generation} = entry,
        request_id,
        opts
      )
      when is_binary(workspace_id) and is_binary(group_id) and is_binary(owner_id) and
             is_binary(home_id) and is_binary(key) and is_integer(generation) and
             is_binary(request_id) and request_id != "" do
    with true <- eligible?(entry),
         true <- Keyword.get(opts, :ignore_presence, false) == true or present?(owner_id, opts),
         [_ | _] <- ready_targets(workspace, owner_id) do
      committed = committed_entry(group_id, home_id, key, generation)
      direct_entry = committed || entry
      direct_home? = direct_home_entry?(direct_entry)

      dedup_request_id =
        case direct_home? && direct_entry["home_message_id"] do
          id when is_binary(id) and id != "" -> "direct:" <> id
          _ -> request_id
        end

      presented_seq =
        presented_seq_from(committed) ||
          if(direct_home?, do: direct_home_message_seq(group_id, home_id, direct_entry))

      tail_seq = current_tail_seq(group_id, home_id)

      after_seq =
        if direct_home? do
          base_seq = presented_seq || tail_seq
          max(base_seq - 1, 0)
        else
          presented_seq || tail_seq
        end

      # Establish the workspace's Router read baseline before the Router emits
      # its visible Home reply so desktop-only workspaces do not initialize
      # `read_seq` past the reminder on a later badge poll. Skip initializing an
      # empty baseline if the reminder is already posted (direct_home or an
      # out-of-order Router reply before `notify`).
      if not direct_home? and
           (is_integer(RouterNotifications.read_seq(workspace_id)) or
              not visible_reply_already_posted?(
                group_id,
                home_id,
                presented_seq,
                workspace["router_agent_id"],
                key
              )) do
        _ = safe_reconcile(workspace)
      end

      delay = Keyword.get(opts, :delay_seconds, @delay_seconds)

      job_args = %{
        "workspace_id" => workspace_id,
        "group_id" => group_id,
        "home_id" => home_id,
        "owner_user_id" => owner_id,
        "key" => key,
        "generation" => generation,
        "notify_request_id" => dedup_request_id,
        "queued_at_ms" =>
          get_in(direct_entry, ["decision", "decided_at"]) ||
            SystemsClock.system_time(:millisecond),
        "after_seq" => after_seq
      }

      job_opts =
        [
          unique: [
            period: @unique_period_seconds,
            fields: [:worker, :args],
            keys: [:workspace_id, :key, :generation, :notify_request_id],
            states: [:available, :scheduled, :executing, :retryable, :completed]
          ]
        ]
        |> then(fn list ->
          if is_integer(delay) and delay > 0 do
            Keyword.put(list, :scheduled_at, DateTime.add(SystemsClock.utc_now(), delay, :second))
          else
            list
          end
        end)

      job = new(job_args, job_opts)

      case Oban.insert(Comma.Oban, job) do
        {:ok, inserted} -> {:ok, inserted}
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> :skipped
    end
  rescue
    e ->
      Logger.warning(
        "proactive_unread_fallback maybe_enqueue failed key=#{inspect(key)} reason=#{Exception.message(e)}"
      )

      {:error, {:exception, Exception.message(e)}}
  catch
    kind, reason ->
      Logger.warning(
        "proactive_unread_fallback maybe_enqueue caught key=#{inspect(key)} kind=#{inspect(kind)} reason=#{inspect(reason, limit: 3)}"
      )

      {:error, {kind, reason}}
  end

  def maybe_enqueue(_workspace, _owner_id, _home_id, _key, _entry, _request_id, _opts),
    do: :skipped

  @impl Oban.Worker
  def timeout(_job), do: 30_000

  @impl Oban.Worker
  def backoff(_job), do: 30

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    deliver(args, job: job)
  end

  @doc false
  def deliver(args, opts \\ [])

  def deliver(
        %{
          "workspace_id" => workspace_id,
          "group_id" => group_id,
          "home_id" => home_id,
          "owner_user_id" => owner_id,
          "key" => key,
          "generation" => generation,
          "notify_request_id" => request_id,
          "after_seq" => after_seq
        } = args,
        opts
      )
      when is_binary(workspace_id) and is_binary(group_id) and is_binary(home_id) and
             is_binary(owner_id) and is_binary(key) and is_integer(generation) and
             is_binary(request_id) and is_integer(after_seq) do
    with {:ok, workspace} <-
           Workspaces.authorize_group_owner(workspace_id, group_id, owner_id),
         {:ok, workspace} <- CommaWeb.SalixClient.resolve_workspace_scope(workspace),
         {:ok, true} <- Proactive.automatic?(group_id, owner_id),
         {:ok, conversation} <- Conversations.get_group_conversation_record(group_id, home_id),
         %{} = entry <- MailInteraction.entries(conversation)[key],
         true <- entry["owner_id"] == owner_id and entry["generation"] == generation,
         true <- eligible?(entry),
         false <-
           MailInteraction.scope_suppressed?(conversation, owner_id, entry, queued_at(args, opts)),
         direct_home? = direct_home_entry?(entry),
         effective_after_seq =
           effective_direct_after_seq(direct_home?, entry, after_seq),
         {:ok, messages} <- list_messages_after(group_id, home_id, effective_after_seq),
         {:ok, reminder_seq, text} <-
           locate_reminder_message(
             group_id,
             home_id,
             entry,
             messages,
             workspace["router_agent_id"],
             key,
             effective_after_seq
           ),
         false <- owner_engaged_after?(messages, reminder_seq),
         false <- read_past?(workspace_id, reminder_seq),
         targets when targets != [] <-
           ready_targets(workspace, owner_id)
           |> Enum.reject(fn target ->
             not direct_home? and
               already_sent_to_connect?(messages, target["connect_id"], key, reminder_seq)
           end) do
      now_ms = SystemsClock.system_time(:millisecond)

      case ProactiveCheck.owner_quiet_hours_until_ms(
             workspace_id,
             owner_id,
             entry,
             entry["pool"] || "ordinary",
             now_ms,
             conversation: conversation,
             owner_id: owner_id
           ) do
        quiet_until_ms when is_integer(quiet_until_ms) ->
          ProactiveCheck.QuietHours.snooze_job(
            Keyword.get(opts, :job),
            quiet_until_ms,
            now_ms,
            fn ->
              ProactiveCheck.owner_quiet_hours_until_ms(
                workspace_id,
                owner_id,
                entry,
                entry["pool"] || "ordinary",
                now_ms,
                group_id: group_id,
                home_id: home_id
              )
            end
          )

        nil ->
          dispatch = Keyword.get(opts, :dispatch, &default_dispatch/4)

          Enum.each(targets, fn target ->
            formatted_text = format_and_bound(text, target["provider"])

            send_target(
              workspace_id,
              home_id,
              reminder_seq,
              workspace["router_agent_id"],
              target,
              formatted_text,
              dispatch
            )
          end)

          :ok
      end
    else
      _ -> :ok
    end
  end

  def deliver(_args, _opts), do: :ok

  defp queued_at(%{"queued_at_ms" => time}, _) when is_integer(time), do: time

  defp queued_at(_, opts) do
    case opts[:job] do
      %Oban.Job{inserted_at: %DateTime{} = time} -> DateTime.to_unix(time, :millisecond)
      _ -> nil
    end
  end

  defp present?(owner_id, opts) do
    case Keyword.fetch(opts, :present?) do
      {:ok, value} when is_boolean(value) -> value
      {:ok, fun} when is_function(fun, 0) -> fun.() == true
      :error -> Comma.Accounts.present?(owner_id)
    end
  end

  defp ready_targets(workspace, owner_id) do
    workspace
    |> ProactiveDelivery.personal_targets(owner_id)
    |> Enum.filter(fn target ->
      is_map(target) and target["ready"] == true and is_binary(target["tool"]) and
        target["tool"] == OperationRegistry.personal_message_tool(target["provider"]) and
        is_binary(target["provider"]) and is_binary(target["connect_id"]) and
        target["connect_id"] != ""
    end)
  end

  @doc "Best-effort baseline initialization before a proactive handoff wakes the Router."
  def ensure_read_baseline(%{"id" => workspace_id} = workspace) when is_binary(workspace_id) do
    if is_nil(RouterNotifications.read_seq(workspace_id)) do
      _ = safe_reconcile(workspace)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def ensure_read_baseline(_workspace), do: :ok

  defp safe_reconcile(workspace) do
    RouterNotifications.reconcile(workspace, continue?: false)
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp committed_entry(group_id, home_id, key, generation) do
    with {:ok, conversation} <- Conversations.get_group_conversation_record(group_id, home_id),
         %{"generation" => ^generation} = entry <- MailInteraction.entries(conversation)[key] do
      entry
    else
      _ -> nil
    end
  end

  defp presented_seq_from(%{"presented_seq" => seq}) when is_integer(seq) and seq > 0, do: seq
  defp presented_seq_from(_entry), do: nil

  defp direct_home_entry?(%{"home_message_id" => id}) when is_binary(id) and id != "", do: true
  defp direct_home_entry?(_entry), do: false

  defp direct_home_message_seq(group_id, home_id, %{"home_message_id" => home_msg_id})
       when is_binary(home_msg_id) and home_msg_id != "" do
    case Conversations.get_group_conversation_message(group_id, home_id, home_msg_id) do
      {:ok, %{"seq" => seq}} when is_integer(seq) and seq > 0 -> seq
      _ -> nil
    end
  end

  defp direct_home_message_seq(_group_id, _home_id, _entry), do: nil

  defp effective_direct_after_seq(true, entry, after_seq) do
    case presented_seq_from(entry) do
      seq when is_integer(seq) and seq > 0 -> min(after_seq, seq - 1)
      _ -> after_seq
    end
  end

  defp effective_direct_after_seq(_direct_home?, _entry, after_seq), do: after_seq

  defp locate_reminder_message(
         group_id,
         home_id,
         %{"home_message_id" => home_msg_id} = entry,
         _messages,
         router_agent_id,
         key,
         after_seq
       )
       when is_binary(home_msg_id) and home_msg_id != "" do
    with {:ok, msg} <-
           Conversations.get_group_conversation_message(group_id, home_id, home_msg_id),
         true <- visible_router_reply?(msg, router_agent_id),
         true <- get_in(msg, ["metadata", "mail_source"]) == key,
         true <- is_integer(msg["seq"]) and msg["seq"] > after_seq,
         true <- is_nil(entry["presented_seq"]) or msg["seq"] == entry["presented_seq"],
         text when is_binary(text) and text != "" <- extract_text(msg["content"]) do
      {:ok, msg["seq"], text}
    else
      _ -> :not_found
    end
  end

  defp locate_reminder_message(
         _group_id,
         _home_id,
         entry,
         messages,
         router_agent_id,
         key,
         _after_seq
       ) do
    find_reminder_message(messages, router_agent_id, key,
      skip_image_blocks?: CommaWeb.ProactiveMoment.moment?(entry)
    )
  end

  defp visible_reply_already_posted?(group_id, home_id, presented_seq, router_agent_id, key)
       when is_integer(presented_seq) and presented_seq > 0 do
    case list_messages_after(group_id, home_id, presented_seq) do
      {:ok, messages} ->
        match?({:ok, _, _}, find_reminder_message(messages, router_agent_id, key))

      _ ->
        false
    end
  end

  defp visible_reply_already_posted?(_group_id, _home_id, _presented_seq, _router_agent_id, _key),
    do: false

  defp current_tail_seq(group_id, home_id) do
    case Conversations.list_group_conversation_message_page(group_id, home_id, limit: 1) do
      {:ok, %{"bounds" => %{"tail_seq" => seq}}} when is_integer(seq) and seq > 0 -> seq
      _ -> 0
    end
  end

  defp list_messages_after(group_id, home_id, after_seq) do
    opts = [after_seq: after_seq, limit: @page_limit, require_contiguous: true]

    case Conversations.list_group_conversation_message_page(group_id, home_id, opts) do
      {:ok, %{"messages" => messages, "has_newer" => false}} when is_list(messages) ->
        {:ok, Enum.filter(messages, &(is_integer(&1["seq"]) and &1["seq"] > after_seq))}

      {:ok, %{"has_newer" => true}} ->
        {:error, :window_truncated}

      _ ->
        {:error, :messages_unavailable}
    end
  end

  defp owner_engaged_after?(messages, reminder_seq) when is_integer(reminder_seq) do
    Enum.any?(
      messages,
      &(is_integer(&1["seq"]) and &1["seq"] > reminder_seq and owner_message?(&1))
    )
  end

  defp owner_message?(msg) do
    cond do
      msg["actor_type"] == "user" ->
        true

      get_in(msg, ["platform_message", "role"]) == "user" ->
        true

      is_map(msg["agent_input"]) ->
        origin =
          Map.get(msg["agent_input"], :trusted_origin) ||
            Map.get(msg["agent_input"], "trusted_origin") || %{}

        origin["source_actor_type"] == "provider_user"

      true ->
        false
    end
  end

  @doc false
  def find_reminder_message(messages, router_agent_id, key, opts \\ [])

  def find_reminder_message(messages, router_agent_id, key, opts)
      when is_binary(router_agent_id) do
    skip_images? = Keyword.get(opts, :skip_image_blocks?, false) == true

    case Enum.split_while(messages, &(not own_mail_notify?(&1, key))) do
      {before_notify, [_own_notify | after_notify]} ->
        case find_reply_after_notify(after_notify, router_agent_id, key, skip_images?) do
          {:ok, _seq, _text} = found ->
            found

          :not_found ->
            find_reply_before_notify(before_notify, router_agent_id, key, skip_images?)
        end

      {all_messages, []} ->
        all_messages
        |> slice_after_own_present(key)
        |> find_reply_after_notify(router_agent_id, key, skip_images?)
    end
  end

  def find_reminder_message(_messages, _router_agent_id, _key, _opts), do: :not_found

  defp find_reply_after_notify(messages, router_agent_id, key, skip_images?) do
    Enum.reduce_while(messages, :not_found, fn msg, :not_found ->
      cond do
        different_mail_present?(msg, key) or different_direct_home?(msg, key) or
            owner_message?(msg) ->
          {:halt, :not_found}

        visible_router_reply?(msg, router_agent_id) ->
          if skip_images? and has_image_block?(msg["content"]) do
            {:halt, :not_found}
          else
            case extract_text(msg["content"]) do
              text when is_binary(text) and text != "" -> {:halt, {:ok, msg["seq"], text}}
              _ -> {:cont, :not_found}
            end
          end

        true ->
          {:cont, :not_found}
      end
    end)
  end

  # Out-of-order reply before `mail.notify(key)` can only be attributed when no
  # other matter's `mail.present`/`mail.notify`, direct Home reminder, or human
  # turn landed between `mail.present(key)` and `mail.notify(key)`; scan backward
  # for the reply closest to `notify(key)`.
  defp find_reply_before_notify(messages, router_agent_id, key, skip_images?) do
    scoped = slice_after_own_present(messages, key)

    if Enum.any?(
         scoped,
         &(different_mail_present?(&1, key) or different_mail_notify?(&1, key) or
             different_direct_home?(&1, key) or owner_message?(&1))
       ) do
      :not_found
    else
      scoped
      |> Enum.reverse()
      |> Enum.reduce_while(:not_found, fn msg, :not_found ->
        if visible_router_reply?(msg, router_agent_id) do
          if skip_images? and has_image_block?(msg["content"]) do
            {:halt, :not_found}
          else
            case extract_text(msg["content"]) do
              text when is_binary(text) and text != "" -> {:halt, {:ok, msg["seq"], text}}
              _ -> {:cont, :not_found}
            end
          end
        else
          {:cont, :not_found}
        end
      end)
    end
  end

  defp has_image_block?(blocks) when is_list(blocks) do
    Enum.any?(blocks, &(is_map(&1) and &1["type"] == "image"))
  end

  defp has_image_block?(_content), do: false

  defp slice_after_own_present(messages, key) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(not own_mail_present?(&1, key)))
    |> Enum.reverse()
  end

  defp own_mail_present?(
         %{
           "actor_type" => "system",
           "kind" => "app_event",
           "metadata" => %{"event_type" => "mail.present", "mail_source" => source}
         },
         key
       )
       when is_binary(source),
       do: source == key

  defp own_mail_present?(_msg, _key), do: false

  defp own_mail_notify?(
         %{
           "actor_type" => "system",
           "kind" => "app_event",
           "metadata" => %{"event_type" => "mail.notify", "mail_source" => source}
         },
         key
       )
       when is_binary(source),
       do: source == key

  defp own_mail_notify?(_msg, _key), do: false

  defp different_mail_present?(
         %{
           "actor_type" => "system",
           "kind" => "app_event",
           "metadata" => %{"event_type" => "mail.present", "mail_source" => source}
         },
         key
       )
       when is_binary(source),
       do: source != key

  defp different_mail_present?(_msg, _key), do: false

  defp different_mail_notify?(
         %{
           "actor_type" => "system",
           "kind" => "app_event",
           "metadata" => %{"event_type" => "mail.notify", "mail_source" => source}
         },
         key
       )
       when is_binary(source),
       do: source != key

  defp different_mail_notify?(_msg, _key), do: false

  defp different_direct_home?(
         %{
           "actor_type" => "agent",
           "metadata" => %{"mail_source" => source}
         },
         key
       )
       when is_binary(source) and source != "",
       do: source != key

  defp different_direct_home?(_msg, _key), do: false

  defp visible_router_reply?(msg, router_agent_id) do
    is_integer(msg["seq"]) and msg["seq"] > 0 and
      msg["actor_type"] == "agent" and
      msg["agent_id"] == router_agent_id and
      msg["visibility"] not in ["hidden", "private"] and
      not is_map(msg["agent_input"])
  end

  defp extract_text(text) when is_binary(text), do: strip_home_notebook_footer(String.trim(text))

  defp extract_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.reject(&SalixIM.ConversationQuestion.fallback?/1)
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) ->
        case String.trim(text) do
          "" -> []
          clean -> [clean]
        end

      _ ->
        []
    end)
    |> Enum.join("\n\n")
    |> strip_home_notebook_footer()
  end

  defp extract_text(_content), do: ""

  @notebook_link_re ~r/\[Notebook\.md\]\(comma:system-file\/Comma\/Notebook\.md\)/u
  @notebook_known_tail_re ~r/(?:(?:\r?\n\s*)+|[ \t]*)(?:其余事项见\s*\[Notebook\.md\]\(comma:system-file\/Comma\/Notebook\.md\)[。.]?|Everything else is in\s*\[Notebook\.md\]\(comma:system-file\/Comma\/Notebook\.md\)\.?)\s*\z/iu
  @notebook_standalone_line_re ~r/(?:\r?\n\s*)+[ \t]*\[Notebook\.md\]\(comma:system-file\/Comma\/Notebook\.md\)[。.\s]*\z/u

  defp strip_home_notebook_footer(text) when is_binary(text) do
    if Regex.match?(@notebook_link_re, text) do
      stripped =
        cond do
          Regex.match?(@notebook_known_tail_re, text) ->
            Regex.replace(@notebook_known_tail_re, text, "")

          Regex.match?(@notebook_standalone_line_re, text) ->
            Regex.replace(@notebook_standalone_line_re, text, "")

          true ->
            Regex.replace(@notebook_link_re, text, "")
        end

      String.trim(stripped)
    else
      String.trim(text)
    end
  end

  defp read_past?(workspace_id, reminder_seq) do
    case RouterNotifications.read_seq(workspace_id) do
      seq when is_integer(seq) -> seq >= reminder_seq
      _ -> false
    end
  end

  @doc false
  def already_sent_to_connect?(messages, connect_id, key, reminder_seq) do
    messages
    |> turn_window_for(key, reminder_seq)
    |> Enum.any?(fn
      %{
        "actor_type" => "system",
        "kind" => "app_event",
        "metadata" => %{"event_type" => "provider.message"} = metadata,
        "platform_message" => %{"role" => "assistant"}
      } ->
        metadata["connect_id"] == connect_id

      _ ->
        false
    end)
  end

  defp turn_window_for(messages, key, reminder_seq) when is_integer(reminder_seq) do
    case Enum.split_while(messages, &(&1["seq"] != reminder_seq)) do
      {before_rem, [_rem | after_rem]} ->
        left =
          before_rem
          |> Enum.reverse()
          |> Enum.take_while(
            &(not own_mail_notify?(&1, key) and not different_mail_present?(&1, key) and
                not different_direct_home?(&1, key))
          )

        right =
          Enum.take_while(
            after_rem,
            &(not different_mail_present?(&1, key) and not different_mail_notify?(&1, key) and
                not different_direct_home?(&1, key))
          )

        left ++ right

      {all_messages, []} ->
        all_messages
    end
  end

  defp turn_window_for(messages, _key, _reminder_seq), do: messages

  @md_link_or_url_re ~r/\[((?:\\.|[^\]\\])*)\]\((https?:\/\/(?:\\.|[^\s()\\]|\([^\s()]*\))+)\)|(https?:\/\/(?:[^\s<>\]\)\("'）】，。；、|]+|\([^\s<>\]\)\("'）】，。；、|]*\))+)/u

  @doc false
  def format_for_provider(text, provider)
      when is_binary(text) and provider in ~w(imessage line) do
    text
    |> tokenize_links()
    |> Enum.map_join(&render_segment(&1, :plain))
  end

  def format_for_provider(text, _provider) when is_binary(text), do: text
  def format_for_provider(_text, _provider), do: ""

  @doc false
  def format_and_bound(text, provider) when is_binary(text) do
    mode = if provider in ~w(imessage line), do: :plain, else: :rich
    segments = tokenize_links(text)
    rendered = Enum.map_join(segments, &render_segment(&1, mode))

    if String.length(rendered) <= @max_text_chars do
      rendered
    else
      bound_segments(segments, mode, @max_text_chars - 1)
    end
  end

  def format_and_bound(_text, _provider), do: ""

  @doc false
  def bound_text(text) when is_binary(text), do: format_and_bound(text, :rich)
  def bound_text(_text), do: ""

  defp tokenize_links(text) do
    matches = Regex.scan(@md_link_or_url_re, text, return: :index)

    {rev_segments, tail_pos} =
      Enum.reduce(matches, {[], 0}, fn
        [{start, len}, {l_start, l_len}, {u_start, u_len} | _], {acc, pos}
        when l_start >= 0 and u_start >= 0 ->
          acc = maybe_prepend_text(acc, text, pos, start)
          raw = binary_part(text, start, len)
          label = binary_part(text, l_start, l_len) |> unescape_md_label()
          url = binary_part(text, u_start, u_len)
          {[{:md_link, raw, label, url} | acc], start + len}

        [{start, len} | _], {acc, pos} ->
          acc = maybe_prepend_text(acc, text, pos, start)
          raw_url = binary_part(text, start, len)
          clean_url = Comma.ProactiveText.strip_trailing_url_punct(raw_url)
          acc = [{:bare_url, clean_url} | acc]

          acc =
            if byte_size(clean_url) < byte_size(raw_url) do
              tail =
                binary_part(
                  raw_url,
                  byte_size(clean_url),
                  byte_size(raw_url) - byte_size(clean_url)
                )

              [{:text, tail} | acc]
            else
              acc
            end

          {acc, start + len}
      end)

    rev_segments
    |> maybe_prepend_text(text, tail_pos, byte_size(text))
    |> Enum.reverse()
  end

  defp maybe_prepend_text(acc, text, from, to) when to > from do
    [{:text, binary_part(text, from, to - from)} | acc]
  end

  defp maybe_prepend_text(acc, _text, _from, _to), do: acc

  defp unescape_md_label(label) do
    Regex.replace(~r/\\([\\\[\]])/u, label, "\\1")
  end

  defp render_segment({:text, str}, _mode), do: str
  defp render_segment({:bare_url, url}, _mode), do: url
  defp render_segment({:md_link, raw, _label, _url}, :rich), do: raw

  defp render_segment({:md_link, _raw, label, url}, :plain) do
    clean_label = String.trim(label)

    if clean_label == "" or clean_label == url,
      do: url,
      else: "#{clean_label} (#{url})"
  end

  defp bound_segments(segments, mode, limit) do
    {rev_parts, _used} =
      Enum.reduce_while(segments, {[], 0}, fn segment, {acc, used} ->
        chunk = render_segment(segment, mode)
        len = String.length(chunk)

        cond do
          used + len <= limit ->
            {:cont, {[chunk | acc], used + len}}

          match?({:text, _}, segment) ->
            remaining = max(limit - used, 0)
            sliced = slice_plain_text(chunk, remaining)
            next_acc = if sliced == "", do: acc, else: [sliced | acc]
            {:halt, {next_acc, limit}}

          true ->
            {:halt, {acc, used}}
        end
      end)

    rev_parts
    |> Enum.reverse()
    |> IO.iodata_to_binary()
    |> String.trim_trailing()
    |> Kernel.<>("…")
  end

  defp slice_plain_text(_text, remaining) when remaining <= 0, do: ""

  defp slice_plain_text(text, remaining) do
    prefix = String.slice(text, 0, remaining)

    case Regex.run(~r/^(.*)\s+\S*\z/su, prefix) do
      [_, before_last] when byte_size(before_last) > 0 ->
        if String.length(prefix) - String.length(before_last) <= 64,
          do: before_last,
          else: prefix

      _ ->
        prefix
    end
  end

  defp send_target(workspace_id, home_id, reminder_seq, router_agent_id, target, text, dispatch) do
    provider = target["provider"]
    api = String.replace_prefix(target["tool"], "im_api.", "")
    connect_id = target["connect_id"]

    case claim_delivery(workspace_id, home_id, reminder_seq, connect_id) do
      :duplicate ->
        Logger.info("proactive_unread_fallback provider=#{provider} outcome=duplicate_skipped")
        :ok

      {:claimed, claim_token} ->
        params =
          %{"text" => text}
          |> then(fn map ->
            case target["chat_id"] do
              chat when is_binary(chat) and chat != "" -> Map.put(map, "chat_id", chat)
              _ -> map
            end
          end)

        args = %{
          "connect_id" => connect_id,
          "params" => params,
          "tool_call_id" => "proactive-unread-fallback:#{provider}:#{home_id}:#{reminder_seq}"
        }

        {outcome, log_meta} =
          try do
            case dispatch.(router_agent_id, provider, api, args) do
              {:ok, result} ->
                {"sent", sent_log_metadata(connect_id, result)}

              {:error, reason} ->
                if definite_not_sent_error?(reason) do
                  release_delivery_claim(
                    workspace_id,
                    home_id,
                    reminder_seq,
                    connect_id,
                    claim_token
                  )
                end

                {Enum.join(["error" | SalixIM.Provider.failure_log_fields(reason)], " "),
                 [connect_id: connect_id]}

              _ ->
                {"error", [connect_id: connect_id]}
            end
          rescue
            _ ->
              {"exception", [connect_id: connect_id]}
          catch
            _, _ ->
              {"exception", [connect_id: connect_id]}
          end

        if outcome == "exception" do
          Logger.warning(
            "proactive_unread_fallback provider=#{provider} outcome=exception",
            log_meta
          )
        else
          Logger.info(
            "proactive_unread_fallback provider=#{provider} outcome=#{outcome}",
            log_meta
          )
        end

        :ok
    end
  end

  defp sent_log_metadata(connect_id, result) when is_map(result) do
    [
      connect_id: connect_id,
      message_id: bounded_log_field(result["message_id"] || result["id"], 128),
      space_id: bounded_log_field(space_id_from(result), 128),
      message_status: bounded_log_field(result["status"], 64)
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end

  defp sent_log_metadata(connect_id, _result), do: [connect_id: connect_id]

  defp bounded_log_field(value, max_len) when is_binary(value) and is_integer(max_len) do
    case String.trim(value) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, max_len)
    end
  end

  defp bounded_log_field(_value, _max_len), do: nil

  defp space_id_from(%{"space" => %{"id" => id}}) when is_binary(id), do: id
  defp space_id_from(%{"spaceId" => id}) when is_binary(id), do: id
  defp space_id_from(_map), do: nil

  defp definite_not_sent_error?(%{"delivery_status" => "not_sent"}), do: true
  defp definite_not_sent_error?(_reason), do: false

  defp claim_delivery(workspace_id, home_id, reminder_seq, connect_id) do
    case dedup_redis() do
      nil ->
        {:claimed, nil}

      conn ->
        token = Base.url_encode64(SystemsRuntime.Proc.random_bytes(16), padding: false)

        case Redix.command(
               conn,
               [
                 "SET",
                 dedup_key(workspace_id, home_id, reminder_seq, connect_id),
                 token,
                 "NX",
                 "EX",
                 Integer.to_string(@dedup_ttl_s)
               ],
               timeout: 1_500
             ) do
          {:ok, "OK"} -> {:claimed, token}
          {:ok, nil} -> :duplicate
          _ -> {:claimed, nil}
        end
    end
  rescue
    _ -> {:claimed, nil}
  catch
    _, _ -> {:claimed, nil}
  end

  defp release_delivery_claim(_workspace_id, _home_id, _reminder_seq, _connect_id, nil), do: :ok

  defp release_delivery_claim(workspace_id, home_id, reminder_seq, connect_id, token)
       when is_binary(token) and token != "" do
    case dedup_redis() do
      nil ->
        :ok

      conn ->
        _ =
          Redix.command(
            conn,
            [
              "EVAL",
              @release_claim_script,
              "1",
              dedup_key(workspace_id, home_id, reminder_seq, connect_id),
              token
            ],
            timeout: 1_500
          )

        :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp release_delivery_claim(_workspace_id, _home_id, _reminder_seq, _connect_id, _token),
    do: :ok

  defp dedup_redis do
    case SystemsRuntime.get_env(:comma_web, :unread_fallback_dedup_redis, @dedup_redis) do
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid, else: nil
      name when is_atom(name) -> if Process.whereis(name), do: name, else: nil
      _ -> nil
    end
  end

  defp dedup_key(workspace_id, home_id, reminder_seq, connect_id) do
    "comma:unread_fallback:sent:#{workspace_id}:#{home_id}:#{reminder_seq}:#{connect_id}"
  end

  defp default_dispatch(router_agent_id, provider, api, args) do
    SalixIM.Provider.call_api(router_agent_id, provider, api, args)
  end
end
