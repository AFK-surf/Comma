defmodule CommaWeb.RecommendationSourceCatalog do
  @moduledoc false

  @app_names %{
    "app_store_connect" => "App Store Connect",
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
  # Feishu, Lark, and App Store Connect have names only: they are never Composio toolkits.
  @supported_toolkits Map.keys(@app_names) -- ~w(feishu lark app_store_connect)

  def supported_composio_toolkits, do: @supported_toolkits
  def supported_composio_toolkit?(toolkit), do: toolkit in @supported_toolkits
  def app_name(toolkit), do: Map.fetch!(@app_names, toolkit)
end
