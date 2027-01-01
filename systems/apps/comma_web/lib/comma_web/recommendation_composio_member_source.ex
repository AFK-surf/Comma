defmodule CommaWeb.RecommendationComposioMemberSource do
  @moduledoc false

  alias CommaWeb.RecommendationMemberRead

  @slack "https://slack.com/api"
  @gmail "https://gmail.googleapis.com/gmail/v1/users/me"
  @calendar "https://www.googleapis.com/calendar/v3/calendars/primary"
  @drive "https://www.googleapis.com/drive/v3"
  @graph "https://graph.microsoft.com/v1.0"

  # Confirmation reads only the account's own identity. It never fetches mail,
  # messages, events, or files before the owner approves this exact account.
  def identify(workspace, toolkit, id)
      when toolkit in ~w(slack gmail googlecalendar googledrive outlook) and is_binary(id) do
    with {:ok, settings} <- settings().get(workspace["salix_tenant_id"]),
         {:ok, identity} <-
           with_proxy(
             settings,
             workspace,
             id,
             toolkit,
             RecommendationMemberRead.deadline(),
             &identity(toolkit, &1)
           ) do
      {:ok, identity}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  def identify(_workspace, _toolkit, _id), do: {:error, :member_source_unsupported}

  defp identity("slack", request) do
    case request.("GET", @slack <> "/auth.test", []) do
      {:ok, %{"bot_id" => bot_id}} when is_binary(bot_id) and bot_id != "" ->
        {:error, :member_account_not_personal}

      {:ok, %{"ok" => true, "user_id" => user, "team_id" => team} = auth}
      when is_binary(user) and is_binary(team) ->
        if Regex.match?(~r/^[UW][A-Z0-9]+$/, user) and
             Regex.match?(~r/^T[A-Z0-9]+$/, team) do
          {:ok,
           %{
             "subject" => %{"provider_user_id" => user, "provider_workspace_id" => team},
             "display" => display(auth["user"], user) <> " · " <> display(auth["team"], team)
           }}
        else
          {:error, :member_identity_or_source_unavailable}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :member_identity_or_source_unavailable}
    end
  end

  defp identity(toolkit, request) when toolkit in ~w(gmail outlook) do
    with {:ok, subject, mailbox} <- mail_profile(toolkit, request) do
      {:ok, %{"subject" => subject, "display" => display(mailbox, subject["provider_user_id"])}}
    end
  end

  defp identity("googlecalendar", request) do
    with {:ok, %{"id" => calendar}} <- request.("GET", @calendar, []),
         true <- is_binary(calendar) and calendar != "" do
      {:ok,
       %{
         "subject" => %{"provider_calendar_id" => calendar},
         "display" => display(calendar, calendar)
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  defp identity("googledrive", request) do
    with {:ok, %{"user" => %{"permissionId" => id} = user}} <-
           request.("GET", @drive <> "/about?fields=user", []),
         true <- is_binary(id) and id != "" do
      label = user["emailAddress"] || user["displayName"]
      {:ok, %{"subject" => %{"provider_user_id" => id}, "display" => display(label, id)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  defp mail_profile("gmail", request) do
    with {:ok, %{"emailAddress" => email}} <- request.("GET", @gmail <> "/profile", []),
         true <- is_binary(email) and email != "" do
      {:ok, %{"provider_mailbox" => email}, email}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  defp mail_profile("outlook", request) do
    with {:ok, %{"id" => id} = me} <-
           request.("GET", @graph <> "/me?$select=id,mail,userPrincipalName", []),
         true <- is_binary(id) and id != "" do
      mailbox =
        if is_binary(me["mail"]) and me["mail"] != "",
          do: me["mail"],
          else: me["userPrincipalName"]

      {:ok, %{"provider_user_id" => id}, mailbox}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  def mail_identity(ws, owner, %{"toolkit" => toolkit, "connectionId" => id})
      when is_binary(id) and id != "" and toolkit in ~w(gmail outlook) do
    if is_binary(owner) and ws["owner_user_id"] == owner,
      do: Comma.MemberSourceConsents.verified_binding(ws["id"], owner, toolkit, id),
      else: {:error, :member_source_changed}
  end

  def mail_identity(_, _, _), do: {:error, :member_source_changed}

  def mail_thread(ws, owner, %{source: source, identity: expected}, id, opts \\ []) do
    toolkit = source["toolkit"]
    deadline = Keyword.get(opts, :deadline) || RecommendationMemberRead.deadline()

    read = fn request ->
      with {:ok, subject, mailbox} <- mail_profile(toolkit, request),
           true <- subject == Map.drop(expected, ~w(connection_id consent_revision)),
           true <- is_binary(mailbox) and mailbox != "" do
        case toolkit do
          "gmail" -> CommaWeb.ProactiveMailSource.anchored_thread(request, id, mailbox)
          "outlook" -> CommaWeb.ProactiveOutlookMailSource.anchored_thread(request, id, mailbox)
        end
      else
        false -> {:error, :member_source_identity_mismatch}
        error -> error
      end
    end

    with {:ok, ^expected} <- mail_identity(ws, owner, source),
         {:ok, settings} <- settings().get(ws["salix_tenant_id"]),
         {:ok, mail} <-
           with_proxy(
             settings,
             ws,
             source["connectionId"],
             toolkit,
             deadline,
             read,
             verify_after: true,
             retry: Keyword.get(opts, :retry, true)
           ),
         {:ok, ^expected} <- mail_identity(ws, owner, source) do
      {:ok, mail}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_source_changed}
    end
  end

  defp display(value, fallback) when is_binary(value) do
    case String.trim(value) do
      "" -> fallback
      label -> String.slice(label, 0, 120)
    end
  end

  defp display(_, fallback), do: fallback

  def read(workspace, user_id, source, now, deadline \\ RecommendationMemberRead.deadline())

  def read(
        workspace,
        user_id,
        %{"kind" => "composio", "toolkit" => toolkit} = source,
        now,
        deadline
      )
      when toolkit in ~w(slack gmail googlecalendar googledrive outlook) do
    id = source["connectionId"]

    with %{"connection_id" => ^id} = consent <-
           Comma.MemberSourceConsents.binding(workspace["id"], user_id, toolkit, id),
         true <- workspace["owner_user_id"] == user_id and is_binary(id) and id != "",
         {:ok, settings} <- settings().get(workspace["salix_tenant_id"]),
         {:ok, data, identity} <-
           with_proxy(
             settings,
             workspace,
             id,
             toolkit,
             deadline,
             &provider_read(
               toolkit,
               &1,
               now,
               source["memberTargets"] || %{},
               source["syncCursor"],
               source["syncSignal"] == true
             )
           ),
         ^consent <- Comma.MemberSourceConsents.binding(workspace["id"], user_id, toolkit, id) do
      subject =
        Map.merge(identity, Map.merge(consent, %{"user_id" => user_id, "toolkit" => toolkit}))

      {:ok, data, subject}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  def read(_workspace, _user_id, _source, _now, _deadline),
    do: {:error, :member_source_unsupported}

  @doc """
  Bounded read of the member's own sent Gmail or Outlook messages through their
  consented account-pinned Composio proxy, for portrait enrichment.
  """
  def own_sent_mail(
        workspace,
        user_id,
        source,
        now,
        deadline \\ RecommendationMemberRead.deadline()
      )

  def own_sent_mail(
        workspace,
        user_id,
        %{"kind" => "composio", "toolkit" => toolkit} = source,
        now,
        deadline
      )
      when toolkit in ~w(gmail outlook) do
    id = source["connectionId"]

    with %{"connection_id" => ^id} = consent <-
           Comma.MemberSourceConsents.binding(workspace["id"], user_id, toolkit, id),
         true <- workspace["owner_user_id"] == user_id and is_binary(id) and id != "",
         {:ok, settings} <- settings().get(workspace["salix_tenant_id"]),
         {:ok, items, identity} <-
           with_proxy(
             settings,
             workspace,
             id,
             toolkit,
             deadline,
             &provider_own_sent_mail(toolkit, &1, now)
           ),
         ^consent <- Comma.MemberSourceConsents.binding(workspace["id"], user_id, toolkit, id) do
      subject =
        Map.merge(identity, Map.merge(consent, %{"user_id" => user_id, "toolkit" => toolkit}))

      {:ok, items, subject}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  def own_sent_mail(_workspace, _user_id, _source, _now, _deadline),
    do: {:error, :member_source_unsupported}

  defp provider_own_sent_mail("gmail", request, now),
    do: CommaWeb.RecommendationGoogleMemberSource.own_sent_messages(request, now)

  defp provider_own_sent_mail("outlook", request, now),
    do: CommaWeb.RecommendationOutlookMemberSource.own_sent_messages(request, now)

  @gmail_api "https://gmail.googleapis.com/gmail/v1/users/me"

  # Read only an id from an exact, previously collected member item or Home
  # MailInteraction entry. The proxy is pinned to that account and Graph
  # enforces current resource ACL.
  def preview_outlook(workspace, account_id, provider_user_id, kind, resource_id, href)
      when kind in ~w(message event) and is_binary(resource_id) and
             byte_size(resource_id) in 1..512 do
    with {:ok, settings} <- settings().get(workspace["salix_tenant_id"]),
         {:ok, data} <-
           with_proxy(
             settings,
             workspace,
             account_id,
             "outlook",
             RecommendationMemberRead.deadline(),
             fn request ->
               {path, fields, req_opts} =
                 if kind == "message",
                   do:
                     {"messages/",
                      "id,webLink,subject,bodyPreview,from,toRecipients,receivedDateTime,body,uniqueBody",
                      [parameters: [CommaWeb.ProactiveOutlookMailSource.text_body()]]},
                   else: {"events/", "id,webLink,subject,bodyPreview,start,end,isCancelled", []}

               endpoint =
                 @graph <>
                   "/me/" <>
                   path <>
                   URI.encode(resource_id, &URI.char_unreserved?/1) <> "?$select=" <> fields

               with :ok <- verify_outlook_user(request, provider_user_id),
                    {:ok, %{"id" => ^resource_id} = data} <-
                      request.("GET", endpoint, req_opts),
                    true <- outlook_weblink_matches?(data["webLink"], href, provider_user_id),
                    true <- kind != "event" or data["isCancelled"] != true do
                 {:ok, data}
               else
                 _ -> {:error, :member_identity_or_source_unavailable}
               end
             end,
             verify_after: true
           ) do
      {:ok, data}
    else
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  def preview_outlook(_, _, _, _, _, _), do: {:error, :member_source_unsupported}

  def preview_gmail(workspace, account_id, provider_user_id, message_id)
      when is_binary(message_id) and byte_size(message_id) in 1..256 do
    if Regex.match?(~r/^[A-Za-z0-9_-]+$/, message_id) do
      with {:ok, settings} <- settings().get(workspace["salix_tenant_id"]),
           {:ok, data} <-
             with_proxy(
               settings,
               workspace,
               account_id,
               "gmail",
               RecommendationMemberRead.deadline(),
               fn request ->
                 endpoint =
                   @gmail_api <>
                     "/messages/" <>
                     URI.encode(message_id, &URI.char_unreserved?/1) <> "?format=full"

                 with {:ok, %{"emailAddress" => email}}
                      when is_binary(email) and email != "" <-
                        request.("GET", @gmail_api <> "/profile", []),
                      true <-
                        is_nil(provider_user_id) or
                          String.downcase(email) == String.downcase(provider_user_id),
                      {:ok, %{"id" => ^message_id} = data} <- request.("GET", endpoint, []) do
                   {:ok, data}
                 else
                   _ -> {:error, :member_identity_or_source_unavailable}
                 end
               end,
               verify_after: true
             ) do
        {:ok, data}
      else
        _ -> {:error, :member_identity_or_source_unavailable}
      end
    else
      {:error, :member_source_unsupported}
    end
  end

  def preview_gmail(_, _, _, _), do: {:error, :member_source_unsupported}

  defp verify_outlook_user(_request, nil), do: :ok

  defp verify_outlook_user(request, provider_user_id) when is_binary(provider_user_id) do
    case request.("GET", @graph <> "/me?$select=id", []) do
      {:ok, %{"id" => ^provider_user_id}} -> :ok
      _ -> {:error, :member_identity_or_source_unavailable}
    end
  end

  defp outlook_weblink_matches?(weblink, href, provider_user_id) when is_binary(provider_user_id),
    do: weblink == href

  defp outlook_weblink_matches?(weblink, href, nil) when is_binary(weblink) do
    weblink == href or
      case URI.parse(weblink) do
        %URI{scheme: "https", host: host, userinfo: nil} ->
          host in ~w(outlook.office.com outlook.office365.com outlook.live.com)

        _ ->
          false
      end
  end

  defp outlook_weblink_matches?(_, _, _), do: false

  defp provider_read("slack", request, now, targets, _sync_cursor, _sync_signal?),
    do: CommaWeb.RecommendationSlackMemberSource.read(request, now, nil, targets: targets)

  defp provider_read("outlook", request, now, _targets, sync_cursor, sync_signal?),
    do:
      CommaWeb.RecommendationOutlookMemberSource.read(
        request,
        now,
        sync_cursor: sync_cursor,
        signal: sync_signal?
      )

  defp provider_read(toolkit, request, now, targets, sync_cursor, _sync_signal?),
    do:
      CommaWeb.RecommendationGoogleMemberSource.read(
        toolkit,
        request,
        now,
        targets: targets,
        sync_cursor: sync_cursor
      )

  # Display checks local consent, not the external provider. Provider-side
  # revocation is observed during collection; Comma disconnect removes consent.
  def current_subject?(workspace, user_id, source, subject) when is_map(subject) do
    workspace["owner_user_id"] == user_id and
      source["toolkit"] == subject["toolkit"] and
      source["connectionId"] == subject["connection_id"] and
      subject["user_id"] == user_id and
      Comma.MemberSourceConsents.binding(
        workspace["id"],
        user_id,
        subject["toolkit"],
        subject["connection_id"]
      ) ==
        Map.take(subject, ~w(connection_id consent_revision))
  end

  def current_subject?(_, _, _, _), do: false

  @reconnect_statuses ~w(EXPIRED INACTIVE FAILED REVOKED)

  defp owned_account?(account, workspace, toolkit, id) do
    account["id"] == id and account["user_id"] == workspace["default_group_id"] and
      get_in(account, ["toolkit", "slug"]) == toolkit
  end

  defp account_status(account, workspace, toolkit, id) do
    if owned_account?(account, workspace, toolkit, id) do
      case account["status"] do
        "ACTIVE" -> :ok
        status when status in @reconnect_statuses -> {:error, :reauthorization_required}
        _ -> {:error, :member_identity_or_source_unavailable}
      end
    else
      {:error, :member_identity_or_source_unavailable}
    end
  end

  # Composio keeps the member's credential and carries one account-pinned
  # session. Every request is the provider's official versioned API, so no
  # Composio tool slug, argument name or reshaped response is a dependency.
  # The account check and the session start are independent; no provider read
  # runs before the account is verified. Each request ends by the read
  # deadline, and cleanup does not spend it.
  defp with_proxy(settings, workspace, id, toolkit, deadline, read, opts \\ []) do
    verify_after? = Keyword.get(opts, :verify_after, false)
    retry? = Keyword.get(opts, :retry, true)
    call = &RecommendationMemberRead.call(deadline, &1, retry?)

    [account, session] =
      RecommendationMemberRead.map(
        [
          fn ->
            client().get_connected_account(settings, id,
              error_mode: :structured,
              include_retry_after: true
            )
          end,
          fn ->
            client().create_proxy_session(settings, workspace["default_group_id"], id, toolkit,
              error_mode: :structured,
              include_retry_after: true
            )
          end
        ],
        call,
        2
      )

    case session do
      {:ok, session} ->
        try do
          with {:ok, account} <- account,
               :ok <- account_status(account, workspace, toolkit, id) do
            result =
              read.(fn method, endpoint, req_opts ->
                RecommendationMemberRead.call(
                  deadline,
                  fn -> proxy(settings, session, toolkit, method, endpoint, req_opts) end,
                  retry? and Keyword.get(req_opts, :retry, true)
                )
              end)

            if verify_after? do
              with {:ok, ^account} <-
                     call.(fn ->
                       client().get_connected_account(settings, id,
                         error_mode: :structured,
                         include_retry_after: true
                       )
                     end) do
                result
              else
                _ -> {:error, :member_identity_or_source_unavailable}
              end
            else
              result
            end
          else
            {:error, _} = error -> error
            _ -> {:error, :member_identity_or_source_unavailable}
          end
        after
          SystemsRuntime.Task.start(fn -> client().delete_proxy_session(settings, session) end)
        end

      {:error, _} = error ->
        case account do
          {:ok, acc} ->
            case account_status(acc, workspace, toolkit, id) do
              :ok -> error
              {:error, _} = status_error -> status_error
            end

          other ->
            other
        end

      _ ->
        {:error, :member_identity_or_source_unavailable}
    end
  end

  defp proxy(settings, session, toolkit, method, endpoint, opts) do
    case client().proxy_execute(
           settings,
           session,
           opts
           |> Keyword.take([:parameters])
           |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
           |> Map.merge(%{"toolkit_slug" => toolkit, "endpoint" => endpoint, "method" => method}),
           error_mode: :structured,
           include_retry_after: true,
           max_response_bytes: Keyword.get(opts, :max_bytes, 512_000)
         ) do
      {:ok, %{"status" => 200, "data" => data}} when is_map(data) ->
        {:ok, data}

      {:ok, %{"status" => 429} = envelope} ->
        case SalixStore.Composio.parse_retry_after_ms(envelope["headers"], envelope["data"]) do
          ms when is_integer(ms) -> {:error, {:member_provider_http, 429, ms}}
          nil -> {:error, {:member_provider_http, 429}}
        end

      {:ok, %{"status" => status}} when is_integer(status) ->
        {:error, {:member_provider_http, status}}

      {:error, _} = error ->
        error

      _ ->
        {:error, :member_provider_failed}
    end
  end

  defp client, do: SystemsRuntime.get_env(:salix_web, :composio_client_mod, SalixStore.Composio)

  defp settings,
    do: SystemsRuntime.get_env(:salix_web, :composio_settings_mod, Salix.Control.ComposioSettings)
end
