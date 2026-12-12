import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import axe from "axe-core";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { MeetingRecorder } from "../../index";
import type { MeetingRecorderProps } from "../types";

afterEach(cleanup);

const baseProps: Omit<MeetingRecorderProps, "phase"> = {
  collapseWhenIdle: false,
  appName: "Zoom",
  onDiscard: vi.fn(),
  onMicrophoneChange: vi.fn(),
  microphoneDeviceId: "default",
  microphoneDevices: [
    { id: "studio", label: "Studio Display Microphone", isDefault: true },
    { id: "built-in", label: "MacBook Pro Microphone" },
  ],
  onStart: vi.fn(),
  onDismiss: vi.fn(),
  onPause: vi.fn(),
  onResume: vi.fn(),
  onStop: vi.fn(),
  onOpenPermissionSettings: vi.fn(),
  onClose: vi.fn(),
  onRevealInDrive: vi.fn(),
  onOpenFile: vi.fn(),
};

describe("MeetingRecorder browser rendering", () => {
  it("renders detected, recording, paused, saved (idle/pending/error), and error phases with zero axe violations", async () => {
    await page.viewport(800, 1200);
    const { container } = render(
      <div className="flex flex-col gap-xl p-xl">
        <MeetingRecorder {...baseProps} phase="detected" />
        <MeetingRecorder
          {...baseProps}
          durationMs={754_000}
          microphone="on"
          phase="recording"
        />
        <MeetingRecorder {...baseProps} durationMs={754_000} phase="paused" />
        <MeetingRecorder
          {...baseProps}
          durationMs={2_712_000}
          fileName="comma-recording-2026-08-26T21-38-46.wav"
          phase="saved"
        />
        <MeetingRecorder
          {...baseProps}
          durationMs={2_712_000}
          fileActionPending="open"
          fileName="comma-recording-2026-08-26T21-38-46.wav"
          phase="saved"
        />
        <MeetingRecorder
          {...baseProps}
          durationMs={2_712_000}
          fileActionError="Could not open the recording with the system app. Try again."
          fileName="comma-recording-2026-08-26T21-38-46.wav"
          phase="saved"
        />
        <MeetingRecorder
          {...baseProps}
          errorMessage="The recording captured no audio."
          phase="error"
        />
      </div>
    );

    const cards = container.querySelectorAll<HTMLElement>(
      '[data-slot="meeting-recorder"]'
    );
    expect(cards).toHaveLength(7);
    for (const card of cards) {
      expect(card.getBoundingClientRect().width).toBeGreaterThan(0);
      expect(card.getBoundingClientRect().height).toBeGreaterThan(0);
    }
    expect(
      container.querySelector(
        '[data-slot="meeting-recorder-file-actions"][aria-busy="true"]'
      )
    ).not.toBeNull();
    await expect
      .element(
        page.getByText("Could not open the recording with the system app. Try again.")
      )
      .toBeVisible();
    await expect
      .element(page.getByText("The recording captured no audio."))
      .toBeVisible();

    const a11y = await axe.run(container);
    expect(a11y.violations).toEqual([]);
  });
});
