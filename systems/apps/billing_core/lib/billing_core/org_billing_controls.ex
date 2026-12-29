defmodule BillingCore.OrgBillingControls do
  @moduledoc "Spend limits and alert settings on an existing organization credit pool."

  alias BillingCore.TeamWorkspacePools
  alias Ecto.Adapters.SQL

  @fields ~w(daily_spend_cap_credits monthly_spend_cap_credits alert_thresholds_pct alert_channels alert_targets)
  @channels ~w(email slack feishu lark)
  @target_ids ~w(slack_channel_id feishu_chat_id lark_chat_id slack_connect_id feishu_connect_id lark_connect_id)
  @project_ids ~w(slack_project_id feishu_project_id lark_project_id)
  @max_cap 9_223_372_036_854_775_807
  @default_status %{
    daily_spend_cap_credits: nil,
    monthly_spend_cap_credits: nil,
    daily_used_credits: 0,
    monthly_used_credits: 0,
    alert_thresholds_pct: [50, 80, 100],
    alert_channels: %{"email" => true, "slack" => false, "feishu" => false, "lark" => false},
    alert_targets: %{},
    recent_alerts: []
  }

  @doc false
  def repo, do: SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

  def get(org_id, opts \\ []) when is_list(opts) do
    query_opts =
      case Keyword.get(opts, :timeout) do
        t when is_integer(t) and t > 0 -> [timeout: t]
        _ -> []
      end

    sql = """
      SELECT daily_spend_cap_credits, monthly_spend_cap_credits, alert_thresholds_pct,
             alert_channels, alert_targets
      FROM team_workspace_pools WHERE org_id = $1
    """

    result =
      if query_opts == [] do
        SQL.query!(repo(), sql, [org_id])
      else
        SQL.query!(repo(), sql, [org_id], query_opts)
      end

    case result.rows do
      [[daily, monthly, thresholds, channels, targets]] ->
        {:ok,
         %{
           daily_spend_cap_credits: daily,
           monthly_spend_cap_credits: monthly,
           alert_thresholds_pct: thresholds,
           alert_channels: channels,
           alert_targets: targets
         }}

      [] ->
        {:error, :not_found}
    end
  end

  def status(org_id) do
    case get(org_id) do
      {:ok, controls} ->
        spend = TeamWorkspacePools.org_period_spend(repo(), org_id, SystemsClock.utc_now())

        {:ok,
         controls
         |> Map.merge(spend)
         |> Map.put(:recent_alerts, recent_alerts(org_id))}

      {:error, :not_found} ->
        {:ok, @default_status}
    end
  end

  def update(org_id, changes) do
    with {:ok, changes} <- validate_patch(changes) do
      # Patch presence is distinct from a null cap. Merge nested keys against the locked row.
      result =
        SQL.query!(
          repo(),
          """
          UPDATE team_workspace_pools AS p
          SET daily_spend_cap_credits = CASE WHEN $2::jsonb ? 'daily_spend_cap_credits'
                THEN ($2->>'daily_spend_cap_credits')::bigint ELSE p.daily_spend_cap_credits END,
              monthly_spend_cap_credits = CASE WHEN $2::jsonb ? 'monthly_spend_cap_credits'
                THEN ($2->>'monthly_spend_cap_credits')::bigint ELSE p.monthly_spend_cap_credits END,
              alert_thresholds_pct = COALESCE($3::integer[], p.alert_thresholds_pct),
              alert_channels = p.alert_channels || COALESCE($2->'alert_channels', '{}'::jsonb),
              alert_targets = jsonb_strip_nulls(
                p.alert_targets || COALESCE($2->'alert_targets', '{}'::jsonb)
              ),
              updated_at = $4
          WHERE org_id = $1
          """,
          [org_id, changes, changes["alert_thresholds_pct"], SystemsClock.utc_now()]
        )

      if result.num_rows == 1, do: {:ok, Enum.sort(Map.keys(changes))}, else: {:error, :not_found}
    end
  end

  defp recent_alerts(org_id) do
    result =
      SQL.query!(
        repo(),
        """
        SELECT id, alert_kind, period_key, threshold_pct, channel, status, error, inserted_at
        FROM org_billing_alert_deliveries
        WHERE org_id = $1
        ORDER BY inserted_at DESC, id DESC
        LIMIT 20
        """,
        [org_id]
      )

    Enum.map(result.rows, &Map.new(Enum.zip(result.columns, &1)))
  end

  @doc "Validate and normalize a billing controls patch."
  def validate_patch(changes) when is_map(changes) and map_size(changes) > 0 do
    Enum.reduce_while(changes, {:ok, %{}}, fn {field, value}, {:ok, acc} ->
      case field in @fields && validate_field(field, value) do
        {:ok, normalized} -> {:cont, {:ok, Map.put(acc, field, normalized)}}
        _ -> {:halt, {:error, {:invalid_field, field}}}
      end
    end)
  end

  def validate_patch(_), do: {:error, {:invalid_field, "controls"}}

  defp validate_field(field, value)
       when field in ["daily_spend_cap_credits", "monthly_spend_cap_credits"] and
              (is_nil(value) or (is_integer(value) and value in 1..@max_cap)),
       do: {:ok, value}

  defp validate_field("alert_thresholds_pct", values)
       when is_list(values) and length(values) in 1..10 do
    if Enum.all?(values, &(is_integer(&1) and &1 in 1..100)),
      do: {:ok, values |> Enum.uniq() |> Enum.sort()},
      else: :error
  end

  defp validate_field("alert_channels", values) when is_map(values) do
    if Enum.all?(values, fn {channel, enabled} -> channel in @channels and is_boolean(enabled) end),
       do: {:ok, values},
       else: :error
  end

  defp validate_field("alert_targets", values) when is_map(values) do
    if Enum.all?(values, fn {key, value} -> valid_target?(key, value) end),
      do: {:ok, values},
      else: :error
  end

  defp validate_field(_, _), do: :error

  defp valid_target?("extra_emails", nil), do: true

  defp valid_target?("extra_emails", emails) when is_list(emails) and length(emails) <= 50,
    do: Enum.all?(emails, &valid_email?/1)

  defp valid_target?(key, nil) when key in @target_ids or key in @project_ids, do: true

  defp valid_target?(key, value) when key in @project_ids and is_binary(value),
    do: byte_size(value) == 36 and match?({:ok, _}, Ecto.UUID.cast(value))

  defp valid_target?(key, value) when key in @target_ids and is_binary(value),
    do: byte_size(value) <= 128 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  defp valid_target?(_, _), do: false

  defp valid_email?(email) when is_binary(email) and byte_size(email) <= 254,
    do:
      Regex.match?(
        ~r/\A[A-Za-z0-9.!\#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z/,
        email
      )

  defp valid_email?(_), do: false
end
