import userEvent from "@testing-library/user-event";
import { StrictMode, useState, type KeyboardEvent } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { installUiClock } from "../../../clock";
import { createVirtualUiClock } from "../../../clock/virtual";
import {
  act,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import { getMenuPointerOffsets } from "../../menu";
import { MicrophoneFilledIcon } from "../../icons";
import { OverlayPortalProvider } from "../../portal";
import { AiInput } from "../composer/AiInput";
import {
  createAiInputRichValue,
  createPlainAiInputRichValue,
  type AiInputMenuRegistration,
  type AiInputRichTokenSegment,
  type AiInputRichValue,
} from "../richText";
import {
  AI_INPUT_SMALL_EXPANDED_TEXTAREA_MIN_HEIGHT_PX,
  AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX,
  AI_INPUT_TEXTAREA_MAX_HEIGHT_PX,
  AI_INPUT_TEXTAREA_MIN_HEIGHT_PX,
} from "../styles";
import type { AiInputAttachment, AiInputProps } from "../types";
import { stubProperty } from "@comma/test-utils/stub-property";

const imageSource = (hue: number) =>
  `data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='30' height='40'%3E%3Crect width='30' height='40' fill='hsl(${hue} 60%25 60%25)'/%3E%3C/svg%3E`;

function iconSvgMarkup(icon: React.ReactElement) {
  const { container, unmount } = render(icon);
  const markup = container.querySelector("svg")?.innerHTML;
  unmount();
  return markup;
}

const VoiceFocusFallbackFixture = () => {
  const [showVoiceButton, setShowVoiceButton] = useState(true);
  return (
    <AiInput
      onVoiceCancel={() => setShowVoiceButton(false)}
      showVoiceButton={showVoiceButton}
    />
  );
};

const ControlledOrderedListTextareaFixture = () => {
  const [val, setVal] = useState("  9. item");
  return <AiInput value={val} onValueChange={setVal} />;
};

const TokenTooltipPortalFixture = ({
  onRichValueChange,
  onValueChange,
}: {
  onRichValueChange: NonNullable<AiInputProps["onRichValueChange"]>;
  onValueChange: NonNullable<AiInputProps["onValueChange"]>;
}) => {
  const [portalHost, setPortalHost] = useState<HTMLDivElement | null>(null);

  return (
    <>
      <div data-testid="token-tooltip-portal-host" ref={setPortalHost} />
      <OverlayPortalProvider getContainer={() => portalHost}>
        <div
          data-testid="transformed-token-ancestor"
          style={{ transform: "translate(120px, 80px)" }}
        >
          <AiInput
            menuRegistrations={richMenus}
            onRichValueChange={onRichValueChange}
            onValueChange={onValueChange}
          />
        </div>
      </OverlayPortalProvider>
    </>
  );
};

afterEach(() => {
  vi.restoreAllMocks();
});

describe("AiInput", () => {
  it("renders empty send as a filled microphone and hides unavailable access", () => {
    render(<AiInput />);

    expect(screen.getByLabelText("AI prompt")).toHaveAttribute(
      "placeholder",
      "Type / for commands, @ for context"
    );
    expect(screen.getByRole("button", { name: "Add attachment" })).toBeDisabled();
    expect(screen.queryByRole("button", { name: "Full-access" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Send message" })).toBeNull();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
  });

  it("starts at two lines, grows with content, and caps height before scrolling", () => {
    let scrollHeight = 40;
    stubProperty(HTMLTextAreaElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return scrollHeight;
      },
    });

    const { rerender } = render(<AiInput value="" />);
    const textarea = screen.getByLabelText("AI prompt");

    expect(AI_INPUT_TEXTAREA_MIN_HEIGHT_PX).toBe(40);
    expect(textarea).toHaveStyle({
      height: "40px",
      minHeight: "40px",
    });

    scrollHeight = 90;
    rerender(<AiInput value={"line\n".repeat(4)} />);
    expect(textarea).toHaveStyle({ height: "90px" });

    scrollHeight = 400;
    rerender(<AiInput value={"line\n".repeat(24)} />);
    expect(textarea).toHaveStyle({
      height: `${AI_INPUT_TEXTAREA_MAX_HEIGHT_PX}px`,
      maxHeight: `${AI_INPUT_TEXTAREA_MAX_HEIGHT_PX}px`,
    });

    scrollHeight = 20;
    rerender(<AiInput value="short again" />);
    expect(textarea).toHaveStyle({
      height: `${AI_INPUT_TEXTAREA_MIN_HEIGHT_PX}px`,
    });
  });

  it("keeps measuring typed text after Strict Mode replays its effects", async () => {
    const scrollHeight = vi
      .spyOn(HTMLTextAreaElement.prototype, "scrollHeight", "get")
      .mockImplementation(function (this: HTMLTextAreaElement) {
        return this.value.includes("\n") ? 90 : 40;
      });

    try {
      render(
        <StrictMode>
          <AiInput />
        </StrictMode>
      );
      const textarea = screen.getByLabelText("AI prompt");

      // Typing asks for a read in the next frame; the replayed mount must not
      // leave that request stuck behind the frame its first mount cancelled.
      fireEvent.change(textarea, { target: { value: "line\n".repeat(4) } });
      await nextFrame();

      expect(textarea).toHaveStyle({ height: "90px" });
    } finally {
      scrollHeight.mockRestore();
    }
  });

  it("reports an edit's height at the edit to a host that sizes itself from it", () => {
    let scrollHeight = 20;
    const onLayoutHeightChange = vi.fn();
    const scrollHeightSpy = vi
      .spyOn(HTMLTextAreaElement.prototype, "scrollHeight", "get")
      .mockImplementation(() => scrollHeight);

    try {
      render(
        <AiInput
          onLayoutHeightChange={onLayoutHeightChange}
          textareaMaxHeight={118}
          textareaMinHeight={20}
        />
      );
      const textarea = screen.getByLabelText("AI prompt");

      // No frame runs here: a native window around the composer must hear
      // the new size before the renderer paints it.
      scrollHeight = 64;
      fireEvent.change(textarea, { target: { value: "line\n".repeat(3) } });

      expect(onLayoutHeightChange).toHaveBeenLastCalledWith({
        contentHeight: 64,
        textareaHeight: 64,
      });
    } finally {
      scrollHeightSpy.mockRestore();
    }
  });

  it("reports measured height when a compact textarea overrides the defaults", () => {
    let scrollHeight = 12;
    const onLayoutHeightChange = vi.fn();
    const onTextareaHeightChange = vi.fn();
    stubProperty(HTMLTextAreaElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return scrollHeight;
      },
    });

    const { rerender } = render(
      <AiInput
        onLayoutHeightChange={onLayoutHeightChange}
        onTextareaHeightChange={onTextareaHeightChange}
        textareaMaxHeight={118}
        textareaMinHeight={20}
        value=""
      />
    );
    const textarea = screen.getByLabelText("AI prompt");

    expect(textarea).toHaveStyle({
      height: "20px",
      maxHeight: "118px",
      minHeight: "20px",
    });
    expect(onTextareaHeightChange).toHaveBeenLastCalledWith(20);
    expect(onLayoutHeightChange).toHaveBeenLastCalledWith({
      contentHeight: 20,
      textareaHeight: 20,
    });

    scrollHeight = 64;
    rerender(
      <AiInput
        onLayoutHeightChange={onLayoutHeightChange}
        onTextareaHeightChange={onTextareaHeightChange}
        textareaMaxHeight={118}
        textareaMinHeight={20}
        value={"line\n".repeat(3)}
      />
    );
    expect(textarea).toHaveStyle({ height: "64px" });
    expect(onTextareaHeightChange).toHaveBeenLastCalledWith(64);
    expect(onLayoutHeightChange).toHaveBeenLastCalledWith({
      contentHeight: 64,
      textareaHeight: 64,
    });

    scrollHeight = 200;
    rerender(
      <AiInput
        onLayoutHeightChange={onLayoutHeightChange}
        onTextareaHeightChange={onTextareaHeightChange}
        textareaMaxHeight={118}
        textareaMinHeight={20}
        value={"line\n".repeat(12)}
      />
    );
    expect(textarea).toHaveStyle({ height: "118px" });
    expect(onTextareaHeightChange).toHaveBeenLastCalledWith(118);

    scrollHeight = 12;
    rerender(
      <AiInput
        onLayoutHeightChange={onLayoutHeightChange}
        onTextareaHeightChange={onTextareaHeightChange}
        textareaMaxHeight={118}
        textareaMinHeight={20}
        value="short again"
      />
    );
    expect(textarea).toHaveStyle({ height: "20px" });
    expect(onTextareaHeightChange).toHaveBeenLastCalledWith(20);
  });

  it("enables accessory controls only when they have actions", async () => {
    const onAccessPress = vi.fn();
    const onAttachPress = vi.fn();
    const onVoicePress = vi.fn();
    render(
      <AiInput
        onAccessPress={onAccessPress}
        onAttachPress={onAttachPress}
        onVoicePress={onVoicePress}
        showAccessButton
      />
    );

    await userEvent.click(screen.getByRole("button", { name: "Add attachment" }));
    await userEvent.click(screen.getByRole("button", { name: "Full-access" }));
    await userEvent.click(screen.getByRole("button", { name: "Voice input" }));

    expect(onAttachPress).toHaveBeenCalledOnce();
    expect(onAccessPress).toHaveBeenCalledOnce();
    expect(onVoicePress).toHaveBeenCalledOnce();
    expect(screen.getByRole("img", { name: "Voice recording" })).toBeInTheDocument();
    expect(screen.getByText("0:00")).toBeInTheDocument();
  });

  it("uses the filled microphone as send until the prompt has content", async () => {
    const onSubmit = vi.fn();
    const onVoiceCancel = vi.fn();
    const onVoicePress = vi.fn();
    render(
      <AiInput
        onSubmit={onSubmit}
        onVoiceCancel={onVoiceCancel}
        onVoicePress={onVoicePress}
      />
    );

    expect(screen.queryByRole("button", { name: "Send message" })).toBeNull();
    expect(screen.getByRole("button", { name: "Add attachment" })).toBeVisible();
    await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
    expect(onVoicePress).toHaveBeenCalledOnce();
    expect(onSubmit).not.toHaveBeenCalled();
    expect(screen.queryByRole("button", { name: "Add attachment" })).toBeNull();
    const waveform = screen.getByRole("img", { name: "Voice recording" });
    expect(waveform.style.webkitMaskImage).toContain("linear-gradient(to right");
    expect(waveform.style.maskImage).toMatch(/rgba\(0,\s*0,\s*0,\s*0\)/);

    await userEvent.click(
      screen.getByRole("button", { name: "Cancel voice recording" })
    );
    expect(onVoiceCancel).toHaveBeenCalledOnce();
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    expect(screen.getByRole("button", { name: "Add attachment" })).toBeVisible();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
  });

  it("moves the microphone beside send after the prompt has content", async () => {
    const onVoiceConfirm = vi.fn();
    const onVoicePress = vi.fn();
    render(
      <AiInput
        onVoiceConfirm={onVoiceConfirm}
        onVoicePress={onVoicePress}
        value="Draft"
      />
    );

    expect(
      screen
        .getByRole("button", { name: "Voice input" })
        .querySelector("svg[data-comma-icon]")?.innerHTML
    ).toBe(iconSvgMarkup(<MicrophoneFilledIcon />));
    expect(screen.getByRole("button", { name: "Send message" })).toBeEnabled();

    await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
    expect(onVoicePress).toHaveBeenCalledOnce();
    await userEvent.click(
      screen.getByRole("button", { name: "Confirm voice recording" })
    );
    expect(onVoiceConfirm).toHaveBeenCalledOnce();
    expect(onVoiceConfirm).toHaveBeenCalledWith(expect.any(Number));
    expect(screen.getByRole("button", { name: "Send message" })).toBeEnabled();
  });

  it("cancels voice recording with Escape", async () => {
    const onVoiceCancel = vi.fn();
    render(<AiInput onVoiceCancel={onVoiceCancel} />);

    const voiceTrigger = screen.getByRole("button", { name: "Voice input" });
    await userEvent.click(voiceTrigger);
    const recording = screen.getByRole("group", { name: "Voice recording" });
    expect(recording).toHaveAttribute("aria-keyshortcuts", "Enter Escape");
    fireEvent.keyDown(window, { key: "Escape" });
    expect(onVoiceCancel).not.toHaveBeenCalled();
    expect(screen.getByRole("img", { name: "Voice recording" })).toBeVisible();

    fireEvent.keyDown(recording, { key: "Escape" });

    expect(onVoiceCancel).toHaveBeenCalledOnce();
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    expect(screen.getByRole("button", { name: "Voice input" })).toHaveFocus();
  });

  it("confirms voice recording with Enter and restores the initiating control", async () => {
    const onVoiceConfirm = vi.fn();
    render(<AiInput onVoiceConfirm={onVoiceConfirm} />);

    const voiceTrigger = screen.getByRole("button", { name: "Voice input" });
    await userEvent.click(voiceTrigger);
    fireEvent.keyDown(
      document.querySelector('[data-slot="ai-input-voice-recording"]')!,
      { key: "Enter" }
    );

    expect(onVoiceConfirm).toHaveBeenCalledOnce();
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    expect(screen.getByRole("button", { name: "Voice input" })).toHaveFocus();
  });

  it.each(
    [
      {
        name: "starts voice recording from the advertised Control+D shortcut",
        richText: false,
      },
      { name: "starts rich voice recording from Control+D", richText: true },
    ].map((row) => [row.name, row] as [string, typeof row])
  )("%s", (_name, { richText }) => {
    const onVoicePress = vi.fn();
    render(<AiInput onVoicePress={onVoicePress} richText={richText} />);

    fireEvent.keyDown(screen.getByRole("textbox", { name: "AI prompt" }), {
      ctrlKey: true,
      key: "d",
    });

    expect(onVoicePress).toHaveBeenCalledOnce();
    expect(screen.getByRole("img", { name: "Voice recording" })).toBeVisible();
  });

  it("lets the consumer prevent the Control+D voice shortcut", () => {
    const onKeyDown = vi.fn((event: KeyboardEvent<HTMLElement>) => {
      event.preventDefault();
    });
    const onVoicePress = vi.fn();
    render(<AiInput onKeyDown={onKeyDown} onVoicePress={onVoicePress} />);

    fireEvent.keyDown(screen.getByRole("textbox", { name: "AI prompt" }), {
      ctrlKey: true,
      key: "d",
    });

    expect(onKeyDown).toHaveBeenCalledOnce();
    expect(onVoicePress).not.toHaveBeenCalled();
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
  });

  it.each([
    ["disabled", { disabled: true }],
    ["readOnly", { readOnly: true }],
  ] as const)(
    "does not start voice with Control+D while %s",
    (_label, unavailableProps) => {
      const onVoicePress = vi.fn();
      render(<AiInput onVoicePress={onVoicePress} {...unavailableProps} />);

      fireEvent.keyDown(screen.getByRole("textbox", { name: "AI prompt" }), {
        ctrlKey: true,
        key: "d",
      });

      expect(onVoicePress).not.toHaveBeenCalled();
      expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    }
  );

  it.each([
    ["disabled", { disabled: true }],
    ["voice hidden", { showVoiceButton: false }],
  ] as const)(
    "cancels recording when the component becomes %s",
    async (_label, changedProps) => {
      const onVoiceCancel = vi.fn();
      const { rerender } = render(<AiInput onVoiceCancel={onVoiceCancel} />);

      await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
      rerender(<AiInput onVoiceCancel={onVoiceCancel} {...changedProps} />);

      await waitFor(() => {
        expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
      });
      expect(onVoiceCancel).toHaveBeenCalledOnce();
    }
  );

  it("restores focus to the prompt when cancel hides the voice trigger", async () => {
    render(<VoiceFocusFallbackFixture />);

    await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
    fireEvent.keyDown(screen.getByRole("group", { name: "Voice recording" }), {
      key: "Escape",
    });

    expect(screen.queryByRole("button", { name: "Voice input" })).toBeNull();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveFocus();
  });

  it("enters a cancellable transcribing state while an async voice confirm settles", async () => {
    let finishConfirm!: () => void;
    const onVoiceConfirm = vi.fn(
      () =>
        new Promise<void>((resolve) => {
          finishConfirm = resolve;
        })
    );
    const onVoiceCancel = vi.fn();
    render(<AiInput onVoiceCancel={onVoiceCancel} onVoiceConfirm={onVoiceConfirm} />);

    await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await userEvent.click(
      screen.getByRole("button", { name: "Confirm voice recording" })
    );

    expect(onVoiceConfirm).toHaveBeenCalledOnce();
    expect(screen.getByText("Transcribing…")).toBeVisible();
    expect(screen.getByTestId("ai-input-voice-spinner")).toBeInTheDocument();
    expect(screen.getByTestId("ai-input-shell")).toHaveAttribute(
      "data-voice-state",
      "transcribing"
    );

    finishConfirm();
    await waitFor(() => {
      expect(screen.queryByText("Transcribing…")).toBeNull();
    });
    expect(screen.getByTestId("ai-input-shell")).not.toHaveAttribute(
      "data-voice-state"
    );
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
    expect(onVoiceCancel).not.toHaveBeenCalled();
  });

  it("cancels an in-flight transcribing state with Escape", async () => {
    const onVoiceConfirm = vi.fn(() => new Promise<void>(() => {}));
    const onVoiceCancel = vi.fn();
    render(<AiInput onVoiceCancel={onVoiceCancel} onVoiceConfirm={onVoiceConfirm} />);

    await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
    await userEvent.click(
      screen.getByRole("button", { name: "Confirm voice recording" })
    );
    expect(screen.getByText("Transcribing…")).toBeVisible();

    fireEvent.keyDown(
      document.querySelector('[data-slot="ai-input-voice-recording"]')!,
      { key: "Escape" }
    );

    expect(onVoiceCancel).toHaveBeenCalledOnce();
    expect(screen.queryByText("Transcribing…")).toBeNull();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
  });

  it("shows live voiceTranscript preview below an existing draft while keeping the draft visible", async () => {
    render(<AiInput value="Existing draft" voiceTranscript="listening words" />);

    await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
    const preview = document.querySelector('[data-slot="ai-input-voice-preview"]');
    const content = document.querySelector('[data-slot="ai-input-content"]');
    expect(preview).toHaveTextContent("listening words");
    expect(content).not.toHaveAttribute("aria-hidden");
    expect(content).toHaveAttribute("inert");
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveValue(
      "Existing draft"
    );
    expect(
      content!.compareDocumentPosition(preview!) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
  });

  it("confirms on release when holding the microphone button for at least 350ms", () => {
    const clock = createVirtualUiClock();
    const restore = installUiClock(clock);
    const onVoicePress = vi.fn();
    const onVoiceConfirm = vi.fn();
    try {
      render(<AiInput onVoiceConfirm={onVoiceConfirm} onVoicePress={onVoicePress} />);
      const mic = screen.getByRole("button", { name: "Voice input" });
      fireEvent.pointerDown(mic, { button: 0, pointerId: 7 });
      expect(onVoicePress).toHaveBeenCalledTimes(1);
      expect(screen.getByRole("img", { name: "Voice recording" })).toBeInTheDocument();
      act(() => clock.advance(400));
      act(() => {
        window.dispatchEvent(
          new PointerEvent("pointerup", { pointerId: 7, bubbles: true })
        );
      });
      expect(onVoiceConfirm).toHaveBeenCalledTimes(1);
    } finally {
      restore();
    }
  });

  it("does not swallow the next keyboard activation after dragging a pointer press off the mic button", async () => {
    const clock = createVirtualUiClock();
    const restore = installUiClock(clock);
    const onVoicePress = vi.fn();
    try {
      render(<AiInput onVoicePress={onVoicePress} />);
      fireEvent.pointerDown(screen.getByRole("button", { name: "Voice input" }), {
        button: 0,
        pointerId: 9,
      });
      act(() => clock.advance(100));
      await act(async () => {
        window.dispatchEvent(
          new PointerEvent("pointerup", { pointerId: 9, bubbles: true })
        );
        await Promise.resolve();
      });
      fireEvent.click(screen.getByRole("button", { name: "Cancel voice recording" }));
      expect(onVoicePress).toHaveBeenCalledTimes(1);
      // Next press without pointerdown (keyboard / assistive activation) must fire immediately.
      fireEvent.click(screen.getByRole("button", { name: "Voice input" }));
      expect(onVoicePress).toHaveBeenCalledTimes(2);
      expect(screen.getByRole("img", { name: "Voice recording" })).toBeInTheDocument();
    } finally {
      restore();
    }
  });

  it("syncs recording UI with controlled voicePhase and prevents Ctrl+D repeat default", () => {
    const onVoicePress = vi.fn();
    const { rerender } = render(
      <AiInput onVoicePress={onVoicePress} voicePhase="idle" />
    );
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    rerender(<AiInput onVoicePress={onVoicePress} voicePhase="recording" />);
    const strip = screen.getByRole("group", { name: "Voice recording" });
    const repeatCtrlD = new KeyboardEvent("keydown", {
      bubbles: true,
      cancelable: true,
      ctrlKey: true,
      key: "d",
      repeat: true,
    });
    strip.dispatchEvent(repeatCtrlD);
    expect(repeatCtrlD.defaultPrevented).toBe(true);
    rerender(<AiInput onVoicePress={onVoicePress} voicePhase="idle" />);
    expect(screen.queryByRole("img", { name: "Voice recording" })).toBeNull();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
  });

  it("keeps the recording timer paused at 0:00 while voicePending is true and starts ticking once ready", () => {
    const clock = createVirtualUiClock();
    const restore = installUiClock(clock);
    try {
      const { rerender } = render(
        <AiInput onVoicePress={vi.fn()} voicePending voicePhase="recording" />
      );
      const strip = document.querySelector('[data-slot="ai-input-voice-recording"]')!;
      const duration = document.querySelector('[data-slot="ai-input-voice-duration"]')!;
      expect(strip).toHaveAttribute("data-voice-pending", "true");
      expect(duration).toHaveTextContent("0:00");

      act(() => clock.advance(3000));
      expect(duration).toHaveTextContent("0:00");

      rerender(
        <AiInput onVoicePress={vi.fn()} voicePending={false} voicePhase="recording" />
      );
      expect(strip).not.toHaveAttribute("data-voice-pending");
      act(() => clock.advance(2100));
      expect(duration).toHaveTextContent("0:02");
    } finally {
      restore();
    }
  });

  it("preserves focus moved by a voice cancel consumer", async () => {
    const consumerTarget = document.createElement("button");
    document.body.append(consumerTarget);
    try {
      const onVoiceCancel = vi.fn(() => consumerTarget.focus());
      render(<AiInput onVoiceCancel={onVoiceCancel} />);

      await userEvent.click(screen.getByRole("button", { name: "Voice input" }));
      fireEvent.keyDown(screen.getByRole("group", { name: "Voice recording" }), {
        key: "Escape",
      });

      expect(onVoiceCancel).toHaveBeenCalledOnce();
      expect(consumerTarget).toHaveFocus();
    } finally {
      consumerTarget.remove();
    }
  });

  it("previews a settled image tile and browses every staged image", async () => {
    const user = userEvent.setup();
    render(
      <AiInput
        attachments={[
          {
            id: "image-1",
            name: "shot.png",
            thumbnailSrc: imageSource(0),
            type: "image",
          },
          {
            id: "file-1",
            meta: "PDF",
            name: "Reference",
            type: "file",
          },
          {
            id: "image-2",
            name: "chart.png",
            thumbnailSrc: imageSource(120),
            type: "image",
          },
        ]}
      />
    );

    const trigger = screen.getByRole("button", { name: "Preview shot.png" });
    await user.click(trigger);

    const dialog = await screen.findByRole("dialog", { name: "Preview image" });
    const preview = within(dialog);
    expect(preview.getByRole("img", { name: "shot.png" })).toBeInTheDocument();
    // The file chip sits between the two images; the strip skips it.
    expect(preview.getByRole("status")).toHaveTextContent("Image 1 of 2: shot.png");

    await user.click(preview.getByRole("button", { name: "Show next image" }));
    expect(preview.getByRole("img", { name: "chart.png" })).toBeInTheDocument();

    fireEvent.keyDown(document, { key: "ArrowLeft" });
    expect(preview.getByRole("img", { name: "shot.png" })).toBeInTheDocument();

    await user.click(preview.getByRole("button", { name: "Close preview" }));
    await waitFor(() => expect(dialog).not.toBeInTheDocument());
    await waitFor(() => expect(trigger).toHaveFocus());
  });

  it("shows an image glyph instead of an unrelated photo when a thumbnail is unavailable", () => {
    render(
      <AiInput
        attachments={[
          { id: "image-1", name: "settling.png", type: "image" },
          {
            id: "image-2",
            name: "uploading.png",
            state: "loading",
            thumbnailSrc: imageSource(60),
            type: "image",
          },
          {
            id: "image-3",
            name: "broken.png",
            state: "error",
            thumbnailSrc: imageSource(180),
            type: "image",
          },
        ]}
      />
    );

    expect(screen.queryByRole("button", { name: /^Preview / })).toBeNull();
    expect(screen.queryByRole("img", { name: "settling.png" })).toBeNull();
    // An image still uploading shows its own thumbnail under the spinner.
    const uploadingTile = screen.getAllByTestId("image-attachment")[1]!;
    expect(uploadingTile.querySelector("img")?.getAttribute("src")).toBe(
      imageSource(60)
    );
    expect(uploadingTile.querySelector('[data-state="loading"] svg')).not.toBeNull();
    expect(
      screen.getAllByTestId("image-attachment")[0]?.querySelector("svg")
    ).not.toBeNull();
  });

  it("does not reopen a preview when the same attachment id becomes ready again", async () => {
    const user = userEvent.setup();
    const attachment: AiInputAttachment = {
      id: "image-1",
      name: "shot.png",
      thumbnailSrc: imageSource(0),
      type: "image",
    };
    const { rerender } = render(<AiInput attachments={[attachment]} />);

    await user.click(screen.getByRole("button", { name: "Preview shot.png" }));
    expect(
      await screen.findByRole("dialog", { name: "Preview image" })
    ).toBeInTheDocument();

    rerender(<AiInput attachments={[{ ...attachment, state: "loading" as const }]} />);
    await waitFor(() =>
      expect(
        screen.queryByRole("dialog", { name: "Preview image" })
      ).not.toBeInTheDocument()
    );

    rerender(<AiInput attachments={[attachment]} />);
    expect(
      screen.queryByRole("dialog", { name: "Preview image" })
    ).not.toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "Preview shot.png" }));
    expect(
      await screen.findByRole("dialog", { name: "Preview image" })
    ).toBeInTheDocument();
  });

  it("shows a video the renderer cannot decode as its file chip, with nothing to play", () => {
    render(
      <AiInput
        attachments={[
          {
            id: "video-1",
            meta: "779 KB",
            mediaSrc: "blob:clip",
            name: "clip.mp4",
            type: "video",
          },
        ]}
      />
    );

    const tile = screen.getByTestId("video-attachment");
    expect(
      screen.getByRole("button", { name: "Preview clip.mp4" })
    ).toBeInTheDocument();

    fireEvent.error(tile.querySelector("video")!);

    expect(screen.queryByTestId("video-attachment")).toBeNull();
    expect(screen.getByText("clip.mp4")).toBeVisible();
    expect(screen.getByText("779 KB")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Preview clip.mp4" })).toBeNull();
  });

  it("shows a video with sound but no decodable picture as its file chip", () => {
    render(
      <AiInput
        attachments={[
          { id: "v1", mediaSrc: "blob:clip", name: "clip.mp4", type: "video" },
          { id: "v2", mediaSrc: "blob:sound", name: "sound.mp4", type: "video" },
        ]}
      />
    );
    const [clip, sound] = screen
      .getAllByTestId("video-attachment")
      .map((tile) => tile.querySelector("video")!);
    for (const [video, width, height] of [
      [clip!, 320, 180],
      [sound!, 0, 0],
    ] as const) {
      Object.defineProperties(video, {
        duration: { value: 75 },
        videoHeight: { value: height },
        videoWidth: { value: width },
      });
      fireEvent.loadedMetadata(video);
    }

    expect(screen.getAllByTestId("video-attachment")).toHaveLength(1);
    expect(screen.getByRole("button", { name: "Preview clip.mp4" })).toHaveTextContent(
      "01:15"
    );
    expect(screen.getByText("sound.mp4")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Preview sound.mp4" })).toBeNull();
  });

  it("expands a composing small rich draft without committing the intermediate value", async () => {
    const onRichValueChange = vi.fn();
    const onValueChange = vi.fn();
    const composingText = "大傻的大傻的两回事还得看脸色 d s d s d s d sa";
    const scrollHeight = vi
      .spyOn(HTMLElement.prototype, "scrollHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        if (!this.classList.contains("ai-input-rich-editor")) return 0;
        return this.textContent === composingText
          ? AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX + 20
          : AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX;
      });

    try {
      render(
        <AiInput
          onRichValueChange={onRichValueChange}
          onValueChange={onValueChange}
          richText
          size="small"
        />
      );
      const editor = screen.getByRole("textbox", { name: "AI prompt" });

      fireEvent.compositionStart(editor, { data: composingText });
      editor.textContent = composingText;
      const composingNode = editor.firstChild;
      if (!composingNode) throw new Error("expected composing text node");
      setCaret(composingNode, composingText.length);
      fireEvent.input(editor, {
        data: composingText,
        inputType: "insertCompositionText",
      });
      await nextFrame();

      expect(editor).toHaveStyle({
        minHeight: `${AI_INPUT_SMALL_EXPANDED_TEXTAREA_MIN_HEIGHT_PX}px`,
      });
      expect(editor.style.height).toBe("");
      expect(editor.parentElement?.parentElement?.style.height).toBe(
        `calc(${AI_INPUT_SMALL_TEXTAREA_MIN_HEIGHT_PX + 20 + 36}px + var(--spacing-xs))`
      );
      expect(onValueChange).not.toHaveBeenCalled();
      expect(onRichValueChange).not.toHaveBeenCalled();

      fireEvent.compositionEnd(editor, { data: composingText });

      expect(onValueChange).toHaveBeenCalledOnce();
      expect(onRichValueChange).toHaveBeenCalledOnce();
      expect(onValueChange).toHaveBeenLastCalledWith(composingText);
      expect(onRichValueChange).toHaveBeenLastCalledWith(
        expect.objectContaining({ plainText: composingText })
      );
    } finally {
      scrollHeight.mockRestore();
    }
  });

  it("keeps the send affordance disabled and visible as a spinner while pending", () => {
    render(<AiInput submitPending value="Sending now" />);

    const send = screen.getByRole("button", { name: "Sending message" });
    expect(send).toBeDisabled();
    expect(send).toHaveAttribute("data-submit-state", "pending");
    expect(screen.getByTestId("ai-input-submit-spinner")).toBeInTheDocument();
  });

  it("updates the prompt and submits with the current value", async () => {
    const onValueChange = vi.fn();
    const onSubmit = vi.fn();
    render(<AiInput onSubmit={onSubmit} onValueChange={onValueChange} />);

    await userEvent.type(screen.getByLabelText("AI prompt"), "Build this");
    await userEvent.click(screen.getByRole("button", { name: "Send message" }));

    expect(onValueChange).toHaveBeenLastCalledWith("Build this");
    expect(onSubmit).toHaveBeenCalledWith("Build this");
  });

  it("submits with Enter and reserves Shift+Enter for a newline", async () => {
    const onSubmit = vi.fn();
    render(<AiInput onSubmit={onSubmit} />);
    const prompt = screen.getByLabelText("AI prompt");

    await userEvent.type(prompt, "Send this");
    await userEvent.keyboard("{Enter}");
    expect(onSubmit).toHaveBeenCalledWith("Send this");

    onSubmit.mockClear();
    await userEvent.keyboard("{Shift>}{Enter}{/Shift}");
    expect(onSubmit).not.toHaveBeenCalled();
    expect(prompt).toHaveValue("Send this\n");
  });

  it.each([
    { vendor: "Google Inc.", sendsImmediately: true },
    { vendor: "Apple Computer, Inc.", sendsImmediately: false },
  ])(
    "handles Enter right after an IME commit ($vendor)",
    ({ vendor, sendsImmediately }) => {
      const vendorGetter = vi
        .spyOn(window.navigator, "vendor", "get")
        .mockReturnValue(vendor);
      const onSubmit = vi.fn();
      render(<AiInput defaultValue="你好" onSubmit={onSubmit} />);
      const prompt = screen.getByLabelText("AI prompt");

      fireEvent.compositionStart(prompt);
      fireEvent.keyDown(prompt, { key: "Enter", keyCode: 229, isComposing: true });
      expect(onSubmit).not.toHaveBeenCalled();
      fireEvent.compositionEnd(prompt, { data: "你好" });

      // WebKit delivers the confirming Enter after compositionend; Chromium
      // already flagged it above, so this one is a new press.
      fireEvent.keyDown(prompt, { key: "Enter" });
      expect(onSubmit).toHaveBeenCalledTimes(sendsImmediately ? 1 : 0);
      fireEvent.keyDown(prompt, { key: "Enter" });
      expect(onSubmit).toHaveBeenCalledTimes(sendsImmediately ? 2 : 1);

      vendorGetter.mockRestore();
    }
  );

  it("renders attachments and removes them through the close affordance", async () => {
    const user = userEvent.setup();
    const onAttachmentRemove = vi.fn();
    render(
      <AiInput
        attachments={[
          { id: "file", type: "file", name: "Openai", meta: "PDF" },
          {
            id: "image",
            type: "image",
            name: "Asset",
            onRemove: vi.fn(),
          },
        ]}
        onAttachmentRemove={onAttachmentRemove}
      />
    );

    const fileName = screen.getByText("Openai");
    expect(fileName).toBeInTheDocument();
    expect(screen.getByText("PDF")).toBeInTheDocument();
    expect(fileName.closest('[data-slot="file-attachment"]')).not.toBeNull();

    // No thumbnail yet: the tile shows the image glyph on the attachment surface.
    const imageSurface = screen
      .getByTestId("image-attachment")
      .querySelector('[data-state="ready"]');
    expect(imageSurface).toContainElement(
      imageSurface!.querySelector('[data-slot="image-attachment-glyph"]')
    );

    const removeButton = screen.getByRole("button", { name: "Remove Asset" });

    await user.click(removeButton);

    expect(onAttachmentRemove).toHaveBeenCalledWith(
      expect.objectContaining({ id: "image", name: "Asset" })
    );
  });

  it("uses the shared rich editor and inserts /skill tokens", () => {
    const onValueChange = vi.fn();
    const onRichValueChange = vi.fn();
    render(
      <AiInput
        menuRegistrations={richMenus}
        onRichValueChange={onRichValueChange}
        onValueChange={onValueChange}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "/cod");
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();
    expect(screen.getByRole("option", { name: /Code Review/ })).toBeVisible();

    fireEvent.keyDown(editor, { key: "Enter" });

    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    expect(token).toHaveTextContent("Code Review");
    expect(onValueChange).toHaveBeenLastCalledWith("/code-review ");
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({
        plainText: "/code-review ",
        tokens: [
          expect.objectContaining({
            itemId: "code-review",
            menuId: "skills",
            plainText: "/code-review",
          }),
        ],
      })
    );
  });

  it("renders the first rich Shift+Enter and clears its final deletion artifact", () => {
    const onRichValueChange = vi.fn();
    const onValueChange = vi.fn();
    render(
      <AiInput
        onRichValueChange={onRichValueChange}
        onValueChange={onValueChange}
        richText
        size="small"
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    typeIntoRichEditor(editor, "hello");

    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });

    const trailingBreak = editor.querySelector("[data-ai-input-trailing-break]");
    expect(editor.textContent).toBe("hello\n");
    expect(editor.childNodes).toHaveLength(2);
    expect(trailingBreak).toHaveAttribute("aria-hidden", "true");
    expect(editor.lastChild).toBe(trailingBreak);
    expect(onValueChange).toHaveBeenLastCalledWith("hello\n");
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "hello\n" })
    );

    for (let index = 1; index < 8; index += 1) {
      fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });
    }

    const repeatedValue = `hello${"\n".repeat(8)}`;
    const selection = window.getSelection();
    expect(editor.textContent).toBe(repeatedValue);
    expect(editor.childNodes).toHaveLength(2);
    expect(editor.lastChild).toBe(trailingBreak);
    expect(selection?.isCollapsed).toBe(true);
    expect(selection?.anchorNode).toBe(editor.firstChild);
    expect(selection?.anchorOffset).toBe(repeatedValue.length);

    Object.defineProperty(editor, "scrollHeight", {
      configurable: true,
      value: 200,
    });
    editor.scrollTop = 0;
    setCaret(editor.firstChild!, "hello".length);
    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });
    expect(editor.scrollTop).toBe(0);

    editor.replaceChildren(document.createTextNode("\n"), trailingBreak!);
    fireEvent.input(editor, { inputType: "deleteContentBackward" });

    expect(editor).toBeEmptyDOMElement();
    expect(editor).toHaveAttribute("data-empty", "true");
    expect(onValueChange).toHaveBeenLastCalledWith("");
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "" })
    );
  });

  it("renders controlled rich values ending in a visible caret line", () => {
    render(<AiInput richValue={createPlainAiInputRichValue("Line\n\n")} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    expect(editor.textContent).toBe("Line\n\n");
    expect(editor.querySelectorAll("[data-ai-input-trailing-break]")).toHaveLength(1);
  });

  it("supports @plugin tokens, structured submit, and atomic deletion", () => {
    const onSubmit = vi.fn();
    const onRichSubmit = vi.fn();
    render(
      <AiInput
        menuRegistrations={richMenus}
        onRichSubmit={onRichSubmit}
        onSubmit={onSubmit}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "Ask @cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    expect(token).toHaveTextContent("Codex");

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    expect(onSubmit).toHaveBeenCalledWith("Ask @codex ");
    expect(onRichSubmit).toHaveBeenCalledWith(
      expect.objectContaining({
        plainText: "Ask @codex ",
        tokens: [expect.objectContaining({ itemId: "codex", menuId: "plugins" })],
      })
    );

    const trailingSpacer = token?.nextSibling as HTMLElement | null;
    expect(trailingSpacer).toHaveAttribute("data-ai-input-token-spacer");
    const spacerIndex = Array.from(editor.childNodes).indexOf(trailingSpacer!);
    setCaret(editor, spacerIndex + 1);
    fireEvent.keyDown(editor, { key: "Backspace" });
    expect(editor.querySelector("[data-ai-input-token]")).toBeNull();
  });

  it("shows token details above transformed ancestors and deletes a clicked active token", () => {
    const onValueChange = vi.fn();
    const onRichValueChange = vi.fn();
    render(
      <TokenTooltipPortalFixture
        onRichValueChange={onRichValueChange}
        onValueChange={onValueChange}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "Ask @cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    expect(token).not.toBeNull();
    let tokenTop = 120;
    vi.spyOn(token!, "getBoundingClientRect").mockImplementation(() => ({
      x: 80,
      y: tokenTop,
      top: tokenTop,
      right: 160,
      bottom: tokenTop + 20,
      left: 80,
      width: 80,
      height: 20,
      toJSON: () => ({}),
    }));
    vi.spyOn(
      screen.getByRole("tooltip", { hidden: true }),
      "getBoundingClientRect"
    ).mockReturnValue({
      x: 0,
      y: 0,
      top: 0,
      right: 300,
      bottom: 57,
      left: 0,
      width: 300,
      height: 57,
      toJSON: () => ({}),
    });
    expect(token).toHaveAttribute("data-active", "false");
    expect(screen.queryByRole("button", { name: "Remove Codex" })).toBeNull();

    fireEvent.mouseOver(token!);
    const tooltip = screen.getByRole("tooltip");
    expect(tooltip).toHaveTextContent("Codex");
    expect(tooltip).toHaveTextContent("Write code");
    expect(tooltip).toHaveAttribute("data-animate", "true");
    expect(tooltip).toHaveAttribute("data-placement", "above");
    expect(tooltip).toHaveAttribute("data-state", "open");
    expect(tooltip.querySelector(".ai-input-rich-token-tooltip-text")).not.toBeNull();
    const portalHost = screen.getByTestId("token-tooltip-portal-host");
    expect(tooltip.parentElement?.parentElement).toBe(portalHost);
    expect(screen.getByTestId("transformed-token-ancestor")).not.toContainElement(
      tooltip
    );

    fireEvent.mouseOut(token!, { relatedTarget: editor });
    expect(screen.queryByRole("tooltip")).toBeNull();
    expect(screen.getByRole("tooltip", { hidden: true })).toHaveAttribute(
      "data-state",
      "closed"
    );

    tokenTop = 40;
    fireEvent.focus(token!);
    expect(screen.getByRole("tooltip")).toHaveAttribute("data-animate", "false");
    expect(screen.getByRole("tooltip")).toHaveAttribute("data-placement", "below");

    fireEvent.click(token!);
    expect(token).toHaveAttribute("data-active", "true");
    expect(token).toHaveAttribute("aria-pressed", "true");

    fireEvent.keyDown(token!, { key: "Delete" });
    expect(editor.querySelector("[data-ai-input-token]")).toBeNull();
    expect(onValueChange).toHaveBeenLastCalledWith("Ask ");
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "Ask ", tokens: [] })
    );
  });

  it("keeps focus on the editor when clicking or focusing a skill token so typing and IME continue", () => {
    const onSubmit = vi.fn();
    const onValueChange = vi.fn();
    render(
      <AiInput
        menuRegistrations={richMenus}
        onSubmit={onSubmit}
        onValueChange={onValueChange}
        size="small"
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "/cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    expect(token).not.toBeNull();
    expect(token).not.toHaveAttribute("tabindex", "-1");

    // Clicking while hovered over the skill selects the pill for deletion
    // without moving focus off the contenteditable textbox.
    act(() => editor.blur());
    fireEvent.mouseOver(token!);
    expect(screen.getByRole("tooltip")).toHaveAttribute("data-state", "open");
    fireEvent.mouseDown(token!, { button: 0 });
    fireEvent.click(token!);
    expect(document.activeElement).toBe(editor);
    expect(token).toHaveAttribute("aria-pressed", "true");

    // Starting an IME composition clears the active token state immediately.
    fireEvent.compositionStart(editor);
    expect(token).toHaveAttribute("aria-pressed", "false");
    const composed = document.createTextNode("检查");
    editor.append(composed);
    setCaret(composed, composed.data.length);
    fireEvent.compositionEnd(editor);
    act(() => vi.advanceTimersByTime(100));
    expect(onValueChange).toHaveBeenLastCalledWith("/code-review 检查");

    // Even if the token <button> itself receives focus (via Tab), non-Tab keys
    // transfer focus and a collapsed caret back to the editor so native browser
    // editing, navigation, and undo handle the keystroke.
    act(() => token!.focus());
    expect(document.activeElement).toBe(token);
    expect(token).toHaveAttribute("aria-pressed", "true");
    fireEvent.keyDown(token!, { key: "!" });
    expect(document.activeElement).toBe(editor);
    expect(token).toHaveAttribute("aria-pressed", "false");

    // Clicking an inserted token while a trailing "/" trigger menu is open
    // closes the stale menu so Enter submits instead of picking a menu item.
    const trailingTrigger = document.createTextNode(" /cod");
    editor.append(trailingTrigger);
    setCaret(trailingTrigger, trailingTrigger.data.length);
    fireEvent.input(editor, { inputType: "insertText", data: "d" });
    expect(screen.getByRole("listbox")).toBeInTheDocument();
    fireEvent.mouseDown(token!, { button: 0 });
    fireEvent.click(token!);
    expect(token).toHaveAttribute("aria-pressed", "true");
    expect(screen.queryByRole("listbox")).not.toBeInTheDocument();

    // Extending selection or moving the caret away from the token clears
    // activeTokenId so Backspace does not remove the token instead of text.
    setTextRange(trailingTrigger, 0, 1);
    fireEvent.keyDown(editor, { key: "Backspace" });
    expect(editor.querySelector("[data-ai-input-token]")).toBe(token);
    expect(token).toHaveAttribute("aria-pressed", "false");

    fireEvent.click(token!);
    expect(token).toHaveAttribute("aria-pressed", "true");
    fireEvent.keyDown(editor, { key: "End" });
    expect(token).toHaveAttribute("aria-pressed", "false");

    fireEvent.keyDown(editor, { key: "Enter" });
    expect(onSubmit).toHaveBeenCalledWith("/code-review 检查 /cod");
  });

  it("keeps the highlighted menu option through ArrowDown keyup before selection", () => {
    render(<AiInput menuRegistrations={navigationMenus} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "/");
    const options = screen.getAllByRole("option");
    expect(options[0]).toHaveAttribute("aria-selected", "true");

    fireEvent.keyDown(editor, { key: "ArrowDown" });
    expect(options[1]).toHaveAttribute("aria-selected", "true");

    fireEvent.keyUp(editor, { key: "ArrowDown" });
    expect(options[1]).toHaveAttribute("aria-selected", "true");

    fireEvent.keyDown(editor, { key: "Enter" });
    expect(editor.querySelector("[data-ai-input-token]")).toHaveAttribute(
      "data-item-id",
      "beta"
    );
  });

  it("serializes a long draft once per input and reuses it on keyup", () => {
    render(<AiInput menuRegistrations={navigationMenus} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const draft = `${"A long line of context.\n".repeat(200)}/a`;
    editor.textContent = draft;
    const text = editor.firstChild;
    if (!text) throw new Error("expected editor text node");
    setCaret(text, draft.length);

    const childNodesGetter = Object.getOwnPropertyDescriptor(
      Node.prototype,
      "childNodes"
    )?.get;
    if (!childNodesGetter) throw new Error("expected Node.childNodes getter");
    let editorRootReads = 0;
    vi.spyOn(Node.prototype, "childNodes", "get").mockImplementation(function (
      this: Node
    ) {
      if (this === editor) editorRootReads += 1;
      return childNodesGetter.call(this);
    });
    const clonedRanges = vi.spyOn(Range.prototype, "cloneContents");

    fireEvent.input(editor, { data: "a", inputType: "insertText" });

    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();
    expect(editorRootReads).toBe(1);
    expect(clonedRanges).not.toHaveBeenCalled();

    fireEvent.keyUp(editor, { key: "a" });
    expect(editorRootReads).toBe(1);
    expect(clonedRanges).not.toHaveBeenCalled();
  });

  it("refreshes an open menu when its registration items change without another editor event", () => {
    const onRichValueChange = vi.fn();
    const initialMenu: AiInputMenuRegistration = {
      id: "skills",
      trigger: "/",
      label: "Skills",
      groups: [{ id: "skills", items: [{ id: "alpha", label: "Alpha" }] }],
    };
    const latestMenu: AiInputMenuRegistration = {
      id: "skills",
      trigger: "/",
      label: "Skills",
      groups: [
        {
          id: "skills",
          items: [{ id: "beta", label: "Beta", data: { revision: 2 } }],
        },
      ],
    };
    const { rerender } = render(
      <AiInput
        menuRegistrations={[initialMenu]}
        onRichValueChange={onRichValueChange}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    typeIntoRichEditor(editor, "/");
    expect(screen.getByRole("option", { name: "Alpha" })).toBeVisible();

    rerender(
      <AiInput menuRegistrations={[latestMenu]} onRichValueChange={onRichValueChange} />
    );

    expect(screen.queryByRole("option", { name: "Alpha" })).toBeNull();
    expect(screen.getByRole("option", { name: "Beta" })).toBeVisible();
    fireEvent.keyDown(editor, { key: "Enter" });
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({
        tokens: [expect.objectContaining({ itemId: "beta", data: { revision: 2 } })],
      })
    );
  });

  it("keeps an empty loading menu from submitting its raw trigger query", () => {
    const onSubmit = vi.fn();
    const loadingMenu: AiInputMenuRegistration = {
      id: "mentions",
      trigger: "@",
      label: "Mentions",
      groups: [{ id: "tasks", items: [], status: "loading" }],
    };
    render(<AiInput menuRegistrations={[loadingMenu]} onSubmit={onSubmit} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@fix");
    expect(screen.getByTestId("ai-input-menu-searching")).toHaveTextContent(
      "Searching..."
    );

    fireEvent.keyDown(editor, { key: "Enter" });
    fireEvent.keyDown(editor, { key: "Tab" });

    expect(onSubmit).not.toHaveBeenCalled();
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    expect(editor).toHaveTextContent("@fix");
  });

  it("keeps an escaped menu closed until the trigger or caret meaningfully changes", () => {
    render(<AiInput menuRegistrations={navigationMenus} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "/");
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();

    fireEvent.keyDown(editor, { key: "Escape" });
    expect(screen.queryByRole("listbox", { name: "Skills" })).toBeNull();

    fireEvent.keyUp(editor, { key: "Escape" });
    expect(screen.queryByRole("listbox", { name: "Skills" })).toBeNull();

    fireEvent.keyDown(editor, { key: "Shift" });
    fireEvent.keyUp(editor, { key: "Shift" });
    expect(screen.queryByRole("listbox", { name: "Skills" })).toBeNull();

    const triggerText = editor.firstChild as Text | null;
    if (!triggerText) throw new Error("expected trigger text");
    triggerText.appendData("a");
    setCaret(triggerText, triggerText.length);
    fireEvent.input(editor, { data: "a", inputType: "insertText" });
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();
  });

  it("submits the latest controlled rich tokens and metadata after rerender", () => {
    const onRichSubmit = vi.fn();
    const initialToken = richToken({
      data: { revision: 1 },
      instanceId: "controlled-token",
      itemId: "alpha",
      label: "Alpha",
      plainText: "/alpha",
    });
    const latestToken = richToken({
      data: { revision: 2 },
      instanceId: "controlled-token",
      itemId: "beta",
      label: "Beta",
      plainText: "/beta",
    });
    const initialValue = createAiInputRichValue([
      initialToken,
      { type: "text", text: " first" },
    ]);
    const latestValue = createAiInputRichValue([
      latestToken,
      { type: "text", text: " latest" },
    ]);
    const { rerender } = render(
      <AiInput onRichSubmit={onRichSubmit} richValue={initialValue} />
    );

    rerender(<AiInput onRichSubmit={onRichSubmit} richValue={latestValue} />);
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));

    expect(onRichSubmit).toHaveBeenCalledWith(latestValue);
  });

  it("clears a value-controlled rich editor after submit", () => {
    const ClearingHarness = () => {
      const [current, setCurrent] = useState("");
      return (
        <AiInput
          menuRegistrations={navigationMenus}
          onSubmit={() => setCurrent("")}
          onValueChange={setCurrent}
          value={current}
        />
      );
    };
    render(<ClearingHarness />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    typeIntoRichEditor(editor, "/");
    fireEvent.keyDown(editor, { key: "Enter" });
    expect(editor.querySelector("[data-ai-input-token]")).toHaveTextContent("Alpha");

    fireEvent.keyDown(editor, { key: "Enter" });

    expect(editor).toHaveTextContent(/^$/);
    expect(editor).toHaveAttribute("data-empty", "true");
  });

  it("reconciles a rejected controlled edit when rerendered with the same object", () => {
    const onRichSubmit = vi.fn();
    const value = createAiInputRichValue([
      richToken({ instanceId: "controlled-token" }),
      { type: "text", text: " draft" },
    ]);
    const { rerender } = render(
      <AiInput onRichSubmit={onRichSubmit} richValue={value} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const draftText = Array.from(editor.childNodes).find(
      (node) => node.nodeType === Node.TEXT_NODE && node.textContent === "draft"
    ) as Text | undefined;
    if (!draftText) throw new Error("expected controlled draft text");
    draftText.appendData("!");
    setCaret(draftText, draftText.length);
    fireEvent.input(editor, { data: "!", inputType: "insertText" });

    rerender(<AiInput onRichSubmit={onRichSubmit} richValue={value} />);

    expect(editor).not.toHaveTextContent("!");
    expect(editor.lastChild).toHaveTextContent(/^draft$/);
    expect(editor.querySelector("[data-ai-input-token]")).toHaveTextContent("Alpha");

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    expect(onRichSubmit).toHaveBeenCalledWith(value);
  });

  it("distinguishes controlled token fields that contain signature delimiters", () => {
    const first = createAiInputRichValue([
      richToken({
        description: "Gamma",
        instanceId: "delimiter-token",
        label: "Alpha:Beta",
      }),
    ]);
    const latest = createAiInputRichValue([
      richToken({
        description: "Beta:Gamma",
        instanceId: "delimiter-token",
        label: "Alpha",
      }),
    ]);
    const { rerender } = render(<AiInput richValue={first} />);

    rerender(<AiInput richValue={latest} />);

    expect(
      screen
        .getByRole("textbox", { name: "AI prompt" })
        .querySelector("[data-ai-input-token]")
    ).toHaveTextContent(/^Alpha$/);
  });

  it("does not activate or delete restored tokens or open menus while disabled", () => {
    const onRichValueChange = vi.fn();
    const onValueChange = vi.fn();
    const value = createAiInputRichValue([
      richToken({ instanceId: "disabled-token" }),
      { type: "text", text: " /" },
    ]);
    render(
      <AiInput
        disabled
        menuRegistrations={navigationMenus}
        onRichValueChange={onRichValueChange}
        onValueChange={onValueChange}
        richValue={value}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    if (!token) throw new Error("expected restored token");

    fireEvent.click(token);
    expect(token).toHaveAttribute("aria-pressed", "false");
    fireEvent.keyDown(token, { key: "Delete" });
    expect(editor.querySelector("[data-ai-input-token]")).toBe(token);

    const triggerText = Array.from(editor.childNodes).find(
      (node) => node.nodeType === Node.TEXT_NODE && node.textContent === "/"
    );
    if (!triggerText) throw new Error("expected restored trigger text");
    setCaret(triggerText, 1);
    fireEvent.keyUp(editor, { key: "/" });

    expect(screen.queryByRole("listbox", { name: "Skills" })).toBeNull();
    expect(onValueChange).not.toHaveBeenCalled();
    expect(onRichValueChange).not.toHaveBeenCalled();
  });

  it("inserts editable menu text without submitting or replacing surrounding draft", () => {
    const onSubmit = vi.fn();
    const onValueChange = vi.fn();
    render(
      <AiInput
        onSubmit={onSubmit}
        onValueChange={onValueChange}
        menuRegistrations={[
          {
            id: "commands",
            trigger: "/",
            label: "Commands",
            groups: [
              {
                id: "commands",
                items: [
                  {
                    id: "status",
                    label: "Status",
                    insertText: "<salix-command>status</salix-command>",
                  },
                ],
              },
            ],
          },
        ]}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    typeIntoRichEditor(editor, "before /status after");
    setCaret(editor.firstChild!, "before /status".length);
    fireEvent.keyUp(editor, { key: "ArrowLeft" });
    fireEvent.input(editor, { inputType: "insertText", data: "s" });
    fireEvent.keyDown(editor, { key: "Enter" });
    expect(onValueChange).toHaveBeenLastCalledWith(
      "before <salix-command>status</salix-command> after"
    );
    expect(editor.querySelector("[data-ai-input-token]")).toBeNull();
    expect(onSubmit).not.toHaveBeenCalled();
  });

  it("avoids restored token id collisions and deletes the selected occurrence", () => {
    const onRichValueChange = vi.fn();
    const value = createAiInputRichValue([
      richToken({
        data: { source: "restored" },
        instanceId: "skills-alpha-1",
        itemId: "alpha",
        label: "Restored Alpha",
        plainText: "/alpha",
      }),
      { type: "text", text: " /" },
    ]);
    const ControlledHarness = () => {
      const [current, setCurrent] = useState(value);
      return (
        <AiInput
          menuRegistrations={navigationMenus}
          onRichValueChange={(next) => {
            onRichValueChange(next);
            setCurrent(next);
          }}
          richValue={current}
        />
      );
    };
    render(<ControlledHarness />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const triggerText = Array.from(editor.childNodes).find(
      (node) => node.nodeType === Node.TEXT_NODE && node.textContent === "/"
    );
    if (!triggerText) throw new Error("expected restored trigger text");
    setCaret(triggerText, 1);
    fireEvent.input(editor, { data: "/", inputType: "insertText" });
    fireEvent.keyDown(editor, { key: "Enter" });

    const tokens = Array.from(
      editor.querySelectorAll<HTMLElement>("[data-ai-input-token]")
    );

    expect(tokens).toHaveLength(2);
    expect(tokens[0]).toHaveTextContent("Restored Alpha");
    expect(tokens[1]).toHaveTextContent("Alpha");
    expect(new Set(tokens.map((token) => token.dataset.aiInputToken)).size).toBe(2);

    fireEvent.click(tokens[1]!);
    fireEvent.keyDown(tokens[1]!, { key: "Delete" });

    const remainingTokens = Array.from(
      editor.querySelectorAll<HTMLElement>("[data-ai-input-token]")
    );
    expect(remainingTokens).toHaveLength(1);
    expect(remainingTokens[0]).toHaveTextContent("Restored Alpha");
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({
        plainText: "/alpha ",
        tokens: [expect.objectContaining({ data: { source: "restored" } })],
      })
    );
  });

  it("preserves a newline adjacent to a deleted restored token", () => {
    const onRichValueChange = vi.fn();
    const value = createAiInputRichValue([
      richToken({ instanceId: "line-token" }),
      { type: "text", text: "\nNext line" },
    ]);
    render(<AiInput onRichValueChange={onRichValueChange} richValue={value} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    if (!token) throw new Error("expected restored token");

    fireEvent.click(token);
    fireEvent.keyDown(token, { key: "Delete" });

    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "\nNext line", tokens: [] })
    );
  });

  it("includes restored token plain text in the shouldOpen context", () => {
    const shouldOpen = vi.fn(() => true);
    const menu: AiInputMenuRegistration = {
      id: "plugins",
      trigger: "@",
      label: "Plugins",
      groups: [
        {
          id: "plugins",
          items: [{ id: "codex", label: "Codex" }],
        },
      ],
      shouldOpen,
    };
    const value = createAiInputRichValue([
      richToken({ instanceId: "context-token" }),
      { type: "text", text: " @" },
    ]);
    render(<AiInput menuRegistrations={[menu]} richValue={value} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const triggerText = Array.from(editor.childNodes).find(
      (node) => node.nodeType === Node.TEXT_NODE && node.textContent === "@"
    );
    if (!triggerText) throw new Error("expected restored trigger text");

    setCaret(triggerText, 1);
    fireEvent.keyUp(editor, { key: "@" });

    expect(shouldOpen).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "/alpha @" })
    );
  });

  it("uses metadata-only controlled richValue updates on the next edit", () => {
    const onRichValueChange = vi.fn();
    const initialToken = richToken({
      data: { revision: 1 },
      instanceId: "metadata-token",
    });
    const latestToken = richToken({
      data: { revision: 2 },
      instanceId: "metadata-token",
    });
    const initialValue = createAiInputRichValue([
      initialToken,
      { type: "text", text: " draft" },
    ]);
    const latestValue = createAiInputRichValue([
      latestToken,
      { type: "text", text: " draft" },
    ]);
    const { rerender } = render(
      <AiInput onRichValueChange={onRichValueChange} richValue={initialValue} />
    );

    rerender(<AiInput onRichValueChange={onRichValueChange} richValue={latestValue} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const draftText = Array.from(editor.childNodes).find(
      (node) => node.nodeType === Node.TEXT_NODE && node.textContent === "draft"
    ) as Text | undefined;
    if (!draftText) throw new Error("expected restored draft text");
    draftText.appendData("!");
    setCaret(draftText, draftText.length);
    fireEvent.input(editor, { data: "!", inputType: "insertText" });

    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({
        plainText: "/alpha draft!",
        tokens: [expect.objectContaining({ data: { revision: 2 } })],
      })
    );
  });

  it("inserts only plain text from rich content dropped into the editor", () => {
    const onRichValueChange = vi.fn();
    const onValueChange = vi.fn();
    const getData = vi.fn((format: string) =>
      format === "text/plain" ? "Dropped text" : "<strong>Dropped text</strong>"
    );
    render(
      <AiInput
        onRichValueChange={onRichValueChange}
        onValueChange={onValueChange}
        richText
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    setCaret(editor, 0);

    fireEvent.drop(editor, {
      dataTransfer: {
        getData,
        types: ["text/html", "text/plain"],
      },
    });

    expect(getData).toHaveBeenCalledWith("text/plain");
    expect(editor.querySelector("strong")).toBeNull();
    expect(onValueChange).toHaveBeenLastCalledWith("Dropped text");
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "Dropped text", tokens: [] })
    );
  });

  it("shows the drop overlay and disables actions while files are dragged over", () => {
    const onDropFiles = vi.fn();
    render(
      <AiInput
        onAccessPress={vi.fn()}
        onAttachPress={vi.fn()}
        onDropFiles={onDropFiles}
        onVoicePress={vi.fn()}
        showAccessButton
      />
    );
    const shell = getDropShell();
    const overlay = getDropOverlay();
    const textarea = screen.getByRole("textbox", { name: "AI prompt" });

    expect(textarea).toHaveAttribute(
      "placeholder",
      "Type / for commands, @ for context"
    );
    expect(shell).not.toHaveAttribute("data-drop-active");
    expect(overlay).not.toHaveAttribute("data-drop-active");
    expect(overlay).toHaveTextContent("Drop anything here");
    expect(overlay).toHaveTextContent("Docs, images, videos and more");
    expect(screen.getByRole("button", { name: "Add attachment" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Full-access" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();

    fireEvent.dragEnter(shell, { dataTransfer: createFilesDataTransfer() });

    expect(shell).toHaveAttribute("data-drop-active", "true");
    expect(overlay).toHaveAttribute("data-drop-active", "true");
    expect(textarea).toHaveAttribute(
      "placeholder",
      "Type / for commands, @ for context"
    );
    expect(screen.getByRole("button", { name: "Add attachment" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Full-access" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Voice input" })).toBeDisabled();
  });

  it("keeps dropActive across nested dragenter/dragleave until the shell is left", () => {
    render(
      <AiInput
        onAccessPress={vi.fn()}
        onAttachPress={vi.fn()}
        onDropFiles={vi.fn()}
        onVoicePress={vi.fn()}
      />
    );
    const shell = getDropShell();
    const overlay = getDropOverlay();
    const child = screen.getByRole("textbox", { name: "AI prompt" });
    const transfer = createFilesDataTransfer();

    fireEvent.dragEnter(shell, { dataTransfer: transfer });
    expect(shell).toHaveAttribute("data-drop-active", "true");
    expect(overlay).toHaveAttribute("data-drop-active", "true");
    expect(child).toHaveAttribute("placeholder", "Type / for commands, @ for context");

    fireEvent.dragEnter(child, { dataTransfer: transfer });
    fireEvent.dragLeave(child, { dataTransfer: transfer });
    expect(shell).toHaveAttribute("data-drop-active", "true");
    expect(overlay).toHaveAttribute("data-drop-active", "true");

    fireEvent.dragLeave(shell, { dataTransfer: transfer });
    expect(shell).not.toHaveAttribute("data-drop-active");
    expect(overlay).not.toHaveAttribute("data-drop-active");
    expect(child).toHaveAttribute("placeholder", "Type / for commands, @ for context");
  });

  it("clears dropActive when dragleave omits file metadata", () => {
    render(<AiInput onDropFiles={vi.fn()} />);
    const shell = getDropShell();
    const overlay = getDropOverlay();

    fireEvent.dragEnter(shell, { dataTransfer: createFilesDataTransfer() });
    expect(shell).toHaveAttribute("data-drop-active", "true");

    fireEvent.dragLeave(shell, { dataTransfer: createEmptyDataTransfer() });
    expect(shell).not.toHaveAttribute("data-drop-active");
    expect(overlay).not.toHaveAttribute("data-drop-active");
  });

  it("calls onDropFiles with the DataTransfer and clears dropActive", () => {
    const onDropFiles = vi.fn();
    const transfer = createFilesDataTransfer([
      new File(["payload"], "note.txt", { type: "text/plain" }),
    ]);
    render(
      <AiInput
        onAccessPress={vi.fn()}
        onAttachPress={vi.fn()}
        onDropFiles={onDropFiles}
        onVoicePress={vi.fn()}
      />
    );
    const shell = getDropShell();
    const overlay = getDropOverlay();
    const textarea = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.dragEnter(shell, { dataTransfer: transfer });
    expect(shell).toHaveAttribute("data-drop-active", "true");
    expect(overlay).toHaveAttribute("data-drop-active", "true");
    expect(textarea).toHaveAttribute(
      "placeholder",
      "Type / for commands, @ for context"
    );

    fireEvent.drop(shell, { dataTransfer: transfer });

    expect(onDropFiles).toHaveBeenCalledOnce();
    expect(onDropFiles.mock.calls[0]?.[0]).toMatchObject({
      types: expect.arrayContaining(["Files"]),
    });
    expect(shell).not.toHaveAttribute("data-drop-active");
    expect(overlay).not.toHaveAttribute("data-drop-active");
    expect(textarea).toHaveAttribute(
      "placeholder",
      "Type / for commands, @ for context"
    );
  });

  it("does not activate the drop overlay for text-only drags", () => {
    render(
      <AiInput
        onAccessPress={vi.fn()}
        onAttachPress={vi.fn()}
        onDropFiles={vi.fn()}
        onVoicePress={vi.fn()}
      />
    );
    const shell = getDropShell();
    const overlay = getDropOverlay();
    const textarea = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.dragEnter(shell, {
      dataTransfer: {
        types: ["text/plain"],
        getData: () => "hello",
        files: [],
      },
    });

    expect(shell).not.toHaveAttribute("data-drop-active");
    expect(overlay).not.toHaveAttribute("data-drop-active");
    expect(textarea).toHaveAttribute(
      "placeholder",
      "Type / for commands, @ for context"
    );
  });

  it.each([false, true])(
    "attaches context-menu clipboard files without changing text (rich=%s)",
    async (richText) => {
      const file = new File(["png"], "shot.png", { type: "image/png" });
      const readText = vi.fn(async () => "must not insert");
      const onPasteFiles = vi.fn();
      const onValueChange = vi.fn();
      vi.stubGlobal(
        "DataTransfer",
        class {
          files: File[] = [];
          items = { add: (item: File) => this.files.push(item) };
        }
      );
      try {
        render(
          <AiInput
            defaultValue="keep draft"
            richText={richText}
            clipboard={{ readFiles: async () => [file], readText, writeText: vi.fn() }}
            onPasteFiles={onPasteFiles}
            onValueChange={onValueChange}
          />
        );
        const editor = screen.getByRole("textbox", { name: "AI prompt" });
        fireEvent.contextMenu(editor);
        await userEvent.click(screen.getByRole("menuitem", { name: "Paste" }));
        await waitFor(() => expect(onPasteFiles).toHaveBeenCalledOnce());
        expect(onPasteFiles.mock.calls[0]?.[0].files).toEqual([file]);
        expect(readText).not.toHaveBeenCalled();
        expect(onValueChange).not.toHaveBeenCalled();
      } finally {
        vi.unstubAllGlobals();
      }
    }
  );

  it.each([false, true])(
    "keeps context-menu text paste when image reads are denied (rich=%s)",
    async (richText) => {
      const onPasteFiles = vi.fn();
      const onValueChange = vi.fn();
      render(
        <AiInput
          richText={richText}
          onPasteFiles={onPasteFiles}
          onValueChange={onValueChange}
          clipboard={{
            readFiles: async () => {
              throw new Error("Denied");
            },
            readText: async () => "plain text",
            writeText: vi.fn(),
          }}
        />
      );
      fireEvent.contextMenu(screen.getByRole("textbox", { name: "AI prompt" }));
      await userEvent.click(screen.getByRole("menuitem", { name: "Paste" }));
      await waitFor(() => expect(onValueChange).toHaveBeenCalledWith("plain text"));
      expect(onPasteFiles).not.toHaveBeenCalled();
    }
  );

  it("routes a paste carrying files to onPasteFiles instead of the prompt", () => {
    const onPasteFiles = vi.fn();
    const onValueChange = vi.fn();
    render(
      <AiInput onPasteFiles={onPasteFiles} onValueChange={onValueChange} richText />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    setCaret(editor, 0);

    fireEvent.paste(editor, {
      clipboardData: createFilesDataTransfer([
        new File(["payload"], "note.txt", { type: "text/plain" }),
      ]),
    });

    expect(onPasteFiles).toHaveBeenCalledOnce();
    expect(onPasteFiles.mock.calls[0]?.[0]).toMatchObject({
      types: expect.arrayContaining(["Files"]),
    });
    // The paste is consumed as an attach, so any text riding along with the
    // files stays out of the prompt.
    expect(onValueChange).not.toHaveBeenCalled();
    expect(editor).toHaveTextContent("");
  });

  it("leaves a text-only paste to the editor when onPasteFiles is set", () => {
    const onPasteFiles = vi.fn();
    const onValueChange = vi.fn();
    render(
      <AiInput onPasteFiles={onPasteFiles} onValueChange={onValueChange} richText />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    setCaret(editor, 0);

    fireEvent.paste(editor, {
      clipboardData: { ...createEmptyDataTransfer(), getData: () => "pasted text" },
    });

    expect(onPasteFiles).not.toHaveBeenCalled();
    expect(onValueChange).toHaveBeenCalledWith("pasted text");
  });

  it("lets the host take a text paste from the keyboard or the edit menu", async () => {
    const onPasteText = vi.fn((text: string) => text.startsWith("long"));
    const onValueChange = vi.fn();
    render(
      <AiInput
        clipboard={{ readText: async () => "long from menu", writeText: vi.fn() }}
        onPasteText={onPasteText}
        onValueChange={onValueChange}
        richText
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    setCaret(editor, 0);

    fireEvent.paste(editor, {
      clipboardData: { ...createEmptyDataTransfer(), getData: () => "long paste" },
    });
    expect(onPasteText).toHaveBeenLastCalledWith("long paste");
    expect(onValueChange).not.toHaveBeenCalled();

    fireEvent.contextMenu(editor);
    await userEvent.click(screen.getByRole("menuitem", { name: "Paste" }));
    await waitFor(() => expect(onPasteText).toHaveBeenLastCalledWith("long from menu"));
    expect(onValueChange).not.toHaveBeenCalled();

    // Text the host declines goes into the prompt as usual.
    setCaret(editor, 0);
    fireEvent.paste(editor, {
      clipboardData: { ...createEmptyDataTransfer(), getData: () => "short" },
    });
    expect(onValueChange).toHaveBeenCalledWith("short");
  });

  it("lets a caller onPaste preempt file intake", () => {
    const onPaste = vi.fn((event: { preventDefault: () => void }) => {
      event.preventDefault();
    });
    const onPasteFiles = vi.fn();
    render(<AiInput onPaste={onPaste} onPasteFiles={onPasteFiles} richText />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.paste(editor, { clipboardData: createFilesDataTransfer() });

    expect(onPaste).toHaveBeenCalledOnce();
    expect(onPasteFiles).not.toHaveBeenCalled();
  });

  it("routes a paste carrying files to onPasteFiles in plain mode", () => {
    const onPasteFiles = vi.fn();
    const onValueChange = vi.fn();
    render(<AiInput onPasteFiles={onPasteFiles} onValueChange={onValueChange} />);
    const textarea = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.paste(textarea, { clipboardData: createFilesDataTransfer() });

    expect(onPasteFiles).toHaveBeenCalledOnce();
    expect(onValueChange).not.toHaveBeenCalled();
  });

  it("exposes menu state through aria-expanded", () => {
    render(<AiInput menuRegistrations={navigationMenus} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    expect(editor).toHaveAttribute("aria-expanded", "false");
    typeIntoRichEditor(editor, "/");
    expect(editor).toHaveAttribute("aria-expanded", "true");

    fireEvent.keyDown(editor, { key: "Escape" });
    fireEvent.keyUp(editor, { key: "Escape" });
    expect(editor).toHaveAttribute("aria-expanded", "false");
  });

  it("forwards inherited textarea attributes and caller events in rich mode", () => {
    const onBlur = vi.fn();
    const onCompositionEnd = vi.fn();
    const onCompositionStart = vi.fn();
    const onFocus = vi.fn();
    const onKeyDown = vi.fn();
    const onKeyUp = vi.fn();
    const onPaste = vi.fn();
    render(
      <AiInput
        aria-describedby="prompt-help"
        data-surface="conversation-composer"
        id="conversation-prompt"
        onBlur={onBlur}
        onCompositionEnd={onCompositionEnd}
        onCompositionStart={onCompositionStart}
        onFocus={onFocus}
        onKeyDown={onKeyDown}
        onKeyUp={onKeyUp}
        onPaste={onPaste}
        richText
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    expect(editor).toHaveAttribute("id", "conversation-prompt");
    expect(editor).toHaveAttribute("data-surface", "conversation-composer");
    expect(editor).toHaveAttribute("aria-describedby", "prompt-help");

    fireEvent.focus(editor);
    fireEvent.compositionStart(editor, { data: "中" });
    fireEvent.compositionEnd(editor, { data: "中" });
    fireEvent.keyDown(editor, { key: "ArrowLeft" });
    fireEvent.keyUp(editor, { key: "ArrowLeft" });
    setCaret(editor, 0);
    fireEvent.paste(editor, {
      clipboardData: { getData: () => "pasted text" },
    });
    fireEvent.blur(editor);

    expect(onFocus).toHaveBeenCalledOnce();
    expect(onCompositionStart).toHaveBeenCalledOnce();
    expect(onCompositionEnd).toHaveBeenCalledOnce();
    expect(onKeyDown).toHaveBeenCalledOnce();
    expect(onKeyUp).toHaveBeenCalledOnce();
    expect(onPaste).toHaveBeenCalledOnce();
    expect(onBlur).toHaveBeenCalledOnce();
  });

  it("honors caller keydown cancellation in rich mode", () => {
    const onKeyDown = vi.fn((event: React.KeyboardEvent<HTMLElement>) => {
      event.preventDefault();
    });
    const onSubmit = vi.fn();
    render(
      <AiInput
        defaultValue="Do not submit"
        onKeyDown={onKeyDown}
        onSubmit={onSubmit}
        richText
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.keyDown(editor, { key: "Enter" });

    expect(onKeyDown).toHaveBeenCalledOnce();
    expect(onSubmit).not.toHaveBeenCalled();
  });

  it("clears composition state even when the caller cancels compositionend", () => {
    const onCompositionEnd = vi.fn((event: React.CompositionEvent<HTMLElement>) => {
      event.preventDefault();
    });
    render(
      <AiInput
        menuRegistrations={navigationMenus}
        onCompositionEnd={onCompositionEnd}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    editor.textContent = "/old";
    const initialTriggerText = editor.firstChild;
    if (!initialTriggerText) throw new Error("expected initial trigger text");
    setCaret(initialTriggerText, 4);
    fireEvent.input(editor, { data: "d", inputType: "insertText" });

    fireEvent.compositionStart(editor, { data: "/" });
    editor.textContent = "/";
    const composedTriggerText = editor.firstChild;
    if (!composedTriggerText) throw new Error("expected composed trigger text");
    setCaret(composedTriggerText, 1);
    fireEvent.input(editor, { data: "/", inputType: "insertCompositionText" });
    fireEvent.compositionEnd(editor, { data: "/" });
    fireEvent.keyUp(editor, { key: "/" });

    expect(onCompositionEnd).toHaveBeenCalledOnce();
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();
  });

  it("keeps rich readOnly prompts immutable and focusable", () => {
    const onRichValueChange = vi.fn();
    const onRichSubmit = vi.fn();
    const value = createAiInputRichValue([
      richToken({ instanceId: "readonly-token" }),
      { type: "text", text: " draft" },
    ]);
    render(
      <AiInput
        onRichSubmit={onRichSubmit}
        onRichValueChange={onRichValueChange}
        readOnly
        richValue={value}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    if (!token) throw new Error("expected restored token");

    expect(editor).toHaveAttribute("contenteditable", "false");
    expect(editor).toHaveAttribute("aria-readonly", "true");
    expect(editor).toHaveAttribute("tabindex", "0");

    fireEvent.click(token);
    fireEvent.keyDown(token, { key: "Delete" });
    expect(editor.querySelector("[data-ai-input-token]")).toBe(token);
    expect(onRichValueChange).not.toHaveBeenCalled();

    fireEvent.keyDown(editor, { key: "Enter" });
    expect(onRichSubmit).toHaveBeenCalledWith(value);
  });

  it("enforces maxLength against the rich plain-text value", () => {
    const onRichValueChange = vi.fn();
    const onValueChange = vi.fn();
    render(
      <AiInput
        defaultValue="12345"
        maxLength={5}
        onRichValueChange={onRichValueChange}
        onValueChange={onValueChange}
        richText
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const text = editor.firstChild as Text | null;
    if (!text) throw new Error("expected initial rich text");
    text.appendData("6");
    setCaret(text, text.length);

    fireEvent.input(editor, { data: "6", inputType: "insertText" });

    expect(editor).toHaveTextContent(/^12345$/);
    expect(onValueChange).not.toHaveBeenCalledWith("123456");
    expect(onRichValueChange).not.toHaveBeenCalledWith(
      expect.objectContaining({ plainText: "123456" })
    );
  });

  it("preserves rich tokens when rolling back an over-limit paste", () => {
    const onRichValueChange = vi.fn();
    const onValueChange = vi.fn();
    render(
      <AiInput
        maxLength={7}
        menuRegistrations={navigationMenus}
        onRichValueChange={onRichValueChange}
        onValueChange={onValueChange}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    typeIntoRichEditor(editor, "/");
    fireEvent.keyDown(editor, { key: "Enter" });
    expect(editor.querySelector("[data-ai-input-token]")).toHaveTextContent("Alpha");

    fireEvent.paste(editor, {
      clipboardData: { getData: () => "too long" },
    });

    expect(editor).toHaveTextContent(/^Alpha$/);
    expect(editor.querySelector("[data-ai-input-token]")).toHaveTextContent("Alpha");
    expect(onValueChange).not.toHaveBeenCalledWith("/alpha too long");
    expect(onRichValueChange).not.toHaveBeenCalledWith(
      expect.objectContaining({ plainText: "/alpha too long" })
    );
  });

  it("allows an initially over-limit rich value to be shortened", () => {
    const onValueChange = vi.fn();
    render(
      <AiInput
        defaultValue="1234567890"
        maxLength={5}
        onValueChange={onValueChange}
        richText
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const text = editor.firstChild as Text | null;
    if (!text) throw new Error("expected over-limit initial text");
    text.deleteData(text.length - 1, 1);
    setCaret(text, text.length);

    fireEvent.input(editor, { inputType: "deleteContentBackward" });

    expect(editor).toHaveTextContent(/^123456789$/);
    expect(onValueChange).toHaveBeenLastCalledWith("123456789");
  });

  it("opens the text-edit context menu at the pointer in rich mode", async () => {
    const user = userEvent.setup();
    render(<AiInput defaultValue="Hello world" richText />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const textNode = editor.firstChild;
    if (!textNode) throw new Error("expected editor text");
    setTextRange(textNode, 0, 5);

    vi.spyOn(editor, "getBoundingClientRect").mockReturnValue({
      x: 100,
      y: 200,
      top: 200,
      right: 500,
      bottom: 244,
      left: 100,
      width: 400,
      height: 44,
      toJSON: () => ({}),
    });

    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: 220,
      clientY: 218,
    });
    fireEvent(editor, contextMenuEvent);

    expect(contextMenuEvent.defaultPrevented).toBe(true);
    expect(editor).toHaveAttribute("data-context-menu-open", "true");
    expect(screen.getByRole("menuitem", { name: "Copy" })).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Paste" })).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Cut" })).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Select All" })).toBeInTheDocument();
    expect(
      screen.getByRole("menu").closest('[data-slot="menu-popover"]')
    ).toHaveAttribute("data-animation", "anchor");
    expect(getMenuPointerOffsets(editor, 220, 218)).toEqual({
      crossOffset: 18,
      offset: expect.any(Number),
    });

    await user.keyboard("{Escape}");
    await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
    expect(editor).toHaveAttribute("data-context-menu-open", "false");
    expect(editor).toHaveFocus();
  });

  it("disables cut and copy when the rich selection is collapsed", () => {
    render(<AiInput defaultValue="Hello world" richText />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const textNode = editor.firstChild;
    if (!textNode) throw new Error("expected editor text");
    setCaret(textNode, 2);

    fireEvent.contextMenu(editor);

    expect(screen.getByRole("menuitem", { name: "Cut" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );
    expect(screen.getByRole("menuitem", { name: "Copy" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );
    expect(screen.getByRole("menuitem", { name: "Paste" })).not.toHaveAttribute(
      "aria-disabled",
      "true"
    );
  });

  it("cuts, copies, pastes, and selects all from the rich edit menu", async () => {
    const user = userEvent.setup();
    const writeText = vi.fn().mockResolvedValue(undefined);
    const readText = vi.fn().mockResolvedValue("pasted");

    const onValueChange = vi.fn();
    render(
      <AiInput
        clipboard={{ readText, writeText }}
        defaultValue="Hello world"
        onValueChange={onValueChange}
        richText
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const textNode = editor.firstChild;
    if (!textNode) throw new Error("expected editor text");
    setTextRange(textNode, 0, 5);

    fireEvent.contextMenu(editor);
    await user.click(screen.getByRole("menuitem", { name: "Copy" }));
    expect(writeText).toHaveBeenCalledWith("Hello");

    setTextRange(editor.firstChild as Text, 0, 5);
    fireEvent.contextMenu(editor);
    await user.click(screen.getByRole("menuitem", { name: "Cut" }));
    await waitFor(() => expect(onValueChange).toHaveBeenCalledWith(" world"));
    expect(writeText).toHaveBeenLastCalledWith("Hello");

    setCaret(editor.firstChild as Text, 0);
    fireEvent.contextMenu(editor);
    await user.click(screen.getByRole("menuitem", { name: "Paste" }));
    await waitFor(() =>
      expect(onValueChange).toHaveBeenCalledWith(expect.stringContaining("pasted"))
    );
    expect(readText).toHaveBeenCalled();

    fireEvent.contextMenu(editor);
    await user.click(screen.getByRole("menuitem", { name: "Select All" }));
    await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
    await nextFrame();
    await nextFrame();
    const selection = window.getSelection();
    expect(selection?.isCollapsed).toBe(false);
    expect(selection?.toString()).toBe(editor.textContent);
  });

  it("does not open the custom edit menu when the rich editor is disabled", () => {
    render(<AiInput defaultValue="Hello" disabled richText />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
    });
    fireEvent(editor, contextMenuEvent);

    expect(contextMenuEvent.defaultPrevented).toBe(false);
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
    expect(editor).toHaveAttribute("data-context-menu-open", "false");
  });

  it("opens the text-edit context menu for the textarea fallback", async () => {
    const user = userEvent.setup();
    render(<AiInput defaultValue="Plain prompt" />);
    const textarea = screen.getByRole("textbox", {
      name: "AI prompt",
    }) as HTMLTextAreaElement;
    textarea.focus();
    textarea.setSelectionRange(0, 5);

    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: 40,
      clientY: 12,
    });
    fireEvent(textarea, contextMenuEvent);

    expect(contextMenuEvent.defaultPrevented).toBe(true);
    expect(textarea).toHaveAttribute("data-context-menu-open", "true");
    expect(screen.getByRole("menuitem", { name: "Cut" })).toBeInTheDocument();

    await user.keyboard("{Escape}");
    await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
    expect(textarea).toHaveFocus();
  });

  it("keeps textarea context-menu Paste within maxLength", async () => {
    const user = userEvent.setup();
    const onValueChange = vi.fn();
    const readText = vi.fn(async () => "6789");
    render(
      <AiInput
        clipboard={{ readText, writeText: vi.fn() }}
        defaultValue="12345"
        maxLength={5}
        onValueChange={onValueChange}
      />
    );
    const textarea = screen.getByRole("textbox", {
      name: "AI prompt",
    }) as HTMLTextAreaElement;
    textarea.focus();
    textarea.setSelectionRange(3, 5);

    fireEvent.contextMenu(textarea);
    await user.click(screen.getByRole("menuitem", { name: "Paste" }));

    await waitFor(() => expect(onValueChange).toHaveBeenLastCalledWith("12367"));
    await waitFor(() => expect(textarea).toHaveValue("12367"));
    expect(readText).toHaveBeenCalledOnce();
    await waitFor(() => {
      expect(textarea.selectionStart).toBe(5);
      expect(textarea.selectionEnd).toBe(5);
    });
  });
});

const richMenus: AiInputMenuRegistration[] = [
  {
    id: "skills",
    trigger: "/",
    label: "Skills",
    groups: [
      {
        id: "skills",
        items: [
          {
            id: "code-review",
            label: "Code Review",
            description: "Review pull requests",
          },
        ],
      },
    ],
  },
  {
    id: "plugins",
    trigger: "@",
    label: "Plugins",
    groups: [
      {
        id: "plugins",
        items: [{ id: "codex", label: "Codex", description: "Write code" }],
      },
    ],
  },
];

const navigationMenus: AiInputMenuRegistration[] = [
  {
    id: "skills",
    trigger: "/",
    label: "Skills",
    groups: [
      {
        id: "skills",
        items: [
          { id: "alpha", label: "Alpha" },
          { id: "beta", label: "Beta" },
        ],
      },
    ],
  },
];

function richToken(
  overrides: Partial<AiInputRichTokenSegment> = {}
): AiInputRichTokenSegment {
  return {
    type: "token",
    instanceId: "alpha-token",
    menuId: "skills",
    itemId: "alpha",
    trigger: "/",
    label: "Alpha",
    plainText: "/alpha",
    ...overrides,
  };
}

function createFilesDataTransfer(
  files: File[] = [new File(["x"], "a.txt", { type: "text/plain" })]
) {
  const items = files.map((file) => ({
    kind: "file" as const,
    type: file.type,
    getAsFile: () => file,
    webkitGetAsEntry: () => null,
  }));
  return {
    types: ["Files"],
    files,
    items,
    dropEffect: "none",
    effectAllowed: "all" as const,
    getData: () => "",
    setData: () => {},
    clearData: () => {},
    setDragImage: () => {},
  };
}

function createEmptyDataTransfer() {
  return {
    types: [],
    files: [],
    items: [],
    dropEffect: "none",
    effectAllowed: "all" as const,
    getData: () => "",
    setData: () => {},
    clearData: () => {},
    setDragImage: () => {},
  };
}

function getDropShell() {
  return screen.getByTestId("ai-input-shell");
}

function getDropOverlay() {
  return screen.getByTestId("ai-input-drop-overlay");
}

/** Lets the composer's next-frame measurement run. */
/** Runs the next frame of the test clock and what it starts. */
async function nextFrame() {
  await act(() => vi.advanceTimersToNextFrame());
}

function typeIntoRichEditor(editor: HTMLElement, text: string) {
  editor.textContent = text;
  const textNode = editor.firstChild;
  if (!textNode) throw new Error("expected editor text node");
  setCaret(textNode, text.length);
  fireEvent.input(editor, { inputType: "insertText", data: text.at(-1) });
}

function setCaret(node: Node, offset: number) {
  const selection = window.getSelection();
  const range = document.createRange();
  range.setStart(node, offset);
  range.collapse(true);
  selection?.removeAllRanges();
  selection?.addRange(range);
}

function setTextRange(node: Node, start: number, end: number) {
  const selection = window.getSelection();
  const range = document.createRange();
  range.setStart(node, start);
  range.setEnd(node, end);
  selection?.removeAllRanges();
  selection?.addRange(range);
}

const browseMenus = (
  onGamma: () => void,
  files: { id: string; label: string; action?: () => void }[] = [
    { id: "a", label: "alpha.pdf" },
    { id: "b", label: "beta.png" },
    { id: "c", label: "gamma.txt", action: onGamma },
  ]
): AiInputMenuRegistration[] => [
  {
    id: "mentions",
    trigger: "@",
    label: "Mentions",
    maxItems: Number.POSITIVE_INFINITY,
    groups: [
      {
        id: "drive",
        label: "Drive",
        items: files,
        limit: 2,
        browse: {
          label: "View more",
          title: "Drive",
          searchPlaceholder: "Search files",
          emptyLabel: "No files",
          noResultsLabel: "No results found",
          groups: [{ id: "folder-a", label: "Folder A", items: files }],
        },
      },
    ],
  },
];

describe("AiInput browse panel", () => {
  it("steps into the browse panel with ArrowRight on View more, searches, and selects there", async () => {
    const onGamma = vi.fn();
    render(<AiInput menuRegistrations={browseMenus(onGamma)} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@");
    const list = screen.getByRole("listbox", { name: "Mentions" });
    expect(within(list).getByRole("option", { name: "alpha.pdf" })).toBeVisible();
    expect(within(list).getByRole("option", { name: "beta.png" })).toBeVisible();
    expect(within(list).queryByRole("option", { name: "gamma.txt" })).toBeNull();
    const viewMore = within(list).getByRole("option", { name: "View more" });

    // ArrowRight on any other row leaves the caret alone.
    fireEvent.keyDown(editor, { key: "ArrowRight" });
    expect(screen.queryByRole("dialog", { name: "Drive" })).toBeNull();

    fireEvent.keyDown(editor, { key: "ArrowDown" });
    fireEvent.keyDown(editor, { key: "ArrowDown" });
    expect(viewMore).toHaveAttribute("aria-selected", "true");
    fireEvent.keyDown(editor, { key: "ArrowRight" });

    const panel = screen.getByRole("dialog", { name: "Drive" });
    const search = within(panel).getByRole("combobox", { name: "Drive" });
    await waitFor(() => expect(search).toHaveFocus());
    expect(within(panel).getByText("Folder A")).toBeVisible();
    expect(within(panel).getByRole("option", { name: "gamma.txt" })).toBeVisible();
    // The trigger text stays in the editor under the panel.
    expect(editor).toHaveTextContent("@");

    fireEvent.change(search, { target: { value: "gam" } });
    await waitFor(() =>
      expect(within(panel).queryByRole("option", { name: "alpha.pdf" })).toBeNull()
    );
    expect(within(panel).getByRole("option", { name: "gamma.txt" })).toHaveAttribute(
      "aria-selected",
      "true"
    );

    fireEvent.change(search, { target: { value: "zzz" } });
    await waitFor(() =>
      expect(screen.getByTestId("ai-input-menu-browse-no-results")).toHaveTextContent(
        "No results found"
      )
    );

    fireEvent.change(search, { target: { value: "" } });
    await waitFor(() =>
      expect(within(panel).getByRole("option", { name: "alpha.pdf" })).toBeVisible()
    );
    fireEvent.keyDown(search, { key: "ArrowUp" });
    expect(within(panel).getByRole("option", { name: "gamma.txt" })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    fireEvent.keyDown(search, { key: "Enter" });

    // An action row runs after the trigger text is gone and the menu closed.
    expect(onGamma).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole("dialog", { name: "Drive" })).toBeNull();
    expect(editor).toHaveTextContent("");
    expect(editor).toHaveFocus();
  });

  it("steps back to the list on Escape with the trigger and caret intact", async () => {
    render(<AiInput menuRegistrations={browseMenus(vi.fn())} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@al");
    fireEvent.mouseDown(screen.getByRole("option", { name: "View more" }));
    const panel = screen.getByRole("dialog", { name: "Drive" });
    const search = within(panel).getByRole("combobox", { name: "Drive" });
    await waitFor(() => expect(search).toHaveFocus());
    // The query typed so far carries into the search.
    expect(search).toHaveValue("al");
    expect(within(panel).queryByRole("option", { name: "beta.png" })).toBeNull();

    fireEvent.keyDown(search, { key: "Escape" });
    const list = screen.getByRole("listbox", { name: "Mentions" });
    expect(within(list).getByRole("option", { name: "alpha.pdf" })).toBeVisible();
    expect(editor).toHaveFocus();
    expect(editor).toHaveTextContent("@al");
    const selection = window.getSelection();
    expect(selection?.isCollapsed).toBe(true);
    expect(selection?.anchorNode?.textContent).toBe("@al");
    expect(selection?.anchorOffset).toBe(3);

    // The second Escape closes the menu, as it always did.
    fireEvent.keyDown(editor, { key: "Escape" });
    expect(screen.queryByRole("listbox", { name: "Mentions" })).toBeNull();
  });

  it("steps back to the list from the back chevron", async () => {
    render(<AiInput menuRegistrations={browseMenus(vi.fn())} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@");
    fireEvent.mouseDown(screen.getByRole("option", { name: "View more" }));
    const panel = screen.getByRole("dialog", { name: "Drive" });
    await waitFor(() =>
      expect(within(panel).getByRole("combobox", { name: "Drive" })).toHaveFocus()
    );

    fireEvent.click(within(panel).getByRole("button", { name: "Back" }));
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    expect(screen.queryByRole("dialog", { name: "Drive" })).toBeNull();
    expect(editor).toHaveFocus();
    expect(editor).toHaveTextContent("@");
  });

  it("closes the menu when focus leaves the browse panel for elsewhere", async () => {
    render(
      <>
        <AiInput menuRegistrations={browseMenus(vi.fn())} />
        <button type="button">Elsewhere</button>
      </>
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@");
    fireEvent.mouseDown(screen.getByRole("option", { name: "View more" }));
    const search = screen.getByRole("combobox", { name: "Drive" });
    await waitFor(() => expect(search).toHaveFocus());

    const elsewhere = screen.getByRole("button", { name: "Elsewhere" });
    act(() => elsewhere.focus());
    await waitFor(() =>
      expect(screen.queryByRole("dialog", { name: "Drive" })).toBeNull()
    );
    expect(screen.queryByRole("listbox", { name: "Mentions" })).toBeNull();
  });

  it("centers No files for a source with nothing in it", async () => {
    render(<AiInput menuRegistrations={browseMenus(vi.fn(), [])} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@");
    fireEvent.mouseDown(screen.getByRole("option", { name: "View more" }));
    expect(screen.getByTestId("ai-input-menu-browse-empty")).toHaveTextContent(
      "No files"
    );
  });
});

describe("AiInput token deletion and caret placement", () => {
  it("places a collapsed caret in the editor after deleting the sole token", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput menuRegistrations={richMenus} onRichValueChange={onRichValueChange} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    expect(editor.querySelectorAll("[data-ai-input-token]")).toHaveLength(1);

    fireEvent.keyDown(editor, { key: "Backspace" });

    expect(editor.querySelectorAll("[data-ai-input-token]")).toHaveLength(0);
    expect(editor.querySelectorAll("[data-ai-input-token-spacer]")).toHaveLength(0);
    expect(editor.childNodes).toHaveLength(0);
    expect(document.activeElement).toBe(editor);
    const selection = window.getSelection();
    expect(selection?.rangeCount).toBe(1);
    expect(selection?.isCollapsed).toBe(true);
    expect(selection?.anchorNode).toBe(editor);
    expect(selection?.anchorOffset).toBe(0);
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "", tokens: [] })
    );
  });

  it("removes the leading boundary spacer and keeps a real trailing space and caret when deleting a token after text", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput menuRegistrations={richMenus} onRichValueChange={onRichValueChange} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "Ask @cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    expect(token).not.toBeNull();
    expect(editor.querySelectorAll("[data-ai-input-token-spacer]")).toHaveLength(2);

    // Focusing the token button directly and pressing Backspace must return focus
    // to the editor with the caret at the end of "Ask ", leaving no orphaned spacer.
    act(() => token!.focus());
    fireEvent.keyDown(token!, { key: "Backspace" });

    expect(editor.querySelectorAll("[data-ai-input-token]")).toHaveLength(0);
    expect(editor.querySelectorAll("[data-ai-input-token-spacer]")).toHaveLength(0);
    expect(document.activeElement).toBe(editor);
    expect(editor.childNodes).toHaveLength(1);
    expect(editor.firstChild?.nodeType).toBe(Node.TEXT_NODE);
    expect(editor.firstChild?.textContent).toBe("Ask ");
    const selection = window.getSelection();
    expect(selection?.isCollapsed).toBe(true);
    expect(selection?.anchorNode).toBe(editor.firstChild);
    expect(selection?.anchorOffset).toBe(4);
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "Ask ", tokens: [] })
    );
  });

  it("collapses surrounding spaces cleanly when deleting a token between words or before punctuation", () => {
    const ControlledHarness = ({
      initialValue,
    }: {
      initialValue: AiInputRichValue;
    }) => {
      const [current, setCurrent] = useState(initialValue);
      return (
        <AiInput
          menuRegistrations={richMenus}
          onRichValueChange={setCurrent}
          richValue={current}
        />
      );
    };

    const { unmount } = render(
      <ControlledHarness
        initialValue={createAiInputRichValue([
          { type: "text", text: "Ask " },
          richToken({ instanceId: "mid-token" }),
          { type: "text", text: " please" },
        ])}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const midToken = editor.querySelector<HTMLElement>("[data-ai-input-token]");
    fireEvent.click(midToken!);
    fireEvent.keyDown(midToken!, { key: "Backspace" });

    expect(editor.querySelectorAll("[data-ai-input-token-spacer]")).toHaveLength(0);
    expect(editor.firstChild?.textContent).toBe("Ask please");
    expect(window.getSelection()?.anchorNode).toBe(editor.firstChild);
    expect(window.getSelection()?.anchorOffset).toBe(4);
    unmount();

    render(
      <ControlledHarness
        initialValue={createAiInputRichValue([
          { type: "text", text: "Ask " },
          richToken({ instanceId: "punct-token" }),
          { type: "text", text: ", hi" },
        ])}
      />
    );
    const punctEditor = screen.getByRole("textbox", { name: "AI prompt" });
    const punctToken = punctEditor.querySelector<HTMLElement>("[data-ai-input-token]");
    fireEvent.click(punctToken!);
    fireEvent.keyDown(punctToken!, { key: "Backspace" });

    expect(punctEditor.querySelectorAll("[data-ai-input-token-spacer]")).toHaveLength(
      0
    );
    expect(punctEditor.firstChild?.textContent).toBe("Ask, hi");
    expect(window.getSelection()?.anchorNode).toBe(punctEditor.firstChild);
    expect(window.getSelection()?.anchorOffset).toBe(3);
  });

  it("deletes an adjacent token on Backspace even when an empty text node sits after its spacer", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput menuRegistrations={richMenus} onRichValueChange={onRichValueChange} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    const emptyTail = document.createTextNode("");
    editor.append(emptyTail);
    const range = document.createRange();
    range.setStart(editor, editor.childNodes.length);
    range.collapse(true);
    const selection = window.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);

    fireEvent.keyDown(editor, { key: "Backspace" });

    expect(editor.querySelectorAll("[data-ai-input-token]")).toHaveLength(0);
    expect(editor.querySelectorAll("[data-ai-input-token-spacer]")).toHaveLength(0);
    expect(window.getSelection()?.anchorNode).toBe(editor);
    expect(window.getSelection()?.anchorOffset).toBe(0);
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "", tokens: [] })
    );
  });

  it("preserves the first token spacer and places the caret after it when deleting the second token", () => {
    const onRichValueChange = vi.fn();
    const ControlledHarness = () => {
      const [current, setCurrent] = useState(() =>
        createAiInputRichValue([
          richToken({ instanceId: "first-token", plainText: "@first" }),
          { type: "text", text: " " },
          richToken({ instanceId: "second-token", plainText: "@second" }),
          { type: "text", text: " " },
        ])
      );
      return (
        <AiInput
          menuRegistrations={richMenus}
          onRichValueChange={(next) => {
            onRichValueChange(next);
            setCurrent(next);
          }}
          richValue={current}
        />
      );
    };
    render(<ControlledHarness />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    const tokens = editor.querySelectorAll<HTMLElement>("[data-ai-input-token]");
    expect(tokens).toHaveLength(2);

    fireEvent.click(tokens[1]!);
    fireEvent.keyDown(tokens[1]!, { key: "Backspace" });

    expect(editor.querySelectorAll("[data-ai-input-token]")).toHaveLength(1);
    expect(editor.querySelectorAll("[data-ai-input-token-spacer]")).toHaveLength(1);
    const selection = window.getSelection();
    expect(selection?.isCollapsed).toBe(true);
    expect(selection?.anchorNode).toBe(editor);
    expect(selection?.anchorOffset).toBe(2);
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({
        plainText: "@first ",
        tokens: [expect.objectContaining({ instanceId: "first-token" })],
      })
    );
  });

  it("focuses the editor before placing the caret when picking a token from a browse panel", async () => {
    const browseTokenMenus: AiInputMenuRegistration[] = [
      {
        id: "mentions",
        trigger: "@",
        label: "Mentions",
        groups: [
          {
            id: "people",
            label: "People",
            items: [{ id: "alice", label: "Alice", plainText: "@alice" }],
            browse: {
              label: "View more",
              title: "People",
              searchPlaceholder: "Search people",
              emptyLabel: "No people",
              noResultsLabel: "No results found",
              groups: [
                {
                  id: "all-people",
                  items: [{ id: "bob", label: "Bob", plainText: "@bob" }],
                },
              ],
            },
          },
        ],
      },
    ];
    render(<AiInput menuRegistrations={browseTokenMenus} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@");
    fireEvent.mouseDown(screen.getByRole("option", { name: "View more" }));
    const search = screen.getByRole("combobox", { name: "People" });
    await waitFor(() => expect(search).toHaveFocus());

    fireEvent.keyDown(search, { key: "Enter" });

    expect(editor).toHaveFocus();
    const spacers = editor.querySelectorAll("[data-ai-input-token-spacer]");
    expect(spacers).toHaveLength(1);
    const selection = window.getSelection();
    expect(selection?.isCollapsed).toBe(true);
    expect(selection?.anchorNode).toBe(editor);
    expect(selection?.anchorOffset).toBe(
      Array.from(editor.childNodes).indexOf(spacers[0]!) + 1
    );

    fireEvent.keyDown(editor, { key: "Backspace" });
    expect(editor.querySelectorAll("[data-ai-input-token]")).toHaveLength(0);
    expect(window.getSelection()?.anchorNode).toBe(editor);
    expect(window.getSelection()?.anchorOffset).toBe(0);
  });

  it("snaps a caret between a token and its trailing spacer past the spacer on click, paste, and beforeInput", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput menuRegistrations={richMenus} onRichValueChange={onRichValueChange} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]")!;
    const spacer = editor.querySelector<HTMLElement>("[data-ai-input-token-spacer]")!;
    const betweenIndex = Array.from(editor.childNodes).indexOf(spacer);
    expect(betweenIndex).toBe(Array.from(editor.childNodes).indexOf(token) + 1);

    // Click in editor background after browser lands caret before the 0-width spacer.
    setCaret(editor, betweenIndex);
    fireEvent.click(editor);
    expect(window.getSelection()?.anchorNode).toBe(editor);
    expect(window.getSelection()?.anchorOffset).toBe(betweenIndex + 1);

    // Paste when caret was placed between token and trailing spacer keeps the space.
    setCaret(editor, betweenIndex);
    fireEvent.paste(editor, {
      clipboardData: { getData: () => "这里" },
    });
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "@codex 这里" })
    );

    // Composition start and insert beforeInput also snap past the trailing spacer.
    setCaret(editor, betweenIndex);
    fireEvent.compositionStart(editor);
    expect(window.getSelection()?.anchorNode).toBe(editor);
    expect(window.getSelection()?.anchorOffset).toBe(betweenIndex + 1);
    fireEvent.compositionEnd(editor);

    setCaret(editor, betweenIndex);
    const beforeInput = new InputEvent("beforeinput", {
      bubbles: true,
      cancelable: true,
      data: "a",
      inputType: "insertText",
    });
    editor.dispatchEvent(beforeInput);
    expect(window.getSelection()?.anchorNode).toBe(editor);
    expect(window.getSelection()?.anchorOffset).toBe(betweenIndex + 1);
  });

  it("steps ArrowRight and ArrowLeft cleanly across a token and its trailing spacer", () => {
    render(<AiInput menuRegistrations={richMenus} />);
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "@cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    const token = editor.querySelector<HTMLElement>("[data-ai-input-token]")!;
    const spacer = editor.querySelector<HTMLElement>("[data-ai-input-token-spacer]")!;
    const beforeToken = Array.from(editor.childNodes).indexOf(token);
    const afterSpacer = Array.from(editor.childNodes).indexOf(spacer) + 1;

    setCaret(editor, beforeToken);
    fireEvent.keyDown(editor, { key: "ArrowRight" });
    expect(window.getSelection()?.anchorNode).toBe(editor);
    expect(window.getSelection()?.anchorOffset).toBe(afterSpacer);

    fireEvent.keyDown(editor, { key: "ArrowLeft" });
    expect(window.getSelection()?.anchorNode).toBe(editor);
    expect(window.getSelection()?.anchorOffset).toBe(beforeToken);
  });

  it("continues and exits plain-text ordered lists on Shift+Enter in richText mode", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput menuRegistrations={richMenus} onRichValueChange={onRichValueChange} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "1. first");
    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "1. first\n2. " })
    );

    // Pressing Shift+Enter on the empty "2. " exits the list and keeps the newline.
    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "1. first\n" })
    );
    expect(editor.dataset.empty).toBe("false");
  });

  it("exits a single empty ordered-list line to an empty editor in richText mode", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput menuRegistrations={richMenus} onRichValueChange={onRichValueChange} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "1. ");
    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "" })
    );
    expect(editor.dataset.empty).toBe("true");
  });

  it("preserves mention tokens when continuing an ordered list in richText mode", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput menuRegistrations={richMenus} onRichValueChange={onRichValueChange} />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "1. @cod");
    fireEvent.keyDown(editor, { key: "Enter" });
    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });

    const lastRichValue = onRichValueChange.mock.calls.at(-1)?.[0] as AiInputRichValue;
    expect(lastRichValue.plainText).toBe("1. @codex \n2. ");
    expect(lastRichValue.tokens).toHaveLength(1);
    expect(lastRichValue.tokens[0]?.plainText).toBe("@codex");
  });

  it("falls back to a plain newline when ordered-list continuation would exceed maxLength in richText mode", () => {
    const onRichValueChange = vi.fn();
    render(
      <AiInput
        maxLength={10}
        menuRegistrations={richMenus}
        onRichValueChange={onRichValueChange}
      />
    );
    const editor = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoRichEditor(editor, "1. first");
    fireEvent.keyDown(editor, { key: "Enter", shiftKey: true });
    expect(onRichValueChange).toHaveBeenLastCalledWith(
      expect.objectContaining({ plainText: "1. first\n" })
    );
  });

  it("continues and exits ordered lists on Shift+Enter in plain textarea mode (uncontrolled and controlled)", () => {
    const onValueChange = vi.fn();
    const { unmount } = render(<AiInput onValueChange={onValueChange} />);
    const textarea = screen.getByLabelText("AI prompt") as HTMLTextAreaElement;

    fireEvent.change(textarea, { target: { value: "1. first" } });
    textarea.setSelectionRange(8, 8);
    fireEvent.keyDown(textarea, { key: "Enter", shiftKey: true });
    expect(textarea.value).toBe("1. first\n2. ");
    expect(textarea.selectionStart).toBe(12);
    expect(textarea.selectionEnd).toBe(12);
    expect(onValueChange).toHaveBeenLastCalledWith("1. first\n2. ");

    fireEvent.keyDown(textarea, { key: "Enter", shiftKey: true });
    expect(textarea.value).toBe("1. first\n");
    expect(textarea.selectionStart).toBe(9);
    expect(textarea.selectionEnd).toBe(9);
    expect(onValueChange).toHaveBeenLastCalledWith("1. first\n");
    unmount();

    render(<ControlledOrderedListTextareaFixture />);
    const controlled = screen.getByLabelText("AI prompt") as HTMLTextAreaElement;
    controlled.setSelectionRange(9, 9);
    fireEvent.keyDown(controlled, { key: "Enter", shiftKey: true });
    expect(controlled.value).toBe("  9. item\n  10. ");
    expect(controlled.selectionStart).toBe(16);
    expect(controlled.selectionEnd).toBe(16);

    fireEvent.keyDown(controlled, { key: "Enter", shiftKey: true });
    expect(controlled.value).toBe("  9. item\n");
    expect(controlled.selectionStart).toBe(10);
    expect(controlled.selectionEnd).toBe(10);
  });
});
