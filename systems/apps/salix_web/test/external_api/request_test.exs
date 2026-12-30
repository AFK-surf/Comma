defmodule SalixWeb.ExternalAPI.RequestTest do
  @moduledoc "What the external model API accepts (docs/architecture/external-api.md)."
  use ExUnit.Case, async: true

  alias SalixWeb.ExternalAPI.Request

  @chat %{"model" => "m", "messages" => [%{"role" => "user", "content" => "hi"}]}
  @claude Map.put(@chat, "max_tokens", 100)
  @responses %{"model" => "m", "input" => "hi"}

  test "a request keeps its own fields, without what only describes the caller" do
    body = Map.merge(@chat, %{"user" => "u-1", "n" => 1, "store" => false, "seed" => 3})
    assert {:ok, request} = Request.parse("chat_completions", body)
    assert request.body == Map.put(@chat, "seed", 3)
    refute request.stream?
    assert request.max_tokens == nil
  end

  test "what the meter does not price is refused" do
    for {protocol, body} <- [
          {"chat_completions", Map.put(@chat, "n", 4)},
          {"chat_completions", Map.put(@chat, "service_tier", "priority")},
          {"chat_completions", Map.put(@chat, "plugins", [%{"id" => "web"}])},
          {"chat_completions", Map.put(@chat, "models", ["other"])},
          {"chat_completions", Map.put(@chat, "web_search_options", %{})},
          {"chat_completions", Map.put(@chat, "tools", [%{"type" => "openrouter:web_search"}])},
          {"chat_completions",
           Map.put(@chat, "messages", [
             %{"role" => "user", "content" => [%{"type" => "input_audio"}]}
           ])},
          {"anthropic", Map.put(@claude, "speed", "fast")},
          {"anthropic", Map.put(@claude, "mcp_servers", [])},
          {"anthropic",
           Map.put(@claude, "tools", [%{"type" => "web_search_20250305", "name" => "web_search"}])},
          {"anthropic",
           Map.put(@claude, "context_management", %{"edits" => [%{"type" => "compact_20260112"}]})},
          {"responses", Map.put(@responses, "background", true)},
          {"responses", Map.put(@responses, "store", true)},
          {"responses", Map.put(@responses, "previous_response_id", "resp_1")},
          {"responses", Map.put(@responses, "tools", [%{"type" => "code_interpreter"}])}
        ] do
      assert {:error, {:invalid, "unsupported_" <> _, _message}} = Request.parse(protocol, body)
    end
  end

  test "tools that the client runs pass" do
    for {protocol, body, tool} <- [
          {"chat_completions", @chat, %{"type" => "function", "function" => %{"name" => "f"}}},
          {"anthropic", @claude, %{"name" => "f", "input_schema" => %{}}},
          {"anthropic", @claude, %{"type" => "bash_20250124", "name" => "bash"}},
          {"responses", @responses, %{"type" => "function", "name" => "f"}}
        ] do
      assert {:ok, _} = Request.parse(protocol, Map.put(body, "tools", [tool]))
    end
  end

  test "malformed bodies are refused, never raised" do
    for {protocol, body} <- [
          {"chat_completions", nil},
          {"chat_completions", %{}},
          {"chat_completions", %{"model" => "m", "messages" => []}},
          {"chat_completions", %{"model" => "m", "messages" => ["hi"]}},
          {"chat_completions", %{"model" => "m", "messages" => "hi"}},
          {"chat_completions", Map.put(@chat, "stream", "yes")},
          {"chat_completions", Map.put(@chat, "max_tokens", -1)},
          {"chat_completions", Map.put(@chat, "tools", %{})},
          {"anthropic", @chat},
          {"anthropic", Map.put(@claude, "tools", ["x"])},
          {"responses", %{"model" => "m"}}
        ] do
      assert {:error, {:invalid, _code, message}} = Request.parse(protocol, body)
      assert is_binary(message)
    end
  end

  test "only text is translated" do
    {:ok, text} = Request.parse("chat_completions", Map.put(@chat, "max_tokens", 9))

    assert {:ok, %{max_tokens: 9, store: false, messages: [%{"content" => "hi"}]}} =
             Request.text_only(text)

    image = [%{"role" => "user", "content" => [%{"type" => "image_url", "image_url" => %{}}]}]

    for body <- [Map.put(@chat, "stop", ["x"]), Map.put(@chat, "messages", image)] do
      {:ok, request} = Request.parse("chat_completions", body)
      assert {:error, {:invalid, _code, _message}} = Request.text_only(request)
    end
  end

  test "inline file data is not counted as text" do
    image = %{
      "type" => "image_url",
      "image_url" => %{"url" => "data:" <> String.duplicate("a", 4000)}
    }

    messages = [%{"role" => "user", "content" => [image]}]
    {:ok, request} = Request.parse("chat_completions", Map.put(@chat, "messages", messages))
    assert Request.estimated_input_tokens(request) < 100
  end
end
