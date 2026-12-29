import userEvent from "@testing-library/user-event";
import {
  act,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ChatPanelAudio, ChatPanelVideo } from "../ChatPanelMedia";
import {
  ChatPanelPictureInPictureProvider,
  ChatPanelMediaSurfaceProvider,
} from "../ChatPanelPictureInPicture";
import { stubProperty } from "@comma/test-utils/stub-property";

const poster =
  "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='32' height='32'/%3E";
const windowName = (title: string) => `Picture in picture: ${title}`;

/** Lets a test say when a player's frame is in view, the way the browser would. */
const observed = new Map<Element, IntersectionObserverCallback>();
class ControlledIntersectionObserver implements IntersectionObserver {
  readonly root = null;
  readonly rootMargin = "0px";
  readonly scrollMargin = "0px";
  readonly thresholds = [0];
  constructor(private callback: IntersectionObserverCallback) {}
  observe(target: Element) {
    observed.set(target, this.callback);
  }
  unobserve(target: Element) {
    observed.delete(target);
  }
  disconnect() {
    observed.clear();
  }
  takeRecords() {
    return [];
  }
}

const setInView = (figure: Element, isIntersecting: boolean) =>
  act(() => {
    const rect = figure.getBoundingClientRect();
    observed.get(figure)?.(
      [
        {
          boundingClientRect: rect,
          intersectionRatio: isIntersecting ? 1 : 0,
          intersectionRect: rect,
          isIntersecting,
          rootBounds: null,
          target: figure,
          time: performance.now(),
        },
      ],
      {} as IntersectionObserver
    );
  });

const renderVideo = (title: string) =>
  render(
    <ChatPanelPictureInPictureProvider>
      <ChatPanelVideo
        alt={title}
        poster={poster}
        previewTitle={title}
        src={`${title}.mp4`}
      />
    </ChatPanelPictureInPictureProvider>
  );

/** A retained surface, like Home, that stays mounted while another page shows. */
const RetainedSurface = ({
  reveal,
  revealPlayer,
  visible,
}: {
  reveal: () => void;
  revealPlayer: (player: HTMLElement) => void;
  visible: boolean;
}) => (
  <ChatPanelPictureInPictureProvider>
    <ChatPanelMediaSurfaceProvider
      returnLabel="Jump to message"
      reveal={reveal}
      revealPlayer={revealPlayer}
      visible={visible}
    >
      <ChatPanelVideo
        alt="Home clip"
        poster={poster}
        previewTitle="Home clip"
        src="home.mp4"
      />
    </ChatPanelMediaSurfaceProvider>
  </ChatPanelPictureInPictureProvider>
);

const startPlaying = async (title: string) => {
  const figure = screen.getByLabelText(title).closest("figure")!;
  await userEvent.click(within(figure).getByRole("button", { name: "Play video" }));
  await waitFor(() =>
    expect(within(figure).getByRole("button", { name: "Pause video" })).toBeVisible()
  );
  return figure;
};

beforeEach(() => {
  vi.stubGlobal("IntersectionObserver", ControlledIntersectionObserver);
  vi.spyOn(HTMLMediaElement.prototype, "play").mockResolvedValue(undefined);
  stubProperty(Element.prototype, "scrollIntoView", { value: vi.fn(), writable: true });
});

afterEach(() => {
  observed.clear();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  Reflect.deleteProperty(Element.prototype, "scrollIntoView");
});

