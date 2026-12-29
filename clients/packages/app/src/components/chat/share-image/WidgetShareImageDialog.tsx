/* oxlint-disable jsx-a11y/prefer-tag-over-role -- The poster preview must remain a canvas for deterministic PNG export. */
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { Button, CloseButton } from "@comma/ui/components/Button";
import { CheckIcon, CopyIcon, DownloadIcon } from "@comma/ui/components/icons";
import { NativeSurfaceSuppressor } from "@comma/ui/components/native-surface/NativeSurfaceSuppressor";
import { toast } from "@comma/ui/components/toast";
import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { Dialog as RacDialog, Modal, ModalOverlay } from "react-aria-components";
import { downloadFile } from "../../../runtime-files/fileDownloads";
import { copyImageBlob } from "../../../runtime-files/imageClipboard";
import type { SpaceTheme } from "../../home/theme/spaceThemeMath";
import { formatSwissDate, resolveShareCardFontFamily } from "./renderShareCardCanvas";
import {
  POSTER_BG_PRESETS,
  collectPosterImageUrls,
  hexToSpaceTheme,
  loadSafeCorsImage,
  renderWidgetPosterToCanvas,
  swatchBackgroundCss,
  widgetPosterCacheKey,
  type WidgetPosterPayload,
  type WidgetPosterRenderOptions,
} from "./renderWidgetPosterCanvas";
import { encodeShareQr } from "./shareQrCode";
import { COMMA_ANDROID_STORE_URL, COMMA_IOS_STORE_URL } from "./shareTextLayout";

export interface WidgetShareImageDialogProps {
  isOpen: boolean;
  poster: WidgetPosterPayload | null;
  onClose: () => void;
  iosStoreUrl?: string | undefined;
  androidStoreUrl?: string | undefined;
}

function canvasToPngBlob(canvas: HTMLCanvasElement): Promise<Blob> {
  return new Promise((resolve, reject) => {
    try {
      canvas.toBlob((blob) => {
        if (blob) resolve(blob);
        else reject(new Error("PNG encode failed"));
      }, "image/png");
    } catch (error) {
      reject(error);
    }
  });
}

function widgetShareFileName(dateLabel: string): string {
  const stamp = dateLabel.replace(/\./g, "");
  return `comma-widget-${stamp}.png`;
}

function presetDisplayLabel(
  id: string,
  messages: ReturnType<typeof useCommaMessages>
): string {
  switch (id) {
    case "paper":
      return messages.settings_appearance_light();
    case "ink":
      return messages.settings_appearance_dark();
    case "glacier":
      return messages.space_theme_preset_glacier();
    case "clay":
      return messages.space_theme_preset_clay();
    case "wisteria":
      return messages.space_theme_preset_wisteria();
    case "midnight":
      return messages.space_theme_preset_midnight();
    case "aurora":
      return messages.space_theme_preset_aurora();
    default:
      return id;
  }
}

