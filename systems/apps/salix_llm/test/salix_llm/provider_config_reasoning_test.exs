defmodule SalixLlm.ProviderConfigReasoningTest do
  @moduledoc """
  `reasoning_effort` in llm_opts normalizes into the `reasoning` request param
  (the shape the Responses API takes). Callers that assemble opts from config —
  the trajectory-eval judge allowlist among them — rely on this seam to cap a
  reasoning model's effort per call.
  """
  use SystemsClock.Case, async: true

  alias SalixLlm.ProviderConfig

  test "reasoning_effort normalizes to the reasoning param" do
    assert %{reasoning: %{"effort" => "low"}} =
             ProviderConfig.resolve(%{"model" => "m", "reasoning_effort" => "low"})

    # Atom-keyed opts (config.exs style) normalize the same way.
    assert %{reasoning: %{"effort" => "low"}} =
             ProviderConfig.resolve(model: "m", reasoning_effort: "low")
  end

  test "an explicit reasoning map wins over reasoning_effort" do
    assert %{reasoning: %{"effort" => "high", "summary" => "auto"}} =
             ProviderConfig.resolve(%{
               "reasoning" => %{"effort" => "high", "summary" => "auto"},
               "reasoning_effort" => "low"
             })
  end

  test "absent or blank effort yields no reasoning param" do
    assert %{reasoning: nil} = ProviderConfig.resolve(%{"model" => "m"})
    assert %{reasoning: nil} = ProviderConfig.resolve(%{"reasoning_effort" => ""})
    assert %{reasoning: nil} = ProviderConfig.resolve(%{"reasoning_effort" => 3})
  end

  test "the catalog fills Anthropic streaming capability only for a request with effort" do
    opts = %{"model" => "anthropic/claude-sonnet-5.5", "reasoning" => %{"effort" => "low"}}

    assert %{anthropic_stream_efforts: ["low" | _]} = ProviderConfig.resolve(opts)

    assert %{anthropic_stream_efforts: nil, reasoning: %{"effort" => "low"}} =
             ProviderConfig.resolve(Map.put(opts, "protocol", "responses"))

    assert %{anthropic_stream_efforts: nil} =
             ProviderConfig.resolve(%{opts | "reasoning" => %{"summary" => "auto"}})
  end

  test "prompt_cache_ttl accepts 5m or 1h and normalizes other values to nil" do
    assert %{prompt_cache_ttl: "5m"} =
             ProviderConfig.resolve(%{"model" => "claude-sonnet-5-5", "prompt_cache_ttl" => "5m"})

    assert %{prompt_cache_ttl: "1h"} =
             ProviderConfig.resolve(model: "claude-sonnet-5-5", prompt_cache_ttl: "1h")

    assert %{prompt_cache_ttl: nil} =
             ProviderConfig.resolve(%{"model" => "claude-sonnet-5-5", "prompt_cache_ttl" => "2h"})

    assert %{prompt_cache_ttl: nil} = ProviderConfig.resolve(%{"model" => "claude-sonnet-5-5"})
  end
end
