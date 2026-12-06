defmodule SalixIM.SlackStatusText do
  @moduledoc """
  The words a Slack thread status shows for an agent's Session Activity.

  `SalixAgent.SessionActivity` words a step for the agent's own surfaces, with
  tool names and wait reasons. A Slack thread shows only one of a few fixed
  phrases, never a tool name, a wait reason or an id. Both the Router's thread
  status (`SalixIM.SlackRouterStatusActor`) and a Worker's status in a Task
  thread (`SalixIM.SlackConversationStatus`) use these words.
  """

  @thinking "is thinking..."
  @working "is working on it..."
  @replying "is writing a reply..."
  @waiting "is still working on it..."
  @failed "ran into a problem"
  @queued "is queued..."

  @doc "Generic work: shown when the step may belong to another thread."
  @spec working() :: String.t()
  def working, do: @working

  @doc "A request for the bot that waits behind other work: names no other thread."
  @spec queued() :: String.t()
  def queued, do: @queued

  @doc """
  The phrase for an activity map (`"state"`, `"status"`, optional `"wait"`).
  Unknown steps read as generic work.
  """
  @spec phrase(map()) :: String.t()
  def phrase(%{"state" => "error"}), do: @failed
  def phrase(%{"wait" => wait}) when is_map(wait), do: @waiting
  def phrase(%{"status" => "is waiting" <> _rest}), do: @waiting
  def phrase(%{"status" => "is thinking..."}), do: @thinking
  def phrase(%{"status" => "is composing a message..."}), do: @replying
  def phrase(_activity), do: @working
end
