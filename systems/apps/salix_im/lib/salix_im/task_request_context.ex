defmodule SalixIM.TaskRequestContext do
  @moduledoc """
  Provenance, command-principal mapping, and perspective context for a Task
  created by accepting a Task Request (`source_refs.task_request` /
  `metadata.task_request`).

  When a workspace owner accepts another person's Task Request unchanged, the
  initial Message (`seq == 1`) is authored by the requester (`sender_user_id`,
  `sender_name`) so both clients and agents see the real speaker, while command
  authority (`principal_subject_id/1`) stays bound to the accepting workspace
  owner (`owner_user_id`) and fails closed (`nil`) if owner identity is absent.
  """

  @delivery_fields ~w(id sender_name own_request cft_personal content_edited)

  @doc """
  Extracts bounded Task Request provenance from `conversation` for `agent_task`
  delivery records, deriving `"own_request"` from `sender_user_id == owner_user_id`
  when not already set.
  """
  @spec from_conversation(map()) :: map() | nil
  def from_conversation(
        %{
          "kind" => "agent_task",
          "metadata" => %{"task_request" => %{} = request}
        } = conversation
      )
      when map_size(request) > 0 do
    sender_id =
      get_in(conversation, ["source_refs", "task_request", "sender_user_id"]) ||
        request["sender_user_id"]

    own_request =
      cond do
        is_boolean(request["own_request"]) ->
          request["own_request"]

        is_binary(conversation["owner_user_id"]) and is_binary(sender_id) ->
          sender_id == conversation["owner_user_id"]

        true ->
          nil
      end

    request
    |> Map.take(@delivery_fields)
    |> then(fn trimmed ->
      if is_boolean(own_request), do: Map.put(trimmed, "own_request", own_request), else: trimmed
    end)
  end

  def from_conversation(_conversation), do: nil

  @doc """
  The `subject_id` used to seal `principal_ref` for a delivery record.

  On the initial accepted Task Request message (`seq == 1`) authored by the
  immutable `conversation_source_refs.task_request.sender_user_id`, command
  authority binds to `conversation_owner_user_id`. If `conversation_owner_user_id`
  is missing (for example on a legacy rebuild or cross-version rollout), this
  fails closed to `nil` (`integrity: data`) rather than sealing the requester's
  user id as command authority in the owner's workspace.
  """
  @spec principal_subject_id(map()) :: term()
  def principal_subject_id(
        %{
          "conversation_kind" => "agent_task",
          "source_actor_type" => "user",
          "message_seq" => 1,
          "source_user_id" => sender_id,
          "conversation_source_refs" => %{"task_request" => %{"sender_user_id" => sender_id}}
        } = rec
      )
      when is_binary(sender_id) and sender_id != "" do
    case rec["conversation_owner_user_id"] do
      owner_id when is_binary(owner_id) and owner_id != "" -> owner_id
      _missing -> nil
    end
  end

  def principal_subject_id(rec), do: rec["source_user_id"]

  @doc """
  Source-context guidance for an internal Worker (`seq == 1`) or Delegator
  delivery record.
  """
  @spec content(map()) :: String.t()
  def content(%{
        "conversation_kind" => "agent_task",
        "participant_role_label" => "worker",
        "message_seq" => 1,
        "conversation_task_request" => %{} = request
      })
      when map_size(request) > 0 do
    guidance(request)
  end

  def content(%{
        "conversation_kind" => "agent_task",
        "participant_role_label" => "delegator",
        "conversation_task_request" => %{} = request
      })
      when map_size(request) > 0 do
    guidance(request)
  end

  def content(_record), do: ""

  @doc """
  Perspective guidance attached to the initial Message (`seq == 1`) of a
  Station or Sandbox Task created from a Task Request.
  """
  @spec station_message_guidance(map(), map()) :: String.t()
  def station_message_guidance(%{"seq" => 1}, %{"kind" => "agent_task"} = conversation) do
    case from_conversation(conversation) do
      %{} = request -> guidance(request)
      nil -> ""
    end
  end

  def station_message_guidance(_message, _conversation), do: ""

  @doc false
  @spec guidance(map()) :: String.t()
  def guidance(%{"own_request" => true}) do
    "This Task comes from a Task request the owner of this workspace sent from a chat app."
  end

  def guidance(%{"content_edited" => true} = request) do
    sender = formatted_sender(request["sender_name"])

    "This Task comes from a Task request sent by #{sender} to the owner of this workspace, " <>
      "whose wording was edited by the workspace owner before starting the Task."
  end

  def guidance(%{} = request) do
    sender = formatted_sender(request["sender_name"])

    "This Task comes from a Task request sent by #{sender} to the owner of this workspace. " <>
      "The initial request was written from #{sender}'s perspective addressed to this workspace's owner: " <>
      "references to the recipient (such as \"you\", \"he/she/they\", or \"他/她/你/对方\") refer to this workspace's owner, " <>
      "and first-person references (\"I/me/my\", \"我\") in the request refer to #{sender}."
  end

  defp formatted_sender(name) do
    case sanitize_sender_name(name) do
      nil -> "another person"
      cleaned -> Jason.encode!(cleaned)
    end
  end

  defp sanitize_sender_name(value) when is_binary(value) do
    cleaned =
      value
      |> String.replace(~r/[\r\n\t]+/u, " ")
      |> String.trim()
      |> String.slice(0, 120)

    if cleaned != "", do: cleaned, else: nil
  end

  defp sanitize_sender_name(_value), do: nil
end
