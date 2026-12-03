defmodule SalixIM.TaskLatestText do
  @moduledoc """
  `latest_agent_text` of a Task: the text of its latest Agent Message, the
  Worker's reply or the Router's brief or request, as the one-line excerpt
  `SalixIM.ReplyPreview` makes of a Message. A list shows it as the second
  line of the Task.
  """

  alias SalixIM.ReplyPreview

  @field "latest_agent_text"

  @doc """
  The Task after `message` is appended to it. An Agent Message that shows
  text sets the value, as the Task's transcript shows it: a handoff from one
  Worker to another Worker too. Each other Message keeps it: one that shows no
  text (milestones, files, hidden context), the mail follow-up prompt, and a
  Message from a person or from the system.
  """
  @spec project(map(), map()) :: map()
  def project(%{"kind" => "agent_task"} = conversation, message) when is_map(message) do
    put(conversation, excerpt(message) || current(conversation))
  end

  def project(conversation, _message), do: conversation

  @doc "The Conversation with the value its Task has now, for a read."
  @spec put(map()) :: map()
  def put(conversation) when is_map(conversation), do: put(conversation, current(conversation))

  defp put(conversation, text) when is_binary(text), do: Map.put(conversation, @field, text)
  defp put(conversation, nil), do: conversation

  # A Task whose latest Agent Message came before Salix kept the value has the
  # reply of its Task Feed round. `project/2` keeps that reply on the Task
  # before a new round starts without it.
  defp current(%{@field => text}) when is_binary(text) and text != "", do: text

  defp current(%{"_task_feed_cluster" => %{"last_outcome" => %{"text" => text}}})
       when is_binary(text) and text != "",
       do: text

  defp current(_conversation), do: nil

  # The mail follow-up prompt (`task_mail_followup`) has the Router's name, but
  # Salix writes it to make the Worker continue. It is no Agent's words.
  defp excerpt(%{"actor_type" => "agent"} = message) do
    with true <- message["kind"] in [nil, "message"],
         false <- get_in(message, ["metadata", "message_type"]) == "task_mail_followup",
         %{"text" => text} when is_binary(text) and text != "" <-
           ReplyPreview.build_preview(message, "agent_task") do
      text
    else
      _other -> nil
    end
  end

  defp excerpt(_message), do: nil
end
