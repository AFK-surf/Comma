defmodule SalixIM.Ports.FeishuUserAccounts do
  @moduledoc """
  Outbound port for the Feishu people who signed in for a Group: the Group's
  OAuth Bindings of provider `feishu` (`SalixStore.OAuth.Adapters.Feishu`). A
  Feishu connect's bot finds and reads as one of them what that person may see
  (`SalixIM.Provider.Feishu.Meetings`).

  `acting` says who the read is for: the tool call's `"trusted_origin"`
  and the `"connect_id"` and `"group_id"` of the connect it reads through.
  A sign-in that belongs to one person (an `"owner"`: their own sign-in in a
  chat, or a member's own, alias `feishu-member`) is listed and resolved only
  for a read that acts for them; an empty `acting` acts for nobody. A read of
  one member's own calendar for the members' calendar carries
  `"member_calendar" => true` (the team calendar never uses a person's own
  sign-in), and a Group under strict Swarm governance shares its lead's
  sign-in (`Salix.Bindings.IMUserAccounts`).

  `member_connect?/1` says whether the Group has a member's own sign-in made
  with the organization's Feishu OAuth app (a Team Workspace without a bot):
  `SalixIM.Provider` then derives the member connect `feishu-member` from it.
  """

  @typedoc "One signed-in person: the binding alias, the Feishu open_id, name and status."
  @type account :: %{required(String.t()) => String.t()}

  @typedoc "Who a read acts for, and the connect and Group it reads through."
  @type acting :: %{optional(String.t()) => term()}

  @callback list(group_id :: String.t(), acting()) :: {:ok, [account()]} | {:error, term()}
  @callback access_token(agent_id :: String.t(), alias :: String.t(), acting()) ::
              {:ok, String.t()} | {:error, term()}
  @callback member_connect?(group_id :: String.t()) :: boolean()
  @callback member_connect_status(group_id :: String.t()) :: {:ok, boolean()} | {:error, term()}

  @optional_callbacks member_connect?: 1, member_connect_status: 1

  @spec list(String.t(), acting()) :: {:ok, [account()]} | {:error, term()}
  def list(group_id, acting \\ %{}), do: impl().list(group_id, acting)

  @spec access_token(String.t(), String.t(), acting()) :: {:ok, String.t()} | {:error, term()}
  def access_token(agent_id, alias_name, acting \\ %{}),
    do: impl().access_token(agent_id, alias_name, acting)

  @doc "Whether the Group has a member's own sign-in with the organization's app."
  @spec member_connect?(String.t()) :: boolean()
  def member_connect?(group_id) when is_binary(group_id) do
    mod = impl()

    SystemsRuntime.Proc.ensure_loaded?(mod) and function_exported?(mod, :member_connect?, 1) and
      mod.member_connect?(group_id) == true
  end

  def member_connect?(_group_id), do: false

  @doc "Honest status variant of `member_connect?/1` that surfaces read errors."
  @spec member_connect_status(String.t()) :: {:ok, boolean()} | {:error, term()}
  def member_connect_status(group_id) when is_binary(group_id) do
    mod = impl()

    cond do
      SystemsRuntime.Proc.ensure_loaded?(mod) and
          function_exported?(mod, :member_connect_status, 1) ->
        mod.member_connect_status(group_id)

      true ->
        {:ok, member_connect?(group_id)}
    end
  end

  def member_connect_status(_group_id), do: {:ok, false}

  defp impl,
    do: SystemsRuntime.get_env(:salix_im, :feishu_user_accounts_mod, __MODULE__.Unconfigured)

  defmodule Unconfigured do
    @moduledoc false
    @behaviour SalixIM.Ports.FeishuUserAccounts

    @impl true
    def list(_group_id, _acting), do: {:ok, []}

    @impl true
    def access_token(_agent_id, _alias, _acting), do: {:error, :not_found}
  end
end
