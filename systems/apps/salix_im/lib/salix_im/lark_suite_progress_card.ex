defmodule SalixIM.LarkSuiteProgressCard do
  @moduledoc """
  Best-effort progress card and receipt reaction for a Feishu or Lark request
  the Router works on.

  A request is a person's message of a private chat, one that mentions the
  bot, one that answers a question card still open in its chat, or a reply
  in a group thread where one person alone talks with the bot
  (`SalixIM.LarkMessageAck.assigned?/4`). Other group talk the Router reads
  gets neither. As soon as the Router accepts a request, from a cloud Router
  or a CMFT machine alike, the request gets a receipt reaction and one interactive card
  answers it. The card shows how long the Router has worked, the step it
  runs now, and the steps it finished. When the Router's activation no
  longer holds the message, the card collapses in place to one line with
  the total time, and the receipt reaction is removed. The card is never taken back.
  `SalixIM.LarkSuiteProgressCardActor` owns the card and the reaction;
  `SalixIM.LarkSuiteProgressCardView` owns its words. With the card turned
  off (`:lark_suite_progress_card`), the reaction still comes and goes.

  The card is presentation only. It runs outside inbound delivery, adds no
  Message, Task or durable identity, and a failure never changes the
  delivery result. A lost actor loses only the card updates and leaves its
  reactions.
  """

  alias SalixIM.{LarkSuiteProgressCardActor, LarkSuiteProgressCardPlacement, ProviderConnects}
  alias SalixIM.LarkSuiteProgressCardView, as: View

  import SalixIM.Provider.Util, only: [str: 1]

  @task_supervisor SalixIM.LarkSuiteProgressCardTaskSupervisor
  @providers ~w(feishu lark)
  @answer_apis ~w(
    feishu.post_task_card
    lark.post_task_card
    feishu.forward_message
    lark.forward_message
  )

  def enabled?, do: SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card, true) != false

  @doc """
  Records one accepted Router input. A Feishu or Lark request
  (`assigned`, `SalixIM.LarkMessageAck.assigned?/4`) starts a card and gets
  a receipt reaction. An ingress that does not tell (`nil`) counts a person's message.
  """
  def record_inbound(group_id, metadata, source_id, agent_id, session_id, source_text, assigned) do
    if addressed?(metadata, assigned) and str(source_id) != "" and str(agent_id) != "" and
         str(session_id) != "" do
      source = %{
        "source_id" => str(source_id),
        "message_id" => str(metadata["message_id"]),
        # Like the Router's own replies and the Task card, a card in a group
        # opens or goes on in the thread under the message.
        "thread" => str(metadata["chat_type"]) != "p2p",
        "locale" => locale(source_text, metadata["provider"])
      }

      dispatch(fn -> start(group_id, metadata, source, str(agent_id), str(session_id)) end)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  Records one request in a Task thread that the Router handed to a Worker
  (`conversation_id`): it gets a receipt reaction, removed when the Worker's turn ends,
  and no card.
  """
  def record_conversation_inbound(group_id, metadata, source_id, conversation_id) do
    if addressed?(metadata, true) and str(source_id) != "" and str(conversation_id) != "" do
      source = %{
        "source_id" => str(source_id),
        "message_id" => str(metadata["message_id"]),
        "conversation_id" => str(conversation_id)
      }

      dispatch(fn -> start_conversation(group_id, metadata, source) end)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp start_conversation(group_id, metadata, source) do
    target = %{
      "group_id" => str(group_id),
      "connect_id" => str(metadata["connect_id"]),
      "provider" => metadata["provider"],
      "chat_id" => str(metadata["chat_id"])
    }

    with {:ok, _connect} <-
           ProviderConnects.get_active_connect_by_id(
             target["group_id"],
             target["connect_id"],
             target["provider"]
           ),
         {:ok, %{"router_agent_id" => router_agent_id}} when is_binary(router_agent_id) <-
           SalixIM.GroupDirectory.get_group(target["group_id"]),
         :ok <-
           LarkSuiteProgressCardPlacement.activate_conversation(router_agent_id, target, source) do
      :ok
    else
      _ -> :dropped
    end
  end

  @doc false
  def activate_conversation_local(agent_id, target, source) do
    case ensure_local(agent_id, target) do
      {:ok, pid} -> LarkSuiteProgressCardActor.activate_conversation(pid, source)
      {:error, reason} -> {:error, reason}
    end
  end

  # A message without words, such as one image, reads in the provider's
  # usual language.
  defp locale(text, provider) do
    cond do
      is_binary(text) and String.match?(text, ~r/[\p{L}]/u) -> View.locale(text)
      provider == "feishu" -> "zh"
      true -> "en"
    end
  end

  defp addressed?(%{"provider" => provider} = metadata, assigned) when provider in @providers do
    request? =
      if is_boolean(assigned),
        do: assigned,
        else: String.trim(str(metadata["sender_type"])) not in ["app", "bot"]

    request? and str(metadata["chat_id"]) != "" and str(metadata["message_id"]) != "" and
      str(metadata["connect_id"]) != ""
  end

  defp addressed?(_metadata, _assigned), do: false

  defp start(group_id, metadata, source, agent_id, session_id) do
    target = %{
      "group_id" => str(group_id),
      "connect_id" => str(metadata["connect_id"]),
      "provider" => metadata["provider"],
      "chat_id" => str(metadata["chat_id"])
    }

    with {:ok, _connect} <-
           ProviderConnects.get_active_connect_by_id(
             target["group_id"],
             target["connect_id"],
             target["provider"]
           ),
         {:ok, pid} <- LarkSuiteProgressCardPlacement.ensure_started(agent_id, target) do
      LarkSuiteProgressCardActor.activate(pid, source, session_id)
    else
      _ -> :dropped
    end
  end

  @doc """
  Records one message or Task card the Router sent through a Feishu or Lark
  connect (`SalixIM.Provider`): a turn whose source the Router never showed
  as held then ends at once. Never fails the send.
  """
  def record_outbound(scope, %{"provider" => provider} = connect, api, params, sent)
      when provider in @providers do
    chat_id =
      [params["chat_id"], sent_value(sent, "chat_id"), params["receive_id"]]
      |> Enum.map(&str/1)
      |> Enum.find("", &(&1 != ""))

    if enabled?() and chat_id != "" and str(scope[:agent_id]) != "" and
         counts_as_answer?(api) do
      target = %{
        "group_id" => str(scope[:group_id]),
        "connect_id" => str(connect["connect_id"]),
        "provider" => provider,
        "chat_id" => chat_id
      }

      LarkSuiteProgressCardPlacement.cast(str(scope[:agent_id]), target, :answered)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def record_outbound(_scope, _connect, _api, _params, _sent), do: :ok

  defp counts_as_answer?(api),
    do:
      api in @answer_apis or
        SalixIM.Provider.OperationRegistry.home_send_kind(api) != nil

  defp sent_value(%{} = sent, key), do: sent[key] || get_in(sent, ["data", key])
  defp sent_value(_sent, _key), do: nil

  @doc false
  def cast_local(target, message) do
    case SystemsRuntime.Registry.lookup(
           SalixIM.LarkSuiteProgressCardRegistry,
           LarkSuiteProgressCardActor.key(target)
         ) do
      [{pid, _}] -> SystemsRuntime.Server.cast(pid, message)
      [] -> :ok
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def ensure_local(agent_id, target) do
    key = LarkSuiteProgressCardActor.key(target)

    case SystemsRuntime.Registry.lookup(SalixIM.LarkSuiteProgressCardRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case SystemsRuntime.DynamicSupervisor.start_child(
               SalixIM.LarkSuiteProgressCardFleetSup,
               {LarkSuiteProgressCardActor, agent_id: agent_id, target: target}
             ) do
          {:error, {:already_started, pid}} -> {:ok, pid}
          result -> result
        end
    end
  end

  defp dispatch(fun) do
    context = SystemsObservability.Context.capture()

    case SystemsRuntime.TaskSupervisor.start_child(@task_supervisor, fn ->
           SystemsObservability.Context.run(context, fn -> guarded(fun) end)
         end) do
      {:ok, _} -> :ok
      _ -> observe(:dropped)
    end
  rescue
    _ -> observe(:dropped)
  catch
    _, _ -> observe(:dropped)
  end

  defp guarded(fun) do
    case fun.() do
      :ok -> observe(:dispatched)
      _ -> observe(:dropped)
    end
  rescue
    _ -> observe(:dropped)
  catch
    _, _ -> observe(:dropped)
  end

  @doc false
  def observe(outcome, operation \\ "lark_suite_progress_card_start") do
    SystemsRuntime.Telemetry.execute([:salix, :operation, :stop], %{duration: 0}, %{
      component: "salix_im",
      operation: operation,
      surface: "comma",
      outcome: outcome
    })

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
