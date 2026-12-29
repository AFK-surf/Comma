defmodule SalixAgent.MediaSettingsTest do
  @moduledoc """
  An Agent's model choice takes the platform's media settings, which
  give it image, video, vision and analysis models, and image input follows
  the chosen model.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{MediaSettings, ModelChoice}

  setup do
    start_supervised!(SalixStore.S3.Fake)
    {:ok, tenant: SalixAgent.TestSupport.new_tenant_id()}
  end

  test "a model choice takes the platform's media settings", %{tenant: tenant} do
    {:ok, choice} = ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-5.5"}, tenant)

    assert {:ok, media} = ModelChoice.media(choice, tenant)
    assert media["image_config"] == %{}
    assert media["analyze_config"] == %{}
    assert media["supports_images"] == true

    image = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"base_url" => "https://images.example.test/v1"}
    }

    analyze = %{"endpoint" => "https://llm.example.test/v1", "model" => "gpt-5.4-nano"}

    assert {:ok, _} = MediaSettings.put(%{"image_config" => image, "analyze_config" => analyze})

    assert {:ok, media} = ModelChoice.media(choice, tenant)
    assert media["image_config"] == image
    assert SalixAgent.MediaResolver.generation_configured?(media["image_config"])
    # The platform pays for analysis, as for any model choice.
    assert media["analyze_config"] == Map.put(analyze, "credential_scope", "platform")

    # Clearing a purpose turns it off; an unknown purpose is refused.
    assert {:ok, settings} =
             MediaSettings.put(%{"image_config" => nil, "analyze_config" => analyze})

    refute Map.has_key?(settings, "image_config")
    assert {:error, :invalid_media_settings} = MediaSettings.put(%{"audio_config" => %{}})
  end

  test "image_ops_config validates op keys, propagates through ModelChoice.media, and falls back in MediaResolver",
       %{tenant: tenant} do
    {:ok, choice} = ModelChoice.choose(%{"kind" => "catalog", "model" => "gpt-5.5"}, tenant)

    default_image = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "provider_config" => %{"base_url" => "https://images.example.test/v1"}
    }

    gemini_edit = %{
      "provider" => "gemini",
      "model" => "nano-banana-2.1",
      "provider_config" => %{"base_url" => "https://gemini.example.test/v1beta"}
    }

    split_bg = %{
      "provider" => "gemini",
      "model" => "nano-banana-bg",
      "provider_config" => %{"base_url" => "https://gemini.example.test/v1beta"}
    }

    # Unknown op keys, non-map op configs, bad field types, or spoofed tenant scope keys are refused.
    assert {:error, :invalid_media_settings} =
             MediaSettings.put(%{"image_ops_config" => %{"unknown_op" => gemini_edit}})

    assert {:error, :invalid_media_settings} =
             MediaSettings.put(%{"image_ops_config" => %{"quick_edit" => "not-a-map"}})

    assert {:error, :invalid_media_settings} =
             MediaSettings.put(%{
               "image_ops_config" => %{
                 "quick_edit" => Map.put(gemini_edit, "credential_scope", "tenant")
               }
             })

    assert {:error, :invalid_media_settings} =
             MediaSettings.put(%{
               "image_ops_config" => %{
                 "quick_edit" => %{"provider" => %{"nested" => true}, "model" => "m"}
               }
             })

    # Malformed legacy values never crash generation_configured? and fall back to image_config.
    refute SalixAgent.MediaResolver.generation_configured?(%{
             "provider" => %{"bad" => 1},
             "model" => "m",
             "provider_config" => %{"base_url" => "https://example.test"}
           })

    assert SalixAgent.MediaResolver.image_op_config(
             %{
               "image_config" => default_image,
               "image_ops_config" => %{
                 "quick_edit" => %{
                   "provider" => %{"bad" => 1},
                   "model" => "m",
                   "provider_config" => %{"base_url" => "https://example.test"}
                 }
               }
             },
             "quick_edit"
           ) == default_image

    assert {:ok, saved} =
             MediaSettings.put(%{
               "image_config" => default_image,
               "image_ops_config" => %{
                 "quick_edit" => gemini_edit,
                 "split_layers" => split_bg,
                 "upscale" => %{}
               }
             })

    # Empty op entries are stripped on save.
    assert saved["image_ops_config"] == %{
             "quick_edit" => gemini_edit,
             "split_layers" => split_bg
           }

    assert {:ok, media} = ModelChoice.media(choice, tenant)
    assert SalixAgent.MediaResolver.image_op_config(media, "quick_edit") == gemini_edit
    assert SalixAgent.MediaResolver.image_op_config(media, "remove_bg") == default_image
    assert SalixAgent.MediaResolver.image_op_config(media, "split_layers_foreground") == split_bg
    assert SalixAgent.MediaResolver.image_op_config(media, "split_layers_background") == split_bg

    # Clearing all op entries drops image_ops_config.
    assert {:ok, cleared} =
             MediaSettings.put(%{
               "image_config" => default_image,
               "image_ops_config" => %{"quick_edit" => nil}
             })

    refute Map.has_key?(cleared, "image_ops_config")
  end
end
