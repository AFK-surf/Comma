defmodule CommaWeb.CommaReleaseTest do
  use SystemsClock.Case, async: false
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  # The isolated probes below boot a fresh Elixir VM directly from the compiled
  # test code paths (`elixir --erl "+S 2:2" -pa ...`) with no started apps and
  # evaluate `config/config.exs` + `config/runtime.exs` via `Config.Reader`,
  # avoiding Mix umbrella startup overhead on every probe. Pure
  # `config/runtime.exs` validation probes run in-process with isolated OS env
  # save/restore to avoid unnecessary VM boots.

  setup do
    previous_secret = SystemsRuntime.get_env(:billing_stripe, :secret_key)
    previous_api = SystemsRuntime.get_env(:billing_stripe, :stripe_api)

    delete_comma_provider_prices()
    delete_bridge_default_entitlement_catalog()

    SystemsRuntime.put_env(:billing_stripe, :secret_key, "sk_test_release")
    SystemsRuntime.put_env(:billing_stripe, :stripe_api, BillingStripe.TestAPI)

    start_supervised!(%{
      id: BillingStripe.TestAPI.Recorder,
      start: {Agent, :start_link, [fn -> [] end, [name: BillingStripe.TestAPI.Recorder]]}
    })

    on_exit(fn ->
      # These tests commit for real (`sandbox: false`), so leave the shared
      # billing test DB the way we found it — leftover comma_% price mappings
      # (digest-shaped ids from BillingStripe.TestAPI) make comma_api_test's
      # deterministic seed conflict on the NEXT `mix test` run.
      delete_comma_provider_prices()
      delete_bridge_default_entitlement_catalog()
      restore_env(:secret_key, previous_secret)
      restore_env(:stripe_api, previous_api)
    end)

    :ok
  end

  test "release sync publishes the Comma catalog to local packages and Stripe prices" do
    assert [summary] =
             with_billing_repo(fn _repo ->
               Comma.Release.sync_billing_catalog()
             end)

    catalog = Comma.Billing.PricingV1.catalog()
    assert_local_catalog(summary.local, catalog)

    lookup_keys = Enum.map(catalog.versions, & &1.provider_lookup_key)

    assert Enum.sort(Enum.map(summary.provider_prices, & &1.provider_lookup_key)) ==
             Enum.sort(lookup_keys)

    with_billing_repo(fn repo ->
      for lookup_key <- lookup_keys do
        assert {:ok, plan} =
                 BillingCommerce.get_provider_plan(%{
                   repo: repo,
                   surface: "comma",
                   provider: "stripe",
                   provider_lookup_key: lookup_key
                 })

        assert plan.provider_price_id =~ "price_"
      end
    end)
  end

  test "verified Stripe sync warns when the current personal catalog has no purchasable prices" do
    with_billing_repo(fn _repo ->
      assert [_summary] = Comma.Release.sync_billing_catalog()

      log =
        capture_log(fn ->
          assert [_summary] =
                   Comma.Release.sync_billing_provider_catalog(
                     dry_run: true,
                     verify_local_mapping: true
                   )
        end)

      count = length(Comma.Billing.PricingV1.purchasable_keys())
      assert log =~ "Comma personal Stripe catalog has no purchasable prices"
      assert log =~ "synced=#{count} purchasable=0"
    end)
  end

  test "release migrate catalog seeding can stay local-only without Stripe calls" do
    assert [summary] =
             with_billing_repo(fn _repo ->
               Comma.Release.sync_billing_catalog(provider_sync: false)
             end)

    assert_local_catalog(summary.local, Comma.Billing.PricingV1.catalog())
    assert summary.provider_prices == []
    assert summary.provider_sync == :skipped
    assert stripe_calls() == []

    with_billing_repo(fn repo ->
      assert {:ok, %{surface: "bridge"}} =
               BillingCommerce.PackageCatalog.get_package_version(%{
                 repo: repo,
                 package_code: "bridge_team_workspace_seat",
                 version: "2027-01-monthly"
               })
    end)
  end

  test "provider release sync starts the Stripe transport without started apps" do
    {output, status} =
      run_mix_probe(
        """
        defmodule StripeTransportProbe do
          def list_prices(_params, _opts) do
            if :ets.whereis(:hackney_pool) == :undefined do
              raise "Stripe transport pool was not started"
            end

            {:ok, %{data: []}}
          end
        end

        Application.put_env(:billing_stripe, :secret_key, "sk_test_release")
        Application.put_env(:billing_stripe, :stripe_api, StripeTransportProbe)

        [summary] =
          Comma.Release.sync_billing_provider_catalog(
            dry_run: true,
            require_provider: true
          )

        IO.puts("stripe-transport-started=\#{:ets.whereis(:hackney_pool) != :undefined}")
        IO.puts("billing-stripe-started=\#{Application.started_applications() |> Enum.any?(&(elem(&1, 0) == :billing_stripe))}")
        keys = Enum.map(summary.provider_plan, & &1.provider_lookup_key)
        IO.puts("provider-plan=\#{keys |> Enum.sort() |> Enum.join(",")}")
        """,
        release_env()
      )

    assert status == 0, output
    assert output =~ "stripe-transport-started=true"
    assert output =~ "billing-stripe-started=false"

    keys =
      Comma.Billing.PricingV1.catalog().versions
      |> Enum.map(& &1.provider_lookup_key)
      |> Enum.sort()
      |> Enum.join(",")

    assert ("provider-plan=" <> keys) in String.split(output, "\n")
  end

  test "release artifact validation can load production config without a serving subsystem" do
    config =
      read_prod_runtime_config!([
        {"COMMA_RELEASE_JOB", "1"},
        {"COMMA_SUBSYSTEMS", ""},
        {"REDIS_URL", nil},
        {"COMMA_REDIS_URL", nil}
      ])

    comma = Keyword.fetch!(config, :comma)
    assert Keyword.fetch!(comma, :enabled_subsystems) == []
  end

  test "alert-router-only runtime needs neither Redis nor another Comma subsystem" do
    config_path = Path.join(private_tmp_dir!(), "config.json")

    File.write!(
      config_path,
      Jason.encode!(%{
        alert_router: %{
          mode: "shadow",
          database: %{
            url: "ecto://unused:unused@localhost/alert_router_unused",
            pool_size: 6
          },
          slack: %{
            bot_token: "xoxb-alert-router-runtime-test",
            shadow_channel_id: "C-alert-router-shadow"
          },
          gcp_push: %{
            audience: "https://alerts-staging.comma.test/v1/events/gcp",
            service_account_email: "alerts@comma-staging.iam.gserviceaccount.com"
          },
          grafana_webhook: %{
            secret: "grafana-runtime-test-secret-000000000"
          },
          github_webhook: %{
            secret: "github-runtime-test-secret-0000000000"
          }
        }
      })
    )

    {config, io, log} =
      capture_prod_runtime_config!([
        {"COMMA_SUBSYSTEMS", "alert_router"},
        {"COMMA_ENVIRONMENT", "staging"},
        {"SALIX_CONFIG_PATH", config_path},
        {"REDIS_URL", nil},
        {"COMMA_REDIS_URL", nil}
      ])

    alert_router = Keyword.fetch!(config, :alert_router)
    assert get_in(config, [:comma, :enabled_subsystems]) == [:alert_router]
    assert Keyword.fetch!(alert_router, :mode) == :shadow
    assert Keyword.fetch!(alert_router, :start_oban) == true
    assert Keyword.fetch!(alert_router, :start_http) == true
    assert get_in(alert_router, [AlertRouter.Repo, :pool_size]) == 6
    assert get_in(alert_router, [:slack, :routes]) == %{"shadow" => "C-alert-router-shadow"}
    assert get_in(alert_router, [:gcp_push, :oidc_provider_enabled]) == true
    assert is_binary(get_in(alert_router, [:slack, :bot_token]))

    output = io <> log
    refute output =~ "xoxb-alert-router-runtime-test"
    refute output =~ "grafana-runtime-test-secret"
    refute output =~ "github-runtime-test-secret"
  end

  test "alert router shadow mode fails closed when a provider credential is missing" do
    config_path = Path.join(private_tmp_dir!(), "config.json")

    File.write!(
      config_path,
      Jason.encode!(%{
        alert_router: %{
          mode: "shadow",
          database: %{url: "ecto://unused:unused@localhost/alert_router_unused"}
        }
      })
    )

    assert_raise RuntimeError,
                 ~r/alert_router\.slack\.bot_token is required when alert_router\.mode=shadow/,
                 fn ->
                   read_prod_runtime_config!([
                     {"COMMA_SUBSYSTEMS", "alert_router"},
                     {"SALIX_CONFIG_PATH", config_path},
                     {"REDIS_URL", nil},
                     {"COMMA_REDIS_URL", nil}
                   ])
                 end
  end

  test "aggregate release migrate supports BFT-only without Stripe config" do
    {output, status} =
      run_mix_probe(
        """
        Application.put_env(:comma, :enabled_subsystems, [:bridge_for_teams])
        Application.delete_env(:billing_stripe, :secret_key)
        :ok = Comma.Release.migrate()
        IO.puts("bft-only-migrate-ok")
        """,
        release_env()
      )

    assert status == 0, output
    assert output =~ "bft-only-migrate-ok"
  end

  test "aggregate release migrate supports alert-router-only without Billing" do
    {output, status} =
      run_mix_probe(
        """
        Application.put_env(:comma, :enabled_subsystems, [:alert_router])
        Application.put_env(:billing_core, :ecto_repos, [:billing_must_not_start])
        :ok = Comma.Release.migrate()
        IO.puts("alert-router-only-migrate-ok")
        """,
        release_env() ++
          [
            {"ALERT_ROUTER_TEST_DB_PORT", System.get_env("ALERT_ROUTER_TEST_DB_PORT", "5432")},
            {"ALERT_ROUTER_TEST_DB", System.get_env("ALERT_ROUTER_TEST_DB", "alert_router_test")}
          ]
      )

    assert status == 0, output
    assert output =~ "alert-router-only-migrate-ok"
  end

  test "aggregate release migrate supports Comma plus Salix after the Chat hard cut" do
    # The migrate subprocess gets an empty Salix control database, so every
    # schema migration runs (dev/compose first boot) and no residue from the
    # suites that share this process's database reaches the cutovers.
    salix_db = fresh_salix_database!("salix_store_release_test")

    {output, status} =
      run_mix_probe(
        """
        Application.put_env(:comma, :enabled_subsystems, [:comma_product, :salix])
        Application.delete_env(:billing_stripe, :secret_key)
        :ok = Comma.Release.migrate()
        IO.puts("comma-salix-migrate-ok")
        """,
        release_env() ++ [{"SALIX_TEST_DB", salix_db}]
      )

    assert status == 0, output
    assert output =~ "comma-salix-migrate-ok"
  end

  defp stripe_calls do
    BillingStripe.TestAPI.Recorder
    |> Agent.get(&Enum.reverse/1)
  end

  defp delete_comma_provider_prices do
    with_billing_repo(fn repo ->
      Ecto.Adapters.SQL.query!(
        repo,
        "DELETE FROM billing_provider_prices WHERE provider = 'stripe' AND provider_lookup_key LIKE 'comma_%'",
        []
      )
    end)
  end

  defp delete_bridge_default_entitlement_catalog do
    with_billing_repo(fn repo ->
      Ecto.Adapters.SQL.query!(
        repo,
        """
        DELETE FROM billing_manual_grants
        WHERE package_code = 'bridge_platform_unlimited'
        """,
        []
      )

      Ecto.Adapters.SQL.query!(
        repo,
        """
        DELETE FROM credit_grant_events
        WHERE credit_grant_id IN (
          SELECT id
          FROM credit_grants
          WHERE package_code = 'bridge_platform_unlimited'
             OR (source_type = 'default_entitlement' AND source_id = 'bridge_platform_unlimited')
        )
        """,
        []
      )

      Ecto.Adapters.SQL.query!(
        repo,
        """
        DELETE FROM credit_grants
        WHERE package_code = 'bridge_platform_unlimited'
           OR (source_type = 'default_entitlement' AND source_id = 'bridge_platform_unlimited')
        """,
        []
      )

      Ecto.Adapters.SQL.query!(
        repo,
        "DELETE FROM billing_package_versions WHERE package_code = 'bridge_platform_unlimited'",
        []
      )

      Ecto.Adapters.SQL.query!(
        repo,
        "DELETE FROM billing_packages WHERE code = 'bridge_platform_unlimited'",
        []
      )
    end)
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:billing_stripe, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:billing_stripe, key, value)

  # ExUnit's `:tmp_dir` derives its path from the test name, so the stress job's
  # concurrent seeds of this file share one directory and delete each other's
  # files. Use a directory under this process's TMPDIR instead.
  defp private_tmp_dir! do
    dir =
      Path.join(
        System.tmp_dir!(),
        "comma-release-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  # Drop and create the named Salix database. config/test.exs appends the
  # MIX_TEST_PARTITION suffix itself, so the subprocess reads the base name.
  defp fresh_salix_database!(base_name) do
    partition = System.get_env("MIX_TEST_PARTITION", "")
    config = Keyword.put(SalixStore.Repo.config(), :database, base_name <> partition)

    case Ecto.Adapters.Postgres.storage_down(config) do
      :ok -> :ok
      {:error, :already_down} -> :ok
    end

    :ok = Ecto.Adapters.Postgres.storage_up(config)
    on_exit(fn -> Ecto.Adapters.Postgres.storage_down(config) end)
    base_name
  end

  defp run_mix_probe(code, env) do
    paths =
      :code.get_path()
      |> Enum.map(&(&1 |> List.to_string() |> Path.expand()))
      |> Enum.uniq()
      |> Enum.reverse()
      |> Enum.flat_map(&["-pa", &1])

    script = """
    base = Config.Reader.read!("config/config.exs", env: :test, target: :host)
    Enum.each(base, fn {app, _} -> _ = Application.load(app) end)
    Application.put_all_env(base, persistent: false)

    runtime = Config.Reader.read!("config/runtime.exs", env: :test, target: :host)
    Enum.each(runtime, fn {app, _} -> _ = Application.load(app) end)
    Application.put_all_env(Config.Reader.merge(base, runtime), persistent: false)

    #{code}
    """

    System.cmd(
      System.find_executable("elixir"),
      ["--erl", "+S 2:2"] ++ paths ++ ["-e", script],
      cd: umbrella_root(),
      env: env,
      stderr_to_stdout: true
    )
  end

  defp read_prod_runtime_config!(overrides) do
    with_system_env(overrides, fn ->
      Config.Reader.read!(Path.join(umbrella_root(), "config/runtime.exs"),
        env: :prod,
        target: :host
      )
    end)
  end

  defp capture_prod_runtime_config!(overrides) do
    holder = :ets.new(:runtime_config_holder, [:set, :private])

    try do
      log =
        capture_log(fn ->
          io =
            capture_io(fn ->
              config = read_prod_runtime_config!(overrides)
              :ets.insert(holder, {:config, config})
            end)

          :ets.insert(holder, {:io, io})
        end)

      [{:config, config}] = :ets.lookup(holder, :config)
      [{:io, io}] = :ets.lookup(holder, :io)
      {config, io, log}
    after
      :ets.delete(holder)
    end
  end

  defp with_system_env(overrides, fun) do
    # Clear release-config env keys not set by this probe so the in-process
    # `Config.Reader.read!` sees the same clean baseline as a subprocess.
    baseline_keys = [
      "COMMA_RELEASE_JOB",
      "COMMA_SUBSYSTEMS",
      "COMMA_ENVIRONMENT",
      "SALIX_CONFIG_PATH",
      "REDIS_URL",
      "COMMA_REDIS_URL"
    ]

    override_map = Map.new(overrides)
    touched_keys = Enum.uniq(baseline_keys ++ Map.keys(override_map))
    previous = Map.new(touched_keys, &{&1, System.get_env(&1)})

    try do
      Enum.each(touched_keys, fn key ->
        case Map.get(override_map, key) do
          nil -> System.delete_env(key)
          value -> System.put_env(key, value)
        end
      end)

      fun.()
    after
      Enum.each(previous, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end
  end

  defp umbrella_root do
    Path.expand("../../..", __DIR__)
  end

  defp with_billing_repo(fun) do
    {:ok, _started} = Application.ensure_all_started(:billing_core)
    ensure_billing_repo_started()

    checkout_billing_repo()

    try do
      fun.(BillingCore.Repo)
    after
      Ecto.Adapters.SQL.Sandbox.checkin(BillingCore.Repo)
    end
  end

  defp checkout_billing_repo do
    Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo, sandbox: false)
  rescue
    RuntimeError ->
      restart_billing_repo()
      Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo, sandbox: false)
  catch
    :exit, _reason ->
      restart_billing_repo()
      Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo, sandbox: false)
  end

  defp ensure_billing_repo_started do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      case BillingCore.Repo.start_link() do
        {:ok, pid} ->
          SystemsRuntime.Proc.unlink(pid)
          :ok

        {:error, {:already_started, _pid}} ->
          :ok
      end
    end
  end

  defp restart_billing_repo do
    if pid = SystemsRuntime.Proc.whereis(BillingCore.Repo) do
      try do
        Supervisor.stop(pid, :normal, 5_000)
      catch
        :exit, :noproc -> :ok
        :exit, {:noproc, _details} -> :ok
      end
    end

    ensure_billing_repo_started()
  end

  defp release_env do
    [
      {"MIX_ENV", "test"},
      {"BILLING_TEST_DB_PORT", System.get_env("BILLING_TEST_DB_PORT", "5432")},
      {"BRIDGE_TEST_DB_PORT", System.get_env("BRIDGE_TEST_DB_PORT", "5432")},
      {"REDIS_URL", System.get_env("REDIS_URL", "redis://127.0.0.1:6379/15")}
    ]
  end

  defp assert_local_catalog(local, catalog) do
    assert Enum.map(local.packages, & &1.code) == Enum.map(catalog.packages, & &1.code)

    assert Enum.map(local.versions, &{&1.package_code, &1.version}) ==
             Enum.map(catalog.versions, &{&1.package_code, &1.version})

    for {actual, expected} <- Enum.zip(local.versions, catalog.versions) do
      assert BillingCommerce.PackageCatalog.version_terms_match?(actual, expected)
    end
  end
end
