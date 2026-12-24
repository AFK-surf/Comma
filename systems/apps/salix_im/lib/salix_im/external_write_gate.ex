defmodule SalixIM.ExternalWriteGate do
  @moduledoc """
  Deterministic outbound write gate for ordinary (non-Operator) CFT Swarms
  during automated or unaddressed turns (Loops, Schedules, unaddressed Group
  Triage, and `app_authored: true` bot/app forwards).
  """

  alias SalixIM.{OperatorAudience, Provider}
  alias SalixIM.Provider.Feishu.API, as: FeishuAPI
  alias SalixIM.Provider.Lark.API, as: LarkAPI
  alias SalixIM.Provider.Slack.API, as: SlackAPI
  alias SalixIM.Provider.Slack.AudiencePlacement
  alias SalixStore.ActingPerson

  @small_channel_member_limit 20
  @mpim_member_limit 1000
  @blocked_error "automated or unaddressed turn cannot post to an external/shared chat or external user without explicit human approval; notify an internal owner or ask for approval in an internal channel instead"

  @doc "Authorizes an outbound IM provider call in `SalixIM.Provider.call_external/6`."
  @spec authorize_outbound(map(), map(), String.t(), String.t(), map(), keyword()) ::
          :ok | {:error, String.t()}
  def authorize_outbound(scope, connect, provider, api, params, opts \\ [])
      when is_map(scope) and is_map(connect) and is_binary(provider) and is_binary(api) do
    params = if is_map(params), do: params, else: %{}
    ctx = Keyword.get(opts, :tool_context) || Provider.current_tool_context()

    cond do
      not automated_or_unaddressed?(ctx) -> :ok
      OperatorAudience.read_only_or_non_im_outbound?(provider, api, params) -> :ok
      true -> authorize_non_operator(scope, connect, provider, api, params, opts)
    end
  end

  defp authorize_non_operator(scope, connect, provider, api, params, opts) do
    case fetch_operator_status(scope, opts) do
      {:ok, true, _group} -> :ok
      {:ok, false, _group} -> authorize_targets(connect, provider, api, params, opts)
      {:error, _reason} -> {:error, @blocked_error}
    end
  end

  @doc false
  @spec automated_or_unaddressed?(term()) :: boolean()
  def automated_or_unaddressed?(ctx) when not is_map(ctx) or map_size(ctx) == 0, do: false

  def automated_or_unaddressed?(ctx) do
    loop_id = ctx["loop_id"] || ctx[:loop_id]

    if is_binary(loop_id) and String.trim(loop_id) != "" do
      true
    else
      case ActingPerson.get(ctx) do
        {kind, origin, source_id} when kind in [:person, :source] ->
          cond do
            automated_origin?(origin) ->
              true

            is_binary(source_id) and String.trim(source_id) != "" ->
              automated_source_id?(source_id)

            true ->
              automated_source_ids?(ctx) or automated_trusted_origins?(ctx)
          end

        _other ->
          automated_source_ids?(ctx) or automated_trusted_origins?(ctx)
      end
    end
  end

  defp automated_origin?(origin) when is_map(origin) do
    provider_ctx = origin["provider_context"]

    origin["app_authored"] in [true, "true"] or
      (is_map(provider_ctx) and provider_ctx["app_authored"] in [true, "true"]) or
      (is_map(provider_ctx) and provider_ctx["triage_contains_app"] in [true, "true"]) or
      (is_map(origin["task_schedule"]) and map_size(origin["task_schedule"]) > 0) or
      (is_map(origin["group_triage"]) and map_size(origin["group_triage"]) > 0) or
      origin["provider"] == "schedule"
  end

  defp automated_origin?(_origin), do: false

  defp automated_trusted_origins?(ctx) do
    (ctx["trusted_origins"] || ctx[:trusted_origins] || [])
    |> List.wrap()
    |> Enum.any?(&automated_origin?/1)
  end

  defp automated_source_ids?(ctx) do
    (ctx["source_message_ids"] || ctx[:source_message_ids] || [])
    |> List.wrap()
    |> Enum.any?(&automated_source_id?/1)
  end

  defp automated_source_id?(id) when is_binary(id) do
    t = String.trim(id)

    String.starts_with?(t, "loop:") or String.starts_with?(t, "schedule:") or
      String.starts_with?(t, "task-schedule:") or ActingPerson.group_triage_source_id?(t)
  end

  defp automated_source_id?(_id), do: false

  defp fetch_operator_status(scope, opts) do
    case Keyword.get(opts, :group) do
      %{} = group -> {:ok, OperatorAudience.operator_group_record?(group), group}
      _none -> OperatorAudience.fetch_group_operator_status(scope.group_id, scope.tenant_id)
    end
  end

  defp authorize_targets(connect, provider, api, params, opts) do
    case OperatorAudience.resolve_outbound_targets(connect, provider, api, params, opts) do
      :allow_no_target ->
        :ok

      {:ok, [_ | _] = targets} ->
        if Enum.all?(targets, &target_internal?(connect, provider, &1, opts)),
          do: :ok,
          else: {:error, @blocked_error}

      _denied ->
        {:error, @blocked_error}
    end
  end

  defp target_internal?(connect, "slack", {:slack_user, user_id}, opts),
    do: slack_user_internal?(connect, user_id, opts)

  defp target_internal?(connect, "slack", {:channel, channel_id}, opts),
    do: slack_channel_internal?(connect, channel_id, opts)

  defp target_internal?(connect, provider, {:chat, chat_id}, opts)
       when provider in ["feishu", "lark"],
       do: lark_chat_internal?(provider, connect, chat_id, opts)

  defp target_internal?(connect, provider, {:person, id_type, id}, opts)
       when provider in ["feishu", "lark"],
       do: OperatorAudience.classify_lark_person(connect, id_type, id, opts) == :internal_only

  defp target_internal?(_connect, _provider, _target, _opts), do: false

  defp slack_user_internal?(connect, user_id, opts) when is_binary(user_id) do
    trimmed = String.trim(user_id)
    lookup = Keyword.get(opts, :lookup_user, &AudiencePlacement.lookup_user(connect, &1))
    trimmed != "" and lookup.(trimmed) == :internal
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp slack_user_internal?(_connect, _user_id, _opts), do: false

  defp slack_channel_internal?(connect, channel_id, opts) do
    fetch = Keyword.get(opts, :fetch_channel, fn -> fetch_slack_channel(connect, channel_id) end)

    case fetch.() do
      %{"id" => _} = ch ->
        cond do
          Enum.any?(~w(is_ext_shared is_shared is_org_shared), &(ch[&1] == true)) ->
            false

          ch["is_im"] == true ->
            slack_user_internal?(connect, ch["user"], opts)

          ch["is_mpim"] == true ->
            case fetch_slack_members(connect, channel_id, @mpim_member_limit, opts) do
              {:ok, [_ | _] = ms} -> Enum.all?(ms, &slack_user_internal?(connect, &1, opts))
              _ -> false
            end

          ch["is_channel"] == true or ch["is_group"] == true ->
            slack_regular_channel_internal?(connect, channel_id, ch, opts)

          true ->
            false
        end

      _ ->
        false
    end
  end

  defp slack_regular_channel_internal?(connect, channel_id, channel, opts) do
    if is_integer(channel["num_members"]) and
         channel["num_members"] > @small_channel_member_limit do
      true
    else
      case fetch_slack_members(connect, channel_id, @small_channel_member_limit + 1, opts) do
        :incomplete -> true
        {:ok, m} when is_list(m) and length(m) > @small_channel_member_limit -> true
        {:ok, [_ | _] = ms} -> Enum.all?(ms, &slack_user_internal?(connect, &1, opts))
        _ -> false
      end
    end
  end

  defp fetch_slack_channel(connect, channel_id) do
    connect |> SlackAPI.installation() |> SlackAPI.conversation_info(channel_id)
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp fetch_slack_members(connect, channel_id, limit, opts) do
    case Keyword.get(opts, :fetch_members) do
      fun when is_function(fun, 0) ->
        fun.()

      fun when is_function(fun, 1) ->
        fun.(limit)

      nil ->
        SlackAPI.conversation_members_complete(SlackAPI.installation(connect), channel_id, limit)
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp lark_chat_internal?(provider, connect, chat_id, opts) do
    api = if provider == "feishu", do: FeishuAPI, else: LarkAPI

    fetch =
      Keyword.get(opts, :fetch_chat, fn ->
        api.get(connect, "/im/v1/chats/#{URI.encode(chat_id)}", %{})
      end)

    match?({:ok, %{"external" => false}}, fetch.())
  rescue
    _ -> false
  catch
    _, _ -> false
  end
end