describe("ChatPanelVideo picture in picture", () => {
  it("moves the playing video element into a window that stays until the reader ends it", async () => {
    renderVideo("Launch clip");
    const figure = await startPlaying("Launch clip");
    const video = screen.getByLabelText("Launch clip");

    setInView(figure, false);
    const floating = screen.getByRole("region", { name: windowName("Launch clip") });
    expect(floating).toContainElement(video);
    expect(figure).not.toContainElement(video);
    expect(HTMLMediaElement.prototype.play).toHaveBeenCalledOnce();

    // Scrolling back does not take the video out of the window.
    setInView(figure, true);
    expect(floating).toContainElement(video);
    expect(within(figure).getByText("Playing in picture in picture")).toBeVisible();

    await userEvent.click(within(figure).getByRole("button", { name: "Play here" }));
    expect(screen.queryByRole("region")).not.toBeInTheDocument();
    expect(figure).toContainElement(video);
    expect(HTMLMediaElement.prototype.play).toHaveBeenCalledOnce();
  });

  it("leaves a paused video in its frame and closes the window by pausing", async () => {
    const pause = vi
      .spyOn(HTMLMediaElement.prototype, "pause")
      .mockImplementation(() => undefined);
    renderVideo("Paused clip");
    const figure = screen.getByLabelText("Paused clip").closest("figure")!;

    setInView(figure, false);
    expect(screen.queryByRole("region")).not.toBeInTheDocument();

    setInView(figure, true);
    await startPlaying("Paused clip");
    setInView(figure, false);
    await userEvent.click(
      within(screen.getByRole("region", { name: windowName("Paused clip") })).getByRole(
        "button",
        { name: "Close" }
      )
    );

    expect(pause).toHaveBeenCalled();
    expect(screen.queryByRole("region")).not.toBeInTheDocument();
    expect(figure).toContainElement(screen.getByLabelText("Paused clip"));
    expect(within(figure).getByRole("button", { name: "Play video" })).toBeVisible();
  });

  it("jumps back through the surface, first putting a hidden surface on screen", async () => {
    const reveal = vi.fn();
    const revealPlayer = vi.fn();
    const { rerender } = render(
      <RetainedSurface reveal={reveal} revealPlayer={revealPlayer} visible />
    );
    const figure = await startPlaying("Home clip");

    // Another page shows while the surface stays mounted with its frame in view.
    rerender(
      <RetainedSurface reveal={reveal} revealPlayer={revealPlayer} visible={false} />
    );
    expect(screen.getByRole("region", { name: windowName("Home clip") })).toBeVisible();
    // Coming back by other means keeps the window; the reader decides.
    rerender(<RetainedSurface reveal={reveal} revealPlayer={revealPlayer} visible />);
    rerender(
      <RetainedSurface reveal={reveal} revealPlayer={revealPlayer} visible={false} />
    );
    await userEvent.click(
      within(screen.getByRole("region", { name: windowName("Home clip") })).getByRole(
        "button",
        { name: "Jump to message" }
      )
    );
    expect(reveal).toHaveBeenCalledOnce();
    expect(revealPlayer).not.toHaveBeenCalled();
    expect(screen.queryByRole("region")).not.toBeInTheDocument();
    expect(figure).toContainElement(screen.getByLabelText("Home clip"));

    rerender(<RetainedSurface reveal={reveal} revealPlayer={revealPlayer} visible />);
    await waitFor(() => expect(revealPlayer).toHaveBeenCalledWith(figure));
  });

  it("scrolls a player back into view and opens Full window from the window", async () => {
    renderVideo("Drive clip");
    const figure = await startPlaying("Drive clip");

    setInView(figure, false);
    await userEvent.click(
      within(screen.getByRole("region", { name: windowName("Drive clip") })).getByRole(
        "button",
        { name: "Back to video" }
      )
    );
    await waitFor(() => expect(figure.scrollIntoView).toHaveBeenCalled());
    // Still out of view while the scroll runs, yet brought back: no window.
    expect(screen.queryByRole("region")).not.toBeInTheDocument();

    // Seen in its frame, it floats again the next time it leaves the view.
    setInView(figure, true);
    setInView(figure, false);
    await userEvent.click(
      within(screen.getByRole("region", { name: windowName("Drive clip") })).getByRole(
        "button",
        { name: "Full window" }
      )
    );
    expect(await screen.findByRole("dialog", { name: "Drive clip" })).toBeVisible();
    expect(screen.queryByRole("region")).not.toBeInTheDocument();
  });

  it("shows one window at a time and pauses the video it sends home", async () => {
    const pause = vi
      .spyOn(HTMLMediaElement.prototype, "pause")
      .mockImplementation(() => undefined);
    render(
      <ChatPanelPictureInPictureProvider>
        <ChatPanelVideo
          alt="First clip"
          poster={poster}
          previewTitle="First clip"
          src="a.mp4"
        />
        <ChatPanelVideo
          alt="Second clip"
          poster={poster}
          previewTitle="Second clip"
          src="b.mp4"
        />
      </ChatPanelPictureInPictureProvider>
    );
    const first = await startPlaying("First clip");
    setInView(first, false);
    expect(
      screen.getByRole("region", { name: windowName("First clip") })
    ).toBeVisible();

    const second = await startPlaying("Second clip");
    setInView(second, false);

    expect(screen.getAllByRole("region")).toHaveLength(1);
    expect(
      screen.getByRole("region", { name: windowName("Second clip") })
    ).toBeVisible();
    expect(first).toContainElement(screen.getByLabelText("First clip"));
    expect(within(first).getByRole("button", { name: "Play video" })).toBeVisible();
    expect(pause).toHaveBeenCalled();
  });
});

