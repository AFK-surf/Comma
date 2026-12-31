defmodule CommaProduct.Telemetry do
  @moduledoc "Comma Product-owned telemetry metrics and bounded emitters."
  import Telemetry.Metrics

  @buckets [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5]
  @outcomes ~w(ok error timeout unavailable conflict rejected rate_limited cancelled not_found other)
  @operation_providers %{
    telegram_webhook: "telegram",
    telegram_send_message: "telegram",
    telegram_oidc_restart: "telegram",
    # SSH input latency and unexpected failures identify blocked terminal interactions.
    ssh_command: "other",
    sse_connect: "other",
    sse_first_event: "other",
    redis_challenge: "redis",
    postmark_delivery: "postmark",
    smtp_delivery: "smtp",
    test_email_delivery: "other",
    email_delivery: "other",
    google_desktop_exchange: "google",
    # APNs latency and rejection distinguish provider unavailability from Task execution.
    apns_delivery: "apns",
    # Page latency/failures identify stalled Router unread and badge updates.
    router_notification_projection: "other",
    # Apple key-fetch latency/failures explain blocked Sign in with Apple requests.
    apple_jwks: "apple",
    deliver: "other",
    salix_boundary: "other",
    synchronicity_provision: "synchronicity",
    synchronicity_enroll: "synchronicity",
    synchronicity_agent_key: "synchronicity",
    profile_avatar_put_start: "gcs",
    profile_avatar_put_finish: "gcs",
    profile_avatar_put_cancel: "gcs",
    profile_avatar_get: "gcs",
    profile_avatar_delete: "gcs",
    # Enrollment rejections (token, signature, capacity) explain stations that never join.
    station_enroll: "other",
    # Presence admission outcomes show stations that cannot come online.
    station_connect: "other",
    # Member credential failures block clients from reaching any station.
    station_credential: "other",
    # Notice batches accepted from stations; APNs outcomes stay on apns_delivery.
    station_notify: "other",
    admin_command: "other",
    admin_package_sale: "other",
    admin_package_sale_claim: "other",
    admin_package_sale_stripe: "stripe",
    admin_package_sale_writeback: "other",
    admin_package_sale_audit: "other",
    admin_create_user: "other",
    admin_update_user: "other",
    admin_set_admin_access: "other",
    admin_create_support_session: "other",
    admin_bootstrap_workspace: "other",
    admin_create_redeem_code: "other",
    admin_disable_redeem_code: "other",
    admin_apply_redeem_code: "other",
    admin_issue_workspace_credits: "other",
    admin_create_oauth_client: "other",
    admin_rotate_oauth_client_secret: "other",
    admin_disable_oauth_client: "other",
    admin_enable_oauth_client: "other"
  }
  @admin_operations %{
    "update_package_purchasable" => :admin_package_sale,
    "create_user" => :admin_create_user,
    "update_user" => :admin_update_user,
    "set_admin_access" => :admin_set_admin_access,
    "create_support_session" => :admin_create_support_session,
    "bootstrap_workspace" => :admin_bootstrap_workspace,
    "create_redeem_code" => :admin_create_redeem_code,
    "disable_redeem_code" => :admin_disable_redeem_code,
    "apply_redeem_code" => :admin_apply_redeem_code,
    "issue_workspace_credits" => :admin_issue_workspace_credits,
    "create_oauth_client" => :admin_create_oauth_client,
    "rotate_oauth_client_secret" => :admin_rotate_oauth_client_secret,
    "disable_oauth_client" => :admin_disable_oauth_client,
    "enable_oauth_client" => :admin_enable_oauth_client
  }
  @operations @operation_providers |> Map.keys() |> Enum.map(&Atom.to_string/1)
  @providers @operation_providers |> Map.values() |> Enum.uniq() |> Kernel.++(["s3", "other"])
  @queues ~w(comma_external comma_drive comma_recommendations comma_recommendation_control comma_notifications other)
  @recommendation_triggers ~w(manual schedule agent_tool other)
  @recommendation_outcomes ~w(requested published superseded failed rate_limited other)
  @recommendation_variants ~w(generic member other)

  @client_session_variants ~w(pion electron other unknown)
  @client_session_platforms ~w(windows macos linux ios android watchos other)
  @client_session_kinds ~w(session activity other)

  @mesh_variants ~w(pion electron unknown other)
  @mesh_platforms ~w(macos windows linux ios android web unknown other)
  @station_mesh_kinds ~w(credential relay_ticket stations_me)
  @station_mesh_outcomes ~w(ok rate_limited unavailable error)
  # A ticket that does not redeem names no client.
  @client_relay_refusals ~w(invalid_ticket unavailable)
  @client_relay_socket_outcomes ~w(
    registered registration_refused closed_silent closed_renew closed_not_member closed_peer other
  )
  @client_relay_outcomes @client_relay_refusals ++ @client_relay_socket_outcomes
  @client_relay_drop_reasons ~w(rate_limit node_budget mailbox_full)

  # The clients that exist, for the series that start at zero; the labels allow
  # more combinations than are ever sent.
  @mesh_clients for(
                  variant <- ~w(pion electron),
                  platform <- ~w(macos windows linux),
                  do: %{variant: variant, platform: platform}
                ) ++
                  for(
                    platform <- ~w(ios android web),
                    do: %{variant: "other", platform: platform}
                  ) ++
                  [%{variant: "unknown", platform: "unknown"}]

  def metrics do
    operation_options = [
      event_name: [:comma_product, :operation, :stop],
      tags: [:operation, :provider, :outcome],
      tag_values: &operation_tags/1
    ]

    [
      # Use kind="activity" to compare Pion and Electron desktop activity.
      # Their GET /v1/comma/auth/session probes omit x-comma-client by default.
      counter("comma.product.client.sessions.total",
        event_name: [:comma_product, :client, :session],
        tags: [:variant, :platform, :kind],
        tag_values: &client_session_tags/1,
        reporter_options: [
          zero_series:
            for(
              variant <- ~w(pion electron),
              platform <- ~w(windows macos linux),
              kind <- ~w(session activity),
              do: %{variant: variant, platform: platform, kind: kind}
            )
        ]
      ),
      # HTTP acceptance/failure includes background profile imports.
      counter("comma.product.analytics.batch.total",
        event_name: [:comma_product, :analytics, :batch],
        tags: [:outcome],
        tag_values: fn metadata ->
          %{outcome: if(metadata[:outcome] == "ok", do: "ok", else: "error")}
        end
      ),
      # Detect export loss and saturation without attaching person or Workspace IDs.
      sum("comma.product.analytics.export.events",
        event_name: [:comma_product, :analytics, :export],
        measurement: :count,
        tags: [:outcome],
        tag_values: fn metadata ->
          %{outcome: if(metadata[:outcome] == "ok", do: "ok", else: "error")}
        end
      ),
      sum("comma.product.analytics.export.dropped",
        event_name: [:comma_product, :analytics, :export],
        measurement: :dropped
      ),
      last_value("comma.product.analytics.export.oldest.age.seconds",
        event_name: [:comma_product, :analytics, :export],
        measurement: :oldest_age_seconds
      ),
      last_value("comma.product.analytics.export.depth",
        event_name: [:comma_product, :analytics, :export],
        measurement: :depth
      ),
      counter("comma.product.operations.total", operation_options),
      distribution(
        "comma.product.operations.duration.seconds",
        operation_options ++
          [
            measurement: :duration,
            unit: {:native, :second},
            reporter_options: [buckets: @buckets]
          ]
      ),
      counter("comma.product.backlog.retries.total",
        event_name: [:comma_product, :backlog, :retry],
        tags: [:queue],
        tag_values: &queue_tags/1
      ),
      counter("comma.product.backlog.terminal.failures.total",
        event_name: [:comma_product, :backlog, :terminal_failure],
        tags: [:queue],
        tag_values: &queue_tags/1
      ),
      last_value("comma.product.backlog.depth",
        event_name: [:comma_product, :backlog, :sample],
        measurement: :depth,
        tags: [:queue],
        tag_values: &queue_tags/1
      ),
      last_value("comma.product.backlog.oldest.age.seconds",
        event_name: [:comma_product, :backlog, :sample],
        measurement: :oldest_age_seconds,
        tags: [:queue],
        tag_values: &queue_tags/1
      ),
      counter("comma.product.recommendation.runs.total",
        event_name: [:comma_product, :recommendation, :run],
        tags: [:trigger, :outcome],
        tag_values: &recommendation_tags/1
      ),
      # Do members read the Routines that publication produces, and which
      # collection variant do they read? One member read of a fresh Routine
      # adds one; repeated reads of a generation are not deduplicated.
      counter("comma.product.recommendation.exposures.total",
        event_name: [:comma_product, :recommendation, :exposure],
        tags: [:variant],
        tag_values: &recommendation_exposure_tags/1
      ),
      counter("comma.product.oauth_idp.requests.total",
        event_name: [:comma_product, :oauth_idp, :request],
        tags: [:endpoint, :outcome],
        tag_values: &oauth_idp_request_tags/1
      ),
      counter("comma.product.oauth_idp.rate_limit.decisions.total",
        event_name: [:comma_product, :oauth_idp, :rate_limit],
        tags: [:endpoint, :outcome],
        tag_values: &oauth_idp_rate_limit_tags/1
      ),
      counter("comma.product.oauth_idp.issuance.total",
        event_name: [:comma_product, :oauth_idp, :issuance]
      ),
      counter("comma.product.task_share.rate_limit.decisions.total",
        event_name: [:comma_product, :task_share, :rate_limit],
        tags: [:kind, :outcome],
        tag_values: &task_share_rate_limit_tags/1
      ),
      # Unbound IM guest preview funnel & anti-abuse metrics (low-cardinality closed enums,
      # never user/peer IDs, tokens, or message text).
      counter("comma.product.im_guest.entry.total",
        event_name: [:comma_product, :im_guest, :entry],
        tags: [:outcome],
        tag_values: &im_guest_entry_tags/1
      ),
      counter("comma.product.im_guest.admissions.total",
        event_name: [:comma_product, :im_guest, :admit],
        tags: [:provider, :lane, :outcome],
        tag_values: &im_guest_admit_tags/1,
        reporter_options: [
          zero_series: [
            %{provider: "telegram", lane: "organic", outcome: "error"},
            %{provider: "telegram", lane: "verified", outcome: "error"},
            %{provider: "imessage", lane: "imessage", outcome: "error"}
          ]
        ]
      ),
      counter("comma.product.im_guest.inbound.total",
        event_name: [:comma_product, :im_guest, :inbound],
        tags: [:provider, :outcome],
        tag_values: &im_guest_inbound_tags/1
      ),
      counter("comma.product.im_guest.claims.total",
        event_name: [:comma_product, :im_guest, :claim],
        tags: [:provider, :kind, :outcome],
        tag_values: &im_guest_claim_tags/1,
        reporter_options: [
          zero_series: [
            %{provider: "telegram", kind: "redeem", outcome: "error"},
            %{provider: "imessage", kind: "redeem", outcome: "error"}
          ]
        ]
      ),
      counter("comma.product.proactive_tr.outcomes.total",
        event_name: [:comma_product, :proactive_tr, :outcome],
        tags: [:lane, :outcome],
        tag_values: &proactive_tr_outcome_tags/1
      ),
      counter("comma.product.imessage_group_reply.outcomes.total",
        event_name: [:comma_product, :imessage_group_reply, :outcome],
        tags: [:outcome],
        tag_values: &imessage_group_reply_tags/1
      ),
      # Can clients get what they need to reach a station? A client whose share of
      # outcome!="ok" rises cannot open its mesh.
      counter("comma.product.station_mesh.requests.total",
        event_name: [:comma_product, :station_mesh, :request],
        tags: [:kind, :variant, :platform, :outcome],
        tag_values: &station_mesh_request_tags/1,
        reporter_options: [
          zero_series:
            for(
              client <- @mesh_clients,
              kind <- @station_mesh_kinds,
              outcome <- @station_mesh_outcomes,
              do: Map.merge(client, %{kind: kind, outcome: outcome})
            )
        ]
      ),
      # Do client relay sockets open, register and stay? A socket that opened counts
      # one end (`registration_refused` or `closed_*`; `other` when the server stops or
      # refuses a frame).
      counter("comma.product.client_relay.sessions.total",
        event_name: [:comma_product, :client_relay, :session],
        tags: [:variant, :platform, :outcome],
        tag_values: &client_relay_session_tags/1,
        reporter_options: [
          zero_series:
            for(
              client <- @mesh_clients,
              outcome <- @client_relay_socket_outcomes,
              do: Map.put(client, :outcome, outcome)
            ) ++
              for(
                outcome <- @client_relay_refusals,
                do: %{variant: "unknown", platform: "unknown", outcome: outcome}
              )
        ]
      ),
      # Which limit of Salix's relay loses packets? Emitted by `SalixWeb.StationRelay`,
      # which cannot tell a station's packets from a client's: both count here.
      counter("comma.product.client_relay.drops.total",
        event_name: [:comma_product, :client_relay, :drop],
        tags: [:reason],
        tag_values: &client_relay_drop_tags/1,
        reporter_options: [
          zero_series: for(reason <- @client_relay_drop_reasons, do: %{reason: reason})
        ]
      )
    ]
  end

  # Low-cardinality guards for the IdP and IM guest counters: endpoints, lanes,
  # and outcomes collapse to closed enums.
  @oauth_idp_endpoints ~w(discovery jwks authorize login token userinfo)
  @oauth_idp_request_outcomes ~w(ok rejected login_redirect rate_limited unavailable not_found error)
  @oauth_idp_rate_limit_outcomes ~w(allow deny unavailable)
  @im_guest_providers ~w(imessage telegram unknown)
  @im_guest_lanes ~w(imessage organic verified)
  @im_guest_entry_outcomes ~w(ok rate_limited captcha_rejected captcha_unavailable disabled telegram_unavailable error)
  @im_guest_admit_outcomes ~w(created reused already_converted disabled entry_required hourly_limit daily_limit budget_exceeded busy error)
  @im_guest_inbound_outcomes ~w(delivered rate_limited too_long credits_exhausted paused entry_required already_converted busy error)
  @im_guest_claim_kinds ~w(preview redeem displaced)
  @im_guest_claim_outcomes ~w(ok converted already_redeemed conflict provisioning busy invalid forbidden error)
  @proactive_tr_lanes ~w(t r_prd r_image r_demo other)
  @proactive_tr_outcomes ~w(delivered accepted dismissed discarded other)
  @imessage_group_reply_outcomes ~w(
    replied ignored_disabled ignored_not_addressed ignored_unbound ignored_guest
    ignored_unpaid ignored_busy billing_refused model_failed send_failed error
  )

  def emit_client_session(client_header, kind \\ :session) do
    caps = Comma.ClientCapabilities.from_headers(client_header, nil)

    SystemsRuntime.Telemetry.execute(
      [:comma_product, :client, :session],
      %{},
      client_session_tags(%{variant: client_variant(caps), platform: caps.platform, kind: kind})
    )
  catch
    _, _ -> :ok
  end

  defp client_variant(%{kind: "electron", version: version}) when is_binary(version) do
    down = String.downcase(version)

    if String.ends_with?(down, "-pion") or String.contains?(down, "-pion."),
      do: "pion",
      else: "electron"
  end

  defp client_variant(%{kind: "electron"}), do: "electron"
  defp client_variant(%{kind: nil}), do: "unknown"
  defp client_variant(_caps), do: "other"

  defp client_session_tags(metadata) do
    %{
      variant: finite(metadata[:variant], @client_session_variants),
      platform: finite(metadata[:platform], @client_session_platforms),
      kind: finite(metadata[:kind], @client_session_kinds)
    }
  end

  @doc """
  The client of a mesh request or relay socket as its two bounded labels, from its
  `x-comma-client` header. No header is `unknown`; one that names no known client or
  platform is `other`. A browser is `web` whatever system it runs on.
  """
  def mesh_client(header) when header in [nil, ""],
    do: %{variant: "unknown", platform: "unknown"}

  def mesh_client(header) do
    caps = Comma.ClientCapabilities.from_headers(header, nil)

    variant =
      case client_variant(caps) do
        "unknown" -> "other"
        variant -> variant
      end

    platform = if caps.kind == "web", do: "web", else: caps.platform
    %{variant: variant, platform: finite(platform, @mesh_platforms)}
  end

  def emit_station_mesh_request(kind, client, outcome) do
    SystemsRuntime.Telemetry.execute(
      [:comma_product, :station_mesh, :request],
      %{count: 1},
      station_mesh_request_tags(Map.merge(client, %{kind: kind, outcome: outcome}))
    )
  catch
    _, _ -> :ok
  end

  def emit_client_relay_session(client, outcome) do
    SystemsRuntime.Telemetry.execute(
      [:comma_product, :client_relay, :session],
      %{count: 1},
      client_relay_session_tags(Map.put(client, :outcome, outcome))
    )
  catch
    _, _ -> :ok
  end

  defp station_mesh_request_tags(metadata) do
    metadata
    |> mesh_client_tags()
    |> Map.merge(%{
      kind: finite(metadata[:kind], @station_mesh_kinds),
      outcome: finite(metadata[:outcome], @station_mesh_outcomes)
    })
  end

  defp client_relay_session_tags(metadata) do
    metadata
    |> mesh_client_tags()
    |> Map.put(:outcome, finite(metadata[:outcome], @client_relay_outcomes))
  end

  defp mesh_client_tags(metadata) do
    %{
      variant: finite(metadata[:variant] || "unknown", @mesh_variants),
      platform: finite(metadata[:platform] || "unknown", @mesh_platforms)
    }
  end

  defp client_relay_drop_tags(metadata),
    do: %{reason: finite(metadata[:reason], @client_relay_drop_reasons)}

  def emit_proactive_tr_outcome(lane, outcome) do
    SystemsRuntime.Telemetry.execute([:comma_product, :proactive_tr, :outcome], %{count: 1}, %{
      lane: lane,
      outcome: outcome
    })
  end

  def emit_imessage_group_reply(outcome) do
    SystemsRuntime.Telemetry.execute(
      [:comma_product, :imessage_group_reply, :outcome],
      %{count: 1},
      %{outcome: finite(outcome, @imessage_group_reply_outcomes)}
    )
  catch
    _, _ -> :ok
  end

  defp imessage_group_reply_tags(metadata) do
    %{outcome: finite(metadata[:outcome], @imessage_group_reply_outcomes)}
  end

  defp proactive_tr_outcome_tags(metadata) do
    %{
      lane: finite(metadata[:lane], @proactive_tr_lanes),
      outcome: finite(metadata[:outcome], @proactive_tr_outcomes)
    }
  end

  def emit_im_guest_entry(outcome) do
    SystemsRuntime.Telemetry.execute([:comma_product, :im_guest, :entry], %{count: 1}, %{
      outcome: outcome
    })
  end

  def emit_im_guest_admit(provider, lane, outcome) do
    SystemsRuntime.Telemetry.execute([:comma_product, :im_guest, :admit], %{count: 1}, %{
      provider: provider,
      lane: lane,
      outcome: outcome
    })
  end

  def emit_im_guest_inbound(provider, outcome) do
    SystemsRuntime.Telemetry.execute([:comma_product, :im_guest, :inbound], %{count: 1}, %{
      provider: provider,
      outcome: outcome
    })
  end

  def emit_im_guest_claim(provider, kind, outcome) do
    SystemsRuntime.Telemetry.execute([:comma_product, :im_guest, :claim], %{count: 1}, %{
      provider: provider,
      kind: kind,
      outcome: outcome
    })
  end

  defp im_guest_entry_tags(metadata) do
    %{outcome: finite(metadata[:outcome], @im_guest_entry_outcomes)}
  end

  defp im_guest_admit_tags(metadata) do
    %{
      provider: finite(metadata[:provider], @im_guest_providers),
      lane: finite(metadata[:lane], @im_guest_lanes),
      outcome: finite(metadata[:outcome], @im_guest_admit_outcomes)
    }
  end

  defp im_guest_inbound_tags(metadata) do
    %{
      provider: finite(metadata[:provider], @im_guest_providers),
      outcome: finite(metadata[:outcome], @im_guest_inbound_outcomes)
    }
  end

  defp im_guest_claim_tags(metadata) do
    %{
      provider: finite(metadata[:provider], @im_guest_providers),
      kind: finite(metadata[:kind], @im_guest_claim_kinds),
      outcome: finite(metadata[:outcome], @im_guest_claim_outcomes)
    }
  end

  defp task_share_rate_limit_tags(metadata) do
    %{
      kind: bounded(metadata[:kind], ~w(peer share)),
      outcome: bounded(metadata[:outcome], @oauth_idp_rate_limit_outcomes)
    }
  end

  defp oauth_idp_request_tags(metadata) do
    %{
      endpoint: bounded(metadata[:endpoint], @oauth_idp_endpoints),
      outcome: bounded(metadata[:outcome], @oauth_idp_request_outcomes)
    }
  end

  defp oauth_idp_rate_limit_tags(metadata) do
    %{
      endpoint: bounded(metadata[:endpoint], @oauth_idp_endpoints),
      outcome: bounded(metadata[:outcome], @oauth_idp_rate_limit_outcomes)
    }
  end

  defp bounded(value, allowed) do
    string = to_string(value || "other")
    if string in allowed, do: string, else: "other"
  end

  def emit_operation(operation, outcome, duration, metadata \\ %{}) do
    SystemsRuntime.Telemetry.execute(
      [:comma_product, :operation, :stop],
      %{duration: duration},
      Map.merge(metadata, %{
        operation: operation,
        provider: operation_provider(operation),
        outcome: outcome
      })
    )
  end

  @profile_avatar_operations ~w(
    profile_avatar_put_start
    profile_avatar_put_finish
    profile_avatar_put_cancel
    profile_avatar_get
    profile_avatar_delete
  )a

  defp operation_provider(operation) when operation in @profile_avatar_operations do
    case SystemsRuntime.get_env(:comma_core, :profile_avatar, [])[:adapter] do
      Comma.ProfileAvatar.Storage.S3 -> "s3"
      _other -> "gcs"
    end
  end

  defp operation_provider(operation), do: Map.get(@operation_providers, operation, "other")

  def emit_admin_command(action, outcome, duration) do
    emit_operation(
      Map.get(@admin_operations, action, :admin_command),
      outcome,
      duration
    )
  end

  def emit_recommendation_run(trigger, outcome) do
    SystemsRuntime.Telemetry.execute(
      [:comma_product, :recommendation, :run],
      %{},
      %{trigger: trigger, outcome: outcome}
    )
  end

  def emit_recommendation_exposure(variant) do
    SystemsRuntime.Telemetry.execute([:comma_product, :recommendation, :exposure], %{}, %{
      variant: variant
    })
  end

  def emit_backlog_retry(queue) do
    SystemsRuntime.Telemetry.execute([:comma_product, :backlog, :retry], %{}, %{queue: queue})
  end

  def emit_backlog_terminal_failure(queue) do
    SystemsRuntime.Telemetry.execute([:comma_product, :backlog, :terminal_failure], %{}, %{
      queue: queue
    })
  end

  def emit_backlog_sample(queue, depth, oldest_age_seconds)
      when is_integer(depth) and depth >= 0 and is_number(oldest_age_seconds) and
             oldest_age_seconds >= 0 do
    SystemsRuntime.Telemetry.execute(
      [:comma_product, :backlog, :sample],
      %{depth: depth, oldest_age_seconds: oldest_age_seconds},
      %{queue: queue}
    )
  end

  defp operation_tags(metadata) do
    %{
      operation: finite(metadata[:operation], @operations),
      provider: finite(metadata[:provider], @providers),
      outcome: finite(metadata[:outcome], @outcomes)
    }
  end

  defp queue_tags(metadata), do: %{queue: finite(metadata[:queue], @queues)}

  defp recommendation_tags(metadata) do
    %{
      trigger: finite(metadata[:trigger], @recommendation_triggers),
      outcome: finite(metadata[:outcome], @recommendation_outcomes)
    }
  end

  defp recommendation_exposure_tags(metadata),
    do: %{variant: finite(metadata[:variant], @recommendation_variants)}

  defp finite(value, allowed) when is_atom(value), do: finite(Atom.to_string(value), allowed)

  defp finite(value, allowed) when is_binary(value),
    do: if(value in allowed, do: value, else: "other")

  defp finite(_value, _allowed), do: "other"
end
