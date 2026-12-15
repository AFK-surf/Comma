defmodule SalixMediaTest do
  @moduledoc """
  Media generation and vision clients: each Req client POSTs a
  well-formed request to a mock provider server (Bandit on a random port) and
  parses the canned response.
  """
  use SystemsClock.Case, async: false

  alias SalixMedia.{ImageGen, VideoGen, Vision}

  test "subscription image edits send reference bytes and honor the returned format" do
    transport = fn url, opts ->
      assert url == "subscription://worker/v1/images/edits"
      assert opts[:json]["images"] == [%{"image_url" => "data:image/png;base64,aW1hZ2U="}]

      {:ok,
       Req.Response.new(
         status: 200,
         body:
           Jason.encode!(%{
             "data" => [%{"b64_json" => "ZWRpdGVk"}],
             "output_format" => "png"
           })
       )}
    end

    cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"base_url" => "subscription://worker/v1", "account_pool" => "codex"}
    }

    assert {:error, :subscription_transport_required} = ImageGen.generate("edit", config: cfg)

    assert {:ok, %{b64: "ZWRpdGVk", mime_type: "image/png"}} =
             ImageGen.generate("edit",
               config: cfg,
               transport: transport,
               format: "jpeg",
               input_images: [%{mime_type: "image/png", data: "image"}]
             )
  end

  describe "OpenAICompat.put_chat_max_tokens/3" do
  end

  describe "clients against a mock server" do
    setup do
      start_supervised!(SalixMedia.MockMedia)

      bandit =
        start_supervised!(
          {Bandit,
           plug: SalixMedia.MockMedia,
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false,
           thousand_island_options: [num_acceptors: 2]}
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

      prev = SystemsRuntime.get_env(:salix_media, :base_url)
      prev_key = SystemsRuntime.get_env(:salix_media, :api_key)
      SystemsRuntime.put_env(:salix_media, :base_url, "http://127.0.0.1:#{port}")
      SystemsRuntime.put_env(:salix_media, :api_key, "test-key")

      on_exit(fn ->
        SystemsRuntime.put_env(:salix_media, :base_url, prev)
        SystemsRuntime.put_env(:salix_media, :api_key, prev_key)
      end)

      :ok
    end

    test "ImageGen posts a well-formed request and parses a url response" do
      SalixMedia.MockMedia.set("/v1/images/generations", %{
        "data" => [%{"url" => "https://cdn/img-1.png"}]
      })

      assert {:ok, %{url: "https://cdn/img-1.png"}} =
               ImageGen.generate("a red fox", size: "1024x1024")

      assert SalixMedia.MockMedia.last_path() == "/v1/images/generations"
      req = SalixMedia.MockMedia.last_request()
      assert req["prompt"] == "a red fox"
      assert req["size"] == "1024x1024"
      assert req["n"] == 1
    end

    test "VideoGen posts a well-formed request and parses a url response" do
      SalixMedia.MockMedia.set("/v1/videos/generations", %{
        "video" => %{"url" => "https://cdn/clip-1.mp4"}
      })

      assert {:ok, %{url: "https://cdn/clip-1.mp4"}} =
               VideoGen.generate("waves at dusk", duration: 4)

      assert SalixMedia.MockMedia.last_path() == "/v1/videos/generations"
      req = SalixMedia.MockMedia.last_request()
      assert req["prompt"] == "waves at dusk"
      assert req["duration"] == 4
    end

    test "Vision posts the image reference and parses a description" do
      SalixMedia.MockMedia.set("/v1/vision", %{"description" => "A red fox in snow."})

      assert {:ok, %{description: "A red fox in snow."}} =
               Vision.generate("https://cdn/img-1.png", question: "What is this?")

      assert SalixMedia.MockMedia.last_path() == "/v1/vision"
      req = SalixMedia.MockMedia.last_request()
      assert req["image_url"] == "https://cdn/img-1.png"
      assert req["question"] == "What is this?"
    end

    # {name, model, max tokens, description, token field sent, token field omitted}
    @vision_token_field_cases [
      {"Vision describe uses max_completion_tokens for newer OpenAI chat models",
       "openai/gpt-5-mini", 321, "A UI screenshot.", "max_completion_tokens", "max_tokens"},
      {"Vision describe uses max_completion_tokens for GPT-6 chat models", "openai/gpt-6.1-terra",
       321, "A UI screenshot.", "max_completion_tokens", "max_tokens"},
      {"Vision describe keeps max_tokens for legacy chat models", "gpt-4o-mini", 123, "A chart.",
       "max_tokens", "max_completion_tokens"}
    ]

    for {name, model, max_tokens, description, sent, omitted} <- @vision_token_field_cases do
      test name do
        SalixMedia.MockMedia.set("/chat/completions", %{
          "choices" => [%{"message" => %{"content" => unquote(description)}}],
          "usage" => %{"total_tokens" => 12}
        })

        assert {:ok, %{description: unquote(description), usage: %{"total_tokens" => 12}}} =
                 Vision.describe("https://cdn/ui.png",
                   question: "Describe",
                   config: %{
                     "endpoint" => SystemsRuntime.get_env(:salix_media, :base_url),
                     "model" => unquote(model),
                     "max_tokens" => unquote(max_tokens)
                   }
                 )

        assert SalixMedia.MockMedia.last_path() == "/chat/completions"
        req = SalixMedia.MockMedia.last_request()
        assert req["model"] == unquote(model)
        assert req[unquote(sent)] == unquote(max_tokens)
        refute Map.has_key?(req, unquote(omitted))
      end
    end

    # A reasoning model's token cap also pays for its reasoning: with 1024
    # tokens it can think through the whole cap and answer with empty content.
    test "Vision describe gives reasoning models low effort and room to answer" do
      SalixMedia.MockMedia.set("/chat/completions", %{
        "choices" => [%{"message" => %{"content" => "An X post."}}]
      })

      config = %{"endpoint" => SystemsRuntime.get_env(:salix_media, :base_url)}

      assert {:ok, %{description: "An X post."}} =
               Vision.describe("https://cdn/x.png",
                 config: Map.put(config, "model", "gpt-5.6-luna")
               )

      req = SalixMedia.MockMedia.last_request()
      assert req["max_completion_tokens"] == 4096
      assert req["reasoning_effort"] == "low"

      assert {:ok, _} =
               Vision.describe("https://cdn/x.png",
                 config: Map.put(config, "model", "gpt-6.1-terra")
               )

      req = SalixMedia.MockMedia.last_request()
      assert req["max_completion_tokens"] == 4096
      refute Map.has_key?(req, "max_tokens")
      assert req["reasoning_effort"] == "low"

      assert {:ok, _} =
               Vision.describe("https://cdn/x.png",
                 config: Map.put(config, "model", "gpt-4o-mini")
               )

      req = SalixMedia.MockMedia.last_request()
      assert req["max_tokens"] == 1024
      refute Map.has_key?(req, "reasoning_effort")
    end

    test "Vision describe sends a perception system prompt and honors config prompt overrides" do
      SalixMedia.MockMedia.set("/chat/completions", %{
        "choices" => [%{"message" => %{"content" => "Humphrey Bogart portrait."}}]
      })

      base = %{
        "endpoint" => SystemsRuntime.get_env(:salix_media, :base_url),
        "model" => "gpt-5.6-luna"
      }

      assert {:ok, %{description: "Humphrey Bogart portrait."}} =
               Vision.describe("https://cdn/avatar.png",
                 question: "Who is this?",
                 config: base
               )

      assert [
               %{"role" => "system", "content" => default_system},
               %{
                 "role" => "user",
                 "content" => [
                   %{"type" => "text", "text" => "Who is this?"},
                   %{"type" => "image_url", "image_url" => %{"url" => "https://cdn/avatar.png"}}
                 ]
               }
             ] = SalixMedia.MockMedia.last_request()["messages"]

      assert is_binary(default_system) and default_system =~ "Do not speculate"

      assert {:ok, _} =
               Vision.describe("https://cdn/avatar.png",
                 question: "Who is this?",
                 system_prompt: "Explicit call system override.",
                 config: Map.put(base, "system_prompt", "Config system override.")
               )

      assert [
               %{"role" => "system", "content" => "Explicit call system override."},
               %{"role" => "user", "content" => [%{"text" => "Who is this?"}, _image]}
             ] = SalixMedia.MockMedia.last_request()["messages"]

      assert {:ok, _} =
               Vision.describe("https://cdn/avatar.png",
                 question: "   ",
                 config:
                   Map.merge(base, %{
                     "system_prompt" => "Custom visual analyst instructions.",
                     "default_prompt" => "Custom fallback prompt."
                   })
               )

      assert [
               %{"role" => "system", "content" => "Custom visual analyst instructions."},
               %{
                 "role" => "user",
                 "content" => [
                   %{"type" => "text", "text" => "Custom fallback prompt."},
                   %{"type" => "image_url", "image_url" => %{"url" => "https://cdn/avatar.png"}}
                 ]
               }
             ] = SalixMedia.MockMedia.last_request()["messages"]

      assert {:ok, _} =
               Vision.describe("https://cdn/avatar.png",
                 config:
                   Map.merge(base, %{
                     "system_prompt" => "  ",
                     "default_prompt" => ""
                   })
               )

      assert [
               %{"role" => "system", "content" => ^default_system},
               %{
                 "role" => "user",
                 "content" => [%{"type" => "text", "text" => fallback_query}, _image]
               }
             ] = SalixMedia.MockMedia.last_request()["messages"]

      assert is_binary(fallback_query) and fallback_query =~ "Do not speculate."
    end
  end
end
