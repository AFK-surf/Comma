import Config

if value = System.get_env("SALIX_GROUP_COVERAGE_DASHBOARD_NAMES_SINCE") do
  coverage_names_since =
    case DateTime.from_iso8601(value) do
      {:ok, since, 0} -> since
      _ -> nil
    end

  config :salix_im, group_coverage_dashboard_names_since: coverage_names_since
end

config :salix_agent,
  # The user agent LMHub admits this deployment by (SalixAgent.ProviderAdapters).
  lmhub_user_agent: System.get_env("SALIX_LMHUB_USER_AGENT")

# Salix as a relay, on one node (SalixWeb.StationRelay): what it may carry, and whether it carries at all.
if System.get_env("COMMA_STATION_RELAY_NODE_BYTES_PER_SECOND") ||
     System.get_env("COMMA_STATION_RELAY_NODE_PACKETS_PER_SECOND") do
  config :salix_web,
    station_relay_node_budget:
      {String.to_integer(System.get_env("COMMA_STATION_RELAY_NODE_BYTES_PER_SECOND", "2097152")),
       String.to_integer(System.get_env("COMMA_STATION_RELAY_NODE_PACKETS_PER_SECOND", "2000"))}
end

config :salix_web, station_relay_stopped: System.get_env("COMMA_STATION_RELAY_STOPPED") == "true"

compute_runtime_base_url = System.get_env("SALIX_COMPUTE_RUNTIME_BASE_URL")
compute_workload_credential_secret = System.get_env("SALIX_COMPUTE_WORKLOAD_CREDENTIAL_SECRET")

case System.get_env("SALIX_CONVERSATION_SEARCH_GENERATION") do
  generation when is_binary(generation) and generation != "" ->
    config :salix_store, conversation_search_writer_generation: generation

  _other ->
    :ok
end

if is_binary(compute_runtime_base_url) and compute_runtime_base_url != "" do
  if not (is_binary(compute_workload_credential_secret) and
            byte_size(compute_workload_credential_secret) >= 32) do
    raise "SALIX_COMPUTE_WORKLOAD_CREDENTIAL_SECRET must contain at least 32 bytes when compute runtime is enabled"
  end

  config :salix_store,
    compute_runtime_base_url: String.trim_trailing(compute_runtime_base_url, "/"),
    compute_workload_credential_secret: compute_workload_credential_secret
end

# Coding sandboxes on L4ES (SalixWeb.L4ES): off without a URL. Their stations
# connect with Workload connect credentials, so they also need
# SALIX_COMPUTE_WORKLOAD_CREDENTIAL_SECRET above.
case System.get_env("SALIX_L4ES_URL") do
  url when is_binary(url) and url != "" ->
    max_sandboxes =
      case Integer.parse(System.get_env("SALIX_L4ES_MAX_SANDBOXES") || "5") do
        {n, ""} when n > 0 -> n
        _ -> raise "SALIX_L4ES_MAX_SANDBOXES must be a positive integer"
      end

    # The node labels every sandbox requires, separated by commas (none: any node).
    labels =
      (System.get_env("SALIX_L4ES_LABELS") || "")
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    unless Enum.all?(labels, &(&1 =~ ~r/^[a-z0-9][a-z0-9._-]{0,62}$/)) do
      raise "SALIX_L4ES_LABELS must be L4ES node labels separated by commas"
    end

    config :salix_web, :l4es,
      url: url,
      image: System.get_env("SALIX_L4ES_IMAGE"),
      image_manifest: System.get_env("SALIX_L4ES_IMAGE_MANIFEST"),
      size: System.get_env("SALIX_L4ES_SIZE"),
      labels: labels,
      max_sandboxes: max_sandboxes,
      persist_volumes_enabled:
        System.get_env("SALIX_L4ES_PERSIST_VOLUMES_ENABLED", "true") == "true",
      persist_bypass: System.get_env("SALIX_L4ES_PERSIST_BYPASS") == "true"

  _ ->
    :ok
end

# The Cloudflare Cloud VM is retired as a place to run Tasks where sandboxes
# take its place (SalixAgent.Sandboxes). Missing L4ES config does not undo retirement.
config :salix_agent,
       :cloud_vm_retired,
       System.get_env("SALIX_CLOUD_VM_RETIRED") in ["1", "true"]

# Subsystem selection (one image, per-pod choice): COMMA_SUBSYSTEMS is a
# comma-separated list of subsystem names (e.g. "salix"). Unset/empty = run
# every subsystem in this build, except an explicit release job may select none
# for artifact-only `eval`. Consumed by Comma.Application at boot; in a release
# the unselected subsystems' apps stay loaded-but-not-started. (No effect under
# `mix run`/`mix test`, where Mix starts all umbrella apps.)
#
# Config is loaded PER ENABLED SUBSYSTEM: each subsystem's runtime config — and
# its prod requirement checks — run only when it is enabled, so a node that does
# not run a subsystem needs none of that subsystem's configuration.
known_subsystems =
  if Code.ensure_loaded?(Comma) and function_exported?(Comma, :known_subsystems, 0) do
    Comma.known_subsystems()
  else
    [:alert_router, :salix, :comma_product, :bridge_for_teams]
  end

release_job? = System.get_env("COMMA_RELEASE_JOB") == "1"

enabled =
  case {release_job?, System.get_env("COMMA_SUBSYSTEMS")} do
    {true, value} when value in [nil, ""] ->
      []

    {_, nil} ->
      known_subsystems

    {_, ""} ->
      known_subsystems

    {_, subs} ->
      subs
      |> String.split(",", trim: true)
      |> Enum.map(fn raw_name ->
        name = String.trim(raw_name)

        Enum.find(known_subsystems, &(Atom.to_string(&1) == name)) ||
          raise "unknown COMMA_SUBSYSTEMS entry #{inspect(name)}; known: #{inspect(known_subsystems)}"
      end)
  end

config :comma, enabled_subsystems: enabled

deployed =
  case System.get_env("COMMA_DEPLOYED_SUBSYSTEMS") do
    value when value in [nil, ""] ->
      nil

    subs ->
      subs
      |> String.split(",", trim: true)
      |> Enum.map(fn raw_name ->
        name = String.trim(raw_name)

        Enum.find(known_subsystems, &(Atom.to_string(&1) == name)) ||
          raise "unknown COMMA_DEPLOYED_SUBSYSTEMS entry #{inspect(name)}; known: #{inspect(known_subsystems)}"
      end)
  end

if is_list(deployed) do
  config :comma, deployed_subsystems: deployed
end

redis_required? = Enum.any?(enabled, &(&1 in [:salix, :comma_product, :bridge_for_teams]))

redis_url =
  if not redis_required? do
    nil
  else
    System.get_env("REDIS_URL") ||
      System.get_env("COMMA_REDIS_URL") ||
      if(config_env() == :prod,
        do: raise("REDIS_URL is required for distributed auth and rate limiting"),
        else: "redis://127.0.0.1:6379/0"
      )
  end

if is_binary(redis_url) do
  config :bridge_for_teams_core, rate_limit_redis_url: redis_url
  config :salix_web, site_rate_limit_redis_url: redis_url

  # OAuth IdP entry-point limiter (docs/identity-security.md): shares the
  # deployment Redis. Configuring the URL is what mounts the limiter child,
  # so only comma_product pods carry the extra Redis connection.
  if :comma_product in enabled do
    config :comma_core, :oauth_idp_rate_limit_redis_url, redis_url
    config :comma_core, :task_share_rate_limit_redis_url, redis_url
  end
end

# Release Jobs boot the same artifact to evaluate a plan or execute an explicitly
# authorized stage. Domain convergence remains owned by serving workers; do not
# start another worker copy as a side effect of a release command.
if System.get_env("COMMA_RELEASE_JOB") == "1" do
  config :billing_core, pending_charge_worker_enabled: false, media_job_sweeper_enabled: false
end

# One release-owned trace SDK. Development/test stays no-op unless an explicit
# collector endpoint is supplied; deployed environments use the dedicated Comma
# trace-only collector. Parent-based sampling preserves upstream decisions.
otel_endpoint = System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT")
comma_environment = System.get_env("COMMA_ENVIRONMENT") || to_string(config_env())

# Release log level. Nothing set it before, so releases ran at Logger's
# default :debug and Ecto printed every query: the pod log budget covered only
# about two minutes of history, which hid the crash context of the 2026-09-03
# comma-1 loop and the 2026-09-04 stand-up dispatch. Info by default; COMMA_LOG_LEVEL
# (emergency|alert|critical|error|warning|notice|info|debug) opens it back up
# for a diagnosis without a rebuild.
if config_env() == :prod do
  log_level =
    case System.get_env("COMMA_LOG_LEVEL", "") |> String.trim() |> String.downcase() do
      "" ->
        :info

      level ->
        Enum.find(
          [:emergency, :alert, :critical, :error, :warning, :notice, :info, :debug],
          &(Atom.to_string(&1) == level)
        ) || raise "unknown COMMA_LOG_LEVEL #{inspect(level)}"
    end

  config :logger, level: log_level
end

allowed_comma_environments = [
  "local",
  "development",
  "dev",
  "test",
  "staging",
  "selfhost",
  "production",
  "prod"
]

if comma_environment not in allowed_comma_environments do
  raise "COMMA_ENVIRONMENT must be one of #{Enum.join(allowed_comma_environments, ", ")}, got: #{inspect(comma_environment)}"
end

local_comma_environment? = comma_environment in ["local", "development", "dev", "test"]
config :comma_core, selfhost: comma_environment == "selfhost", environment: comma_environment

if value = System.get_env("COMMA_TO_CFT_SWARM_REQUESTS_ENABLED") do
  config :comma_core, :comma_to_cft_swarm_requests_enabled, value in ["1", "true"]
end

if value = System.get_env("COMMA_CMFT_SWARM_TASK_REQUESTS_ENABLED") do
  config :comma_core, :cmft_swarm_task_requests_enabled, value in ["1", "true"]
end

# Enable staging's explicit preview-only Slack-history flow. Publication and
# Agent grounding remain off; production and prod remain deny-by-default, and
# test keeps its dedicated config/test.exs gates.
if config_env() == :prod do
  config :bridge_for_teams_core,
    sourced_context_features: [
      onboarding_preview: comma_environment == "staging",
      discovery: comma_environment == "staging",
      acquisition: comma_environment == "staging",
      derivation: comma_environment == "staging",
      commit: false,
      grounding: false,
      knowledge_inspection: false
    ]
end

if config_env() != :test do
  proactive_reflection_enabled =
    case System.get_env("CFT_PROACTIVE_REFLECTION_ENABLED") do
      nil -> comma_environment == "staging"
      value -> String.trim(value) in ["1", "true"]
    end

  config :bridge_for_teams_core, BridgeForTeams.ProactiveReflection.Worker,
    enabled: proactive_reflection_enabled
end

# The local Electron launcher persists this bearer in a gitignored file so
# Forge can relaunch Main without another login. Keep ordinary/admin support
# Sessions bounded to their production limits; only an explicitly marked local
# developer Session may use this non-production lifetime.
if local_comma_environment? do
  config :comma_core, local_dev_session_ttl_seconds: 10 * 365 * 24 * 60 * 60
end

config :salix_web,
  local_oauth_mock: false,
  local_recommendation_mock: false,
  # Authenticated meeting replay is an internal deployed-environment ops surface.
  # Local/dev/test remain fail-closed; production keeps the same admin, project,
  # confirmation, idempotency, audit, metering, privacy, and no-delivery gates.
  meeting_notes_online_replay_enabled: comma_environment in ["staging", "production", "prod"]

case System.get_env("COMMA_SESSION_COOKIE_SECURE") do
  nil ->
    :ok

  "true" ->
    config :comma_web, session_cookie: [secure: true]

  "false" when comma_environment in ["local", "development", "dev", "test"] ->
    config :comma_web, session_cookie: [secure: false]

  "false" when comma_environment == "selfhost" ->
    public_url = URI.parse(System.get_env("COMMA_PUBLIC_URL") || "")

    unless public_url.scheme == "http" and public_url.host in ["localhost", "127.0.0.1", "::1"] do
      raise "Self-hosted HTTP cookies require a loopback COMMA_PUBLIC_URL. Use HTTPS for remote access."
    end

    config :comma_web, session_cookie: [secure: false]

  "false" ->
    raise "COMMA_SESSION_COOKIE_SECURE=false is only allowed in an explicit local/dev/test environment"

  value ->
    raise "COMMA_SESSION_COOKIE_SECURE must be true or false, got: #{inspect(value)}"
end

sample_ratio =
  case Float.parse(System.get_env("COMMA_TRACE_SAMPLE_RATIO") || "") do
    {ratio, ""} when ratio >= 0.0 and ratio <= 1.0 -> ratio
    _ when comma_environment in ["production", "prod"] -> 0.10
    _ -> 1.0
  end

if is_binary(otel_endpoint) and otel_endpoint != "" do
  resource = SystemsObservability.Resource.identity(System.get_env())

  config :opentelemetry,
    sampler: {:parent_based, %{root: {:trace_id_ratio_based, sample_ratio}}},
    resource: SystemsObservability.Resource.otel_resource(resource),
    processors: [
      otel_batch_processor: %{
        max_queue_size: 2_048,
        scheduled_delay_ms: 5_000,
        exporting_timeout_ms: 10_000,
        exporter:
          {:opentelemetry_exporter, %{protocol: :http_protobuf, endpoints: [otel_endpoint]}}
      }
    ]
