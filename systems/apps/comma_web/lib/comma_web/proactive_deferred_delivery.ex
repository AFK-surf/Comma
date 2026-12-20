defmodule CommaWeb.ProactiveDeferredDelivery do
  @moduledoc """
  Zero-LLM Oban worker for morning delivery of proactive notices deferred across
  local night quiet hours (`22:00–09:00` local).

  Handles two deferred payloads without schema migrations:
  - `"close_advice"`: delivers a deterministic closure note straight to Home at
    `09:00` local (with a `no_wake` Router context note) after `ProactiveCheck`
    already closed the underlying `MailInteraction` entry atomically overnight.
  - `"implicit_watch"`: replays a deferred implicit `ProactiveWatch` handoff
    once quiet hours end, skipping cleanly if the matter was already handled or
    automatic messages were turned off.
  """

  use Oban.Worker, queue: :comma_external, max_attempts: 5

  alias CommaWeb.{HomeMail, Proactive, ProactiveCheck}
  alias SalixIM.{ConversationServer, Conversations, MailInteraction, RouterConversationInput}

  @spec enqueue_close_advice(map(), integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_close_advice(payload, deliver_at_ms)
      when is_map(payload) and is_integer(deliver_at_ms) do
    args =
      payload
      |> Map.take(~w(
        workspace_id
        group_id
        home_id
        owner_id
        router_agent_id
        key
        obs
        subject
        url
        closure_text
        prior_advice
        resolution
      ))
      |> Map.put("kind", "close_advice")

    args
    |> new(
      scheduled_at: DateTime.from_unix!(deliver_at_ms, :millisecond),
      unique: [
        period: :infinity,
        fields: [:worker, :args],
        keys: [:kind, :group_id, :key, :obs],
        states: [:available, :scheduled, :executing, :retryable, :completed]
      ]
    )
    |> then(&Oban.insert(Comma.Oban, &1))
  end

  @spec enqueue_implicit_watch(map(), integer()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_implicit_watch(payload, deliver_at_ms)
      when is_map(payload) and is_integer(deliver_at_ms) do
    args =
      payload
      |> Map.take(~w(workspace_id group_id home_id owner_id router_agent_id command))
      |> Map.put("kind", "implicit_watch")

    args
    |> new(
      scheduled_at: DateTime.from_unix!(deliver_at_ms, :millisecond),
      unique: [
        period: :infinity,
        fields: [:worker, :args],
        keys: [:kind, :group_id, :command],
        states: [:available, :scheduled, :executing, :retryable, :completed]
      ]
    )
    |> then(&Oban.insert(Comma.Oban, &1))
  end

  @impl Oban.Worker
  def timeout(_job), do: 30_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"kind" => "close_advice"} = args}) do
    deliver_close_advice(args)
  end

  def perform(%Oban.Job{args: %{"kind" => "implicit_watch"} = args}) do
    deliver_implicit_watch(args)
  end

  def perform(_job), do: :ok

  @doc false
  def deliver_close_advice(
        %{
          "workspace_id" => workspace_id,
          "group_id" => group_id,
          "home_id" => home_id,
          "owner_id" => owner_id,
          "router_agent_id" => router_agent_id,
          "key" => key,
          "obs" => obs
        } = args
      ) do
    now_ms = SystemsClock.system_time(:millisecond)

    case ProactiveCheck.owner_quiet_hours_until_ms(
           workspace_id,
           owner_id,
           %{},
           "ordinary",
           now_ms
         ) do
      quiet_until_ms when is_integer(quiet_until_ms) ->
        {:snooze, max(div(quiet_until_ms - now_ms, 1000) + 2, 60)}

      nil ->
        with {:ok, true} <- Proactive.automatic?(group_id, owner_id) do
          locale = Comma.Accounts.locale(owner_id)
          text = closure_message_text(args, locale)
          client_request_id = "close-advice-morning:" <> obs

          with {:ok, _msg} <-
                 ConversationServer.append_group_conversation_agent_message(
                   group_id,
                   home_id,
                   router_agent_id,
                   %{
                     "content" => [%{"type" => "text", "text" => text}],
                     "client_request_id" => client_request_id,
                     "metadata" => %{
                       "message_type" => "proactive_close_advice",
                       "proactive_key" => key,
                       "source_url" => args["url"]
                     }
                   }
                 ),
               {:ok, _} <-
                 RouterConversationInput.append_provider_input(
                   group_id,
                   "close-advice-morning-ctx:" <> obs,
                   %{
                     content:
                       "Comma posted a morning closure update in Home for previously advised matter " <>
                         "\"#{args["subject"] || ""}\" (key #{key}): #{text}. " <>
                         "The matter is already marked handled.",
                     name: "Comma",
                     role: "user",
                     no_wake: true
                   },
                   %{"provider" => "comma", "event_type" => "proactive_close_advice"}
                 ) do
            :ok
          end
        else
          _ -> :ok
        end
    end
  end

  def deliver_close_advice(_args), do: :ok

  @doc false
  def deliver_implicit_watch(%{
        "workspace_id" => workspace_id,
        "group_id" => group_id,
        "home_id" => home_id,
        "owner_id" => owner_id,
        "router_agent_id" => router_agent_id,
        "command" => %{"key" => key, "request_id" => request} = command
      }) do
    now_ms = SystemsClock.system_time(:millisecond)

    case ProactiveCheck.owner_quiet_hours_until_ms(
           workspace_id,
           owner_id,
           %{},
           "ordinary",
           now_ms
         ) do
      quiet_until_ms when is_integer(quiet_until_ms) ->
        {:snooze, max(div(quiet_until_ms - now_ms, 1000) + 2, 60)}

      nil ->
        with {:ok, true} <- Proactive.automatic?(group_id, owner_id),
             {:ok, conversation} <- Conversations.get_group_conversation_record(group_id, home_id) do
          current = MailInteraction.entries(conversation)[key]

          already_done? =
            is_map(current) and
              (current["state"] in ~w(handled quiet) or
                 (is_nil(current["pending"]) and
                    request in [current["request_id"] | current["loop_requests"] || []]))

          if already_done? do
            :ok
          else
            ctx = %{group_id: group_id, agent_id: router_agent_id}

            fresh_cmd =
              Map.put(command, "generation", if(is_map(current), do: current["generation"]))

            with {:ok, prepared} <- HomeMail.retire_completed_task(fresh_cmd, ctx, home_id) do
              case ConversationServer.mail_interaction(
                     group_id,
                     home_id,
                     owner_id,
                     router_agent_id,
                     prepared
                   ) do
                {:ok, _} ->
                  :ok

                {:error, reason}
                when reason in [
                       :mail_source_handled,
                       :mail_source_changed,
                       :proactive_disabled
                     ] ->
                  :ok

                error ->
                  error
              end
            end
          end
        else
          _ -> :ok
        end
    end
  end

  def deliver_implicit_watch(_args), do: :ok

  @doc false
  def closure_message_text(args, locale) do
    subject = sanitize_closure_text(args["subject"] || "", 80)
    summary = sanitize_closure_text(args["closure_text"] || "", 240)
    url = args["url"]

    inlined? = subject != "" and is_binary(url) and String.starts_with?(url, "https://")

    linked_subject =
      cond do
        inlined? ->
          Proactive.link(subject, url)

        subject != "" ->
          subject

        true ->
          ""
      end

    body =
      case locale do
        "zh-CN" ->
          cond do
            linked_subject != "" and summary != "" ->
              "之前提醒过的 #{linked_subject} 已经解决或关闭（#{summary}），无需再处理。"

            linked_subject != "" ->
              "之前提醒过的 #{linked_subject} 已经解决或关闭，无需再处理。"

            summary != "" ->
              "之前提醒过的事项已解决（#{summary}），无需再处理。"

            true ->
              "之前提醒过的事项已经解决，无需再处理。"
          end

        _ ->
          cond do
            linked_subject != "" and summary != "" ->
              "Update on #{linked_subject}: this is now resolved (#{summary}), so no action is needed."

            linked_subject != "" ->
              "Update on #{linked_subject}: this is now resolved, so no action is needed."

            summary != "" ->
              "Update: the previously flagged matter is now resolved (#{summary}), so no action is needed."

            true ->
              "Update: the previously flagged matter is now resolved, so no action is needed."
          end
      end

    if inlined?, do: body, else: Proactive.message(body, subject, url)
  end

  defp sanitize_closure_text(text, max_graphemes) when is_binary(text) do
    cleaned =
      text
      |> String.replace(~r/<https?:\/\/[^>|]+\|([^>]+)>/u, "\\1")
      |> String.replace(~r/<https?:\/\/[^>]+>/u, "")
      |> String.replace(~r/<#[A-Z0-9]+\|([^>]+)>/u, "#\\1")
      |> String.replace(~r/<@[UW][A-Z0-9]+\|([^>]+)>/u, "@\\1")
      |> String.replace(~r/<@[UW][A-Z0-9]+>/u, "")
      |> String.replace(~r/[\p{Co}\p{Cc}]+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if String.length(cleaned) > max_graphemes do
      String.slice(cleaned, 0, max_graphemes - 1) <> "…"
    else
      cleaned
    end
  end

  defp sanitize_closure_text(_other, _max_graphemes), do: ""
end
