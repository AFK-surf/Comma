defmodule SalixAgent.LLMProviderTest do
  use ExUnit.Case, async: true

  alias SalixAgent.LLMProvider

  @vertex "https://us-east5-aiplatform.googleapis.com/v1/projects/p/locations/us-east5"

  test "a Claude model on a direct Vertex AI URL bills as Anthropic" do
    assert LLMProvider.provider(%{base_url: @vertex, model: "claude-sonnet-5-5"}) == "anthropic"
    assert LLMProvider.provider(%{base_url: @vertex, model: "gemini-4-pro"}) == "gemini"

    assert LLMProvider.provider(%{
             base_url: "https://generativelanguage.googleapis.com/v1beta",
             model: "gemini-4-pro"
           }) == "gemini"
  end
end