const playerName = (title: string) => `Mini player: ${title}`;

/** A sound in a retained surface, like a message in Home. */
const RetainedSound = ({
  reveal = vi.fn(),
  revealPlayer = vi.fn(),
  visible = true,
}: {
  reveal?: () => void;
  revealPlayer?: (player: HTMLElement) => void;
  visible?: boolean;
}) => (
  <ChatPanelPictureInPictureProvider>
    <ChatPanelMediaSurfaceProvider
      returnLabel="Jump to message"
      reveal={reveal}
      revealPlayer={revealPlayer}
      visible={visible}
    >
      <div data-testid="message">
        <ChatPanelAudio duration={20} label="intro.mp3" src="intro.mp3" />
      </div>
    </ChatPanelMediaSurfaceProvider>
  </ChatPanelPictureInPictureProvider>
);

const startSound = () => {
  const message = within(screen.getByTestId("message"));
  const bar = message.getByRole("group", { name: "intro.mp3" });
  fireEvent.click(message.getByRole("button", { name: "Play audio" }));
  expect(message.getByRole("button", { name: "Pause audio" })).toBeEnabled();
  return { message, player: bar.parentElement! };
};

const miniPlayer = () =>
  screen.queryByRole("region", { name: playerName("intro.mp3") });

describe("ChatPanelAudio mini player", () => {
  it("follows the reader while its message is out of view, and goes once it is back", () => {
    const pause = vi
      .spyOn(HTMLMediaElement.prototype, "pause")
      .mockImplementation(() => undefined);
    render(<RetainedSound />);
    const { message, player } = startSound();
    expect(miniPlayer()).not.toBeInTheDocument();

    setInView(player, false);
    const mini = within(miniPlayer()!);
    expect(mini.getByText("intro.mp3")).toBeVisible();
    fireEvent.change(mini.getByRole("slider", { name: "Audio playback position" }), {
      target: { value: "12" },
    });
    expect(
      message.getByRole("slider", { name: "Audio playback position" })
    ).toHaveValue("12");

    setInView(player, true);
    expect(miniPlayer()).not.toBeInTheDocument();
    // The same sound plays on: one element, never stopped or started again.
    expect(message.getByRole("button", { name: "Pause audio" })).toBeEnabled();
    expect(HTMLMediaElement.prototype.play).toHaveBeenCalledOnce();
    expect(pause).not.toHaveBeenCalled();
  });

  it("stays while paused in it, and stops with Close until played again", () => {
    render(<RetainedSound />);
    const { message, player } = startSound();
    setInView(player, false);

    fireEvent.click(within(miniPlayer()!).getByRole("button", { name: "Pause audio" }));
    fireEvent.click(within(miniPlayer()!).getByRole("button", { name: "Play audio" }));
    fireEvent.click(within(miniPlayer()!).getByRole("button", { name: "Close" }));

    expect(miniPlayer()).not.toBeInTheDocument();
    expect(message.getByRole("button", { name: "Play audio" })).toBeEnabled();
  });

  it("leaves a sound that is not playing in its message", () => {
    render(<RetainedSound />);
    const player = screen.getByRole("group", { name: "intro.mp3" }).parentElement!;
    setInView(player, false);
    expect(miniPlayer()).not.toBeInTheDocument();
  });

  it("plays on over another page and jumps back to its message", async () => {
    const reveal = vi.fn();
    const revealPlayer = vi.fn();
    const surface = { reveal, revealPlayer };
    const { rerender } = render(<RetainedSound {...surface} />);
    const { message, player } = startSound();

    rerender(<RetainedSound {...surface} visible={false} />);
    fireEvent.click(
      within(miniPlayer()!).getByRole("button", { name: "Jump to message" })
    );
    expect(reveal).toHaveBeenCalledOnce();
    expect(miniPlayer()).not.toBeInTheDocument();

    rerender(<RetainedSound {...surface} />);
    await waitFor(() => expect(revealPlayer).toHaveBeenCalledWith(player));
    expect(message.getByRole("button", { name: "Pause audio" })).toBeEnabled();
  });

  it("follows again when the way back is interrupted", () => {
    render(<RetainedSound />);
    const { player } = startSound();
    setInView(player, false);
    fireEvent.click(
      within(miniPlayer()!).getByRole("button", { name: "Jump to message" })
    );
    expect(miniPlayer()).not.toBeInTheDocument();
    act(() => void vi.advanceTimersByTime(2000));
    expect(miniPlayer()).toBeVisible();
  });

  it("takes the one window from a floating video, which stops", async () => {
    render(
      <ChatPanelPictureInPictureProvider>
        <ChatPanelVideo alt="Clip" poster={poster} previewTitle="Clip" src="clip.mp4" />
        <div data-testid="message">
          <ChatPanelAudio label="intro.mp3" src="intro.mp3" />
        </div>
      </ChatPanelPictureInPictureProvider>
    );
    const video = await startPlaying("Clip");
    setInView(video, false);
    expect(screen.getByRole("region", { name: windowName("Clip") })).toBeVisible();

    const { player } = startSound();
    setInView(player, false);
    expect(screen.getAllByRole("region")).toEqual([miniPlayer()]);
    expect(within(video).getByRole("button", { name: "Play video" })).toBeVisible();
  });

  it("has the download its own bar has", async () => {
    const execute = vi.fn(async () => ({ status: "success" as const }));
    const download = { capability: { execute }, fileName: "intro.mp3" };
    render(
      <ChatPanelPictureInPictureProvider>
        <div data-testid="message">
          <ChatPanelAudio download={download} label="intro.mp3" src="intro.mp3" />
        </div>
      </ChatPanelPictureInPictureProvider>
    );
    const { player } = startSound();
    setInView(player, false);
    fireEvent.click(
      within(miniPlayer()!).getByRole("button", { name: "Download audio" })
    );
    expect(execute).toHaveBeenCalledOnce();
    expect(
      await within(miniPlayer()!).findByRole("button", { name: "Downloaded audio" })
    ).toBeVisible();
  });

  it("puts back only what covers its message, the outermost first", () => {
    const calls: string[] = [];
    const surfaces = (page: boolean, thread: boolean) => (
      <ChatPanelPictureInPictureProvider>
        <ChatPanelMediaSurfaceProvider reveal={() => calls.push("page")} visible={page}>
          <ChatPanelMediaSurfaceProvider
            reveal={() => calls.push("thread")}
            visible={thread}
          >
            <div data-testid="message">
              <ChatPanelAudio label="intro.mp3" src="intro.mp3" />
            </div>
          </ChatPanelMediaSurfaceProvider>
        </ChatPanelMediaSurfaceProvider>
      </ChatPanelPictureInPictureProvider>
    );
    const goBack = () => {
      fireEvent.click(
        within(miniPlayer()!).getByRole("button", { name: "Back to audio" })
      );
      return calls.splice(0);
    };
    const { rerender } = render(surfaces(true, true));
    startSound();

    rerender(surfaces(true, false));
    expect(goBack()).toEqual(["thread"]);
    rerender(surfaces(true, true));
    rerender(surfaces(false, true));
    expect(goBack()).toEqual(["page"]);
    rerender(surfaces(true, true));
    rerender(surfaces(false, false));
    expect(goBack()).toEqual(["page", "thread"]);
  });

  it("holds its place in the list from Play until it is done", () => {
    const held = vi.fn();
    const keepMounted = () => {
      held(true);
      return () => held(false);
    };
    render(
      <ChatPanelPictureInPictureProvider>
        <ChatPanelMediaSurfaceProvider keepMounted={keepMounted}>
          <div data-testid="message">
            <ChatPanelAudio label="intro.mp3" src="intro.mp3" />
          </div>
        </ChatPanelMediaSurfaceProvider>
      </ChatPanelPictureInPictureProvider>
    );
    expect(held).not.toHaveBeenCalled();
    const { player } = startSound();
    expect(held.mock.calls).toEqual([[true]]);

    // Paused in its window it is not done: the window can take the reader back.
    setInView(player, false);
    fireEvent.click(within(miniPlayer()!).getByRole("button", { name: "Pause audio" }));
    expect(held.mock.calls).toEqual([[true]]);
    fireEvent.click(within(miniPlayer()!).getByRole("button", { name: "Close" }));
    expect(held.mock.calls).toEqual([[true], [false]]);
  });
});
