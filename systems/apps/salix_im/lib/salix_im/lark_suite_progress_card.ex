defmodule SalixIM.LarkSuiteProgressCard do
  @moduledoc """
  Best-effort progress card for a Feishu or Lark message the Router works on.

  When the Router has worked on a message addressed to the bot (a private
  chat, a message that mentions the bot, or a message in a thread the
  Router answers in) for a few seconds, one
  interactive card answers that message. It shows how long the Router has
  worked, the step it runs now, and the steps it finished. When the
  Router's activation no longer holds the message, the card collapses to
  one line with the total time. `SalixIM.LarkSuiteProgressCardActor` owns the
  card; `SalixIM.LarkSuiteProgressCardView` owns its words.

  The card is presentation only. It runs outside inbound delivery, adds no
  Message, Task or durable identity, and a failure never changes the
  delivery result. A lost actor loses only the card updates.
  """

  alias SalixIM.{LarkSuiteProgressCardActor, LarkSuiteProgressCardPlacement, ProviderConnects}
  alias SalixIM.LarkSuiteProgressCardView, as: View

  import SalixIM.Provider.Util, only: [str: 1]

  @task_supervisor SalixIM.LarkSuiteProgressCardTaskSupervisor
  @providers ~w(feishu lark)

  def enabled?, do: SystemsRuntime.get_env(:salix_im, :lark_suite_progress_card, true) != false

  @doc """
  Records one accepted Router input. Only a Feishu or Lark message of a
  person addressed to the bot starts a card. A group message reaches the
  Router without a mention only in a thread the Router answers in.
  """
  def record_inbound(group_id, metadata, source_id, agent_id, session_id, source_text) do
    if enabled?() and addressed?(metadata) and str(source_id) != "" and str(agent_id) != "" and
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

  # A message without words, such as one image, reads in the provider's
  # usual language.
  defp locale(text, provider) do
    cond do
      is_binary(text) and String.match?(text, ~r/[\p{L}]/u) -> View.locale(text)
      provider == "feishu" -> "zh"
      true -> "en"
    end
  end

  defp addressed?(%{"provider" => provider} = metadata) when provider in @providers do
    metadata["app_authored"] != true and str(metadata["chat_id"]) != "" and
      str(metadata["message_id"]) != "" and str(metadata["connect_id"]) != "" and
      (str(metadata["chat_type"]) == "p2p" or metadata["bot_mentioned"] == true or
         str(metadata["message_thread_id"]) != "")
  end

  defp addressed?(_metadata), do: false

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
