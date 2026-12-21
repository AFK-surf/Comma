import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { ScreenQuality } from "@comma/core-client";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider, useCommaMessages } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { Button } from "@comma/ui/components/Button";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import {
  ScreenQualityMenu,
  ScreenStreamFullscreenAction,
  ScreenStreamName,
  ScreenStreamTargetAction,
} from "../ScreenStreamChrome";

afterEach(cleanup);

const locale = initializeCommaI18n(["en"]);

function Toolbar({ initial }: { initial?: ScreenQuality }) {
  const messages = useCommaMessages();
  const [quality, setQuality] = useState(initial);
  return (
    <div
      className="comma-remote-screen-panel"
      data-state="live"
      style={{ width: 720, height: 320 }}
    >
      <header className="comma-remote-screen-header">
        <div className="comma-remote-screen-toolbar">
          <div className="comma-remote-screen-toolbar-lead">
            <ScreenStreamName line="Live · Direct" title="Mac mini" />
            <fieldset
              aria-label={messages.remote_screen_control()}
              className="comma-remote-screen-segments"
            >
              <Button
                aria-pressed
                className="bg-sidebar-bg-item"
                hierarchy="tertiary-gray"
                size="small"
              >
                {messages.remote_screen_watch()}
              </Button>
              <Button aria-pressed={false} hierarchy="tertiary-gray" size="small">
                {messages.remote_screen_control()}
              </Button>
            </fieldset>
          </div>
          <div className="comma-remote-screen-toolbar-tools">
            <ScreenQualityMenu onChoose={setQuality} quality={quality} />
            <span className="comma-remote-screen-action-group">
              <ScreenStreamTargetAction onToggle={() => undefined} target="display" />
              <ScreenStreamFullscreenAction full={false} onToggle={() => undefined} />
            </span>
          </div>
        </div>
      </header>
    </div>
  );
}

describe("ScreenQualityMenu", () => {
  it("opens a quality menu with all four quality radio options", async () => {
    await page.viewport(800, 480);
    render(
      <CommaI18nProvider locale={locale}>
        <div style={{ padding: 16, minHeight: 360 }}>
          <Toolbar initial="hd" />
        </div>
      </CommaI18nProvider>
    );

    await userEvent.click(page.getByTestId("remote-screen-quality"));
    const menu = page.getByRole("menu");
    await expect.element(menu).toBeVisible();
    expect(menu.element().querySelectorAll('[role="menuitemradio"]')).toHaveLength(4);
  });
});
