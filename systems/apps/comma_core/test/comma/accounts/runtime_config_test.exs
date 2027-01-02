defmodule Comma.Accounts.RuntimeConfigTest do
  # Every case reads config/runtime.exs as production would. Booting `mix run`
  # costs seconds, so setup_all evaluates all cases in one child VM, applying
  # each case's environment in turn, and the tests assert on its results.
  use SystemsClock.Case, async: false

  @read_config ~S|config = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)|

  @origins_expression @read_config <>
                        ~S|; IO.puts("COMMA_ORIGINS=" <> Jason.encode!(get_in(config, [:comma_web, :allowed_origins]))); IO.puts("COMMA_WEB_COOKIE_ORIGIN=" <> get_in(config, [:comma_web, :web_cookie_origin])); IO.puts("COMMA_ADMIN_COOKIE_ORIGIN=" <> get_in(config, [:comma_web, :admin_cookie_origin]))|

  @avatar_expression ~S'''
  avatar = get_in(Config.Reader.read!("config/runtime.exs", env: :prod, target: :host), [:comma_core, :profile_avatar])
  IO.puts("AVATAR_BUCKET=" <> inspect(avatar[:bucket]))
  '''

  @email_expression ~S'''
  config = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
  auth = get_in(config, [:comma_core, :auth])
  mail = get_in(config, [:comma_core, :mail])
  IO.puts("AUTH_STORE=" <> inspect(auth[:challenge_store]))
  IO.puts("AUTH_DELIVERY=" <> inspect(auth[:email_delivery]))
  IO.puts("AUTH_EXPOSE=" <> inspect(auth[:expose_codes]))
  IO.puts("AUTH_SECRETS_DISTINCT=" <> inspect(auth[:secret] != auth[:rate_limit_secret]))
  IO.puts("MAIL_FROM=" <> mail[:from])
  IO.puts("POSTMARK_CONFIGURED=" <> inspect(is_binary(get_in(config, [:salix_store, :postmark_server_token]))))
  '''

  @trim_expression ~S'''
  auth = get_in(Config.Reader.read!("config/runtime.exs", env: :prod, target: :host), [:comma_core, :auth])
  IO.puts("AUTH_SECRET_TRIMMED=" <> inspect(auth[:secret] == String.duplicate("s", 32)))
  IO.puts("AUTH_RATE_LIMIT_SECRET_TRIMMED=" <> inspect(auth[:rate_limit_secret] == String.duplicate("r", 32)))
  '''

  @abuse_expression ~S'''
  config = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
  abuse = get_in(config, [:comma_core, :auth_abuse])
  IO.puts("ABUSE_SETTINGS=" <> Jason.encode!(%{enabled: abuse[:enabled], site_key: abuse[:turnstile][:site_key], secret_configured: is_binary(abuse[:turnstile][:secret]), apple: Map.new(abuse[:apple]), play: Map.new(abuse[:play])}))
  '''

  @telegram_expression ~S'''
  telegram = get_in(Config.Reader.read!("config/runtime.exs", env: :prod, target: :host), [:comma_web, :telegram])
  IO.puts("TELEGRAM_ENABLED=" <> inspect(telegram[:enabled]))
  IO.puts("TELEGRAM_BOT=" <> inspect(telegram[:bot_username]))
  IO.puts("TELEGRAM_OIDC=" <> inspect(telegram[:oidc_enabled]))
  IO.puts("TELEGRAM_API_BASE=" <> inspect(telegram[:api_base_url]))
  '''

  @handoff_expression ~S"""
  config = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
  IO.puts("CFT_TO_PERSONAL=" <> inspect(get_in(config, [:comma_core, :cft_to_personal_handoff_enabled])))
  IO.puts("CFT_TO_COLLEAGUE=" <> inspect(get_in(config, [:comma_core, :cft_to_personal_colleague_handoff_enabled])))
  """

  @team_workspaces_expression ~S"""
  config = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
  IO.puts("TEAM_WORKSPACES=" <> inspect(get_in(config, [:comma_core, :team_workspaces_enabled])))
  IO.puts("TEAM_WORKSPACE_ORGS=" <> inspect(get_in(config, [:comma_core, :team_workspaces_org_ids])))
  """

  @idp_issuers_expression @read_config <>
                            ~S|; IO.puts("IDP_ADDITIONAL_ISSUERS=" <> Jason.encode!(get_in(config, [:comma_web, :oauth_idp_additional_issuers])))|

  @monoid_link_afk_id_expression @read_config <>
                                   ~S'''
                                   ; afk_id = get_in(config, [:comma_core, :afk_id_auth]) || []
                                   IO.puts("MONOID_LINK_ORIGINS=" <> Jason.encode!(get_in(config, [:comma_web, :monoid_link_origins])))
                                   IO.puts("AFK_ID_AUTH=" <> Jason.encode!(%{issuer: afk_id[:issuer], client_ids: afk_id[:client_ids]}))
                                   '''

  @nonprod_monoid_link_afk_id_expression ~S'''
  defaults = [
    allowed_origins: ["https://selfhost.example.com", "https://admin.example.com"],
    web_cookie_origin: "https://selfhost.example.com",
    admin_cookie_origin: "https://admin.example.com",
    app_url_scheme: "comma-test"
  ]

  previous = Map.new(defaults, fn {key, _} -> {key, Application.fetch_env(:comma_web, key)} end)
  Enum.each(defaults, fn {key, value} -> Application.put_env(:comma_web, key, value) end)

  try do
    config = Config.Reader.read!("config/runtime.exs", env: :prod, target: :host)
    afk_id = get_in(config, [:comma_core, :afk_id_auth]) || []
    IO.puts("MONOID_LINK_ORIGINS=" <> Jason.encode!(get_in(config, [:comma_web, :monoid_link_origins])))
    IO.puts("AFK_ID_AUTH=" <> Jason.encode!(%{issuer: afk_id[:issuer], client_ids: afk_id[:client_ids]}))
  after
    Enum.each(previous, fn
      {key, {:ok, value}} -> Application.put_env(:comma_web, key, value)
      {key, :error} -> Application.delete_env(:comma_web, key)
    end)
  end
  '''

  @telegram_env [
    {"COMMA_TELEGRAM_ENABLED", "true"},
    {"COMMA_TELEGRAM_BOT_TOKEN", "bot-token"},
    {"COMMA_TELEGRAM_BOT_USERNAME", "@CommaProductBot"},
    {"COMMA_TELEGRAM_PUBLIC_BASE_URL", "https://api.comma.test"},
    {"COMMA_TELEGRAM_WEBHOOK_SECRET", String.duplicate("s", 32)},
    {"COMMA_TELEGRAM_API_BASE_URL", nil},
    {"COMMA_TELEGRAM_CLIENT_ID", nil},
    {"COMMA_TELEGRAM_CLIENT_SECRET", nil}
  ]

  @invalid_cookie_origins [
    {%{comma: %{web: %{web_cookie_origin: ["https://app.comma.surf"]}}},
     "comma.web.web_cookie_origin must be exactly one origin string"},
    {%{comma: %{web: %{web_cookie_origin: "https://preview.comma.surf"}}},
     "comma.web.web_cookie_origin must appear exactly once in comma.web.allowed_origins"},
    {%{comma: %{web: %{admin_cookie_origin: "https://admin.comma.surf/path"}}},
     "comma.web.admin_cookie_origin contains an invalid origin"},
    {%{comma: %{web: %{admin_cookie_origin: "https://app.comma.surf"}}},
     "comma.web.admin_cookie_origin must differ from comma.web.web_cookie_origin"}
  ]

  @missing_email_auth [
    {%{comma: %{auth: %{secret: nil}}}, "comma.auth.secret"},
    {%{email: %{postmark_server_token: nil}}, "email.postmark_server_token"}
  ]

  @weak_auth [
    {%{comma: %{auth: %{secret: "  " <> String.duplicate("s", 30) <> "  "}}},
     "comma.auth secrets must each contain at least 32 bytes"},
    {%{
       comma: %{
         auth: %{
           secret: " #{String.duplicate("s", 32)}",
           rate_limit_secret: "#{String.duplicate("s", 32)}\t"
         }
       }
     }, "comma.auth.secret and comma.auth.rate_limit_secret must be different"},
    {%{comma: %{auth: %{redis_url: "https://redis.example.com"}}},
     "comma.auth.redis_url must be an absolute redis:// or rediss:// URL"}
  ]

  setup_all do
    dir =
      Path.join(
        System.tmp_dir!(),
        "comma-runtime-config-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    %{results: read_runtime_configs(dir, cases(dir))}
  end

  test "additional IdP issuers are an explicit list of bare origins", %{results: results} do
    assert {output, 0} = results.idp_additional_env

    assert output =~
             ~S|IDP_ADDITIONAL_ISSUERS=["https://auth.afk.test","https://auth.example.test"]|

    assert {output, 0} = results.idp_additional_json
    assert output =~ ~S|IDP_ADDITIONAL_ISSUERS=["https://auth.afk.test"]|

    assert {output, 0} = results.idp_additional_port
    assert output =~ ~S|IDP_ADDITIONAL_ISSUERS=["https://auth.afk.test:8443"]|

    for name <- [:idp_additional_path, :idp_additional_http, :idp_additional_default_port] do
      {output, status} = Map.fetch!(results, name)
      refute status == 0
      assert output =~ "comma.web.oauth_idp.additional_issuers entries must be bare"
    end

    {output, status} = results.idp_additional_primary
    refute status == 0
    assert output =~ "must not repeat the primary issuer"
  end

  test "production and staging trust only their own product and Admin browser origins", %{
    results: results
  } do
    {production_output, 0} = results.production_origins

    assert production_output =~
             ~S|COMMA_ORIGINS=["https://app.comma.surf","https://admin.comma.surf"]|

    assert production_output =~ "COMMA_WEB_COOKIE_ORIGIN=https://app.comma.surf"
    assert production_output =~ "COMMA_ADMIN_COOKIE_ORIGIN=https://admin.comma.surf"
    refute production_output =~ "app-staging.comma.surf"
    refute production_output =~ "admin-staging.comma.surf"

    {staging_output, 0} = results.staging_origins

    assert staging_output =~
             ~S|COMMA_ORIGINS=["https://app-staging.comma.surf","https://admin-staging.comma.surf"]|

    assert staging_output =~ "COMMA_WEB_COOKIE_ORIGIN=https://app-staging.comma.surf"
    assert staging_output =~ "COMMA_ADMIN_COOKIE_ORIGIN=https://admin-staging.comma.surf"
  end

  test "production email auth forces Redis and Postmark without code exposure", %{
    results: results
  } do
    {output, 0} = results.production_email

    assert output =~ "AUTH_STORE=Comma.AuthChallengeStore.Redis"
    assert output =~ "AUTH_DELIVERY=Comma.EmailDelivery.Postmark"
    assert output =~ "AUTH_EXPOSE=false"
    assert output =~ "AUTH_SECRETS_DISTINCT=true"
    assert output =~ "MAIL_FROM=login@comma.test"
    assert output =~ "POSTMARK_CONFIGURED=true"
    refute output =~ "runtime-otp-secret"
    refute output =~ "runtime-rate-limit-secret"
    refute output =~ "runtime-postmark-token"
  end

  test "proof provider settings load from JSON without making optional providers a startup requirement",
       %{results: results} do
    {configured, 0} = results.production_abuse
    assert configured =~ ~s|"enabled":true|
    assert configured =~ ~s|"site_key":"json-site"|
    assert configured =~ ~s|"secret_configured":true|
    assert configured =~ ~s|"app_id":"TEAMID.surf.comma.ios"|
    assert configured =~ ~s|"environment":"production"|

    assert configured =~
             ~s|"decoder_service_account":"decoder@example-project.iam.gserviceaccount.com"|

    assert configured =~ ~s|"project_number":"123"|
    assert configured =~ ~s|"certificate_digests":["release-digest"]|
    refute configured =~ "json-turnstile-secret"
    {default, 0} = results.default_abuse
    assert default =~ ~s|"enabled":false|
    assert default =~ ~s|"decoder_service_account":null|
  end

  test "an environment Redis URL cannot replace missing auth JSON configuration", %{
    results: results
  } do
    {output, status} = results.missing_json_redis
    refute status == 0
    assert output =~ "comma.auth.redis_url is required"
  end

  test "production rejects weak, reused, or malformed auth configuration", %{results: results} do
    for {{_override, expected_error}, index} <- Enum.with_index(@weak_auth) do
      {output, status} = Map.fetch!(results, {:weak_auth, index})
      refute status == 0
      assert output =~ expected_error
    end
  end

  test "a product-only production node makes no personal Comma requests until the JSON turns them on",
       %{results: results} do
    assert {output, 0} = results.handoff_default
    assert output =~ "CFT_TO_PERSONAL=false"
    assert output =~ "CFT_TO_COLLEAGUE=false"
    assert {output, 0} = results.handoff_enabled
    assert output =~ "CFT_TO_PERSONAL=true"
    assert output =~ "CFT_TO_COLLEAGUE=true"
  end

  test "production hides Team Workspaces until the JSON turns them on", %{results: results} do
    assert {output, 0} = results.team_workspaces_default
    assert output =~ "TEAM_WORKSPACES=false"
    assert output =~ "TEAM_WORKSPACE_ORGS=[]"
    assert {output, 0} = results.team_workspaces_enabled
    assert output =~ "TEAM_WORKSPACES=true"
    assert output =~ ~s(TEAM_WORKSPACE_ORGS=["org-internal"])
  end

  test "selfhost HTTP cookies reject non-loopback origins", %{results: results} do
    {output, status} = results.selfhost_http
    refute status == 0
    assert output =~ "Use HTTPS for remote access"
  end

  test "monoid.link origins and AFK ID auth default only in production and prod", %{
    results: results
  } do
    for name <- [:monoid_afk_production, :monoid_afk_prod] do
      assert {output, 0} = Map.fetch!(results, name)
      assert output =~ ~S|MONOID_LINK_ORIGINS=["https://monoid.link"]|
      assert output =~ ~S|"issuer":"https://auth.afk.surf"|
      assert output =~ ~S|"client_ids":["comma-monoid-link"]|
    end

    for name <- [:monoid_afk_staging, :monoid_afk_selfhost, :monoid_afk_test, :monoid_afk_dev] do
      assert {output, 0} = Map.fetch!(results, name)
      assert output =~ ~S|MONOID_LINK_ORIGINS=[]|
      assert output =~ ~S|"issuer":null|
      assert output =~ ~S|"client_ids":null|
    end
  end

  test "monoid.link origins and AFK ID auth honor explicit env and JSON overrides", %{
    results: results
  } do
    for name <- [:monoid_afk_json_disable, :monoid_afk_env_disable] do
      assert {output, 0} = Map.fetch!(results, name)
      assert output =~ ~S|MONOID_LINK_ORIGINS=[]|
      assert output =~ ~S|"issuer":null|
      assert output =~ ~S|"client_ids":null|
    end

    assert {env_output, 0} = results.monoid_afk_env_override
    assert env_output =~ ~S|MONOID_LINK_ORIGINS=["https://custom.link"]|
    assert env_output =~ ~S|"issuer":"https://custom-auth.example"|
    assert env_output =~ ~S|"client_ids":["client-a","client-b"]|

    assert {json_output, 0} = results.monoid_afk_json_override
    assert json_output =~ ~S|MONOID_LINK_ORIGINS=["https://json.link"]|
    assert json_output =~ ~S|"issuer":"https://json-auth.example"|
    assert json_output =~ ~S|"client_ids":["json-client"]|

    {invalid_output, invalid_status} = results.monoid_afk_invalid_issuer
    refute invalid_status == 0
    assert invalid_output =~ "comma.afk_id_auth.issuer must be a string"
  end

  defp cases(dir) do
    base = write_runtime_config!(dir)

    staging_avatar =
      write_runtime_config!(dir, %{comma: %{profile_avatar: %{bucket: "example-avatars-staging"}}})

    missing_database = Path.join(dir, "missing-database.json")

    File.write!(
      missing_database,
      Jason.encode!(%{billing: %{database: %{url: "ecto://unused:unused@localhost/unused"}}})
    )

    telegram = fn overrides, environment ->
      {base,
       comma_environment: environment,
       expression: @telegram_expression,
       extra_env:
         Enum.map(@telegram_env, fn {key, value} -> {key, Map.get(overrides, key, value)} end)}
    end

    idp = fn environment, issuer ->
      {base,
       comma_environment: environment,
       extra_env: [{"COMMA_OAUTH_IDP_ENABLED", "true"}, {"COMMA_OAUTH_IDP_ISSUER", issuer}]}
    end

    idp_additional = fn config_path, issuers ->
      {config_path,
       comma_environment: "production",
       expression: @idp_issuers_expression,
       extra_env: [
         {"COMMA_OAUTH_IDP_ENABLED", "true"},
         {"COMMA_OAUTH_IDP_ISSUER", "https://idp.example.com"},
         {"COMMA_OAUTH_IDP_ADDITIONAL_ISSUERS", issuers}
       ]}
    end

    monoid_afk = fn config_path, environment, extra_env, expression ->
      default_env = [
        {"COMMA_MONOID_LINK_ORIGINS", nil},
        {"COMMA_AFK_ID_ISSUER", nil},
        {"COMMA_AFK_ID_CLIENT_IDS", nil}
      ]

      {config_path,
       comma_environment: environment,
       expression: expression,
       extra_env: Enum.uniq_by(extra_env ++ default_env, &elem(&1, 0))}
    end

    fixed = %{
      missing_database: {missing_database, comma_environment: nil},
      production_origins:
        {base, comma_environment: "production", expression: @origins_expression},
      staging_origins: {base, comma_environment: "staging", expression: @origins_expression},
      production_avatar:
        {write_runtime_config!(dir, %{comma: %{profile_avatar: %{bucket: "json-bucket"}}}),
         comma_environment: "production",
         expression: @avatar_expression,
         extra_env: [{"COMMA_PROFILE_AVATAR_BUCKET", "example-avatars-production"}]},
      production_staging_avatar: {staging_avatar, comma_environment: "production"},
      missing_avatar:
        {write_runtime_config!(dir, %{comma: %{profile_avatar: %{bucket: ""}}}),
         comma_environment: "staging"},
      unknown_environment: {base, comma_environment: "prod-eu"},
      invalid_allowed_origin:
        {write_runtime_config!(dir, %{
           comma: %{web: %{allowed_origins: ["https://app.comma.surf/path"]}}
         }), comma_environment: "production"},
      insecure_production_cookie:
        {base, comma_environment: "production", session_cookie_secure: "false"},
      broader_allowlist:
        {write_runtime_config!(dir, %{
           comma: %{
             web: %{
               allowed_origins: [
                 "https://app.comma.surf",
                 "https://preview.comma.surf",
                 "https://admin.comma.surf"
               ],
               web_cookie_origin: "https://preview.comma.surf"
             }
           }
         }), comma_environment: "production", expression: @origins_expression},
      production_email: {base, comma_environment: "production", expression: @email_expression},
      default_abuse: {base, comma_environment: "production", expression: @abuse_expression},
      production_abuse:
        {write_runtime_config!(dir, %{
           comma: %{
             auth: %{
               abuse: %{
                 enabled: true,
                 turnstile: %{site_key: "json-site", secret: "json-turnstile-secret"},
                 apple: %{app_id: "TEAMID.surf.comma.ios", environment: "production"},
                 play: %{
                   decoder_service_account: "decoder@example-project.iam.gserviceaccount.com",
                   project_number: "123",
                   certificate_digests: ["release-digest"]
                 }
               }
             }
           }
         }), comma_environment: "production", expression: @abuse_expression},
      missing_json_redis:
        {write_runtime_config!(dir, %{comma: %{auth: %{redis_url: nil}}}),
         comma_environment: "production",
         extra_env: [{"COMMA_REDIS_URL", "redis://127.0.0.1:6379/0"}]},
      trimmed_auth:
        {write_runtime_config!(dir, %{
           comma: %{
             auth: %{
               secret: " \t#{String.duplicate("s", 32)}\n",
               rate_limit_secret: "\n#{String.duplicate("r", 32)} "
             }
           }
         }), comma_environment: "production", expression: @trim_expression},
      idp_http_production: idp.("production", "http://idp.example.com"),
      idp_userinfo: idp.("production", "https://alice:secret@idp.example.com"),
      idp_https_production: idp.("production", "https://idp.example.com"),
      idp_http_dev: idp.("dev", "http://127.0.0.1:4200"),
      idp_additional_env:
        idp_additional.(
          base,
          " https://auth.afk.test , https://auth.example.test,https://auth.afk.test "
        ),
      idp_additional_json:
        idp_additional.(
          write_runtime_config!(dir, %{
            comma: %{web: %{oauth_idp: %{additional_issuers: ["https://auth.afk.test"]}}}
          }),
          nil
        ),
      idp_additional_path: idp_additional.(base, "https://auth.afk.test/"),
      idp_additional_primary: idp_additional.(base, "https://idp.example.com"),
      idp_additional_http: idp_additional.(base, "http://auth.afk.test"),
      idp_additional_default_port: idp_additional.(base, "https://auth.afk.test:443"),
      idp_additional_port: idp_additional.(base, "https://auth.afk.test:8443"),
      telegram_production: telegram.(%{}, "production"),
      telegram_http_origin:
        telegram.(%{"COMMA_TELEGRAM_PUBLIC_BASE_URL" => "http://api.comma.test"}, "production"),
      telegram_remote_override:
        telegram.(
          %{"COMMA_TELEGRAM_API_BASE_URL" => "https://telegram-proxy.example.test"},
          "production"
        ),
      production_smtp:
        {write_runtime_config!(dir, %{
           email: %{postmark_server_token: nil},
           comma: %{
             email: %{
               provider: "smtp",
               smtp: %{host: "smtp.example.com", port: 587, tls: "always"}
             }
           }
         }),
         comma_environment: "production",
         expression:
           @read_config <>
             ~S|; auth = get_in(config, [:comma_core, :auth]); IO.inspect({auth[:email_delivery], auth[:expose_codes], get_in(config, [:comma_core, :mail])[:tls]})|},
      # `case_env/2` runs a `comma_product`-only node.
      handoff_default: {base, comma_environment: "production", expression: @handoff_expression},
      handoff_enabled:
        {write_runtime_config!(dir, %{
           comma: %{
             cft_to_personal_handoff_enabled: true,
             cft_to_personal_colleague_handoff_enabled: true
           }
         }), comma_environment: "production", expression: @handoff_expression},
      team_workspaces_default:
        {base, comma_environment: "production", expression: @team_workspaces_expression},
      team_workspaces_enabled:
        {write_runtime_config!(dir, %{
           comma: %{team_workspaces_enabled: true, team_workspaces_org_ids: ["org-internal", ""]}
         }), comma_environment: "production", expression: @team_workspaces_expression},
      selfhost_http:
        {base,
         comma_environment: "selfhost",
         session_cookie_secure: "false",
         extra_env: [{"COMMA_PUBLIC_URL", "http://public.example.com"}]},
      monoid_afk_production: monoid_afk.(base, "production", [], @monoid_link_afk_id_expression),
      monoid_afk_prod: monoid_afk.(base, "prod", [], @monoid_link_afk_id_expression),
      monoid_afk_staging: monoid_afk.(base, "staging", [], @monoid_link_afk_id_expression),
      monoid_afk_selfhost:
        monoid_afk.(base, "selfhost", [], @nonprod_monoid_link_afk_id_expression),
      monoid_afk_test: monoid_afk.(base, "test", [], @nonprod_monoid_link_afk_id_expression),
      monoid_afk_dev: monoid_afk.(base, "dev", [], @nonprod_monoid_link_afk_id_expression),
      monoid_afk_json_disable:
        monoid_afk.(
          write_runtime_config!(dir, %{
            comma: %{
              web: %{monoid_link_origins: []},
              afk_id_auth: %{issuer: "", client_ids: []}
            }
          }),
          "production",
          [
            {"COMMA_MONOID_LINK_ORIGINS", "https://env.link"},
            {"COMMA_AFK_ID_ISSUER", "https://env-auth.example"},
            {"COMMA_AFK_ID_CLIENT_IDS", "env-client"}
          ],
          @monoid_link_afk_id_expression
        ),
      monoid_afk_env_disable:
        monoid_afk.(
          base,
          "production",
          [
            {"COMMA_MONOID_LINK_ORIGINS", ""},
            {"COMMA_AFK_ID_ISSUER", ""},
            {"COMMA_AFK_ID_CLIENT_IDS", ""}
          ],
          @monoid_link_afk_id_expression
        ),
      monoid_afk_env_override:
        monoid_afk.(
          base,
          "production",
          [
            {"COMMA_MONOID_LINK_ORIGINS", " https://custom.link , https://custom.link "},
            {"COMMA_AFK_ID_ISSUER", " https://custom-auth.example/ "},
            {"COMMA_AFK_ID_CLIENT_IDS", " client-a , client-b "}
          ],
          @monoid_link_afk_id_expression
        ),
      monoid_afk_json_override:
        monoid_afk.(
          write_runtime_config!(dir, %{
            comma: %{
              web: %{monoid_link_origins: [" https://json.link "]},
              afk_id_auth: %{
                issuer: " https://json-auth.example/ ",
                client_ids: [" json-client "]
              }
            }
          }),
          "production",
          [
            {"COMMA_MONOID_LINK_ORIGINS", "https://env.link"},
            {"COMMA_AFK_ID_ISSUER", "https://env-auth.example"},
            {"COMMA_AFK_ID_CLIENT_IDS", "env-client"}
          ],
          @monoid_link_afk_id_expression
        ),
      monoid_afk_invalid_issuer:
        monoid_afk.(
          write_runtime_config!(dir, %{
            comma: %{afk_id_auth: %{issuer: 123}}
          }),
          "production",
          [],
          @monoid_link_afk_id_expression
        )
    }

    [
      {:invalid_cookie_origin, @invalid_cookie_origins},
      {:missing_email_auth, @missing_email_auth},
      {:weak_auth, @weak_auth}
    ]
    |> Enum.flat_map(fn {name, overrides} ->
      overrides
      |> Enum.with_index()
      |> Enum.map(fn {{override, _expected}, index} ->
        {{name, index}, {write_runtime_config!(dir, override), comma_environment: "production"}}
      end)
    end)
    |> Map.new()
    |> Map.merge(fixed)
  end

  defp write_runtime_config!(dir, extra \\ %{}) do
    path = Path.join(dir, "config-#{SystemsRuntime.Proc.unique_integer([:positive])}.json")

    base = %{
      billing: %{database: %{url: "ecto://unused:unused@localhost/unused"}},
      email: %{postmark_server_token: "runtime-postmark-token"},
      comma: %{
        database: %{url: "ecto://unused:unused@localhost/unused"},
        auth: %{
          secret: "runtime-otp-secret-0000000000000000",
          rate_limit_secret: "runtime-rate-limit-secret-0000000000",
          redis_url: "redis://127.0.0.1:6379/0"
        },
        email: %{from: "login@comma.test"},
        profile_avatar: %{bucket: "example-avatars-test"}
      }
    }

    File.write!(path, Jason.encode!(deep_merge(base, extra)))
    path
  end

  defp case_env(config_path, opts) do
    env =
      Keyword.get(opts, :extra_env, []) ++
        [
          {"COMMA_SUBSYSTEMS", "comma_product"},
          {"COMMA_ENVIRONMENT", Keyword.fetch!(opts, :comma_environment)},
          {"COMMA_SESSION_COOKIE_SECURE", Keyword.get(opts, :session_cookie_secure)},
          {"SALIX_CONFIG_PATH", config_path}
        ]

    Enum.uniq_by(env, &elem(&1, 0))
  end

  # Evaluates every case in one child VM. Each case sets its environment
  # (nil unsets a variable), evaluates its expression with captured output and
  # restores the environment; a raise is reported as status 1 with its message.
  defp read_runtime_configs(dir, cases) do
    names = Map.keys(cases)

    payload =
      Enum.map(names, fn name ->
        {config_path, opts} = Map.fetch!(cases, name)
        {case_env(config_path, opts), Keyword.get(opts, :expression, @read_config)}
      end)

    input = Path.join(dir, "cases.bin")
    output = Path.join(dir, "results.bin")
    File.write!(input, :erlang.term_to_binary(payload))

    script = """
    set_env = fn env ->
      Enum.each(env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end

    results =
      #{inspect(input)}
      |> File.read!()
      |> :erlang.binary_to_term()
      |> Enum.map(fn {env, expression} ->
        previous = Enum.map(env, fn {key, _value} -> {key, System.get_env(key)} end)
        set_env.(env)
        {:ok, device} = StringIO.open("")
        leader = Process.group_leader()
        Process.group_leader(self(), device)

        status =
          try do
            Code.eval_string(expression)
            0
          rescue
            error ->
              IO.puts(Exception.format(:error, error, __STACKTRACE__))
              1
          catch
            kind, reason ->
              IO.puts(Exception.format(kind, reason, __STACKTRACE__))
              1
          end

        Process.group_leader(self(), leader)
        {:ok, {_input, captured}} = StringIO.close(device)
        set_env.(previous)
        {captured, status}
      end)

    File.write!(#{inspect(output)}, :erlang.term_to_binary(results))
    """

    paths =
      :code.get_path()
      |> Enum.map(&(&1 |> List.to_string() |> Path.expand()))
      |> Enum.uniq()
      |> Enum.reverse()
      |> Enum.flat_map(&["-pa", &1])

    {log, status} =
      System.cmd(
        System.find_executable("elixir"),
        ["--erl", "+S 2:2"] ++ paths ++ ["-e", script],
        cd: Path.expand("../../../../..", __DIR__),
        # Boot with an ordinary production case; each case then applies its own.
        env:
          [{"MIX_ENV", "test"}, {"REDIS_URL", "redis://127.0.0.1:6379/0"}] ++
            Enum.reject(
              apply(&case_env/2, Tuple.to_list(Map.fetch!(cases, :production_origins))),
              &is_nil(elem(&1, 1))
            ),
        stderr_to_stdout: true
      )

    assert status == 0, log

    results = output |> File.read!() |> :erlang.binary_to_term()
    names |> Enum.zip(results) |> Map.new()
  end

  defp deep_merge(left, right) do
    Map.merge(left, right, fn _key, left_value, right_value ->
      if is_map(left_value) and is_map(right_value),
        do: deep_merge(left_value, right_value),
        else: right_value
    end)
  end
end
