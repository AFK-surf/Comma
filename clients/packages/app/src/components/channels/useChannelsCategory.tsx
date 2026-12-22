import { useEffect, useRef, useState } from "react";
import { getActiveCommaConfig } from "@comma/config";
import { useCall, useTopic } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import { TelegramProviderLogo } from "@comma/ui/components/provider-brand-logos";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsControl,
  SettingsPanelItem,
} from "@comma/ui/components/settings-panel";
import { captureCommaChannelsOpened } from "../../analytics/client";
import {
  openNativePlatformExternalUrl,
  openNativePlatformExternalUrlFromUserAction,
} from "../../nativePlatformActions";
import { useActiveWorkspaceId } from "../activeWorkspace";
import { useIMessageIntegration } from "../imessage/useIMessageIntegration";
import { useLineIntegration } from "../line/useLineIntegration";
import { useLinearIntegration } from "../linear/useLinearIntegration";
import { useSignalIntegration } from "../signal/useSignalIntegration";
import { useWeChatIntegration } from "../useWeChatIntegration";

/**
 * Settings › Channels: Telegram, WeChat, Signal, iMessage, LINE (for personal
 * workspaces), and Linear (for the active workspace, personal or team).
 */
export function useChannelsCategory({
  active,
  personalChannels,
}: {
  active: boolean;
  personalChannels: boolean;
}): SettingsCategoryDefinition {
  const m = useCommaMessages();
  // Telegram, and the account's one workspace that WeChat and Signal show too: the core reads them while Channels shows.
  // A team workspace has no personal IM channels (the server refuses them there): only Linear, bound to that workspace.
  const call = useCall();
  const personalChannelsEnabled = active && personalChannels;
  const activeWorkspaceId = useActiveWorkspaceId();
  const { value: telegram } = useTopic(
    personalChannelsEnabled ? { topic: "telegram" } : null
  );
  const enteredChannels = useRef(false);
  useEffect(() => {
    if (!active) {
      enteredChannels.current = false;
      return;
    }
    if (!enteredChannels.current) {
      enteredChannels.current = true;
      captureCommaChannelsOpened();
    }
    if (personalChannels) void call("telegram.refresh", {}).catch(() => undefined);
  }, [active, call, personalChannels]);
  const telegramWorkspaceId = telegram?.workspace ?? undefined;
  const telegramIntegration = telegram?.state ?? undefined;
  const telegramAttempt = telegram?.attempt ?? undefined;
  const telegramPending = telegram?.busy ?? false;
  const wechatItem = useWeChatIntegration(telegramWorkspaceId, personalChannelsEnabled);
  const signalChannel = useSignalIntegration(
    telegramWorkspaceId,
    personalChannelsEnabled
  );
  // Linear is the workspace's: the active one, Team or Personal.
  const linearChannel = useLinearIntegration(
    activeWorkspaceId ?? telegramWorkspaceId,
    active
  );
  // Shown only where the server has Photon iMessage set up.
  const imessageItem = useIMessageIntegration(
    telegramWorkspaceId,
    personalChannelsEnabled
  );
  // Shown only where the server has Comma's LINE account set up.
  const lineItem = useLineIntegration(telegramWorkspaceId, personalChannelsEnabled);
  const [telegramReconnectOpen, setTelegramReconnectOpen] = useState(false);
  // What failed in this window rather than in the core: a blocked login window, a bot link that would not open.
  const [telegramFailedHere, setTelegramFailedHere] = useState(false);
  const telegramError = (telegram?.error ?? false) || telegramFailedHere;
  // The login window this window opened: a login whose window was closed is cancelled.
  const telegramLoginWindow = useRef<Window | undefined>(undefined);

  useEffect(() => {
    if (!active) setTelegramReconnectOpen(false);
    setTelegramFailedHere(false);
  }, [active]);

  // Each time the core has read the login, see whether its window was closed.
  const telegramChecks = telegram?.checks ?? 0;
  useEffect(() => {
    if (!telegramAttempt || !telegramLoginWindow.current?.closed) return;
    telegramLoginWindow.current = undefined;
    void call("telegram.cancel", { closed: true }).catch(() => undefined);
  }, [call, telegramAttempt, telegramChecks]);

  const connectTelegram = async () => {
    if (!telegramWorkspaceId || telegramPending) return;
    setTelegramFailedHere(false);
    try {
      const popup = await openNativePlatformExternalUrlFromUserAction(async () => {
        const attempt = await call("telegram.connect", {
          environment: getActiveCommaConfig().channel,
        });
        return attempt.authorizationUrl;
      });
      telegramLoginWindow.current = popup ?? undefined;
    } catch {
      // A blocked window never reached the core: say so here. A refused start the core says itself.
      setTelegramFailedHere(true);
    }
  };

  const cancelTelegramConnect = () => {
    telegramLoginWindow.current = undefined;
    void call("telegram.cancel", {}).catch(() => undefined);
  };

  const disconnectTelegram = () => {
    if (!telegramWorkspaceId || telegramPending) return;
    void call("telegram.disconnect", {}).catch(() => undefined);
  };

  // A card that works needs no subtitle; one shows only to report trouble or progress.
  function telegramConnectionDescription(): string | undefined {
    if (telegramError) return m.settings_telegram_action_failed();
    if (!telegramIntegration && !telegramAttempt) return m.settings_telegram_loading();
    if (telegramPending || telegramAttempt) return m.settings_telegram_connecting();

    const link = telegramIntegration?.link;
    if (link && telegramIntegration?.connection_active === false)
      return m.settings_telegram_repair_required();

    return telegramIntegration?.configured
      ? undefined
      : m.settings_telegram_unavailable();
  }
  const telegramDescription = telegramConnectionDescription();

  function telegramConnectionControl(): SettingsControl {
    if (telegramAttempt) {
      return {
        type: "button",
        label: m.settings_telegram_cancel_connect(),
        onPress: () => void cancelTelegramConnect(),
      };
    }
    if (telegramIntegration?.link) {
      return {
        type: "menu",
        label: m.settings_telegram_manage(),
        disabled: telegramPending,
        items: [
          {
            id: "reconnect",
            label: m.settings_telegram_reconnect(),
            onPress: () => setTelegramReconnectOpen(true),
          },
          {
            id: "disconnect",
            label: m.settings_telegram_disconnect(),
            tone: "destructive",
            onPress: () => void disconnectTelegram(),
          },
        ],
      };
    }
    return {
      type: "button",
      label: m.settings_telegram_connect(),
      disabled:
        telegramPending || !telegramWorkspaceId || !telegramIntegration?.configured,
      onPress: () => void connectTelegram(),
    };
  }

  function telegramConnectionDetails(): NonNullable<SettingsPanelItem["integration"]> {
    const link = telegramIntegration?.link;
    let status: NonNullable<SettingsPanelItem["integration"]>["status"] = {
      label: m.settings_telegram_disconnected(),
      color: "gray",
    };
    if (telegramError) {
      status = { label: m.settings_telegram_needs_attention(), color: "warning" };
    } else if (!telegramIntegration && !telegramAttempt) {
      status = { label: m.settings_telegram_loading(), color: "gray", loading: true };
    } else if (telegramAttempt || telegramPending) {
      status = { label: m.settings_telegram_pending(), color: "blue" };
    } else if (link && telegramIntegration?.connection_active === false) {
      status = { label: m.settings_telegram_needs_attention(), color: "warning" };
    } else if (link) {
      status = { label: m.settings_telegram_connected(), color: "success" };
    }
    const botUsername = telegramIntegration?.bot_username;
    const canOpenBot = botUsername && /^[a-zA-Z0-9_]{5,32}$/.test(botUsername);
    let account: string = m.settings_telegram_disconnected();
    if (link) account = link.telegram_user_id;
    if (link?.telegram_username) account = `@${link.telegram_username}`;
    return {
      status,
      details: [
        {
          label: m.settings_telegram_account(),
          value: account,
        },
        {
          label: m.settings_telegram_bot(),
          value: botUsername ? `@${botUsername}` : "—",
          actionLabel: m.settings_telegram_open(),
          ...(canOpenBot
            ? {
                onPress: () => {
                  void openNativePlatformExternalUrl(
                    `https://t.me/${botUsername}`
                  ).catch(() => setTelegramFailedHere(true));
                },
              }
            : {}),
        },
      ],
      note: link
        ? m.settings_telegram_private_chat_note()
        : m.settings_telegram_setup_note(),
    };
  }

  const telegramReconnectDialog =
    personalChannels && telegramReconnectOpen && active ? (
      <Dialog
        isOpen
        isDismissable
        onOpenChange={setTelegramReconnectOpen}
        title={m.settings_telegram_replace_title()}
        description={m.settings_telegram_replace_description()}
        actions={[
          {
            label: m.settings_profile_cancel(),
            hierarchy: "secondary-gray",
            onPress: () => setTelegramReconnectOpen(false),
          },
          {
            label: m.settings_telegram_reconnect(),
            hierarchy: "primary",
            disabled: telegramPending || !telegramWorkspaceId,
            onPress: () => {
              setTelegramReconnectOpen(false);
              void connectTelegram();
            },
          },
        ]}
      />
    ) : null;

  const hasOverlay =
    Boolean(linearChannel.overlay) ||
    (personalChannels &&
      (Boolean(signalChannel.overlay) || Boolean(telegramReconnectDialog)));
  const channelsOverlay = hasOverlay ? (
    <>
      {personalChannels ? signalChannel.overlay : null}
      {linearChannel.overlay}
      {telegramReconnectDialog}
    </>
  ) : null;

  return {
    id: "channels",
    icon: "channels" as const,
    label: m.settings_channels(),
    keywords: !personalChannels
      ? ["linear", "消息"]
      : [
          "telegram",
          "tg",
          "wechat",
          "微信",
          "ClawBot",
          "signal",
          "imessage",
          "line",
          "linear",
          "消息",
        ],
    ...(channelsOverlay ? { overlay: channelsOverlay } : {}),
    sections: [
      // A team workspace keeps Linear alone: personal IM stays in Personal.
      ...(!personalChannels
        ? []
        : ([
            {
              id: "telegram.account",
              title: "",
              items: [
                {
                  id: "telegram.connection",
                  title: m.settings_telegram(),
                  keywords: [
                    m.settings_telegram_connect(),
                    m.settings_telegram_reconnect(),
                    m.settings_telegram_disconnect(),
                    m.settings_telegram_cancel_connect(),
                  ],
                  icon: <TelegramProviderLogo />,
                  integration: telegramConnectionDetails(),
                  ...(telegramDescription ? { description: telegramDescription } : {}),
                  descriptionLoading:
                    !telegramError &&
                    ((!telegramIntegration && !telegramAttempt) ||
                      telegramPending ||
                      Boolean(telegramAttempt)),
                  control: telegramConnectionControl(),
                },
              ],
            },
            { id: "wechat.account", title: "", items: [wechatItem] },
            { id: "signal.account", title: "", items: [signalChannel.item] },
            ...(imessageItem
              ? [{ id: "imessage.account", title: "", items: [imessageItem] }]
              : []),
            ...(lineItem ? [{ id: "line.account", title: "", items: [lineItem] }] : []),
          ] satisfies SettingsCategoryDefinition["sections"])),
      { id: "linear.account", title: "", items: [linearChannel.item] },
    ],
  };
}
