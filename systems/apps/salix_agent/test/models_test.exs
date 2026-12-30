defmodule SalixAgent.ModelsTest do
  use SystemsClock.Case, async: true

  alias SalixAgent.Models

  test "Helium gateway requests share the Google model identity" do
    for request <- ~w(google-ai-studio/gemini-4-helium google-vertex-ai/google/gemini-helium) do
      assert {:ok, "gemini-helium"} = Models.catalog_id("cloudflare-ai-gateway", request)

      usage = %{
        "prompt_tokens" => 2000,
        "cache_read_input_tokens" => 1000,
        "completion_tokens" => 1000
      }

      assert_in_delta SalixAgent.ModelReferencePrices.estimate_calls(request, usage, 0),
                      0.009075,
                      1.0e-10
    end

    assert {:ok, "gemini-helium"} = Models.catalog_id("gemini", "gemini-helium")
  end

  test "Vertex aliases resolve only for known Gemini requests at the Cloudflare gateway" do
    for id <- ~w(gemini-4-hydrogen gemini-4-neon gemini-3.8-flash) do
      assert {:ok, ^id} =
               Models.catalog_id("cloudflare-ai-gateway", "google-vertex-ai/google/" <> id)

      assert {:ok, %{"model" => request}} = Models.route(id, "cloudflare-ai-gateway")
      assert request == "google-ai-studio/" <> id
    end

    assert :error =
             Models.catalog_id("cloudflare-ai-gateway", "google-vertex-ai/google/gemini-unknown")

    assert :error = Models.catalog_id("openrouter", "google-vertex-ai/google/gemini-helium")
  end

  test "one catalog model carries each source's own request id" do
    assert {:ok, %{"model" => "gpt-5.6-sol", "protocol" => "responses"}} =
             Models.route("gpt-5.6-sol", "openai")

    assert {:ok, %{"model" => "openai/gpt-5.6-sol"}} = Models.route("gpt-5.6-sol", "openrouter")
    assert {:ok, %{"model" => "gpt-5.6-sol"}} = Models.route("gpt-5.6-sol", "codex")
    assert {:ok, %{"kind" => "subscription"}} = Models.source("codex")
  end

  test "served_by lists only models some given source can reach" do
    served = Models.served_by(["deepseek"])

    assert Enum.any?(served, &(&1["id"] == "deepseek-v4-pro"))
    refute Enum.any?(served, &(&1["vendor"] == "openai"))
    assert Models.served_by([]) == []
  end

  test "GPT-6.3 Astra has a Codex route and appears among recent models" do
    assert {:ok, %{"release_date" => "2026-12-11"} = model} = Models.get("gpt-6.3-astra")

    assert {:ok, %{"model" => "gpt-6.3-astra", "protocol" => "responses"}} =
             Models.route("gpt-6.3-astra", "codex")

    assert Models.recent?(model, ~D[2026-12-12])
    assert model in Models.listed(~D[2026-12-12])
  end

  test "DeepSeek V4.1 Flash 1214 routes via DeepSeek, OpenRouter, and Hugging Face" do
    assert {:ok, %{"name" => "DeepSeek V4.1 Flash 1214", "release_date" => "2026-12-14"} = flash} =
             Models.get("deepseek-flash")

    assert {:ok, %{"model" => "deepseek-flash", "protocol" => "chat_completions"}} =
             Models.route("deepseek-flash", "deepseek")

    assert {:ok, %{"name" => "DeepSeek V4.1 Flash 1214", "release_date" => "2026-12-14"} = pinned} =
             Models.get("deepseek-v4.1-flash-1214")

    assert {:ok,
            %{
              "model" => "deepseek/deepseek-v4.1-flash-1214",
              "protocol" => "chat_completions"
            }} = Models.route("deepseek-v4.1-flash-1214", "openrouter")

    assert {:ok,
            %{
              "model" => "deepseek-ai/DeepSeek-V4.1-Flash-1214",
              "protocol" => "chat_completions"
            }} = Models.route("deepseek-v4.1-flash-1214", "huggingface")

    assert Models.recent?(flash, ~D[2026-12-14])
    assert Models.recent?(pinned, ~D[2026-12-14])
    assert flash in Models.listed(~D[2026-12-14])
    assert pinned in Models.listed(~D[2026-12-14])
  end

  test "Claude Opus 5.6 and Sonnet 5.6 route via Anthropic, Claude subscription, and gateways" do
    for {id, name, openrouter_id} <- [
          {"claude-opus-5-6", "Opus 5.6", "anthropic/claude-opus-5.6"},
          {"claude-sonnet-5-6", "Sonnet 5.6", "anthropic/claude-sonnet-5.6"}
        ] do
      assert {:ok, %{"name" => ^name, "release_date" => "2026-12-21"} = model} = Models.get(id)

      assert {:ok, %{"model" => ^id, "protocol" => "anthropic"}} = Models.route(id, "anthropic")
      assert {:ok, %{"model" => ^id, "protocol" => "anthropic"}} = Models.route(id, "claude")

      assert {:ok, %{"model" => ^openrouter_id, "protocol" => "anthropic"}} =
               Models.route(id, "openrouter")

      assert {:ok, %{"model" => ^openrouter_id, "protocol" => "anthropic"}} =
               Models.route(id, "vercel-ai-gateway")

      assert {:ok, %{"model" => ^id, "protocol" => "anthropic"}} = Models.route(id, "opencode")

      assert {:ok, %{"model" => ^id, "protocol" => "anthropic"}} =
               Models.route(id, "cloudflare-ai-gateway")

      assert Models.recent?(model, ~D[2026-12-24])
      assert model in Models.listed(~D[2026-12-24])
    end
  end

  test "every route names a source and a protocol Salix speaks" do
    for model <- Models.list(), {source, route} <- model["routes"] do
      assert {:ok, _} = Models.source(source), "#{model["id"]} routes to unknown #{source}"
      assert route["protocol"] in ~w(anthropic chat_completions responses)
      assert is_binary(route["model"]) and route["model"] != ""
    end
  end

  # The clients read the whole catalog with one schema, where a token limit is a number or left out:
  # one null fails the read and the Model & API page shows nothing.
  test "every token limit is a positive number" do
    for model <- Models.list(), field <- ~w(context_tokens max_tokens) do
      value = model[field]
      assert is_integer(value) and value > 0, "#{model["id"]} #{field} is #{inspect(value)}"
    end
  end

  test "recent? and listed hide models older than 3 months while keeping them in list and get" do
    as_of = ~D[2026-12-10]
    assert Models.recent?(%{"release_date" => "2026-09-10"}, as_of)
    refute Models.recent?(%{"release_date" => "2026-09-09"}, as_of)
    refute Models.recent?(%{}, as_of)
    refute Models.recent?(%{"release_date" => "not-a-date"}, as_of)

    listed_ids = MapSet.new(Models.listed(as_of), & &1["id"])
    assert MapSet.member?(listed_ids, "gpt-6.1-sol")
    assert MapSet.member?(listed_ids, "gpt-6.2-astra")
    assert MapSet.member?(listed_ids, "gpt-6.2-sol")
    assert MapSet.member?(listed_ids, "claude-opus-5-5")
    assert MapSet.member?(listed_ids, "gemini-4-neon")
    refute MapSet.member?(listed_ids, "gpt-5.6-sol")
    refute MapSet.member?(listed_ids, "gpt-4o")
    refute MapSet.member?(listed_ids, "claude-haiku-4-5")

    assert {:ok, %{"id" => "gpt-5.6-sol"}} = Models.get("gpt-5.6-sol")
    assert length(Models.listed(as_of)) < length(Models.list())

    annotated = Map.new(Models.with_listed(Models.list(), as_of), &{&1["id"], &1["listed"]})
    assert map_size(annotated) == length(Models.list())
    assert annotated["gpt-6.1-sol"] == true
    assert annotated["gpt-6.2-astra"] == true
    assert annotated["gpt-6.2-sol"] == true
    assert annotated["gpt-terra-latest"] == true
    assert annotated["gpt-4o"] == false
    assert annotated["o1-pro"] == false

    # Crossing past the latest snapshot release_date + 3 months keeps the true cutoff
    # rather than rolling back and resurfacing older models overnight.
    latest =
      Models.list()
      |> Enum.map(& &1["release_date"])
      |> Enum.filter(&is_binary/1)
      |> Enum.max()
      |> Date.from_iso8601!()

    boundary = Date.shift(latest, month: 3)
    past = Date.add(boundary, 1)
    assert Models.listed(boundary) != []
    assert Enum.all?(Models.listed(boundary), &(&1["release_date"] == Date.to_iso8601(latest)))
    assert Models.listed(past) == []
    assert Enum.all?(Models.with_listed(Models.list(), past), &(&1["listed"] == false))
  end
end
