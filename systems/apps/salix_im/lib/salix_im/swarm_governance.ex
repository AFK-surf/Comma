defmodule SalixIM.SwarmGovernance do
  @moduledoc """
  The Feishu and Lark side of a CFT organization's strict Swarm governance
  (the Group's `strict_governance`, read through `SalixAgent.SwarmGovernance`):
  only a lead brings the bot into a chat.

    * A chat a person who is not a lead brought the bot into is blocked
      (`block/3`, by `SalixIM.LarkChatJoin`): `SalixIM.LarkSuiteInboundGate`
      denies its events (messages, card presses), whoever acts, so nothing
      from it is mirrored, triaged or reaches the Router. A lead adding the bot to it
      again unblocks it (`unblock/2`). The record stays when the bot leaves.
    * The bot joins or makes a chat on its own (`join_chat`, `create_chat`)
      only for a turn that acts for a lead (`authorize_tool/2`).

  A Group without `strict_governance: true` is unaffected.
  """

  alias SalixAgent.SwarmGovernance
  alias SalixStore.{CasRecord, Keys, S3}

  @bot_join_apis ~w(feishu.join_chat feishu.create_chat lark.join_chat lark.create_chat)

  @doc "Blocks the chat `chat_id` of `connect`: a non-lead brought the bot in."
  @spec block(map(), String.t(), String.t()) :: :ok | {:error, term()}
  def block(connect, chat_id, operator_open_id) do
    record = %{
      "connect_id" => connect["connect_id"],
      "chat_id" => chat_id,
      "added_by_open_id" => operator_open_id,
      "blocked_at" => SystemsClock.system_time(:millisecond)
    }

    case S3.put(key(connect, chat_id), Jason.encode!(record)) do
      {:ok, _result} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "Unblocks the chat: a lead brought the bot in."
  @spec unblock(map(), String.t()) :: :ok | {:error, term()}
  def unblock(connect, chat_id) do
    case S3.delete(key(connect, chat_id)) do
      {:error, :not_found} -> :ok
      {:error, _reason} = error -> error
      _deleted -> :ok
    end
  end

  @doc """
  For a mirror backfill pass of `connect`: a function that tells whether a
  chat is blocked (always `false` outside strict governance, with no read),
  or `{:error, reason}` when the Group cannot be read. A blocked chat's
  history is neither read nor kept.
  """
  @spec backfill_blocked(map()) ::
          {:ok, (String.t() -> boolean() | {:error, term()})} | {:error, term()}
  def backfill_blocked(connect) do
    case SalixIM.GroupDirectory.get_group(text(connect["group_id"])) do
      {:ok, group} ->
        if SwarmGovernance.strict?(group),
          do: {:ok, &blocked?(connect, text(&1))},
          else: {:ok, fn _chat_id -> false end}

      {:error, :not_found} ->
        {:ok, fn _chat_id -> false end}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Whether the chat is blocked; `{:error, reason}` when that cannot be read."
  @spec blocked?(map(), String.t()) :: boolean() | {:error, term()}
  def blocked?(_connect, ""), do: false

  def blocked?(connect, chat_id) do
    case CasRecord.get(key(connect, chat_id)) do
      {:ok, _record} -> true
      {:error, :not_found} -> false
      {:error, _reason} = error -> error
    end
  end

  @doc """
  `:ok` unless `api` makes the bot join or make a chat for a turn that does not
  act for one of the Group's leads, under strict governance. A Group that
  cannot be read refuses.
  """
  @spec authorize_tool(map(), String.t()) :: :ok | {:error, String.t()}
  def authorize_tool(connect, api) when api in @bot_join_apis do
    case SalixIM.GroupDirectory.get_group(text(connect["group_id"])) do
      {:ok, group} ->
        origin = SalixIM.Provider.current_tool_context()["trusted_origin"]

        if not SwarmGovernance.strict?(group) or
             SwarmGovernance.lead?(
               group,
               SwarmGovernance.requester_key(%{trusted_origin: origin})
             ),
           do: :ok,
           else:
             {:error,
              "In this Agent Swarm only its lead brings the bot into a chat. Nothing was done. Tell the person to ask the Agent Swarm's lead."}

      {:error, :not_found} ->
        :ok

      {:error, _reason} ->
        {:error, "who may bring the bot into a chat could not be read just now; try again"}
    end
  end

  def authorize_tool(_connect, _api), do: :ok

  defp key(connect, chat_id),
    do:
      Keys.ctl_governance_blocked_chat(
        text(connect["group_id"]),
        text(connect["connect_id"]),
        chat_id
      )

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
