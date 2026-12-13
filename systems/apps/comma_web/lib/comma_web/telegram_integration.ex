defmodule CommaWeb.TelegramIntegration do
  @moduledoc """
  Comma product orchestration for one Telegram private chat per Workspace.
  Modeled in tla/salix/CommaTelegramBinding.tla: retire, prepare disabled,
  commit binding, activate; no atomic cross-store rollback is claimed.
  """

  require Logger

  alias Comma.{IMGuest, TelegramLinks, Workspaces}

  alias CommaWeb.{
    IMOnboarding,
    IMGuestIntegration,
    TelegramBot,
    TelegramCommands,
    TelegramOIDC,
    TelegramTaskCards
  }

  alias SalixIM.{ProviderConnects, ProviderHTTP}

  @tasks_shown 8
  @tasks_pages 3

  def state(user, session, workspace_id) do
    with {:ok, workspace, link} <- TelegramLinks.get(user, session, workspace_id) do
      configured? = TelegramBot.configured?()

      {:ok,
       %{
         "bot_url" => if(configured?, do: TelegramBot.bot_url()),
         "bot_username" => if(configured?, do: TelegramBot.bot_username()),
         "configured" => configured?,
         "link" => TelegramLinks.public_link(link),
         "connection_active" => connection_active?(workspace, link),
         "official_login_available" => TelegramOIDC.configured?(),
         "pending_claim" => nil,
         "workspace_id" => workspace["id"],
         "workspace_name" => workspace["name"]
       }}
    end
  end

  defp connection_active?(_workspace, nil), do: false

  defp connection_active?(workspace, link) do
    case ProviderConnects.get_active_connect_by_id(
           workspace["default_group_id"],
           link.connect_id,
           "telegram"
         ) do
      {:ok, connect} ->
        managed_connect_matches?(connect, workspace, %{"id" => link.telegram_user_id})

      _ ->
        false
    end
  end

  def start_connect(user, session, workspace_id, environment \\ nil, opts \\ []) do
    with {:ok, attempt} <- TelegramOIDC.start(user, session, workspace_id, environment) do
      Comma.Analytics.capture(
        user["id"],
        "comma_integration_connect_started",
        "#{attempt["workspace_id"]}:telegram:#{attempt["attempt_id"]}",
        %{
          "workspace_id" => attempt["workspace_id"],
          "integration" => "telegram",
          "initiator_kind" => Keyword.get(opts, :initiator_kind, "human")
        }
      )

      {:ok, attempt}
    end
  end

  def disconnect(user, session, workspace_id) do
    TelegramLinks.with_lifecycle_lock(fn ->
      with {:ok, workspace, link} <- TelegramLinks.get(user, session, workspace_id),
           :ok <- retire_link(link, workspace),
           {:ok, _workspace, removed?} <- TelegramLinks.delete(user, session, workspace_id) do
        capture_disconnected(user["id"], workspace["id"], link, removed?)
        {:ok, %{"disconnected" => removed?}}
      end
    end)
  end

  def complete_connect(code, state) do
    # A kept-alive connection serves later requests from this process.
    metadata = Logger.metadata()

    try do
      run_connect(code, state)
    after
      Logger.reset_metadata(metadata)
    end
  end

  defp run_connect(code, state) do
    with _ = Logger.metadata(connect_step: "bot"),
         :ok <- require_bot(),
         _ = Logger.metadata(connect_step: "oidc"),
         {:ok, result} <- TelegramOIDC.complete(code, state),
         _ = Logger.metadata(connect_step: "verify"),
         {:ok, _} <- TelegramBot.verify_private_chat_access(result.identity["id"]),
         _ = Logger.metadata(connect_step: "link"),
         {:ok, link} <-
           link_identity(result.user, result.workspace, result.identity, result.attempt) do
      IMGuestIntegration.maybe_convert_displaced_guest(
        "telegram",
        result.identity["id"],
        result.user
      )

      _ =
        TelegramBot.send_message(
          result.identity["id"],
          "Telegram is now connected to Comma workspace “#{result.workspace["name"]}”."
        )

      _ = send_onboarding_card(result.user, result.workspace, result.identity)

      # A Router that started this attempt from the chat is waiting for it.
      CommaWeb.ChannelLinkTools.linked(result.workspace, "telegram", %{
        "telegram_username" => result.identity["username"]
      })

      Comma.Analytics.capture(
        result.user["id"],
        "comma_integration_connected",
        "#{result.workspace["id"]}:telegram:#{link.connect_id}",
        %{
          "workspace_id" => result.workspace["id"],
          "integration" => "telegram",
          "initiator_kind" => "human"
        }
      )

      {:ok, Map.put(TelegramLinks.public_link(link), "workspace_id", result.workspace["id"])}
    else
      {:error, reason} = error ->
        Logger.warning("Telegram connect failed",
          event: "telegram_connect_failed",
          reason_class: connect_failure_class(reason)
        )

        error
    end
  end

  # Bounded classes only: a provider's reason can carry response bytes.
  defp connect_failure_class(reason) when is_atom(reason), do: reason

  defp connect_failure_class({:telegram_http_error, status}) when is_integer(status),
    do: "telegram_http_error_#{status}"

  defp connect_failure_class(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: elem(reason, 0)

  defp connect_failure_class(reason) when is_struct(reason), do: reason.__struct__
  defp connect_failure_class(_reason), do: :other

  def handle_webhook(update) when is_map(update) do
    with :ok <- require_bot(),
         {:ok, message, identity} <- private_user_message(update) do
      if Map.has_key?(update, "callback_query"),
        do: handle_callback(update, identity),
        else: handle_message(update, message, identity)
    else
      {:error, :ignored} -> :ok
      {:error, _reason} = error -> error
    end
  end

  def handle_webhook(_update), do: {:error, :invalid_telegram_update}

  defp handle_message(update, %{"text" => text} = message, identity) when is_binary(text) do
    case TelegramCommands.parse(text, TelegramBot.bot_username()) do
      {:command, "link", _args} ->
        send_link_guidance(identity)

      {:command, "start", args} ->
        send_start_guidance(identity, args)

      {:command, "help", _args} ->
        best_effort_message(identity["id"], TelegramCommands.help(identity["language_code"]))

      {:command, "status", ""} ->
        send_status(identity)

      {:command, "devices", ""} ->
        send_devices(identity, "list", nil)

      {:command, "tasks", ""} ->
        send_tasks(identity)

      {:command, "disconnect", ""} ->
        disconnect_from_telegram(identity)

      {:command, _command, _args} ->
        reply(identity, :unknown)

      :other_bot ->
        :ok

      :message ->
        card_reply(update, message, text, identity)
    end
  end

  defp handle_message(update, _message, identity), do: deliver_or_onboard(update, identity)

  defp handle_callback(%{"callback_query" => %{"data" => "cd:" <> action} = callback}, identity) do
    # The webhook authenticated the bot and private chat. Re-resolve the current
    # Comma binding on every click; navigation tokens never grant authority.
    _ = TelegramBot.answer_device_callback(callback["id"], "")
    send_devices(identity, action, get_in(callback, ["message", "message_id"]))
  end

  defp handle_callback(%{"callback_query" => %{"data" => "tr:" <> data} = callback}, identity) do
    # Task card ids only locate a card; the current binding is re-resolved on
    # every click and the Task operation applies the app's authorization.
    _ = TelegramBot.answer_device_callback(callback["id"], "")

    with_bound_sender(identity, fn binding ->
      CommaWeb.TelegramTaskCards.act(
        binding,
        identity,
        data,
        get_in(callback, ["message", "message_id"])
      )
    end)
  end

  defp handle_callback(%{"callback_query" => %{"data" => "ob:" <> task_id} = callback}, identity) do
    _ = TelegramBot.answer_device_callback(callback["id"], "")

    with_bound_sender(identity, fn binding ->
      handle_onboarding_task_tap(binding, identity, callback, task_id)
    end)
  end

  defp handle_callback(update, identity), do: deliver_or_onboard(update, identity)

  defp with_bound_sender(identity, fun) do
    case TelegramLinks.resolve_sender(identity["id"]) do
      {:ok, %{link: link, workspace: workspace} = binding} ->
        with {:ok, connect} <-
               ProviderConnects.get_active_connect_by_id(
                 workspace["default_group_id"],
                 link.connect_id,
                 "telegram"
               ),
             true <- managed_connect_matches?(connect, workspace, identity) do
          fun.(binding)
        else
          _ -> {:error, :telegram_link_inconsistent}
        end

      {:error, :telegram_not_linked} ->
        reply(identity, :not_linked)
    end
  end

  # A reply to a Task card's change prompt goes to that Task, never the Router.
  defp card_reply(
         update,
         %{"reply_to_message" => %{"message_id" => reply_to}} = message,
         text,
         identity
       )
       when is_integer(reply_to) do
    result =
      with_bound_sender(identity, fn binding ->
        CommaWeb.TelegramTaskCards.reply(binding, identity, reply_to, text, message["message_id"])
      end)

    if result == :not_prompt, do: deliver_or_onboard(update, identity), else: result
  end

  defp card_reply(update, _message, _text, identity), do: deliver_or_onboard(update, identity)

  defp send_devices(identity, action, message_id) do
    case TelegramLinks.resolve_sender(identity["id"]) do
      {:ok, %{user: %{"kind" => "guest"}}} ->
        send_guest_feature_gate(identity, "Devices")

      {:ok, %{user: user, workspace: workspace, link: link}} ->
        with {:ok, connect} <-
               ProviderConnects.get_active_connect_by_id(
                 workspace["default_group_id"],
                 link.connect_id,
                 "telegram"
               ),
             true <- managed_connect_matches?(connect, workspace, identity),
             {:ok, result} <- Comma.ChatDevices.browse(user, workspace, link.connect_id, action) do
          view = CommaWeb.ChatDeviceView.render(result, workspace, identity["language_code"])

          buttons =
            Enum.map(view.choices, fn {label, value} ->
              %{"text" => label, "callback_data" => "cd:" <> value}
            end)

          delivery =
            if is_integer(message_id),
              do: TelegramBot.edit_device_view(identity["id"], message_id, view.text, buttons),
              else: TelegramBot.send_task_links(identity["id"], view.text, buttons)

          case delivery do
            {:ok, _} -> :ok
            {:error, _} -> {:error, :telegram_delivery_unavailable}
          end
        else
          _ ->
            best_effort_message(
              identity["id"],
              if(identity["language_code"] == "zh",
                do: "设备列表已过期或暂不可用。请发送 /devices 重新查询。",
                else: "Device view expired or unavailable. Send /devices to read it again."
              )
            )
        end

      {:error, :telegram_not_linked} ->
        reply(identity, :not_linked)
    end
  end

  defp send_start_guidance(identity, args) do
    args = String.trim(args || "")

    entry_result =
      if String.starts_with?(args, IMGuest.entry_prefix()) do
        IMGuest.claim_telegram_entry_token(args, identity["id"])
      else
        :none
      end

    case TelegramLinks.resolve_sender(identity["id"]) do
      {:ok, %{user: %{"kind" => "guest"}}} ->
        best_effort_message(
          identity["id"],
          IMGuestIntegration.guest_welcome_message("telegram", identity["language_code"])
        )

      {:ok, %{user: user, workspace: workspace}} ->
        case send_onboarding_card(user, workspace, identity, include_help_hint: true) do
          :ok ->
            :ok

          _ ->
            best_effort_message(
              identity["id"],
              TelegramCommands.bound_help(identity["language_code"], workspace["name"])
            )
        end

      {:error, :telegram_not_linked} ->
        cond do
          not IMGuest.enabled?("telegram") or already_converted_guest?(identity["id"]) ->
            best_effort_message(identity["id"], TelegramCommands.help(identity["language_code"]))

          entry_result == {:error, :im_guest_entry_token_invalid} and
              IMGuest.telegram_entry_token_required?() ->
            best_effort_message(
              identity["id"],
              IMGuestIntegration.telegram_entry_required_message(identity["language_code"])
            )

          IMGuest.telegram_entry_token_required?() and
              not IMGuest.telegram_entry_verified?(identity["id"]) ->
            best_effort_message(
              identity["id"],
              IMGuestIntegration.telegram_entry_required_message(identity["language_code"])
            )

          true ->
            best_effort_message(
              identity["id"],
              IMGuestIntegration.guest_welcome_message("telegram", identity["language_code"])
            )
        end
    end
  end

  defp send_onboarding_card(user, workspace, identity, opts \\ []) do
    case IMOnboarding.telegram_welcome(user, workspace, identity["language_code"], opts) do
      {:ok, text, buttons} when buttons != [] ->
        case TelegramBot.send_task_links(identity["id"], text, buttons) do
          {:ok, _} -> :ok
          _ -> :error
        end

      {:ok, text, _buttons} ->
        best_effort_message(identity["id"], text)

      _ ->
        :error
    end
  rescue
    error ->
      Logger.warning("telegram_onboarding_card_failed", reason: Exception.message(error))
      :error
  end

  defp handle_onboarding_task_tap(
         %{user: user, workspace: workspace, link: link},
         identity,
         callback,
         task_id
       ) do
    lang = IMOnboarding.resolve_lang(identity["language_code"], user)

    with {:ok, %{"tasks" => tasks}} <-
           Comma.OnboardingTasks.list_tasks(user, %{}, workspace["id"], locale: lang),
         %{} = task <- IMOnboarding.match_callback_task(tasks, task_id) do
      if IMOnboarding.needs_plugin?(task) do
        {text, buttons} =
          IMOnboarding.telegram_connect_prompt(task, identity["language_code"], user)

        _ = TelegramBot.send_task_links(identity["id"], text, buttons)
        :ok
      else
        prompt = task["prompt"] || task["title"] || ""
        synthetic_id = 1_000_000_000 + :erlang.phash2({callback["id"], task_id}, 1_000_000_000)
        chat_id = get_in(callback, ["message", "chat", "id"]) || identity["id"]
        from = callback["from"] || %{"id" => identity["id"]}

        synthetic_update = %{
          "update_id" => synthetic_id,
          "message" => %{
            "message_id" => synthetic_id,
            "chat" => %{"id" => chat_id, "type" => "private"},
            "from" => from,
            "text" => prompt,
            "date" => SystemsClock.system_time(:second)
          }
        }

        deliver_bound(synthetic_update, identity, workspace, link, [])
      end
    else
      _ ->
        best_effort_message(
          identity["id"],
          if(lang == "zh",
            do: "这条快捷任务已更新，发 /start 可刷新推荐任务，或者直接告诉我你想处理什么。",
            else:
              "That starter task is no longer current. Send /start to refresh suggestions, or just tell me what you'd like to do."
          )
        )
    end
  end

  defp send_link_guidance(identity) do
    case TelegramLinks.resolve_sender(identity["id"]) do
      {:ok, %{user: %{"kind" => "guest"}}} -> send_guest_link(identity)
      _other -> reply(identity, :link)
    end
  end

  defp send_guest_link(identity) do
    peer = IMGuest.get_peer("telegram", identity["id"])

    lang =
      IMGuestIntegration.resolve_language(nil, peer && peer.locale, identity["language_code"])

    case IMGuestIntegration.issue_claim_url("telegram", identity["id"]) do
      {:ok, url} ->
        best_effort_message(
          identity["id"],
          IMGuestIntegration.guest_link_message(url, lang)
        )

      {:error, _} ->
        reply(identity, :link)
    end
  end

  defp send_guest_feature_gate(identity, feature) do
    peer = IMGuest.get_peer("telegram", identity["id"])

    lang =
      IMGuestIntegration.resolve_language(nil, peer && peer.locale, identity["language_code"])

    case IMGuestIntegration.issue_claim_url("telegram", identity["id"]) do
      {:ok, url} ->
        best_effort_message(
          identity["id"],
          IMGuestIntegration.guest_requires_account_message(feature, url, lang)
        )

      {:error, _} ->
        reply(identity, :not_linked)
    end
  end

  defp already_converted_guest?(telegram_user_id) do
    match?(
      %{converted_user_id: user_id} when is_binary(user_id),
      IMGuest.get_peer("telegram", telegram_user_id)
    )
  end

  defp send_status(identity) do
    case TelegramLinks.resolve_sender(identity["id"]) do
      {:ok, %{user: %{"kind" => "guest"}, workspace: workspace}} ->
        with peer when not is_nil(peer) <- IMGuest.get_peer("telegram", identity["id"]),
             {:ok, url} <- IMGuestIntegration.issue_claim_url("telegram", identity["id"]) do
          lang = IMGuestIntegration.resolve_language(nil, peer.locale, identity["language_code"])

          remaining =
            case IMGuest.check_budget(peer, workspace) do
              {:ok, value} -> value
              {:error, :im_guest_credits_exhausted} -> 0
              _ -> 0
            end

          best_effort_message(
            identity["id"],
            IMGuestIntegration.guest_status_message("telegram", remaining, url, lang)
          )
        else
          _ -> reply(identity, :not_linked)
        end

      {:ok, %{workspace: workspace}} ->
        reply(identity, :status, workspace["name"])

      {:error, :telegram_not_linked} ->
        reply(identity, :not_linked)
    end
  end

  # One authorized, bounded canonical Task read per explicit command. No
  # background projection, Topic->Task guess, or second Task lifecycle owner.
  defp send_tasks(identity) do
    case TelegramLinks.resolve_sender(identity["id"]) do
      {:ok, %{user: %{"kind" => "guest"}}} ->
        send_guest_feature_gate(identity, "Tasks")

      {:ok, %{user: user, workspace: workspace}} ->
        with {:ok, dismissed} <- Comma.TaskPanelDismissals.list(user["id"]),
             {:ok, tasks} <- recent_tasks(user, workspace["default_group_id"], dismissed) do
          if tasks == [] do
            reply(identity, :no_tasks, workspace["name"])
          else
            # The list is message text; the keyboard carries one compact
            # button per numbered row, since only buttons open the Mini App.
            lines =
              tasks
              |> Enum.with_index(1)
              |> Enum.map(fn {task, index} ->
                "#{index}. #{TelegramTaskCards.status_icon(task["status"])} " <>
                  TelegramTaskCards.html(String.slice(task["title"] || "Task", 0, 120))
              end)

            numbers =
              tasks
              |> Enum.with_index(1)
              |> Enum.map(fn {task, index} ->
                %{
                  "text" => Integer.to_string(index),
                  "web_app" => %{
                    "url" => task_panel_url(workspace, conversation_id: task["id"])
                  }
                }
              end)
              |> Enum.chunk_every(4)

            all_tasks = %{
              "text" => if(identity["language_code"] == "zh", do: "全部任务", else: "All tasks"),
              "web_app" => %{"url" => task_panel_url(workspace)}
            }

            name = TelegramTaskCards.html(workspace["name"])

            text =
              "<b>" <>
                TelegramCommands.message(:tasks, identity["language_code"], name) <>
                "</b>\n" <>
                TelegramCommands.message(:tasks_hint, identity["language_code"]) <>
                "\n\n" <> Enum.join(lines, "\n")

            case TelegramBot.send_card(identity["id"], text, numbers ++ [[all_tasks]]) do
              {:ok, _} -> :ok
              {:error, _} -> {:error, :telegram_delivery_unavailable}
            end
          end
        end

      {:error, :telegram_not_linked} ->
        reply(identity, :not_linked)
    end
  end

  # A page leaves out its archived Tasks, and the list leaves out the settled
  # Tasks the User dismissed, so it reads on until it has @tasks_shown Tasks:
  # at most @tasks_pages pages.
  defp recent_tasks(user, group_id, dismissed, cursor \\ nil, kept \\ [], pages \\ @tasks_pages) do
    with {:ok, page} <-
           Comma.Conversations.list_page(user, %{}, group_id,
             limit: @tasks_shown,
             cursor: cursor
           ) do
      kept = kept ++ Enum.reject(page["data"], &dismissed?(&1, dismissed))

      if length(kept) < @tasks_shown and pages > 1 and page["has_more"] == true and
           is_binary(page["next_cursor"]) do
        recent_tasks(user, group_id, dismissed, page["next_cursor"], kept, pages - 1)
      else
        {:ok, Enum.take(kept, @tasks_shown)}
      end
    end
  end

  # The chat Task panel's rule: a settled Task stays hidden until its latest
  # run started after the dismissed one. A running Task always shows.
  defp dismissed?(task, dismissed) do
    task["status"] in ~w(ready_for_review escalated failed completed cancelled) and
      Enum.any?(dismissed, fn row ->
        row["task_id"] == task["id"] and row["revision"] >= (task["run_started_at"] || 0)
      end)
  end

  defp task_panel_url(workspace, opts \\ []) do
    query =
      [
        {"group_id", workspace["default_group_id"]},
        {"conversation_id", opts[:conversation_id]},
        {"workspace_id", workspace["id"]},
        {"source", "telegram"}
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> URI.encode_query()

    web_origin() <> "/task-panel.html?" <> query
  end

  defp web_origin,
    do: SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin) |> String.trim_trailing("/")

  defp disconnect_from_telegram(identity) do
    TelegramLinks.with_lifecycle_lock(fn ->
      case TelegramLinks.resolve_sender(identity["id"]) do
        {:ok, %{link: link, user: user, workspace: workspace}} ->
          with :ok <- retire_link(link, workspace),
               {:ok, _workspace, removed?} <- TelegramLinks.delete(user, %{}, workspace["id"]) do
            capture_disconnected(user["id"], workspace["id"], link, removed?)
            reply(identity, :disconnected)
          end

        {:error, :telegram_not_linked} ->
          reply(identity, :not_linked)
      end
    end)
  end

  defp capture_disconnected(user_id, workspace_id, %{connect_id: connect_id}, true) do
    Comma.Analytics.capture(
      user_id,
      "comma_integration_disconnected",
      "#{workspace_id}:telegram:#{connect_id}",
      %{
        "workspace_id" => workspace_id,
        "integration" => "telegram",
        "initiator_kind" => "human"
      }
    )
  end

  defp capture_disconnected(_user_id, _workspace_id, _link, _removed?), do: :ok

  defp deliver_or_onboard(update, identity) do
    case TelegramLinks.resolve_sender(identity["id"]) do
      {:ok, %{user: %{"kind" => "guest"}, link: link, workspace: workspace}} ->
        deliver_guest(update, identity, workspace, link)

      {:ok, %{link: link, workspace: workspace}} ->
        with :ok <- deliver_bound(update, identity, workspace, link, []) do
          source_id =
            "telegram:#{workspace["id"]}:#{update["update_id"] || get_in(update, ["message", "message_id"])}"

          Comma.Analytics.capture(
            link.owner_user_id,
            "comma_channel_message_received",
            source_id,
            %{
              "workspace_id" => workspace["id"],
              "integration" => "telegram",
              "initiator_kind" => "human"
            }
          )

          :ok
        end

      {:error, :telegram_not_linked} ->
        admit_or_guide_unbound(update, identity)
    end
  end

  defp deliver_bound(update, identity, workspace, link, inbound_opts) do
    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             workspace["default_group_id"],
             link.connect_id,
             "telegram"
           ),
         true <- managed_connect_matches?(connect, workspace, identity),
         {:ok, _status} <- ProviderHTTP.handle_telegram_update(connect, update, inbound_opts) do
      :ok
    else
      false -> {:error, :telegram_link_inconsistent}
      {:error, :ignored} -> :ok
      {:error, _reason} -> {:error, :telegram_delivery_unavailable}
    end
  end

  defp deliver_guest(update, identity, workspace, link) do
    peer_id = identity["id"]
    text = get_in(update, ["message", "text"]) || get_in(update, ["message", "caption"]) || ""
    explicit_lang = IMGuestIntegration.detect_language_from_text(text)

    case IMGuest.get_peer("telegram", peer_id) do
      nil ->
        reply(identity, :not_linked)

      peer ->
        lang =
          IMGuestIntegration.resolve_language(text, peer.locale, identity["language_code"])

        if not IMGuest.existing_guest_allowed?("telegram") do
          CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "paused")
          best_effort_message(peer_id, IMGuestIntegration.guest_unavailable_message(lang))
        else
          case IMGuest.check_budget(peer, workspace) do
            {:ok, _remaining} ->
              case IMGuest.check_inbound_guard("telegram", peer_id, text, locale: explicit_lang) do
                :ok ->
                  result =
                    case IMGuestIntegration.issue_claim_url("telegram", peer_id) do
                      {:ok, url} ->
                        deliver_bound(update, identity, workspace, link, guest_signup_url: url)

                      {:error, _} ->
                        deliver_bound(update, identity, workspace, link, [])
                    end

                  CommaProduct.Telemetry.emit_im_guest_inbound(
                    "telegram",
                    if(result == :ok, do: "delivered", else: "error")
                  )

                  result

                {:error, :im_guest_rate_limited} ->
                  CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "rate_limited")

                  best_effort_message(
                    peer_id,
                    IMGuestIntegration.guest_rate_limited_message(lang)
                  )

                {:error, :im_guest_message_too_long} ->
                  CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "too_long")

                  best_effort_message(
                    peer_id,
                    IMGuestIntegration.guest_message_too_long_message(lang)
                  )

                {:error, reason} ->
                  CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "error")
                  {:error, reason}
              end

            {:error, :im_guest_credits_exhausted} ->
              CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "credits_exhausted")
              notify_guest_exhausted(identity, lang)

            {:error, :im_guest_already_converted} ->
              CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "already_converted")
              reply(identity, :not_linked)

            {:error, reason} ->
              CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "error")
              {:error, reason}
          end
        end
    end
  end

  defp admit_or_guide_unbound(update, identity) do
    text = get_in(update, ["message", "text"]) || get_in(update, ["message", "caption"]) || ""
    lang = IMGuestIntegration.resolve_language(text, nil, identity["language_code"])

    if IMGuest.enabled?("telegram") do
      case ensure_telegram_guest_link(identity, lang) do
        {:ok, %{workspace: workspace, link: link}} ->
          deliver_guest(update, identity, workspace, link)

        {:error, :im_guest_entry_token_required} ->
          CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "entry_required")

          best_effort_message(
            identity["id"],
            IMGuestIntegration.telegram_entry_required_message(lang)
          )

        {:error, reason}
        when reason in [
               :im_guest_daily_limit,
               :im_guest_hourly_limit,
               :im_guest_daily_budget_exceeded
             ] ->
          best_effort_message(identity["id"], IMGuestIntegration.guest_unavailable_message(lang))

        {:error, reason}
        when reason in [
               :telegram_link_busy,
               :workspace_provisioning_busy,
               :workspace_provisioning_failed
             ] ->
          CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "busy")
          {:error, reason}

        {:error, reason} when reason in [:im_guest_already_converted, :im_guest_disabled] ->
          reply(identity, :not_linked)

        {:error, reason} ->
          CommaProduct.Telemetry.emit_im_guest_inbound("telegram", "error")

          Logger.warning("im_guest_admit_failed",
            event: "im_guest_admit_failed",
            provider: "telegram",
            reason_class: if(is_atom(reason), do: Atom.to_string(reason), else: "other")
          )

          {:error, reason}
      end
    else
      reply(identity, :not_linked)
    end
  end

  defp ensure_telegram_guest_link(identity, lang) do
    peer_id = identity["id"]

    attrs = %{
      "transport" => "bot",
      "peer_label" => identity["username"],
      "locale" => lang,
      "is_premium" => identity["is_premium"] == true
    }

    with {:ok, %{user: user, workspace: workspace}} <-
           IMGuest.admit_or_get_peer("telegram", peer_id, attrs) do
      IMGuestIntegration.with_provider_lock("telegram", fn ->
        case TelegramLinks.resolve_sender(peer_id) do
          {:ok, %{workspace: existing_ws, link: link}} ->
            {:ok, %{workspace: existing_ws, link: link}}

          {:error, :telegram_not_linked} ->
            with :ok <- retire_workspace_link(workspace),
                 {:ok, connect} <- ensure_connect(workspace, identity),
                 {:ok, %{link: link}} <-
                   TelegramLinks.put_managed_link(
                     user["id"],
                     workspace["id"],
                     identity,
                     connect["connect_id"]
                   ),
                 :ok <-
                   ProviderConnects.activate_managed_telegram_im_connect(
                     workspace["salix_tenant_id"],
                     workspace["default_group_id"],
                     connect["connect_id"]
                   ) do
              {:ok, %{workspace: workspace, link: link}}
            end
        end
      end)
    end
  end

  defp notify_guest_exhausted(identity, lang) do
    if IMGuest.take_exhausted_notice?("telegram", identity["id"]) do
      case IMGuestIntegration.issue_claim_url("telegram", identity["id"]) do
        {:ok, url} ->
          best_effort_message(
            identity["id"],
            IMGuestIntegration.exhausted_message("telegram", url, lang)
          )

        {:error, _} ->
          reply(identity, :not_linked)
      end
    else
      :ok
    end
  end

  defp link_identity(user, workspace, identity, proof) do
    TelegramLinks.with_lifecycle_lock(fn ->
      with :ok <- TelegramLinks.validate_connection_attempt(user["id"], workspace["id"], proof),
           :ok <- retire_conflicting_sender(identity["id"], workspace["id"]),
           :ok <- retire_workspace_link(workspace),
           {:ok, connect} <- ensure_connect(workspace, identity),
           {:ok, %{link: link}} <-
             TelegramLinks.put_link(
               user["id"],
               workspace["id"],
               identity,
               connect["connect_id"],
               proof
             ),
           :ok <-
             ProviderConnects.activate_managed_telegram_im_connect(
               workspace["salix_tenant_id"],
               workspace["default_group_id"],
               connect["connect_id"]
             ) do
        {:ok, link}
      end
    end)
  end

  # Retire before changing the authoritative binding. A provider or database
  # failure may make the old route temporarily unavailable, but it can never
  # leave an enabled connect addressing the newly supplied Telegram peer.
  defp retire_workspace_link(workspace) do
    workspace["id"]
    |> TelegramLinks.get_link()
    |> retire_link(workspace)
  end

  defp ensure_connect(workspace, identity) do
    ProviderConnects.ensure_managed_telegram_im_connect(
      workspace["salix_tenant_id"],
      workspace["default_group_id"],
      %{
        "bot_token" => TelegramBot.bot_token(),
        "telegram_user_id" => identity["id"]
      }
    )
  end

  defp retire_conflicting_sender(telegram_user_id, target_workspace_id) do
    case TelegramLinks.get_link_by_sender(telegram_user_id) do
      %{workspace_id: workspace_id} = link when workspace_id != target_workspace_id ->
        with {:ok, workspace} <- Workspaces.get(workspace_id), do: retire_link(link, workspace)

      _same_workspace_or_absent ->
        :ok
    end
  end

  defp retire_link(nil, _workspace), do: :ok

  defp retire_link(link, workspace) do
    case ProviderConnects.delete_im_connect(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           link.connect_id
         ) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp private_user_message(%{"callback_query" => %{"message" => message, "from" => from}})
       when is_map(message) and is_map(from) do
    private_user_message(%{"message" => Map.put(message, "from", from)})
  end

  defp private_user_message(%{"message" => message}) when is_map(message) do
    chat = message["chat"] || %{}
    from = message["from"] || %{}
    chat_id = normalize_id(chat["id"])
    user_id = normalize_id(from["id"])

    if chat["type"] == "private" and from["is_bot"] != true and chat_id != "" and
         chat_id == user_id do
      {:ok, message,
       %{
         "id" => user_id,
         "username" => from["username"],
         "language_code" => TelegramCommands.language(from["language_code"]),
         "is_premium" => from["is_premium"] == true
       }}
    else
      {:error, :ignored}
    end
  end

  defp private_user_message(_update), do: {:error, :ignored}

  defp managed_connect_matches?(connect, workspace, identity) do
    connect["managed_by"] == "comma_product" and connect["runtime_mode"] == "webhook" and
      connect["tenant_id"] == workspace["salix_tenant_id"] and
      connect["group_id"] == workspace["default_group_id"] and
      normalize_id(connect["managed_peer_id"]) == identity["id"]
  end

  defp reply(identity, kind, workspace \\ ""),
    do:
      best_effort_message(
        identity["id"],
        TelegramCommands.message(kind, identity["language_code"], workspace)
      )

  defp best_effort_message(chat_id, text) do
    case TelegramBot.send_message(chat_id, text) do
      {:ok, _result} -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp require_bot,
    do: if(TelegramBot.configured?(), do: :ok, else: {:error, :telegram_unavailable})

  defp normalize_id(nil), do: ""
  defp normalize_id(value), do: value |> to_string() |> String.trim()
end
