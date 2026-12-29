defmodule SalixAgent.LLMErrorClassificationTest do
  @moduledoc """
  HTTP failure classification at the LLM seam: overflow phrasings must map to
  `context_overflow` (the category the auto-compaction recovery consumes) —
  a provider whose wording isn't recognized leaves its session permanently
  wedged over the context limit.
  """
  use SystemsClock.Case, async: true

  alias SalixAgent.LLM.Error

  test "structured and JSON provider error envelopes classify before diagnostic truncation" do
    cases = [
      {"openai_chat",
       %{"error" => %{"code" => "context_length_exceeded", "message" => "request rejected"}}},
      {"openai_responses", %{"error" => %{"code" => "model_context_window_exceeded"}}},
      {"anthropic",
       %{
         "type" => "error",
         "error" => %{
           "type" => "invalid_request_error",
           "message" => "prompt is too long: 210000 tokens > 200000 maximum"
         }
       }},
      {"gemini",
       %{
         "error" => %{
           "status" => "INVALID_ARGUMENT",
           "message" =>
             "The input token count (210000) exceeds the maximum number of tokens allowed (200000)."
         }
       }},
      {"bedrock", %{"message" => "Input is too long for requested model."}},
      # Volces Ark (OpenAI-compatible) oversized-request phrasing.
      {"openai_chat",
       %{
         "error" => %{
           "code" => "InvalidParameter",
           "message" => "Total tokens of image and text exceed max message tokens.",
           "type" => "BadRequest"
         }
       }}
    ]

    for {provider, body} <- cases, value <- [body, Jason.encode!(body)] do
      assert {:error, %{"category" => "context_overflow", "retryable" => false}} =
               Error.http(provider, 400, value)
    end

    body = %{
      "padding" => String.duplicate("x", 5000),
      "error" => %{"code" => "context_length_exceeded"}
    }

    assert {:error, %{"category" => "context_overflow"} = meta} =
             Error.http("openai_chat", 400, body)

    assert byte_size(meta["body"]) <= 4096
  end

  test "an exhausted provider account is recognized and stops retries" do
    for {provider, status, body} <- [
          {"anthropic", 400,
           %{
             "type" => "error",
             "error" => %{
               "type" => "invalid_request_error",
               "message" =>
                 "Your credit balance is too low to access the Anthropic API. Please go to Plans & Billing to upgrade or purchase credits."
             }
           }},
          {"anthropic", 400, %{"type" => "billing_error", "message" => "billing issue"}},
          {"openai_chat", 429,
           %{
             "error" => %{
               "message" =>
                 "You exceeded your current quota, please check your plan and billing details.",
               "type" => "insufficient_quota",
               "code" => "insufficient_quota"
             }
           }},
          {"openai_chat", 402, %{"error" => %{"message" => "Payment required"}}}
        ] do
      assert {:error, meta} = Error.http(provider, status, body)
      assert Error.provider_quota_exhausted?(meta)

      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "provider_quota_exhausted",
                "retryable" => false
              }} = Error.provider_quota({:error, meta})
    end
  end

  # Google AI Studio answers a model that the free tier does not include with a
  # 429 whose quota limit is 0. Retries cannot succeed.
  @google_zero_quota %{
    "error" => %{
      "code" => 429,
      "message" =>
        "You exceeded your current quota, please check your plan and billing details. For more information on this error, head to: https://ai.google.dev/gemini-api/docs/rate-limits.\n* Quota exceeded for metric: generativelanguage.googleapis.com/generate_content_free_tier_requests, limit: 0, model: gemini-4-neon\nPlease retry in 7.5s.",
      "status" => "RESOURCE_EXHAUSTED"
    }
  }

  test "a Google quota with a zero limit stops like an exhausted account" do
    for body <- [Jason.encode!([@google_zero_quota]), Jason.encode!(@google_zero_quota)] do
      assert {:error, meta} = Error.http("gemini", 429, body)
      assert Error.provider_quota_exhausted?(meta)

      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "provider_quota_exhausted",
                "retryable" => false
              }} = Error.provider_quota({:error, meta})

      assert {:ok, "provider_quota_exhausted", nil} = Error.account_provider_error(meta)
    end
  end

  # Google AI Studio answers every call of a project past its monthly spend cap
  # with a 429 and no quota limit. Retries cannot succeed until an operator
  # raises the cap.
  @google_spend_cap %{
    "error" => %{
      "code" => 429,
      "message" =>
        "Your project has exceeded its monthly spending cap. Please go to AI Studio at https://aistudio.google.com/spend to manage your project spend cap. Learn more at https://aistudio.google.com/docs/billing#project-spend-caps. ",
      "status" => "RESOURCE_EXHAUSTED"
    }
  }

  test "a Google project past its monthly spend cap stops a platform model call without retries" do
    for body <- [Jason.encode!([@google_spend_cap]), Jason.encode!(@google_spend_cap)] do
      assert {:error, %{"category" => "retryable_provider_error"} = meta} =
               Error.http("openai_chat", 429, body)

      assert Error.provider_quota_exhausted?(meta)

      assert {:error,
              %{
                "error_class" => "billing_unavailable",
                "reason" => "model_unavailable",
                "retryable" => false
              } = stopped} = Error.platform_provider_quota({:error, meta})

      refute Error.retryable?(stopped)
      assert {:ok, "model_unavailable", nil} = Error.account_provider_error(stopped)
    end
  end

  test "a Google quota with a nonzero limit stays a retryable rate limit" do
    message = @google_zero_quota["error"]["message"]

    for message <- [
          String.replace(message, "limit: 0,", "limit: 15,"),
          String.replace(message, "limit: 0,", "limit: 0.5,"),
          "You exceeded your current quota, please check your plan and billing details."
        ] do
      body = Jason.encode!(put_in(@google_zero_quota, ["error", "message"], message))
      assert {:error, meta} = Error.http("gemini", 429, body)
      refute Error.provider_quota_exhausted?(meta)
      assert {:error, ^meta} = Error.provider_quota({:error, meta})
    end

    # Only a quota refusal status means the zero limit is the provider's answer.
    for status <- [400, 500] do
      assert {:error, meta} = Error.http("gemini", status, "quota exceeded limit: 0")
      refute Error.provider_quota_exhausted?(meta)
    end
  end

  test "account_provider_error classifies subscription-pool 402/429 quota exhaustion as subscription_quota_exhausted" do
    {:error, raw} = Error.http("anthropic", 402, %{"error" => %{"message" => "Payment required"}})
    {:error, stopped} = Error.provider_quota({:error, raw})
    sub_meta = Map.put(stopped, "funding", %{"source" => "claude"})

    assert {:ok, "subscription_quota_exhausted", nil} = Error.account_provider_error(sub_meta)

    {:error, raw_429} =
      Error.http("openai_chat", 429, %{
        "error" => %{"type" => "insufficient_quota", "message" => "insufficient_quota"}
      })

    assert {:ok, "subscription_quota_exhausted", nil} =
             Error.account_provider_error(Map.put(raw_429, "funding", %{"source" => "codex"}))
  end

  test "account_provider_error keeps API key 402/429 quota exhaustion as provider_quota_exhausted" do
    {:error, raw} = Error.http("anthropic", 402, %{"error" => %{"message" => "Payment required"}})
    {:error, stopped} = Error.provider_quota({:error, raw})

    key_meta =
      Map.put(stopped, "funding", %{
        "source" => "claude",
        "profile_id" => "sub_key_123",
        "profile_name" => "My Claude Key"
      })

    assert {:ok, "provider_quota_exhausted", nil} = Error.account_provider_error(key_meta)
    assert {:ok, "provider_quota_exhausted", nil} = Error.account_provider_error(stopped)
  end

  test "account_provider_error classifies platform-funded model_unavailable as platform_model_unavailable" do
    {:error, raw} =
      Error.http("openai_chat", 402, %{"error" => %{"message" => "Payment required"}})

    {:error, stopped} = Error.platform_provider_quota({:error, raw})
    platform_meta = Map.put(stopped, "funding", %{"source" => "platform"})

    assert {:ok, "platform_model_unavailable", nil} = Error.account_provider_error(platform_meta)

    non_platform_meta = Map.put(stopped, "funding", %{"source" => "codex"})
    assert {:ok, "model_unavailable", nil} = Error.account_provider_error(non_platform_meta)
  end
end
