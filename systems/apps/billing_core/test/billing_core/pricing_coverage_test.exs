defmodule BillingCore.PricingCoverageTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{HostedModels, Pricing, PricingCoverage, Repo, RepoCharges}

  @at ~U[2026-12-28 00:00:00Z]
  @catalog_path Path.expand("../../../salix_agent/priv/model_catalog.json", __DIR__)
  @provider_source_aliases %{
    "gemini" => ["gemini", "google"],
    "kimi" => ["kimi", "moonshotai", "moonshotai-cn", "kimi-code"],
    "glm" => ["glm", "zai", "zai-coding-cn"]
  }

  defmodule FailingSQL do
    def query!(_repo, _sql, _params, _opts), do: raise(DBConnection.ConnectionError, "down")
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    Ecto.Migrator.run(Repo, :up, all: true)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    :ok
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    :ok
  end

  test "media coverage requires matching active components and meter units" do
    routes = [{"image", "image"}, {"video", "second"}, {"audio", "second"}, {"3d", "request"}]

    entries =
      for {kind, unit} <- routes do
        %{
          resource_kind: kind,
          provider: "coverage-fixture",
          sku: "generation",
          component: "output",
          meter_unit: unit,
          effective_at: "2026-12-27T00:00:00Z",
          expires_at: "2026-12-29T00:00:00Z",
          usd_micros_per_unit: "1.50"
        }
      end

    contents = JSON.encode!(%{batch_version: 1, entries: entries})
    assert :ok = BillingCore.PriceCatalog.project(Repo, contents)

    for {kind, unit} <- routes do
      opts = [at: @at, required_components: [{"output", unit}]]

      assert {:ok, %{complete?: true, priced_components: ["output"], missing_components: []}} =
               PricingCoverage.check_media_route(kind, "coverage-fixture", "generation", opts)

      for missing_opts <- [
            Keyword.put(opts, :required_components, [{"output", "token"}]),
            Keyword.put(opts, :at, ~U[2026-12-29 00:00:00Z]),
            Keyword.put(opts, :at, ~U[2026-12-26 00:00:00Z])
          ] do
        assert {:ok, %{complete?: false, priced_components: [], missing_components: ["output"]}} =
                 PricingCoverage.check_media_route(
                   kind,
                   "coverage-fixture",
                   "generation",
                   missing_opts
                 )
      end
    end
  end

  describe "required_components/3" do
    test "always requires input and output and includes declared price/component entries" do
      assert PricingCoverage.required_components("deepseek", "deepseek-flash") == ~w(input output)

      assert PricingCoverage.required_components("deepseek", "deepseek-flash", %{
               "price" => %{"input" => 0.15, "output" => 0.6, "cache_read" => 0.003}
             }) == ~w(input output cache_read)

      assert PricingCoverage.required_components("openai", "gpt-5.4", %{
               components: [:cache_read, :cache_write]
             }) == ~w(input output cache_read cache_write)
    end

    test "adds cache_write_1h whenever cache_write is required or price metadata is omitted on Anthropic routes" do
      meta = %{
        "price" => %{"input" => 4, "output" => 20, "cache_read" => 0.2, "cache_write" => 5}
      }

      for {provider, sku} <- [
            {"anthropic", "claude-opus-5-6"},
            {"openrouter", "anthropic/claude-opus-5.6"},
            {"cloudflare-ai-gateway", "claude-opus-5-6"},
            {"vercel-ai-gateway", "anthropic/claude-opus-5.6"},
            {"opencode", "claude-opus-5-6"},
            {"azure-openai", "claude-opus-5-6"}
          ] do
        assert PricingCoverage.required_components(provider, sku, meta) ==
                 ~w(input output cache_read cache_write cache_write_1h)
      end

      # Without price/components metadata, Anthropic/Claude routes still require cache_write_1h.
      for {provider, sku, partial_meta} <- [
            {"anthropic", "claude-opus-5-6", %{}},
            {"vercel-ai-gateway", "anthropic/claude-opus-4", %{"vendor" => "anthropic"}},
            {"openrouter", "anthropic/claude-haiku-3", %{}}
          ] do
        assert PricingCoverage.required_components(provider, sku, partial_meta) ==
                 ~w(input output cache_write_1h)
      end

      # Explicit price map without cache_write honors the explicit declaration.
      assert PricingCoverage.required_components("anthropic", "claude-opus-5-6", %{
               "price" => %{"input" => 4, "output" => 20}
             }) == ~w(input output)
    end

    test "expands tiered models to both short_context and long_context" do
      meta = %{"price" => %{"input" => 1, "output" => 5, "cache_read" => 0.1, "cache_write" => 1}}

      assert PricingCoverage.required_components("openai", "gpt-6-astra", meta) == [
               "input:short_context",
               "input:long_context",
               "output:short_context",
               "output:long_context",
               "cache_read:short_context",
               "cache_read:long_context",
               "cache_write:short_context",
               "cache_write:long_context"
             ]

      assert PricingCoverage.required_components("openrouter", "anthropic/claude-haiku-5.5", meta) ==
               [
                 "input:short_context",
                 "input:long_context",
                 "output:short_context",
                 "output:long_context",
                 "cache_read:short_context",
                 "cache_read:long_context",
                 "cache_write:short_context",
                 "cache_write:long_context",
                 "cache_write_1h:short_context",
                 "cache_write_1h:long_context"
               ]
    end
  end

  describe "check_llm_route/3" do
    test "resolves exact prices and pass-through gateway fallbacks" do
      meta = %{
        "price" => %{"input" => 1, "output" => 5, "cache_read" => 0.1, "cache_write" => 1.25}
      }

      assert {:ok, %{complete?: true, missing_components: [], priced_components: priced}} =
               PricingCoverage.check_llm_route("deepseek", "deepseek-flash",
                 at: @at,
                 model_meta: %{
                   "price" => %{"input" => 0.15, "output" => 0.6, "cache_read" => 0.003}
                 }
               )

      assert priced == ~w(cache_read input output)

      # OpenRouter and Cloudflare AI Gateway inherit upstream vendor prices.
      for {provider, sku} <- [
            {"openrouter", "openai/gpt-6.1-terra"},
            {"cloudflare-ai-gateway", "gpt-6.1-terra"},
            {"openrouter", "anthropic/claude-fable-5.2"},
            {"cloudflare-ai-gateway", "claude-fable-5-2"}
          ] do
        assert {:ok, %{complete?: true, missing_components: []}} =
                 PricingCoverage.check_llm_route(provider, sku, at: @at, model_meta: meta)
      end

      # Non-pass-through gateway SKUs do not fall back to upstream.
      for {provider, sku} <- [
            {"openrouter", "~deepseek/deepseek-flash-latest"},
            {"openrouter", "openai/gpt-5.4:free"},
            {"cloudflare-ai-gateway", "workers-ai/@cf/meta/llama-3"}
          ] do
        assert {:ok,
                %{complete?: false, priced_components: [], missing_components: ~w(input output)}} =
                 PricingCoverage.check_llm_route(provider, sku, at: @at)
      end
    end

    test "gateway flat price covers tiered models while direct vendor bare price does not" do
      # Before seeded GPT-6 Astra prices take effect (2026-06-01).
      early_at = ~U[2026-06-01 12:00:00Z]

      for component <- ~w(input output) do
        insert_price!(
          "openrouter",
          "openai/gpt-6-astra",
          component,
          ~U[2026-06-01 00:00:00Z],
          ~U[2026-06-02 00:00:00Z]
        )

        insert_price!(
          "openai",
          "gpt-6-astra",
          component,
          ~U[2026-06-01 00:00:00Z],
          ~U[2026-06-02 00:00:00Z]
        )
      end

      # Gateway flat price satisfies both short and long context (matches component_candidates/1).
      assert {:ok, %{complete?: true, missing_components: [], priced_components: gw_priced}} =
               PricingCoverage.check_llm_route("openrouter", "openai/gpt-6-astra", at: early_at)

      assert gw_priced ==
               ~w(input:long_context input:short_context output:long_context output:short_context)

      # Direct vendor bare price does NOT satisfy tiered lookup.
      assert {:ok, %{complete?: false, priced_components: [], missing_components: direct_missing}} =
               PricingCoverage.check_llm_route("openai", "gpt-6-astra", at: early_at)

      assert direct_missing == [
               "input:short_context",
               "input:long_context",
               "output:short_context",
               "output:long_context"
             ]

      # Explicit required_components also expands through Pricing.context_tiered?/2.
      assert {:ok,
              %{
                complete?: false,
                required_components: ^direct_missing,
                missing_components: ^direct_missing
              }} =
               PricingCoverage.check_llm_route("openai", "gpt-6-astra",
                 at: early_at,
                 required_components: ~w(input output)
               )

      # Verify 1:1 alignment with RepoCharges.charge_meter_event/1.
      assert {:ok, %{charged_credits: _}} =
               charge_repo("openrouter", "openai/gpt-6-astra", early_at,
                 input: 300_000,
                 output: 100
               )

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               charge_repo("openai", "gpt-6-astra", early_at, input: 300_000, output: 100)
    end

    test "tiered models missing :long_context are reported incomplete and waived_missing_pricing on charge" do
      early_at = ~U[2026-06-01 12:00:00Z]
      window_start = ~U[2026-06-01 00:00:00Z]
      window_end = ~U[2026-06-02 00:00:00Z]

      for {provider, sku, meta, long_prompt} <- [
            {"openai", "gpt-6-astra", %{}, 272_001},
            {"anthropic", "claude-haiku-5-5",
             %{"price" => %{"input" => 0.1, "output" => 0.5, "cache_write" => 0.125}}, 100_001}
          ] do
        short_only =
          PricingCoverage.required_components(provider, sku, meta)
          |> Enum.filter(&String.ends_with?(&1, ":short_context"))

        for comp <- short_only do
          insert_price!(provider, sku, comp, window_start, window_end)
        end

        assert {:ok, %{complete?: false, missing_components: missing}} =
                 PricingCoverage.check_llm_route(provider, sku, at: early_at, model_meta: meta)

        assert Enum.all?(missing, &String.ends_with?(&1, ":long_context"))
        assert "input:long_context" in missing
        assert "output:long_context" in missing

        # Long-context charge must also report waived_missing_pricing (1:1 alignment with settlement).
        assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
                 charge_repo(provider, sku, early_at, input: long_prompt, output: 100)
      end
    end

    test "Anthropic model missing cache_write_1h is incomplete with or without price metadata" do
      window_start = ~U[2026-06-01 00:00:00Z]
      window_end = ~U[2026-06-02 00:00:00Z]
      at = ~U[2026-06-01 12:00:00Z]
      sku = "claude-test-no-1h"

      for comp <- ~w(input output cache_read cache_write) do
        insert_price!("anthropic", sku, comp, window_start, window_end)
      end

      meta = %{
        "price" => %{"input" => 3, "output" => 15, "cache_read" => 0.3, "cache_write" => 3.75}
      }

      assert {:ok, %{complete?: false, missing_components: ["cache_write_1h"]}} =
               PricingCoverage.check_llm_route("anthropic", sku, at: at, model_meta: meta)

      # Even without model_meta["price"], Anthropic and gateway Claude routes require cache_write_1h.
      assert {:ok, %{complete?: false, missing_components: ["cache_write_1h"]}} =
               PricingCoverage.check_llm_route("anthropic", sku, at: at)

      assert {:ok, %{complete?: false, missing_components: ["cache_write_1h"]}} =
               PricingCoverage.check_llm_route("vercel-ai-gateway", "anthropic/" <> sku, at: at)

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               charge_repo("anthropic", sku, at,
                 input: 100,
                 output: 50,
                 cache_write_1h: 500
               )

      insert_price!("anthropic", sku, "cache_write_1h", window_start, window_end)

      assert {:ok, %{complete?: true, missing_components: []}} =
               PricingCoverage.check_llm_route("anthropic", sku, at: at, model_meta: meta)

      assert {:ok, %{complete?: true, missing_components: []}} =
               PricingCoverage.check_llm_route("vercel-ai-gateway", "anthropic/" <> sku, at: at)

      assert {:ok, %{charged_credits: credits}} =
               charge_repo("anthropic", sku, at,
                 input: 100,
                 output: 50,
                 cache_write_1h: 500
               )

      assert credits > 0
    end

    test "expired and future prices do not count as coverage" do
      sku = "windowed-model-test"
      start_at = ~U[2026-06-10 00:00:00Z]
      end_at = ~U[2026-06-20 00:00:00Z]

      for comp <- ~w(input output) do
        insert_price!("openai", sku, comp, start_at, end_at)
      end

      # Before effective_at -> uncovered and waived_missing_pricing.
      before_at = ~U[2026-06-09 23:59:59Z]

      assert {:ok, %{complete?: false, missing_components: ~w(input output)}} =
               PricingCoverage.check_llm_route("openai", sku, at: before_at)

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               charge_repo("openai", sku, before_at, input: 100, output: 50)

      # Exact effective_at -> covered and settled.
      assert {:ok, %{complete?: true, missing_components: []}} =
               PricingCoverage.check_llm_route("openai", sku, at: start_at)

      assert {:ok, %{charged_credits: _}} =
               charge_repo("openai", sku, start_at, input: 100, output: 50)

      # Exact expires_at -> half-open [effective_at, expires_at) so uncovered and waived_missing_pricing.
      assert {:ok, %{complete?: false, missing_components: ~w(input output)}} =
               PricingCoverage.check_llm_route("openai", sku, at: end_at)

      assert {:ok, %{status: "waived_missing_pricing", charged_credits: 0}} =
               charge_repo("openai", sku, end_at, input: 100, output: 50)
    end

    test "in-memory :catalog mode supports atom and string catalogs and account-specific overrides" do
      at = ~U[2026-12-28 00:00:00Z]

      atom_catalog = [
        %{
          resource_kind: :llm,
          provider: "openai",
          sku: "gpt-atom-test",
          component: :input,
          meter_unit: :token,
          usd_micros_per_unit: 1.0,
          effective_at: ~U[2026-01-01 00:00:00Z]
        },
        %{
          resource_kind: :llm,
          provider: "openai",
          sku: "gpt-atom-test",
          component: :output,
          meter_unit: :token,
          usd_micros_per_unit: 4.0,
          effective_at: ~U[2026-01-01 00:00:00Z]
        }
      ]

      assert {:ok,
              %{complete?: true, missing_components: [], priced_components: ~w(input output)}} =
               PricingCoverage.check_llm_route("openai", "gpt-atom-test",
                 at: at,
                 catalog: atom_catalog
               )

      for {component, rate} <- [input: 1.0, output: 4.0] do
        lookup = %{
          resource_kind: :llm,
          provider: "openai",
          sku: "gpt-atom-test",
          component: component,
          meter_unit: :token
        }

        assert {:ok, %{usd_micros_per_unit: ^rate}} =
                 Pricing.resolve_component(atom_catalog, "acct_atom", lookup, at)

        insert_price!(
          "openai",
          "gpt-atom-test",
          to_string(component),
          ~U[2026-01-01 00:00:00Z],
          nil,
          rate
        )
      end

      assert {:ok, %{id: ledger_id, charged_credits: 500}} =
               charge_repo("openai", "gpt-atom-test", at, input: 100, output: 100)

      assert %{rows: [[500, 500]]} =
               Ecto.Adapters.SQL.query!(
                 Repo,
                 "SELECT calculated_credits, charged_credits FROM credit_ledger WHERE id = $1",
                 [ledger_id]
               )

      # String catalog with global default + VIP account-specific override on the same component.
      string_catalog = [
        %{
          resource_kind: "llm",
          provider: "openai",
          sku: "gpt-acct-test",
          component: "input",
          meter_unit: "token",
          usd_micros_per_unit: 2.0,
          effective_at: ~U[2026-01-01 00:00:00Z]
        },
        %{
          billing_account_id: "acct_vip",
          resource_kind: "llm",
          provider: "openai",
          sku: "gpt-acct-test",
          component: "input",
          meter_unit: "token",
          usd_micros_per_unit: 1.0,
          effective_at: ~U[2026-01-01 00:00:00Z]
        },
        %{
          billing_account_id: "acct_vip",
          resource_kind: "llm",
          provider: "openai",
          sku: "gpt-acct-test",
          component: "output",
          meter_unit: "token",
          usd_micros_per_unit: 5.0,
          effective_at: ~U[2026-01-01 00:00:00Z]
        }
      ]

      # VIP account gets VIP input override + VIP output -> complete.
      assert {:ok, %{complete?: true, missing_components: []}} =
               PricingCoverage.check_llm_route("openai", "gpt-acct-test",
                 at: at,
                 catalog: string_catalog,
                 billing_account_id: "acct_vip"
               )

      lookup = %{
        resource_kind: :llm,
        provider: "openai",
        sku: "gpt-acct-test",
        component: :input,
        meter_unit: :token
      }

      assert {:ok, %{usd_micros_per_unit: 1.0}} =
               Pricing.resolve_component(string_catalog, "acct_vip", lookup, at)

      assert {:ok, %{usd_micros_per_unit: 5.0}} =
               Pricing.resolve_component(
                 string_catalog,
                 "acct_vip",
                 %{lookup | component: :output},
                 at
               )

      assert {:ok, %{usd_micros_per_unit: 2.0}} =
               Pricing.resolve_component(string_catalog, "acct_other", lookup, at)

      # Default (nil) and other accounts do NOT inherit acct_vip's override -> missing output.
      assert {:ok, %{complete?: false, missing_components: ["output"]}} =
               PricingCoverage.check_llm_route("openai", "gpt-acct-test",
                 at: at,
                 catalog: string_catalog
               )

      assert {:ok, %{complete?: false, missing_components: ["output"]}} =
               PricingCoverage.check_llm_route("openai", "gpt-acct-test",
                 at: at,
                 catalog: string_catalog,
                 billing_account_id: "acct_other"
               )
    end

    test "returns {:error, :pricing_lookup_unavailable} when SQL fails" do
      assert {:error, :pricing_lookup_unavailable} =
               PricingCoverage.check_llm_route("deepseek", "deepseek-flash",
                 at: @at,
                 sql_runner: FailingSQL
               )
    end
  end

  describe "CI pricing contract against migrated catalog" do
    test "every active LLM (provider, sku) across current and future boundaries satisfies independent catalog requirements" do
      catalog_index = load_model_catalog_index()
      all_rows = load_all_llm_pricing_rows()
      assert all_rows != []

      # 1. Every LLM pricing row must use meter_unit == "token" so pre-flight and settlement agree.
      non_token_rows = Enum.reject(all_rows, &(&1.meter_unit == "token"))

      assert non_token_rows == [],
             "Found non-token LLM rows in meter_pricing_catalog: #{inspect(non_token_rows)}"

      # 2. Check all active (provider, sku) at @at against live Postgres SQL path using independent catalog metadata.
      incomplete_at_now = find_incomplete_at_db(@at, catalog_index)

      assert incomplete_at_now == [],
             "Active LLM catalog entries have incomplete pricing coverage at #{@at}: #{inspect(incomplete_at_now)}"

      # 3. Collect all distinct future boundary timestamps (>= @at) and verify every active pair at each boundary.
      rows_by_pair = Enum.group_by(all_rows, &{&1.provider, &1.sku})

      future_boundaries =
        all_rows
        |> Enum.flat_map(fn row ->
          [row.effective_at, row.expires_at]
          |> Enum.reject(&is_nil/1)
          |> Enum.filter(&(DateTime.compare(&1, @at) != :lt))
        end)
        |> Enum.uniq()
        |> Enum.sort(DateTime)

      assert Enum.any?(
               future_boundaries,
               &(DateTime.compare(&1, ~U[2027-01-01 00:00:00Z]) == :eq)
             )

      incomplete_future =
        rows_by_pair
        |> Enum.flat_map(fn {{provider, sku}, _rows} ->
          identities = Pricing.catalog_identities(provider, sku)
          pair_catalog = Enum.flat_map(identities, &Map.get(rows_by_pair, &1, []))

          pair_boundaries =
            pair_catalog
            |> Enum.flat_map(fn row ->
              [row.effective_at, row.expires_at]
              |> Enum.reject(&is_nil/1)
              |> Enum.filter(&(DateTime.compare(&1, @at) != :lt))
            end)
            |> Enum.uniq()

          Enum.flat_map(pair_boundaries, fn ts ->
            active_at_ts =
              Enum.filter(pair_catalog, fn row ->
                DateTime.compare(row.effective_at, ts) != :gt and
                  (is_nil(row.expires_at) or DateTime.compare(ts, row.expires_at) == :lt)
              end)

            if active_at_ts == [] do
              []
            else
              present_base =
                active_at_ts
                |> Enum.map(fn r -> r.component |> String.split(":", parts: 2) |> hd() end)
                |> Enum.uniq()

              raw_meta = independent_model_meta(catalog_index, provider, sku)

              required =
                (PricingCoverage.required_components(provider, sku, raw_meta) ++ present_base)
                |> Enum.uniq()

              {:ok, result} =
                PricingCoverage.check_llm_route(provider, sku,
                  at: ts,
                  catalog: active_at_ts,
                  required_components: required
                )

              if result.complete?, do: [], else: [{provider, sku, ts, result.missing_components}]
            end
          end)
        end)

      assert incomplete_future == [],
             "Active LLM catalog entries have incomplete pricing coverage at future boundaries: #{inspect(incomplete_future)}"
    end

    test "contract check catches missing independent catalog components and missing cache_write_1h on price-less Claude routes" do
      catalog_index = load_model_catalog_index()

      # In an early window (2026-06-01) before seeded prices take effect:
      # 1. anthropic/claude-opus-4-7 missing cache_read (declared in model_catalog.json).
      early_at = ~U[2026-06-01 12:00:00Z]

      for comp <- ~w(input output cache_write cache_write_1h) do
        insert_price!(
          "anthropic",
          "claude-opus-4-7",
          comp,
          ~U[2026-06-01 00:00:00Z],
          ~U[2026-06-02 00:00:00Z]
        )
      end

      # 2. vercel-ai-gateway / anthropic/claude-opus-4 (no price map in model_catalog.json)
      # seeded with only input/output -> must still report missing cache_write_1h.
      for comp <- ~w(input output) do
        insert_price!(
          "vercel-ai-gateway",
          "anthropic/claude-opus-4",
          comp,
          ~U[2026-06-01 00:00:00Z],
          ~U[2026-06-02 00:00:00Z]
        )
      end

      incomplete = find_incomplete_at_db(early_at, catalog_index)

      assert {"anthropic", "claude-opus-4-7", ["cache_read"]} in incomplete
      assert {"vercel-ai-gateway", "anthropic/claude-opus-4", ["cache_write_1h"]} in incomplete
    end

    test "Router prices cover the exact request IDs from the charging start" do
      for {provider, sku, rates} <- [
            {"openrouter", "deepseek/deepseek-v4.1-flash-1017", ~w(0.04 0.30 0.0111)},
            {"openrouter", "deepseek/deepseek-v4.1-flash-1214", ~w(0.02 0.10 0.018)},
            {"openrouter", "deepseek/deepseek-v4.1-flash", ~w(0.05 0.24 0.018)},
            {"cloudflare-ai-gateway", "google-ai-studio/gemini-4-helium", ~w(1.5 7.5 0.075)}
          ] do
        rows =
          Ecto.Adapters.SQL.query!(
            Repo,
            """
            SELECT component, usd_micros_per_unit, effective_at
            FROM meter_pricing_catalog
            WHERE provider = $1 AND sku = $2 AND version = 'router-2026-12-28'
            """,
            [provider, sku]
          ).rows

        assert [[_, _, start] | _] = rows
        components = ~w(input output cache_read)

        for {name, rate} <- Enum.zip(components, rates) do
          assert [^name, amount, ^start] = Enum.find(rows, &(hd(&1) == name))
          assert Decimal.equal?(amount, Decimal.new(rate))
        end

        meta = %{components: components}

        assert {:ok, %{complete?: true}} =
                 PricingCoverage.check_llm_route(provider, sku, at: start, model_meta: meta)

        assert {:ok, %{complete?: false}} =
                 PricingCoverage.check_llm_route(provider, sku,
                   at: DateTime.add(start, -1, :microsecond),
                   model_meta: meta
                 )
      end
    end

    test "seeded package:comma_personal default_model has complete pricing coverage" do
      assert {:ok, %{policy: policy}} = HostedModels.get("package:comma_personal")
      assert policy["default_model"] == "deepseek-flash"

      meta = %{"price" => %{"input" => 0.15, "output" => 0.6, "cache_read" => 0.003}}

      for check_at <- [@at, ~U[2027-01-04 02:00:00Z], ~U[2027-01-04 10:00:00Z]] do
        assert {:ok, %{complete?: true, missing_components: []}} =
                 PricingCoverage.check_llm_route("deepseek", policy["default_model"],
                   at: check_at,
                   model_meta: meta
                 )
      end
    end
  end

  defp find_incomplete_at_db(at, catalog_index) do
    rows =
      Repo.query!(
        """
        SELECT provider, sku, array_agg(DISTINCT component ORDER BY component)
        FROM meter_pricing_catalog
        WHERE resource_kind = 'llm'
          AND effective_at <= $1
          AND (expires_at IS NULL OR expires_at > $1)
        GROUP BY provider, sku
        ORDER BY provider, sku
        """,
        [at]
      ).rows

    Enum.flat_map(rows, fn [provider, sku, present_components] ->
      present_base =
        present_components
        |> Enum.map(fn comp -> comp |> String.split(":", parts: 2) |> hd() end)
        |> Enum.uniq()

      raw_meta = independent_model_meta(catalog_index, provider, sku)

      required =
        (PricingCoverage.required_components(provider, sku, raw_meta) ++ present_base)
        |> Enum.uniq()

      {:ok, result} =
        PricingCoverage.check_llm_route(provider, sku,
          at: at,
          required_components: required
        )

      if result.complete?, do: [], else: [{provider, sku, result.missing_components}]
    end)
  end

  describe "PricingCoverage.Cache" do
    setup do
      PricingCoverage.Cache.clear()
      on_exit(fn -> PricingCoverage.Cache.clear() end)
      :ok
    end

    test "caches active rows within TTL, expires on virtual clock advance, and supports clear/0" do
      uniq = SystemsRuntime.Proc.unique_integer([:positive])
      provider = "cache-provider-#{uniq}"
      sku = "cache-sku-#{uniq}"
      now = SystemsClock.utc_now()
      effective_at = DateTime.add(now, -60, :second)

      queries = :counters.new(1, [])
      handler_id = "pricing-coverage-cache-test-#{uniq}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:billing_core, :repo, :query],
          &__MODULE__.count_catalog_query/4,
          queries
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # First call populates the cache with a single DB query (missing rows).
      assert {:ok, %{complete?: false, missing_components: ["input", "output"]}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 5_000)

      assert :counters.get(queries, 1) == 1

      # Insert rows while cached; a second call within TTL hits the cache without querying DB.
      insert_price!(provider, sku, "input", effective_at, nil)
      insert_price!(provider, sku, "output", effective_at, nil)

      assert {:ok, %{complete?: false, missing_components: ["input", "output"]}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 5_000)

      assert :counters.get(queries, 1) == 1

      # Advancing virtual clock past TTL expires the entry and re-queries DB, seeing the new rows.
      SystemsClock.advance(5_000)

      assert {:ok, %{complete?: true, missing_components: []}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 5_000)

      assert :counters.get(queries, 1) == 2

      # Test clear/0 on a second SKU: cache miss -> insert -> still cached -> clear/0 -> fresh hit.
      sku2 = "cache-clear-sku-#{uniq}"

      assert {:ok, %{complete?: false}} =
               PricingCoverage.check_llm_route(provider, sku2, cache_ttl_ms: 5_000)

      assert :counters.get(queries, 1) == 3

      insert_price!(provider, sku2, "input", effective_at, nil)
      insert_price!(provider, sku2, "output", effective_at, nil)

      assert {:ok, %{complete?: false}} =
               PricingCoverage.check_llm_route(provider, sku2, cache_ttl_ms: 5_000)

      assert :counters.get(queries, 1) == 3

      assert :ok = PricingCoverage.Cache.clear()

      assert {:ok, %{complete?: true}} =
               PricingCoverage.check_llm_route(provider, sku2, cache_ttl_ms: 5_000)

      assert :counters.get(queries, 1) == 4
    end

    test "never caches pricing_lookup_unavailable errors" do
      identities = Pricing.catalog_identities("openai", "cache-err-sku")
      broken_repo = Module.concat(__MODULE__, BrokenRepo)

      assert {:error, :pricing_lookup_unavailable} =
               PricingCoverage.check_llm_route("openai", "cache-err-sku",
                 repo: broken_repo,
                 cache_ttl_ms: 60_000
               )

      assert :miss == PricingCoverage.Cache.get({broken_repo, identities})
    end

    test "explicit :at and :sql_runner bypass the cache" do
      uniq = SystemsRuntime.Proc.unique_integer([:positive])
      provider = "bypass-provider-#{uniq}"
      sku = "bypass-sku-#{uniq}"
      now = SystemsClock.utc_now()
      effective_at = DateTime.add(now, -60, :second)

      # Warm the cache with missing rows.
      assert {:ok, %{complete?: false}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 60_000)

      # Explicit :sql_runner bypasses cache even when entry is warm.
      assert {:error, :pricing_lookup_unavailable} =
               PricingCoverage.check_llm_route(provider, sku,
                 sql_runner: FailingSQL,
                 cache_ttl_ms: 60_000
               )

      # Insert rows; explicit :at bypasses cache and observes the new rows immediately.
      insert_price!(provider, sku, "input", effective_at, nil)
      insert_price!(provider, sku, "output", effective_at, nil)

      assert {:ok, %{complete?: true}} =
               PricingCoverage.check_llm_route(provider, sku, at: now, cache_ttl_ms: 60_000)
    end

    test "cache entry expires at earliest row expires_at even before cache_ttl_ms elapses" do
      uniq = SystemsRuntime.Proc.unique_integer([:positive])
      provider = "expiry-provider-#{uniq}"
      sku = "expiry-sku-#{uniq}"
      now = SystemsClock.utc_now()
      effective_at = DateTime.add(now, -60, :second)
      expires_at = DateTime.add(now, 2, :second)

      insert_price!(provider, sku, "input", effective_at, expires_at)
      insert_price!(provider, sku, "output", effective_at, nil)

      # Warm with 60s TTL: entry must still be clamped by the 2s expires_at.
      assert {:ok, %{complete?: true, missing_components: []}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 60_000)

      # Advance virtual clock by 2s (far less than 60s TTL): must immediately observe expiry.
      SystemsClock.advance(2_000)

      assert {:ok, %{complete?: false, missing_components: ["input"]}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 60_000)
    end

    test "incomplete or missing pricing uses short negative cache TTL (5s) instead of 60s" do
      uniq = SystemsRuntime.Proc.unique_integer([:positive])
      provider = "negcache-provider-#{uniq}"
      sku = "negcache-sku-#{uniq}"
      now = SystemsClock.utc_now()
      effective_at = DateTime.add(now, -60, :second)

      # Insert only input (partial coverage) and warm cache with 60s TTL.
      insert_price!(provider, sku, "input", effective_at, nil)

      assert {:ok, %{complete?: false, missing_components: ["output"]}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 60_000)

      # Insert the missing output row; within 5s the short negative cache serves the cached miss,
      # and once 5s elapses it refreshes without waiting 60s.
      insert_price!(provider, sku, "output", effective_at, nil)

      SystemsClock.advance(5_000)

      assert {:ok, %{complete?: true, missing_components: []}} =
               PricingCoverage.check_llm_route(provider, sku, cache_ttl_ms: 60_000)
    end
  end

  @doc false
  def count_catalog_query(_event, _measurements, metadata, counter) do
    if is_binary(metadata[:query]) and
         String.contains?(metadata[:query], "FROM meter_pricing_catalog") do
      :counters.add(counter, 1, 1)
    end
  end

  defp load_all_llm_pricing_rows do
    Repo.query!("""
    SELECT provider, sku, component, meter_unit, effective_at, expires_at, usd_micros_per_unit
    FROM meter_pricing_catalog
    WHERE resource_kind = 'llm'
    """).rows
    |> Enum.map(fn [provider, sku, component, meter_unit, effective_at, expires_at, amount] ->
      %{
        resource_kind: "llm",
        provider: provider,
        sku: sku,
        component: component,
        meter_unit: meter_unit,
        effective_at: effective_at,
        expires_at: expires_at,
        usd_micros_per_unit: amount
      }
    end)
  end

  defp load_model_catalog_index do
    %{"models" => models} = @catalog_path |> File.read!() |> Jason.decode!()

    by_id = Map.new(models, &{String.downcase(&1["id"]), &1})

    by_route =
      for model <- models,
          route_map <- [model["routes"] || %{}, model["listed_routes"] || %{}],
          {source, %{"model" => req_id}} <- route_map,
          into: %{} do
        {{String.downcase(source), String.downcase(req_id)}, model}
      end

    %{by_id: by_id, by_route: by_route}
  end

  defp independent_model_meta(%{by_id: by_id, by_route: by_route}, provider, sku) do
    catalog_model =
      Enum.find_value(Pricing.catalog_identities(provider, sku), fn {cand_p, cand_s} ->
        p_low = String.downcase(cand_p)
        s_low = String.downcase(cand_s)
        sources = Map.get(@provider_source_aliases, p_low, [p_low])

        Enum.find_value(sources, &Map.get(by_route, {&1, s_low})) ||
          Map.get(by_id, s_low) ||
          case String.split(s_low, "/", parts: 2) do
            [_prefix, bare] -> Map.get(by_id, bare)
            _ -> nil
          end
      end)

    case catalog_model do
      %{} = model ->
        base = %{"vendor" => model["vendor"]}
        if is_map(model["price"]), do: Map.put(base, "price", model["price"]), else: base

      nil ->
        %{}
    end
  end

  defp insert_price!(provider, sku, component, effective_at, expires_at, rate \\ 1.0) do
    id =
      "cov-test:#{provider}:#{sku}:#{component}:#{SystemsRuntime.Proc.unique_integer([:positive])}"

    Ecto.Adapters.SQL.query!(
      Repo,
      """
      INSERT INTO meter_pricing_catalog
        (id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
         credits_per_usd, effective_at, expires_at, version)
      VALUES ($1, 'llm', $2, $3, $4, 'token', $7, 1000000, $5, $6, 'coverage-test')
      """,
      [id, provider, sku, component, effective_at, expires_at, Decimal.from_float(rate)]
    )
  end

  defp charge_repo(provider, sku, at, usage_kw) do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    account_id = "acct_cov_#{uniq}"
    source_key = "src_cov_#{uniq}"

    RepoCharges.charge_meter_event(%{
      repo: Repo,
      billing_account_id: account_id,
      source_key: source_key,
      resource_kind: "llm",
      provider: provider,
      sku: sku,
      metered_at: at,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_cov_#{uniq}",
      typed_sink: false,
      meter_components:
        Enum.map(usage_kw, fn {component, qty} ->
          %{component: component, meter_unit: :token, quantity: qty}
        end)
    })
  end
end
