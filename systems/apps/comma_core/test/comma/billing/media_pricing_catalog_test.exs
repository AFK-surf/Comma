defmodule Comma.Billing.MediaPricingCatalogTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test,
    scope: ["Elixir.Comma.Billing", "Elixir.BillingCore"],
    epoch: ~U[2026-12-31 00:00:00Z]

  alias BillingCore.{Accounts, Credits, MediaJobs, PriceCatalog, Repo}
  alias Comma.Billing.{AgentMedia, PricingV1}
  alias Ecto.Adapters.SQL
  alias SalixAgent.{MediaBilling, Tools.Media}

  @image {"openai", "gpt-image-2"}
  @video {"seedance", "doubao-seedance-2-0-260128"}

  defmodule Resolver do
    @behaviour SalixAgent.MediaResolver
    @impl true
    def resolve(_), do: {:ok, SystemsRuntime.fetch_env!(:salix_agent, :test_media_catalog_routes)}
  end

  defmodule RejectingProvider do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, {test, account}) do
      {:ok, raw_body, conn} = read_body(conn)
      body = Jason.decode!(raw_body)

      held =
        SQL.query!(
          Repo,
          "SELECT held_credits FROM credit_grants WHERE billing_account_id = $1",
          [account]
        ).rows

      send(test, {:provider_request, conn.request_path, body, held})
      send_resp(conn, 400, "{}")
    end
  end

  setup do
    owner = SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> SQL.Sandbox.stop_owner(owner) end)
    assert :ok = PriceCatalog.project!(Repo)

    account = "ba_media_catalog_test"

    agent =
      SalixStore.Ids.new_tenant_id()
      |> SalixStore.Ids.new_group_id()
      |> SalixStore.Ids.new_agent_id()

    assert :ok =
             Accounts.ensure_account(%{
               billing_account_id: account,
               surface: "comma",
               product_owner_type: "user",
               product_owner_id: "media-catalog-user"
             })

    ctx = %{
      agent_id: agent,
      session_id: "media-catalog-session",
      tool_call_id: "media-catalog-call",
      billing_context: %{"billing_account_id" => account}
    }

    set_env(:salix_agent, :media_billing_mod, AgentMedia)
    %{account: account, ctx: ctx}
  end

  test "all seven shipped tiers reserve, settle, and release at the published rates", c do
    personal_plan =
      Enum.find(PricingV1.catalog().versions, &(&1.version == "2026-12-29-monthly"))

    assert map_size(personal_plan.usage_policy["usage_credits"]["credit_multipliers"]) > 0
    grant(c.account, 10_000_000, personal_plan.usage_policy)

    rates = [
      {"audio", {"gemini", "gemini-3.8-flash"}, "model_seconds", "second", 100},
      {"image", @image, "image:low", "image", 12_000},
      {"image", @image, "image:medium", "image", 60_000},
      {"image", @image, "image:high", "image", 225_000},
      {"video", @video, "video_second:480p", "second", 68_000},
      {"video", @video, "video_second:720p", "second", 145_000},
      {"video", @video, "video_second:1080p", "second", 360_000}
    ]

    Enum.reduce(rates, 10_000_000, fn {kind, provider, component, unit, rate}, balance ->
      cfg = route(provider, nil)
      ctx = %{c.ctx | tool_call_id: component <> ":success"}
      account = c.account

      assert {:ok,
              %{list_credits: ^rate, reserved_credits: ^rate, payer_billing_account_id: ^account} =
                job} = MediaBilling.acquire(ctx, cfg, kind, component, unit, 1, 60_000)

      assert balance(c.account) == [balance, rate]
      assert :ok = MediaBilling.settle(job, 1)
      assert {:ok, %{status: "succeeded", settled_credits: ^rate}} = MediaJobs.get(job.id)
      assert balance(c.account) == [balance - rate, 0]

      ctx = %{ctx | tool_call_id: component <> ":failure"}

      assert {:ok, %{reserved_credits: ^rate} = job} =
               MediaBilling.acquire(ctx, cfg, kind, component, unit, 1, 60_000)

      assert balance(c.account) == [balance - rate, rate]
      assert :ok = MediaBilling.fail(job)
      assert {:ok, %{status: "failed"}} = MediaJobs.get(job.id)
      assert balance(c.account) == [balance - rate, 0]

      balance - rate
    end)
  end

  test "media tools send the same explicit or default tier they reserve", c do
    grant(c.account, 1_000_000)
    configure_provider(c)

    for {run, param, value, expected, path, rate} <- [
          {&Media.generate_image/2, "quality", nil, "medium", "/images/generations", 60_000},
          {&Media.generate_image/2, "quality", "low", "low", "/images/generations", 12_000},
          {&Media.generate_video/2, "resolution", nil, "720p", "/contents/generations/tasks",
           145_000},
          {&Media.generate_video/2, "resolution", "1080P", "1080p", "/contents/generations/tasks",
           360_000}
        ] do
      args = %{"prompt" => "waves", "duration" => 1}
      args = if value, do: Map.put(args, param, value), else: args
      ctx = %{c.ctx | tool_call_id: expected}

      assert_raise RuntimeError, ~r/generation failed/, fn -> run.(args, ctx) end
      assert_received {:provider_request, ^path, %{^param => ^expected}, [[^rate]]}
      assert balance(c.account) == [1_000_000, 0]
    end
  end

  test "platform media rejects unpriced tiers before reservation or provider requests", c do
    grant(c.account, 1_000_000)
    configure_provider(c)

    assert_raise RuntimeError, ~r/platform-paid resolution/, fn ->
      Media.generate_video(%{"prompt" => "waves", "resolution" => "4K"}, c.ctx)
    end

    assert_raise RuntimeError, ~r/platform-paid quality/, fn ->
      Media.generate_image(%{"prompt" => "waves", "quality" => "auto"}, c.ctx)
    end

    refute_received {:provider_request, _, _, _}

    assert %{rows: []} =
             SQL.query!(Repo, "SELECT id FROM billing_media_jobs WHERE billing_account_id = $1", [
               c.account
             ])
  end

  test "tenant-funded image quality keeps the provider's own options", c do
    routes = configure_provider(c)
    routes = put_in(routes, ["image_config", "credential_scope"], "tenant")
    SystemsRuntime.put_env(:salix_agent, :test_media_catalog_routes, routes)

    assert_raise RuntimeError, ~r/image generation failed/, fn ->
      Media.generate_image(%{"prompt" => "waves", "quality" => "auto"}, c.ctx)
    end

    assert_received {:provider_request, "/images/generations", %{"quality" => "auto"}, []}
  end

  defp configure_provider(c) do
    server =
      start_supervised!(
        {Bandit, plug: {RejectingProvider, {self(), c.account}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    routes = %{"image_config" => route(@image, url), "video_config" => route(@video, url)}

    set_env(:salix_agent, :test_media_catalog_routes, routes)
    set_env(:salix_agent, :media_resolver, Resolver)
    set_env(:salix_media, :base_url, url)
    routes
  end

  defp route({provider, model}, base_url) do
    %{
      "provider" => provider,
      "model" => model,
      "provider_config" => %{"base_url" => base_url, "api_key" => "test-key"}
    }
  end

  defp grant(account, credits, policy \\ nil) do
    assert {:ok, _} =
             Credits.issue_grant(%{
               billing_account_id: account,
               credits: credits,
               valid_from: ~U[2026-12-29 00:00:00Z],
               policy_snapshot: policy,
               source_type: "test",
               source_id: "media-catalog",
               idempotency_key: "media-catalog"
             })
  end

  defp balance(account) do
    %{rows: [row]} =
      SQL.query!(
        Repo,
        "SELECT remaining_credits, held_credits FROM credit_grants WHERE billing_account_id = $1",
        [account]
      )

    row
  end

  defp set_env(app, key, value) do
    previous = SystemsRuntime.get_env(app, key)
    SystemsRuntime.put_env(app, key, value)

    on_exit(fn ->
      if is_nil(previous),
        do: SystemsRuntime.delete_env(app, key),
        else: SystemsRuntime.put_env(app, key, previous)
    end)
  end
end