else
  config :opentelemetry, traces_exporter: :none
end

case System.get_env("SALIX_SNOWFLAKE_WORKER_ID") do
  id when is_binary(id) and id != "" ->
    config :salix_store, snowflake_worker_id: id

  _ ->
    if config_env() != :prod do
      config :salix_store, snowflake_worker_id: 0
    end
end

config_path = SalixStore.ConfigJson.resolve_path()

salix_config =
  case SalixStore.ConfigJson.load(config_path) do
    {:ok, json} ->
      json

    {:error, reason} ->
      raise "failed to load salix config #{inspect(config_path)}: #{inspect(reason)}"
  end

for {app, key, value} <- SalixStore.ConfigJson.synchronicity_env(salix_config) do
  config app, [{key, value}]
end

if release_job? do
  locations =
    case SalixStore.ConfigJson.get(salix_config, ~w(release pg_authority_s_cold_result_locations)) do
      nil -> []
      value -> value
    end

  config :salix_agent, pg_import_cold_result_locations: locations
end

# ====================== Alert Router subsystem ======================
#
# This is an independently selectable pod from the same Comma release image. It
# uses a dedicated logical Postgres database on the existing Cloud SQL instance
# and owns its own Oban tables. It does not require Redis, Billing, Comma Product,
# or Salix. Provider credentials are mandatory only when delivery is active;
# the default remains fail-closed `disabled`.
if :alert_router in enabled and config_env() != :test do
  nonempty = fn value -> is_binary(value) and String.trim(value) != "" end

  alert_router_mode =
    SalixStore.ConfigJson.string(salix_config, ~w(alert_router mode)) ||
      System.get_env("ALERT_ROUTER_MODE") || "disabled"

  alert_router_mode =
    case String.downcase(String.trim(alert_router_mode)) do
      "disabled" -> :disabled
      "shadow" -> :shadow
      "live" -> :live
      value -> raise "alert_router.mode must be disabled, shadow, or live, got: #{inspect(value)}"
    end

  alert_router_database_url =
    SalixStore.ConfigJson.string(salix_config, ~w(alert_router database url)) ||
      System.get_env("ALERT_ROUTER_DATABASE_URL")

  if config_env() == :prod and not nonempty.(alert_router_database_url) do
    raise "alert_router.database.url is required for the alert_router subsystem"
  end

  alert_router_pool_size =
    if release_job? do
      2
    else
      SalixStore.ConfigJson.integer(salix_config, ~w(alert_router database pool_size)) || 4
    end

  alert_router_port =
    case Integer.parse(System.get_env("ALERT_ROUTER_PORT") || "4300") do
      {port, ""} when port > 0 and port <= 65_535 -> port
      _ -> raise "ALERT_ROUTER_PORT must be an integer from 1 through 65535"
    end

  config :alert_router,
    ecto_repos: [AlertRouter.Repo],
    start_repo: true,
    start_oban: not release_job?,
    start_http: not release_job?,
    mode: alert_router_mode,
    # Each environment runs its own Router; a live Router posts only its own
    # environment's alerts, so a staging outage never silences production.
    environment: if(comma_environment == "prod", do: "production", else: comma_environment),
    port: alert_router_port

  if nonempty.(alert_router_database_url) do
    config :alert_router, AlertRouter.Repo,
      url: alert_router_database_url,
      pool_size: alert_router_pool_size,
      telemetry_prefix: [:alert_router, :repo]
  end

  if alert_router_mode in [:shadow, :live] do
    slack_bot_token =
      SalixStore.ConfigJson.string(salix_config, ~w(alert_router slack bot_token)) ||
        System.get_env("ALERT_ROUTER_SLACK_BOT_TOKEN")

    route_channel_id =
      case alert_router_mode do
        :shadow ->
          SalixStore.ConfigJson.string(salix_config, ~w(alert_router slack shadow_channel_id)) ||
            System.get_env("ALERT_ROUTER_SHADOW_CHANNEL_ID")

        :live ->
          SalixStore.ConfigJson.string(salix_config, ~w(alert_router slack live_channel_id)) ||
            System.get_env("ALERT_ROUTER_LIVE_CHANNEL_ID")
      end

    gcp_audience =
      SalixStore.ConfigJson.string(salix_config, ~w(alert_router gcp_push audience)) ||
        System.get_env("ALERT_ROUTER_GCP_PUSH_AUDIENCE")

    gcp_service_account_email =
      SalixStore.ConfigJson.string(
        salix_config,
        ~w(alert_router gcp_push service_account_email)
      ) || System.get_env("ALERT_ROUTER_GCP_PUSH_SERVICE_ACCOUNT_EMAIL")

    grafana_secret =
      SalixStore.ConfigJson.string(salix_config, ~w(alert_router grafana_webhook secret)) ||
        System.get_env("ALERT_ROUTER_GRAFANA_WEBHOOK_SECRET")

    github_secret =
      SalixStore.ConfigJson.string(salix_config, ~w(alert_router github_webhook secret)) ||
        System.get_env("ALERT_ROUTER_GITHUB_WEBHOOK_SECRET")

    for {value, path} <- [
          {slack_bot_token, "alert_router.slack.bot_token"},
          {route_channel_id, "alert_router.slack.#{alert_router_mode}_channel_id"},
          {gcp_audience, "alert_router.gcp_push.audience"},
          {gcp_service_account_email, "alert_router.gcp_push.service_account_email"},
          {grafana_secret, "alert_router.grafana_webhook.secret"},
          {github_secret, "alert_router.github_webhook.secret"}
        ] do
      if not nonempty.(value),
        do: raise("#{path} is required when alert_router.mode=#{alert_router_mode}")
    end

    if byte_size(grafana_secret) < 32 do
      raise "alert_router.grafana_webhook.secret must contain at least 32 bytes"
    end

    if byte_size(github_secret) < 32 do
      raise "alert_router.github_webhook.secret must contain at least 32 bytes"
    end

    config :alert_router, :slack,
      bot_token: slack_bot_token,
      routes: %{Atom.to_string(alert_router_mode) => route_channel_id}

    # Optional until the Slack app's Events API subscription is configured.
    config :alert_router, :slack_progress,
      signing_secret:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router slack signing_secret)) ||
          System.get_env("ALERT_ROUTER_SLACK_SIGNING_SECRET"),
      team_id:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router slack team_id)) ||
          System.get_env("ALERT_ROUTER_SLACK_TEAM_ID"),
      app_id:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router slack app_id)) ||
          System.get_env("ALERT_ROUTER_SLACK_APP_ID"),
      investigator_bot_id:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router slack investigator_bot_id)) ||
          System.get_env("ALERT_ROUTER_SLACK_INVESTIGATOR_BOT_ID")

    config :alert_router,
      gcp_projects: %{
        staging:
          SalixStore.ConfigJson.string(salix_config, ~w(alert_router gcp_projects staging)) ||
            System.get_env("ALERT_ROUTER_GCP_STAGING_PROJECT"),
        production:
          SalixStore.ConfigJson.string(salix_config, ~w(alert_router gcp_projects production)) ||
            System.get_env("ALERT_ROUTER_GCP_PRODUCTION_PROJECT")
      },
      gke_cluster:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router gke_cluster)) ||
          System.get_env("ALERT_ROUTER_GKE_CLUSTER")

    config :alert_router, :gcp_push,
      auth_module: AlertRouter.Web.GCPPushAuth.OIDC,
      oidc_provider_enabled: true,
      audience: gcp_audience,
      service_account_email: gcp_service_account_email

    config :alert_router, :grafana_webhook, secret: grafana_secret
    config :alert_router, :github_webhook, secret: github_secret

    # Optional, independently activated source. Credentials stay on the server.
    config :alert_router, :posthog_webhook,
      secret:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router posthog_webhook secret)) ||
          System.get_env("ALERT_ROUTER_POSTHOG_WEBHOOK_SECRET"),
      project_id:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router posthog_webhook project_id)) ||
          System.get_env("ALERT_ROUTER_POSTHOG_PROJECT_ID"),
      origin:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router posthog_webhook origin)) ||
          System.get_env("ALERT_ROUTER_POSTHOG_ORIGIN"),
      environment:
        SalixStore.ConfigJson.string(salix_config, ~w(alert_router posthog_webhook environment)) ||
          System.get_env("ALERT_ROUTER_POSTHOG_ENVIRONMENT")
  else
    config :alert_router, :gcp_push,
      auth_module: AlertRouter.Web.GCPPushAuth.DenyAll,
      oidc_provider_enabled: false
  end
end

default_comma_allowed_origins =
  case comma_environment do
    environment when environment in ["production", "prod"] ->
      ["https://app.comma.surf", "https://admin.comma.surf"]

    "staging" ->
      ["https://app-staging.comma.surf", "https://admin-staging.comma.surf"]

    _local_or_test ->
      SystemsRuntime.get_env(:comma_web, :allowed_origins, [])
  end

default_comma_monoid_link_origins =
  case comma_environment do
    environment when environment in ["production", "prod"] ->
      ["https://monoid.link"]

    _other ->
      []
  end

default_comma_web_cookie_origin =
  case comma_environment do
    environment when environment in ["production", "prod"] ->
      "https://app.comma.surf"

    "staging" ->
      "https://app-staging.comma.surf"

    _local_or_test ->
      SystemsRuntime.fetch_env!(:comma_web, :web_cookie_origin)
  end

# The URL scheme the environment's desktop and mobile apps register
# (clients/packages/config `urlScheme`), for the Task deep links stations are
# given (CommaWeb.TaskLinkPort).
comma_app_url_scheme =
  case comma_environment do
    environment when environment in ["production", "prod"] -> "comma"
    "staging" -> "comma-staging"
    _local_or_test -> SystemsRuntime.fetch_env!(:comma_web, :app_url_scheme)
  end

default_comma_admin_cookie_origin =
  case comma_environment do
    environment when environment in ["production", "prod"] ->
      "https://admin.comma.surf"

    "staging" ->
      "https://admin-staging.comma.surf"

    _local_or_test ->
      SystemsRuntime.fetch_env!(:comma_web, :admin_cookie_origin)
  end

comma_allowed_origins =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma web allowed_origins)) do
    nil ->
      default_comma_allowed_origins

    origins when is_list(origins) ->
      Enum.map(origins, fn
        origin when is_binary(origin) ->
          origin = String.trim(origin)
          uri = URI.parse(origin)

          if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
               is_nil(uri.userinfo) and uri.path in [nil, ""] and is_nil(uri.query) and
               is_nil(uri.fragment) do
            origin
          else
            raise "comma.web.allowed_origins contains an invalid origin: #{inspect(origin)}"
          end

        origin ->
          raise "comma.web.allowed_origins must contain only strings, got: #{inspect(origin)}"
      end)
      |> Enum.uniq()

    value ->
      raise "comma.web.allowed_origins must be a list, got: #{inspect(value)}"
  end

comma_web_cookie_origin =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma web web_cookie_origin)) do
    nil ->
      default_comma_web_cookie_origin

    origin when is_binary(origin) ->
      origin = String.trim(origin)
      uri = URI.parse(origin)

      if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
           is_nil(uri.userinfo) and uri.path in [nil, ""] and is_nil(uri.query) and
           is_nil(uri.fragment) do
        origin
      else
        raise "comma.web.web_cookie_origin contains an invalid origin: #{inspect(origin)}"
      end

    value ->
      raise "comma.web.web_cookie_origin must be exactly one origin string, got: #{inspect(value)}"
  end

comma_admin_cookie_origin =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma web admin_cookie_origin)) do
    nil ->
      default_comma_admin_cookie_origin

    origin when is_binary(origin) ->
      origin = String.trim(origin)
      uri = URI.parse(origin)

      if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
           is_nil(uri.userinfo) and uri.path in [nil, ""] and is_nil(uri.query) and
           is_nil(uri.fragment) do
        origin
      else
        raise "comma.web.admin_cookie_origin contains an invalid origin: #{inspect(origin)}"
      end

    value ->
      raise "comma.web.admin_cookie_origin must be exactly one origin string, got: #{inspect(value)}"
  end

if Enum.count(comma_allowed_origins, &(&1 == comma_web_cookie_origin)) != 1 do
  raise "comma.web.web_cookie_origin must appear exactly once in comma.web.allowed_origins, got: #{inspect(comma_web_cookie_origin)}"
end

if Enum.count(comma_allowed_origins, &(&1 == comma_admin_cookie_origin)) != 1 do
  raise "comma.web.admin_cookie_origin must appear exactly once in comma.web.allowed_origins, got: #{inspect(comma_admin_cookie_origin)}"
end

if comma_admin_cookie_origin == comma_web_cookie_origin do
  raise "comma.web.admin_cookie_origin must differ from comma.web.web_cookie_origin"
end

comma_im_guest_entry_origins =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma web im_guest_entry_origins)) do
    nil ->
      []

    origins when is_list(origins) ->
      Enum.map(origins, fn
        origin when is_binary(origin) ->
          origin = String.trim(origin)
          uri = URI.parse(origin)

          if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
               is_nil(uri.userinfo) and uri.path in [nil, ""] and is_nil(uri.query) and
               is_nil(uri.fragment) do
            origin
          else
            raise "comma.web.im_guest_entry_origins contains an invalid origin: #{inspect(origin)}"
          end

        origin ->
          raise "comma.web.im_guest_entry_origins must contain only strings, got: #{inspect(origin)}"
      end)
      |> Enum.uniq()

    value ->
      raise "comma.web.im_guest_entry_origins must be a list, got: #{inspect(value)}"
  end

