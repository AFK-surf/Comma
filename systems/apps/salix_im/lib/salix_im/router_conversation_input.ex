defmodule SalixIM.RouterConversationInput do
  @moduledoc """
  Product orchestration for a group's fixed Router conversation.

  This Conversation supplies Comma and provider inputs to the same Router log.
  Provider effects use provider-owned delivery ports.

  Internal user mutations still enter through `ConversationServer`.
  """

  require Logger

  alias SalixIM.{
    ControlCommand,
    ConversationIds,
    Locale,
    ModelMentionTask,
    RequestMention,
    ShareMention,
    ConversationInput,
    ConversationServer,
    Conversations,
    GroupDirectory,
    StationTaskQuestionSync
  }

  @spec ensure(String.t()) :: {:ok, map()} | {:error, term()}
  def ensure(group_id) do
    SalixStore.ReadScope.run(fn ->
      if agent_id = SalixIM.ConversationGroupActor.router_read_hint(group_id) do
        SalixStore.ReadScope.prefetch({:record, SalixStore.Keys.ctl_agent(agent_id)}, fn ->
          with {:ok, %{record: record}} <- SalixStore.AgentPGStore.read_config(agent_id),
               do: {:ok, record}
        end)
      end

      with {:ok, spec} <- desired_spec(group_id),
           {:ok, conversation} <- ensure_conversation(group_id, spec),
           {:ok, user_spec} <- desired_participant(spec, "user", "current"),
           {:ok, router_spec} <- desired_participant(spec, "agent", spec["router_agent_id"]),
           {:ok, desired_router} <-
             ConversationInput.prepare_agent_for_create(group_id, conversation, router_spec) do
        desired =
          Enum.map([user_spec, desired_router], fn participant ->
            Map.drop(participant, ~w(created_at updated_at agent_name))
          end)

        participants =
          case ConversationServer.match_group_conversation_participants(
                 group_id,
                 spec["conversation_id"],
                 desired,
                 %{"actor_type" => "agent", "role_label" => ["agent", "router"]}
               ) do
            {:ok, [user, router]} -> {:ok, user, router}
            {:error, :participants_differ} -> reconcile(group_id, spec, user_spec)
            error -> error
          end

        with {:ok, user, router} <- participants do
          _ = ConversationServer.remember_router_read_hint(group_id, router["agent_id"])

          {:ok,
           conversation
           |> Map.put("router_agent_id", router["agent_id"])
           |> Map.put("user_participant_id", user["participant_id"])
           |> Map.put("router_participant_id", router["participant_id"])}
        end
      end
    end)
  end

  defp reconcile(group_id, spec, user_spec) do
    with {:ok, user} <-
           ConversationServer.ensure_group_conversation_user_participant(
             group_id,
             spec["conversation_id"],
             user_spec
           ),
         {:ok, router} <-
           ConversationInput.reconcile_group_conversation_router_participant(
             group_id,
             spec["conversation_id"]
           ) do
      {:ok, user, router}
    end
  end

  @spec append_user_message(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def append_user_message(group_id, attrs, opts \\ []) when is_map(attrs) do
    SalixStore.ReadScope.run(fn ->
      with {:ok, conversation} <- ensure(group_id) do
        attrs =
          attrs
          |> stringify()
          |> Map.put(:comma_owner_interaction, opts[:comma_owner_interaction] == true)

        pure_choice_answer? = pure_choice_answer?(attrs["content"])
        command_text = command_text(attrs["content"])
        command? = not pure_choice_answer? and ControlCommand.parse(command_text) != :none

        station_sync =
          if command?,
            do: :passthrough,
            else: StationTaskQuestionSync.prepare_user_answer(group_id, conversation, attrs)

        case station_sync do
          {:already_answered, existing_id} ->
            {:ok, %{"message_id" => existing_id, "inserted" => false}}

          {:invalid_answer, reason} ->
            {:error, reason}

          {:stale_card, _ref, question_id, binding} ->
            locale = Locale.from_attrs(attrs)

            case StationTaskQuestionSync.fold_stale_card(
                   group_id,
                   conversation["conversation_id"],
                   attrs["user_id"] || "current",
                   question_id,
                   binding,
                   locale: locale
                 ) do
              {:ok, %{"message_id" => _} = folded_result} ->
                {:ok, folded_result}

              _ ->
                {:error,
                 {:conflict, "This card has already been answered or replaced in still.fail."}}
            end

          _ ->
            {attrs, station_handled?, station_sync_info} =
              case station_sync do
                {:handled, sync_info, extra_meta} ->
                  {merge_metadata(attrs, extra_meta), true, sync_info}

                {:fallback_to_router, extra_meta} ->
                  {merge_metadata(attrs, extra_meta), false, nil}

                :passthrough ->
                  {attrs, false, nil}
              end

            read_message =
              Keyword.get(
                opts,
                :get_question_message,
                &Conversations.get_group_conversation_message/3
              )

            answer_lookup =
              if station_sync == :passthrough,
                do:
                  lookup_answer_question(
                    group_id,
                    conversation["conversation_id"],
                    attrs,
                    read_message
                  ),
                else: {:ok, :none}

            with {:ok, answer_question} <- answer_lookup do
              scope_rule_info =
                case answer_question do
                  {:question, _qid, question_msg} when not command? ->
                    classify_scope_prompt_answer(attrs, question_msg)

                  _ ->
                    :none
                end

              scope_rule_only? = match?({:scope_rule, _, _, _, _, _}, scope_rule_info)

              dismiss_info =
                case answer_question do
                  {:question, _qid, question_msg} when not command? and not scope_rule_only? ->
                    classify_dismiss_answer(attrs, question_msg)

                  _ ->
                    :none
                end

              dismiss_only? = match?({:dismiss, _, _, _}, dismiss_info)
              silent_card_action? = dismiss_only? or scope_rule_only?

              # A message naming a model starts a Task with it instead of the Router's turn;
              # one naming people for a shared task starts it with them; one naming a person
              # (and no model or shared task) sends them a Task request.
              # Fast-path: all three mention syntaxes contain "(comma:", so ordinary Home
              # messages skip text re-extraction and all three PCRE regex passes.
              mention_text =
                if is_binary(attrs["content"]), do: attrs["content"], else: command_text

              parse_mentions? =
                not (command? or station_handled? or silent_card_action? or pure_choice_answer?) and
                  :binary.match(mention_text, "(comma:") != :nomatch

              model_task =
                if parse_mentions?,
                  do: ModelMentionTask.parse(mention_text, attrs["content"]),
                  else: :none

              share =
                if parse_mentions? and model_task == :none,
                  do: ShareMention.parse(mention_text, attrs["content"]),
                  else: :none

              request =
                if parse_mentions? and model_task == :none and share == :none,
                  do: RequestMention.parse(mention_text, attrs["content"]),
                  else: :none

              message =
                user_message(
                  conversation,
                  attrs,
                  if(
                    command? or station_handled? or silent_card_action? or model_task != :none or
                      share != :none or request != :none,
                    do: [],
                    else: [conversation["router_participant_id"]]
                  )
                )
                |> bind_proactive_card_answer_identity(attrs, answer_question)

              with {:ok, result} <-
                     ConversationServer.append_group_conversation_message(
                       group_id,
                       conversation["conversation_id"],
                       message
                     ) do
                observe_append(
                  conversation,
                  message["source_message_id"],
                  message["metadata"],
                  result
                )

                if station_handled? and result["inserted"] == true do
                  StationTaskQuestionSync.after_commit(group_id, station_sync_info)
                end

                with :ok <-
                       maybe_apply_proactive_scope_rule(
                         group_id,
                         conversation,
                         attrs,
                         scope_rule_info,
                         result,
                         read_message
                       ),
                     :ok <-
                       maybe_dismiss_mail_interaction(
                         group_id,
                         conversation,
                         attrs,
                         dismiss_info,
                         result,
                         read_message
                       ) do
                  locale = Locale.from_attrs(attrs)

                  if command? and result["inserted"] do
                    metadata =
                      %{
                        "provider" => "internal",
                        "connect_id" => "internal",
                        "conversation_id" => conversation["conversation_id"],
                        "source_message_id" => result["message_id"]
                      }
                      |> then(fn map ->
                        if is_binary(locale), do: Map.put(map, "locale", locale), else: map
                      end)

                    # The committed Message is the at-most-once receipt. Neither it nor
                    # the command reply is agent input, including after delivery recovery.
                    case ControlCommand.intercept(group_id, command_text, metadata) do
                      {:error, _reason} ->
                        ControlCommand.respond(
                          conversation["router_agent_id"],
                          metadata,
                          if(Locale.zh?(locale),
                            do: "暂时无法执行该命令，请稍后重试。",
                            else:
                              "Salix could not start this command. Please send it again shortly."
                          )
                        )

                      {:ok, :command} ->
                        :ok
                    end
                  end

                  locale_opts = [locale: locale]

                  with {:ok, mention} <- model_task,
                       true <- result["inserted"] == true do
                    ModelMentionTask.start(
                      group_id,
                      conversation,
                      result["message_id"],
                      attrs["user_id"],
                      mention,
                      locale_opts
                    )
                  end

                  with {:ok, mention} <- share,
                       true <- result["inserted"] == true do
                    ShareMention.start(
                      group_id,
                      conversation,
                      result["message_id"],
                      requester(attrs),
                      mention,
                      locale_opts
                    )
                  end

                  with {:ok, mention} <- request,
                       true <- result["inserted"] == true do
                    RequestMention.send_request(
                      group_id,
                      conversation,
                      result["message_id"],
                      requester(attrs),
                      mention,
                      locale_opts
                    )
                  end

                  {:ok, result}
                end
              end
            end
        end
      end
    end)
  end

  @doc """
  Appends a non-waking `question_answer` message in Home when a still.fail
  options card was answered or closed directly inside still.fail, folding the
  bound Comma Home card with the user's choice.
  """
  @spec append_resolved_question_answer(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          map(),
          String.t()
        ) :: {:ok, map()} | {:error, term()}
  def append_resolved_question_answer(
        group_id,
        user_id,
        question_message_id,
        display_text,
        answer_block,
        station_ref
      )
      when is_binary(group_id) and is_binary(question_message_id) and is_binary(display_text) and
             is_map(answer_block) and is_binary(station_ref) do
    SalixStore.ReadScope.run(fn ->
      with {:ok, conversation} <- ensure(group_id) do
        block = Map.put(answer_block, "question_message_id", question_message_id)

        # Store only the structured `question_answer` block so folding a card
        # answered inside still.fail never renders a standalone user bubble at
        # the bottom of Home. `display_text` still goes to the Router's
        # `no_wake` context note below.
        content = [block]

        attrs = %{
          "user_id" => user_id || "current",
          "content" => content,
          "reply_to_message_id" => question_message_id,
          "client_request_id" => "sf-card-sync:" <> question_message_id,
          "metadata" => %{
            "resolved_in_stillfail" => true,
            "stillfail_conversation_id" => station_ref
          }
        }

        message = user_message(conversation, attrs, [])

        with {:ok, result} <-
               ConversationServer.append_group_conversation_message(
                 group_id,
                 conversation["conversation_id"],
                 message
               ) do
          if result["inserted"] == true do
            StationTaskQuestionSync.stage_router_context(
              group_id,
              "station-res:" <> question_message_id,
              %{
                "event" => "station_card_resolved",
                "ref" => station_ref,
                "msg_id" => question_message_id,
                "text" => String.slice(display_text, 0, 120)
              }
            )
          end

          {:ok, result}
        end
      end
    end)
  end

  defp merge_metadata(attrs, extra) when is_map(extra) and map_size(extra) > 0 do
    Map.update(attrs, "metadata", extra, fn existing ->
      if is_map(existing), do: Map.merge(existing, extra), else: extra
    end)
  end

  defp merge_metadata(attrs, _extra), do: attrs

  # Only a full session's author sends a Task request or starts a shared task:
  # Comma marks a restricted one's message, which then has no requester.
  defp requester(%{"metadata" => %{"restricted_session" => true}}), do: nil
  defp requester(attrs), do: attrs["user_id"]

  defp user_message(conversation, attrs, participant_ids) do
    attrs
    |> Map.delete("requester_email")
    |> Map.put("participant_id", conversation["user_participant_id"])
    |> Map.put("actor_type", "user")
    |> Map.put_new("user_id", "current")
    |> Map.put("delivery_filter", %{"participant_ids" => participant_ids})
    |> Map.update("metadata", %{"source" => "group_router"}, fn metadata ->
      Map.put(metadata, "source", "group_router")
    end)
  end

  # Provider adapters have already checked the sender and sealed its provenance.
  # The owner persists these facts with the Message, before any Session admission.
  def append_provider_input(group_id, source_message_id, payload, metadata \\ %{}) do
    with {:ok, conversation} <-
           SalixIM.QQTiming.measure("conversation_ensure", fn -> ensure(group_id) end) do
      result =
        SalixIM.QQTiming.measure("conversation_append", fn ->
          ConversationServer.append_provider_input(
            group_id,
            conversation["conversation_id"],
            conversation["router_participant_id"],
            source_message_id,
            payload,
            metadata
          )
        end)

      case result do
        {:ok, message} -> observe_append(conversation, source_message_id, metadata, message)
        _ -> :ok
      end

      result
    end
  end

  defp observe_append(conversation, source, metadata, message) do
    source_sent_at =
      case SalixIM.SlackMessageMirror.Row.slack_ts_micros((metadata || %{})["message_ts"]) do
        {:ok, micros} -> div(micros, 1_000)
        _ -> nil
      end

    fields =
      SalixAgent.DeliveryTelemetry.identity(
        conversation["router_agent_id"],
        conversation["router_session_id"],
        source
      )
      |> Map.merge(%{
        conversation_seq: message["seq"],
        source_created_at_ms: message["created_at"],
        source_sent_at_ms: source_sent_at,
        thread_key: SalixAgent.DeliveryTelemetry.source_key((metadata || %{})["thread_ts"])
      })

    SalixAgent.DeliveryTelemetry.emit(:conversation_committed, :ok, 0, fields)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # Only sender-authored text blocks grant authority; attachment names and
  # other rich content are never interpreted as instructions.
  defp command_text(content) when is_list(content) do
    content
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp command_text(_), do: ""

  @router_title "Comma"
  @legacy_router_titles ["bridge chat"]

  @doc false
  def legacy_router_title?(title) when is_binary(title),
    do: String.downcase(String.trim(title)) in @legacy_router_titles

  def legacy_router_title?(_), do: false

  @doc false
  def normalize_router_title(title) do
    if legacy_router_title?(title), do: @router_title, else: title
  end

  @spec desired_spec(String.t()) :: {:ok, map()} | {:error, term()}
  def desired_spec(group_id) do
    with {:ok, group} <- GroupDirectory.get_group(group_id),
         {:ok, router_agent} <- router_agent(group),
         {:ok, conversation_id} <- ConversationIds.group_router(group) do
      timestamp = group["created_at"] || SystemsClock.system_time(:millisecond)

      {:ok,
       %{
         "conversation_id" => conversation_id,
         "agent_group_id" => group_id,
         "router_agent_id" => router_agent["agent_id"],
         "kind" => "user_chat",
         "title" => @router_title,
         "status" => "active",
         "activity_status" => "idle",
         "created_by_agent_id" => router_agent["agent_id"],
         "created_at" => timestamp,
         "updated_at" => timestamp,
         "participants" => [
           %{
             "actor_type" => "user",
             "user_id" => "current",
             "role_label" => "user",
             "state" => "active",
             "notification_filter" => %{"messages" => "all", "statuses" => "none"},
             "created_at" => timestamp,
             "updated_at" => timestamp
           },
           %{
             "actor_type" => "agent",
             "agent_id" => router_agent["agent_id"],
             "agent_name" => router_agent["name"],
             "role_label" => "agent",
             "state" => "active",
             "notification_filter" => %{"messages" => "all", "statuses" => "none"},
             "created_at" => timestamp,
             "updated_at" => timestamp
           }
         ]
       }}
    end
  end

  defp ensure_conversation(group_id, spec) do
    conversation_id = spec["conversation_id"]

    case ConversationServer.resident_group_conversation(group_id, conversation_id) do
      {:ok, conversation} ->
        reconcile_legacy_router_title(group_id, conversation, spec["title"])

      {:error, :not_found} ->
        case ConversationInput.create_group_conversation_with_id(
               group_id,
               conversation_id,
               Map.delete(spec, "router_agent_id")
             ) do
          {:error, :exists} ->
            with {:ok, conversation} <-
                   Conversations.get_group_conversation(group_id, conversation_id) do
              reconcile_legacy_router_title(group_id, conversation, spec["title"])
            end

          other ->
            other
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp reconcile_legacy_router_title(group_id, %{"title" => title} = conversation, desired_title) do
    if legacy_router_title?(title) do
      case ConversationServer.update_group_conversation(
             group_id,
             conversation["conversation_id"],
             %{"title" => desired_title, if_title: title}
           ) do
        {:ok, updated} ->
          {:ok, updated}

        {:error, {:conflict, _}} ->
          case ConversationServer.resident_group_conversation(
                 group_id,
                 conversation["conversation_id"]
               ) do
            {:ok, current} -> {:ok, current}
            _ -> {:ok, Map.put(conversation, "title", desired_title)}
          end

        _ ->
          {:ok, Map.put(conversation, "title", desired_title)}
      end
    else
      {:ok, conversation}
    end
  end

  defp reconcile_legacy_router_title(_group_id, conversation, _desired_title),
    do: {:ok, conversation}

  defp desired_participant(spec, actor_type, identity) do
    case Enum.find(spec["participants"], fn participant ->
           participant["actor_type"] == actor_type and
             (participant["agent_id"] == identity or participant["user_id"] == identity)
         end) do
      %{} = participant -> {:ok, participant}
      nil -> {:error, {:bad_request, "router participant specification is missing"}}
    end
  end

  defp router_agent(group) do
    case trim(group["router_agent_id"]) do
      "" -> {:error, :router_not_configured}
      agent_id -> GroupDirectory.get_agent(agent_id)
    end
  end

  defp pure_choice_answer?(content) when is_list(content) do
    with :ok <- SalixIM.ConversationQuestion.validate_blocks(content),
         %{} = answer <- SalixIM.ConversationQuestion.answer_block(content) do
      case answer["other"] do
        nil -> true
        other when is_binary(other) -> String.trim(other) == ""
        _ -> false
      end
    else
      _ -> false
    end
  end

  defp pure_choice_answer?(_), do: false

  defp owner_proactive_card_answer?(%{comma_owner_interaction: true} = attrs, question_msg) do
    owner = SalixIM.MailInteraction.proactive_card_owner(question_msg)

    is_binary(owner) and attrs["user_id"] == owner and
      get_in(attrs, ["metadata", "restricted_session"]) != true
  end

  defp owner_proactive_card_answer?(_attrs, _question_msg), do: false

  defp owner_proactive_scope_prompt_answer?(
         %{comma_owner_interaction: true} = attrs,
         question_msg
       ) do
    owner = SalixIM.MailInteraction.proactive_scope_prompt_owner(question_msg)

    is_binary(owner) and attrs["user_id"] == owner and
      get_in(attrs, ["metadata", "restricted_session"]) != true
  end

  defp owner_proactive_scope_prompt_answer?(_attrs, _question_msg), do: false

  # Bind the canonical first-answer-wins identity (`client_request:question-answer:<qid>`)
  # strictly for verified owner answers to non-station-task proactive cards so standard
  # clients keep matching across upgrades while the caller's `client_request_id` stays
  # intact for receipt correlation. `ConversationActor` reserves this identity against
  # unverified writers.
  defp bind_proactive_card_answer_identity(message, attrs, {:question, qid, question_msg}) do
    if (owner_proactive_card_answer?(attrs, question_msg) or
          owner_proactive_scope_prompt_answer?(attrs, question_msg)) and
         byte_size("question-answer:" <> qid) <= 128 do
      Map.put(message, :canonical_request_identity, "client_request:question-answer:" <> qid)
    else
      message
    end
  end

  defp bind_proactive_card_answer_identity(message, _attrs, _answer_question), do: message

  @unverified_answer_conflict {:error,
                               {:conflict,
                                "question answer was not recorded as a verified owner interaction"}}

  defp maybe_apply_proactive_scope_rule(
         group_id,
         conversation,
         attrs,
         {:scope_rule, qid, mode, %{"key" => scope_key, "label" => label} = scope, locale,
          question_msg},
         result,
         read_message
       ) do
    conversation_id = conversation["conversation_id"]
    user_id = attrs["user_id"]
    request_id = "scope-rule:" <> qid

    if owner_proactive_scope_prompt_answer?(attrs, question_msg) and
         byte_size(request_id) in 1..128 do
      case confirmed_scope_prompt_append?(
             group_id,
             conversation_id,
             result,
             user_id,
             qid,
             mode,
             scope,
             question_msg,
             read_message
           ) do
        {:ok, true} ->
          expected_prompt_id =
            case get_in(question_msg, ["metadata", "proactive_scope_prompt_id"]) do
              id when is_binary(id) and id != "" -> id
              _ -> nil
            end

          rule_opts =
            [locale: locale, ack: mode in ~w(muted brief_only)]
            |> then(fn list ->
              if is_binary(expected_prompt_id),
                do: Keyword.put(list, :expected_prompt_id, expected_prompt_id),
                else: list
            end)

          case ConversationServer.configure_proactive_scope_rule(
                 group_id,
                 conversation_id,
                 user_id,
                 scope_key,
                 mode,
                 label,
                 request_id,
                 rule_opts
               ) do
            {:ok, _} ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "router_conversation_input configure_proactive_scope_rule failed mode=#{mode} reason=#{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      :ok
    end
  end

  defp maybe_apply_proactive_scope_rule(
         _group_id,
         _conversation,
         _attrs,
         _scope_rule_info,
         _result,
         _read_message
       ),
       do: :ok

  defp confirmed_scope_prompt_append?(
         _group_id,
         _conversation_id,
         %{"inserted" => true},
         _user_id,
         _qid,
         _mode,
         _scope,
         _question_msg,
         _read_message
       ),
       do: {:ok, true}

  defp confirmed_scope_prompt_append?(
         group_id,
         conversation_id,
         %{"message_id" => msg_id},
         user_id,
         qid,
         mode,
         scope,
         question_msg,
         read_message
       )
       when is_binary(msg_id) and msg_id != "" do
    case read_message.(group_id, conversation_id, msg_id) do
      {:ok,
       %{
         "actor_type" => "user",
         "user_id" => ^user_id,
         "reply_to_message_id" => ^qid,
         "owner_comma_interaction_v1" => true
       } = existing} ->
        if get_in(existing, ["metadata", "restricted_session"]) != true and
             match?(
               {:scope_rule, ^qid, ^mode, ^scope, _, _},
               classify_scope_prompt_answer(existing, question_msg)
             ),
           do: {:ok, true},
           else: @unverified_answer_conflict

      {:ok, _other} ->
        @unverified_answer_conflict

      {:error, :not_found} ->
        @unverified_answer_conflict

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp confirmed_scope_prompt_append?(_, _, _, _, _, _, _, _, _), do: @unverified_answer_conflict

  defp maybe_dismiss_mail_interaction(
         group_id,
         conversation,
         attrs,
         {:dismiss, qid, dismiss_kind, question_msg},
         result,
         read_message
       ) do
    conversation_id = conversation["conversation_id"]
    user_id = attrs["user_id"]
    mail_source = get_in(question_msg, ["metadata", "mail_source"])
    request_id = "card-dismiss:" <> qid

    if owner_proactive_card_answer?(attrs, question_msg) and byte_size(request_id) in 1..128 do
      case confirmed_dismiss_append?(
             group_id,
             conversation_id,
             result,
             user_id,
             qid,
             dismiss_kind,
             question_msg,
             read_message
           ) do
        {:ok, true} ->
          dismiss_opts = [
            scope: get_in(question_msg, ["metadata", "proactive_scope"]),
            locale:
              Locale.from_attrs(attrs) || get_in(question_msg, ["metadata", "proactive_locale"])
          ]

          case ConversationServer.dismiss_mail_interaction_for_question(
                 group_id,
                 conversation_id,
                 user_id,
                 mail_source,
                 qid,
                 dismiss_kind,
                 request_id,
                 conversation["router_agent_id"],
                 dismiss_opts
               ) do
            {:ok, _} ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "router_conversation_input dismiss_mail_interaction failed kind=#{dismiss_kind} reason=#{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.warning(
            "router_conversation_input dismiss_mail_interaction confirm_failed kind=#{dismiss_kind} reason=#{inspect(reason)}"
          )

          {:error, reason}
      end
    else
      :ok
    end
  end

  defp maybe_dismiss_mail_interaction(
         _group_id,
         _conversation,
         _attrs,
         _dismiss_info,
         _result,
         _read_message
       ),
       do: :ok

  defp confirmed_dismiss_append?(
         _group_id,
         _conversation_id,
         %{"inserted" => true},
         _user_id,
         _qid,
         _dismiss_kind,
         _question_msg,
         _read_message
       ),
       do: {:ok, true}

  defp confirmed_dismiss_append?(
         group_id,
         conversation_id,
         %{"message_id" => msg_id},
         user_id,
         qid,
         dismiss_kind,
         question_msg,
         read_message
       )
       when is_binary(msg_id) and msg_id != "" do
    case read_message.(group_id, conversation_id, msg_id) do
      {:ok,
       %{
         "actor_type" => "user",
         "user_id" => ^user_id,
         "reply_to_message_id" => ^qid,
         "owner_comma_interaction_v1" => true
       } = existing} ->
        if get_in(existing, ["metadata", "restricted_session"]) != true and
             match?(
               {:dismiss, ^qid, ^dismiss_kind, _},
               classify_dismiss_answer(existing, question_msg)
             ),
           do: {:ok, true},
           else: @unverified_answer_conflict

      {:ok, _other} ->
        @unverified_answer_conflict

      {:error, :not_found} ->
        @unverified_answer_conflict

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp confirmed_dismiss_append?(
         _group_id,
         _conversation_id,
         _result,
         _user_id,
         _qid,
         _dismiss_kind,
         _question_msg,
         _read_message
       ),
       do: @unverified_answer_conflict

  defp lookup_answer_question(group_id, conversation_id, attrs, read_message) do
    with content when is_list(content) <- attrs["content"],
         :ok <- SalixIM.ConversationQuestion.validate_blocks(content),
         %{"question_message_id" => qid} = answer when is_binary(qid) <-
           SalixIM.ConversationQuestion.answer_block(content),
         true <- attrs["reply_to_message_id"] == qid,
         true <- SalixStore.Ids.valid_message_id?(qid) do
      case read_message.(group_id, conversation_id, qid) do
        {:ok, question_msg} ->
          case SalixIM.ConversationQuestion.admit_answer(answer, question_msg) do
            :ok -> {:ok, {:question, qid, question_msg}}
            {:error, _} -> {:ok, :none}
          end

        {:error, :not_found} ->
          {:ok, :none}

        {:error, reason} ->
          {:error, reason}
      end
    else
      _ -> {:ok, :none}
    end
  end

  defp classify_scope_prompt_answer(attrs, question_msg) do
    with owner when is_binary(owner) <-
           SalixIM.MailInteraction.proactive_scope_prompt_owner(question_msg),
         true <- attrs["user_id"] == owner,
         %{"key" => _, "label" => _} = scope <-
           SalixIM.ProactiveScope.compact(get_in(question_msg, ["metadata", "proactive_scope"])),
         content when is_list(content) <- attrs["content"],
         :ok <- SalixIM.ConversationQuestion.validate_blocks(content),
         %{"question_message_id" => qid} = answer when is_binary(qid) <-
           SalixIM.ConversationQuestion.answer_block(content),
         true <- trim(answer["other"]) == "",
         true <- attrs["reply_to_message_id"] == qid,
         :ok <- SalixIM.ConversationQuestion.admit_answer(answer, question_msg) do
      locale =
        Locale.from_attrs(attrs) || get_in(question_msg, ["metadata", "proactive_locale"]) || "en"

      cond do
        answer["skipped"] == true ->
          {:scope_rule, qid, "keep", scope, locale, question_msg}

        answer["choice_ids"] == ["mute"] ->
          {:scope_rule, qid, "muted", scope, locale, question_msg}

        answer["choice_ids"] == ["brief_only"] ->
          {:scope_rule, qid, "brief_only", scope, locale, question_msg}

        answer["choice_ids"] == ["keep"] ->
          {:scope_rule, qid, "keep", scope, locale, question_msg}

        true ->
          :none
      end
    else
      _ -> :none
    end
  end

  defp classify_dismiss_answer(attrs, question_msg) do
    with content when is_list(content) <- attrs["content"],
         :ok <- SalixIM.ConversationQuestion.validate_blocks(content),
         %{"question_message_id" => qid} = answer when is_binary(qid) <-
           SalixIM.ConversationQuestion.answer_block(content),
         true <- trim(answer["other"]) == "",
         true <- attrs["reply_to_message_id"] == qid,
         %{"type" => "question"} = question <-
           SalixIM.ConversationQuestion.question_block(question_msg["content"]),
         :ok <- SalixIM.ConversationQuestion.admit_answer(answer, question_msg) do
      cond do
        answer["skipped"] == true ->
          if question["skip_behavior"] == "dismiss",
            do: {:dismiss, qid, "card_skipped", question_msg},
            else: :none

        is_list(answer["choice_ids"]) and answer["choice_ids"] != [] ->
          by_id = Map.new(question["choices"] || [], &{&1["id"], &1})

          if Enum.all?(answer["choice_ids"], &(get_in(by_id, [&1, "action"]) == "close")),
            do: {:dismiss, qid, "card_dismissed", question_msg},
            else: :none

        true ->
          :none
      end
    else
      _ -> :none
    end
  end

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  defp trim(nil), do: ""
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value |> to_string() |> String.trim()
end
