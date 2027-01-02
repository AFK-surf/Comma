defmodule SalixLlm.UsageTest do
  use SystemsClock.Case, async: true

  test "chat usage normalizes cache fields like Willow" do
    assert_usage(
      SalixLlm.Usage.openai(%{
        "prompt_tokens" => 100,
        "completion_tokens" => 5,
        "total_tokens" => 105,
        "prompt_tokens_details" => %{"cached_tokens" => 80}
      }),
      100,
      5,
      105,
      80,
      0
    )

    assert_usage(
      SalixLlm.Usage.openai(%{
        "prompt_tokens" => 194,
        "completion_tokens" => 2,
        "total_tokens" => 196,
        "prompt_tokens_details" => %{"cached_tokens" => 50, "cache_write_tokens" => 30}
      }),
      194,
      2,
      196,
      50,
      30
    )

    assert_usage(
      SalixLlm.Usage.openai(%{
        "input_tokens" => 21,
        "cache_read_input_tokens" => 80,
        "cache_creation_input_tokens" => 7,
        "output_tokens" => 5
      }),
      108,
      5,
      113,
      80,
      7
    )

    assert_usage(
      SalixLlm.Usage.openai(%{
        "uncached_input_tokens" => 21,
        "cache_read_input_tokens" => 80,
        "cache_creation" => %{
          "ephemeral_5m_input_tokens" => 4,
          "ephemeral_1h_input_tokens" => 3
        },
        "output_tokens" => 5
      }),
      108,
      5,
      113,
      80,
      7
    )
  end

  test "responses usage reads input token details cache counters" do
    assert_usage(
      SalixLlm.Usage.responses(%{
        "input_tokens" => 100,
        "input_tokens_details" => %{"cached_tokens" => 80, "cache_write_tokens" => 7},
        "output_tokens" => 5,
        "total_tokens" => 105
      }),
      100,
      5,
      105,
      80,
      7
    )
  end

  test "chat response usage merges Gemini-style usage metadata" do
    assert_usage(
      SalixLlm.Usage.openai_chat(%{
        "choices" => [%{"message" => %{"content" => "ok"}}],
        "usageMetadata" => %{
          "promptTokenCount" => 696_219,
          "cachedContentTokenCount" => 696_190,
          "candidatesTokenCount" => 214,
          "totalTokenCount" => 696_433
        }
      }),
      696_219,
      214,
      696_433,
      696_190,
      0
    )

    assert_usage(
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{"prompt_tokens" => 30, "completion_tokens" => 4, "total_tokens" => 34},
        "usageMetadata" => %{"cachedContentTokenCount" => 20}
      }),
      30,
      4,
      34,
      20,
      0
    )
  end

  test "Responses distinguishes missing counters from explicit zero" do
    missing = SalixLlm.Usage.responses(%{})
    assert missing["usage_reported"]
    refute missing["prompt_tokens_reported"]
    refute missing["completion_tokens_reported"]
    refute missing["cache_read_tokens_reported"]
    assert missing["cache_read_input_tokens"] == 0
    assert missing["reasoning_tokens"] == nil

    usage =
      SalixLlm.Usage.responses(%{
        "input_tokens" => 100,
        "output_tokens" => 40,
        "input_tokens_details" => %{"cached_tokens" => 0},
        "output_tokens_details" => %{"reasoning_tokens" => 30}
      })

    assert usage["cache_read_tokens_reported"]
    assert usage["cache_read_input_tokens"] == 0
    assert usage["reasoning_tokens"] == 30
    assert usage["completion_tokens"] == 40
  end

  test "reconciles exclusive vs inclusive reasoning tokens across chat, Gemini native, Responses, and SiteProxy" do
    # Vertex Helium non-stream (production sample 1): reasoning is excluded from completion_tokens.
    vertex_sample = %{
      "prompt_tokens" => 97,
      "completion_tokens" => 17,
      "completion_tokens_details" => %{"reasoning_tokens" => 34},
      "total_tokens" => 148
    }

    u1 = SalixLlm.Usage.openai_chat(%{"usage" => vertex_sample})
    assert_usage(u1, 97, 51, 148, 0, 0)
    assert u1["reasoning_tokens"] == 34
    # Re-normalizing is idempotent and never double-counts reasoning tokens.
    assert SalixLlm.Usage.openai(u1) == u1

    # Vertex Helium stream (production sample 2).
    u2 =
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{
          "prompt_tokens" => 42,
          "completion_tokens" => 6,
          "completion_tokens_details" => %{"reasoning_tokens" => 30},
          "total_tokens" => 78
        }
      })

    assert_usage(u2, 42, 36, 78, 0, 0)
    assert u2["reasoning_tokens"] == 30

    # Vertex Helium with cache hit.
    u_cached =
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{
          "prompt_tokens" => 100,
          "completion_tokens" => 20,
          "prompt_tokens_details" => %{"cached_tokens" => 80},
          "completion_tokens_details" => %{"reasoning_tokens" => 30},
          "total_tokens" => 150
        }
      })

    assert_usage(u_cached, 100, 50, 150, 80, 0)
    assert u_cached["reasoning_tokens"] == 30

    # Gemini native usageMetadata: candidatesTokenCount excludes thoughtsTokenCount.
    u_gemini =
      SalixLlm.Usage.openai_chat(%{
        "usageMetadata" => %{
          "promptTokenCount" => 100,
          "candidatesTokenCount" => 20,
          "thoughtsTokenCount" => 30,
          "totalTokenCount" => 150
        }
      })

    assert_usage(u_gemini, 100, 50, 150, 0, 0)
    assert u_gemini["reasoning_tokens"] == 30

    # OpenAI Chat: completion_tokens already includes reasoning_tokens (never double-count).
    openai_chat_inclusive = %{
      "prompt_tokens" => 100,
      "completion_tokens" => 50,
      "completion_tokens_details" => %{"reasoning_tokens" => 30},
      "total_tokens" => 150
    }

    u_openai_chat = SalixLlm.Usage.openai_chat(%{"usage" => openai_chat_inclusive})
    assert_usage(u_openai_chat, 100, 50, 150, 0, 0)
    assert u_openai_chat["reasoning_tokens"] == 30

    # OpenAI Responses: output_tokens already includes reasoning_tokens.
    u_responses =
      SalixLlm.Usage.responses(%{
        "input_tokens" => 100,
        "output_tokens" => 50,
        "output_tokens_details" => %{"reasoning_tokens" => 30},
        "total_tokens" => 150
      })

    assert_usage(u_responses, 100, 50, 150, 0, 0)
    assert u_responses["reasoning_tokens"] == 30

    # Non-reasoning model.
    u_plain =
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{
          "prompt_tokens" => 100,
          "completion_tokens" => 20,
          "completion_tokens_details" => %{"reasoning_tokens" => 0},
          "total_tokens" => 120
        }
      })

    assert_usage(u_plain, 100, 20, 120, 0, 0)
    assert u_plain["reasoning_tokens"] == 0

    # Missing reasoning field with unexplained total gap: never infer output from total - prompt.
    u_gap =
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 20, "total_tokens" => 150}
      })

    assert_usage(u_gap, 100, 20, 150, 0, 0)
    refute Map.has_key?(u_gap, "reasoning_tokens")

    # Both usage (without reasoning details) and usageMetadata (with thoughtsTokenCount) present.
    u_both_split =
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{"prompt_tokens" => 97, "completion_tokens" => 17, "total_tokens" => 148},
        "usageMetadata" => %{
          "promptTokenCount" => 97,
          "candidatesTokenCount" => 17,
          "thoughtsTokenCount" => 34,
          "totalTokenCount" => 148
        }
      })

    assert_usage(u_both_split, 97, 51, 148, 0, 0)
    assert u_both_split["reasoning_tokens"] == 34

    # Both usage (with reasoning details) and usageMetadata (with thoughtsTokenCount) present.
    u_both_full =
      SalixLlm.Usage.openai_chat(%{
        "usage" => vertex_sample,
        "usageMetadata" => %{
          "promptTokenCount" => 97,
          "candidatesTokenCount" => 17,
          "thoughtsTokenCount" => 34,
          "totalTokenCount" => 148
        }
      })

    assert_usage(u_both_full, 97, 51, 148, 0, 0)
    assert u_both_full["reasoning_tokens"] == 34

    # SiteProxy uses the same normalization without dropping reasoning_tokens.
    proxy_vertex = SalixLlm.SiteProxy.normalize_usage(vertex_sample)
    assert proxy_vertex["completion_tokens"] == 51
    assert proxy_vertex["completion_tokens_details"] == %{"reasoning_tokens" => 34}

    proxy_openai = SalixLlm.SiteProxy.normalize_usage(openai_chat_inclusive)
    assert proxy_openai["completion_tokens"] == 50
    assert proxy_openai["completion_tokens_details"] == %{"reasoning_tokens" => 30}

    # 100% cache hit on split-input inclusive usage must not miscompute prompt=0 or double-count.
    u_full_cache =
      SalixLlm.Usage.openai(%{
        "input_tokens" => 0,
        "cache_read_input_tokens" => 100,
        "output_tokens" => 50,
        "output_tokens_details" => %{"reasoning_tokens" => 30},
        "total_tokens" => 150
      })

    assert_usage(u_full_cache, 100, 50, 150, 100, 0)
    assert u_full_cache["reasoning_tokens"] == 30

    # Extra total_tokens (e.g. tool-use prompt tokens) stays idempotent across SiteProxy -> Usage.openai.
    extra_total_raw = %{
      "prompt_tokens" => 100,
      "completion_tokens" => 20,
      "completion_tokens_details" => %{"reasoning_tokens" => 30},
      "total_tokens" => 200
    }

    u_extra = SalixLlm.Usage.openai(extra_total_raw)
    assert_usage(u_extra, 100, 50, 200, 0, 0)
    assert SalixLlm.Usage.openai(u_extra) == u_extra
    assert SalixLlm.Usage.openai(SalixLlm.SiteProxy.normalize_usage(extra_total_raw)) == u_extra

    # Inclusive provider with extra total_tokens does not double-count reasoning_tokens.
    u_inclusive_extra =
      SalixLlm.Usage.openai(%{
        "prompt_tokens" => 100,
        "completion_tokens" => 50,
        "completion_tokens_details" => %{"reasoning_tokens" => 30},
        "total_tokens" => 200
      })

    assert_usage(u_inclusive_extra, 100, 50, 200, 0, 0)
    assert u_inclusive_extra["reasoning_tokens"] == 30

    # Partial usage (completion_tokens=0) + usageMetadata must not double-count thoughtsTokenCount.
    u_partial_merge =
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 0, "total_tokens" => 194},
        "usageMetadata" => %{
          "promptTokenCount" => 100,
          "candidatesTokenCount" => 20,
          "thoughtsTokenCount" => 34,
          "totalTokenCount" => 194
        }
      })

    assert_usage(u_partial_merge, 100, 54, 194, 0, 0)
    assert u_partial_merge["reasoning_tokens"] == 34

    # String-encoded int64 token counts (Protobuf-JSON) still reconcile reasoning_tokens.
    u_strings =
      SalixLlm.Usage.openai_chat(%{
        "usage" => %{
          "prompt_tokens" => "97",
          "completion_tokens" => "17",
          "completion_tokens_details" => %{"reasoning_tokens" => "34"},
          "total_tokens" => "148"
        }
      })

    assert_usage(u_strings, 97, 51, 148, 0, 0)
    assert u_strings["reasoning_tokens"] == 34
  end

  defp assert_usage(usage, prompt, completion, total, cache_read, cache_write) do
    assert usage["prompt_tokens"] == prompt
    assert usage["completion_tokens"] == completion
    assert usage["total_tokens"] == total
    assert usage["cache_read_input_tokens"] == cache_read
    assert usage["cache_write_input_tokens"] == cache_write
  end
end