comma_monoid_link_origins =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma web monoid_link_origins)) do
    nil ->
      case System.get_env("COMMA_MONOID_LINK_ORIGINS") do
        nil ->
          default_comma_monoid_link_origins

        raw ->
          raw
          |> String.split(",", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
      end

    origins when is_list(origins) ->
      origins

    value ->
      raise "comma.web.monoid_link_origins must be a list, got: #{inspect(value)}"
  end
  |> Enum.map(fn
    origin when is_binary(origin) ->
      origin = String.trim(origin)
      uri = URI.parse(origin)

      if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
           is_nil(uri.userinfo) and uri.path in [nil, ""] and is_nil(uri.query) and
           is_nil(uri.fragment) do
        origin
      else
        raise "comma.web.monoid_link_origins contains an invalid origin: #{inspect(origin)}"
      end

    origin ->
      raise "comma.web.monoid_link_origins must contain only strings, got: #{inspect(origin)}"
  end)
  |> Enum.uniq()

config :salix_web, allowed_origins: comma_allowed_origins

config :comma_web,
  allowed_origins: comma_allowed_origins,
  web_cookie_origin: comma_web_cookie_origin,
  admin_cookie_origin: comma_admin_cookie_origin,
  im_guest_entry_origins: comma_im_guest_entry_origins,
  monoid_link_origins: comma_monoid_link_origins,
  app_url_scheme: comma_app_url_scheme,
  proactive_direct_home_enabled:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma proactive_direct_home_enabled)) != false

# Comma product Telegram DM ingress is opt-in. Webhook registration remains an
# explicit release operation (`mix comma.telegram.webhook --apply`); boot and
# migrations only validate configuration and never mutate Telegram state.
comma_telegram_enabled? =
  System.get_env("COMMA_TELEGRAM_ENABLED") == "true" or
    SalixStore.ConfigJson.get(salix_config, ~w(comma telegram enabled)) == true

if comma_telegram_enabled? do
  telegram_value = fn env_name, config_path ->
    case System.get_env(env_name) || SalixStore.ConfigJson.string(salix_config, config_path) do
      value when is_binary(value) and value != "" -> String.trim(value)
      _ -> raise "#{env_name} is required when Comma Telegram is enabled"
    end
  end

  telegram_bot_token = telegram_value.("COMMA_TELEGRAM_BOT_TOKEN", ~w(comma telegram bot_token))

  telegram_bot_username =
    telegram_value.("COMMA_TELEGRAM_BOT_USERNAME", ~w(comma telegram bot_username))
    |> String.trim_leading("@")

  telegram_public_base_url =
    telegram_value.("COMMA_TELEGRAM_PUBLIC_BASE_URL", ~w(comma telegram public_base_url))

  telegram_webhook_secret =
    telegram_value.("COMMA_TELEGRAM_WEBHOOK_SECRET", ~w(comma telegram webhook_secret))

  telegram_api_base_url =
    case System.get_env("COMMA_TELEGRAM_API_BASE_URL") do
      value when value in [nil, ""] ->
        "https://api.telegram.org"

      value when local_comma_environment? ->
        value = String.trim(value)
        uri = URI.parse(value)

        if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
             is_nil(uri.userinfo) and uri.path in [nil, ""] and is_nil(uri.query) and
             is_nil(uri.fragment) do
          String.trim_trailing(value, "/")
        else
          raise "COMMA_TELEGRAM_API_BASE_URL must be a bare http/https origin in local environments"
        end

      _value ->
        raise "COMMA_TELEGRAM_API_BASE_URL is only supported in local environments"
    end

  unless Regex.match?(~r/^[A-Za-z][A-Za-z0-9_]{1,28}[Bb][Oo][Tt]$/, telegram_bot_username) do
    raise "COMMA_TELEGRAM_BOT_USERNAME must be a valid Telegram bot username ending in bot"
  end

  unless byte_size(telegram_webhook_secret) >= 32 and byte_size(telegram_webhook_secret) <= 256 and
           Regex.match?(~r/^[A-Za-z0-9_-]+$/, telegram_webhook_secret) do
    raise "COMMA_TELEGRAM_WEBHOOK_SECRET must contain 32-256 ASCII letters, digits, underscores, or hyphens"
  end

  telegram_base_uri = URI.parse(telegram_public_base_url)
  telegram_schemes = if local_comma_environment?, do: ["http", "https"], else: ["https"]

  unless telegram_base_uri.scheme in telegram_schemes and is_binary(telegram_base_uri.host) and
           telegram_base_uri.host != "" and is_nil(telegram_base_uri.userinfo) and
           telegram_base_uri.path in [nil, ""] and is_nil(telegram_base_uri.query) and
           is_nil(telegram_base_uri.fragment) do
    raise "COMMA_TELEGRAM_PUBLIC_BASE_URL must be a bare #{Enum.join(telegram_schemes, "/")} origin"
  end

  telegram_client_id =
    System.get_env("COMMA_TELEGRAM_CLIENT_ID") ||
      SalixStore.ConfigJson.string(salix_config, ~w(comma telegram client_id))

  telegram_client_secret =
    System.get_env("COMMA_TELEGRAM_CLIENT_SECRET") ||
      SalixStore.ConfigJson.string(salix_config, ~w(comma telegram client_secret))

  if (is_binary(telegram_client_id) and telegram_client_id != "") !=
       (is_binary(telegram_client_secret) and telegram_client_secret != "") do
    raise "COMMA_TELEGRAM_CLIENT_ID and COMMA_TELEGRAM_CLIENT_SECRET must be configured together"
  end

  telegram_oidc_enabled? =
    is_binary(telegram_client_id) and telegram_client_id != "" and
      is_binary(telegram_client_secret) and telegram_client_secret != ""

  config :comma_web, :telegram,
    enabled: true,
    oidc_enabled: telegram_oidc_enabled?,
    bot_token: telegram_bot_token,
    bot_username: telegram_bot_username,
    public_base_url: String.trim_trailing(telegram_public_base_url, "/"),
    webhook_secret: telegram_webhook_secret,
    client_id: telegram_client_id,
    client_secret: telegram_client_secret,
    api_base_url: telegram_api_base_url,
    bot_adapter: CommaWeb.TelegramBot.Req,
    oidc_adapter: CommaWeb.TelegramOIDC.Oidcc

  # Comma sends lifecycle messages directly while Salix sends Agent replies.
  # Keep both clients on the same endpoint in local deterministic acceptance.
  config :salix_im, telegram_api_base_url: telegram_api_base_url
end

# Comma product LINE ingress is opt-in: Comma's one LINE Official Account.
# The webhook URL `<public base>/v1/comma/integrations/line/webhook`, "Use
# webhook" and the account's auto-reply setting are kept in the LINE consoles.
comma_line_enabled? =
  System.get_env("COMMA_LINE_ENABLED") == "true" or
    SalixStore.ConfigJson.get(salix_config, ~w(comma line enabled)) == true

if comma_line_enabled? do
  line_value = fn env_name, key ->
    case System.get_env(env_name) ||
           SalixStore.ConfigJson.string(salix_config, ["comma", "line", key]) do
      value when is_binary(value) and value != "" -> String.trim(value)
      _ -> raise "#{env_name} is required when Comma LINE is enabled"
    end
  end

  line_basic_id = line_value.("COMMA_LINE_BASIC_ID", "basic_id")

  unless Regex.match?(~r/^@[a-z0-9._-]{3,32}$/, line_basic_id) do
    raise "COMMA_LINE_BASIC_ID must be the account's basic ID, such as @123abcde"
  end

  config :comma_web, :line,
    enabled: true,
    channel_secret: line_value.("COMMA_LINE_CHANNEL_SECRET", "channel_secret"),
    channel_access_token: line_value.("COMMA_LINE_CHANNEL_ACCESS_TOKEN", "channel_access_token"),
    basic_id: line_basic_id
end

# Comma as a Linear agent is opt-in. One Linear OAuth application per
# deployment represents Comma; its webhook signing secret authenticates the
# `AgentSessionEvent` pushes. See docs/tools-integrations.md.
comma_linear_agent_enabled? =
  System.get_env("COMMA_LINEAR_AGENT_ENABLED") == "true" or
    SalixStore.ConfigJson.get(salix_config, ~w(comma linear_agent enabled)) == true

if comma_linear_agent_enabled? do
  linear_value = fn env_name, key ->
    case System.get_env(env_name) ||
           SalixStore.ConfigJson.string(salix_config, ["comma", "linear_agent", key]) do
      value when is_binary(value) and value != "" -> String.trim(value)
      _ -> raise "#{env_name} is required when the Comma Linear agent is enabled"
    end
  end

  linear_public_base_url = linear_value.("COMMA_LINEAR_AGENT_PUBLIC_BASE_URL", "public_base_url")
  linear_base_uri = URI.parse(linear_public_base_url)
  linear_schemes = if local_comma_environment?, do: ["http", "https"], else: ["https"]

  unless linear_base_uri.scheme in linear_schemes and is_binary(linear_base_uri.host) and
           linear_base_uri.host != "" and is_nil(linear_base_uri.userinfo) and
           linear_base_uri.path in [nil, ""] and is_nil(linear_base_uri.query) and
           is_nil(linear_base_uri.fragment) do
    raise "COMMA_LINEAR_AGENT_PUBLIC_BASE_URL must be a bare #{Enum.join(linear_schemes, "/")} origin"
  end

  config :comma_web, :linear_agent,
    enabled: true,
    client_id: linear_value.("COMMA_LINEAR_AGENT_CLIENT_ID", "client_id"),
    client_secret: linear_value.("COMMA_LINEAR_AGENT_CLIENT_SECRET", "client_secret"),
    webhook_secret: linear_value.("COMMA_LINEAR_AGENT_WEBHOOK_SECRET", "webhook_secret"),
    public_base_url: String.trim_trailing(linear_public_base_url, "/")
end

# One shared iMessage relay, disabled until its operator selects an identity.
comma_imessage_enabled? =
  System.get_env("COMMA_IMESSAGE_ENABLED") == "true" or
    SalixStore.ConfigJson.get(salix_config, ~w(comma imessage enabled)) == true

if comma_imessage_enabled? do
  imessage_value = fn name, key ->
    case System.get_env(name) ||
           SalixStore.ConfigJson.string(salix_config, ["comma", "imessage", key]) do
      value when is_binary(value) and value != "" -> String.trim(value)
      _ -> raise "#{name} is required when Comma iMessage is enabled"
    end
  end

  imessage_base = imessage_value.("COMMA_IMESSAGE_RELAY_BASE_URL", "relay_base_url")
  imessage_uri = URI.parse(imessage_base)
  imessage_schemes = if local_comma_environment?, do: ["http", "https"], else: ["https"]

  unless imessage_uri.scheme in imessage_schemes and is_binary(imessage_uri.host) and
           imessage_uri.host != "" and is_nil(imessage_uri.userinfo) and
           imessage_uri.path in [nil, ""] and is_nil(imessage_uri.query) and
           is_nil(imessage_uri.fragment) do
    raise "COMMA_IMESSAGE_RELAY_BASE_URL must be a bare permitted HTTP origin"
  end

  config :salix_im, :imessage,
    enabled: true,
    relay_id: imessage_value.("COMMA_IMESSAGE_RELAY_ID", "relay_id"),
    base_url: imessage_base,
    bearer_token: imessage_value.("COMMA_IMESSAGE_RELAY_BEARER_TOKEN", "relay_bearer_token"),
    shared_handle: imessage_value.("COMMA_IMESSAGE_SHARED_HANDLE", "shared_handle"),
    shared_identity:
      System.get_env("COMMA_IMESSAGE_SHARED_IDENTITY") ||
        SalixStore.ConfigJson.string(salix_config, ~w(comma imessage shared_identity)) || "Comma"
end

# Photon v2 lines: the second Comma iMessage transport.
# Disabled until an operator configures a Photon project for this deployment.
comma_photon_enabled? =
  System.get_env("COMMA_PHOTON_ENABLED") == "true" or
    SalixStore.ConfigJson.get(salix_config, ~w(comma photon enabled)) == true

if comma_photon_enabled? do
  photon_value = fn name, key ->
    case System.get_env(name) ||
           SalixStore.ConfigJson.string(salix_config, ["comma", "photon", key]) do
      value when is_binary(value) and value != "" -> String.trim(value)
      _ -> raise "#{name} is required when Comma Photon iMessage is enabled"
    end
  end

  comma_photon_group_replies? =
    case System.get_env("COMMA_PHOTON_GROUP_REPLIES") do
      "true" -> true
      "false" -> false
      _ -> SalixStore.ConfigJson.get(salix_config, ~w(comma photon group_replies)) == true
    end

  config :salix_im, :imessage_photon,
    enabled: true,
    project_id: photon_value.("COMMA_PHOTON_PROJECT_ID", "project_id"),
    api_key: photon_value.("COMMA_PHOTON_API_KEY", "api_key"),
    webhook_secret: photon_value.("COMMA_PHOTON_WEBHOOK_SECRET", "webhook_secret"),
    identity:
      System.get_env("COMMA_PHOTON_IDENTITY") ||
        SalixStore.ConfigJson.string(salix_config, ~w(comma photon identity)) || "Comma",
    group_replies: comma_photon_group_replies?
