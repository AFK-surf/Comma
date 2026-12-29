defmodule BillingCore.CatalogChargeMatrixTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixStore", "Elixir.BillingCore"]

  alias BillingCore.{Accounts, Credits, Repo, RepoCharges}
  alias BillingCore.Metering.PricingBackfill

  @funding 2_000_000
  @missing "waived_missing_pricing"
  @september ~U[2026-09-28 12:00:00Z]
  @claude_release ~U[2026-09-30 00:00:00Z]
  @claude_usage [input: 1_000, cache_read: 1_000, cache_write: 100, output: 100]
  @gemini_usage [input: 1_000, cache_read: 1_000, output: 100]
  @voice_usage [model_seconds: 120, carrier_seconds: 125]
  @gpt_tiers [
    {"at 272K input tokens", [input: 272_000, output: 1], 544_010},
    {"above 272K input tokens", [input: 272_001, output: 1], 1_088_019}
  ]

  setup do
    unless SystemsRuntime.Proc.whereis(Repo), do: start_supervised!(Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  @claude_rows (for {sku, credits} <- [
                      {"claude-opus-5-5", 6_700},
                      {"anthropic/claude-opus-5.5", 6_700},
                      {"claude-opus-5.5", 6_700},
                      {"claude-sonnet-5-5", 3_450},
                      {"anthropic/claude-sonnet-5.5", 3_450},
                      {"claude-sonnet-5.5", 3_450}
                    ] do
                  {"anthropic", sku, "input, output and cache", @claude_release, @claude_usage,
                   credits, "charged", []}
                end)

  @haiku_rows (for sku <- ~w(claude-haiku-5-5 claude-haiku-5.5 anthropic/claude-haiku-5.5),
                   {label, input, credits} <- [
                     {"at 100K prompt tokens", 89_000, 9_625},
                     {"above 100K prompt tokens", 89_001, 48_125}
                   ] do
                 {"anthropic", sku, label, ~U[2026-10-08 00:00:00Z],
                  [input: input, cache_read: 10_000, cache_write: 1_000, output: 1_000], credits,
                  "charged", []}
               end)

  @gemini_rows (for {model, label, at, credits} <- [
                      {"gemini-4-argon", "introductory price", ~U[2026-11-28 00:00:00Z], 3_100},
                      {"gemini-4-carbon", "introductory price", ~U[2026-11-28 00:00:00Z], 3_100},
                      {"gemini-4-hydrogen", "launch price", ~U[2026-11-28 00:00:00Z], 2_325},
                      {"gemini-4-neon", "launch price", ~U[2026-11-28 00:00:00Z], 4_650},
                      {"gemini-4-argon", "last introductory second", ~U[2026-11-30 23:59:59Z],
                       3_100},
                      {"gemini-4-carbon", "last introductory second", ~U[2026-11-30 23:59:59Z],
                       3_100},
                      {"gemini-4-argon", "first standard second", ~U[2026-12-01 00:00:00Z],
                       6_200},
                      {"gemini-4-carbon", "first standard second", ~U[2026-12-01 00:00:00Z],
                       6_200},
                      {"gemini-4-hydrogen", "January price", ~U[2027-01-01 00:00:00Z], 2_325}
                    ],
                    {provider, sku} <- [
                      {"gemini", model},
                      {"cloudflare-ai-gateway", "google-ai-studio/" <> model}
                    ] do
                  {provider, sku, label, at, @gemini_usage, credits, "charged", []}
                end)

  @gpt_rows (for {sku, at, cases} <- [
                   {"gpt-6-sol", @september, @gpt_tiers},
                   {"gpt-6.1-sol", @claude_release,
                    @gpt_tiers ++
                      [{"cached input below threshold", [cache_read: 200_000, output: 1], 20_010}]},
                   {"openai/gpt-6.1-sol", @claude_release,
                    @gpt_tiers ++
                      [{"cached input below threshold", [cache_read: 200_000, output: 1], 20_010}]}
                 ],
                 {label, usage, credits} <- cases do
               {"openai", sku, label, at, usage, credits, "charged", []}
             end)

  @glm_rows (for provider <- ~w(openai fireworks) do
               {provider, "accounts/fireworks/models/glm-5p2", "route with cache read",
                @claude_release, [input: 1_000, cache_read: 100, output: 100], 1_854, "charged",
                []}
             end)

  @deepseek_rows (for {label, at, credits} <- [
                        {"before first weekday peak", ~U[2026-09-28 00:59:59Z], 150_000},
                        {"first weekday peak starts", ~U[2026-09-28 01:00:00Z], 300_000},
                        {"first weekday peak ends", ~U[2026-09-28 04:00:00Z], 150_000},
                        {"second weekday peak starts", ~U[2026-09-28 06:00:00Z], 300_000},
                        {"second weekday peak ends", ~U[2026-09-28 10:00:00Z], 150_000},
                        {"weekend", ~U[2026-09-26 02:00:00Z], 150_000},
                        {"weekday public holiday", ~U[2026-10-01 02:00:00Z], 150_000}
                      ] do
                    {"deepseek", "deepseek-flash", label, at, [input: 1_000_000], credits,
                     "charged", []}
                  end)

  @other_rows [
    {"cloudflare", "clef", "free output", ~U[2026-10-01 00:00:00Z],
     [input: 1_000_000, output: 1_000_000], 240_000, "charged", []},
    {"cloudflare", "clef-flash", "free output", ~U[2026-10-01 00:00:00Z],
     [input: 1_000_000, output: 1_000_000], 90_000, "charged", []},
    {"x-ai", "x-ai/grok-4.6", "at 200K input tokens", ~U[2026-09-17 00:00:00Z],
     [input: 200_000, output: 1], 400_006, "charged", []},
    {"x-ai", "x-ai/grok-4.6", "above 200K input tokens", ~U[2026-09-17 00:00:00Z],
     [input: 200_001, output: 1], 800_016, "charged", []},
    {"openai", "openai/gpt-6-astra", "cached tokens count toward the prompt threshold",
     @september, [input: 1, cache_read: 272_000, cache_write: 1, output: 2], 544_195, "charged",
     []},
    {"openai", "gpt-6-sol", "named long-context components", @september,
     [input: 1, cache_read: 272_000, output: 1], 108_819, "charged", [component_key: :name]},
    {"typesafe", "typesafe/jev-1.13", "route and free output", ~U[2026-09-20 00:00:00Z],
     [input: 1_000_000, output: 10], 42_000, "charged", []},
    {"gemini", "google/gemini-3.8-flash", "last introductory second", ~U[2026-12-31 23:59:59Z],
     [input: 100, output: 10], 112, "charged", []},
    {"gemini", "google/gemini-3.8-flash", "first standard second", ~U[2027-01-01 00:00:00Z],
     [input: 100, output: 10], 225, "charged", []},
    {"anthropic", "claude-opus-5", "August price", ~U[2026-08-28 12:00:00Z],
     [input: 100, output: 10], 750, "charged", []},
    {"anthropic", "claude-sonnet-5", "August price", ~U[2026-08-28 12:00:00Z],
     [input: 100, output: 10], 300, "charged", []},
    {"gemini", "gemini-3-flash-preview", "September price", ~U[2026-09-04 00:00:00Z],
     [input: 100, output: 10], 80, "charged", []},
    {"openai", "gpt-live-1", "signal carrier", ~U[2026-09-28 00:00:00Z], @voice_usage, 100_000,
     "charged", [carrier: "signal"]},
    {"openai", "gpt-live-1", "websocket carrier", ~U[2026-09-28 00:00:00Z], @voice_usage, 100_000,
     "charged", [carrier: "websocket"]},
    {"openai", "gpt-live-1", "unknown carrier", ~U[2026-09-28 00:00:00Z], @voice_usage, 0,
     @missing, [carrier: "unknown-telephony"]}
  ]

  @prelaunch_rows (for {provider, sku, at} <- [
                         {"anthropic", "claude-opus-5-5", ~U[2026-09-21 23:59:59Z]},
                         {"anthropic", "anthropic/claude-opus-5.5", ~U[2026-09-21 23:59:59Z]},
                         {"anthropic", "claude-haiku-5-5", ~U[2026-10-06 23:59:59Z]},
                         {"cloudflare", "clef", ~U[2026-09-30 23:59:59Z]},
                         {"gemini", "gemini-4-hydrogen", ~U[2026-11-11 23:59:59Z]},
                         {"openai", "accounts/fireworks/models/glm-5p2", ~U[2026-08-31 23:59:59Z]}
                       ] do
                     {provider, sku, "before launch", at, [input: 1], 0, @missing, []}
                   end)

  for {provider, sku, label, at, usage, credits, status, opts} <-
        @claude_rows ++
          @haiku_rows ++
          @gemini_rows ++
          @gpt_rows ++
          @glm_rows ++
          @deepseek_rows ++
          @other_rows ++ @prelaunch_rows do
    test "published rates / #{provider} / #{sku} / #{label}" do
      event =
        event(
          unquote(provider),
          unquote(sku),
          unquote(Macro.escape(at)),
          unquote(usage),
          unquote(opts)
        )

      assert_charge(event, unquote(credits), unquote(status))
    end
  end

  test "published rates / deepseek / deepseek-flash / 2027 before the new schedule" do
    use_historical_catalog()

    assert %{num_rows: count} =
             Repo.query!("""
             INSERT INTO pg_temp.meter_pricing_catalog
             SELECT * FROM public.meter_pricing_catalog
             WHERE resource_kind = 'llm' AND provider = 'deepseek' AND sku = 'deepseek-flash'
               AND version = 'official-2026-09-28'
             """)

    assert count > 0
    event = event("deepseek", "deepseek-flash", ~U[2027-01-01 02:00:00Z], input: 1)
    assert_charge(event, 0, @missing)
  end

  for {label, usage, credits} <- @gpt_tiers do
    test "published rates / openai / gpt-6-sol / waiver stays terminal #{label}" do
      use_historical_catalog()

      waived = event("openai", "gpt-6-sol", @september, unquote(usage))
      id = assert_charge(waived, 0, @missing)

      assert %{num_rows: count} =
               Repo.query!("""
               INSERT INTO pg_temp.meter_pricing_catalog
               SELECT * FROM public.meter_pricing_catalog
               WHERE resource_kind = 'llm' AND provider = 'openai'
                 AND sku IN ('gpt-6-sol', 'openai/gpt-6-sol')
                 AND version = 'official-2026-09-28'
               """)

      assert count > 0

      assert %{charged_count: 0, waived_count: 0} =
               PricingBackfill.run(%{repo: Repo, now: @september})

      assert {:ok, %{id: ^id, status: @missing, charged_credits: 0, idempotent: true}} =
               RepoCharges.charge_meter_event(waived)

      assert ^id = assert_waiver(waived, @missing)

      assert_charge(
        event("openai", "gpt-6-sol", @september, unquote(usage)),
        unquote(credits),
        "charged"
      )
    end
  end

  # The sandbox connection reads its own historical catalog. The migrated catalog stays append-only.
  defp use_historical_catalog do
    Repo.query!("""
    CREATE TEMPORARY TABLE meter_pricing_catalog
      (LIKE public.meter_pricing_catalog INCLUDING ALL) ON COMMIT DROP
    """)

    Repo.query!("SET LOCAL search_path TO pg_temp, public")
  end

  defp assert_charge(event, 0, @missing) do
    assert {:ok, %{status: @missing, charged_credits: 0}} =
             RepoCharges.charge_meter_event(event)

    assert_waiver(event, @missing)
  end

  defp assert_charge(event, credits, "charged") do
    assert :ok = Accounts.ensure_account(event)

    assert {:ok, _} =
             Credits.issue_grant(%{
               repo: Repo,
               billing_account_id: event.billing_account_id,
               idempotency_key: "grant:" <> event.source_key,
               source_type: "manual_topup",
               credits: @funding,
               valid_from: event.metered_at,
               expires_at: nil
             })

    assert {:ok,
            %{
              id: id,
              status: "charged",
              charged_credits: ^credits,
              pricing_components: components
            }} =
             RepoCharges.charge_meter_event(event)

    balance = @funding - credits

    assert [[^id, "charged", ^credits, ^balance]] =
             Repo.query!(
               """
               SELECT id, status, charged_credits, balance_after
               FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2
               """,
               [event.billing_account_id, event.source_key]
             ).rows

    assert Enum.map(components, & &1.quantity) == Enum.map(event.meter_components, & &1.quantity)
  end

  defp assert_waiver(event, status) do
    keys = [event.billing_account_id, event.source_key]

    assert [[id, ^status]] =
             Repo.query!(
               "SELECT id, status FROM pending_meter_charges WHERE billing_account_id = $1 AND source_key = $2",
               keys
             ).rows

    assert [] =
             Repo.query!(
               "SELECT id FROM credit_ledger WHERE billing_account_id = $1 AND source_key = $2",
               keys
             ).rows

    id
  end

  defp event(provider, sku, at, usage, opts \\ []) do
    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    carrier = opts[:carrier]
    {kind, unit} = if carrier, do: {"voice", "second"}, else: {"llm", "token"}
    component_key = Keyword.get(opts, :component_key, :component)

    %{
      repo: Repo,
      billing_account_id: "acct_catalog_#{uniq}",
      source_key: "catalog_#{uniq}",
      resource_kind: kind,
      provider: provider,
      sku: sku,
      metered_at: at,
      quantity: 0,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "ws_catalog_#{uniq}",
      carrier: carrier,
      typed_sink: false,
      meter_components:
        Enum.map(usage, fn {component, quantity} ->
          %{component_key => Atom.to_string(component), quantity: quantity, meter_unit: unit}
        end)
    }
  end
end
