defmodule CommaWeb.RecommendationSourceCatalog do
  @moduledoc false

  @app_names %{
    "feishu" => "飞书",
    "github" => "GitHub",
    "gmail" => "Gmail",
    "googlecalendar" => "Google Calendar",
    "googledrive" => "Google Drive",
    "lark" => "Lark",
    "linear" => "Linear",
    "notion" => "Notion",
    "outlook" => "Microsoft Outlook",
    "slack" => "Slack"
  }
  # Feishu and Lark have names only: they are member sources, never Composio.
  @supported_toolkits Map.keys(@app_names) -- ~w(feishu lark)

  def supported_composio_toolkits, do: @supported_toolkits
  def supported_composio_toolkit?(toolkit), do: toolkit in @supported_toolkits
  def app_name(toolkit), do: Map.fetch!(@app_names, toolkit)
end
