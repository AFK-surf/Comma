defmodule SalixIM.TaskRequesterRefs do
  @moduledoc """
  The Task conversation `source_refs` keys that say whose Task it is.

  `ifc_requester` is the person whose Task it is, encoded
  (`SalixAgent.Principal`), whom its sandbox's station acts for; the key keeps
  its stored name. `origin_chat` is the chat the Task was asked for in
  (provider, connect, scope and chat type, or the internal Conversation),
  which cross-Group search reads. Both are written once, server-side, by the
  operation that creates the Task. Declaring them protected keeps the generic
  conversation API, and therefore any agent, from introducing, changing or
  removing them.
  """

  @swarm_billing_key "cft_swarm_request_bft_user_id"

  def protected_source_ref_keys, do: ["ifc_requester", "origin_chat", @swarm_billing_key]

  def bind_swarm_request(attrs, trusted_context) do
    refs = attrs["source_refs"] || %{}

    with :ok <- validate_swarm_request_update(%{}, refs),
         false <- Enum.any?(Map.keys(refs), &(to_string(&1) == @swarm_billing_key)) do
      case trusted_context do
        %{swarm_task_request_id: "srq_" <> _ = id, bft_user_id: user} when is_binary(user) ->
          # The CFT port supplies these fields after live membership authorization.
          refs = Map.merge(refs, %{"task_request_id" => id, @swarm_billing_key => user})
          {:ok, Map.put(attrs, "source_refs", refs)}

        _ ->
          {:ok, attrs}
      end
    else
      true -> {:error, {:bad_request, "Swarm request billing is product-owned"}}
      {:error, _} = error -> error
    end
  end

  # Other Task request sources keep their existing contract. A Swarm request
  # belongs to exactly one Task and generic writes cannot supply its reference.
  def validate_swarm_request_update(current, requested)
      when is_map(current) and is_map(requested) do
    old = current["task_request_id"] || current[:task_request_id]
    new = requested["task_request_id"] || requested[:task_request_id]

    if (swarm_request?(old) or swarm_request?(new)) and old != new,
      do: {:error, {:bad_request, "Swarm request reference is product-owned"}},
      else: :ok
  end

  def validate_swarm_request_update(_current, _requested),
    do: {:error, {:bad_request, "source_refs must be an object"}}

  defp swarm_request?("srq_" <> _), do: true
  defp swarm_request?(_), do: false

  def swarm_request_bft_user_id(%{
        "source_refs" => %{"task_request_id" => "srq_" <> _, @swarm_billing_key => user}
      })
      when is_binary(user), do: user

  def swarm_request_bft_user_id(_), do: nil
end
