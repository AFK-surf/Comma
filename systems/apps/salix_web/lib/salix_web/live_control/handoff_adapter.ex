defmodule SalixWeb.LiveControl.HandoffAdapter do
  @behaviour SalixVoice.LiveControl.HandoffPort
  alias Salix.Control.{GroupApiKeys, Groups}
  alias SalixIM.ProviderConnects
  alias SalixVoice.LiveControl.HandoffPort

  @impl true
  def delegate(s, req) do
    with {:ok, key} <- GroupApiKeys.current_voice_key(s.group_id, s.tenant_id, s.key_id),
         {:ok, group} <- Groups.get(s.group_id, s.tenant_id),
         false <- group["operator"] == true,
         device when is_binary(device) <- s[:device_id],
         false <- String.trim(device) == "",
         false <-
           Enum.any?([device, req.command_id], &(&1 =~ ~r/[\p{Cc}\p{Zl}\p{Zp}]|bearer\s+\S+/iu)),
         false <- Enum.any?([device, req.command_id, req.text], &HandoffPort.sensitive?/1),
         {:ok, connect} <- ProviderConnects.ensure_voice_im_connect(s.tenant_id, s.group_id) do
      source = "im_provider:live_control:#{s.session_id}:#{req.command_id}"

      meta = %{
        "provider" => "voice",
        "connect_id" => connect["connect_id"],
        "chat_id" => s.session_id,
        "chat_type" => "private",
        "from_user_id" => "api_key:" <> s.key_id,
        "from_username" => key["name"] || s.key_id,
        "api_key_id" => s.key_id,
        "api_key_name" => key["name"],
        "api_key_principal" => GroupApiKeys.principal(key),
        "source_actor_type" => "provider_system",
        "voice_carrier" => "websocket",
        "voice_caller_kind" => "api_key",
        "voice_text_only" => true,
        "voice_cua_mode" => true,
        "voice_cua_device_id" => s.device_id,
        "voice_local_device_id" => s.device_id,
        "message_id" => req.command_id,
        "event_type" => "voice.delegation",
        "event_id" => req.command_id,
        "source_sent_at_ms" => SystemsClock.system_time(:millisecond)
      }

      ingress = SystemsRuntime.get_env(:salix_voice, :ingress_mod, ProviderConnects)

      ingress.enqueue_group_router_im_provider_message(s.group_id, content(s, req), meta, source,
        trusted_source_text: req.text,
        session_name: "Live Control handoff"
      )
    else
      {:error, :not_found} -> {:error, :unauthorized}
      {:error, _} = error -> error
      _ -> {:error, :unauthorized}
    end
  end

  defp content(s, req) do
    notice = HandoffPort.notice(req)
    steps = Enum.map_join(req.confirmed_steps, ", ", &"#{&1.step}. #{&1.action} (#{&1.outcome})")

    """
    Live Control handoff from the person's desktop (no active voice call; do not use voice call reply or end tools). Target device_id=#{s.device_id} directly without listing devices first.
    User goal: #{req.text}
    Confirmed inputs (#{length(req.confirmed_steps)}): #{steps}
    Handoff reason: #{notice.reason}
    Remaining work: #{notice.summary}
    """
  end
end
