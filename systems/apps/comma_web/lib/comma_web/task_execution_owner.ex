defmodule CommaWeb.TaskExecutionOwner do
  @moduledoc false

  def authorize_owner(group_id, user_id) do
    case Comma.Workspaces.authorize_group(%{"id" => user_id}, nil, group_id) do
      {:ok, _workspace} -> :ok
      _ -> {:error, :task_execution_owner_invalid}
    end
  end
end
