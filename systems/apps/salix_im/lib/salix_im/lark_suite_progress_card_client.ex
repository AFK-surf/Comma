defmodule SalixIM.LarkSuiteProgressCardClient do
  @moduledoc """
  Card writes of `SalixIM.LarkSuiteProgressCardActor` through the runtime card
  calls of `SalixIM.Provider.Feishu` and `SalixIM.Provider.Lark`.

  Every write reads the connect and the Group again, so a disabled or removed
  connect, or a Group whose Router is no longer `target["agent_id"]`, stops
  the card. Results:

    * `{:error, :retry}`: rate limited, or the outcome is unknown. A post is
      sent again with the same `uuid`.
    * `{:error, :gone}`: the card was recalled, deleted or is too old.
    * `{:error, :failed}`: any other rejection.
  """

  alias SalixIM.{GroupDirectory, ProviderConnects}
  alias SalixIM.Provider.{Feishu, Lark}

  import SalixIM.Provider.Util, only: [str: 1]

  @callback post(map(), map(), map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  @callback patch(map(), String.t(), map()) :: :ok | {:error, term()}
  @callback delete(map(), String.t()) :: :ok | {:error, term()}
  @callback react(map(), String.t()) :: {:ok, String.t()} | {:error, term()}
  @callback unreact(map(), String.t(), String.t()) :: :ok | {:error, term()}

  @card_gone_codes ~w(230011 230031 230110)
  @rate_limit_codes ~w(230020 99991400)

  def post(target, reply, card, uuid) do
    with {:ok, connect, module} <- connect(target) do
      case module.reply_card(
             connect,
             str(reply["message_id"]),
             card,
             uuid,
             reply["thread"] == true
           ) do
        {:ok, %{"message_id" => message_id} = sent}
        when is_binary(message_id) and message_id != "" ->
          if str(sent["chat_id"]) in ["", target["chat_id"]],
            do: {:ok, message_id},
            else: {:error, :failed}

        {:ok, _sent} ->
          {:error, :retry}

        {:error, reason} ->
          {:error, classify(reason, product(target))}
      end
    end
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  def patch(target, card_id, card) do
    with {:ok, connect, module} <- connect(target) do
      case module.update_card(connect, card_id, card) do
        {:ok, _response} -> :ok
        {:error, reason} -> {:error, classify(reason, product(target))}
      end
    end
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  def delete(target, card_id) do
    with {:ok, connect, module} <- connect(target) do
      case module.delete_card(connect, card_id) do
        {:ok, _response} -> :ok
        {:error, reason} -> {:error, classify(reason, product(target))}
      end
    end
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  @doc "Adds the receipt reaction to a request (`SalixIM.LarkMessageAck.add/3`)."
  def react(target, message_id) do
    with {:ok, connect, _module} <- connect(target) do
      case SalixIM.LarkMessageAck.add(provider(target), connect, message_id) do
        {:ok, reaction_id} -> {:ok, reaction_id}
        {:error, _reason} -> {:error, :failed}
      end
    end
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  @doc "Removes the receipt reaction that `react/2` added (`SalixIM.LarkMessageAck.remove/4`)."
  def unreact(target, message_id, reaction_id) do
    with {:ok, connect, _module} <- connect(target) do
      case SalixIM.LarkMessageAck.remove(provider(target), connect, message_id, reaction_id) do
        :ok -> :ok
        {:error, _reason} -> {:error, :failed}
      end
    end
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  defp provider(%{"provider" => "lark"}), do: :lark
  defp provider(_feishu), do: :feishu

  defp connect(target) do
    agent_id = str(target["agent_id"])

    with true <- agent_id != "",
         {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             target["group_id"],
             target["connect_id"],
             target["provider"]
           ),
         {:ok, %{"router_agent_id" => ^agent_id} = group} <-
           GroupDirectory.get_group(target["group_id"]),
         :ok <- authorize_operator_target(group, connect, target) do
      {:ok, connect, module(target)}
    else
      _ -> {:error, :failed}
    end
  end

  defp authorize_operator_target(group, connect, target) do
    if SalixIM.OperatorAudience.operator_group_record?(group) do
      case SalixIM.OperatorAudience.classify_conversation(connect, str(target["chat_id"])) do
        :internal_only -> :ok
        _other -> {:error, :failed}
      end
    else
      :ok
    end
  end

  defp module(%{"provider" => "lark"}), do: Lark
  defp module(_feishu), do: Feishu

  defp product(%{"provider" => "lark"}), do: "Lark"
  defp product(_feishu), do: "Feishu"

  defp classify(reason, product) do
    text = if is_binary(reason), do: reason, else: inspect(reason)

    code? = fn codes ->
      Enum.any?(codes, &String.contains?(text, "#{product} API error #{&1} "))
    end

    cond do
      String.contains?(text, "write outcome unknown") -> :retry
      String.contains?(text, "#{product} HTTP 429") -> :retry
      code?.(@rate_limit_codes) -> :retry
      code?.(@card_gone_codes) -> :gone
      true -> :failed
    end
  end
end
