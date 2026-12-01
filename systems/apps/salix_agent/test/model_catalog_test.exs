defmodule SalixAgent.ModelCatalogTest do
  use SystemsClock.Case, async: true
  alias SalixAgent.ModelCatalog

  @endpoint "https://tokendance.space/gateway/v1"

  test "direct DeepSeek chat omits the wire schema while a proxy uses chat format" do
    schema = %{"type" => "object"}

    opts = %{
      "protocol" => "chat_completions",
      "base_url" => "https://api.deepseek.com/v1",
      "model" => "deepseek-chat",
      "response_format" => %{"type" => "json_object"}
    }

    for protocol <- [nil, "", "chat_completions"] do
      direct = Map.put(opts, "protocol", protocol)

      refute Map.has_key?(
               ModelCatalog.put_strict_json_schema(direct, "result", schema),
               "response_format"
             )
    end

    proxy = Map.put(opts, "base_url", "https://proxy.example.com/v1")

    assert ModelCatalog.put_strict_json_schema(proxy, "result", schema)["response_format"] == %{
             "type" => "json_schema",
             "json_schema" => %{"name" => "result", "strict" => true, "schema" => schema}
           }

    responses = Map.put(opts, "protocol", "responses")

    assert ModelCatalog.put_strict_json_schema(responses, "result", schema)["response_format"] ==
             %{"type" => "json_schema", "name" => "result", "strict" => true, "schema" => schema}

    anthropic = Map.put(opts, "protocol", "anthropic")
    assert ModelCatalog.put_strict_json_schema(anthropic, "result", schema) == anthropic
  end

  test "returns a readable TokenDance name and vendor while retaining model identity and capabilities" do
    model = %{
      "id" => "qwen3.8-max",
      "name" => "Qwen: Qwen3.8 Max",
      "vendor" => nil,
      "supports_images" => false
    }

    assert %{
             "id" => "qwen3.8-max",
             "name" => "Qwen3.8 Max",
             "vendor" => "qwen",
             "supports_images" => false
           } == ModelCatalog.normalize(@endpoint, model)

    assert ModelCatalog.normalize(@endpoint <> "/", model) ==
             ModelCatalog.normalize(@endpoint, model)
  end

  test "normalizes and deduplicates declared LLM protocols without advertising other products" do
    model = %{
      "id" => "qwen3.8-max",
      "name" => "Qwen: Qwen3.8 Max",
      "vendor" => nil,
      "supported_protocols" => [
        "openai:responses",
        "openai:chat-completions",
        "anthropic:messages",
        "openai:responses",
        "openai:embeddings",
        "ark:tts"
      ]
    }

    assert %{"supported_protocols" => ["responses", "chat_completions", "anthropic"]} =
             ModelCatalog.normalize(@endpoint, model)

    refute Map.has_key?(
             ModelCatalog.normalize("https://example.com/v1", model),
             "supported_protocols"
           )
  end
end