end

# OAuth/OIDC IdP endpoint flag (docs/identity-security.md). Off by
# default everywhere; enabling requires the public API origin as issuer so a
# misconfigured deployment fails at boot instead of publishing a discovery
# document with wrong endpoints.
comma_oauth_idp_enabled? =
  System.get_env("COMMA_OAUTH_IDP_ENABLED") == "true" or
    SalixStore.ConfigJson.get(salix_config, ~w(comma web oauth_idp enabled)) == true

if comma_oauth_idp_enabled? do
  comma_oauth_idp_issuer =
    System.get_env("COMMA_OAUTH_IDP_ISSUER") ||
      SalixStore.ConfigJson.string(salix_config, ~w(comma web oauth_idp issuer)) ||
      raise(
        "comma.web.oauth_idp.issuer (or COMMA_OAUTH_IDP_ISSUER) is required when the OAuth IdP is enabled"
      )

  issuer_uri = URI.parse(comma_oauth_idp_issuer)

  # OIDC Discovery §3: the issuer is an HTTPS URL, and every URL the
  # discovery document derives from it inherits the scheme. http stays
  # available only for explicit local/dev/test environments.
  allowed_issuer_schemes = if local_comma_environment?, do: ["http", "https"], else: ["https"]

  unless issuer_uri.scheme in allowed_issuer_schemes and is_binary(issuer_uri.host) and
           issuer_uri.host != "" and is_nil(issuer_uri.userinfo) and
           issuer_uri.path in [nil, ""] and is_nil(issuer_uri.query) and
           is_nil(issuer_uri.fragment) do
    raise "comma.web.oauth_idp.issuer must be a bare #{Enum.join(allowed_issuer_schemes, "/")} origin without credentials, got: #{inspect(comma_oauth_idp_issuer)}"
  end

  # Additional issuers: an explicit allowlist of other origins the IdP
  # answers as (docs/identity-security.md, "Issuers"). Each one passes the
  # primary issuer's bare-origin check. A request whose origin is not in the
  # list is answered as the primary issuer.
  comma_oauth_idp_additional_issuers =
    case System.get_env("COMMA_OAUTH_IDP_ADDITIONAL_ISSUERS") do
      value when is_binary(value) ->
        value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      nil ->
        case SalixStore.ConfigJson.get(salix_config, ~w(comma web oauth_idp additional_issuers)) do
          nil ->
            []

          values when is_list(values) ->
            if Enum.all?(values, &is_binary/1),
              do: values,
              else: raise("comma.web.oauth_idp.additional_issuers must be an array of strings")

          other ->
            raise "comma.web.oauth_idp.additional_issuers must be an array of strings, got: #{inspect(other)}"
        end
    end

  bare_issuer? = fn issuer ->
    uri = URI.parse(issuer)

    uri.scheme in allowed_issuer_schemes and is_binary(uri.host) and uri.host != "" and
      uri.host == String.downcase(uri.host) and is_nil(uri.userinfo) and
      uri.path in [nil, ""] and is_nil(uri.query) and is_nil(uri.fragment) and
      not String.ends_with?(issuer, "/") and
      not String.ends_with?(issuer, ":#{URI.default_port(uri.scheme)}")
  end

  comma_oauth_idp_additional_issuers =
    comma_oauth_idp_additional_issuers
    |> Enum.uniq()
    |> Enum.map(fn issuer ->
      cond do
        not bare_issuer?.(issuer) ->
          raise "comma.web.oauth_idp.additional_issuers entries must be bare lower-case #{Enum.join(allowed_issuer_schemes, "/")} origins without credentials, got: #{inspect(issuer)}"

        issuer == comma_oauth_idp_issuer ->
          raise "comma.web.oauth_idp.additional_issuers must not repeat the primary issuer"

        true ->
          issuer
      end
    end)

  config :comma_web, :oauth_idp_enabled, true
  config :comma_web, :oauth_idp_additional_issuers, comma_oauth_idp_additional_issuers
  config :boruta, Boruta.Oauth, issuer: comma_oauth_idp_issuer
end

# Hosted IdP login (CommaWeb.OauthIdpLogin): the issuer origin serves its own
# login page instead of sending logged-out users to web_cookie_origin/login.
# Off by default. The brand defaults to "AFK" with hosted login, else "Comma".
comma_oauth_idp_hosted_login? =
  case System.get_env("COMMA_OAUTH_IDP_HOSTED_LOGIN") do
    value when value in ["true", "false"] ->
      value == "true"

    nil ->
      case SalixStore.ConfigJson.get(salix_config, ~w(comma web oauth_idp hosted_login)) do
        value when is_boolean(value) ->
          value

        nil ->
          false

        other ->
          raise "comma.web.oauth_idp.hosted_login must be a boolean, got: #{inspect(other)}"
      end

    other ->
      raise "COMMA_OAUTH_IDP_HOSTED_LOGIN must be true or false, got: #{inspect(other)}"
  end

# An additional issuer always hosts its login page and defaults to "AFK".
comma_oauth_idp_explicit_brand_name =
  System.get_env("COMMA_OAUTH_IDP_BRAND_NAME") ||
    SalixStore.ConfigJson.string(salix_config, ~w(comma web oauth_idp brand_name))

comma_oauth_idp_brand_name =
  comma_oauth_idp_explicit_brand_name ||
    if(comma_oauth_idp_hosted_login?, do: "AFK", else: "Comma")

unless is_binary(comma_oauth_idp_brand_name) and
         String.length(String.trim(comma_oauth_idp_brand_name)) in 1..32 do
  raise "comma.web.oauth_idp.brand_name must be 1 to 32 characters"
end

config :comma_web, :oauth_idp_hosted_login, comma_oauth_idp_hosted_login?
config :comma_web, :oauth_idp_brand_name, String.trim(comma_oauth_idp_brand_name)

config :comma_web,
       :oauth_idp_additional_brand_name,
       String.trim(comma_oauth_idp_explicit_brand_name || "AFK")

bridge_public_base_url =
  SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams dashboard public_base_url)) ||
    SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams web public_base_url))

if default_template = SalixStore.ConfigJson.get(salix_config, ~w(llm default_template)) do
  config :comma_core, :default_agent_template, default_template
  config :salix_agent, llm: SalixLlm.Provider

  template_id = default_template["template_id"]
  model_id = default_template["model"]
  model_provider = default_template["provider"]

  if comma_environment == "staging" and :salix in enabled and :bridge_for_teams in enabled and
       Enum.all?([template_id, model_id, model_provider], &(is_binary(&1) and &1 != "")) do
    # Readiness seed only. The production Processor replaces this with the actual
    # project Router/template evidence before the reconciler persists a request.
    # Credentials stay outside even this diagnostic fingerprint.
    revision_template =
      default_template
      |> Map.take(["template_id", "name", "model", "provider", "max_tokens", "context_tokens"])
      |> Map.put(
        "provider_config",
        default_template
        |> Map.get("provider_config", %{})
        |> Map.take(["protocol", "base_url"])
      )

    template_revision =
      revision_template
      |> Jason.encode!()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    derivation_evidence = %{
      model_provider: model_provider,
      model_id: model_id,
      model_revision: "template-sha256:" <> template_revision,
      prompt_template_id: "bft-history-extraction",
      prompt_revision: "bft-history-extraction-v1",
      policy_revision: "bft-sourced-context-policy-v1",
      schema_revision: "people-project-decision-context-v1",
      processor_config: %{
        "temperature_millis" => 0,
        "max_output_tokens" => 4_096
      }
    }

    config :bridge_for_teams_core,
      sourced_context_processor: Salix.Bindings.SourcedContextProcessor,
      sourced_context_processor_evidence: derivation_evidence

    config :bridge_for_teams_core, BridgeForTeams.SlackHistoryOnboarding.Reconciler,
      derivation_evidence: derivation_evidence
  end
end

billing_enabled? = Enum.any?(enabled, &(&1 in [:salix, :comma_product, :bridge_for_teams]))

billing_database_url =
  if billing_enabled? and config_env() != :test do
    SalixStore.ConfigJson.string(salix_config, ~w(billing database url)) ||
      (config_env() == :prod and
         raise "billing.database.url is required for billing-capable subsystems")
  end

comma_database_url =
  if :comma_product in enabled and config_env() != :test do
    SalixStore.ConfigJson.string(salix_config, ~w(comma database url)) ||
      (config_env() == :prod and raise "comma.database.url is required for comma_product")
  end

if is_binary(comma_database_url) do
  comma_pool_size =
    if System.get_env("COMMA_RELEASE_JOB") == "1" do
      2
    else
      SalixStore.ConfigJson.integer(salix_config, ~w(comma database pool_size)) || 8
    end

  config :comma_core,
    ecto_repos: [Comma.Repo],
    start_repo: true,
    start_oban: System.get_env("COMMA_RELEASE_JOB") != "1"

  config :comma_core, Comma.Repo,
    url: comma_database_url,
    pool_size: comma_pool_size,
    telemetry_prefix: [:comma, :repo]
end

# New Comma for Teams requests to a member's own personal Comma
# (`Comma.CftPersonalHandoff`) stay off in prod until every Comma node runs
# the release that keeps their replies apart from `task_reply`. Read on every
# node, whatever its subsystems, so no node keeps a compiled default.
config :comma_core,
  cft_to_personal_handoff_enabled:
    (case SalixStore.ConfigJson.boolean(salix_config, ~w(comma cft_to_personal_handoff_enabled)) do
       nil -> config_env() != :prod
       enabled -> enabled
     end)

# The same to a colleague's personal Comma (`Comma.CftPersonalHandoff`):
# its own switch, off in prod until every Comma node runs the release that
# knows such requests (a release without it would take one for a plain grant's).
config :comma_core,
  cft_to_personal_colleague_handoff_enabled:
    (case SalixStore.ConfigJson.boolean(
            salix_config,
            ~w(comma cft_to_personal_colleague_handoff_enabled)
          ) do
       nil -> config_env() != :prod
       enabled -> enabled
     end)

# Group triage's private investigations (`SalixIM.GroupTriage`, Feishu and
# Lark): off until every node runs the release that knows them, since a node
# of the previous release would evaluate their drafts again and post a
# receipt. Turn `salix_im.group_triage_private_investigation` on in a second
# step after the rollout. Off, a delegation stays silent. Read on every node.
config :salix_im,
  group_triage_private_investigation:
    SalixStore.ConfigJson.boolean(salix_config, ~w(salix_im group_triage_private_investigation)) ==
      true

# The Team Workspace feature flag (`Comma.TeamWorkspaces.Availability`): off
# in prod unless `comma.team_workspaces_enabled` turns it on for every User.
# `comma.team_workspaces_org_ids` opens the Team Workspaces of these Comma for
# Teams Organizations to their members; Comma admins always have them.
config :comma_core,
  team_workspaces_enabled:
    (case SalixStore.ConfigJson.boolean(salix_config, ~w(comma team_workspaces_enabled)) do
       nil -> config_env() != :prod
       enabled -> enabled
     end),
  team_workspaces_org_ids:
    SalixStore.ConfigJson.get(salix_config, ~w(comma team_workspaces_org_ids))
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))

config :comma_core,
  point_to_ask_enabled:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma point_to_ask_enabled)) != false,
  point_to_ask_user_ids:
    SalixStore.ConfigJson.get(salix_config, ~w(comma point_to_ask_user_ids))
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))

# The Proactivity feature flag (`Comma.Proactivity.Availability`): off in every
# environment unless `comma.proactivity_enabled` turns it on for every User or
# `comma.proactivity_user_ids` names the User.
config :comma_core,
  proactivity_enabled:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma proactivity_enabled)) == true,
  home_spaces_enabled: true,
  home_spaces_user_ids:
    SalixStore.ConfigJson.get(salix_config, ~w(comma home_spaces_user_ids))
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != "")),
  proactivity_user_ids:
    SalixStore.ConfigJson.get(salix_config, ~w(comma proactivity_user_ids))
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != "")),
  proactivity_lane_f_enabled:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma proactivity_lane_f_enabled)),
  proactivity_lane_tr_enabled:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma proactivity_lane_tr_enabled)),
  proactive_image_enabled:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma proactive_image_enabled)),
  proactive_image_user_ids:
    SalixStore.ConfigJson.get(salix_config, ~w(comma proactive_image_user_ids))
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != "")),
  proactive_image_allow_tenant_pool:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma proactive_image_allow_tenant_pool)) ==
      true,
  proactive_demo_enabled:
    SalixStore.ConfigJson.boolean(salix_config, ~w(comma proactive_demo_enabled)),
  proactive_demo_user_ids:
    SalixStore.ConfigJson.get(salix_config, ~w(comma proactive_demo_user_ids))
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))

