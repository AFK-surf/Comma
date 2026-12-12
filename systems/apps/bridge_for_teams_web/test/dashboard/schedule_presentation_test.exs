defmodule BridgeForTeamsWeb.Dashboard.SchedulePresentationTest do
  use SystemsClock.Case, async: true

  alias BridgeForTeamsWeb.Dashboard.SchedulePresentation

  test "describes common fixed-time Cron expressions and duration schedules" do
    assert SchedulePresentation.recurrence(%{
             "cron" => "0 17 * * *",
             "timezone" => "Asia/Shanghai"
           }) ==
             "Every day at 5 PM (Asia/Shanghai)"

    assert SchedulePresentation.recurrence(%{
             "cron" => "30 18 * * 3",
             "timezone" => "Asia/Shanghai"
           }) == "Every Wednesday at 6:30 PM (Asia/Shanghai)"

    assert SchedulePresentation.recurrence(%{"interval_minutes" => 5}) == "Every 5 minutes"
    assert SchedulePresentation.recurrence(%{"interval_minutes" => 60}) == "Every hour"
    assert SchedulePresentation.recurrence(%{"interval_minutes" => 10_080}) == "Every 7 days"
  end

  test "converts a duration form to the canonical minute value" do
    assert {:ok, %{"interval_minutes" => 10_080}} =
             SchedulePresentation.to_recurrence(%{
               "mode" => "interval",
               "interval_value" => "7",
               "interval_unit" => "days"
             })
  end
end
