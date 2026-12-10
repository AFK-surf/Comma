defmodule SalixIM.WorkDevice do
  @moduledoc """
  The computer a person chose for a Task in Comma's cloud
  (`source_refs.work_device`, `%{"device_id", "name"}`), set when the Task is
  made from the New task window (`CommaWeb.WindowTasks`). Its Worker does the
  Task's local work there through its device tools. It names a default
  computer, not a permission: device access stays the Group's.

  Product-owned: a generic create or update cannot add, change or remove it.
  """

  @key "work_device"

  def protected_source_ref_keys, do: [@key]

  @doc "`source_refs` with the work device put in, or unchanged without one."
  def put(source_refs, %{"device_id" => id, "name" => name})
      when is_binary(id) and id != "" do
    name = if is_binary(name) and name != "", do: name, else: id
    Map.put(source_refs, @key, %{"device_id" => id, "name" => name})
  end

  def put(source_refs, _none), do: source_refs

  @doc "The Inbound message source line a Task's Worker reads, or none."
  def context_lines(%{"participant_role_label" => "worker"} = rec) do
    case get_in(rec, ["conversation_source_refs", @key]) do
      %{"device_id" => id, "name" => name} when is_binary(id) ->
        ["- work_device: " <> Jason.encode!(%{"device_id" => id, "name" => name})]

      _ ->
        []
    end
  end

  def context_lines(_rec), do: []
end
