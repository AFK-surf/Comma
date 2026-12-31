defmodule Comma.Billing.AgentMediaTest do
  use SystemsClock.Case, async: false

  alias BillingCore.{Accounts, Credits, Repo}
  alias Comma.Billing.AgentMedia
  alias Ecto.Adapters.SQL
  alias SalixAgent.{AgentWorkspace, MediaBilling, Tools.Media}

  defmodule Resolver do
    @behaviour SalixAgent.MediaResolver
    @impl true
    def resolve(_), do: {:ok, SystemsRuntime.fetch_env!(:salix_agent, :test_paid_media_config)}
  end

  defmodule FailRenewal do
    alias Comma.Billing.AgentMedia

    defdelegate acquire(request), to: AgentMedia
    defdelegate settle(job, quantity), to: AgentMedia
    defdelegate fail(job), to: AgentMedia

    def mark_submitted(job, provider_id) do
      {:ok, current} = BillingCore.MediaJobs.get(job.id)

      if current.status == "submitted" and is_nil(job.provider_job_id) do
        raise "renewal connection lost"
      end

      AgentMedia.mark_submitted(job, provider_id)
    end
  end

  defmodule RefuseSettlement do
    alias Comma.Billing.AgentMedia

    defdelegate acquire(request), to: AgentMedia
    defdelegate fail(job), to: AgentMedia
    def settle(_job, _quantity), do: {:error, :deadline_exceeded}
  end

  defmodule Provider do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {status, body} =
        Agent.get_and_update(__MODULE__, fn %{paths: paths, responses: responses} ->
          [next | rest] = Map.fetch!(responses, conn.request_path)

          {next,
           %{
             paths: [conn.request_path | paths],
             responses: Map.put(responses, conn.request_path, rest)
           }}
        end)

      case body do
        fun when is_function(fun, 0) ->
          send_body(conn, status, fun.())

        value ->
          send_body(conn, status, value)
      end
    end

    defp send_body(conn, status, body) when is_binary(body), do: send_resp(conn, status, body)

    defp send_body(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  setup do
    owner = SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> SQL.Sandbox.stop_owner(owner) end)

    start_supervised!(%{
      id: Provider,
      start: {Agent, :start_link, [fn -> %{paths: [], responses: %{}} end, [name: Provider]]}
    })

    server = start_supervised!({Bandit, plug: Provider, ip: {127, 0, 0, 1}, port: 0})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"

    set_env(:salix_media, :base_url, url)
    set_env(:salix_media, :video_poll_interval_ms, 0)
    set_env(:salix_agent, :media_resolver, Resolver)
    set_env(:salix_agent, :media_billing_mod, Comma.Billing.AgentMedia)
    set_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    account = "ba_media_tool_test"

    agent =
      SalixStore.Ids.new_tenant_id()
      |> SalixStore.Ids.new_group_id()
      |> SalixStore.Ids.new_agent_id()

    :ok =
      Accounts.ensure_account(%{
        billing_account_id: account,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: account
      })

    ctx = %{
      agent_id: agent,
      session_id: "paid-media-session",
      tool_call_id: "paid-media-call",
      billing_context: %{"billing_account_id" => account}
    }

    config = %{
      "image_config" => route("legacy", "paid-image", url),
      "video_config" => route("seedance", "paid-video", url)
    }

    set_env(:salix_agent, :test_paid_media_config, config)
    %{account: account, ctx: ctx, url: url, config: config}
  end

  test "quote and acquire reject nonpositive rates and a newer row with the wrong unit", c do
    at = SystemsClock.utc_now()

    price("image", "legacy", "zero-image", "image", "image", "0")
    price("image", "legacy", "negative-image", "image", "image", "-5")
    price("image", "legacy", "new-unit-image", "image", "image", "12")
    price("image", "legacy", "new-unit-image", "image", "second", "12", at)

    for sku <- ~w(zero-image negative-image new-unit-image) do
      request = %{
        billing_account_id: c.account,
        idempotency_key: sku,
        resource_kind: "image",
        provider: "legacy",
        sku: sku,
        component: "image",
        meter_unit: "image",
        quantity: 1,
        timeout_ms: 5_000
      }

      assert {:error, :missing_pricing} = AgentMedia.quote(request, at)
      assert {:error, :missing_pricing} = AgentMedia.acquire(request)
    end

    assert snapshot(c.account) == {[], [], []}
  end

  test "quote and acquire prefer the logical SKU, then the exact provider, then its media alias",
       c do
    grant(c.account, 100)
    config = c.config["video_config"] |> Map.put("provider", "volcengine")
    at = SystemsClock.utc_now()

    route = %{
      resource_kind: "video",
      provider: "volcengine",
      canonical_provider: "seedance",
      sku: "paid-video",
      component: "video_second",
      meter_unit: "second"
    }

    price("video", "seedance", "paid-video", "video_second", "second", "3")
    price("video", "volcengine", "paid-video", "video_second", "second", "4")
    price("video", "catalog", "logical-video", "video_second", "second", "5")
    price("video", "seedance", "alias-only", "video_second", "second", "6")

    for {request, config, expected_provider, expected_sku, rate} <- [
          {Map.put(route, :catalog_model, "logical-video"),
           Map.put(config, "catalog_id", "logical-video"), "catalog", "logical-video", 5},
          {route, config, "volcengine", "paid-video", 4},
          {%{route | sku: "alias-only"}, %{config | "model" => "alias-only"}, "seedance",
           "alias-only", 6}
        ] do
      assert {:ok,
              %{provider: ^expected_provider, sku: ^expected_sku, usd_micros_per_unit: price}} =
               AgentMedia.quote(request, at)

      assert Decimal.equal?(price, rate)
      ctx = %{c.ctx | tool_call_id: expected_provider}

      assert {:ok, %{price_provider: ^expected_provider, price_sku: ^expected_sku}} =
               MediaBilling.acquire(ctx, config, "video", "video_second", "second", 1, 5_000)
    end

    assert snapshot(c.account) == {[[100, 15]], [], [["reserved"], ["reserved"], ["reserved"]]}
  end

  test "reserves image price before the request, streams its artifact, and settles once", c do
    grant(c.account, 100)
    price("image", "catalog", "test-image-catalog", "image:medium", "image", "12")
    config = put_in(c.config, ["image_config", "catalog_id"], "test-image-catalog")
    SystemsRuntime.put_env(:salix_agent, :test_paid_media_config, config)
    bytes = "test image artifact"

    responses(%{
      "/v1/images/generations" => [
        {200,
         fn ->
           assert snapshot(c.account) == {[[100, 12]], [], [["reserved"]]}
           %{"data" => [%{"url" => c.url <> "/media.png"}]}
         end}
      ],
      "/media.png" => [{200, bytes}]
    })

    assert {_content, [%{"path" => "/image.png"} = event]} =
             Media.generate_image(%{"prompt" => "fox", "output_path" => "/image.png"}, c.ctx)

    assert {:ok, _} = AgentWorkspace.seed_operation(c.ctx.agent_id, "paid-image", %{}, [event])
    assert {:ok, ^bytes} = AgentWorkspace.read(c.ctx.agent_id, "/image.png")
    assert snapshot(c.account) == {[[88, 0]], [[12]], [["succeeded"]]}

    assert_raise RuntimeError, ~r/already been started/, fn ->
      Media.generate_image(%{"prompt" => "fox"}, c.ctx)
    end

    assert paths() == ["/v1/images/generations", "/media.png"]
  end

  test "refuses missing price and insufficient credit before calling a provider", c do
    assert_raise RuntimeError, ~r/platform image pricing is unavailable/, fn ->
      Media.generate_image(%{"prompt" => "fox"}, c.ctx)
    end

    price("image", "legacy", "paid-image", "image:medium", "image", "12")
    grant(c.account, 11)

    assert_raise RuntimeError, ~r/insufficient credits/, fn ->
      Media.generate_image(%{"prompt" => "fox"}, c.ctx)
    end

    assert paths() == []
    assert snapshot(c.account) == {[[11, 0]], [], []}
  end

  test "image provider failure releases the hold without a charge", c do
    grant(c.account, 100)
    price("image", "legacy", "paid-image", "image:medium", "image", "12")
    responses(%{"/v1/images/generations" => [{500, %{}}]})

    assert_raise RuntimeError, ~r/image generation failed/, fn ->
      Media.generate_image(%{"prompt" => "fox"}, c.ctx)
    end

    assert snapshot(c.account) == {[[100, 0]], [], [["failed"]]}
  end

  test "an accepted video keeps its hold through a 503 and settles actual duration", c do
    grant(c.account, 100)
    price("video", "seedance", "paid-video", "video_second:720p", "second", "3")
    task_path = "/contents/generations/tasks"

    responses(%{
      task_path => [{200, %{"id" => "video-1"}}],
      (task_path <> "/video-1") => [
        {503,
         fn ->
           assert snapshot(c.account) == {[[100, 15]], [], [["submitted"]]}
           %{}
         end},
        {200,
         fn ->
           assert snapshot(c.account) == {[[100, 15]], [], [["submitted"]]}

           %{
             "status" => "succeeded",
             "duration" => 4,
             "content" => %{"video_url" => c.url <> "/movie.mp4"}
           }
         end}
      ],
      "/movie.mp4" => [{200, "video bytes"}]
    })

    assert {_content, [%{"size" => 11}]} = Media.generate_video(%{"prompt" => "waves"}, c.ctx)
    assert snapshot(c.account) == {[[88, 0]], [[12]], [["succeeded"]]}
    assert paths() == [task_path, task_path <> "/video-1", task_path <> "/video-1", "/movie.mp4"]
  end

  test "a renewal exception leaves the provider ID and hold for a single-submit retry", c do
    grant(c.account, 100)
    price("video", "seedance", "paid-video", "video_second:720p", "second", "3")
    SystemsRuntime.put_env(:salix_agent, :media_billing_mod, FailRenewal)
    task_path = "/contents/generations/tasks"

    responses(%{
      task_path => [{200, %{"id" => "video-1"}}],
      (task_path <> "/video-1") => [
        {200, %{"status" => "running"}},
        {200,
         %{
           "status" => "succeeded",
           "duration" => 4,
           "content" => %{"video_url" => c.url <> "/movie.mp4"}
         }}
      ],
      "/movie.mp4" => [{200, "video bytes"}]
    })

    assert_raise RuntimeError, "renewal connection lost", fn ->
      Media.generate_video(%{"prompt" => "waves"}, c.ctx)
    end

    assert snapshot(c.account) == {[[100, 15]], [], [["submitted"]]}

    assert [["video-1"]] =
             SQL.query!(
               Repo,
               "SELECT provider_job_id FROM billing_media_jobs WHERE billing_account_id = $1",
               [c.account]
             ).rows

    assert {_content, [%{"size" => 11}]} = Media.generate_video(%{"prompt" => "waves"}, c.ctx)
    assert snapshot(c.account) == {[[88, 0]], [[12]], [["succeeded"]]}
    assert paths() == [task_path, task_path <> "/video-1", task_path <> "/video-1", "/movie.mp4"]
  end

  test "paid output only targets workspace paths and a failed settlement returns no file", c do
    grant(c.account, 100)
    price("image", "legacy", "paid-image", "image:medium", "image", "12")

    for prefix <- [SalixAgent.DriveMount.prefix(), "/org"] do
      args = %{"prompt" => "fox", "output_path" => prefix <> "/image.png"}

      assert_raise RuntimeError, "paid media output must use a workspace path", fn ->
        Media.generate_image(args, c.ctx)
      end

      assert_raise RuntimeError, "paid media output must use a workspace path", fn ->
        Media.generate_video(args, c.ctx)
      end
    end

    assert paths() == []
    assert snapshot(c.account) == {[[100, 0]], [], []}

    SystemsRuntime.put_env(:salix_agent, :media_billing_mod, RefuseSettlement)

    responses(%{
      "/v1/images/generations" => [{200, %{"data" => [%{"b64_json" => "aW1hZ2U="}]}}]
    })

    assert_raise RuntimeError, "media billing settlement failed", fn ->
      Media.generate_image(%{"prompt" => "fox", "output_path" => "/image.png"}, c.ctx)
    end

    assert {:error, :not_found} = AgentWorkspace.read(c.ctx.agent_id, "/image.png")
    assert snapshot(c.account) == {[[100, 0]], [], [["failed"]]}
  end

  test "terminal video failure refunds the hold and creates no ledger rows", c do
    grant(c.account, 100)
    price("video", "seedance", "paid-video", "video_second:720p", "second", "3")
    task_path = "/contents/generations/tasks"

    responses(%{
      task_path => [{200, %{"id" => "video-1"}}],
      (task_path <> "/video-1") => [{200, %{"status" => "failed"}}]
    })

    assert_raise RuntimeError, ~r/video generation failed/, fn ->
      Media.generate_video(%{"prompt" => "waves"}, c.ctx)
    end

    assert snapshot(c.account) == {[[100, 0]], [], [["failed"]]}
  end

  test "BYOK generation with no catalog never spends the storage balance", c do
    grant(c.account, 100)

    config = %{
      "image_config" =>
        Map.put(route("openai", "tenant-image", c.url), "credential_scope", "tenant")
    }

    SystemsRuntime.put_env(:salix_agent, :test_paid_media_config, config)
    responses(%{"/images/generations" => [{200, %{"data" => [%{"b64_json" => "aW1hZ2U="}]}}]})

    assert {_content, [%{"size" => 5}]} = Media.generate_image(%{"prompt" => "fox"}, c.ctx)
    assert snapshot(c.account) == {[[100, 0]], [], []}
  end

  defp route(provider, model, base_url) do
    %{
      "provider" => provider,
      "model" => model,
      "provider_config" => %{"base_url" => base_url, "api_key" => "test-key"}
    }
  end

  defp responses(responses), do: Agent.update(Provider, &%{&1 | responses: responses})
  defp paths, do: Agent.get(Provider, &Enum.reverse(&1.paths))

  defp set_env(app, key, value) do
    previous = SystemsRuntime.get_env(app, key)
    SystemsRuntime.put_env(app, key, value)

    on_exit(fn ->
      if is_nil(previous),
        do: SystemsRuntime.delete_env(app, key),
        else: SystemsRuntime.put_env(app, key, previous)
    end)
  end

  defp grant(account, credits) do
    {:ok, _} =
      Credits.issue_grant(%{
        id: "grant_#{account}",
        billing_account_id: account,
        credits: credits,
        valid_from: ~U[2000-01-01 00:00:00Z],
        source_type: "test",
        source_id: "paid-media",
        idempotency_key: "paid-media"
      })
  end

  defp price(kind, provider, sku, component, unit, rate, at \\ ~U[2000-01-01 00:00:00Z]) do
    SQL.query!(
      Repo,
      """
      INSERT INTO meter_pricing_catalog (id, resource_kind, provider, sku, component, meter_unit,
        usd_micros_per_unit, credits_per_usd, effective_at, version)
      VALUES ($1, $2, $3, $4, $5, $6, $7, 1000000, $8, 'media-test')
      """,
      [
        Enum.join([kind, provider, sku, DateTime.to_iso8601(at)], ":"),
        kind,
        provider,
        sku,
        component,
        unit,
        Decimal.new(rate),
        at
      ]
    )
  end

  defp snapshot(account) do
    {
      SQL.query!(
        Repo,
        "SELECT remaining_credits, held_credits FROM credit_grants WHERE billing_account_id = $1",
        [account]
      ).rows,
      SQL.query!(
        Repo,
        "SELECT charged_credits FROM credit_ledger WHERE billing_account_id = $1",
        [account]
      ).rows,
      SQL.query!(Repo, "SELECT status FROM billing_media_jobs WHERE billing_account_id = $1", [
        account
      ]).rows
    }
  end
end
