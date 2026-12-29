defmodule BridgeForTeams.SlackOnboardingReport do
  @moduledoc """
  BridgeForTeams context entrypoint for triggering a bounded, non-templated,
  Slack onboarding Router activation (`SalixIM.SlackOnboardingReport.trigger/3`)
  targeting a pre-verified internal human Slack DM recipient (no channel fallback).

  Validates request parameter types strictly before calling Salix over `:erpc`
  by module name at runtime (no compile-time Salix dependency) and normalizes
  mixed-version `:undef`, `:noconnection`, and `:timeout` failures to
  `{:error, :unavailable}`.
  """

  alias BridgeForTeams.Salix.Nodes
  alias BridgeForTeams.Schema.{Project, User}

  @salix_module SalixIM.SlackOnboardingReport
  @erpc_timeout 15_000
  @max_channels 2
  @slack_channel_id_regex ~r/\A[CG][A-Z0-9]{2,30}\z/
  @report_id_regex ~r/\A[A-Za-z0-9._-]{1,64}\z/

  @doc """
  Triggers a Slack onboarding Router activation targeting a verified Slack DM
  recipient for 1-2 selected
  channels on `project`. Defaults `recipient_email` to `user.email` when
  neither `recipient_user_id` nor `recipient_email` is supplied in `params`.
  """
  @spec trigger(Project.t(), User.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def trigger(project, user, params, opts \\ [])

  def trigger(%Project{archived_at: archived_at}, _user, _params, _opts)
      when not is_nil(archived_at),
      do: {:error, :project_archived}

  def trigger(%Project{salix_group_id: group_id} = project, %User{} = user, params, opts)
      when is_binary(group_id) and group_id != "" and is_map(params) and is_list(opts) do
    with {:ok, connect_id} <- parse_required_string(params, "connect_id", :missing_connect_id),
         {:ok, channel_ids} <- parse_channel_ids(params),
         {:ok, recipient_user_id} <-
           parse_optional_string(params, "recipient_user_id", :invalid_recipient),
         {:ok, recipient_email} <-
           parse_optional_string(params, "recipient_email", :invalid_recipient),
         {:ok, report_id} <- parse_optional_report_id(params) do
      connect_ref = %{"group_id" => group_id, "connect_id" => connect_id}

      trigger_params =
        build_trigger_params(channel_ids, recipient_user_id, recipient_email, report_id, user)

      case Keyword.get(opts, :salix_trigger) do
        fun when is_function(fun, 2) ->
          fun.(connect_ref, trigger_params)

        _ ->
          rpc_trigger(project.id, connect_ref, trigger_params)
      end
    end
  end

  def trigger(_project, _user, _params, _opts), do: {:error, :invalid_request}

  defp build_trigger_params(channel_ids, recipient_user_id, recipient_email, report_id, user) do
    base =
      %{"channel_ids" => channel_ids}
      |> maybe_put("report_id", report_id)

    cond do
      is_binary(recipient_user_id) ->
        Map.put(base, "recipient_user_id", recipient_user_id)

      is_binary(recipient_email) ->
        Map.put(base, "recipient_email", recipient_email)

      is_binary(user.email) and String.trim(user.email) != "" ->
        Map.put(base, "recipient_email", String.trim(user.email))

      true ->
        base
    end
  end

  defp parse_required_string(params, key, error_atom) do
    case Map.get(params, key) do
      val when is_binary(val) ->
        case String.trim(val) do
          "" -> {:error, error_atom}
          trimmed -> {:ok, trimmed}
        end

      _other ->
        {:error, error_atom}
    end
  end

  defp parse_optional_string(params, key, error_atom) do
    case Map.fetch(params, key) do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, val} when is_binary(val) -> {:ok, presence(String.trim(val))}
      {:ok, _non_binary} -> {:error, error_atom}
    end
  end

  defp parse_optional_report_id(params) do
    case Map.fetch(params, "report_id") do
      :error ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, value} when is_binary(value) ->
        if Regex.match?(@report_id_regex, value),
          do: {:ok, value},
          else: {:error, :invalid_report_id}

      {:ok, _non_binary} ->
        {:error, :invalid_report_id}
    end
  end

  defp parse_channel_ids(%{"channel_ids" => raw}) when is_list(raw) do
    if Enum.all?(raw, &is_binary/1) do
      cleaned = raw |> Enum.map(&String.trim/1) |> Enum.uniq()

      cond do
        cleaned == [] ->
          {:error, :invalid_channels}

        length(cleaned) > @max_channels ->
          {:error, :too_many_channels}

        not Enum.all?(cleaned, &Regex.match?(@slack_channel_id_regex, &1)) ->
          {:error, :invalid_channels}

        true ->
          {:ok, cleaned}
      end
    else
      {:error, :invalid_channels}
    end
  end

  defp parse_channel_ids(_params), do: {:error, :invalid_channels}

  defp rpc_trigger(hint, connect_ref, trigger_params) do
    with {:ok, node} <- Nodes.pick(hint) do
      try do
        :erpc.call(node, @salix_module, :trigger, [connect_ref, trigger_params], @erpc_timeout)
      catch
        :error, {:erpc, :noconnection} -> {:error, :unavailable}
        :error, {:erpc, :timeout} -> {:error, :unavailable}
        :error, {:exception, :undef, _stack} -> {:error, :unavailable}
        :error, :undef -> {:error, :unavailable}
        _kind, _reason -> {:error, :unavailable}
      end
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp presence(""), do: nil
  defp presence(value), do: value
end
