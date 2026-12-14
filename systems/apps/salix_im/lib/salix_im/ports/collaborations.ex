defmodule SalixIM.Ports.Collaborations do
  @moduledoc """
  Shared tasks (`Comma.Collaborations`, in the product), as Salix IM reaches
  their owner from the Router chat. Salix cannot depend on the product, so the
  product sets the module that implements this behaviour at start
  (`config :salix_im, :collaborations`). Without it, `start_from_router/5`
  answers `{:error, :collaborations_unavailable}`.

  `start_from_router/5` starts a shared task of `user_id` with `people` (user
  ids of their People) and its first message `content`, as they asked in the
  Router chat of `group_id`. The product checks that the person is the Group's
  Workspace owner and that each person is one of their People; `key` makes a
  second start the first one.

  `list_for_router/2` lists the Tasks together of `user_id` that the Router of
  their own Workspace Group `group_id` may know of, as metadata only (ids, role,
  membership, status, how many people, when): never a title or what is said in
  one. Each lives in its own router-less Group, so the Group's own Task list
  never holds it. Without the product, or for anyone but the Workspace's owner,
  it is `[]`.
  """

  @callback start_from_router(
              group_id :: String.t(),
              user_id :: String.t(),
              people :: [String.t()],
              content :: String.t(),
              key :: String.t()
            ) :: {:ok, %{String.t() => term()}} | {:error, term()}

  @callback list_for_router(group_id :: String.t(), user_id :: String.t()) :: [
              %{String.t() => term()}
            ]

  @optional_callbacks list_for_router: 2

  def start_from_router(group_id, user_id, people, content, key) do
    case SystemsRuntime.get_env(:salix_im, :collaborations) do
      nil -> {:error, :collaborations_unavailable}
      module -> module.start_from_router(group_id, user_id, people, content, key)
    end
  end

  def list_for_router(group_id, user_id)
      when is_binary(group_id) and group_id != "" and is_binary(user_id) and user_id != "" do
    case SystemsRuntime.get_env(:salix_im, :collaborations) do
      nil ->
        []

      module ->
        SystemsRuntime.Proc.ensure_loaded?(module)

        if function_exported?(module, :list_for_router, 2),
          do: module.list_for_router(group_id, user_id),
          else: []
    end
  end

  def list_for_router(_group_id, _user_id), do: []
end
