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

  @doc "The fallback delay in seconds."
  def delay_seconds, do: @delay_seconds

  @doc "Whether a committed `MailInteraction` entry qualifies for unread personal IM fallback."
  def eligible?(%{} = entry) do
    entry["automatic"] == true and
      entry["account_id"] not in ~w(station_task task) and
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
         true <- present?(owner_id, opts),
         [_ | _] <- ready_targets(workspace, owner_id) do
      presented_seq = presented_seq(group_id, home_id, key, generation)
      tail_seq = current_tail_seq(group_id, home_id)
      after_seq = presented_seq || tail_seq

      # Establish the workspace's Router read baseline before the Router emits
      # its visible Home reply so desktop-only workspaces do not initialize
      # `read_seq` past the reminder on a later badge poll. Skip initializing an
      # empty baseline if the Router already posted its reply before `notify`.
      if is_integer(RouterNotifications.read_seq(workspace_id)) or
           not visible_reply_already_posted?(
             group_id,
             home_id,
             presented_seq,
             workspace["router_agent_id"],
             key
           ) do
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
        "notify_request_id" => request_id,
        "after_seq" => after_seq
      }

      job =
        new(job_args,
          schedule_in: delay,
          unique: [
            period: @unique_period_seconds,
            fields: [:worker, :args],
            keys: [:workspace_id, :key, :generation, :notify_request_id],
            states: [:available, :scheduled, :executing, :retryable, :completed]
          ]
        )

      case Oban.insert(Comma.Oban, job) do
        {:ok, inserted} -> {:ok, inserted}
        {:error, _reason} -> :skipped
      end
    else
      _ -> :skipped
    end
  rescue
    e ->
      Logger.warning(
        "proactive_unread_fallback maybe_enqueue failed key=#{inspect(key)} reason=#{Exception.message(e)}"
      )

      :skipped
  catch
    kind, reason ->
      Logger.warning(
        "proactive_unread_fallback maybe_enqueue caught key=#{inspect(key)} kind=#{inspect(kind)} reason=#{inspect(reason, limit: 3)}"
      )

      :skipped
  end

  def maybe_enqueue(_workspace, _owner_id, _home_id, _key, _entry, _request_id, _opts),
    do: :skipped

  @impl Oban.Worker
  def timeout(_job), do: 30_000

  @impl Oban.Worker
  def backoff(_job), do: 30

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    deliver(args)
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
        },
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
         {:ok, messages} <- list_messages_after(group_id, home_id, after_seq),
         {:ok, reminder_seq, text} <-
           find_reminder_message(messages, workspace["router_agent_id"], key),
         false <- owner_engaged_after?(messages, reminder_seq),
         false <- read_past?(workspace_id, reminder_seq),
         targets when targets != [] <-
           ready_targets(workspace, owner_id)
           |> Enum.reject(
             &already_sent_to_connect?(messages, &1["connect_id"], key, reminder_seq)
           ) do
      now_ms = SystemsClock.system_time(:millisecond)

      case ProactiveCheck.owner_quiet_hours_until_ms(
             workspace_id,
             owner_id,
             entry,
             entry["pool"] || "ordinary",
             now_ms
           ) do
        quiet_until_ms when is_integer(quiet_until_ms) ->
          {:snooze, max(div(quiet_until_ms - now_ms, 1000) + 2, 60)}

        nil ->
          dispatch = Keyword.get(opts, :dispatch, &default_dispatch/4)
          bounded_text = bound_text(text)

          Enum.each(targets, fn target ->
            send_target(
              workspace_id,
              home_id,
              reminder_seq,
              workspace["router_agent_id"],
              target,
              bounded_text,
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

  defp presented_seq(group_id, home_id, key, generation) do
    with {:ok, conversation} <- Conversations.get_group_conversation_record(group_id, home_id),
         %{"generation" => ^generation, "presented_seq" => seq}
         when is_integer(seq) and seq > 0 <- MailInteraction.entries(conversation)[key] do
      seq
    else
      _ -> nil
    end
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
    opts =
      if after_seq > 0, do: [after: after_seq, limit: @page_limit], else: [limit: @page_limit]

    case Conversations.list_group_conversation_message_page(group_id, home_id, opts) do
      {:ok, %{"messages" => messages}} when is_list(messages) ->
        {:ok, Enum.filter(messages, &(is_integer(&1["seq"]) and &1["seq"] > after_seq))}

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
  def find_reminder_message(messages, router_agent_id, key) when is_binary(router_agent_id) do
    case Enum.split_while(messages, &(not own_mail_notify?(&1, key))) do
      {before_notify, [_own_notify | after_notify]} ->
        case find_reply_after_notify(after_notify, router_agent_id, key) do
          {:ok, _seq, _text} = found -> found
          :not_found -> find_reply_before_notify(before_notify, router_agent_id, key)
        end

      {all_messages, []} ->
        all_messages
        |> slice_after_own_present(key)
        |> find_reply_after_notify(router_agent_id, key)
    end
  end

  def find_reminder_message(_messages, _router_agent_id, _key), do: :not_found

  defp find_reply_after_notify(messages, router_agent_id, key) do
    Enum.reduce_while(messages, :not_found, fn msg, :not_found ->
      cond do
        different_mail_present?(msg, key) or owner_message?(msg) ->
          {:halt, :not_found}

        visible_router_reply?(msg, router_agent_id) ->
          case extract_text(msg["content"]) do
            text when is_binary(text) and text != "" -> {:halt, {:ok, msg["seq"], text}}
            _ -> {:cont, :not_found}
          end

        true ->
          {:cont, :not_found}
      end
    end)
  end

  # Out-of-order reply before `mail.notify(key)` can only be attributed when no
  # other matter's `mail.present`/`mail.notify` or human turn landed between
  # `mail.present(key)` and `mail.notify(key)`; scan backward for the reply
  # closest to `notify(key)`.
  defp find_reply_before_notify(messages, router_agent_id, key) do
    scoped = slice_after_own_present(messages, key)

    if Enum.any?(
         scoped,
         &(different_mail_present?(&1, key) or different_mail_notify?(&1, key) or
             owner_message?(&1))
       ) do
      :not_found
    else
      scoped
      |> Enum.reverse()
      |> Enum.reduce_while(:not_found, fn msg, :not_found ->
        if visible_router_reply?(msg, router_agent_id) do
          case extract_text(msg["content"]) do
            text when is_binary(text) and text != "" -> {:halt, {:ok, msg["seq"], text}}
            _ -> {:cont, :not_found}
          end
        else
          {:cont, :not_found}
        end
      end)
    end
  end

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

  defp visible_router_reply?(msg, router_agent_id) do
    is_integer(msg["seq"]) and msg["seq"] > 0 and
      msg["actor_type"] == "agent" and
      msg["agent_id"] == router_agent_id and
      msg["visibility"] not in ["hidden", "private"] and
      not is_map(msg["agent_input"])
  end

  defp extract_text(text) when is_binary(text), do: String.trim(text)

  defp extract_text(blocks) when is_list(blocks) do
    blocks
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
  end

  defp extract_text(_content), do: ""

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
            &(not own_mail_notify?(&1, key) and not different_mail_present?(&1, key))
          )

        right =
          Enum.take_while(
            after_rem,
            &(not different_mail_present?(&1, key) and not different_mail_notify?(&1, key))
          )

        left ++ right

      {all_messages, []} ->
        all_messages
    end
  end

  defp turn_window_for(messages, _key, _reminder_seq), do: messages

  defp bound_text(text) do
    if String.length(text) <= @max_text_chars do
      text
    else
      text
      |> String.slice(0, @max_text_chars - 1)
      |> String.trim_trailing()
      |> Kernel.<>("…")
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

      :claimed ->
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

        outcome =
          try do
            case dispatch.(router_agent_id, provider, api, args) do
              {:ok, _} ->
                "sent"

              _ ->
                release_delivery_claim(workspace_id, home_id, reminder_seq, connect_id)
                "error"
            end
          rescue
            _ ->
              release_delivery_claim(workspace_id, home_id, reminder_seq, connect_id)
              "exception"
          catch
            _, _ ->
              release_delivery_claim(workspace_id, home_id, reminder_seq, connect_id)
              "exception"
          end

        if outcome == "exception" do
          Logger.warning("proactive_unread_fallback provider=#{provider} outcome=exception")
        else
          Logger.info("proactive_unread_fallback provider=#{provider} outcome=#{outcome}")
        end

        :ok
    end
  end

  defp claim_delivery(workspace_id, home_id, reminder_seq, connect_id) do
    case dedup_redis() do
      nil ->
        :claimed

      conn ->
        case Redix.command(
               conn,
               [
                 "SET",
                 dedup_key(workspace_id, home_id, reminder_seq, connect_id),
                 "1",
                 "NX",
                 "EX",
                 Integer.to_string(@dedup_ttl_s)
               ],
               timeout: 1_500
             ) do
          {:ok, "OK"} -> :claimed
          {:ok, nil} -> :duplicate
          _ -> :claimed
        end
    end
  rescue
    _ -> :claimed
  catch
    _, _ -> :claimed
  end

  defp release_delivery_claim(workspace_id, home_id, reminder_seq, connect_id) do
    case dedup_redis() do
      nil ->
        :ok

      conn ->
        _ =
          Redix.command(
            conn,
            ["DEL", dedup_key(workspace_id, home_id, reminder_seq, connect_id)],
            timeout: 1_500
          )

        :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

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