# Serving Comma nodes export to the configured PostHog project automatically.
# Release jobs do not send product observations.
config :comma_core, :analytics,
  api_key:
    if(:comma_product in enabled and System.get_env("COMMA_RELEASE_JOB") != "1",
      do: SalixStore.ConfigJson.string(salix_config, ~w(comma analytics api_key))
    ),
  host: SalixStore.ConfigJson.string(salix_config, ~w(comma analytics host)),
  api_host: SalixStore.ConfigJson.string(salix_config, ~w(comma analytics api_host)),
  personal_api_key:
    if(:comma_product in enabled and System.get_env("COMMA_RELEASE_JOB") != "1",
      do: SalixStore.ConfigJson.string(salix_config, ~w(comma analytics personal_api_key))
    ),
  project_id: SalixStore.ConfigJson.string(salix_config, ~w(comma analytics project_id)),
  environment: comma_environment,
  internal_email_domains:
    SalixStore.ConfigJson.get(salix_config, ~w(comma analytics internal_email_domains)) ||
      ~w(cue.surf comma.surf),
  excluded_user_ids:
    SalixStore.ConfigJson.get(salix_config, ~w(comma analytics excluded_user_ids))
    |> List.wrap()
    |> Enum.filter(&is_binary/1)

# Comma for Teams signup funnel events go to the same product analytics project,
# from nodes that serve the Teams dashboard. Release jobs send nothing.
config :bridge_for_teams_core, :cft_analytics,
  api_key:
    if(:bridge_for_teams in enabled and System.get_env("COMMA_RELEASE_JOB") != "1",
      do: SalixStore.ConfigJson.string(salix_config, ~w(comma analytics api_key))
    ),
  host: SalixStore.ConfigJson.string(salix_config, ~w(comma analytics host)),
  environment: comma_environment,
  internal_email_domains:
    SalixStore.ConfigJson.get(salix_config, ~w(comma analytics internal_email_domains)) ||
      ~w(cue.surf comma.surf)

comma_apple_client_id =
  SalixStore.ConfigJson.string(salix_config, ~w(comma apple_auth client_id)) ||
    System.get_env("COMMA_APPLE_CLIENT_ID")

if is_binary(comma_apple_client_id) and comma_apple_client_id != "" do
  config :comma_core, :apple_auth, client_id: comma_apple_client_id
end

# Sign in with Apple for the web (hosted IdP login): the Services ID and the
# team key that signs its client secret. All four, or none.
comma_apple_web =
  for {key, env} <- [
        web_client_id: "COMMA_APPLE_WEB_CLIENT_ID",
        team_id: "COMMA_APPLE_TEAM_ID",
        key_id: "COMMA_APPLE_KEY_ID",
        private_key: "COMMA_APPLE_PRIVATE_KEY"
      ],
      value =
        System.get_env(env) ||
          SalixStore.ConfigJson.string(salix_config, ["comma", "apple_auth", Atom.to_string(key)]),
      is_binary(value) and value != "" do
    {key, value}
  end

case length(comma_apple_web) do
  0 ->
    :ok

  4 ->
    config :comma_core, :apple_auth, comma_apple_web

  _ ->
    raise "comma.apple_auth web_client_id, team_id, key_id and private_key must be set together"
end

comma_google_web_client_id =
  SalixStore.ConfigJson.string(salix_config, ~w(comma google_auth web_client_id))

if is_binary(comma_google_web_client_id) and comma_google_web_client_id != "" do
  config :comma_core, :google_auth, web_client_id: comma_google_web_client_id
end

comma_google_ios_client_id =
  SalixStore.ConfigJson.string(salix_config, ~w(comma google_auth ios_client_id))

if is_binary(comma_google_ios_client_id) and comma_google_ios_client_id != "" do
  config :comma_core, :google_auth, ios_client_id: comma_google_ios_client_id
end

comma_google_electron_client_id =
  SalixStore.ConfigJson.string(salix_config, ~w(comma google_auth electron_client_id))

if is_binary(comma_google_electron_client_id) and comma_google_electron_client_id != "" do
  config :comma_core, :google_auth, electron_client_id: comma_google_electron_client_id
end

comma_google_android_client_ids =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma google_auth android_client_ids)) do
    nil ->
      []

    ids when is_list(ids) ->
      Enum.map(ids, fn id ->
        case is_binary(id) && String.trim(id) do
          trimmed when is_binary(trimmed) and trimmed != "" -> trimmed
          _invalid -> raise("comma.google_auth.android_client_ids must contain nonempty strings")
        end
      end)

    _invalid ->
      raise("comma.google_auth.android_client_ids must be a list")
  end

if comma_google_android_client_ids != [] do
  config :comma_core, :google_auth, android_client_ids: comma_google_android_client_ids
end

comma_google_electron_client_secret =
  SalixStore.ConfigJson.string(salix_config, ~w(comma google_auth electron_client_secret)) ||
    System.get_env("COMMA_GOOGLE_ELECTRON_CLIENT_SECRET")

if is_binary(comma_google_electron_client_secret) and comma_google_electron_client_secret != "" do
  config :comma_core, :google_auth, electron_client_secret: comma_google_electron_client_secret
end

# Server-side code exchange for the web client (hosted IdP login).
comma_google_web_client_secret =
  SalixStore.ConfigJson.string(salix_config, ~w(comma google_auth web_client_secret)) ||
    System.get_env("COMMA_GOOGLE_WEB_CLIENT_SECRET")

if is_binary(comma_google_web_client_secret) and comma_google_web_client_secret != "" do
  config :comma_core, :google_auth, web_client_secret: comma_google_web_client_secret
end

default_comma_afk_id_issuer =
  case comma_environment do
    environment when environment in ["production", "prod"] ->
      "https://auth.afk.surf"

    _other ->
      nil
  end

comma_afk_id_issuer =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma afk_id_auth issuer)) do
    nil ->
      case System.get_env("COMMA_AFK_ID_ISSUER") do
        nil -> default_comma_afk_id_issuer
        raw -> raw
      end

    issuer when is_binary(issuer) ->
      issuer

    value ->
      raise "comma.afk_id_auth.issuer must be a string, got: #{inspect(value)}"
  end

if is_binary(comma_afk_id_issuer) and String.trim(comma_afk_id_issuer) != "" do
  config :comma_core, :afk_id_auth,
    issuer: comma_afk_id_issuer |> String.trim() |> String.trim_trailing("/")
end

default_comma_afk_id_client_ids =
  case comma_environment do
    environment when environment in ["production", "prod"] ->
      ["comma-monoid-link"]

    _other ->
      []
  end

