defmodule CommaWeb.AgentRequestEndpoints do
  @moduledoc """
  An Agent's requests to a person in a Comma Conversation, for the app's
  request cards: `/v1/comma/groups/:group/conversations/:conversation/requests*`.

  A request is a Capability Request (`SalixAgent.CapabilityRequests`), which
  owns its status, deadline and the winning outcome; these routes read and
  answer the ones a Conversation's Agent raised there (`surface_ref`). A member
  sees them when they may read the Conversation. Connecting an account
  (`oauth_authorization`) succeeds on the verified OAuth callback, so a person
  opens the authorization page or declines; a request with `input` first takes
  what the person fills in on the card. What they fill in goes to the OAuth
  flow alone: it is never logged or stored here, and no result to the Agent
  carries it. A credential's owner fills in theirs, and only a Workspace owner
  gives the Workspace its app. A `location` request ends when a person shares
  their device's position once or declines; its card and stream never carry
  the coordinates. `location_events` tells a person's open phone of the requests
  their own messages led to, across their Groups: a phone with location allowed
  answers one without asking. A phone's consent (`computer_use_start` that `env.android`
  raises for a computer's own phone, capability `android_phone`) and a simulator's
  (that `env.screen` raises, capability `ios_simulator`) are allowed or denied by the
  owner of the computer the device is on alone (`decide`).
  A `plugin_install` request (`plugin.request_install`) ends when the
  Workspace installs the plugin, however (`Comma.Plugins.install/4`), or a
  person declines; its card installs the way the Plugins page does.

  Bounds: a read lists only the Conversation's own requests (every pending one
  and the newest finished ones, at most 100 in all); a stream update reads one;
  a person's location stream starts with at most 20 pending requests.
  A store that cannot be read fails the read, never answers with fewer cards.
  """

  require Logger
  require SystemsRuntime.Proc
  import Plug.Conn

  alias SalixAgent.CapabilityRequests

  @card_types ~w(oauth_authorization location computer_use_start plugin_install task_create personal_im_send)
  @max_input_bytes 64 * 1024

  def list(conn, group_id, conversation_id) do
    with_user(conn, fn user, session ->
      case scope(user, session, group_id, conversation_id) do
        {:ok, tenant_id} ->
          case requests(group_id, tenant_id, conversation_id) do
            {:ok, data} -> json(conn, 200, %{data: data})
            error -> error(conn, error)
          end

        error ->
          error(conn, error)
      end
    end)
  end

  @doc "The Conversation's requests now (`event: snapshot`), then each change (`event: request`)."
  def events(conn, group_id, conversation_id) do
    with_user(conn, fn user, session ->
      # Subscribed before the snapshot is read: a request raised meanwhile is
      # in the snapshot or arrives as an event, never neither.
      with {:ok, tenant_id} <- scope(user, session, group_id, conversation_id),
           :ok <- Phoenix.PubSub.subscribe(SalixWeb.PubSub, CapabilityRequests.topic(group_id)),
           {:ok, data} <- requests(group_id, tenant_id, conversation_id) do
        conn =
          conn
          |> put_resp_header("cache-control", "no-cache")

        SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
          case chunk(conn, event("snapshot", %{data: data})) do
            {:ok, conn} ->
              SystemsClock.send_after(
                SystemsRuntime.Proc.self(),
                :agent_requests_tick,
                heartbeat_ms()
              )

              loop(conn, user, session, {group_id, tenant_id, conversation_id})

            {:error, _} ->
              conn
          end
        end)
      else
        error -> error(conn, error)
      end
    end)
  end

  @doc """
  The pending location requests the person's own messages led to (`event: snapshot`),
  then each change (`event: request`). A phone holds this while the app is open.
  """
  def location_events(conn) do
    with_user(conn, fn user, session ->
      requester = "comma_user|" <> user["id"]
      topic = CapabilityRequests.location_requester_topic(requester)

      # Subscribed before the snapshot is read, as in `events/3`.
      with :ok <- Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic),
           {:ok, pending} <- CapabilityRequests.pending_location_requests(requester) do
        data = Enum.flat_map(pending, &List.wrap(project_location_request(&1, user, session)))

        conn =
          conn
          |> put_resp_header("cache-control", "no-cache")

        SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
          case chunk(conn, event("snapshot", %{data: data})) do
            {:ok, conn} ->
              SystemsClock.send_after(
                SystemsRuntime.Proc.self(),
                :agent_requests_tick,
                heartbeat_ms()
              )

              location_loop(conn, user, session)

            {:error, _} ->
              conn
          end
        end)
      else
        error -> error(conn, error)
      end
    end)
  end

  defp location_loop(conn, user, session) do
    SystemsRuntime.Proc.receive do
      {SalixWeb.EventStream, :draining} ->
        conn

      {:EXIT, _parent, :shutdown} = exit_message ->
        SalixWeb.EventStream.forward_shutdown(conn, exit_message)

      {:location_request_event, group_id, tenant_id, request_id} ->
        case CapabilityRequests.get(group_id, request_id, tenant_id) do
          {:ok, request} ->
            case project_location_request(request, user, session) do
              nil ->
                location_loop(conn, user, session)

              projected ->
                case chunk(conn, event("request", projected)) do
                  {:ok, conn} -> location_loop(conn, user, session)
                  {:error, _} -> conn
                end
            end

          # As in `loop/4`: the client reads the list again rather than miss it.
          _unread ->
            conn
        end

      :agent_requests_tick ->
        with {:ok, _user, _session} <- Comma.Accounts.resolve_session_id(session["id"]),
             {:ok, conn} <- chunk(conn, ": heartbeat\n\n") do
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            :agent_requests_tick,
            heartbeat_ms()
          )

          location_loop(conn, user, session)
        else
          _ -> conn
        end

      _other ->
        location_loop(conn, user, session)
    end
  end

  # What a phone needs to answer it; nil when this session may not read its Conversation.
  defp project_location_request(
         %{
           "group_id" => group_id,
           "surface_ref" => %{"conversation_id" => conversation_id}
         } = request,
         user,
         session
       ) do
    case scope(user, session, group_id, conversation_id) do
      {:ok, _tenant_id} ->
        request |> project() |> Map.put("group_id", group_id)

      _unreadable ->
        nil
    end
  end

  defp project_location_request(_request, _user, _session), do: nil

  def decline(conn, group_id, conversation_id, request_id) do
    with_user(conn, fn user, session ->
      with {:ok, tenant_id} <- scope(user, session, group_id, conversation_id),
           {:ok, request} <- CapabilityRequests.get(group_id, request_id, tenant_id),
           true <- shown_in?(request, conversation_id) || {:error, :not_found},
           {:ok, declined} <- decline_request(request, group_id, tenant_id, user, session) do
        end_login(group_id, conversation_id, request)
        json(conn, 200, project(declined))
      else
        error -> error(conn, error)
      end
    end)
  end

  defp decline_request(
         %{"request_type" => "personal_im_send", "request_id" => request_id} = request,
         group_id,
         tenant,
         user,
         session
       ) do
    send_spec = get_in(request, ["request_payload", "personal_im_send"]) || %{}
    actor_principal = "comma_user|" <> user["id"]

    with {:ok, _workspace} <- Comma.PersonalIM.authorize_sole_owner(user, session, group_id),
         true <- send_spec["owner_principal"] == actor_principal || {:error, :forbidden},
         {:ok, declined} <-
           CapabilityRequests.decline_personal_im_send(group_id, request_id, tenant) do
      case SalixAgent.PersonalIMSendPort.record_declined(
             tenant,
             group_id,
             actor_principal,
             Map.put(send_spec, "request_id", request_id)
           ) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error("personal_im_send declined audit failed: #{inspect(reason)}")
      end

      {:ok, declined}
    end
  end

  defp decline_request(
         %{"request_type" => "location", "request_id" => request_id},
         group_id,
         tenant,
         _user,
         _session
       ) do
    CapabilityRequests.share_location(
      group_id,
      request_id,
      %{"status" => "error", "error" => "The user declined to share their location."},
      tenant
    )
  end

  defp decline_request(
         %{"request_type" => "plugin_install", "request_id" => request_id},
         group_id,
         tenant,
         _user,
         _session
       ),
       do: CapabilityRequests.decline_plugin_install(group_id, request_id, tenant)

  defp decline_request(
         %{"request_type" => "task_create", "request_id" => request_id},
         group_id,
         tenant,
         _user,
         _session
       ),
       do: CapabilityRequests.decline_task_create(group_id, request_id, tenant)

  defp decline_request(%{"request_id" => request_id}, group_id, tenant, _user, _session),
    do: CapabilityRequests.decline_oauth_authorization(group_id, request_id, tenant)

  @doc "A person's device position, shared once for a location request."
  def share_location(conn, group_id, conversation_id, request_id) do
    with_user(conn, fn user, session ->
      with {:ok, tenant_id} <- scope(user, session, group_id, conversation_id),
           {:ok, %{"request_type" => "location", "status" => "pending"} = request} <-
             CapabilityRequests.get(group_id, request_id, tenant_id),
           true <- shown_in?(request, conversation_id) || {:error, :not_found},
           {:ok, location} <- shared_location(conn.body_params),
           {:ok, shared} <-
             CapabilityRequests.share_location(
               group_id,
               request_id,
               %{"status" => "success", "location" => location},
               tenant_id
             ) do
        json(conn, 200, project(shared))
      else
        {:ok, %{"request_type" => "location"}} -> error(conn, {:error, {:conflict, :not_pending}})
        {:ok, _not_location} -> error(conn, {:error, :not_found})
        error -> error(conn, error)
      end
    end)
  end

  defp shared_location(%{"latitude" => latitude, "longitude" => longitude} = body)
       when is_number(latitude) and latitude >= -90 and latitude <= 90 and
              is_number(longitude) and longitude >= -180 and longitude <= 180 do
    location = %{"latitude" => latitude, "longitude" => longitude}

    case body["accuracy_m"] do
      accuracy when is_number(accuracy) and accuracy >= 0 ->
        {:ok, Map.put(location, "accuracy_m", accuracy)}

      _none ->
        {:ok, location}
    end
  end

  defp shared_location(_body), do: {:error, {:bad_request, "invalid location"}}

  @doc "The computer's owner allows or denies an Agent's use of their phone in this Conversation: `{approved}`."
  def decide(conn, group_id, conversation_id, request_id) do
    with_user(conn, fn user, session ->
      with {:ok, approved} <- approved(conn.body_params),
           {:ok, tenant_id} <- scope(user, session, group_id, conversation_id),
           {:ok, %{"status" => "pending", "request_type" => "computer_use_start"} = request} <-
             CapabilityRequests.get(group_id, request_id, tenant_id),
           true <- shown_in?(request, conversation_id) || {:error, :not_found},
           device_id when is_binary(device_id) <-
             get_in(request, ["request_payload", "computer_use_start", "device_id"]) ||
               {:error, :not_found},
           {:ok, _device} <-
             SalixEnv.Control.get_owned_environment(device_id, group_id, tenant_id, user["id"]),
           {:ok, decided} <-
             CapabilityRequests.answer_computer_use_start(
               group_id,
               request_id,
               approved,
               tenant_id
             ) do
        json(conn, 200, project(decided))
      else
        {:ok, %{"request_type" => "computer_use_start"}} ->
          error(conn, {:error, {:conflict, :not_pending}})

        {:ok, _other} ->
          error(conn, {:error, :not_found})

        error ->
          error(conn, error)
      end
    end)
  end

  defp approved(%{"approved" => approved}) when is_boolean(approved), do: {:ok, approved}
  defp approved(_body), do: {:error, {:bad_request, "approved must be true or false"}}

  @doc "A person completes a New task card after creating the Task, request, or collaborative Task."
  def complete_task_create(conn, group_id, conversation_id, request_id) do
    with_user(conn, fn user, session ->
      with {:ok, tenant_id} <- scope(user, session, group_id, conversation_id),
           {:ok, %{"status" => "pending", "request_type" => "task_create"} = request} <-
             CapabilityRequests.get(group_id, request_id, tenant_id),
           true <- shown_in?(request, conversation_id) || {:error, :not_found},
           {:ok, completed} <-
             CapabilityRequests.complete_task_create(
               group_id,
               request_id,
               conn.body_params || %{},
               tenant_id
             ) do
        json(conn, 200, project(completed))
      else
        {:ok, %{"request_type" => "task_create"}} ->
          error(conn, {:error, {:conflict, :not_pending}})

        {:ok, _other} ->
          error(conn, {:error, :not_found})

        error ->
          error(conn, error)
      end
    end)
  end

  @doc """
  Approves or declines a pending `personal_im_send` confirmation card.
  Body: `%{"approved" => bool, "trust_target" => bool (optional), "content_sha256" => string (optional)}`.
  """
  def answer_personal_im_send(conn, group_id, conversation_id, request_id) do
    with_user(conn, fn user, session ->
      body = conn.body_params || %{}
      actor_principal = "comma_user|" <> user["id"]

      with {:ok, approved?} <- approved(body),
           {:ok, trust_target?} <- optional_bool_param(body, "trust_target", false),
           {:ok, tenant_id} <- scope(user, session, group_id, conversation_id),
           {:ok, workspace} <- Comma.PersonalIM.authorize_sole_owner(user, session, group_id),
           {:ok, %{"request_type" => "personal_im_send"} = request} <-
             CapabilityRequests.get(group_id, request_id, tenant_id),
           true <- shown_in?(request, conversation_id) || {:error, :not_found},
           send_spec = get_in(request, ["request_payload", "personal_im_send"]) || %{},
           true <- send_spec["owner_principal"] == actor_principal || {:error, :forbidden},
           :ok <-
             verify_client_digest(approved?, body["content_sha256"], send_spec["content_sha256"]) do
        if approved? do
          execute_approved_personal_im_send(
            conn,
            tenant_id,
            group_id,
            request_id,
            workspace,
            actor_principal,
            send_spec,
            trust_target?
          )
        else
          case CapabilityRequests.decline_personal_im_send(group_id, request_id, tenant_id) do
            {:ok, declined} ->
              case SalixAgent.PersonalIMSendPort.record_declined(
                     tenant_id,
                     group_id,
                     actor_principal,
                     Map.put(send_spec, "request_id", request_id)
                   ) do
                :ok ->
                  :ok

                {:error, reason} ->
                  Logger.error("personal_im_send declined audit failed: #{inspect(reason)}")
              end

              json(conn, 200, project(declined))

            err ->
              error(conn, err)
          end
        end
      else
        {:ok, _other} ->
          error(conn, {:error, :not_found})

        err ->
          error(conn, err)
      end
    end)
  end

  defp execute_approved_personal_im_send(
         conn,
         tenant_id,
         group_id,
         request_id,
         workspace,
         actor_principal,
         send_spec,
         trust_target?
       ) do
    case CapabilityRequests.claim_personal_im_send(group_id, request_id, tenant_id) do
      {:ok, _claimed} ->
        exec_spec =
          send_spec
          |> Map.put("approval_mode", "card")
          |> Map.put("request_id", request_id)
          |> Map.put("idempotency_key", "#{group_id}:#{request_id}")

        exec_result =
          try do
            SalixAgent.PersonalIMSendPort.execute_send(
              tenant_id,
              group_id,
              actor_principal,
              exec_spec
            )
          rescue
            e ->
              Logger.error(
                "personal_im_send execute_send raised: #{Exception.format(:error, e, __STACKTRACE__)}"
              )

              {:exception, "unknown_delivery_outcome_do_not_retry"}
          end

        case exec_result do
          {:ok, sent} ->
            trusted_added? =
              if trust_target? and send_spec["target_label_verified"] == true do
                case Comma.PersonalIM.add_trusted_target(workspace.id, %{
                       "provider" => send_spec["provider"],
                       "target_type" => send_spec["target_type"],
                       "target_id" => send_spec["target_id"],
                       "label" => send_spec["target_label"] || ""
                     }) do
                  {:ok, _} -> true
                  _ -> false
                end
              else
                false
              end

            response_payload = %{
              "status" => "sent",
              "message_id" => sent["message_id"],
              "trusted_target_added" => trusted_added?
            }

            result =
              CapabilityRequests.personal_im_send_completed_result(%{
                "status" => "sent",
                "approval_mode" => "card",
                "provider" => send_spec["provider"],
                "target_type" => send_spec["target_type"],
                "target_id" => send_spec["target_id"],
                "message_id" => sent["message_id"],
                "content_sha256" => send_spec["content_sha256"],
                "attribution_applied" => send_spec["attribution_applied"] == true,
                "message" =>
                  "The owner approved and the message was sent. Confirm briefly and do not resend."
              })

            case CapabilityRequests.finish_personal_im_send(
                   group_id,
                   request_id,
                   response_payload,
                   result,
                   tenant_id
                 ) do
              {:ok, finished} -> json(conn, 200, project(finished))
              err -> error(conn, err)
            end

          {:exception, code} ->
            response_payload = %{"status" => "failed", "error" => code}
            provider_label = provider_display_name(send_spec["provider"])

            result =
              CapabilityRequests.personal_im_send_failed_result(
                code,
                "Delivery outcome is unknown because the request timed out or lost connection after dispatch. " <>
                  "Do NOT resend this message and do NOT fall back to another messaging platform; check the target conversation or ask the user.",
                %{"status" => "failed", "error" => code},
                "Message delivery outcome is unknown; please check #{provider_label} before retrying."
              )

            case CapabilityRequests.finish_personal_im_send(
                   group_id,
                   request_id,
                   response_payload,
                   result,
                   tenant_id
                 ) do
              {:ok, finished} -> json(conn, 200, project(finished))
              err -> error(conn, err)
            end

          {:error, :delivery_outcome_unknown} ->
            code = "unknown_delivery_outcome_do_not_retry"
            response_payload = %{"status" => "failed", "error" => code}
            provider_label = provider_display_name(send_spec["provider"])

            result =
              CapabilityRequests.personal_im_send_failed_result(
                code,
                "Delivery outcome is unknown because the request timed out or lost connection after dispatch. " <>
                  "Do NOT resend this message and do NOT fall back to another messaging platform; check the target conversation or ask the user.",
                %{"status" => "failed", "error" => code},
                "Message delivery outcome is unknown; please check #{provider_label} before retrying."
              )

            case CapabilityRequests.finish_personal_im_send(
                   group_id,
                   request_id,
                   response_payload,
                   result,
                   tenant_id
                 ) do
              {:ok, finished} -> json(conn, 200, project(finished))
              err -> error(conn, err)
            end

          {:error, reason} ->
            err_msg = safe_personal_im_error(reason)
            response_payload = %{"status" => "failed", "error" => err_msg}

            result =
              CapabilityRequests.personal_im_send_failed_result(
                "personal_im_send_failed",
                err_msg,
                %{"status" => "failed", "error" => err_msg},
                "Failed to send the personal IM message."
              )

            case CapabilityRequests.finish_personal_im_send(
                   group_id,
                   request_id,
                   response_payload,
                   result,
                   tenant_id
                 ) do
              {:ok, finished} -> json(conn, 200, project(finished))
              err -> error(conn, err)
            end
        end

      err ->
        error(conn, err)
    end
  end

  @doc "GET /v1/comma/groups/:group_id/personal-im/settings"
  def get_personal_im_settings(conn, group_id) do
    with_user(conn, fn user, session ->
      case Comma.PersonalIM.get_settings_for_group(user, session, group_id) do
        {:ok, settings} -> json(conn, 200, %{data: settings})
        err -> error(conn, err)
      end
    end)
  end

  @doc "PUT /v1/comma/groups/:group_id/personal-im/settings"
  def update_personal_im_settings(conn, group_id) do
    with_user(conn, fn user, session ->
      case Comma.PersonalIM.update_settings(user, session, group_id, conn.body_params || %{}) do
        {:ok, settings} -> json(conn, 200, %{data: settings})
        err -> error(conn, err)
      end
    end)
  end

  @doc "DELETE /v1/comma/groups/:group_id/personal-im/trusted-targets"
  def delete_personal_im_trusted_target(conn, group_id) do
    with_user(conn, fn user, session ->
      params = Map.merge(conn.query_params || %{}, conn.body_params || %{})

      case Comma.PersonalIM.remove_trusted_target(user, session, group_id, params) do
        {:ok, settings} -> json(conn, 200, %{data: settings})
        err -> error(conn, err)
      end
    end)
  end

  @doc "GET /v1/comma/groups/:group_id/personal-im/audits"
  def list_personal_im_audits(conn, group_id) do
    with_user(conn, fn user, session ->
      opts = [
        limit: conn.query_params["limit"],
        offset: conn.query_params["offset"]
      ]

      case Comma.PersonalIM.list_send_audits(user, session, group_id, opts) do
        {:ok, audits} -> json(conn, 200, %{data: audits})
        err -> error(conn, err)
      end
    end)
  end

  defp optional_bool_param(body, key, default) do
    case Map.get(body, key) do
      nil -> {:ok, default}
      val when is_boolean(val) -> {:ok, val}
      _ -> {:error, {:bad_request, "#{key} must be a boolean"}}
    end
  end

  defp safe_personal_im_error(:not_sole_owner),
    do: "Only the sole Workspace owner can send personal IM messages."

  defp safe_personal_im_error(:workspace_inactive),
    do: "This Workspace is not active; personal IM sending was blocked."

  defp safe_personal_im_error(:workspace_binding_changed),
    do: "Workspace membership or binding changed after approval was requested; send was blocked."

  defp safe_personal_im_error(:privacy_group_forbidden),
    do: "Personal IM sending is not allowed in privacy Groups."

  defp safe_personal_im_error(:member_account_not_connected),
    do: "Personal IM account is no longer connected."

  defp safe_personal_im_error(:account_reauthorization_required),
    do: "Personal IM account requires reauthorization."

  defp safe_personal_im_error(:directory_email_verification_required),
    do: "Organization policy requires directory email verification."

  defp safe_personal_im_error(:org_policy_unavailable),
    do: "Organization IM policy could not be verified right now."

  defp safe_personal_im_error(:sender_account_changed),
    do: "Connected personal IM account changed; resend was blocked."

  defp safe_personal_im_error(:target_not_found),
    do: "Target user or conversation was not found; nothing was sent."

  defp safe_personal_im_error(:target_inactive),
    do:
      "Target user is deactivated/resigned or conversation is archived/dissolved; nothing was sent."

  defp safe_personal_im_error({:target_recipient_mismatch, %{expected: exp, actual: act}}),
    do:
      "Target identity (#{act}) does not match expected recipient #{inspect(exp)}; nothing was sent."

  defp safe_personal_im_error(:target_verification_unavailable),
    do: "Could not verify the target recipient; refusing to send without verification."

  defp safe_personal_im_error({:missing_scope, _provider, _scopes}),
    do: "Missing send permission; reauthorize your account first."

  defp safe_personal_im_error(reason) when is_binary(reason) do
    trimmed = String.trim(reason)

    if trimmed == "" do
      "personal_im_send_failed"
    else
      String.slice(trimmed, 0, 300)
    end
  end

  defp safe_personal_im_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_personal_im_error(_reason), do: "personal_im_send_failed"

  defp provider_display_name("slack"), do: "Slack"
  defp provider_display_name("feishu"), do: "Feishu"
  defp provider_display_name("lark"), do: "Lark"
  defp provider_display_name(_), do: "Feishu, Lark, or Slack"

  defp verify_client_digest(false, nil, _expected), do: :ok
  defp verify_client_digest(false, "", _expected), do: :ok

  defp verify_client_digest(true, nil, _expected),
    do: {:error, {:bad_request, "content_sha256_required"}}

  defp verify_client_digest(true, "", _expected),
    do: {:error, {:bad_request, "content_sha256_required"}}

  defp verify_client_digest(_approved?, client_digest, expected)
       when is_binary(client_digest) and is_binary(expected) do
    if client_digest == expected,
      do: :ok,
      else: {:error, {:conflict, :content_sha256_mismatch}}
  end

  defp verify_client_digest(_approved?, _client_digest, _expected),
    do: {:error, {:conflict, :content_sha256_mismatch}}

  # A declined CLI login's command stops in its sandbox. Stopped or not, the card has ended.
  defp end_login(group_id, conversation_id, request) do
    case get_in(request, ["request_payload", "oauth_authorization", "login"]) do
      login when is_binary(login) ->
        _ =
          SalixWeb.StationTasks.ask(group_id, conversation_id, "task.login_answer", %{
            "login" => login,
            "cancel" => true
          })

        :ok

      _not_a_login ->
        :ok
    end
  end

  @doc "What the person filled in on a request's card."
  def input(conn, group_id, conversation_id, request_id) do
    with_user(conn, fn user, session ->
      with {:ok, %{"id" => workspace_id, "salix_tenant_id" => tenant_id}}
           when is_binary(tenant_id) <-
             Comma.Conversations.authorize_read(user, session, group_id, conversation_id),
           {:ok, %{"status" => "pending"} = request} <-
             CapabilityRequests.get(group_id, request_id, tenant_id),
           true <- shown_in?(request, conversation_id) || {:error, :not_found},
           oauth = get_in(request, ["request_payload", "oauth_authorization"]),
           %{"kind" => kind} <- oauth["input"] || {:error, {:conflict, :no_input}},
           :ok <- may_fill(kind, oauth, user, session, workspace_id, group_id),
           {:ok, answered} <-
             fill(
               kind,
               oauth,
               conn.body_params,
               {group_id, conversation_id, request_id, tenant_id}
             ) do
        json(conn, 200, project(answered))
      else
        {:ok, _not_pending} -> error(conn, {:error, {:conflict, :not_pending}})
        error -> error(conn, error)
      end
    end)
  end

  # The app given becomes the Tenant's own provider app, which every Group of
  # the Tenant then authorizes through: a Tenant-level write
  # (`CommaWeb.TenantConfigWrites`). In a Team Workspace only an org owner or
  # admin gives it, and never from a Collaborative Task Group.
  defp may_fill("app", _oauth, user, session, workspace_id, group_id) do
    case Comma.Workspaces.authorize_group_owner(workspace_id, group_id, user["id"]) do
      {:ok, %{"kind" => "team"} = workspace} when not is_map_key(workspace, "home_group_id") ->
        CommaWeb.TenantConfigWrites.authorize_client(
          user,
          session,
          workspace,
          "oauth_provider_app_put"
        )

      # A Collaborative Task Group hosted in the Team Workspace.
      {:ok, %{"kind" => "team"}} ->
        {:error, :forbidden}

      {:ok, _workspace} ->
        :ok

      _not_owner ->
        {:error, :forbidden}
    end
  end

  # A login in a Task's sandbox says whose it is on its card.
  defp may_fill("paste", %{"owner" => owner}, user, _session, _workspace_id, _group_id) do
    if owner == "comma_user|" <> user["id"], do: :ok, else: {:error, :forbidden}
  end

  defp may_fill("paste", _oauth, _user, _session, _workspace_id, _group_id),
    do: {:error, :forbidden}

  defp may_fill(_kind, %{"state" => state}, user, _session, _workspace_id, _group_id) do
    case SalixStore.OAuth.AuthState.get(state) do
      {:ok, %{"owner" => owner}} when is_binary(owner) and owner != "" ->
        if owner == "comma_user|" <> user["id"], do: :ok, else: {:error, :forbidden}

      {:ok, _shared} ->
        :ok

      _gone ->
        {:error, {:conflict, :expired}}
    end
  end

  # What was pasted goes to the login's command in the sandbox, which ends the card when it ends.
  defp fill(
         "paste",
         %{"login" => login},
         %{"value" => value},
         {group_id, conversation_id, request_id, tenant_id}
       )
       when is_binary(value) and byte_size(value) <= @max_input_bytes do
    if String.trim(value) == "" do
      {:error, {:bad_request, "the value is empty"}}
    else
      with {:ok, %{"ok" => true}} <-
             SalixWeb.StationTasks.ask(group_id, conversation_id, "task.login_answer", %{
               "login" => login,
               "value" => value
             }) do
        CapabilityRequests.get(group_id, request_id, tenant_id)
      else
        {:ok, _refused} -> {:error, {:conflict, :not_waiting}}
        {:error, _} = error -> error
      end
    end
  end

  # A secret with fields: the values by name, all at once, as Salix's form posts
  # them. They are checked before the one-time state is used, so a wrong answer
  # leaves the request waiting.
  defp fill(
         "secret_fields",
         %{"state" => state, "input" => %{"fields" => [_ | _] = fields}},
         %{"fields" => values},
         {group_id, _conversation_id, request_id, tenant_id}
       )
       when is_map(values) do
    case fields_answer(fields, values) do
      :ok ->
        _page = SalixWeb.OAuthFlow.submit_secret(state, values)
        CapabilityRequests.get(group_id, request_id, tenant_id)

      {:error, message} ->
        {:error, {:bad_request, message}}
    end
  end

  defp fill(
         "secret",
         %{"state" => state},
         %{"value" => value},
         {group_id, _conversation_id, request_id, tenant_id}
       )
       when is_binary(value) and byte_size(value) <= @max_input_bytes do
    if String.trim(value) == "" do
      {:error, {:bad_request, "the value is empty"}}
    else
      _page = SalixWeb.OAuthFlow.submit_secret(state, value)
      CapabilityRequests.get(group_id, request_id, tenant_id)
    end
  end

  defp fill(
         "app",
         %{"state" => state},
         %{"client_id" => client_id, "client_secret" => client_secret},
         {group_id, _conversation_id, request_id, tenant_id}
       )
       when is_binary(client_id) and byte_size(client_id) <= @max_input_bytes and
              is_binary(client_secret) and byte_size(client_secret) <= @max_input_bytes do
    with {:ok, url} <- SalixWeb.OAuthFlow.submit_app(state, client_id, client_secret) do
      CapabilityRequests.open_oauth_authorization(group_id, request_id, tenant_id, url)
    end
  end

  defp fill(_kind, _oauth, _body, _where),
    do: {:error, {:bad_request, "the card's fields are required"}}

  defp fields_answer(fields, values) do
    names = Enum.map(fields, & &1["name"])
    filled? = fn name -> is_binary(values[name]) and String.trim(values[name]) != "" end

    cond do
      not Enum.all?(values, fn {name, value} ->
        name in names and is_binary(value) and byte_size(value) <= @max_input_bytes
      end) ->
        {:error, "the fields are #{Enum.join(names, ", ")}, each text of at most 64 KiB"}

      not Enum.all?(fields, &(&1["optional"] == true or filled?.(&1["name"]))) ->
        {:error, "fill in every required field"}

      not Enum.any?(names, filled?) ->
        {:error, "fill in at least one field"}

      true ->
        :ok
    end
  end

  defp loop(conn, user, session, {group_id, tenant_id, conversation_id} = scope) do
    SystemsRuntime.Proc.receive do
      {SalixWeb.EventStream, :draining} ->
        conn

      {:EXIT, _parent, :shutdown} = exit_message ->
        SalixWeb.EventStream.forward_shutdown(conn, exit_message)

      {:capability_request_event, ^group_id, request_id} ->
        case CapabilityRequests.get(group_id, request_id, tenant_id) do
          {:ok, request} ->
            if shown_in?(request, conversation_id) do
              case chunk(conn, event("request", project(request))) do
                {:ok, conn} -> loop(conn, user, session, scope)
                {:error, _} -> conn
              end
            else
              loop(conn, user, session, scope)
            end

          # A change it could not read ends the stream, so the client reads
          # the list again rather than miss it until the next reconnect.
          _unread ->
            conn
        end

      # A timer, not quiet time, drives the recheck: steady event traffic
      # cannot postpone it.
      :agent_requests_tick ->
        with {:ok, ^tenant_id} <-
               scope(user, session, group_id, conversation_id),
             {:ok, _user, _session} <- Comma.Accounts.resolve_session_id(session["id"]),
             {:ok, conn} <- chunk(conn, ": heartbeat\n\n") do
          SystemsClock.send_after(
            SystemsRuntime.Proc.self(),
            :agent_requests_tick,
            heartbeat_ms()
          )

          loop(conn, user, session, scope)
        else
          _ -> conn
        end

      _other ->
        loop(conn, user, session, scope)
    end
  end

  defp scope(user, session, group_id, conversation_id) do
    case Comma.Conversations.authorize_read(user, session, group_id, conversation_id) do
      {:ok, %{"salix_tenant_id" => tenant_id}} when is_binary(tenant_id) -> {:ok, tenant_id}
      {:ok, _workspace} -> {:error, :not_found}
      error -> error
    end
  end

  defp requests(group_id, tenant_id, conversation_id) do
    with {:ok, records} <-
           CapabilityRequests.list_conversation(group_id, tenant_id, conversation_id) do
      {:ok,
       records
       |> Enum.filter(&shown_in?(&1, conversation_id))
       |> Enum.map(&project/1)}
    end
  end

  # A card shows the requests the Conversation's Agent raised there, of the kinds the app draws.
  # Of computer_use_start, only a phone's consent and a simulator's have a card.
  defp shown_in?(
         %{
           "request_type" => "computer_use_start",
           "request_payload" => %{"computer_use_start" => %{"capability" => capability}},
           "surface_kind" => "conversation",
           "surface_ref" => %{"conversation_id" => conversation_id}
         },
         conversation_id
       )
       when capability in ["android_phone", "ios_simulator"],
       do: true

  defp shown_in?(%{"request_type" => "computer_use_start"}, _conversation_id), do: false

  defp shown_in?(
         %{
           "request_type" => type,
           "surface_kind" => "conversation",
           "surface_ref" => %{"conversation_id" => conversation_id}
         },
         conversation_id
       )
       when type in @card_types,
       do: true

  defp shown_in?(_request, _conversation_id), do: false

  # What a card needs, without the tenant, session, Agent and tool call it came from.
  defp project(%{"request_type" => "computer_use_start"} = request) do
    phone = get_in(request, ["request_payload", "computer_use_start"]) || %{}
    common = project_common(request)

    common
    |> Map.put(
      "outcome",
      if(common["status"] == "completed",
        do:
          if(get_in(request, ["response_payload", "approved"]) == true,
            do: "allowed",
            else: "denied"
          )
      )
    )
    |> Map.put("phone", %{
      "title" => phone["title"],
      "target" => phone["target"],
      "device_id" => phone["device_id"]
    })
  end

  defp project(%{"request_type" => "location"} = request) do
    request
    |> project_common()
    |> Map.put("location", %{
      "reason" => get_in(request, ["request_payload", "location", "reason"]) || ""
    })
  end

  defp project(%{"request_type" => "plugin_install"} = request) do
    plugin = get_in(request, ["request_payload", "plugin_install"]) || %{}

    request
    |> project_common()
    |> Map.put(
      "plugin",
      %{
        "id" => plugin["plugin_id"],
        "name" => plugin["name"],
        "reason" => plugin["reason"] || "",
        "workspace_id" => plugin["workspace_id"]
      }
      |> put_present("brand", plugin["brand"])
    )
  end

  defp project(%{"request_type" => "task_create"} = request) do
    task = get_in(request, ["request_payload", "task_create"]) || %{}
    result = get_in(request, ["response_payload", "result"])

    payload =
      %{"prompt" => task["prompt"] || ""}
      |> put_present("title", task["title"])
      |> then(fn map ->
        if is_map(result) and map_size(result) > 0, do: Map.put(map, "result", result), else: map
      end)

    request
    |> project_common()
    |> Map.put("task_create", payload)
  end

  defp project(%{"request_type" => "personal_im_send"} = request) do
    send_spec = get_in(request, ["request_payload", "personal_im_send"]) || %{}
    response = request["response_payload"] || %{}
    common = project_common(request)

    card =
      %{
        "provider" => send_spec["provider"],
        "sender_open_id" => send_spec["sender_open_id"],
        "sender_name" => send_spec["sender_name"],
        "target_type" => send_spec["target_type"],
        "target_id" => send_spec["target_id"],
        "target_label" => send_spec["target_label"],
        "target_label_verified" => send_spec["target_label_verified"] == true,
        "reply_to_message_id" => send_spec["reply_to_message_id"],
        "reply_in_thread" => send_spec["reply_in_thread"] == true,
        "text" => send_spec["text"],
        "text_preview" => send_spec["text_preview"],
        "content_sha256" => send_spec["content_sha256"],
        "attribution_applied" => send_spec["attribution_applied"] == true,
        "attribution_text" => send_spec["attribution_text"],
        "outcome" => common["outcome"]
      }
      |> put_present("message_id", response["message_id"])
      |> put_present("error", response["error"])

    Map.put(common, "personal_im_send", card)
  end

  defp project(request) do
    oauth = get_in(request, ["request_payload", "oauth_authorization"]) || %{}
    response = request["response_payload"] || %{}
    status = status(request)

    request
    |> project_common()
    |> Map.put(
      "oauth",
      %{
        "provider" => oauth["provider"],
        "alias" => oauth["alias"],
        "reason" => oauth["reason"],
        "scopes" => List.wrap(oauth["scopes"])
      }
      # The page to authorize on matters only while the request waits.
      |> put_present("authorization_url", status == "pending" && oauth["authorization_url"])
      |> put_present("account", response["provider_account_name"])
      # What a secret is called stays for its receipt; what the card asks does not.
      |> put_present("label", get_in(oauth, ["input", "label"]))
      |> put_input(status == "pending" && oauth["input"])
    )
  end

  defp project_common(request) do
    status = status(request)

    %{
      "id" => request["request_id"],
      "type" => request["request_type"],
      "status" => status,
      "outcome" => outcome(status, request["response_payload"] || %{}),
      "expires_at" => request["expires_at"],
      "created_at" => request["created_at"],
      "updated_at" => request["updated_at"],
      "conversation_id" => get_in(request, ["surface_ref", "conversation_id"]),
      "source_message_id" => get_in(request, ["surface_ref", "message_id"])
    }
  end

  defp put_input(map, %{"kind" => _} = input), do: Map.put(map, "input", input)
  defp put_input(map, _input), do: map

  # A pending request past its deadline has expired, though nothing settled it yet.
  defp status(%{"status" => "pending", "expires_at" => expires_at})
       when is_integer(expires_at) do
    if SystemsClock.system_time(:second) >= expires_at, do: "expired", else: "pending"
  end

  defp status(%{"status" => status}) when is_binary(status), do: status
  defp status(_request), do: "pending"

  defp outcome("completed", %{"status" => "installed"}), do: "installed"
  defp outcome("completed", %{"status" => "created"}), do: "created"
  defp outcome("completed", %{"status" => "sent"}), do: "sent"
  defp outcome("completed", %{"status" => "failed"}), do: "failed"
  defp outcome("completed", %{"status" => "connected"}), do: "connected"
  defp outcome("completed", %{"status" => "declined"}), do: "declined"
  defp outcome("completed", %{"status" => "confirmed"}), do: "connected"
  defp outcome("completed", %{"status" => "success"}), do: "shared"
  defp outcome("completed", %{"status" => "error"}), do: "declined"
  defp outcome(_status, _response), do: nil

  defp put_present(map, key, value) when is_binary(value) and value != "",
    do: Map.put(map, key, value)

  defp put_present(map, _key, _value), do: map

  defp event(name, data), do: "event: #{name}\ndata: #{Jason.encode!(data)}\n\n"

  defp heartbeat_ms,
    do: SystemsRuntime.get_env(:comma_web, :agent_requests_heartbeat_ms, 25_000)

  defp with_user(conn, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        fun.(user, session)

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp error(conn, {:error, :not_found}), do: json(conn, 404, %{error: "not_found"})
  defp error(conn, {:error, :forbidden}), do: json(conn, 403, %{error: "forbidden"})

  defp error(conn, {:error, {:bad_request, message}}) when is_binary(message),
    do: json(conn, 400, %{error: "bad_request", message: message})

  defp error(conn, {:error, {:conflict, _}}), do: json(conn, 409, %{error: "conflict"})

  # Refused by the org (`CommaWeb.TenantConfigWrites`).
  defp error(conn, {:error, reason})
       when reason in ~w(insufficient_role not_member not_bound inactive_bft_user guest_not_allowed
                         unverified_email inactive_account team_workspace_inactive
                         bft_subsystem_unavailable)a do
    {status, code} = CommaWeb.TeamWorkspaceAdminAuth.http_error(reason)
    json(conn, status, %{error: Atom.to_string(code)})
  end

  defp error(conn, reason) do
    Logger.info("agent request route failed: #{inspect(reason) |> String.slice(0, 300)}")
    json(conn, 503, %{error: "temporarily_unavailable"})
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
