defmodule SalixStore.ConfigJsonTest do
  @moduledoc """
  The willow-style config.json loader: path resolution, parse, the
  config-only app-env mapping, coercions, forward compatibility.
  """
  use SystemsClock.Case, async: false

  alias SalixStore.ConfigJson

  @json %{
    "storage" => %{
      "endpoint" => "http://minio:9000",
      "bucket" => "from-file",
      "conditional_delete" => "emulate",
      "atomic_operations" => "gcp"
    },
    "web" => %{
      "port" => 4321,
      "api_token" => "file-token",
      "api_base_url" => "https://api.example.test"
    },
    "transfer" => %{
      "port" => 4400,
      "advertise_host" => "transfer.example.test",
      "advertise_port" => 14400
    },
    "meetings" => %{
      "runtime_url" => "http://meeting-runtime:8080",
      "agent_template" => "meeting-agent-template",
      "summary_template" => "meeting-summary-template",
      "asr_template" => "meeting-asr-template",
      "feishu_action_activation_enabled" => true,
      "lark_action_activation_enabled" => true,
      "calendar_autojoin" => %{
        "scan_interval_ms" => 120_000,
        "join_interval_ms" => 60_000,
        "max_groups_per_pass" => 25,
        "max_events_per_group" => 50,
        "max_concurrency" => 5,
        "task_timeout_ms" => 30_000
      }
    },
    "cloud_vm_archives" => %{
      "r2" => %{
        "endpoint" => "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com",
        "bucket" => "salix-vm-archives-staging",
        "access_key_id" => "test-r2-access",
        "secret_access_key" => "test-r2-secret",
        "zstd_enabled" => false
      }
    },
    "vm" => %{
      "default_provider" => "cloudflare",
      "providers" => %{
        "cloudflare" => %{
          "enabled" => true,
          "gateway_base_url" => "https://salix-vm-gateway-staging.example.workers.dev",
          "gateway_secret" => "gateway-secret"
        }
      }
    },
    "bridge_for_teams" => %{
      "database" => %{"url" => "ecto://u:p@127.0.0.1:5432/bridge_for_teams"},
      "bft_cli" => %{
        "artifact_base_url" => "https://release.example.test/bft-cli",
        "release_id" => "latest"
      },
      "web" => %{"public_base_url" => "https://teams.example.test"},
      "dashboard" => %{
        "secret_key_base" => "bridge-secret",
        "server" => true,
        "impersonator_org_slug" => "support-admins"
      }
    },
    "search" => %{"exa_api_key" => "file-exa"},
    "email" => %{
      "postmark_server_token" => "file-postmark-token",
      "teams_postmark_server_token" => "file-teams-token",
      "teams_from_email" => "teams@file.test",
      "teams_reply_to_email" => "support@file.test"
    },
    "future_section" => %{"unknown" => true}
  }

  describe "comma.apns" do
    test "only absent structured configuration admits explicit local legacy mapping" do
      legacy = [
        team_id: "LEGACYTEAM",
        key_id: "LEGACYKEY",
        private_key: "test-only-pem",
        bundle_id: "surf.comma.ios"
      ]

      assert ConfigJson.apns_config(%{}) == nil
      config = ConfigJson.apns_config(%{}, legacy)
      assert config[:profiles]["sandbox"][:legacy_bundle_id] == "surf.comma.ios"
      assert config[:profiles]["production"][:allowed_bundle_ids] == ["surf.comma.ios"]
      assert ConfigJson.apns_config(%{"comma" => %{"apns" => %{}}}, legacy) == [profiles: %{}]

      assert_raise ArgumentError, fn ->
        ConfigJson.apns_config(%{"comma" => %{"apns" => nil}}, legacy)
      end

      sandbox = %{
        "team_id" => "TEAM",
        "key_id" => "KEY",
        "private_key" => "test-only-pem",
        "allowed_bundle_ids" => ["surf.comma.ios.dev"]
      }

      config = ConfigJson.apns_config(%{"comma" => %{"apns" => %{"sandbox" => sandbox}}}, legacy)
      assert config[:profiles]["production"] == nil
      assert config[:profiles]["sandbox"][:legacy_bundle_id] == nil
    end

    test "malformed signing profiles fail without disclosing their secret values" do
      secret = "test-secret-must-not-appear-in-error"

      profile = %{
        "team_id" => "TEAM",
        "key_id" => "KEY",
        "private_key" => secret,
        "allowed_bundle_ids" => ["surf.comma.ios"]
      }

      for invalid <- [
            Map.delete(profile, "key_id"),
            Map.put(profile, "allowed_bundle_ids", ["other.apple.app"]),
            Map.put(profile, "allowed_bundle_ids", []),
            Map.put(profile, "legacy_bundle_id", "surf.comma.ios.dev"),
            Map.put(profile, "privateKey", secret),
            true
          ] do
        error =
          assert_raise ArgumentError, fn ->
            ConfigJson.apns_config(%{"comma" => %{"apns" => %{"production" => invalid}}})
          end

        refute Exception.message(error) =~ secret
      end
    end
  end

  describe "comma.synchronicity" do
    for {name, base_url, normalized} <- [
          {"maps a complete integration config and normalizes the origin",
           "https://sync.example.test/", "https://sync.example.test"},
          {"allows HTTP only for loopback development origins", "http://127.0.0.1:4400/",
           "http://127.0.0.1:4400"},
          {"allows HTTP for localhost development origins", "http://localhost:4400/",
           "http://localhost:4400"},
          {"allows HTTP for IPv6 loopback development origins", "http://[::1]:4400/",
           "http://[::1]:4400"}
        ] do
      test name do
        secret = String.duplicate("s", 32)

        assert ConfigJson.synchronicity_env(%{
                 "comma" => %{
                   "synchronicity" => %{
                     "base_url" => unquote(base_url),
                     "provisioning_secret" => secret
                   }
                 }
               }) == [
                 {:comma_core, :synchronicity,
                  [base_url: unquote(normalized), provisioning_secret: secret]}
               ]
      end
    end

    test "does not echo an invalid provisioning secret in the boot error" do
      secret = "sensitive-but-too-short"

      error =
        assert_raise ArgumentError, fn ->
          ConfigJson.synchronicity_env(%{
            "comma" => %{
              "synchronicity" => %{
                "base_url" => "https://sync.example.test",
                "provisioning_secret" => secret
              }
            }
          })
        end

      refute Exception.message(error) =~ secret
      assert Exception.message(error) =~ "#{byte_size(secret)} bytes"
    end
  end

  test "file values land on the right app/key with coercions" do
    env = ConfigJson.app_env(@json)

    assert {:salix_store, :s3_endpoint, "http://minio:9000"} in env
    assert {:salix_store, :s3_bucket, "from-file"} in env
    assert {:salix_store, :s3_conditional_delete, :emulate} in env
    assert {:salix_store, :s3_atomic_operations, :gcp} in env
    assert {:salix_web, :port, 4321} in env
    assert {:salix_web, :api_token, "file-token"} in env
    # web.api_base_url → :public_base_url; config.json only (no SALIX_PUBLIC_BASE_URL).
    assert {:salix_web, :public_base_url, "https://api.example.test"} in env
    assert {:salix_env, :transfer_port, 4400} in env
    assert {:salix_env, :advertise_host, "transfer.example.test"} in env
    assert {:salix_env, :advertise_port, 14400} in env
    assert {:salix_meet, :runtime_base_url, "http://meeting-runtime:8080"} in env
    assert {:salix_meet, :agent_template, "meeting-agent-template"} in env
    assert {:salix_web, :meeting_summary_template, "meeting-summary-template"} in env
    assert {:salix_web, :meeting_asr_template, "meeting-asr-template"} in env

    assert {:salix_meet, :meeting_feishu_activation_enabled, true} in env
    assert {:salix_meet, :meeting_lark_activation_enabled, true} in env

    assert {:salix_meet, :calendar_autojoin,
            [
              scan_interval_ms: 120_000,
              join_interval_ms: 60_000,
              max_groups_per_pass: 25,
              max_events_per_group: 50,
              max_concurrency: 5,
              task_timeout_ms: 30_000
            ]} in env

    # The meeting_join RPC bound is derived from the same task budget so the
    # RPC always returns strictly before the per-group task is killed.
    assert {:salix_env, :protocol_timeouts, %{"meeting_join" => 20_000}} in env

    assert {:salix_agent, :exa_api_key, "file-exa"} in env
    assert {:salix_store, :postmark_server_token, "file-postmark-token"} in env
    assert {:bridge_for_teams_core, :teams_postmark_server_token, "file-teams-token"} in env
    assert {:bridge_for_teams_core, :teams_from_email, "teams@file.test"} in env
    assert {:bridge_for_teams_core, :teams_reply_to_email, "support@file.test"} in env

    assert {:salix_web, :cloud_vm_archive_r2,
            %{
              "endpoint" => "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com",
              "bucket" => "salix-vm-archives-staging",
              "access_key_id" => "test-r2-access",
              "secret_access_key" => "test-r2-secret",
              "zstd_enabled" => false
            }} in env

    expected_vm = %{
      "default_provider" => "cloudflare",
      "providers" => %{
        "cloudflare" => %{
          "enabled" => true,
          "gateway_base_url" => "https://salix-vm-gateway-staging.example.workers.dev",
          "gateway_secret" => "gateway-secret"
        }
      }
    }

    assert {:comma_core, :salix_vm, expected_vm} in env
    assert {:salix_web, :platform_vm, expected_vm} in env
    refute {:bridge_for_teams_core, :salix_vm, expected_vm} in env
    # LLM provider config is per agent template only — no cluster-wide section.
    refute Enum.any?(env, fn {app, _k, _v} -> app == :salix_llm end)

    assert ConfigJson.string(@json, ~w(bridge_for_teams dashboard impersonator_org_slug)) ==
             "support-admins"

    assert ConfigJson.string(@json, ~w(bridge_for_teams bft_cli artifact_base_url)) ==
             "https://release.example.test/bft-cli"

    assert ConfigJson.string(@json, ~w(bridge_for_teams bft_cli release_id)) == "latest"

    refute ConfigJson.string(@json, ~w(salix_dashboard impersonator_org_slug))
  end

  test "environment variables are not fallback configuration" do
    previous_bucket = System.get_env("SALIX_S3_BUCKET")
    previous_atomic = System.get_env("SALIX_S3_ATOMIC_OPERATIONS")
    previous_port = System.get_env("SALIX_HTTP_PORT")
    previous_runtime = System.get_env("SALIX_MEETING_RUNTIME_URL")

    System.put_env("SALIX_S3_BUCKET", "from-env")
    System.put_env("SALIX_S3_ATOMIC_OPERATIONS", "s3")
    System.put_env("SALIX_HTTP_PORT", "9999")
    System.put_env("SALIX_MEETING_RUNTIME_URL", "http://runtime-env:9000")

    on_exit(fn ->
      restore_env("SALIX_S3_BUCKET", previous_bucket)
      restore_env("SALIX_S3_ATOMIC_OPERATIONS", previous_atomic)
      restore_env("SALIX_HTTP_PORT", previous_port)
      restore_env("SALIX_MEETING_RUNTIME_URL", previous_runtime)
    end)

    env = ConfigJson.app_env(@json)

    assert {:salix_store, :s3_bucket, "from-file"} in env
    assert {:salix_store, :s3_atomic_operations, :gcp} in env
    assert {:salix_web, :port, 4321} in env
    assert {:salix_meet, :runtime_base_url, "http://meeting-runtime:8080"} in env
    assert {:salix_store, :s3_endpoint, "http://minio:9000"} in env
  end

  test "the native Meet master-token-factory is configured from the meetings section" do
    base_url = "https://master-token-factory.example.workers.dev"

    json = %{
      "meetings" => %{
        "runtime_source" => "native_runtime",
        "master_token_factory" => %{
          "base_url" => base_url,
          "secret" => "mtf-secret",
          "profile" => "Default"
        }
      }
    }

    env = ConfigJson.app_env(json)

    assert {:salix_meet_native, :master_token_factory, [base_url: base_url, secret: "mtf-secret"]} in env

    assert {:salix_meet_native, :google_profile, "Default"} in env
    assert {:salix_meet, :http_runtime_source, "native_runtime"} in env
    refute Enum.any?(ConfigJson.app_env(%{}), fn {_a, k, _v} -> k == :master_token_factory end)
  end

  test "the native Meet live ASR provider and its settings come from the meetings section" do
    json = %{
      "meetings" => %{
        "live_asr" => %{"provider" => "Elixir.LiveAsr", "config" => %{"key" => "value"}}
      }
    }

    assert {:salix_meet_native, :live_asr,
            [provider: "Elixir.LiveAsr", config: %{"key" => "value"}]} in ConfigJson.app_env(json)

    refute Enum.any?(ConfigJson.app_env(%{}), fn {_a, k, _v} -> k == :live_asr end)
  end

  test "the anonymous guest token-factory maps the guest_factory section to :token_factory" do
    json = %{
      "meetings" => %{
        "guest_factory" => %{
          "url" => "https://token-factory.example.workers.dev/v1/handoff",
          "secret" => "guest-secret"
        }
      }
    }

    env = ConfigJson.app_env(json)

    assert {:salix_meet_native, :token_factory,
            [url: "https://token-factory.example.workers.dev/v1/handoff", secret: "guest-secret"]} in env

    refute Enum.any?(ConfigJson.app_env(%{}), fn {_a, k, _v} -> k == :token_factory end)
  end

  test "the calendar worker runs wherever a meeting runtime is configured" do
    with_runtime = ConfigJson.app_env(%{"meetings" => %{"runtime_url" => "http://meet:8080"}})

    assert {:salix_meet, :calendar_autojoin,
            [
              scan_interval_ms: 120_000,
              join_interval_ms: 60_000,
              max_groups_per_pass: 25,
              max_events_per_group: 50,
              max_concurrency: 5,
              task_timeout_ms: 30_000
            ]} in with_runtime

    refute config_entry?(ConfigJson.app_env(%{"meetings" => %{}}), :calendar_autojoin)

    bad_bound = %{
      "meetings" => %{
        "runtime_url" => "http://meet:8080",
        "calendar_autojoin" => %{"max_concurrency" => 0}
      }
    }

    refute config_entry?(ConfigJson.app_env(bad_bound), :calendar_autojoin)
  end

  test "the example config parses and maps cleanly" do
    example = Path.expand("../../../config/config.example.json", __DIR__)
    {:ok, json} = ConfigJson.load(example)
    env = ConfigJson.app_env(json)

    assert {:salix_store, :s3_conditional_delete, :native} in env
    assert {:salix_store, :s3_atomic_operations, :s3} in env
    assert {:salix_store, :finch_pool, [count: 2, size: 64]} in env

    assert ConfigJson.salix_repo_opts(json) == [
             pool_size: 8,
             queue_target: 150,
             queue_interval: 2_000
           ]

    assert {:salix_cluster, :strategy, "kubernetes_dns"} in env
    assert {:salix_analytics, :clickhouse_url, "http://clickhouse:8123"} in env
    assert {:salix_meet, :runtime_base_url, "http://meeting-runtime:8080"} in env
    assert config_entry?(env, :calendar_autojoin)

    assert Map.has_key?(
             ConfigJson.get(json, ~w(bridge_for_teams dashboard)),
             "impersonator_org_slug"
           )

    assert ConfigJson.get(json, ~w(bridge_for_teams bft_cli artifact_base_url)) ==
             "https://release.example.com/bft-cli"

    refute Map.has_key?(ConfigJson.get(json, ~w(salix_dashboard)), "impersonator_org_slug")
  end

  # Absent means "not configured here"; an explicit {} means "nothing is
  # selectable". They must not collapse into the same no-op, or ops could never
  # revoke the last remaining judge model — the old allowlist would survive.
  test "an explicit empty judge_providers replaces the allowlist (revocation)" do
    env = ConfigJson.app_env(%{"trajectory_eval" => %{"judge_providers" => %{}}})

    assert {:salix_agent, :trajectory_eval_judge_providers, %{}} in env
  end

  test "station_task_watch maps the thresholds it names" do
    env =
      ConfigJson.app_env(%{
        "station_task_watch" => %{
          "given_no_reply_ms" => 60_000,
          "idle_no_reply_ms" => 30_000
        }
      })

    assert {:salix_im, :station_task_watch,
            [
              given_no_reply_ms: 60_000,
              idle_no_reply_ms: 30_000
            ]} in env

    # Absent: nothing is set, and the watch keeps its defaults.
    refute Enum.any?(ConfigJson.app_env(%{}), fn {app, key, _value} ->
             app == :salix_im and key == :station_task_watch
           end)
  end

  test "team_memory_view preserves default when absent, validates allowed fields, and fails closed on invalid input" do
    assert ConfigJson.team_memory_view_env(%{}) == []
    assert ConfigJson.team_memory_view_env(%{"team_memory_view" => nil}) == []
    assert ConfigJson.team_memory_view_env(%{"team_memory_view" => %{}}) == []

    assert ConfigJson.team_memory_view_env(%{"team_memory_view" => %{"max_bytes" => 0}}) == [
             {:salix_im, :team_memory_view, [max_bytes: 0]}
           ]

    refute Enum.any?(ConfigJson.app_env(%{}), fn {app, key, _value} ->
             app == :salix_im and key == :team_memory_view
           end)

    env =
      ConfigJson.app_env(%{
        "team_memory_view" => %{
          "max_bytes" => 4_096,
          "organization" => "topic_index",
          "max_entries" => 25
        }
      })

    assert {:salix_im, :team_memory_view, kw} =
             Enum.find(env, fn {app, key, _} -> app == :salix_im and key == :team_memory_view end)

    assert Keyword.get(kw, :max_bytes) == 4_096
    assert Keyword.get(kw, :organization) == :topic_index
    assert Keyword.get(kw, :max_entries) == 25

    for invalid <- [
          %{"team_memory_view" => "enabled"},
          %{"team_memory_view" => %{"max_bytes" => -1}},
          %{"team_memory_view" => %{"max_bytes" => 24_577}},
          %{"team_memory_view" => %{"max_bytes" => "4096"}},
          %{"team_memory_view" => %{"organization" => "invalid"}},
          %{"team_memory_view" => %{"max_entries" => 0}},
          %{"team_memory_view" => %{"max_entries" => 100}},
          %{"team_memory_view" => %{"max_bytes" => 4_096, "kinds" => ["decision"]}},
          %{"team_memory_view" => %{"max_bytes" => 4_096, "unknown" => true}}
        ] do
      assert ConfigJson.team_memory_view_env(invalid) == [
               {:salix_im, :team_memory_view, [max_bytes: 0]}
             ]
    end
  end

  describe "salix_repo_opts and storage.finch" do
    test "salix_repo_opts applies defaults, overrides, release-job settings, and fails closed on invalid values" do
      assert ConfigJson.salix_repo_opts(%{}) == [
               pool_size: 8,
               queue_target: 150,
               queue_interval: 2_000
             ]

      assert ConfigJson.salix_repo_opts(%{}, true) == [pool_size: 3, timeout: 120_000]

      assert ConfigJson.salix_repo_opts(%{
               "salix" => %{
                 "database" => %{
                   "pool_size" => 24,
                   "queue_target" => 250,
                   "queue_interval" => "3500"
                 }
               }
             }) == [pool_size: 24, queue_target: 250, queue_interval: 3_500]

      for bad <- [
            %{"salix" => %{"database" => %{"pool_size" => 0}}},
            %{"salix" => %{"database" => %{"pool_size" => 300}}},
            %{"salix" => %{"database" => %{"queue_target" => -1}}},
            %{"salix" => %{"database" => %{"queue_target" => "fast"}}},
            %{"salix" => %{"database" => %{"queue_interval" => 0}}},
            %{"salix" => %{"database" => %{"queue_interval" => 700_000}}}
          ] do
        assert_raise ArgumentError, fn -> ConfigJson.salix_repo_opts(bad) end
      end
    end

    test "storage.finch omits absent/empty sections, maps valid bounds, and fails closed on invalid input" do
      refute Enum.any?(ConfigJson.app_env(%{}), fn {_app, key, _val} -> key == :finch_pool end)

      refute Enum.any?(ConfigJson.app_env(%{"storage" => %{"finch" => %{}}}), fn {_app, key, _val} ->
               key == :finch_pool
             end)

      env = ConfigJson.app_env(%{"storage" => %{"finch" => %{"size" => 96, "count" => 4}}})
      assert {:salix_store, :finch_pool, [count: 4, size: 96]} in env

      for bad <- [
            %{"storage" => %{"finch" => nil}},
            %{"storage" => %{"finch" => "big"}},
            %{"storage" => %{"finch" => %{"size" => 0}}},
            %{"storage" => %{"finch" => %{"size" => 3_000}}},
            %{"storage" => %{"finch" => %{"count" => 0}}},
            %{"storage" => %{"finch" => %{"count" => 65}}},
            %{"storage" => %{"finch" => %{"size" => 64, "unknown" => 1}}}
          ] do
        assert_raise ArgumentError, fn -> ConfigJson.app_env(bad) end
      end
    end

    test "SalixStore.Application.finch_pool_opts defaults to [size: 64, count: 2] and applies overrides" do
      prev = SystemsRuntime.get_env(:salix_store, :finch_pool)

      on_exit(fn ->
        if is_nil(prev),
          do: SystemsRuntime.delete_env(:salix_store, :finch_pool),
          else: SystemsRuntime.put_env(:salix_store, :finch_pool, prev)
      end)

      SystemsRuntime.delete_env(:salix_store, :finch_pool)
      assert SalixStore.Application.finch_pool_opts() == [size: 64, count: 2]

      SystemsRuntime.put_env(:salix_store, :finch_pool, size: 100, count: 3)
      assert SalixStore.Application.finch_pool_opts() == [size: 100, count: 3]

      SystemsRuntime.put_env(:salix_store, :finch_pool, size: 0, count: :bad)
      assert SalixStore.Application.finch_pool_opts() == [size: 64, count: 2]
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  defp config_entry?(env, key) do
    Enum.any?(env, fn {app, env_key, _value} -> app == :salix_meet and env_key == key end)
  end
end
