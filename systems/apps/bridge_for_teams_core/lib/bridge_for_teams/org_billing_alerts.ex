defmodule BridgeForTeams.OrgBillingAlerts do
  @moduledoc """
  Deliver fixed organization billing alerts after charge settlement.

  A receipt claims one attempt per organization, alert, UTC period, threshold,
  and channel. An uncertain attempt keeps its claim.
  """

  alias BillingCore.{OrgBillingControls, TeamWorkspacePools}
  alias Ecto.Adapters.SQL

  @channels ~w(email slack feishu lark)
  @errors ~w(missing_target source_unavailable no_recipients provider_rejected delivery_failed)

  @doc "Evaluate the UTC spend windows of a newly committed shared-pool charge."
  def evaluate_after_charge(%{org_id: org_id, metered_at: %DateTime{} = at}) do
    with {:ok, controls} <- OrgBillingControls.get(org_id),
         true <- any_cap?(controls),
         true <- Enum.any?(@channels, &controls.alert_channels[&1]) do
      spend = TeamWorkspacePools.org_period_spend(OrgBillingControls.repo(), org_id, at)
      periods = TeamWorkspacePools.org_spend_periods(at)

      deliver(
        org_id,
        controls,
        period_alerts(
          :daily,
          periods.daily,
          controls.daily_spend_cap_credits,
          spend.daily_used_credits,
          controls.alert_thresholds_pct
        ) ++
          period_alerts(
            :monthly,
            periods.monthly,
            controls.monthly_spend_cap_credits,
            spend.monthly_used_credits,
            controls.alert_thresholds_pct
          )
      )
    else
      _ -> :ok
    end
  end

  @doc """
  Send an automatic top-up failure alert after the caller settles the failure.
  Each channel gets at most one attempt per organization per UTC day.
  """
  def notify_auto_topup_failed(org_id, _failure) when is_binary(org_id) do
    if OrgBillingControls.repo().in_transaction?() do
      {:error, :transaction_open}
    else
      case OrgBillingControls.get(org_id) do
        {:ok, controls} ->
          day = period_key(:daily, SystemsClock.utc_now())
          deliver(org_id, controls, [{"auto_topup_failed", day, 0, nil, nil}])

        {:error, :not_found} ->
          :ok
      end
    end
  end

  defp any_cap?(controls),
    do: controls.daily_spend_cap_credits != nil or controls.monthly_spend_cap_credits != nil

  defp period_alerts(_period, _window, nil, _used, _thresholds), do: []

  defp period_alerts(period, {start, _stop}, cap, used, thresholds) do
    key = period_key(period, start)

    thresholds =
      for pct <- thresholds, used * 100 >= cap * pct do
        {"#{period}_threshold", key, pct, used, cap}
      end

    if used >= cap,
      do: thresholds ++ [{"#{period}_cap_exceeded", key, 0, used, cap}],
      else: thresholds
  end

  defp period_key(period, at) do
    date = at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_date() |> Date.to_iso8601()

    case period do
      :daily -> date
      :monthly -> String.slice(date, 0, 7)
    end
  end

  defp deliver(org_id, controls, alerts) do
    for {kind, key, pct, used, cap} <- alerts,
        channel <- @channels,
        controls.alert_channels[channel] == true,
        {:ok, id} <- [claim(org_id, kind, key, pct, channel)] do
      {title, body} = message(kind, key, pct, used, cap)
      {status, error} = send_alert(channel, org_id, controls.alert_targets, title, body)

      SQL.query!(
        OrgBillingControls.repo(),
        """
        UPDATE org_billing_alert_deliveries
        SET status = $2, error = $3, updated_at = $4
        WHERE id = $1
        """,
        [id, status, error, SystemsClock.utc_now()]
      )
    end

    :ok
  end

  defp claim(org_id, kind, key, pct, channel) do
    case SQL.query!(
           OrgBillingControls.repo(),
           """
           INSERT INTO org_billing_alert_deliveries
             (id, org_id, alert_kind, period_key, threshold_pct, channel, status, inserted_at, updated_at)
           VALUES ($1, $2, $3, $4, $5, $6, 'pending', $7, $7)
           ON CONFLICT (org_id, alert_kind, period_key, threshold_pct, channel) DO NOTHING
           RETURNING id
           """,
           [SystemsRuntime.Proc.uuid(), org_id, kind, key, pct, channel, SystemsClock.utc_now()]
         ).rows do
      [[id]] -> {:ok, id}
      [] -> :already_claimed
    end
  end

  defp send_alert(channel, org_id, targets, title, body) do
    transport =
      SystemsRuntime.get_env(
        :bridge_for_teams_core,
        :org_billing_alert_transport,
        __MODULE__.Transport
      )

    case transport.send_alert(channel, org_id, targets, title, body) do
      :ok -> {"sent", nil}
      {:error, error} when error in @errors -> {"failed", error}
      _ -> {"failed", "delivery_failed"}
    end
  rescue
    _ -> {"failed", "delivery_failed"}
  catch
    _, _ -> {"failed", "delivery_failed"}
  end

  defp message("auto_topup_failed", _key, _pct, _used, _cap) do
    {"Organization credit top-up failed",
     "Automatic credit top-up failed. Review your payment settings in Comma for Teams."}
  end

  defp message(kind, key, pct, used, cap) do
    period = if String.starts_with?(kind, "daily_"), do: "daily", else: "monthly"

    title =
      if pct == 0,
        do: "Organization #{period} spend limit reached",
        else: "Organization spend reached #{pct}% of the #{period} limit"

    {title, "Your organization used #{usd(used)} of #{usd(cap)} for #{key} UTC."}
  end

  @doc """
  Raw credits (US$1 = 1,000,000) in US dollars, as the Comma for Teams console
  writes them: `"$500"` when whole, else with cents rounded half up
  (`"$12.50"`), grouped by thousands.
  """
  @spec usd(integer()) :: String.t()
  def usd(credits) when is_integer(credits) do
    sign = if credits < 0, do: "-", else: ""
    raw = abs(credits)
    cents = div(raw + 5_000, 10_000)
    dollars = group(Integer.to_string(div(cents, 100)))

    if rem(raw, 1_000_000) == 0 do
      "#{sign}$#{dollars}"
    else
      "#{sign}$#{dollars}.#{cents |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")}"
    end
  end

  defp group(digits) do
    digits
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end
end