export function WidgetShareImageDialog({
  isOpen,
  poster,
  onClose,
  iosStoreUrl = COMMA_IOS_STORE_URL,
  androidStoreUrl = COMMA_ANDROID_STORE_URL,
}: WidgetShareImageDialogProps) {
  const locale = useCommaLocale();
  const messages = useCommaMessages();
  const titleId = useId();

  // Retain the last poster through the dialog exit animation.
  const [retainedPoster, setRetainedPoster] = useState<WidgetPosterPayload | null>(
    poster
  );
  useEffect(() => {
    if (poster) setRetainedPoster(poster);
  }, [poster]);
  const activePoster = poster ?? retainedPoster;

  const [copied, setCopied] = useState(false);
  const [saving, setSaving] = useState(false);
  const [dateLabel, setDateLabel] = useState(() => formatSwissDate(uiClock.now()));
  const [clientFontFamily, setClientFontFamily] = useState(() =>
    resolveShareCardFontFamily()
  );
  const [loadedImages, setLoadedImages] = useState<
    ReadonlyMap<string, HTMLImageElement> | undefined
  >(undefined);
  // Temporary dialog-scoped background override (null = follow Space theme; never mutates Space).
  const [posterThemeOverride, setPosterThemeOverride] = useState<SpaceTheme | null>(
    null
  );
  const [activePresetId, setActivePresetId] = useState<string>("space");
  const [customHex, setCustomHex] = useState<string>("#4F7CFF");

  const previewCanvasRef = useRef<HTMLCanvasElement | null>(null);
  const copiedResetRef = useRef<CancelUiTimer | null>(null);
  // Per-instance PNG blob cache so multiple mounted dialogs (HomeSpaces + HomeWidgetPanel)
  // never clear each other's cached export blob.
  const blobCacheRef = useRef<{ key: string; blob: Blob } | null>(null);
  const wasOpenRef = useRef(false);
  const colorRafRef = useRef<CancelUiTimer | null>(null);
  const pendingColorThemeRef = useRef<SpaceTheme | null>(null);
  // Generation tokens prevent stale async copy/save/image completions from
  // overwriting state when switching widgets, changing background, or closing the dialog.
  const copyGenRef = useRef(0);
  const saveGenRef = useRef(0);

  // Sync Comma Appearance font-family changes while open.
  useEffect(() => {
    if (!isOpen || typeof document === "undefined") return undefined;
    const syncFont = () => {
      const next = resolveShareCardFontFamily();
      setClientFontFamily((current) => (current === next ? current : next));
    };
    syncFont();
    if (typeof MutationObserver === "undefined") return undefined;
    const observer = new MutationObserver(syncFont);
    observer.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["style", "data-comma-font-family"],
    });
    return () => observer.disconnect();
  }, [isOpen]);

  // Reset per-poster state and invalidate in-flight async exports on switch/close.
  useEffect(() => {
    const wasOpen = wasOpenRef.current;
    wasOpenRef.current = isOpen;
    copyGenRef.current += 1;
    saveGenRef.current += 1;
    copiedResetRef.current?.();
    copiedResetRef.current = null;
    if (colorRafRef.current !== null) {
      colorRafRef.current();
      colorRafRef.current = null;
    }
    pendingColorThemeRef.current = null;
    if (isOpen && poster) {
      setPosterThemeOverride(null);
      setActivePresetId("space");
      setCopied(false);
      setSaving(false);
      setDateLabel(formatSwissDate(uiClock.now()));
    } else if (wasOpen && !isOpen) {
      setCopied(false);
      setSaving(false);
      blobCacheRef.current = null;
    }
  }, [isOpen, poster]);

  useEffect(
    () => () => {
      copyGenRef.current += 1;
      saveGenRef.current += 1;
      copiedResetRef.current?.();
      if (colorRafRef.current !== null) {
        colorRafRef.current();
        colorRafRef.current = null;
      }
      blobCacheRef.current = null;
    },
    []
  );

  // Preload any external HTTPS images with CORS anonymous mode; failures fall back cleanly.
  useEffect(() => {
    if (!isOpen || !activePoster) {
      setLoadedImages(undefined);
      return undefined;
    }
    const urls = collectPosterImageUrls(activePoster);
    if (urls.length === 0) {
      setLoadedImages(undefined);
      return undefined;
    }
    let cancelled = false;
    void Promise.all(
      urls.map(async (url) => [url, await loadSafeCorsImage(url)] as const)
    ).then((entries) => {
      if (cancelled) return;
      const map = new Map<string, HTMLImageElement>();
      for (const [url, img] of entries) {
        if (img) map.set(url, img);
      }
      blobCacheRef.current = null;
      setLoadedImages(map.size > 0 ? map : undefined);
    });
    return () => {
      cancelled = true;
    };
  }, [activePoster, isOpen]);

  const qr = useMemo(
    () => ({
      ios: encodeShareQr(iosStoreUrl),
      android: encodeShareQr(androidStoreUrl),
    }),
    [androidStoreUrl, iosStoreUrl]
  );

  const effectivePoster = useMemo<WidgetPosterPayload | null>(() => {
    if (!activePoster) return null;
    if (!posterThemeOverride) return activePoster;
    return { ...activePoster, theme: posterThemeOverride };
  }, [activePoster, posterThemeOverride]);

  const renderOptions = useMemo<WidgetPosterRenderOptions | null>(() => {
    if (!effectivePoster) return null;
    return {
      poster: effectivePoster,
      dateLabel,
      iosQr: qr.ios,
      androidQr: qr.android,
      fontFamily: clientFontFamily,
      scale: 3,
      loadedImages,
    };
  }, [clientFontFamily, dateLabel, effectivePoster, loadedImages, qr]);

  const cacheKey = useMemo(() => {
    if (!effectivePoster) return "";
    return widgetPosterCacheKey(
      effectivePoster,
      dateLabel,
      3,
      clientFontFamily,
      loadedImages ? [...loadedImages.keys()] : undefined
    );
  }, [clientFontFamily, dateLabel, effectivePoster, loadedImages]);

  const invalidateInFlightExports = useCallback(() => {
    copyGenRef.current += 1;
    saveGenRef.current += 1;
    copiedResetRef.current?.();
    copiedResetRef.current = null;
    setCopied(false);
    setSaving(false);
    blobCacheRef.current = null;
  }, []);

  const handleSelectPreset = useCallback(
    (id: string, theme: SpaceTheme | null) => {
      if (colorRafRef.current !== null) {
        colorRafRef.current();
        colorRafRef.current = null;
      }
      pendingColorThemeRef.current = null;
      invalidateInFlightExports();
      setActivePresetId(id);
      setPosterThemeOverride(theme);
    },
    [invalidateInFlightExports]
  );

  // Coalesce high-frequency color-picker drags into a single rAF canvas repaint (<2ms, zero toBlob).
  const handleCustomColorInput = useCallback(
    (hex: string) => {
      const nextTheme = hexToSpaceTheme(hex);
      if (!nextTheme) return;
      invalidateInFlightExports();
      setCustomHex(hex);
      setActivePresetId("custom");
      pendingColorThemeRef.current = nextTheme;
      if (colorRafRef.current === null) {
        colorRafRef.current = uiClock.frame(() => {
          colorRafRef.current = null;
          const latest = pendingColorThemeRef.current;
          if (!latest) return;
          setPosterThemeOverride(latest);
        });
      }
    },
    [invalidateInFlightExports]
  );

  // Paint synchronously before first browser frame so modal enters with full poster.
  useLayoutEffect(() => {
    if (!isOpen || !renderOptions) return;
    const canvas = previewCanvasRef.current;
    if (!canvas) return;
    renderWidgetPosterToCanvas(canvas, renderOptions);
  }, [isOpen, renderOptions]);

  // Repaint once web fonts finish loading.
  useEffect(() => {
    if (!isOpen || !renderOptions || typeof document === "undefined" || !document.fonts)
      return undefined;
    let cancelled = false;
    void Promise.all([
      document.fonts.load(`500 16px ${clientFontFamily}`),
      document.fonts.load('500 10px "Geist Mono"'),
    ]).then(() => {
      if (cancelled) return;
      const canvas = previewCanvasRef.current;
      if (canvas) {
        blobCacheRef.current = null;
        renderWidgetPosterToCanvas(canvas, renderOptions);
      }
    });
    return () => {
      cancelled = true;
    };
  }, [clientFontFamily, isOpen, renderOptions]);

  const encodePosterBlob = useCallback(async (): Promise<Blob> => {
    const canvas = previewCanvasRef.current;
    if (!canvas) throw new Error("Canvas unavailable");

    let exportCacheKey = cacheKey;
    const pendingTheme = pendingColorThemeRef.current;
    if (pendingTheme && activePoster) {
      if (colorRafRef.current !== null) {
        colorRafRef.current();
        colorRafRef.current = null;
      }
      pendingColorThemeRef.current = null;
      const latestPoster: WidgetPosterPayload = {
        ...activePoster,
        theme: pendingTheme,
      };
      renderWidgetPosterToCanvas(canvas, {
        poster: latestPoster,
        dateLabel,
        iosQr: qr.ios,
        androidQr: qr.android,
        fontFamily: clientFontFamily,
        scale: 3,
        loadedImages,
      });
      setPosterThemeOverride(pendingTheme);
      exportCacheKey = widgetPosterCacheKey(
        latestPoster,
        dateLabel,
        3,
        clientFontFamily,
        loadedImages ? [...loadedImages.keys()] : undefined
      );
      blobCacheRef.current = null;
    }

    if (exportCacheKey && blobCacheRef.current?.key === exportCacheKey) {
      return blobCacheRef.current.blob;
    }
    const blob = await canvasToPngBlob(canvas);
    if (exportCacheKey) blobCacheRef.current = { key: exportCacheKey, blob };
    return blob;
  }, [activePoster, cacheKey, clientFontFamily, dateLabel, loadedImages, qr]);

  const handleCopyImage = useCallback(async () => {
    const gen = ++copyGenRef.current;
    try {
      const blob = await encodePosterBlob();
      if (gen !== copyGenRef.current) return;
      await copyImageBlob(blob);
      if (gen !== copyGenRef.current) return;
      setCopied(true);
      copiedResetRef.current?.();
      copiedResetRef.current = uiClock.after(1800, () => {
        if (gen === copyGenRef.current) setCopied(false);
      });
      toast.success(messages.chat_share_image_copied_toast(), {
        id: "share-image-copied",
        testId: "share-image-copied",
      });
    } catch {
      if (gen !== copyGenRef.current) return;
      toast.error(messages.chat_share_image_copy_failed(), {
        id: "share-image-copy-failed",
        testId: "share-image-copy-failed",
      });
    }
  }, [encodePosterBlob, messages]);

  const handleSave = useCallback(async () => {
    if (saving) return;
    const gen = ++saveGenRef.current;
    setSaving(true);
    try {
      const blob = await encodePosterBlob();
      if (gen !== saveGenRef.current) return;
      await downloadFile(
        {
          fileName: widgetShareFileName(dateLabel),
          resolve: async () => blob,
        },
        { locale }
      );
    } catch {
      if (gen !== saveGenRef.current) return;
      toast.error(messages.chat_share_image_save_failed(), {
        id: "share-image-save-failed",
        testId: "share-image-save-failed",
      });
    } finally {
      if (gen === saveGenRef.current) setSaving(false);
    }
  }, [dateLabel, encodePosterBlob, locale, messages, saving]);

  if (!activePoster) return null;

  return (
    <ModalOverlay
      className="comma-text-share-overlay comma-dialog-scrim comma-native-surface-overlay"
      isDismissable
      isOpen={isOpen}
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <Modal className="comma-text-share-modal comma-native-surface-modal">
        <NativeSurfaceSuppressor />
        <RacDialog
          aria-labelledby={titleId}
          className="comma-text-share-surface"
          data-testid="widget-share-image-dialog"
        >
          {({ close }) => (
            <>
              <header className="comma-text-share-header">
                <div className="comma-text-share-header-row">
                  <h2
                    className="min-w-0 flex-1 truncate text-md font-semibold text-primary"
                    id={titleId}
                  >
                    {messages.chat_share_image_dialog_title()}
                  </h2>
                  <CloseButton
                    aria-label={messages.common_close()}
                    className="comma-text-share-press -mr-xs"
                    onPress={close}
                    size="lg"
                  />
                </div>
              </header>

              <div className="comma-text-share-stage">
                <div className="comma-text-share-desk">
                  <canvas
                    aria-label={messages.chat_share_image_preview_label()}
                    className="comma-text-share-canvas"
                    data-testid="widget-share-image-canvas"
                    ref={previewCanvasRef}
                    role="img"
                  />
                </div>
              </div>

              <div
                aria-label={messages.settings_theme_custom_swatches()}
                className="comma-widget-poster-bg-bar"
                data-testid="widget-share-bg-bar"
                role="radiogroup"
              >
                <button
                  aria-checked={activePresetId === "space"}
                  aria-label={messages.space_theme_preset_plain()}
                  className="comma-widget-poster-swatch comma-widget-poster-swatch-space"
                  data-selected={activePresetId === "space" ? "true" : "false"}
                  data-testid="widget-share-bg-space"
                  onClick={() => handleSelectPreset("space", null)}
                  role="radio"
                  style={{
                    background: swatchBackgroundCss(
                      activePoster.theme,
                      activePoster.systemAppearance ?? "light"
                    ),
                  }}
                  title={messages.space_theme_preset_plain()}
                  type="button"
                />
                {POSTER_BG_PRESETS.map((preset) => {
                  const presetLabel = presetDisplayLabel(preset.id, messages);
                  return (
                    <button
                      aria-checked={activePresetId === preset.id}
                      aria-label={presetLabel}
                      className="comma-widget-poster-swatch"
                      data-selected={activePresetId === preset.id ? "true" : "false"}
                      data-testid={`widget-share-bg-${preset.id}`}
                      key={preset.id}
                      onClick={() => handleSelectPreset(preset.id, preset.theme)}
                      role="radio"
                      style={{
                        background: swatchBackgroundCss(
                          preset.theme,
                          activePoster.systemAppearance ?? "light"
                        ),
                      }}
                      title={presetLabel}
                      type="button"
                    />
                  );
                })}
                <label
                  className="comma-widget-poster-swatch comma-widget-poster-swatch-custom"
                  data-selected={activePresetId === "custom" ? "true" : "false"}
                  data-testid="widget-share-bg-custom"
                  title={messages.space_theme_custom()}
                >
                  {activePresetId === "custom" ? (
                    <span
                      aria-hidden
                      className="comma-widget-poster-swatch-custom-dot"
                      style={{ backgroundColor: customHex }}
                    />
                  ) : null}
                  <input
                    aria-label={messages.space_theme_custom()}
                    className="comma-widget-poster-color-input"
                    data-testid="widget-share-bg-color-input"
                    onChange={(event) =>
                      handleCustomColorInput(event.currentTarget.value)
                    }
                    type="color"
                    value={customHex}
                  />
                </label>
              </div>

              <footer className="comma-text-share-footer">
                <div className="comma-text-share-actions">
                  <Button
                    className="comma-text-share-press"
                    data-testid="widget-share-copy-btn"
                    hierarchy="secondary-gray"
                    iconLeading={
                      <span aria-hidden className="comma-text-share-swap-stack">
                        <span data-active={copied ? "false" : "true"}>
                          <CopyIcon />
                        </span>
                        <span
                          className="text-success-primary"
                          data-active={copied ? "true" : "false"}
                        >
                          <CheckIcon />
                        </span>
                      </span>
                    }
                    onPress={() => void handleCopyImage()}
                    size="medium"
                  >
                    <span className="comma-text-share-label-stack">
                      <span
                        aria-hidden={copied}
                        data-active={copied ? "false" : "true"}
                      >
                        {messages.chat_share_image_copy()}
                      </span>
                      <span
                        aria-hidden={!copied}
                        data-active={copied ? "true" : "false"}
                      >
                        {messages.chat_share_image_copied()}
                      </span>
                    </span>
                  </Button>

                  <Button
                    className="comma-text-share-press"
                    data-primary="true"
                    data-testid="widget-share-save-btn"
                    hierarchy="primary"
                    iconLeading={<DownloadIcon />}
                    isDisabled={saving}
                    onPress={() => void handleSave()}
                    size="medium"
                  >
                    {saving
                      ? messages.chat_share_image_saving()
                      : messages.chat_share_image_save()}
                  </Button>
                </div>
              </footer>
            </>
          )}
        </RacDialog>
      </Modal>
    </ModalOverlay>
  );
}