comma_afk_id_client_ids =
  case SalixStore.ConfigJson.get(salix_config, ~w(comma afk_id_auth client_ids)) do
    nil ->
      case System.get_env("COMMA_AFK_ID_CLIENT_IDS") do
        nil ->
          default_comma_afk_id_client_ids

        raw ->
          raw
          |> String.split(",", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
      end

    ids when is_list(ids) ->
      Enum.map(ids, fn id ->
        case is_binary(id) && String.trim(id) do
          trimmed when is_binary(trimmed) and trimmed != "" -> trimmed
          _invalid -> raise("comma.afk_id_auth.client_ids must contain nonempty strings")
        end
      end)

    _invalid ->
      raise("comma.afk_id_auth.client_ids must be a list")
  end

if comma_afk_id_client_ids != [] do
  config :comma_core, :afk_id_auth, client_ids: comma_afk_id_client_ids
end

for {key, path, env} <- [
      {:jwks_url, ~w(comma afk_id_auth jwks_url), "COMMA_AFK_ID_JWKS_URL"},
      {:token_url, ~w(comma afk_id_auth token_url), "COMMA_AFK_ID_TOKEN_URL"}
    ],
    raw = SalixStore.ConfigJson.string(salix_config, path) || System.get_env(env),
    is_binary(raw) and String.trim(raw) != "" do
  config :comma_core, :afk_id_auth, [{key, String.trim(raw)}]
end

signup_cap =
  SalixStore.ConfigJson.integer(salix_config, ~w(comma billing signup_credit_daily_cap_usd)) ||
    2_000

if signup_cap < 0, do: raise("comma.billing.signup_credit_daily_cap_usd must be nonnegative")
config :comma_core, signup_credit_daily_cap_usd: signup_cap

if domains =
     SalixStore.ConfigJson.get(salix_config, ~w(comma billing signup_credit_excluded_domains)) do
  unless is_list(domains) and Enum.all?(domains, &(is_binary(&1) and &1 != "")),
    do: raise("comma.billing.signup_credit_excluded_domains must be a list of domains")

  config :comma_core, signup_credit_excluded_domains: Enum.map(domains, &String.downcase/1)
end

# OAuth IdP key-encryption key (docs/identity-security.md, D3 as revised
# 2026-08-25): signing key pairs live in the shared comma_oauth_signing_keys
# table; this KEK (32 bytes, base64) only unwraps their encrypted private
# halves at read time. It arrives from the content-addressed comma-secrets
# Secret like every other Comma credential and participates in no rotation
# protocol. Absent KEK leaves the IdP unconfigured (valid while no IdP
# endpoint is routed); a malformed value fails the boot.
# Operator-owned identities that differ per deployment: the Google Workspace
# domain whose accounts may administer Comma, the support mailbox, the Stripe
# price lookup-key prefix, and the billing-account id prefix for new workspaces.
for {key, path} <- [
      admin_email_domain: ~w(comma admin email_domain),
      support_email: ~w(comma email support),
      stripe_lookup_key_prefix: ~w(comma billing stripe_lookup_key_prefix),
      billing_account_prefix: ~w(comma billing account_prefix)
    ],
    value = SalixStore.ConfigJson.string(salix_config, path),
    is_binary(value) and value != "" do
  config :comma_core, [{key, value}]
end

# Mini Apps (Comma.MiniApps.Config): the private dispatch Worker, the Workers
# for Platforms namespace, the pairwise viewer-ID key and the template
# repository. JSON section `comma.mini_apps`; each value may also come from
# its COMMA_MINI_APPS_* environment variable. Without the Cloudflare and
# dispatch settings, deploys with a backend and backend calls are refused.
comma_mini_apps =
  for key <-
        ~w(dispatch_base_url dispatch_secret cloudflare_account_id cloudflare_api_token dispatch_namespace viewer_key template_repo link_base_url app_storage_module_path)a,
      value =
        System.get_env("COMMA_MINI_APPS_" <> String.upcase(Atom.to_string(key))) ||
          SalixStore.ConfigJson.string(salix_config, ["comma", "mini_apps", Atom.to_string(key)]),
      is_binary(value) and value != "" do
    {key, value}
  end

case Keyword.get(comma_mini_apps, :viewer_key) do
  key when is_binary(key) and byte_size(key) < 32 ->
    raise "comma.mini_apps.viewer_key must contain at least 32 bytes"

  _ ->
    :ok
end

if comma_mini_apps != [], do: config(:comma_core, :mini_apps, comma_mini_apps)

case System.get_env("COMMA_OAUTH_IDP_KEK") do
  nil ->
    :ok

  "" ->
    :ok

  encoded ->
    case Base.decode64(encoded) do
      {:ok, kek} when byte_size(kek) == 32 ->
        config :comma_core, :oauth_idp, kek: kek

      _other ->
        raise "COMMA_OAUTH_IDP_KEK must be exactly 32 bytes, base64-encoded"
    end
end

# Station control plane (Comma.Stations). Every setting has a default
# (Comma.Stations.Config): the signing-key KEK falls back to one derived from
# the subscription storage key, the origin to the request's own.
station_list = fn name ->
  (System.get_env(name) || "")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
end

station_origin =
  case System.get_env("COMMA_STATION_ORIGIN") do
    value when value in [nil, ""] ->
      nil

    value ->
      origin = String.trim_trailing(value, "/")

      unless Regex.match?(~r{\Ahttps?://[A-Za-z0-9.-]+(:[0-9]+)?\z}, origin),
        do: raise("COMMA_STATION_ORIGIN must be a bare http(s) origin, got: #{inspect(value)}")

      origin
  end

station_kek =
  case System.get_env("COMMA_STATION_SIGNING_KEK") do
    value when value in [nil, ""] ->
      nil

    encoded ->
      case Base.decode64(encoded) do
        {:ok, kek} when byte_size(kek) == 32 -> kek
        _ -> raise "COMMA_STATION_SIGNING_KEK must be exactly 32 bytes, base64-encoded"
      end
  end

station_gateway_keys = station_list.("COMMA_STATION_GATEWAY_KEYS")

unless Enum.all?(station_gateway_keys, &Regex.match?(~r/\A[0-9a-f]{64}\z/, &1)),
  do: raise("COMMA_STATION_GATEWAY_KEYS must be comma-separated 64-hex iroh node ids")

station_release_manifest =
  case System.get_env("COMMA_STATION_RELEASE_MANIFEST") do
    value when value in [nil, ""] ->
      nil

    json ->
      case Jason.decode(json) do
        {:ok, %{"version" => version} = manifest} when is_binary(version) -> manifest
        _ -> raise "COMMA_STATION_RELEASE_MANIFEST must be a JSON object with a string version"
      end
  end

station_release_base =
  case System.get_env("COMMA_STATION_RELEASE_BASE_URL") do
    value when value in [nil, ""] ->
      nil

    value ->
      base = String.trim_trailing(value, "/")

      unless Regex.match?(~r{\Ahttps://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?\z}, base),
        do: raise("COMMA_STATION_RELEASE_BASE_URL must be an https URL without query")

      base
  end

config :comma_core,
       :stations,
       [
         origin: station_origin,
         relay_urls: station_list.("COMMA_STATION_RELAY_URLS"),
         route_policy: System.get_env("COMMA_STATION_ROUTE_POLICY"),
         gateway_keys: station_gateway_keys,
         release_manifest: station_release_manifest,
         release_manifest_url: System.get_env("COMMA_STATION_RELEASE_MANIFEST_URL"),
         release_base_url: station_release_base
       ]
       |> Enum.reject(fn {_key, value} -> value in [nil, "", []] end)

# Salix keeps the keys that sign member credentials (SalixStore.Stations),
# those copied from Comma among them, sealed under this KEK.
if station_kek, do: config(:salix_store, :stations, kek: station_kek)

if :comma_product in enabled do
  comma_profile_avatar_bucket =
    System.get_env("COMMA_PROFILE_AVATAR_BUCKET") ||
      SalixStore.ConfigJson.string(salix_config, ~w(comma profile_avatar bucket)) ||
      if(comma_environment == "local", do: "comma-user-avatar-dev")

  # Hosted bucket names are live GCS resources and come from the environment's
  # configuration. Production must never write avatars into a staging or dev bucket.
  if comma_environment in ["staging", "production", "prod"] and
       not (is_binary(comma_profile_avatar_bucket) and comma_profile_avatar_bucket != "") do
    raise "Comma profile avatars need comma.profile_avatar.bucket in #{comma_environment}"
  end

  if comma_environment in ["production", "prod"] and is_binary(comma_profile_avatar_bucket) and
       String.match?(comma_profile_avatar_bucket, ~r/(^|[-_.])(staging|dev)([-_.]|$)/) do
    raise "production Comma profile avatars cannot use the non-production bucket #{comma_profile_avatar_bucket}"
  end

  comma_profile_avatar_config =
    if comma_environment in ["local", "selfhost"] do
      [
        adapter: Comma.ProfileAvatar.Storage.S3,
        bucket: comma_profile_avatar_bucket,
        endpoint:
          System.get_env("COMMA_PROFILE_AVATAR_S3_ENDPOINT") ||
            SalixStore.ConfigJson.string(salix_config, ~w(storage endpoint)) ||
            "http://127.0.0.1:19000",
        region:
          System.get_env("COMMA_PROFILE_AVATAR_S3_REGION") ||
            SalixStore.ConfigJson.string(salix_config, ~w(storage region)) || "us-east-1",
        access_key_id:
          System.get_env("COMMA_PROFILE_AVATAR_S3_ACCESS_KEY_ID") ||
            SalixStore.ConfigJson.string(salix_config, ~w(storage access_key_id)) ||
            "minioadmin",
        secret_access_key:
          System.get_env("COMMA_PROFILE_AVATAR_S3_SECRET_ACCESS_KEY") ||
            SalixStore.ConfigJson.string(salix_config, ~w(storage secret_access_key)) ||
            "minioadmin"
      ]
    else
      [adapter: Comma.ProfileAvatar.Storage.GCS, bucket: comma_profile_avatar_bucket]
    end

  config :comma_core, :profile_avatar, comma_profile_avatar_config

  comma_auth_secret =
    case SalixStore.ConfigJson.string(salix_config, ~w(comma auth secret)) do
      value when is_binary(value) -> String.trim(value)
      nil -> nil
    end

  comma_rate_limit_secret =
    case SalixStore.ConfigJson.string(salix_config, ~w(comma auth rate_limit_secret)) do
      value when is_binary(value) -> String.trim(value)
      nil -> nil
    end

  comma_redis_url =
    SalixStore.ConfigJson.string(salix_config, ~w(comma auth redis_url))

  comma_login_from = SalixStore.ConfigJson.string(salix_config, ~w(comma email from))

  comma_postmark_token =
    SalixStore.ConfigJson.string(salix_config, ~w(email postmark_server_token))

  if comma_environment == "selfhost" do
    config :comma_core, :auth,
      auto_create_users:
        SalixStore.ConfigJson.boolean(salix_config, ~w(comma auth auto_create_users)) == true

    config :comma_core,
           :selfhost_owner_email,
           SalixStore.ConfigJson.string(salix_config, ~w(comma selfhost owner_email))
  end

  comma_email_provider =
    SalixStore.ConfigJson.string(salix_config, ~w(comma email provider)) ||
      if(local_comma_environment?, do: "smtp", else: "postmark")

  unless comma_email_provider in ["smtp", "postmark"],
    do: raise("comma.email.provider must be smtp or postmark")

  if comma_email_provider == "smtp" do
    smtp = SalixStore.ConfigJson.get(salix_config, ~w(comma email smtp)) || %{}
    tls = Map.get(smtp, "tls", if(local_comma_environment?, do: "never", else: "always"))
    unless tls in ["always", "never"], do: raise("comma.email.smtp.tls must be always or never")

    if Map.get(smtp, "username", "") != "" and tls == "never" and
         Map.get(smtp, "ssl", false) != true do
      raise "Authenticated SMTP requires TLS or SSL"
    end

    config :comma_core, :mail,
      host: Map.get(smtp, "host", "localhost"),
      port: Map.get(smtp, "port", 1025),
      username: Map.get(smtp, "username", ""),
      password: Map.get(smtp, "password", ""),
      tls: if(tls == "always", do: :always, else: :never),
      ssl: Map.get(smtp, "ssl", false)
  end

  if not local_comma_environment? do
    required_email =
      if comma_email_provider == "postmark",
        do: [{comma_postmark_token, "email.postmark_server_token"}],
        else: []

    for {value, path} <-
          required_email ++
            [
              {comma_auth_secret, "comma.auth.secret"},
              {comma_rate_limit_secret, "comma.auth.rate_limit_secret"},
              {comma_redis_url, "comma.auth.redis_url"},
              {comma_login_from, "comma.email.from"}
            ] do
      if not is_binary(value) or String.trim(value) == "" do
        raise "#{path} is required for production Comma email authentication"
      end
    end

    if byte_size(comma_auth_secret) < 32 or byte_size(comma_rate_limit_secret) < 32 do
      raise "comma.auth secrets must each contain at least 32 bytes"
    end

    if comma_auth_secret == comma_rate_limit_secret do
      raise "comma.auth.secret and comma.auth.rate_limit_secret must be different"
    end

    redis_uri = URI.parse(comma_redis_url)

    if redis_uri.scheme not in ["redis", "rediss"] or not is_binary(redis_uri.host) or
         redis_uri.host == "" do
      raise "comma.auth.redis_url must be an absolute redis:// or rediss:// URL"
    end
  end

  comma_auth_runtime =
    [
      secret: comma_auth_secret,
      rate_limit_secret: comma_rate_limit_secret,
      redis_url: comma_redis_url
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)

  comma_auth_runtime =
    if config_env() == :prod do
      [
        challenge_store: Comma.AuthChallengeStore.Redis,
        email_delivery:
          if(comma_email_provider == "smtp",
            do: Comma.EmailDelivery.SMTP,
            else: Comma.EmailDelivery.Postmark
          ),
        expose_codes: false
      ] ++ comma_auth_runtime
    else
      comma_auth_runtime
    end

  config :comma_core, :auth, comma_auth_runtime

  config :comma_core, :auth_abuse,
    enabled: SalixStore.ConfigJson.boolean(salix_config, ~w(comma auth abuse enabled)) == true,
    turnstile: [
      site_key:
        SalixStore.ConfigJson.string(salix_config, ~w(comma auth abuse turnstile site_key)),
      secret: SalixStore.ConfigJson.string(salix_config, ~w(comma auth abuse turnstile secret))
    ],
    apple: [
      app_id: SalixStore.ConfigJson.string(salix_config, ~w(comma auth abuse apple app_id)),
      environment:
        SalixStore.ConfigJson.string(salix_config, ~w(comma auth abuse apple environment))
    ],
    play: [
      decoder_service_account:
        SalixStore.ConfigJson.string(
          salix_config,
          ~w(comma auth abuse play decoder_service_account)
        ),
      project_number:
        SalixStore.ConfigJson.string(salix_config, ~w(comma auth abuse play project_number)),
      package_name: "surf.comma.android",
      certificate_digests:
        SalixStore.ConfigJson.get(salix_config, ~w(comma auth abuse play certificate_digests)) ||
          []
    ]

  if is_binary(comma_login_from) do
    config :comma_core, :mail, from: comma_login_from
  end

  if is_binary(comma_postmark_token) do
    # Comma-only pods do not execute the Salix app-env mapping below, but the
    # shared Postmark adapter still owns this provider credential.
    config :salix_store, postmark_server_token: comma_postmark_token
  end
end

if is_binary(billing_database_url) do
  config :billing_core,
    ecto_repos: [BillingCore.Repo],
    start_repo: true,
    repo: BillingCore.Repo,
    typed_sink: SalixAnalytics.Sink.Noop,
    llm_typed_sink: SalixAnalytics.Sink.Noop,
    charge_typed_sink: SalixAnalytics.Sink.Noop,
    fee_control_typed_sink: SalixAnalytics.Sink.Noop

  config :billing_commerce,
    repo: BillingCore.Repo,
    cycle_scheduler_enabled: config_env() != :test,
    cycle_scheduler: [interval_ms: 60_000, limit: 50]

  config :bridge_for_teams_core, BridgeForTeams.OrgTopup,
    min_cents:
      SalixStore.ConfigJson.integer(salix_config, ~w(billing org_topup min_cents)) || 500,
    max_cents:
      SalixStore.ConfigJson.integer(salix_config, ~w(billing org_topup max_cents)) || 5_000_000,
    max_config_credits:
      SalixStore.ConfigJson.integer(salix_config, ~w(billing org_topup max_config_credits)) ||
        50_000_000_000

  config :salix_agent,
    llm_metering_mod: BillingCore.LLMMetering,
    media_billing_mod: Comma.Billing.AgentMedia,
    # The hosted model allowance the runtime chooses models under
    # (docs/billing-models.md#hosted-model-allowance).
    hosted_model_policy_mod: Comma.Billing.HostedModels

  config :salix_web, vm_metering_mod: BillingCore.ResourceMetering
  config :salix_voice, metering_mod: BillingCore.VoiceMetering
  config :salix_store, storage_metering_mod: BillingCore.ResourceMetering

  config :billing_stripe,
    repo: BillingCore.Repo,
    secret_key: SalixStore.ConfigJson.string(salix_config, ~w(billing stripe secret_key)),
    webhook_secret: SalixStore.ConfigJson.string(salix_config, ~w(billing stripe webhook_secret)),
    automatic_tax:
      SalixStore.ConfigJson.boolean(salix_config, ~w(billing stripe automatic_tax)) == true,
    portal_configuration_id:
      SalixStore.ConfigJson.string(salix_config, ~w(billing stripe portal_configuration_id))

  # App Store Server API key (In-App Purchase key).
  config :billing_apple,
    issuer_id: SalixStore.ConfigJson.string(salix_config, ~w(billing apple issuer_id)),
    key_id: SalixStore.ConfigJson.string(salix_config, ~w(billing apple key_id)),
    private_key: SalixStore.ConfigJson.string(salix_config, ~w(billing apple private_key)),
    bundle_id: SalixStore.ConfigJson.string(salix_config, ~w(billing apple bundle_id))

  if SalixStore.ConfigJson.boolean(salix_config, ~w(billing stripe force_http1)) == true do
    config :stripity_stripe,
      hackney_opts: [protocols: [:http1]]
  end

  config :billing_core, BillingCore.Repo,
    url: billing_database_url,
    pool_size: SalixStore.ConfigJson.integer(salix_config, ~w(billing database pool_size)) || 10
end

# ====================== Salix subsystem ======================
#
# willow-style config.json (SalixStore.ConfigJson): one structured JSON file —
# `/etc/salix/config.json` when present — applied here at boot, in every env.
# See config/config.example.json for the sections.
if :salix in enabled do
  merged = SalixStore.ConfigJson.app_env(salix_config)

  for {app, key, value} <- merged do
    config app, [{key, value}]
  end

  # Control-plane Postgres repo (docs/storage-search.md).
  # Tenant API keys are served from it, so a salix-capable prod node without
  # the DSN cannot authenticate tenant requests — fail the boot loudly.
  salix_database_url =
    if config_env() != :test do
      SalixStore.ConfigJson.string(salix_config, ~w(salix database url)) ||
        (config_env() == :prod and
           raise "salix.database.url is required for the salix subsystem")
    end

  if is_binary(salix_database_url) do
    release_job? = System.get_env("COMMA_RELEASE_JOB") == "1"

    config :salix_store,
      ecto_repos: [SalixStore.Repo],
      start_repo: true

    config :salix_store,
           SalixStore.Repo,
           Keyword.merge(
             [url: salix_database_url],
             SalixStore.ConfigJson.salix_repo_opts(salix_config, release_job?)
           )
  end

  # Browser OAuth starts in the Bridge for Teams dashboard but completes on
  # Salix's callback listener. Keep the cross-origin return explicit and
  # configuration-backed so remote MCP OAuth never becomes an open redirect.
  if is_binary(bridge_public_base_url) do
    config :salix_web, oauth_return_base_urls: [bridge_public_base_url]
  end

  # Per-pod advertise host is derived from Kubernetes status.podIP and cannot be
  # represented by the shared config secret.
  if advertise_host = System.get_env("SALIX_ADVERTISE_HOST") do
    config :salix_env, advertise_host: advertise_host
  end

  lookup = fn app, key ->
    Enum.find_value(merged, fn {a, k, v} -> if a == app and k == key, do: v end)
  end

  # Derived/structured settings -------------------------------------------

  # Salix cluster discovery uses Kubernetes headless-service DNS or gossip.
  case lookup.(:salix_cluster, :strategy) do
    "kubernetes_dns" ->
      service =
        lookup.(:salix_cluster, :k8s_headless_service) ||
          raise "cluster.k8s_headless_service is required with kubernetes_dns"

      config :salix_cluster,
        topologies: [
          salix: [
            strategy: Cluster.Strategy.Kubernetes.DNS,
            config: [service: service, application_name: "salix"]
          ]
        ]

    "gossip" ->
      config :salix_cluster, topologies: [salix: [strategy: Cluster.Strategy.Gossip]]

    _ ->
      :ok
  end

  # IM provider public base URL. SalixIM builds the Slack/Feishu webhook,
  # OAuth-callback, and App-Manifest URLs from `:salix_im, :public_base_url`,
  # which must match the externally-reachable Salix API host that serves
  # `/v1/im/*` (config.json `web.api_base_url` → `:salix_web, :public_base_url`).
  # The salix_web router keeps it fresh on IM requests, but the BridgeForTeams
  # dashboard builds the Slack manifest over `:erpc` — bypassing that lazy sync —
  # so seed it here at boot to avoid the `http://127.0.0.1:4000` fallback.
  if im_base = lookup.(:salix_web, :public_base_url) do
    config :salix_im, public_base_url: im_base
  end

  # Concurrency bound for the IM identity fallback scan: unknown app_ids
  # walk the whole connect prefix, and the webhook routes reach that walk
  # pre-authentication, so requests over the bound get a retryable 503
  # instead of stacking more full-prefix scans. Default 4 (in code); see
  # docs/identity-security.md.
  if im_scan_cap =
       SalixStore.ConfigJson.integer(salix_config, ~w(im identity_scan_max_concurrency)) do
    config :salix_im, identity_scan_max_concurrency: im_scan_cap
  end

  # Encrypted agent event archive — needs BOTH age recipients and a ClickHouse
  # endpoint. Only PUBLIC keys appear here; no private half is ever configured,
  # which is what makes the archive write-only from the cluster's side.
  # docs/observability.md
  archive_recipients =
    case SalixStore.ConfigJson.get(salix_config, ~w(archive agent_events recipients)) do
      list when is_list(list) ->
        Enum.map(list, fn entry ->
          %{key_id: entry["key_id"], public_key: entry["public_key"]}
        end)

      _ ->
        []
    end

  archive_enabled? =
    archive_recipients != [] and
      SalixStore.ConfigJson.boolean(salix_config, ~w(archive agent_events enabled)) != false

  # Recipients without a ClickHouse endpoint is a misconfiguration that would
  # otherwise fail QUIETLY and expensively: every sealed row would be buffered
  # and then dropped. Refusing to enable the archive and saying so is the honest
  # outcome — the loop is unaffected either way.
  if archive_enabled? and is_nil(lookup.(:salix_analytics, :clickhouse_url)) do
    IO.warn(
      "archive.agent_events has recipients but no ClickHouse endpoint is configured; " <>
        "the encrypted agent event archive stays DISABLED",
      []
    )
  end

  if archive_enabled? and not is_nil(lookup.(:salix_analytics, :clickhouse_url)) do
    config :salix_analytics,
      event_archive: [
        enabled: true,
        recipients: archive_recipients,
        # Batching is load-bearing against ClickHouse, not just an optimization:
        # every INSERT creates a part, and single-row inserts at loop frequency
        # bury the merge scheduler.
        batch_size:
          SalixStore.ConfigJson.integer(salix_config, ~w(archive agent_events batch_size)) || 200,
        flush_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(archive agent_events flush_ms)) || 2_000,
        max_buffer:
          SalixStore.ConfigJson.integer(salix_config, ~w(archive agent_events max_buffer)) ||
            5_000,
        batch_bytes:
          SalixStore.ConfigJson.integer(salix_config, ~w(archive agent_events batch_bytes)) ||
            4_194_304
      ]

    config :salix_agent, event_archive_mod: SalixAnalytics.EventArchive
  end

  # Analytics ClickHouse sink — enabled when a URL is configured.
  if ch = lookup.(:salix_analytics, :clickhouse_url) do
    clickhouse_database = lookup.(:salix_analytics, :clickhouse_database)
    typed_database = lookup.(:salix_analytics, :clickhouse_typed_database) || clickhouse_database

    config :salix_analytics,
      sink: SalixAnalytics.Sink.ClickHouse,
      typed_sink: SalixAnalytics.Sink.ClickHouseTyped,
      typed_sink_worker: true,
      metering_enabled: true,
      clickhouse: [
        base_url: ch,
        table: lookup.(:salix_analytics, :clickhouse_table) || "salix_analytics.events",
        database: clickhouse_database,
        typed_database: typed_database,
        user: lookup.(:salix_analytics, :clickhouse_user),
        password: lookup.(:salix_analytics, :clickhouse_password)
      ]

    # Activation follows the deployment environment, never a JSON toggle.
    # Missing connection credentials fail semantic calls, not Comma startup.
    config :salix_im, slack_message_search_reader: SalixAnalytics.SlackMessageSearch
    config :salix_analytics, slack_semantic_file_source: SalixIM.SlackSemanticFiles

    config :salix_analytics,
      slack_semantic_search: [
        environment: comma_environment,
        url: SalixStore.ConfigJson.string(salix_config, ~w(slack_semantic_search url)),
        client_id:
          SalixStore.ConfigJson.string(salix_config, ~w(slack_semantic_search client_id)),
        client_secret:
          SalixStore.ConfigJson.string(salix_config, ~w(slack_semantic_search client_secret))
      ]

    # Slack message mirror. Default on wherever ClickHouse is configured.
    # `slack_mirror.enabled: false` is the kill switch. Tenant/channel
    # coverage is still the bot's membership. Design: docs/tools-integrations.md
    slack_mirror_enabled? =
      SalixStore.ConfigJson.boolean(salix_config, ~w(slack_mirror enabled)) != false

    config :salix_analytics,
      slack_mirror: [
        # Largest single INSERT into ClickHouse. Batching is load-bearing:
        # every INSERT creates a part, and a busy workspace's message rate
        # would bury the merge scheduler in single-row parts.
        batch_size:
          SalixStore.ConfigJson.integer(salix_config, ~w(slack_mirror batch_size)) || 200
      ]

    # Mirror readers query ClickHouse independently of the mirror write gate.
    config :salix_im,
      slack_message_mirror_reader_mod: SalixAnalytics.SlackMirror.Reader

    if slack_mirror_enabled? do
      config :salix_im, slack_message_mirror_mod: SalixAnalytics.SlackMirror
    end

    config :salix_im,
      slack_message_mirror_outbox_drainer: [
        batch_size:
          SalixStore.ConfigJson.integer(salix_config, ~w(slack_mirror outbox batch_size)) || 200,
        # How often an idle Pod looks for rows; also the live path's latency.
        drain_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(slack_mirror outbox drain_ms)) || 2_000
      ],
      slack_message_mirror_backfill: [
        # One Slack request per this many milliseconds per installation.
        # conversations.history is special-tier (~50+/min per workspace+bot).
        # 1.5s is ~40/min, more than half of that budget, with room left for
        # live tool calls. Retry-After is still the ceiling.
        pace_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(slack_mirror backfill pace_ms)) || 1_500,
        # Installations walked at once on one Pod. Each is a separate Slack
        # budget, so this is parallelism, not pressure on one token.
        max_concurrent_passes:
          SalixStore.ConfigJson.integer(
            salix_config,
            ~w(slack_mirror backfill max_concurrent_passes)
          ) ||
            4,
        # How far back to index, as a Slack ts in microseconds. 0 means to the
        # beginning of every channel; lowering it later resumes the walk.
        floor_ts_us:
          SalixStore.ConfigJson.integer(salix_config, ~w(slack_mirror backfill floor_ts_us)) || 0,
        # How often a fully indexed installation is revisited. A channel join
        # and going live kick due now; this is the idle revisit, not discovery.
        pass_interval_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(slack_mirror backfill pass_interval_ms)) ||
            3_600_000
      ]

    # Feishu message mirror and its search. Default on wherever ClickHouse is
    # configured; `feishu_mirror.enabled: false` is the kill switch for ingest,
    # backfill and search. Coverage is the app's chat membership and scopes.
    # Design: docs/tools-integrations.md
    feishu_mirror_enabled? =
      SalixStore.ConfigJson.boolean(salix_config, ~w(feishu_mirror enabled)) != false

    config :salix_analytics,
      feishu_mirror: [
        batch_size:
          SalixStore.ConfigJson.integer(salix_config, ~w(feishu_mirror batch_size)) || 200
      ]

    if feishu_mirror_enabled? do
      config :salix_im,
        feishu_message_mirror_mod: SalixAnalytics.FeishuMirror,
        feishu_mirror_reader_mod: SalixAnalytics.FeishuMirror.Reader
    end

    config :salix_im,
      feishu_message_mirror_outbox_drainer: [
        batch_size:
          SalixStore.ConfigJson.integer(salix_config, ~w(feishu_mirror outbox batch_size)) || 200,
        drain_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(feishu_mirror outbox drain_ms)) || 2_000
      ],
      feishu_message_mirror_backfill: [
        # One Feishu request per this many milliseconds per app. The message
        # list API allows far more; this leaves the budget to live tool calls.
        pace_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(feishu_mirror backfill pace_ms)) || 500,
        max_concurrent_passes:
          SalixStore.ConfigJson.integer(
            salix_config,
            ~w(feishu_mirror backfill max_concurrent_passes)
          ) || 2,
        # How often a fully indexed app is revisited; new chats are found then.
        pass_interval_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(feishu_mirror backfill pass_interval_ms)) ||
            3_600_000
      ]

    # Record of QQ group messages and its search. Default on wherever
    # ClickHouse is configured; `qq_mirror.enabled: false` is the kill switch
    # for ingest and search. Design: SalixIM.QQMessageRecord.
    config :salix_analytics,
      qq_mirror: [
        batch_size: SalixStore.ConfigJson.integer(salix_config, ~w(qq_mirror batch_size)) || 200
      ]

    if SalixStore.ConfigJson.boolean(salix_config, ~w(qq_mirror enabled)) != false do
      config :salix_im,
        qq_message_record_mod: SalixAnalytics.QQMirror,
        qq_message_record_reader_mod: SalixAnalytics.QQMirror.Reader
    end

    config :salix_im,
      qq_message_record_outbox_drainer: [
        batch_size:
          SalixStore.ConfigJson.integer(salix_config, ~w(qq_mirror outbox batch_size)) || 200,
        drain_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(qq_mirror outbox drain_ms)) || 2_000
      ]

    # Record of Lark messages and its search. Default on wherever ClickHouse
    # is configured; `lark_mirror.enabled: false` is the kill switch for
    # ingest, backfill and search. Coverage is the app's chat membership and
    # scopes. Design: SalixIM.LarkMessageRecord.
    config :salix_analytics,
      lark_mirror: [
        batch_size: SalixStore.ConfigJson.integer(salix_config, ~w(lark_mirror batch_size)) || 200
      ]

    if SalixStore.ConfigJson.boolean(salix_config, ~w(lark_mirror enabled)) != false do
      config :salix_im,
        lark_message_record_mod: SalixAnalytics.LarkMirror,
        lark_message_record_reader_mod: SalixAnalytics.LarkMirror.Reader
    end

    config :salix_im,
      lark_message_record_outbox_drainer: [
        batch_size:
          SalixStore.ConfigJson.integer(salix_config, ~w(lark_mirror outbox batch_size)) || 200,
        drain_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(lark_mirror outbox drain_ms)) || 2_000
      ],
      lark_message_record_backfill: [
        # One Lark request per this many milliseconds per app. The message
        # list API allows far more; this leaves the budget to live tool calls.
        pace_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(lark_mirror backfill pace_ms)) || 500,
        max_concurrent_passes:
          SalixStore.ConfigJson.integer(
            salix_config,
            ~w(lark_mirror backfill max_concurrent_passes)
          ) || 2,
        # How often a fully indexed app is revisited; new chats are found then.
        pass_interval_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(lark_mirror backfill pass_interval_ms)) ||
            3_600_000
      ]

    config :billing_core,
      typed_sink: SalixAnalytics.TypedSinkWorker,
      llm_typed_sink: SalixAnalytics.TypedSinkWorker,
      charge_typed_sink: SalixAnalytics.TypedSinkWorker,
      fee_control_typed_sink: SalixAnalytics.TypedSinkWorker,
      agent_observability_typed_sink: SalixAnalytics.TypedSinkWorker,
      agent_observability_typed_sink_server: SalixAnalytics.AgentObservabilitySinkWorker

    config :salix_agent,
      agent_observability_mod: BillingCore.AgentObservability

    config :bridge_for_teams_core,
      storage_metering: [
        enabled: true,
        interval_ms:
          SalixStore.ConfigJson.integer(salix_config, ~w(billing storage_metering interval_ms)) ||
            3_600_000,
        sample_window_seconds:
          SalixStore.ConfigJson.integer(
            salix_config,
            ~w(billing storage_metering sample_window_seconds)
          ) || 3_600,
        provider:
          SalixStore.ConfigJson.string(salix_config, ~w(billing storage_metering provider)) ||
            "gcs",
        sku:
          SalixStore.ConfigJson.string(salix_config, ~w(billing storage_metering sku)) ||
            "regional",
        storage_tier:
          SalixStore.ConfigJson.string(salix_config, ~w(billing storage_metering storage_tier)) ||
            "regional",
        max_objects:
          SalixStore.ConfigJson.integer(salix_config, ~w(billing storage_metering max_objects)) ||
            25_000
      ]
  end

  if config_env() != :test do
    # Router IM tools (`im.connects_list`, `im.provider_apis_list`, and dynamic
    # `im_api.*` operations). The provider backend lives in the independent IM
    # domain; salix_agent reaches it through this runtime seam.
    config :salix_agent, im_provider_mod: SalixIM.Provider

    # Manual meeting intent is owned by the Router's meeting.join tool. Keep
    # the legacy provider interceptor unconfigured so Slack and Feishu human
    # messages always continue through normal Router ingress.
    config :salix_im, meeting_provider_handler: nil

    meeting_runtime_url = lookup.(:salix_meet, :runtime_base_url)
    meeting_driver_mode = lookup.(:salix_meet, :runtime_driver_mode)

    salix_meet_config = [
      provider_mod: SalixMeet.ProviderDispatcher,
      delivery: [],
      # Kept for diagnostics: the effective driver below is derived with
      # runtime_url taking precedence, and the raw mode lets boot-time and
      # status checks surface a runtime_url/driver conflict.
      runtime_driver_mode: meeting_driver_mode
    ]

    salix_meet_config =
      cond do
        is_binary(meeting_runtime_url) and String.trim(meeting_runtime_url) != "" ->
          salix_meet_config ++
            [
              runtime_driver: SalixMeet.RuntimeDriver.HTTP,
              runtime_base_url: meeting_runtime_url
            ]

        is_binary(meeting_driver_mode) and String.trim(meeting_driver_mode) == "connector" ->
          salix_meet_config ++ [runtime_driver: SalixMeet.RuntimeDriver.Connector]

        true ->
          salix_meet_config
      end

    config :salix_meet, salix_meet_config
  end

  # Admin dashboard endpoint (LiveView under /dash, shared listener). `server`
  # stays false in all envs — SalixWeb.Endpoint invokes it as a plug. In prod a
  # real secret_key_base is required (signs the admin session cookie). The
  # endpoint :url is the externally-reachable base URL (config.json
  # `web.api_base_url` → `:salix_web, :public_base_url`), so the LiveView
  # websocket origin check passes in prod; outside prod it is relaxed
  # (`check_origin: false`) since the listener is reached via 127.0.0.1.
  dash_secret =
    lookup.(:salix_web, :dashboard_secret_key_base) ||
      (config_env() == :prod and
         raise "salix_dashboard.secret_key_base is required for the admin dashboard endpoint")

  dash_url_config =
    case lookup.(:salix_web, :public_base_url) |> then(&(&1 && URI.parse(&1))) do
      %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) ->
        [url: [scheme: scheme, host: host, port: uri.port || URI.default_port(scheme)]]

      _ ->
        []
    end

  config :salix_web,
         SalixWeb.DashboardEndpoint,
         [server: false] ++
           dash_url_config ++
           if(is_binary(dash_secret), do: [secret_key_base: dash_secret], else: []) ++
           if(config_env() != :prod, do: [check_origin: false], else: []) ++
           if(config_env() == :prod,
             do: [cache_static_manifest: "priv/static/cache_manifest.json"],
             else: []
           )

  # Prod hard requirements — validated on the effective config view. Only
  # enforced when Salix runs on this node.
  if config_env() == :prod do
    for {label, app, key} <- [
          {"storage.endpoint", :salix_store, :s3_endpoint},
          {"storage.bucket", :salix_store, :s3_bucket},
          {"storage.access_key_id", :salix_store, :s3_access_key_id},
          {"storage.secret_access_key", :salix_store, :s3_secret_access_key}
        ] do
      lookup.(app, key) || raise "required configuration missing: #{label}"
    end

    lookup.(:salix_web, :api_token) ||
      raise "required configuration missing: web.api_token"
  end
