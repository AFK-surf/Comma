import { messages, type CommaLocale } from "@comma/i18n";
import type { SitePermissionMenuWindow } from "../../site-permission-menu-window";
import { BaseWindow, dialog, systemPreferences } from "electron";
import type { SitePermissionPlatform } from "./site-permissions";

const windowFor = (owner: unknown) =>
  owner instanceof BaseWindow && !owner.isDestroyed() ? owner : undefined;

/** OS consent stays native; website settings use the trusted Comma menu window. */
export function createSitePermissionPlatform(
  language: CommaLocale | (() => CommaLocale) = "en",
  menu?: SitePermissionMenuWindow
): SitePermissionPlatform {
  const currentLocale = () => (typeof language === "function" ? language() : language);
  const error = (owner: unknown, message: string, locale: CommaLocale) => {
    const window = windowFor(owner);
    if (window)
      void dialog
        .showMessageBox(window, {
          type: "error",
          title: messages.browser_site_permissions({}, { locale }),
          message,
        })
        .catch(() => undefined);
  };
  return {
    async prompt({ owner, origin, media, signal }) {
      const window = windowFor(owner);
      if (!window || signal.aborted) return "ask";
      const locale = currentLocale();
      const devices =
        media.length === 2
          ? messages.browser_media_mic_and_camera({}, { locale })
          : media[0] === "microphone"
            ? messages.browser_media_mic({}, { locale })
            : messages.browser_media_camera({}, { locale });
      const result = await dialog.showMessageBox(window, {
        type: "question",
        title: messages.browser_site_permissions({}, { locale }),
        message: messages.browser_media_request({ origin, media: devices }, { locale }),
        detail: messages.browser_media_choice_saved({}, { locale }),
        buttons: [
          messages.settings_permission_allow({}, { locale }),
          messages.browser_site_block({}, { locale }),
          locale === "zh-CN" ? "暂不允许" : "Not now",
        ],
        defaultId: 2,
        cancelId: 2,
        noLink: true,
        signal,
      });
      return result.response === 0 ? "allow" : result.response === 1 ? "block" : "ask";
    },
    ...(menu
      ? {
          menu,
          prepare: (owner: unknown) => {
            void menu.prepare(owner).catch(() => undefined);
          },
        }
      : {}),
    settings(input) {
      if (!menu)
        return Promise.reject(new Error("Website permission menu is unavailable."));
      return menu.open(input);
    },
    hasSystemAccess: (media) =>
      process.platform !== "darwin" ||
      systemPreferences.getMediaAccessStatus(media) === "granted",
    async ensureSystemAccess(owner, media) {
      if (process.platform !== "darwin") return true;
      for (const type of media) {
        let status = systemPreferences.getMediaAccessStatus(type);
        if (status === "not-determined") {
          if (await systemPreferences.askForMediaAccess(type)) status = "granted";
        }
        if (status !== "granted") {
          const locale = currentLocale();
          const device =
            type === "microphone"
              ? messages.settings_permission_microphone({}, { locale })
              : messages.browser_site_camera({}, { locale });
          error(
            owner,
            locale === "zh-CN"
              ? `请在系统设置 → 隐私与安全性 → ${device}中允许 Comma（开发版为 Electron），然后重新加载页面。`
              : `Allow Comma (Electron in development) under System Settings → Privacy & Security → ${device}, then reload the page.`,
            locale
          );
          return false;
        }
      }
      return true;
    },
    reportError(owner, code) {
      const locale = currentLocale();
      const message = {
        permissions_unreadable: messages.browser_permissions_unreadable,
        storage_full: messages.browser_permissions_full,
        request_failed: messages.browser_permission_failed,
      }[code];
      error(owner, message({}, { locale }), locale);
    },
  };
}
