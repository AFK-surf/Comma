import { initializeCommaI18n, messages, type CommaLocale } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { useEffect, useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { act, render, screen } from "@comma/test-utils/render";
import { toastLayout } from "../../../tokens";
import { ToastActions } from "../ToastActions";
import { Toaster } from "../Toaster";
import {
  claimToastObstructionRight,
  releaseToastObstructionRight,
  toastObstructionRightProperty,
} from "../toastObstruction";
import { setToastsEnabled, toast } from "../toastApi";

const tree = (locale: CommaLocale) => (
  <CommaI18nProvider locale={locale}>
    <Toaster />
  </CommaI18nProvider>
);

// The width is written on the toast host, never on the document root, so a
// per-frame republish invalidates the stack alone.
const obstruction = () =>
  (
    document.querySelector('[data-slot="toast-host"]') as HTMLElement
  ).style.getPropertyValue(toastObstructionRightProperty);

// Deliberately renders the real sonner Toaster. `toast.test.tsx` mocks the
// `sonner` module, so these assertions cannot live there — that mock's factory
// exports only `toast`, and importing this component under it yields undefined.
//
// Sonner's store is a module-level singleton that outlives each render, so every
// case dismisses what it published. It also renders no list at all until the
// first toast, which is why each case publishes before querying.
describe("Toaster", () => {
  afterEach(() => {
    initializeCommaI18n(["en"]);
    setToastsEnabled(true);
    act(() => {
      toast.dismissAll();
    });
  });

  it("translates a standalone action without a parent toast", () => {
    const actions = (
      <ToastActions actions={[{ label: () => messages.home_review_undo() }]} />
    );
    const { rerender } = render(
      <CommaI18nProvider locale="en">{actions}</CommaI18nProvider>
    );
    const undo = screen.getByRole("button", { name: "Undo" });
    rerender(<CommaI18nProvider locale="zh-CN">{actions}</CommaI18nProvider>);
    expect(screen.getByRole("button", { name: "撤销" })).toBe(undo);
    rerender(<CommaI18nProvider locale="en">{actions}</CommaI18nProvider>);
    expect(screen.getByRole("button", { name: "Undo" })).toBe(undo);
  });

  it.each(["close", "dismiss"])(
    "keeps text, action identity and dismissal across language changes (%s)",
    async (how) => {
      const { rerender } = render(tree("en"));
      const onPress = vi.fn();
      const id = toast.error(() => messages.chat_dictation_permission_title(), {
        description: () => messages.chat_dictation_permission_detail(),
        actions: [
          { label: () => messages.chat_voice_capture_open_settings(), onPress },
        ],
        testId: "permission",
      });
      const notice = await screen.findByTestId("permission");
      const button = screen.getByRole("button", { name: "Open Settings" });
      for (const locale of ["zh-CN", "en"] as const) {
        rerender(tree(locale));
        expect(screen.getByTestId("permission")).toBe(notice);
        expect(notice).toHaveTextContent(
          messages.chat_dictation_permission_title(undefined, { locale })
        );
        expect(notice).toHaveTextContent(
          messages.chat_dictation_permission_detail(undefined, { locale })
        );
        expect(
          screen.getByRole("button", {
            name: locale === "en" ? "Open Settings" : "打开设置",
          })
        ).toBe(button);
        act(() => button.click());
      }
      expect(onPress).toHaveBeenCalledTimes(2);
      act(() => {
        if (how === "close")
          screen.getByRole("button", { name: "Dismiss notification" }).click();
        else toast.dismiss(id);
      });
      await act(() => vi.advanceTimersByTimeAsync(300));
      await act(() => vi.advanceTimersByTimeAsync(300));
      for (const locale of ["zh-CN", "en"] as const) {
        rerender(tree(locale));
        await act(() => vi.advanceTimersByTimeAsync(300));
        expect(screen.queryByTestId("permission")).toBeNull();
      }
    }
  );

  it.each(["close", "dismiss", "dismissAll"] as const)(
    "updates only a live toast and ignores updates after %s",
    async (how) => {
      render(<Toaster />);
      const id = toast.error("Unavailable", {
        actions: [{ label: "Retry" }],
        testId: "notice",
      });
      const notice = await screen.findByTestId("notice");
      act(() => {
        toast.update(id, "暂时不可用", {
          intent: "error",
          actions: [{ label: "重试" }],
          testId: "notice",
        });
      });
      await act(() => vi.advanceTimersByTimeAsync(0));
      expect(screen.getByTestId("notice")).toBe(notice);
      expect(notice).toHaveTextContent("暂时不可用");
      expect(screen.getByRole("button", { name: "重试" })).toBeInTheDocument();
      act(() => {
        if (how === "close")
          screen.getByRole("button", { name: "Dismiss notification" }).click();
        else if (how === "dismiss") toast.dismiss(id);
        else toast.dismissAll();
        toast.update(id, "Stale", { duration: Infinity });
      });
      await act(() => vi.advanceTimersByTimeAsync(300));
      await act(() => vi.advanceTimersByTimeAsync(300));
      expect(screen.queryByText("Stale")).toBeNull();
      expect(screen.queryByTestId("notice")).toBeNull();
    }
  );

  it("honours a close while Sonner is still applying an update", async () => {
    render(<Toaster />);
    const id = toast.error("First", { duration: Infinity });
    const close = await screen.findByRole("button", { name: "Dismiss notification" });
    act(() => {
      toast.update(id, "Second", { duration: Infinity });
      close.click();
    });
    await act(() => vi.advanceTimersByTimeAsync(300));
    await act(() => vi.advanceTimersByTimeAsync(300));
    act(() => toast.update(id, "Third"));
    await act(() => vi.advanceTimersByTimeAsync(0));
    expect(screen.queryByText("Third")).toBeNull();
    expect(screen.queryByText("Second")).toBeNull();
  });

  it("anchors the stack to the window's own bottom-right corner", async () => {
    const { container } = render(<Toaster />);
    act(() => {
      toast.info("Copied message", { description: "Message copied to clipboard" });
    });
    expect(await screen.findByText("Copied message")).toBeInTheDocument();
    expect(screen.getByText("Message copied to clipboard")).toBeInTheDocument();

    // The clipping this replaced came from sizing a native window to the card's
    // border box. In-app the stack is a viewport-fixed sibling of the shell, so
    // the card and its shadow are bounded by the window, not by a box drawn
    // tightly around the card.
    const stack = container.querySelector("[data-sonner-toaster]") as HTMLElement;
    expect(stack).toHaveAttribute("data-y-position", "bottom");
    expect(stack).toHaveAttribute("data-x-position", "right");
    // The right inset carries the obstruction term, which resolves to 0px while
    // nothing claims the corner — see the native-surface case below.
    expect(stack.style.getPropertyValue("--offset-right")).toBe(
      `calc(${toastLayout.viewportInset}px + var(${toastObstructionRightProperty}, 0px))`
    );
    expect(stack.style.getPropertyValue("--offset-bottom")).toBe(
      `${toastLayout.viewportInset}px`
    );
    expect(stack.style.getPropertyValue("--mobile-offset-right")).toBe(
      `calc(${toastLayout.viewportInset}px + var(${toastObstructionRightProperty}, 0px))`
    );
    expect(stack.style.getPropertyValue("--mobile-offset-bottom")).toBe(
      `${toastLayout.viewportInset}px`
    );
  });

  it("steps clear of a native surface that claims the window's right edge", async () => {
    // Electron composites a `WebContentsView` (the sidebar browser) above the
    // renderer's DOM, so a toast cannot stack over one at any z-index. The
    // claim moves the stack instead, and the card narrows by the same amount so
    // it cannot spill off the opposite edge of a small window.
    const { container } = render(<Toaster />);
    act(() => {
      toast.info("Copied message");
    });
    expect(await screen.findByText("Copied message")).toBeInTheDocument();

    const stack = container.querySelector("[data-sonner-toaster]") as HTMLElement;

    claimToastObstructionRight("browser-sidebar", 452);
    expect(obstruction()).toBe("452px");
    expect(stack.style.getPropertyValue("--width")).toContain(
      `var(${toastObstructionRightProperty}, 0px)`
    );

    // Widest claim wins while both are live, and releasing one falls back to
    // the other rather than to the window corner.
    claimToastObstructionRight("wider-surface", 600);
    expect(obstruction()).toBe("600px");
    releaseToastObstructionRight("wider-surface");
    expect(obstruction()).toBe("452px");

    releaseToastObstructionRight("browser-sidebar");
    expect(obstruction()).toBe("0px");
  });

  it("hosts the stack on a top-layer surface a modal leaves usable", async () => {
    render(<Toaster />);
    act(() => {
      toast.info("Copied message");
    });
    await screen.findByText("Copied message");

    // React Aria reads this marker: an open modal neither inerts the stack nor
    // treats a press on a toast as a press outside itself.
    const stack = document.querySelector("[data-sonner-toaster]");
    expect(stack?.closest('[data-react-aria-top-layer="true"]')).not.toBeNull();
  });

  it("drops every toast while the surface is disabled", async () => {
    // Side Chat and its child windows mount no Toaster. Sonner's store is a
    // module-level singleton whose auto-dismiss timers live in this component,
    // so a toast raised there would otherwise be retained for the window's
    // whole lifetime.
    setToastsEnabled(false);
    const { container } = render(<Toaster />);
    act(() => {
      toast.info("Copied message");
    });

    await act(async () => {});
    expect(screen.queryByText("Copied message")).toBeNull();
    expect(container.querySelector("[data-sonner-toast]")).toBeNull();
  });
  it("shows a toast raised by an effect of the commit that also updates the stack", async () => {
    // Home raises its Workspace recovery toast from an effect. When that commit
    // also carries the stack's own update (here a dismissal landing), Sonner
    // 2.0.7 had unsubscribed the stack for its re-subscription, so the toast
    // was published to no one and never shown.
    const raiseRef: { current: (() => void) | undefined } = { current: undefined };
    function Feedback() {
      const [raised, setRaised] = useState(false);
      raiseRef.current = () => setRaised(true);
      useEffect(() => {
        if (!raised) return undefined;
        const id = toast.error("No workspace is available for chat.", {
          actions: [{ label: "Retry", onPress: () => undefined }],
          testId: "raised-with-stack-update",
        });
        return () => {
          toast.dismiss(id);
        };
      }, [raised]);
      return null;
    }
    render(
      <>
        <Feedback />
        <Toaster />
      </>
    );
    let earlier: string | number = "";
    act(() => {
      earlier = toast.info("Earlier notice", { duration: Infinity });
    });
    expect(await screen.findByText("Earlier notice")).toBeInTheDocument();

    // Sonner applies a dismissal to the stack two frames later; raising the
    // feedback then puts both updates in one act batch, so one commit.
    await act(async () => {
      toast.dismiss(earlier);
      requestAnimationFrame(() =>
        requestAnimationFrame(() => {
          raiseRef.current?.();
        })
      );
      vi.advanceTimersToNextFrame();
      vi.advanceTimersToNextFrame();
    });

    expect(await screen.findByTestId("raised-with-stack-update")).toBeInTheDocument();
  });

  it("replaces indefinite progress in place and retires the result after its normal five seconds", async () => {
    render(<Toaster />);
    act(() => {
      toast("Downloading…", {
        id: "download-transition",
        duration: Infinity,
        testId: "download-progress",
      });
    });
    await act(() => vi.advanceTimersByTimeAsync(0));
    expect(screen.getByTestId("download-progress")).toBeInTheDocument();
    act(() => {
      toast.success("Download complete", {
        id: "download-transition",
        testId: "download-completed",
      });
    });
    await act(() => vi.advanceTimersByTimeAsync(0));
    expect(screen.queryByTestId("download-progress")).not.toBeInTheDocument();
    expect(screen.getByTestId("download-completed")).toBeInTheDocument();
    await act(() => vi.advanceTimersByTimeAsync(4999));
    expect(screen.getByTestId("download-completed")).toBeInTheDocument();
    // Sonner animates exit after the five-second display duration.
    await act(() => vi.advanceTimersByTimeAsync(1001));
    expect(screen.queryByTestId("download-completed")).not.toBeInTheDocument();
  });

  it("retires a persistent action toast when dismissed before sonner inserts it", async () => {
    const { container } = render(<Toaster />);
    const deferredInserts: (() => void)[] = [];
    const realSetTimeout = globalThis.setTimeout;
    const setTimeoutSpy = vi.spyOn(globalThis, "setTimeout").mockImplementation(((
      handler: TimerHandler,
      delay?: number,
      ...args: unknown[]
    ) => {
      if (typeof handler === "function" && (delay ?? 0) === 0) {
        deferredInserts.push(() => handler(...args));
        return 0 as unknown as ReturnType<typeof setTimeout>;
      }
      return realSetTimeout(handler, delay, ...args);
    }) as typeof setTimeout);

    try {
      act(() => {
        toast.warning("Connection is stale", {
          id: "stale-sync-race",
          testId: "stale-sync-race",
          actions: [{ label: "Retry", onPress: vi.fn() }],
        });
        toast.dismiss("stale-sync-race");
      });
    } finally {
      setTimeoutSpy.mockRestore();
    }

    expect(deferredInserts.length).toBeGreaterThan(0);

    // Let sonner's two-frame dismissal run while the creation insert is still delayed.
    await act(async () => {
      vi.advanceTimersToNextFrame();
      vi.advanceTimersToNextFrame();
    });

    // Now flush the delayed insert that would otherwise leave an immortal zombie toast.
    await act(async () => {
      for (const run of deferredInserts) run();
    });
    await act(async () => {
      vi.advanceTimersToNextFrame();
      vi.advanceTimersToNextFrame();
    });
    await act(() => vi.advanceTimersByTimeAsync(1000));

    expect(screen.queryByTestId("stale-sync-race")).not.toBeInTheDocument();
    expect(container.querySelectorAll("[data-sonner-toast]")).toHaveLength(0);
  });

  it("keeps a re-raised toast with the same id alive when an older insert lands late", async () => {
    render(<Toaster />);
    const deferredInserts: (() => void)[] = [];
    const realSetTimeout = globalThis.setTimeout;
    const setTimeoutSpy = vi.spyOn(globalThis, "setTimeout").mockImplementation(((
      handler: TimerHandler,
      delay?: number,
      ...args: unknown[]
    ) => {
      if (typeof handler === "function" && (delay ?? 0) === 0) {
        deferredInserts.push(() => handler(...args));
        return 0 as unknown as ReturnType<typeof setTimeout>;
      }
      return realSetTimeout(handler, delay, ...args);
    }) as typeof setTimeout);

    try {
      act(() => {
        toast.warning("First warning", {
          id: "reused-warning",
          testId: "reused-warning-first",
          actions: [{ label: "Retry", onPress: vi.fn() }],
        });
        toast.dismiss("reused-warning");
      });
    } finally {
      setTimeoutSpy.mockRestore();
    }

    await act(async () => {
      vi.advanceTimersToNextFrame();
      vi.advanceTimersToNextFrame();
    });

    // Re-raise the same id, then flush the stale first insert before the new one settles.
    act(() => {
      toast.warning("Second warning", {
        id: "reused-warning",
        testId: "reused-warning-second",
        actions: [{ label: "Retry", onPress: vi.fn() }],
      });
    });
    await act(async () => {
      for (const run of deferredInserts) run();
      await vi.advanceTimersByTimeAsync(0);
      vi.advanceTimersToNextFrame();
      vi.advanceTimersToNextFrame();
    });

    expect(screen.queryByTestId("reused-warning-first")).not.toBeInTheDocument();
    expect(screen.getByTestId("reused-warning-second")).toBeInTheDocument();
  });
});