end

# ====================== BridgeForTeams subsystem ======================
#
# Config is loaded only when this node runs the bridge_for_teams subsystem (design
# §8). In :test the Repo + fakes come from config/test.exs, so this block does
# nothing there. S3 is reused from salix_store (already configured).
bridge_database_url =
  SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams database url)) ||
    (:bridge_for_teams in enabled and config_env() == :prod and
       raise "bridge_for_teams.database.url is required for the bridge_for_teams subsystem")

if config_env() != :test and is_binary(bridge_database_url) do
  config :bridge_for_teams_core, BridgeForTeams.Repo,
    url: bridge_database_url,
    pool_size:
      SalixStore.ConfigJson.integer(salix_config, ~w(bridge_for_teams database pool_size)) ||
        10
end

if :bridge_for_teams in enabled and config_env() != :test do
  config :bridge_for_teams_core,
    org_auto_topup_failure_hook: {BridgeForTeams.OrgBillingAlerts, :notify_auto_topup_failed}

  config :billing_core,
    org_billing_alert_callback:
      {BridgeForTeams.OrgBillingAlertTasks, BridgeForTeams.OrgBillingAlerts,
       :evaluate_after_charge}

  if is_binary(bridge_database_url) do
    config :bridge_for_teams_core, BridgeForTeams.Repo,
      url: bridge_database_url,
      pool_size:
        SalixStore.ConfigJson.integer(salix_config, ~w(bridge_for_teams database pool_size)) ||
          10
  end

  # The sourced-context executor is BFT-owned and must also be configured on a
  # future BFT-only node. Today's colocated nodes receive the same tuple through
  # the Salix app-env mapping above; Config deep-merges the identical value.
  for {app, key, value} <- SalixStore.ConfigJson.sourced_context_env(salix_config),
      app == :bridge_for_teams_core do
    config app, [{key, value}]
  end

  for {app, key, value} <- SalixStore.ConfigJson.m2square_env(salix_config),
      app == :bridge_for_teams_core do
    config app, [{key, value}]
  end

  # Public base URL (OIDC redirect URIs and the dashboard endpoint URL used by
  # Phoenix origin checks). Prefer the dashboard key; keep the old web key as a
  # compatibility fallback for existing config secrets.
  if base = bridge_public_base_url do
    config :bridge_for_teams_web, public_base_url: base
  end

  # Dashboard-hosted admin CLI installer. Prefer the product bft_cli section;
  # keep dashboard.* compatibility keys for one-off existing deployment config.
  if base_url =
       SalixStore.ConfigJson.string(
         salix_config,
         ~w(bridge_for_teams bft_cli artifact_base_url)
       ) ||
         SalixStore.ConfigJson.string(
           salix_config,
           ~w(bridge_for_teams dashboard bft_cli_artifact_base_url)
         ) do
    config :bridge_for_teams_web, bft_cli_artifact_base_url: String.trim_trailing(base_url, "/")
  end

  if release_id =
       SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams bft_cli release_id)) ||
         SalixStore.ConfigJson.string(
           salix_config,
           ~w(bridge_for_teams dashboard bft_cli_release_id)
         ) do
    config :bridge_for_teams_web, bft_cli_release_id: release_id
  end

  if artifact_url =
       SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams bft_cli artifact_url)) ||
         SalixStore.ConfigJson.string(
           salix_config,
           ~w(bridge_for_teams dashboard bft_cli_artifact_url)
         ) do
    config :bridge_for_teams_web, bft_cli_artifact_url: artifact_url
  end

  if sha256 =
       SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams bft_cli sha256)) ||
         SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams dashboard bft_cli_sha256)) do
    config :bridge_for_teams_web, bft_cli_sha256: sha256
  end

  # Dashboard endpoint (port 4101; serves the React SPA and its JSON API). Boots only in prod or when
  # bridge_for_teams.dashboard.server=true; needs a real secret_key_base in prod.
  dash_port =
    SalixStore.ConfigJson.integer(salix_config, ~w(bridge_for_teams dashboard port)) || 4101

  dash_secret =
    SalixStore.ConfigJson.string(salix_config, ~w(bridge_for_teams dashboard secret_key_base)) ||
      (config_env() == :prod and
         raise "bridge_for_teams.dashboard.secret_key_base is required for the dashboard endpoint")

  dash_server? =
    case SalixStore.ConfigJson.boolean(salix_config, ~w(bridge_for_teams dashboard server)) do
      nil -> config_env() == :prod
      value -> value
    end

  # Prod: serve the fingerprinted assets written by `mix phx.digest`
  # (assets.deploy) so ~p"/assets/*" resolves to digested, far-future-
  # cacheable URLs. Manifest path is relative to the app's priv/ in the
  # release; absent outside prod (no digest there).
  dash_url_config =
    case bridge_public_base_url && URI.parse(bridge_public_base_url) do
      %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) ->
        [url: [scheme: scheme, host: host, port: uri.port || URI.default_port(scheme)]]

      _ ->
        []
    end

  dash_config =
    [
      http: [
        ip: {0, 0, 0, 0},
        port: dash_port,
        http_options: [log_exceptions_with_status_codes: 500..599, log_protocol_errors: false]
      ],
      server: dash_server?
    ] ++
      dash_url_config ++
      if(is_binary(dash_secret), do: [secret_key_base: dash_secret], else: []) ++
      if(config_env() == :prod,
        do: [cache_static_manifest: "priv/static/cache_manifest.json"],
        else: []
      )

  config :bridge_for_teams_web, BridgeForTeamsWeb.DashboardEndpoint, dash_config

  if is_binary(dash_secret) do
    config :bridge_for_teams_core,
      quote_signing_secret: dash_secret,
      personal_link_secret: dash_secret
  end

  # Personal link writes (`BridgeForTeams.PersonalBridge`) stay off in prod
  # until every BridgeForTeams node runs the release whose Team binding writes
  # take the organization lock; unlinking and erasure always run.
  config :bridge_for_teams_core,
    personal_link_writes_enabled:
      (case SalixStore.ConfigJson.boolean(
              salix_config,
              ~w(bridge_for_teams personal_link_writes_enabled)
            ) do
         nil -> config_env() != :prod
         enabled -> enabled
       end)

  if slug =
       SalixStore.ConfigJson.string(
         salix_config,
         ~w(bridge_for_teams dashboard impersonator_org_slug)
       ) do
    config :bridge_for_teams_web, impersonator_org_slug: slug
  end

  # Dev/e2e-only login bypass (browser end-to-end tests). NEVER honored in prod:
  # the gate is both config_env() and an explicit config value, and the
  # controller 404s when the flag is off. Used by the Playwright suite to obtain
  # a real session without driving an external IdP.
  if config_env() != :prod and
       SalixStore.ConfigJson.boolean(salix_config, ~w(bridge_for_teams dashboard dev_login)) ==
         true do
    config :bridge_for_teams_web, dev_login: true

    # Dev-login bypasses only the external IdP; Salix remains real. Browser SSO
    # smokes can still drive callback/session behavior through provider fakes.
    config :bridge_for_teams_core,
      oidc_provider: BridgeForTeams.Auth.OIDC.Fake,
      feishu_provider: BridgeForTeams.Auth.Feishu.Fake,
      lark_provider: BridgeForTeams.Auth.Lark.Fake
  end
