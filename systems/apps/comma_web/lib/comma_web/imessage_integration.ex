defmodule CommaWeb.IMessageIntegration do
  @moduledoc """
  Comma product iMessage private-chat binding and ingress.
  Consume intent, retire routes, prepare disabled, commit, then activate.
  Two transports carry the same binding: the Willow relay and Photon lines.
  Events carry `"transport" => "photon"` for Photon.
  See docs/messaging-voice.md for authorization and transport boundaries.
  """

  require Logger

  alias Comma.{IMessageLinks, IMGuest, Workspaces}
  alias CommaWeb.IMGuestIntegration
  alias SalixIM.{IMessageRelay, PhotonDeliveryGuard, PhotonIMessage, ProviderConnects}
  alias SalixIM.Provider.IMessage

  @unbound_page_size 20
  @unbound_limit 5
  @unbound_skew_seconds 5 * 60

  def state(user, session, workspace_id) do
    with {:ok, workspace, link} <- IMessageLinks.get(user, session, workspace_id) do
      {:ok,
       %{
         "configured" => IMessageRelay.configured?() or PhotonIMessage.configured?(),
         "relay_configured" => IMessageRelay.configured?(),
         "photon_configured" => PhotonIMessage.configured?(),
         "shared_handle" => IMessageRelay.shared_handle(),
         "shared_identity" => IMessageRelay.shared_identity(),
         "workspace_id" => workspace["id"],
         "link" => IMessageLinks.public_link(link),
         "pending_claim" =>
           IMessageLinks.public_claim(IMessageLinks.get_active_claim(workspace_id)),
         "connection_active" => active?(workspace, link),
         "relay_online" => CommaWeb.IMessageRuntime.online?(),
         "photon_online" => CommaWeb.IMessagePhotonRuntime.online?()
       }}
    end
  end

  @doc """
  Starts a connection attempt. With a `handle` (phone number or Apple Account
  email), the attempt uses Photon: Comma gets the handle a line. The person then
  sends the code to that line from that handle.
  With `"transport" => "photon"` and no handle, a dedicated project opens an
  attempt that the first sender of the code answers. A shared project refuses it
  with `:imessage_handle_required`.
  Otherwise, the attempt is a relay claim command.
  """
  def start_connect(user, session, workspace_id, attrs \\ %{}, opts \\ [])

  def start_connect(user, session, workspace_id, %{"handle" => raw_handle}, opts) do
    with :ok <- require_configured("photon"),
         {:ok, _workspace, _link} <- IMessageLinks.get(user, session, workspace_id),
         handle when is_binary(handle) <- PhotonIMessage.normalize_handle(raw_handle),
         {:ok, line} <- PhotonIMessage.line_for(handle) do
      create_photon_claim(user, session, workspace_id, handle, line, opts)
    else
      nil -> {:error, :invalid_imessage_handle}
      {:error, {:photon, _status, _code}} -> {:error, :imessage_unavailable}
      other -> other
    end
  end

  def start_connect(user, session, workspace_id, %{"transport" => "photon"}, opts) do
    with :ok <- require_configured("photon"),
         {:ok, _workspace, _link} <- IMessageLinks.get(user, session, workspace_id),
         {:ok, line} <- PhotonIMessage.dedicated_line_for(workspace_id) do
      create_photon_claim(user, session, workspace_id, nil, line, opts)
    else
      {:error, {:photon, _status, _code}} -> {:error, :imessage_unavailable}
      other -> other
    end
  end

  def start_connect(user, session, workspace_id, _attrs, opts) do
    with :ok <- require_configured("relay"),
         {:ok, workspace, claim} <- IMessageLinks.create_claim(user, session, workspace_id) do
      capture_connect_started(user, workspace, claim, opts)
      {:ok, IMessageLinks.public_claim(claim)}
    end
  end

  defp create_photon_claim(user, session, workspace_id, handle, line, opts) do
    with {:ok, workspace, claim} <-
           IMessageLinks.create_claim(user, session, workspace_id, %{
             transport: "photon",
             sender_handle: handle,
             line_handle: line["line_handle"],
             assignment_id: line["assignment_id"]
           }) do
      capture_connect_started(user, workspace, claim, opts)
      {:ok, IMessageLinks.public_claim(claim)}
    end
  end

  defp capture_connect_started(user, workspace, claim, opts) do
    Comma.Analytics.capture(
      user["id"],
      "comma_integration_connect_started",
      "#{workspace["id"]}:imessage:#{claim.code}",
      %{
        "workspace_id" => workspace["id"],
        "integration" => "imessage",
        "initiator_kind" => Keyword.get(opts, :initiator_kind, "human")
      }
    )
  end

  def cancel_connect(user, session, workspace_id, attrs),
    do: IMessageLinks.cancel_attempt(user, session, workspace_id, attrs)

  def disconnect(user, session, workspace_id) do
    IMessageLinks.with_lifecycle_lock(fn ->
      with {:ok, workspace, link} <- IMessageLinks.get(user, session, workspace_id),
           :ok <- retire_link(link, workspace),
           {:ok, _workspace, removed?} <- IMessageLinks.delete(user, session, workspace_id) do
        release_photon_assignment(link)

        if removed? and link do
          Comma.Analytics.capture(
            user["id"],
            "comma_integration_disconnected",
            "#{workspace["id"]}:imessage:#{link.connect_id}",
            %{
              "workspace_id" => workspace["id"],
              "integration" => "imessage",
              "initiator_kind" => "human"
            }
          )
        end

        {:ok, %{"disconnected" => removed?}}
      end
    end)
  end

  # Frees the shared-line seat when no binding or open attempt uses the handle.
  # A failed release leaves the seat to the receiver's assignment reconcile.
  defp release_photon_assignment(%{transport: "photon", assignment_id: id, sender_handle: handle})
       when is_binary(id) do
    unless MapSet.member?(IMessageLinks.photon_handles_in_use(), handle) do
      case PhotonIMessage.release_assignment(id) do
        :ok -> :ok
        _ -> Logger.warning("Photon line assignment release failed; reconcile will retry")
      end
    end

    :ok
  end

  defp release_photon_assignment(_link), do: :ok

  @doc """
  Authenticates a Photon webhook delivery, logs asynchronous send failures,
  and wakes the Photon receiver for inbound messages.
  The delivery is a wake-up signal only: the receiver reads received Messages
  from the Photon API, so the payload grants nothing.
  """
  def photon_webhook(raw_body, id, timestamp, signature) do
    with :ok <- require_configured("photon"),
         :ok <- PhotonIMessage.verify_webhook(raw_body, id, timestamp, signature) do
      case PhotonIMessage.webhook_event(raw_body) do
        {:received, message} ->
          CommaWeb.IMessagePhotonRuntime.poke(message)

        {:failed, info} ->
          log_photon_message_failed(info)
          PhotonDeliveryGuard.record_failure(info)
          :ok

        {:accepted, info} ->
          log_photon_message_accepted(info)
          :ok

        {:delivered, info} ->
          log_photon_message_delivered(info)
          :ok

        :ignore ->
          raw_body
          |> PhotonIMessage.ignored_webhook_summary()
          |> log_photon_webhook_ignored()

          :ok
      end
    end
  end

  defp log_photon_message_failed(%{content_type: type} = info)
       when type in ["typing", "profile", "space.typing.update", "space.profile.share"] do
    Logger.info("imessage_photon_auxiliary_message_failed",
      message_id: info.message_id,
      space_id: info.space_id,
      content_type: info.content_type,
      failure_code: info.failure_code,
      failure_status: info[:failure_status]
    )
  end

  defp log_photon_message_failed(info) do
    Logger.warning("imessage_photon_message_failed",
      message_id: info.message_id,
      space_id: info.space_id,
      content_type: info.content_type,
      failure_code: info.failure_code,
      failure_status: info[:failure_status],
      failure_title: info[:failure_title],
      failure_detail: info[:failure_detail],
      failure_message: info.failure_message,
      message_transport: info.message_transport
    )
  end

  defp log_photon_message_accepted(info) do
    if info.space_kind != "group" and
         info.content_type not in [
           "typing",
           "profile",
           "space.typing.update",
           "space.profile.share"
         ] and
         info.message_transport in ["sms", "rcs", "relay_unknown"] do
      Logger.warning("imessage_photon_sms_downgrade",
        message_id: info.message_id,
        space_id: info.space_id,
        content_type: info.content_type,
        message_transport: info.message_transport,
        acceptance_code: info.acceptance_code
      )
    else
      Logger.info("imessage_photon_message_accepted_outcome",
        message_id: info.message_id,
        space_id: info.space_id,
        space_kind: info.space_kind,
        content_type: info.content_type,
        message_transport: info.message_transport,
        acceptance_code: info.acceptance_code
      )
    end
  end

  defp log_photon_message_delivered(info) do
    Logger.info("imessage_photon_message_delivered",
      message_id: info.message_id,
      space_id: info.space_id,
      space_kind: info.space_kind,
      content_type: info.content_type,
      message_transport: info.message_transport
    )
  end

  defp log_photon_webhook_ignored(%{event_type: "message.failed"} = info) do
    Logger.warning("imessage_photon_webhook_ignored",
      event_type: info[:event_type],
      platform: info[:platform],
      message_id: info[:message_id],
      space_id: info[:space_id],
      content_type: info[:content_type],
      message_status: info[:message_status],
      message_transport: info[:message_transport]
    )
  end

  defp log_photon_webhook_ignored(info) do
    Logger.info("imessage_photon_webhook_ignored",
      event_type: info[:event_type],
      platform: info[:platform],
      message_id: info[:message_id],
      space_id: info[:space_id],
      content_type: info[:content_type],
      message_status: info[:message_status],
      message_transport: info[:message_transport]
    )
  end

  def handle_event(%{"type" => "message", "message" => message} = event) when is_map(message) do
    transport = IMessage.transport(event)
    message = Map.put(message, "transport", transport)

    if transport == "photon" and Map.get(message, "is_group", false) == true do
      if PhotonIMessage.configured?() do
        if message["is_from_me"] != true and is_binary(message["chat_guid"]) and
             String.trim(message["chat_guid"]) != "" do
          record_photon_inbound(event, message)
        end

        CommaWeb.IMessageGroupReply.handle_inbound(event, message)
      end

      :ok
    else
      with :ok <- require_configured(transport), :ok <- private_message(message) do
        if transport == "photon", do: record_photon_inbound(event, message)

        case command(message) do
          {:connect, code} ->
            connect_message(message, code)

          :status ->
            status_message(message)

          :help ->
            guide(
              message,
              "Connect iMessage in Comma Settings → Channels, then send the connection command here. Command: bridgebot status. Manage or disconnect in Comma Settings → Channels."
            )

          :wrong_account ->
            reply(
              message,
              "This code is for a different iMessage account. Send it from the account you entered in Comma, or use another account in Comma Settings → Channels."
            )

          :message ->
            inbound_opts =
              if transport == "photon", do: [skip_delivery_guard_reset: true], else: []

            deliver(event, message, inbound_opts)
        end
      else
        {:error, :ignored} -> :ok
        other -> other
      end
    end
  end

  def handle_event(_event), do: :ok

  defp private_message(message) when is_map(message) do
    if Map.get(message, "is_group", false) == false and
         Enum.all?(~w(sender_handle chat_guid message_id), fn key ->
           is_binary(message[key]) and String.trim(message[key]) != ""
         end) and message["is_from_me"] != true,
       do: :ok,
       else: {:error, :ignored}
  end

  defp command(%{"text" => text} = message) when is_binary(text) do
    case String.split(String.trim(text), ~r/\s+/, parts: 4) do
      ["bridgebot", "connect", code] -> connect_command(message, code)
      ["bridgebot", "status"] -> :status
      ["bridgebot" | _] -> :help
      _ -> photon_code(message)
    end
  end

  defp command(_message), do: :message

  # A Photon attempt also accepts the bare code, but only from its handle, if it
  # names one.
  # The right code from another account is not an unbound sender: only someone
  # who started this attempt has the code, so this reply has no daily limit.
  defp photon_code(%{"transport" => "photon", "text" => text, "sender_handle" => sender}) do
    cond do
      IMessageLinks.photon_claim_code?(sender, text) -> {:connect, String.trim(text)}
      IMessageLinks.open_photon_code?(text) -> :wrong_account
      true -> :message
    end
  end

  defp photon_code(_message), do: :message

  # The command form follows the same account rule as the bare code.
  defp connect_command(%{"transport" => "photon", "sender_handle" => sender}, code) do
    if not IMessageLinks.photon_claim_code?(sender, code) and
         IMessageLinks.open_photon_code?(code),
       do: :wrong_account,
       else: {:connect, code}
  end

  defp connect_command(_message, code), do: {:connect, code}

  defp connect_message(message, code) do
    unbound_since = unbound_since(message)

    result =
      with {:ok, %{user: user, workspace: workspace, claim: claim}} <-
             IMessageLinks.take_claim(code, message["transport"], message["sender_handle"])
             |> connect_stage(:claim),
           {:ok, link} <- link_identity(user, workspace, message, claim) |> connect_stage(:link) do
        IMGuestIntegration.maybe_convert_displaced_guest(
          "imessage",
          message["sender_handle"],
          user
        )

        # A Router that started this attempt from the chat is waiting for it.
        CommaWeb.ChannelLinkTools.linked(workspace, "imessage", %{
          "sender_handle" => message["sender_handle"]
        })

        Comma.Analytics.capture(
          user["id"],
          "comma_integration_connected",
          "#{workspace["id"]}:imessage:#{link.connect_id}",
          %{
            "workspace_id" => workspace["id"],
            "integration" => "imessage",
            "initiator_kind" => "human"
          }
        )

        {:ok, link, claim.line_handle}
      end

    case result do
      {:ok, _link, line_handle} ->
        reply(message, welcome(message["transport"]))
        send_contact_card(message, line_handle)
        deliver_unbound(message, unbound_since)

      {:error, stage, reason} ->
        Logger.warning(
          "imessage_connect_failed transport=#{message["transport"]} stage=#{stage} reason=#{failure_reason(reason)}"
        )

        text =
          "Could not connect iMessage. Generate a new connection command in Comma Settings → Channels and try again."

        # Anyone can send an unknown code, so that reply keeps the daily limit.
        # An accepted code came from the person who started the attempt.
        if stage == :claim, do: guide(message, text), else: reply(message, text)
    end
  end

  # A Photon sender's guidance reply marks the start of its time with no
  # binding. Without one, its earlier Messages may have reached an Agent.
  defp unbound_since(%{"transport" => "photon", "sender_handle" => sender}),
    do: IMessageLinks.guidance_replied_at(sender)

  defp unbound_since(_message), do: nil

  # After a Photon connect, the Agent gets the person's latest Messages from
  # the time with no binding as one input. The guidance reply is written after
  # the Message that got it arrived, so the window starts a little earlier.
  defp deliver_unbound(_message, nil), do: :ok

  defp deliver_unbound(message, %DateTime{} = since) do
    case unbound_messages(message, DateTime.add(since, -@unbound_skew_seconds, :second)) do
      [] ->
        :ok

      events ->
        merged = CommaWeb.IMessagePhotonRuntime.merge(events)

        case deliver(merged, merged["message"], skip_delivery_guard_reset: true) do
          {:error, reason} ->
            Logger.warning("imessage_unbound_delivery_failed reason=#{failure_reason(reason)}")

          _delivered ->
            :ok
        end
    end

    :ok
  end

  # Newest first: the Messages after the code are not part of the window.
  # A list that does not show the code yet delivers nothing.
  defp unbound_messages(message, floor) do
    case PhotonIMessage.list_space_received(
           message["chat_guid"],
           message["agent_user_id"],
           @unbound_page_size
         ) do
      {:ok, items} ->
        items
        |> Enum.drop_while(&(&1["id"] != message["message_id"]))
        |> Enum.drop(1)
        |> Enum.flat_map(&unbound_event(&1, message, floor))
        |> Enum.take(@unbound_limit)
        |> Enum.reverse()

      {:error, reason} ->
        Logger.warning("imessage_unbound_list_failed reason=#{failure_reason(reason)}")
        []
    end
  end

  defp unbound_event(item, code_message, floor) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(item["createdAt"] || ""),
         false <- DateTime.before?(at, floor),
         {:ok, %{"message" => message} = event} <- PhotonIMessage.to_event(item),
         true <-
           message["sender_handle"] == code_message["sender_handle"] and
             message["chat_guid"] == code_message["chat_guid"] and
             private_message(message) == :ok and
             not String.starts_with?(String.trim(message["text"] || ""), "bridgebot") do
      [{item["id"], at, event}]
    else
      _ -> []
    end
  end

  defp connect_stage({:ok, _} = ok, _stage), do: ok
  defp connect_stage({:error, reason}, stage), do: {:error, stage, reason}
  defp connect_stage(other, stage), do: {:error, stage, other}

  defp failure_reason(reason) when is_atom(reason), do: reason
  defp failure_reason({reason, _detail}) when is_atom(reason), do: reason
  defp failure_reason(%{__struct__: module}), do: inspect(module)
  defp failure_reason(_reason), do: :unexpected

  # Only Photon sends files.
  defp welcome(transport) do
    can_do =
      if transport == "photon",
        do: "Send text or images, and Comma can reply with images, videos and files.",
        else: "Send text or images, and Comma can reply with images."

    "iMessage is connected to Comma.\nText Comma here like a teammate. " <> can_do
  end

  # iMessage shows a line by the name and photo in the person's own contacts.
  # The card lets them save the line as Comma with one tap.
  defp send_contact_card(%{"transport" => "photon"} = message, line_handle)
       when is_binary(line_handle) and line_handle != "" do
    card = contact_card(PhotonIMessage.identity(), line_handle)
    file = %{stream: [card], size: byte_size(card), filename: "Comma.vcf"}
    sender = message["agent_user_id"]
    space = message["chat_guid"]

    with {:ok, _sent} <- PhotonIMessage.send_file(sender, space, file) do
      _ =
        PhotonIMessage.send_text(
          sender,
          space,
          "Here's my contact card — save it and I'll show up as Comma instead of a number."
        )
    end

    :ok
  end

  defp send_contact_card(_message, _line_handle), do: :ok

  @contact_photo_path Path.expand("../../../comma_core/priv/email/prod.png", __DIR__)
  @external_resource @contact_photo_path
  @contact_photo File.read!(@contact_photo_path)

  defp contact_card(name, line_handle) do
    handle =
      if String.contains?(line_handle, "@"),
        do: "EMAIL;TYPE=INTERNET:" <> line_handle,
        else: "TEL;TYPE=CELL:" <> line_handle

    [
      "BEGIN:VCARD",
      "VERSION:3.0",
      "N:;" <> vcard_text(name) <> ";;;",
      "FN:" <> vcard_text(name),
      handle,
      fold("PHOTO;ENCODING=b;TYPE=PNG:" <> Base.encode64(@contact_photo)),
      "END:VCARD",
      ""
    ]
    |> Enum.join("\r\n")
  end

  defp vcard_text(text),
    do: String.replace(text, ["\\", ",", ";", "\n"], &("\\" <> if(&1 == "\n", do: "n", else: &1)))

  # vCard lines are at most 75 octets; a continuation line starts with a space.
  defp fold(line) when byte_size(line) <= 75, do: line

  defp fold(line) do
    <<head::binary-size(75), rest::binary>> = line
    head <> "\r\n " <> fold_rest(rest)
  end

  defp fold_rest(rest) when byte_size(rest) <= 74, do: rest

  defp fold_rest(rest) do
    <<head::binary-size(74), tail::binary>> = rest
    head <> "\r\n " <> fold_rest(tail)
  end

  defp link_identity(user, workspace, message, proof) do
    IMessageLinks.with_lifecycle_lock(fn ->
      with :ok <- IMessageLinks.validate_connection_attempt(user["id"], workspace["id"], proof),
           :ok <- retire_conflicting_sender(message["sender_handle"], workspace["id"]),
           :ok <- retire_link(IMessageLinks.get_link(workspace["id"]), workspace),
           {:ok, connect} <-
             ProviderConnects.ensure_managed_imessage_im_connect(
               workspace["salix_tenant_id"],
               workspace["default_group_id"],
               message
             ),
           {:ok, %{link: link}} <-
             IMessageLinks.put_link(
               user["id"],
               workspace["id"],
               Map.put(message, "assignment_id", proof.assignment_id),
               connect["connect_id"],
               proof
             ),
           :ok <-
             ProviderConnects.activate_managed_imessage_im_connect(
               workspace["salix_tenant_id"],
               workspace["default_group_id"],
               connect["connect_id"]
             ) do
        {:ok, link}
      end
    end)
  end

  defp retire_conflicting_sender(sender, target_workspace_id) do
    case IMessageLinks.get_link_by_sender(sender) do
      %{workspace_id: workspace_id} = link when workspace_id != target_workspace_id ->
        with {:ok, workspace} <- Workspaces.get(workspace_id), do: retire_link(link, workspace)

      _ ->
        :ok
    end
  end

  defp retire_link(nil, _workspace), do: :ok

  defp retire_link(link, workspace) do
    case ProviderConnects.delete_im_connect(
           workspace["salix_tenant_id"],
           workspace["default_group_id"],
           link.connect_id
         ) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      other -> other
    end
  end

  defp deliver(event, message, inbound_opts) do
    case IMessageLinks.resolve_sender(message["sender_handle"]) do
      {:ok, %{user: %{"kind" => "guest"}, workspace: workspace, link: link}} ->
        deliver_guest(event, message, workspace, link, inbound_opts)

      {:ok, %{workspace: workspace, link: link}} ->
        deliver_bound(event, message, workspace, link, inbound_opts)

      {:error, :imessage_not_linked} ->
        admit_or_guide_unbound(event, message, inbound_opts)
    end
  end

  defp record_photon_inbound(event, message) do
    PhotonDeliveryGuard.record_inbound(
      message["chat_guid"],
      inbound_ids: photon_inbound_guard_ids(event, message),
      created_at_ms: parse_inbound_created_at_ms(message),
      unanswered_only: message["message_transport"] == "sms"
    )
  end

  defp photon_inbound_guard_ids(event, message) do
    case message["latest_source_message_ids"] do
      ids when is_list(ids) and ids != [] ->
        ids

      _ ->
        case message["source_message_ids"] do
          ids when is_list(ids) and ids != [] ->
            ids

          _ ->
            [message["message_id"] || message["receipt_id"] || event["event_id"]]
        end
    end
  end

  defp parse_inbound_created_at_ms(message) do
    case message["latest_created_at"] || message["created_at"] do
      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp deliver_bound(event, message, workspace, link, inbound_opts) do
    case active_connect(workspace, link) do
      {:ok, connect} ->
        case IMessage.inbound(connect, event, inbound_opts) do
          {:ok, _} ->
            Comma.Analytics.capture(
              link.owner_user_id,
              "comma_channel_message_received",
              message["message_id"],
              %{
                "workspace_id" => workspace["id"],
                "integration" => "imessage",
                "initiator_kind" => "human"
              }
            )

          {:error, reason} when reason in [:not_found, :imessage_link_inconsistent] ->
            reply(message, "Reconnect iMessage in Comma Settings → Channels.")

          # Taken and dropped on purpose (a paused AI colleague's intake).
          {:error, {:ignored, _reason}} ->
            :ok

          other ->
            other
        end

      {:error, reason} when reason in [:not_found, :imessage_link_inconsistent] ->
        reply(message, "Reconnect iMessage in Comma Settings → Channels.")

      other ->
        other
    end
  end

  defp deliver_guest(event, message, workspace, link, inbound_opts) do
    sender = message["sender_handle"]
    text = message["text"] || ""
    explicit_lang = IMGuestIntegration.detect_language_from_text(text)

    case IMGuest.get_peer("imessage", sender) do
      nil ->
        guide(message, "Connect iMessage in Comma Settings → Channels to chat with Comma here.")

      peer ->
        lang = IMGuestIntegration.resolve_language(text, peer.locale, "en")

        if not IMGuest.existing_guest_allowed?("imessage") do
          CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "paused")
          reply(message, IMGuestIntegration.guest_unavailable_message(lang))
        else
          case IMGuest.check_budget(peer, workspace) do
            {:ok, _remaining} ->
              case IMGuest.check_inbound_guard("imessage", sender, text, locale: explicit_lang) do
                :ok ->
                  result =
                    case IMGuestIntegration.issue_claim_url("imessage", sender) do
                      {:ok, url} ->
                        deliver_bound(
                          event,
                          message,
                          workspace,
                          link,
                          Keyword.put(inbound_opts, :guest_signup_url, url)
                        )

                      {:error, _} ->
                        deliver_bound(event, message, workspace, link, inbound_opts)
                    end

                  CommaProduct.Telemetry.emit_im_guest_inbound(
                    "imessage",
                    if(result == :ok, do: "delivered", else: "error")
                  )

                  result

                {:error, :im_guest_rate_limited} ->
                  CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "rate_limited")
                  reply(message, IMGuestIntegration.guest_rate_limited_message(lang))

                {:error, :im_guest_message_too_long} ->
                  CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "too_long")
                  reply(message, IMGuestIntegration.guest_message_too_long_message(lang))

                {:error, reason} ->
                  CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "error")
                  {:error, reason}
              end

            {:error, :im_guest_credits_exhausted} ->
              CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "credits_exhausted")
              notify_guest_exhausted(message, sender, lang)

            {:error, :im_guest_already_converted} ->
              CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "already_converted")
              guide(message, "Reconnect iMessage in Comma Settings → Channels.")

            {:error, reason} ->
              CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "error")
              {:error, reason}
          end
        end
    end
  end

  defp admit_or_guide_unbound(event, %{"transport" => "photon"} = message, inbound_opts) do
    lang = IMGuestIntegration.resolve_language(message["text"], nil, "en")

    if IMGuest.enabled?("imessage") and PhotonIMessage.dedicated_mode?() do
      case ensure_imessage_guest_link(message, lang) do
        {:ok, %{workspace: workspace, link: link}} ->
          deliver_guest(event, message, workspace, link, inbound_opts)

        {:error, reason}
        when reason in [
               :im_guest_daily_limit,
               :im_guest_hourly_limit,
               :im_guest_daily_budget_exceeded
             ] ->
          guide(message, IMGuestIntegration.guest_unavailable_message(lang))

        {:error, reason}
        when reason in [
               :imessage_link_busy,
               :workspace_provisioning_busy,
               :workspace_provisioning_failed
             ] ->
          CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "busy")
          {:error, reason}

        {:error, reason} when reason in [:im_guest_already_converted, :im_guest_disabled] ->
          guide(
            message,
            "Connect iMessage in Comma Settings → Channels to chat with Comma here."
          )

        {:error, reason} ->
          CommaProduct.Telemetry.emit_im_guest_inbound("imessage", "error")

          Logger.warning("im_guest_admit_failed",
            event: "im_guest_admit_failed",
            provider: "imessage",
            reason_class: failure_reason(reason)
          )

          {:error, reason}
      end
    else
      guide(message, "Connect iMessage in Comma Settings → Channels to chat with Comma here.")
    end
  end

  defp admit_or_guide_unbound(_event, message, _inbound_opts) do
    guide(message, "Connect iMessage in Comma Settings → Channels to chat with Comma here.")
  end

  defp ensure_imessage_guest_link(message, lang) do
    sender = message["sender_handle"]

    attrs = %{
      "transport" => "photon",
      "chat_guid" => message["chat_guid"],
      "agent_user_id" => message["agent_user_id"],
      "peer_label" => message["sender_display_name"],
      "locale" => lang
    }

    with {:ok, %{user: user, workspace: workspace}} <-
           IMGuest.admit_or_get_peer("imessage", sender, attrs) do
      IMGuestIntegration.with_provider_lock("imessage", fn ->
        case IMessageLinks.resolve_sender(sender) do
          {:ok, %{workspace: existing_ws, link: link}} ->
            {:ok, %{workspace: existing_ws, link: link}}

          {:error, :imessage_not_linked} ->
            with :ok <- retire_link(IMessageLinks.get_link(workspace["id"]), workspace),
                 {:ok, connect} <-
                   ProviderConnects.ensure_managed_imessage_im_connect(
                     workspace["salix_tenant_id"],
                     workspace["default_group_id"],
                     message
                   ),
                 {:ok, %{link: link}} <-
                   IMessageLinks.put_managed_link(
                     user["id"],
                     workspace["id"],
                     message,
                     connect["connect_id"]
                   ),
                 :ok <-
                   ProviderConnects.activate_managed_imessage_im_connect(
                     workspace["salix_tenant_id"],
                     workspace["default_group_id"],
                     connect["connect_id"]
                   ) do
              {:ok, %{workspace: workspace, link: link}}
            end
        end
      end)
    end
  end

  defp notify_guest_exhausted(message, sender, lang) do
    if IMGuest.take_exhausted_notice?("imessage", sender) do
      case IMGuestIntegration.issue_claim_url("imessage", sender) do
        {:ok, url} ->
          reply(message, IMGuestIntegration.exhausted_message("imessage", url, lang))

        {:error, _} ->
          guide(message, "Connect iMessage in Comma Settings → Channels to chat with Comma here.")
      end
    else
      :ok
    end
  end

  defp status_message(message) do
    case IMessageLinks.resolve_sender(message["sender_handle"]) do
      {:ok, %{user: %{"kind" => "guest"}, workspace: workspace}} ->
        sender = message["sender_handle"]

        with peer when not is_nil(peer) <- IMGuest.get_peer("imessage", sender),
             {:ok, url} <- IMGuestIntegration.issue_claim_url("imessage", sender) do
          lang = IMGuestIntegration.resolve_language(message["text"], peer.locale, "en")

          remaining =
            case IMGuest.check_budget(peer, workspace) do
              {:ok, value} -> value
              {:error, :im_guest_credits_exhausted} -> 0
              _ -> 0
            end

          reply(
            message,
            IMGuestIntegration.guest_status_message("imessage", remaining, url, lang)
          )
        else
          _ -> guide(message, "This private chat is not connected to Comma.")
        end

      {:ok, %{workspace: workspace, link: link}} ->
        if link.chat_guid == message["chat_guid"] and active?(workspace, link),
          do: reply(message, "iMessage is connected to Comma."),
          else: reply(message, "Reconnect iMessage in Comma Settings → Channels.")

      _ ->
        guide(message, "This private chat is not connected to Comma.")
    end
  end

  defp active?(_workspace, nil), do: false
  defp active?(workspace, link), do: match?({:ok, _}, active_connect(workspace, link))

  @doc false
  def active_connect(workspace, link) do
    with {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             workspace["default_group_id"],
             link.connect_id,
             "imessage"
           ),
         true <-
           IMessage.current_transport?(connect) and
             IMessage.transport(connect) == link.transport and
             connect["tenant_id"] == workspace["salix_tenant_id"] and
             connect["managed_peer_id"] == link.sender_handle and
             connect["managed_chat_id"] == link.chat_guid do
      {:ok, connect}
    else
      false -> {:error, :imessage_link_inconsistent}
      other -> other
    end
  end

  # A reply to a Photon sender with no binding. Anyone can reach a dedicated line.
  defp guide(%{"transport" => "photon", "sender_handle" => sender} = message, text) do
    if IMessageLinks.get_link_by_sender(sender) || IMessageLinks.take_guidance_reply(sender),
      do: reply(message, text),
      else: :ok
  end

  defp guide(message, text), do: reply(message, text)

  # Command acknowledgments are best effort, as in Telegram; replay must not
  # execute a successfully consumed binding command a second time.
  defp reply(%{"transport" => "photon"} = message, text) do
    _ = PhotonIMessage.send_text(message["agent_user_id"], message["chat_guid"], text)
    :ok
  end

  defp reply(message, text) do
    _ = IMessageRelay.send_text(message["sender_handle"], message["chat_guid"], text)
    :ok
  end

  defp require_configured("photon"),
    do: if(PhotonIMessage.configured?(), do: :ok, else: {:error, :imessage_unavailable})

  defp require_configured(_relay),
    do: if(IMessageRelay.configured?(), do: :ok, else: {:error, :imessage_unavailable})
end
