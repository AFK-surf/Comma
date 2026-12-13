defmodule CommaWeb.IMGuestIntegration do
  @moduledoc """
  Product orchestration for IM guest preview links, localized guidance copy,
  and one-click Magic Link conversion from an unbound iMessage or Telegram
  guest into a registered Comma account.
  """

  import Plug.Conn
  require Logger

  alias Comma.Auth.OneTimeCredentials
  alias Comma.{IMessageLinks, IMGuest, TelegramLinks, WorkspaceBootstrap, Workspaces}
  alias CommaWeb.TelegramBot
  alias SalixIM.{IMessageRelay, PhotonIMessage, ProviderConnects}

  @public_prefix "/v1/comma/public/im-guest/"
  @turnstile_action "im_guest_telegram_entry"
  @turnstile_cdata "im_guest_tg_entry"
  @entry_ip_request_limit 20
  @entry_ip_window_seconds 900
  @lock_retries 5
  @lock_retry_sleep_ms 80

  @doc "True for unauthenticated IM guest preview & landing-page entry routes."
  def public_path?(path) when is_binary(path), do: String.starts_with?(path, @public_prefix)
  def public_path?(_path), do: false

  @doc """
  Public CORS for unauthenticated IM guest routes (GET preview and POST
  landing-page Telegram entry). Never uses cookies or credentials.
  """
  def put_public_cors(%Plug.Conn{method: "OPTIONS"} = conn) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-methods", "GET,POST,OPTIONS")
    |> put_resp_header("access-control-allow-headers", "content-type")
    |> put_resp_header("access-control-max-age", "600")
    |> send_resp(204, "")
    |> halt()
  end

  def put_public_cors(conn), do: put_resp_header(conn, "access-control-allow-origin", "*")

  def web_origin do
    (SystemsRuntime.get_env(:comma_web, :web_cookie_origin) || "https://app.comma.surf")
    |> String.trim_trailing("/")
  end

  def claim_url(token) when is_binary(token), do: web_origin() <> "/im-claim/" <> token

  def issue_claim_url(provider, peer_id) do
    with {:ok, %{"token" => token}} <- IMGuest.issue_claim_token(provider, peer_id) do
      {:ok, claim_url(token)}
    end
  end

  def preview_claim(token) do
    case IMGuest.preview_claim(token) do
      {:ok, %{"provider" => provider} = preview} ->
        CommaProduct.Telemetry.emit_im_guest_claim(provider, "preview", "ok")
        {:ok, preview}

      {:error, reason} ->
        CommaProduct.Telemetry.emit_im_guest_claim("unknown", "preview", "invalid")
        {:error, reason}
    end
  end

  @doc """
  Issues a single-use Telegram `/start g_<token>` deep link for the To C landing
  page after enforcing an IP rate limit and fail-closed Cloudflare Turnstile
  verification with server-owned action/cdata and an allowlisted origin.
  """
  def issue_telegram_entry(attrs, context \\ %{}) when is_map(attrs) do
    result =
      with true <- IMGuest.enabled?("telegram") || {:error, :im_guest_unavailable},
           true <- TelegramBot.configured?() || {:error, :telegram_unavailable},
           bot_username when is_binary(bot_username) and bot_username != "" <-
             TelegramBot.bot_username() || {:error, :telegram_unavailable},
           :ok <- check_entry_ip_rate_limit(context["remote_ip"]),
           :ok <- verify_entry_proof(attrs, context),
           {:ok, %{"token" => token, "expires_at" => expires_at}} <-
             IMGuest.issue_telegram_entry_token() do
        {:ok,
         %{
           "token" => token,
           "telegram_url" => "https://t.me/#{bot_username}?start=#{token}",
           "expires_at" => expires_at
         }}
      end

    outcome =
      case result do
        {:ok, _} -> "ok"
        {:error, :rate_limited, _} -> "rate_limited"
        {:error, :captcha_rejected} -> "captcha_rejected"
        {:error, :captcha_unavailable} -> "captcha_unavailable"
        {:error, :im_guest_unavailable} -> "disabled"
        {:error, :telegram_unavailable} -> "telegram_unavailable"
        _ -> "error"
      end

    CommaProduct.Telemetry.emit_im_guest_entry(outcome)

    Logger.info("im_guest_entry",
      event: "im_guest_entry",
      provider: "telegram",
      outcome: outcome
    )

    result
  end

  defp check_entry_ip_rate_limit(remote_ip) do
    peer =
      case remote_ip do
        ip when is_binary(ip) and ip != "" -> ip
        _ -> "unknown"
      end

    case OneTimeCredentials.issue("im_tg_entry", %{}, 60, peer,
           ip_request_limit: @entry_ip_request_limit,
           ip_request_window_seconds: @entry_ip_window_seconds
         ) do
      {:ok, _} -> :ok
      {:error, :rate_limited, retry_after} -> {:error, :rate_limited, retry_after}
      {:error, _reason} -> {:error, :im_guest_unavailable}
    end
  end

  defp verify_entry_proof(attrs, context) do
    if Comma.Auth.Abuse.Turnstile.configured?() do
      with {:ok, api_origin} <- resolve_entry_turnstile_origin(context),
           token when is_binary(token) and token != "" <-
             attrs["turnstile_token"] || {:error, :captcha_rejected} do
        challenge = %{"id" => @turnstile_cdata, "action" => @turnstile_action}

        Comma.Auth.Abuse.Turnstile.verify(token, challenge, %{
          "remote_ip" => context["remote_ip"],
          "api_origin" => api_origin
        })
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :captcha_rejected}
      end
    else
      {:error, :captcha_unavailable}
    end
  end

  defp resolve_entry_turnstile_origin(context) do
    allowed = allowed_entry_origins()
    origin = normalize_origin(context["origin"] || context["api_origin"])

    cond do
      is_nil(origin) ->
        {:ok, web_origin()}

      origin in allowed ->
        {:ok, origin}

      true ->
        {:error, :captcha_rejected}
    end
  end

  defp allowed_entry_origins do
    web = web_origin()
    configured = SystemsRuntime.get_env(:comma_web, :im_guest_entry_origins, [])
    web_allowed = SystemsRuntime.get_env(:comma_web, :allowed_origins, [])

    apex_origins =
      case URI.parse(web) do
        %URI{scheme: scheme, host: host}
        when is_binary(scheme) and is_binary(host) ->
          if String.ends_with?(host, ".comma.surf") or host == "comma.surf" do
            ["#{scheme}://comma.surf", "#{scheme}://www.comma.surf"]
          else
            []
          end

        _ ->
          []
      end

    ([web] ++ List.wrap(configured) ++ List.wrap(web_allowed) ++ apex_origins)
    |> Enum.map(&normalize_origin/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp normalize_origin(origin) when is_binary(origin) do
    trimmed = origin |> String.trim() |> String.trim_trailing("/")
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_origin(_), do: nil

  @doc """
  Redeems a Magic Link claim for an authenticated registered Comma User:
  1. Resolves the target registered Workspace (default Workspace if omitted).
  2. Acquires the provider's channel lifecycle lock so concurrent redemptions
     and workspace bindings cannot interleave.
  3. Inside the lock: re-validates the claim token, checks `replace_existing`,
     rebinds the iMessage / Telegram channel to the registered Workspace, and
     atomically marks the peer converted + enqueues `Comma.Workers.GuestImport`.
  4. Sends a confirmation message on iMessage / Telegram.
  """
  def redeem_claim(_user, %{"restricted" => true}, _attrs) do
    CommaProduct.Telemetry.emit_im_guest_claim("unknown", "redeem", "forbidden")
    {:error, :forbidden}
  end

  def redeem_claim(%{"kind" => "guest"}, _session, _attrs) do
    CommaProduct.Telemetry.emit_im_guest_claim("unknown", "redeem", "forbidden")
    {:error, :guest_forbidden}
  end

  def redeem_claim(user, session, attrs) when is_map(user) and is_map(attrs) do
    token = attrs["token"]
    replace_existing? = attrs["replace_existing"] == true

    case IMGuest.resolve_claim_for_redemption(token, user) do
      {:already_redeemed, peer, import_view} ->
        CommaProduct.Telemetry.emit_im_guest_claim(peer.provider, "redeem", "already_redeemed")
        {:ok, already_redeemed_response(peer, user, import_view)}

      {:ok, %{peer: %{provider: provider}}} ->
        with {:ok, workspace} <- target_workspace(user, session, attrs["workspace_id"]) do
          with_provider_lock(provider, fn ->
            case IMGuest.resolve_claim_for_redemption(token, user) do
              {:already_redeemed, peer, import_view} ->
                {:ok, {:already_redeemed, peer, import_view}}

              {:ok, %{peer: peer}} ->
                with {:ok, replaced_existing?} <-
                       check_replace_existing(peer, workspace, replace_existing?),
                     {:ok, link_view, notify_ctx} <-
                       rebind_guest_channel_locked(peer, user, workspace),
                     {:ok, import_view} <-
                       IMGuest.complete_conversion(peer.provider, peer.peer_id, user) do
                  {:ok,
                   {:converted, peer, workspace, link_view, notify_ctx, import_view,
                    replaced_existing?}}
                end

              {:error, reason} ->
                {:error, reason}
            end
          end)
          |> case do
            {:ok, {:already_redeemed, peer, import_view}} ->
              CommaProduct.Telemetry.emit_im_guest_claim(
                peer.provider,
                "redeem",
                "already_redeemed"
              )

              {:ok, already_redeemed_response(peer, user, import_view)}

            {:ok,
             {:converted, peer, workspace, link_view, notify_ctx, import_view, replaced_existing?}} ->
              notify_converted(peer.provider, notify_ctx, workspace["name"], peer.locale || "en")

              CommaProduct.Telemetry.emit_im_guest_claim(peer.provider, "redeem", "converted")

              Logger.info("im_guest_claim",
                event: "im_guest_claim",
                provider: peer.provider,
                kind: "redeem",
                outcome: "converted",
                entry_verified: peer.entry_verified == true,
                replaced_existing: replaced_existing?
              )

              Comma.Analytics.capture(
                user["id"],
                "comma_integration_connected",
                "#{workspace["id"]}:#{peer.provider}:#{link_view["connection_id"]}",
                %{
                  "workspace_id" => workspace["id"],
                  "integration" => peer.provider,
                  "initiator_kind" => "human",
                  "source" => "im_guest_claim",
                  "entry_verified" => peer.entry_verified == true,
                  "replaced_existing" => replaced_existing?
                }
              )

              {:ok,
               %{
                 "provider" => peer.provider,
                 "workspace_id" => workspace["id"],
                 "import" => import_view,
                 "link" => link_view,
                 "already_redeemed" => false,
                 "return_url" => provider_return_url(peer)
               }}

            {:error, reason} ->
              record_redeem_error(provider, reason)
              {:error, reason}
          end
        else
          {:error, reason} ->
            record_redeem_error(provider, reason)
            {:error, reason}
        end

      {:error, reason} ->
        record_redeem_error("unknown", reason)
        {:error, reason}
    end
  end

  def redeem_claim(_user, _session, _attrs) do
    CommaProduct.Telemetry.emit_im_guest_claim("unknown", "redeem", "invalid")
    {:error, :im_guest_claim_invalid}
  end

  @doc """
  Completes IM guest conversion + history import when an existing IM guest
  peer links via Settings code (iMessage) or Telegram OIDC.
  """
  def maybe_convert_displaced_guest(provider, peer_id, registered_user)
      when provider in ~w(imessage telegram) and is_binary(peer_id) and is_map(registered_user) do
    if registered_user["kind"] == "guest" do
      :ok
    else
      case IMGuest.get_peer(provider, peer_id) do
        %{converted_user_id: nil} = peer ->
          case IMGuest.complete_conversion(provider, peer_id, registered_user) do
            {:ok, import_view} ->
              CommaProduct.Telemetry.emit_im_guest_claim(provider, "displaced", "converted")

              Logger.info("im_guest_claim",
                event: "im_guest_claim",
                provider: provider,
                kind: "displaced",
                outcome: "converted",
                entry_verified: peer.entry_verified == true
              )

              source_id =
                "im_guest_displaced:#{provider}:#{import_view["import_id"] || peer.guest_user_id}"

              Comma.Analytics.capture(
                registered_user["id"],
                "comma_integration_connected",
                source_id,
                %{
                  "integration" => provider,
                  "initiator_kind" => "human",
                  "source" => "im_guest_displaced",
                  "entry_verified" => peer.entry_verified == true,
                  "replaced_existing" => false
                }
              )

              :ok

            {:error, reason} ->
              CommaProduct.Telemetry.emit_im_guest_claim(provider, "displaced", "error")

              Logger.warning("im_guest_claim",
                event: "im_guest_claim",
                provider: provider,
                kind: "displaced",
                outcome: "error",
                reason_class: classify_error_reason(reason)
              )

              :ok
          end

        _other ->
          :ok
      end
    end
  end

  def maybe_convert_displaced_guest(_provider, _peer_id, _user), do: :ok

  ## Localized IM guest messages

  @doc """
  Detects explicit language (`"zh"` or `"en"`) from message text. Returns `nil`
  for emoji/number/punctuation-only messages so they never overwrite a peer's
  remembered language.
  """
  def detect_language_from_text(text) when is_binary(text) do
    cond do
      Regex.match?(~r/[\x{4E00}-\x{9FFF}]/u, text) -> "zh"
      Regex.match?(~r/[A-Za-z]/, text) -> "en"
      true -> nil
    end
  end

  def detect_language_from_text(_text), do: nil

  def resolve_language(text, peer_locale \\ nil, fallback_locale \\ "en") do
    detect_language_from_text(text) ||
      normalize_lang(peer_locale) ||
      normalize_lang(fallback_locale) ||
      "en"
  end

  def exhausted_message(_provider, url, lang) do
    if lang == "zh" do
      "先聊到这里啦，免费注册一个 Comma 账号就能继续：\n#{url}"
    else
      "You've reached the preview limit — create a free Comma account to keep chatting:\n#{url}"
    end
  end

  def guest_welcome_message(_provider, lang) do
    if lang == "zh" do
      "嗨，我是 Comma。我可以帮你调研信息、起草回复，并在后台持续跟进任务——直接告诉我你想处理什么就行。\n\n随时连接你的邮箱和日历后，我就能帮你主动跟进收件箱和日程。"
    else
      "Hey, I'm Comma — I can research topics, draft replies, and handle tasks in the background. Just tell me what's on your plate.\n\nConnect your email and calendar anytime so I can stay ahead of your inbox and schedule."
    end
  end

  def guest_status_message(_provider, remaining_credits, url, lang) do
    exhausted? = is_integer(remaining_credits) and remaining_credits <= 0

    cond do
      exhausted? ->
        exhausted_message(nil, url, lang)

      lang == "zh" ->
        "还没登录 Comma 账号，点这里免费创建：\n#{url}"

      true ->
        "Not signed in to Comma yet — create a free account here:\n#{url}"
    end
  end

  def guest_requires_account_message(_feature, url, lang) do
    if lang == "zh" do
      "用这个功能需要先注册一个免费 Comma 账号：\n#{url}"
    else
      "This needs a Comma account — sign up free here:\n#{url}"
    end
  end

  def guest_link_message(url, lang) do
    if lang == "zh" do
      "点这里登录或创建 Comma 账号：\n#{url}"
    else
      "Sign in or create your Comma account here:\n#{url}"
    end
  end

  def converted_message(_provider, _workspace_name, lang \\ "en") do
    if lang == "zh" do
      "已连上 Comma，可以继续聊了。"
    else
      "Connected to Comma — you're all set."
    end
  end

  def guest_rate_limited_message(lang) do
    if lang == "zh" do
      "发得有点快，稍等一下再试。"
    else
      "You're sending messages a bit fast — please wait a moment."
    end
  end

  def guest_message_too_long_message(lang) do
    if lang == "zh" do
      "这条消息有点长，拆短一点发我吧。"
    else
      "That message is a bit too long — try sending a shorter one."
    end
  end

  def guest_unavailable_message(lang) do
    origin = web_origin()

    if lang == "zh" do
      "当前免登录体验名额已满，免费创建 Comma 账号即可直接聊：\n#{origin}"
    else
      "Preview spots are full right now — create a free Comma account to chat here:\n#{origin}"
    end
  end

  def telegram_entry_required_message(lang) do
    origin = web_origin()

    if lang == "zh" do
      "请从 Comma 官网入口开始聊天，或先登录账号：\n#{origin}"
    else
      "Start from the Comma website or sign in to chat here:\n#{origin}"
    end
  end

  @doc "Retries a non-blocking channel lifecycle lock briefly to absorb short spikes."
  def with_provider_lock(provider, fun, attempts_left \\ @lock_retries)

  def with_provider_lock("imessage", fun, attempts_left) do
    case IMessageLinks.with_lifecycle_lock(fun) do
      {:error, :imessage_link_busy} when attempts_left > 0 ->
        SystemsRuntime.Proc.sleep(@lock_retry_sleep_ms)
        with_provider_lock("imessage", fun, attempts_left - 1)

      other ->
        other
    end
  end

  def with_provider_lock("telegram", fun, attempts_left) do
    case TelegramLinks.with_lifecycle_lock(fun) do
      {:error, :telegram_link_busy} when attempts_left > 0 ->
        SystemsRuntime.Proc.sleep(@lock_retry_sleep_ms)
        with_provider_lock("telegram", fun, attempts_left - 1)

      other ->
        other
    end
  end

  ## Internals

  defp normalize_lang("zh" <> _), do: "zh"
  defp normalize_lang("en" <> _), do: "en"
  defp normalize_lang(_), do: nil

  defp target_workspace(user, session, workspace_id)
       when is_binary(workspace_id) and workspace_id != "" do
    with {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id) do
      if workspace["kind"] == "guest" do
        {:error, :guest_forbidden}
      else
        {:ok, workspace}
      end
    end
  end

  defp target_workspace(user, _session, _workspace_id) do
    case WorkspaceBootstrap.ensure_default(user["id"]) do
      {:ok, %{"status" => "ready", "workspace" => %{"id" => id}}} -> Workspaces.get(id)
      {:ok, %{"status" => "provisioning"}} -> {:error, :workspace_provisioning}
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_replace_existing(%{provider: "imessage", peer_id: peer_id}, workspace, replace?) do
    case IMessageLinks.get_link(workspace["id"]) do
      nil -> {:ok, false}
      %{sender_handle: ^peer_id} -> {:ok, false}
      _other when replace? -> {:ok, true}
      _other -> {:error, {:channel_already_linked, "imessage"}}
    end
  end

  defp check_replace_existing(%{provider: "telegram", peer_id: peer_id}, workspace, replace?) do
    case TelegramLinks.get_link(workspace["id"]) do
      nil -> {:ok, false}
      %{telegram_user_id: ^peer_id} -> {:ok, false}
      _other when replace? -> {:ok, true}
      _other -> {:error, {:channel_already_linked, "telegram"}}
    end
  end

  defp record_redeem_error(provider, reason) do
    outcome =
      case reason do
        {:channel_already_linked, _} -> "conflict"
        :workspace_provisioning -> "provisioning"
        r when r in [:imessage_link_busy, :telegram_link_busy] -> "busy"
        :im_guest_claim_invalid -> "invalid"
        r when r in [:forbidden, :guest_forbidden] -> "forbidden"
        _ -> "error"
      end

    CommaProduct.Telemetry.emit_im_guest_claim(provider, "redeem", outcome)

    Logger.info("im_guest_claim",
      event: "im_guest_claim",
      provider: provider,
      kind: "redeem",
      outcome: outcome,
      reason_class: classify_error_reason(reason)
    )
  end

  defp classify_error_reason({tag, _}) when is_atom(tag), do: Atom.to_string(tag)
  defp classify_error_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp classify_error_reason(_), do: "other"

  defp rebind_guest_channel_locked(%{provider: "imessage"} = peer, user, workspace) do
    guest_link = IMessageLinks.get_link_by_sender(peer.peer_id)

    with {:ok, guest_ws} <- Workspaces.get(peer.guest_workspace_id),
         {:ok, connect_attrs} <- imessage_rebind_attrs(peer, guest_ws, guest_link),
         :ok <- retire_imessage_link(guest_link, guest_ws),
         :ok <- retire_imessage_link(IMessageLinks.get_link(workspace["id"]), workspace),
         {:ok, connect} <-
           ProviderConnects.ensure_managed_imessage_im_connect(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             connect_attrs
           ),
         {:ok, %{link: link}} <-
           IMessageLinks.put_managed_link(
             user["id"],
             workspace["id"],
             connect_attrs,
             connect["connect_id"]
           ),
         :ok <-
           ProviderConnects.activate_managed_imessage_im_connect(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             connect["connect_id"]
           ) do
      {:ok, IMessageLinks.public_link(link),
       %{
         "transport" => connect_attrs["transport"],
         "sender_handle" => connect_attrs["sender_handle"],
         "chat_guid" => connect_attrs["chat_guid"],
         "agent_user_id" => connect_attrs["agent_user_id"]
       }}
    end
  end

  defp rebind_guest_channel_locked(%{provider: "telegram"} = peer, user, workspace) do
    guest_link = TelegramLinks.get_link_by_sender(peer.peer_id)

    identity = %{
      "id" => peer.peer_id,
      "username" => peer.peer_label || (guest_link && guest_link.telegram_username)
    }

    with {:ok, guest_ws} <- Workspaces.get(peer.guest_workspace_id),
         :ok <- retire_telegram_link(guest_link, guest_ws),
         :ok <- retire_telegram_link(TelegramLinks.get_link(workspace["id"]), workspace),
         {:ok, connect} <-
           ProviderConnects.ensure_managed_telegram_im_connect(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             %{
               "bot_token" => TelegramBot.bot_token(),
               "telegram_user_id" => peer.peer_id
             }
           ),
         {:ok, %{link: link}} <-
           TelegramLinks.put_managed_link(
             user["id"],
             workspace["id"],
             identity,
             connect["connect_id"]
           ),
         :ok <-
           ProviderConnects.activate_managed_telegram_im_connect(
             workspace["salix_tenant_id"],
             workspace["default_group_id"],
             connect["connect_id"]
           ) do
      {:ok, TelegramLinks.public_link(link), %{"telegram_user_id" => peer.peer_id}}
    end
  end

  defp imessage_rebind_attrs(peer, guest_ws, guest_link) do
    chat_guid = (guest_link && guest_link.chat_guid) || peer.chat_guid
    transport = (guest_link && guest_link.transport) || peer.transport || "photon"

    agent_user_id =
      with %{connect_id: connect_id} when is_binary(connect_id) <- guest_link,
           {:ok, rec} <-
             ProviderConnects.fetch_im_connect(guest_ws["default_group_id"], connect_id),
           bot_id when is_binary(bot_id) and bot_id != "" <- rec["bot_user_id"] do
        bot_id
      else
        _ -> peer.agent_user_id
      end

    cond do
      not is_binary(chat_guid) or chat_guid == "" ->
        {:error, :imessage_unavailable}

      transport == "photon" and (not is_binary(agent_user_id) or agent_user_id == "") ->
        {:error, :imessage_unavailable}

      true ->
        {:ok,
         %{
           "transport" => transport,
           "sender_handle" => peer.peer_id,
           "sender_display_name" => peer.peer_label || (guest_link && guest_link.sender_label),
           "chat_guid" => chat_guid,
           "agent_user_id" => agent_user_id
         }}
    end
  end

  defp retire_imessage_link(nil, _workspace), do: :ok

  defp retire_imessage_link(link, workspace) do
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

  defp retire_telegram_link(nil, _workspace), do: :ok

  defp retire_telegram_link(link, workspace) do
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

  defp notify_converted("imessage", %{"transport" => "photon"} = ctx, workspace_name, lang) do
    _ =
      PhotonIMessage.send_text(
        ctx["agent_user_id"],
        ctx["chat_guid"],
        converted_message("imessage", workspace_name, lang)
      )

    :ok
  end

  defp notify_converted("telegram", %{"telegram_user_id" => chat_id}, workspace_name, lang) do
    _ = TelegramBot.send_message(chat_id, converted_message("telegram", workspace_name, lang))
    :ok
  end

  defp notify_converted(_provider, _ctx, _workspace_name, _lang), do: :ok

  defp already_redeemed_response(peer, %{"id" => user_id}, import_view) do
    {workspace_id, link_view} =
      case peer.provider do
        "imessage" ->
          case IMessageLinks.get_link_by_sender(peer.peer_id) do
            %{owner_user_id: ^user_id} = link ->
              {link.workspace_id, IMessageLinks.public_link(link)}

            _ ->
              {nil, nil}
          end

        "telegram" ->
          case TelegramLinks.get_link_by_sender(peer.peer_id) do
            %{owner_user_id: ^user_id} = link ->
              {link.workspace_id, TelegramLinks.public_link(link)}

            _ ->
              {nil, nil}
          end
      end

    %{
      "provider" => peer.provider,
      "workspace_id" => workspace_id,
      "import" => import_view,
      "link" => link_view,
      "already_redeemed" => true,
      "return_url" => provider_return_url(peer)
    }
  end

  defp provider_return_url(%{provider: "telegram"}) do
    case TelegramBot.bot_username() do
      username when is_binary(username) and username != "" -> "https://t.me/#{username}"
      _ -> nil
    end
  end

  defp provider_return_url(%{provider: "imessage", peer_id: peer_id, transport: transport}) do
    line =
      cond do
        transport != "relay" and PhotonIMessage.configured?() ->
          case PhotonIMessage.dedicated_line_for(peer_id) do
            {:ok, %{"line_handle" => handle}} when is_binary(handle) and handle != "" -> handle
            _ -> nil
          end

        IMessageRelay.configured?() ->
          IMessageRelay.shared_handle()

        true ->
          nil
      end

    case PhotonIMessage.normalize_handle(line) do
      normalized when is_binary(normalized) and normalized != "" -> "sms:" <> normalized
      _ -> nil
    end
  end

  defp provider_return_url(_peer), do: nil
end