end

subscription_key =
  SalixStore.ConfigJson.string(salix_config, ~w(subscription_proxy storage_key)) ||
    System.get_env("SALIX_SUBSCRIPTION_STORAGE_KEY")

if subscription_key do
  config :salix_agent, :subscription_storage_key, Base.decode64!(subscription_key)
end

# SALIX_CONFIG_JSON is rendered by the existing release bundle into the
# secret-mounted config.json already loaded above. Do not introduce a separate
# key mount or put signing material in values/logs. Only local legacy setups
# without comma.apns may use the original explicitly configured file path.
apns_config =
  case SalixStore.ConfigJson.apns_config(salix_config) do
    nil ->
      private_key =
        case System.get_env("COMMA_APNS_PRIVATE_KEY_PATH") do
          nil ->
            nil

          path ->
            case File.read(path) do
              {:ok, pem} -> pem
              {:error, _} -> nil
            end
        end

      SalixStore.ConfigJson.apns_config(salix_config,
        team_id: System.get_env("COMMA_APNS_TEAM_ID"),
        key_id: System.get_env("COMMA_APNS_KEY_ID"),
        bundle_id: System.get_env("COMMA_APPLE_BUNDLE_ID"),
        private_key: private_key
      )

    profiles ->
      profiles
  end

config :comma_core, :apns, apns_config || []

# Kubernetes injects COMMA_SSH_PORT for the comma-ssh Service as a tcp:// URL.
# Use a distinct application setting, and ignore it on non-product nodes.
if :comma_product in enabled do
  if port = System.get_env("COMMA_SSH_LISTEN_PORT") do
    config :comma_ssh, port: String.to_integer(port)
  end
end

# The daily brief's extraction model runs in Salix on the Swarm Router's model,
# and the What's new model on the platform's.
if :salix in enabled and :bridge_for_teams in enabled do
  config :bridge_for_teams_core, daily_brief_model: Salix.Bindings.DailyBriefModel
  config :bridge_for_teams_core, whats_new_model: Salix.Bindings.WhatsNewModel
end
