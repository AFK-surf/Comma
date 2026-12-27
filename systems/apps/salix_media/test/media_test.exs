defmodule SalixMediaTest do
  @moduledoc """
  Media generation and vision clients: each Req client POSTs a
  well-formed request to a mock provider server (Bandit on a random port) and
  parses the canned response.
  """
  use SystemsClock.Case, async: false

  alias SalixMedia.{ImageGen, VideoGen, Vision}

  test "subscription image edits on gpt-image-2 omit input_fidelity while keeping images, background, output_format, and size" do
    transport = fn url, opts ->
      assert url == "subscription://worker/v1/images/edits"
      assert opts[:json]["images"] == [%{"image_url" => "data:image/png;base64,aW1hZ2U="}]
      assert opts[:json]["background"] == "transparent"
      assert opts[:json]["output_format"] == "png"
      assert opts[:json]["size"] == "1024x1536"
      refute Map.has_key?(opts[:json], "input_fidelity")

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
               format: "png",
               size: "1024x1536",
               background: "transparent",
               input_fidelity: "high",
               input_images: [%{mime_type: "image/png", data: "image"}]
             )
  end

  test "subscription image edits send input_fidelity only for gpt-image-1 and gpt-image-1.5" do
    for model <- ["gpt-image-1", "gpt-image-1.5", "gpt-image-1.5-2025-12-16"] do
      transport = fn url, opts ->
        assert url == "subscription://worker/v1/images/edits"
        assert opts[:json]["model"] == model
        assert opts[:json]["input_fidelity"] == "high"
        assert opts[:json]["background"] == "transparent"
        assert opts[:json]["output_format"] == "png"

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
        "model" => model,
        "provider_config" => %{
          "base_url" => "subscription://worker/v1",
          "account_pool" => "codex"
        }
      }

      assert {:ok, %{b64: "ZWRpdGVk", mime_type: "image/png"}} =
               ImageGen.generate("edit",
                 config: cfg,
                 transport: transport,
                 format: "png",
                 background: "transparent",
                 input_fidelity: "high",
                 input_images: [%{mime_type: "image/png", data: "image"}]
               )
    end
  end

  test "OpenAI model capability predicates are safe-by-default" do
    for model <- [
          "gpt-image-1",
          " GPT-Image-1 ",
          "gpt-image-1-2025-04-15",
          "gpt-image-1.5",
          "gpt-image-1.5-2025-12-16"
        ] do
      assert ImageGen.supports_input_fidelity?(model)
      assert ImageGen.gpt_image_model?(model)
    end

    for model <- ["gpt-image-2", "gpt-image-1-mini", "gpt-image-1-mini-2025-10-06", "gpt-image-3"] do
      refute ImageGen.supports_input_fidelity?(model)
      assert ImageGen.gpt_image_model?(model)
    end

    for model <- ["dall-e-2", "dall-e-3", "", nil, :gpt_image_1] do
      refute ImageGen.supports_input_fidelity?(model)
      refute ImageGen.gpt_image_model?(model)
    end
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

    test "legacy ImageGen channel fails closed when input_images are provided" do
      assert {:error, :image_edit_unsupported} =
               ImageGen.generate("edit this photo",
                 input_images: [%{mime_type: "image/png", data: "raw-bytes"}]
               )

      assert SalixMedia.MockMedia.last_path() == nil
    end

    test "OpenAI API-key channel with input_images posts multipart/form-data to /images/edits" do
      SalixMedia.MockMedia.set("/v1/images/edits", %{
        "data" => [%{"b64_json" => Base.encode64("edited-png-bytes")}],
        "output_format" => "png"
      })

      cfg = %{
        "provider" => "openai",
        "model" => "gpt-image-1",
        "provider_config" => %{
          "base_url" => SystemsRuntime.get_env(:salix_media, :base_url) <> "/v1",
          "api_key" => "sk-test-key"
        }
      }

      raw_png = <<137, 80, 78, 71, 13, 10, 26, 10, "FAKE_PNG_PAYLOAD">>

      assert {:ok, %{b64: b64, mime_type: "image/png"}} =
               ImageGen.generate("remove background",
                 config: cfg,
                 format: "png",
                 size: "1024x1536",
                 background: "transparent",
                 input_fidelity: "high",
                 input_images: [
                   %{mime_type: "image/png", filename: "portrait.png", data: raw_png}
                 ]
               )

      assert Base.decode64!(b64) == "edited-png-bytes"
      assert SalixMedia.MockMedia.last_path() == "/v1/images/edits"
      assert SalixMedia.MockMedia.last_content_type() =~ "multipart/form-data; boundary="

      raw_body = SalixMedia.MockMedia.last_raw_body()
      assert raw_body =~ ~s(name="model"\r\n\r\ngpt-image-1\r\n)
      assert raw_body =~ ~s(name="prompt"\r\n\r\nremove background\r\n)
      assert raw_body =~ ~s(name="output_format"\r\n\r\npng\r\n)
      assert raw_body =~ ~s(name="size"\r\n\r\n1024x1536\r\n)
      assert raw_body =~ ~s(name="background"\r\n\r\ntransparent\r\n)
      assert raw_body =~ ~s(name="input_fidelity"\r\n\r\nhigh\r\n)

      assert raw_body =~
               ~s(name="image"; filename="portrait.png"\r\nContent-Type: image/png\r\n\r\n)

      assert :binary.match(raw_body, raw_png) != :nomatch

      # Multiple input images use image[] field names
      assert {:ok, _} =
               ImageGen.generate("combine images",
                 config: cfg,
                 format: "png",
                 input_images: [
                   %{mime_type: "image/png", filename: "a.png", data: "img-a"},
                   %{mime_type: "image/jpeg", filename: "b.jpg", data: "img-b"}
                 ]
               )

      multi_body = SalixMedia.MockMedia.last_raw_body()
      assert SalixMedia.MockMedia.last_path() == "/v1/images/edits"

      assert multi_body =~
               ~s(name="image[]"; filename="a.png"\r\nContent-Type: image/png\r\n\r\nimg-a\r\n)

      assert multi_body =~
               ~s(name="image[]"; filename="b.jpg"\r\nContent-Type: image/jpeg\r\n\r\nimg-b\r\n)
    end

    test "OpenAI API-key edits and generations filter input_fidelity, background, and output_format by model" do
      SalixMedia.MockMedia.set("/v1/images/edits", %{
        "data" => [%{"b64_json" => Base.encode64("edited-bytes")}],
        "output_format" => "png"
      })

      SalixMedia.MockMedia.set("/v1/images/generations", %{
        "data" => [%{"b64_json" => Base.encode64("generated-bytes")}]
      })

      base_provider = %{
        "base_url" => SystemsRuntime.get_env(:salix_media, :base_url) <> "/v1",
        "api_key" => "sk-test-key"
      }

      edit_opts = [
        format: "png",
        size: "1024x1536",
        background: "transparent",
        input_fidelity: "high",
        input_images: [%{mime_type: "image/png", filename: "in.png", data: "raw"}]
      ]

      # gpt-image-1.5 sends input_fidelity, background, and output_format
      assert {:ok, _} =
               ImageGen.generate(
                 "edit",
                 Keyword.put(edit_opts, :config, %{
                   "provider" => "openai",
                   "model" => "gpt-image-1.5",
                   "provider_config" => base_provider
                 })
               )

      body_15 = SalixMedia.MockMedia.last_raw_body()
      assert body_15 =~ ~s(name="input_fidelity"\r\n\r\nhigh\r\n)
      assert body_15 =~ ~s(name="background"\r\n\r\ntransparent\r\n)
      assert body_15 =~ ~s(name="output_format"\r\n\r\npng\r\n)

      # gpt-image-1-mini omits input_fidelity while keeping background and output_format
      assert {:ok, _} =
               ImageGen.generate(
                 "edit",
                 Keyword.put(edit_opts, :config, %{
                   "provider" => "openai",
                   "model" => "gpt-image-1-mini",
                   "provider_config" => base_provider
                 })
               )

      body_mini = SalixMedia.MockMedia.last_raw_body()
      refute body_mini =~ ~s(name="input_fidelity")
      assert body_mini =~ ~s(name="background"\r\n\r\ntransparent\r\n)
      assert body_mini =~ ~s(name="output_format"\r\n\r\npng\r\n)

      # dall-e-2 omits input_fidelity, background, and output_format on both edits and generations
      dalle_cfg = %{
        "provider" => "openai",
        "model" => "dall-e-2",
        "provider_config" => base_provider
      }

      assert {:ok, _} = ImageGen.generate("edit", Keyword.put(edit_opts, :config, dalle_cfg))
      body_dalle_edit = SalixMedia.MockMedia.last_raw_body()
      refute body_dalle_edit =~ ~s(name="input_fidelity")
      refute body_dalle_edit =~ ~s(name="background")
      refute body_dalle_edit =~ ~s(name="output_format")
      assert body_dalle_edit =~ ~s(name="size"\r\n\r\n1024x1536\r\n)

      assert {:ok, _} =
               ImageGen.generate("generate",
                 config: dalle_cfg,
                 format: "png",
                 size: "1024x1024",
                 background: "transparent"
               )

      req_dalle_gen = SalixMedia.MockMedia.last_request()
      assert req_dalle_gen["model"] == "dall-e-2"
      assert req_dalle_gen["size"] == "1024x1024"
      refute Map.has_key?(req_dalle_gen, "background")
      refute Map.has_key?(req_dalle_gen, "output_format")
    end

    test "Gemini image editing places inlineData parts before text prompt and preserves base64 and mimeType" do
      SalixMedia.MockMedia.set(
        "/v1beta/models/gemini-2.5-flash-image-preview:generateContent",
        %{
          "candidates" => [
            %{
              "content" => %{
                "parts" => [
                  %{
                    "inlineData" => %{
                      "mimeType" => "image/png",
                      "data" => Base.encode64("gemini-edited-png")
                    }
                  }
                ]
              }
            }
          ]
        }
      )

      cfg = %{
        "provider" => "gemini",
        "model" => "gemini-2.5-flash-image-preview",
        "provider_config" => %{
          "base_url" => SystemsRuntime.get_env(:salix_media, :base_url) <> "/v1beta",
          "api_key" => "gem-test-key"
        }
      }

      raw_jpeg = <<0xFF, 0xD8, 0xFF, 0xE0, "FAKE_JPEG_DATA">>

      assert {:ok, %{b64: b64, mime_type: "image/png"}} =
               ImageGen.generate("make the sky golden",
                 config: cfg,
                 input_images: [%{mime_type: "image/jpeg", data: raw_jpeg}]
               )

      assert Base.decode64!(b64) == "gemini-edited-png"

      assert SalixMedia.MockMedia.last_path() ==
               "/v1beta/models/gemini-2.5-flash-image-preview:generateContent"

      req = SalixMedia.MockMedia.last_request()

      assert [
               %{
                 "parts" => [
                   %{
                     "inlineData" => %{
                       "mimeType" => "image/jpeg",
                       "data" => encoded_jpeg
                     }
                   },
                   %{"text" => "make the sky golden"}
                 ]
               }
             ] = req["contents"]

      assert encoded_jpeg == Base.encode64(raw_jpeg)

      # Text-to-image without input_images sends only the text part
      assert {:ok, _} = ImageGen.generate("a golden sky", config: cfg)

      assert [%{"parts" => [%{"text" => "a golden sky"}]}] =
               SalixMedia.MockMedia.last_request()["contents"]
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

      assert is_binary(default_system) and byte_size(default_system) > 0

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

      assert is_binary(fallback_query) and byte_size(fallback_query) > 0
    end
  end
end
