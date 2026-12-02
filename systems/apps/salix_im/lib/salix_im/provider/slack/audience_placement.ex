defmodule SalixIM.Provider.Slack.AudiencePlacement do
  @moduledoc "Classifies a Slack user against an installation's workspace and enterprise."

  alias SalixIM.Provider.Slack.API

  @table :salix_im_conversation_audience_slack_users
  @slots 4096
  @ttl_ms 60_000

  def create_table! do
    SystemsRuntime.ETS.new(@table, [:named_table, :public, :set, read_concurrency: true])
  end

  @spec classify_user(map(), map()) :: :internal | :external | :unknown
  def classify_user(connect, user) when is_map(connect) and is_map(user) do
    enterprise = user["enterprise_user"]

    pairs = [
      {connect["workspace_id"], user["team_id"]},
      {connect["enterprise_id"], if(is_map(enterprise), do: enterprise["enterprise_id"])}
    ]

    own_dimensions = Enum.filter(pairs, fn {ours, _theirs} -> id?(ours) end)

    cond do
      Enum.any?(~w(is_restricted is_ultra_restricted is_stranger), &(user[&1] == true)) ->
        :external

      user["deleted"] == true or user["is_invited_user"] == true ->
        :unknown

      Enum.any?(own_dimensions, fn {ours, theirs} -> ours == theirs end) ->
        :internal

      own_dimensions != [] and Enum.all?(own_dimensions, fn {_ours, theirs} -> id?(theirs) end) ->
        :external

      true ->
        :unknown
    end
  end

  def classify_user(_connect, _user), do: :unknown

  @doc false
  def lookup_user(connect, user_id, on_miss \\ &read_user/2) do
    key =
      {connect["tenant_id"], connect["group_id"], connect["connect_id"],
       connect["connect_generation"], connect["workspace_id"], connect["enterprise_id"], user_id}

    slot = :erlang.phash2(key, @slots)
    now = SystemsClock.monotonic_time(:millisecond)
    table = SystemsRuntime.ETS.whereis(@table)

    case cached(table, slot) do
      [{^slot, ^key, expires_at, placement}] when expires_at > now ->
        placement

      _miss ->
        placement = on_miss.(connect, user_id)

        # A collision only evicts the old entry. Keep conclusive users.info answers.
        if table != :undefined and placement in [:internal, :external] do
          SystemsRuntime.ETS.insert(table, {slot, key, now + @ttl_ms, placement})
        end

        placement
    end
  end

  @doc false
  def read_user(connect, user_id, opts \\ []) do
    case API.request_form(API.installation(connect), "users.info", [user: user_id], opts) do
      %{"user" => %{"id" => ^user_id} = user} -> classify_user(connect, user)
      _ -> :read_failed
    end
  rescue
    error in API.Error -> read_error(error)
  end

  @doc false
  def read_error(%API.Error{status: 429}), do: :rate_limited
  def read_error(%API.Error{message: "missing_scope"}), do: :scope_missing
  def read_error(%API.Error{status: 403}), do: :scope_missing
  def read_error(%API.Error{}), do: :read_failed

  defp id?(value), do: is_binary(value) and String.trim(value) != ""

  defp cached(:undefined, _slot), do: []
  defp cached(table, slot), do: SystemsRuntime.ETS.lookup(table, slot)
end
