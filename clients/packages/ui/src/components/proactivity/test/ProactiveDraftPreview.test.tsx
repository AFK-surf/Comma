import { render, screen, within } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import {
  ProactiveDraftPreview,
  type ProactiveDraftContent,
  type ProactiveDraftContentBase,
  type ProactiveDraftImageMime,
  type ProactiveDraftPreviewProps,
  type ProactiveDraftPreviewState,
} from "../ProactiveDraftPreview";

// The memory-only preview of a drafted PRD: what it draws from the draft Main holds,
// that nothing in it reaches the network, and which action each control asks for.
// Main's lease, discard and Apply are tested where they run.

const thread = "https://acme.slack.com/archives/C04FIN/p1796905800";

const draft = (
  patch: Partial<ProactiveDraftContentBase> = {}
): ProactiveDraftContent => ({
  title: "Q4 Review PRD",
  bodyMarkdown: [
    "# Q4 Review PRD",
    "",
    "## Verbatim facts",
    `- Lin: “Can you share the Q4 review before the 3pm sync?” ([Slack](${thread}))`,
    "",
    "## Agreed scope",
    "1. Ship one PDF before 15:00.",
  ].join("\n"),
  snapshotAtMs: testEpoch,
  staleUnverified: false,
  discussionUpdated: false,
  contributingSources: [
    {
      sourceId: "s1",
      toolkit: "slack",
      label: "#finance",
      url: thread,
      readStatus: "verified",
    },
    {
      sourceId: "s2",
      toolkit: "notion",
      label: "Q4 targets",
      url: "https://www.notion.so/acme/Q4-targets-0123456789abcdef0123456789abcdef",
      readStatus: "unread",
    },
  ],
  ...patch,
});

function preview(
  state: ProactiveDraftPreviewState,
  props: Partial<ProactiveDraftPreviewProps> = {}
) {
  const handlers = {
    onOpenSource: vi.fn(),
    onConvertToTask: vi.fn(),
    onSaveLocal: vi.fn(),
    onDismiss: vi.fn(),
    onRetry: vi.fn(),
    onChangeLocalChoice: vi.fn(),
  };
  const view = render(<ProactiveDraftPreview state={state} {...handlers} {...props} />);
  return {
    ...handlers,
    view,
    user: userEvent.setup(),
    show: (next: ProactiveDraftPreviewState) =>
      view.rerender(<ProactiveDraftPreview state={next} {...handlers} {...props} />),
  };
}

it("draws remote images as placeholders and loads nothing from the draft", () => {
  const fetch = vi.spyOn(globalThis, "fetch");
  const t = preview({
    status: "open",
    draft: draft({
      bodyMarkdown: [
        "## Open questions",
        "",
        "![](https://attacker.example/pixel.png)",
        "",
        "![Q4 chart](https://attacker.example/chart.png)",
        "",
        '<img src="https://evil.example/x.png"> and <iframe src="https://evil.example"></iframe>',
        "",
        `See [the thread](${thread}).`,
      ].join("\n"),
    }),
  });

  const page = t.view.container;
  // Nothing that fetches: no image, frame, embed or link element, and no address on any element.
  expect(
    page.querySelectorAll(
      "img, picture, source, video, audio, iframe, object, embed, link, script"
    )
  ).toHaveLength(0);
  expect(
    page.querySelectorAll("[src], [srcset], [href], [poster], [data], [background]")
  ).toHaveLength(0);
  expect(fetch).not.toHaveBeenCalled();
  // What was blocked is said in words where the image would have been.
  expect(
    screen.getByText("Remote image blocked to prevent tracking")
  ).toBeInTheDocument();
  expect(
    screen.getByText("Remote image “Q4 chart” blocked to prevent tracking")
  ).toBeInTheDocument();
  // Raw HTML is text, never markup.
  expect(page).toHaveTextContent('<img src="https://evil.example/x.png">');
});

it("opens a source only when it is pressed, and only an https address", async () => {
  const t = preview({
    status: "open",
    draft: draft({
      bodyMarkdown: `Read [the thread](${thread}), [this](javascript:alert(1)) and [that](http://example.com).`,
    }),
  });

  const chip = screen.getByRole("button", { name: "Open #finance" });
  const link = screen.getByRole("button", { name: "the thread" });
  await t.user.hover(chip);
  await t.user.hover(link);
  expect(t.onOpenSource).not.toHaveBeenCalled();

  await t.user.click(chip);
  await t.user.click(link);
  expect(t.onOpenSource.mock.calls).toEqual([[thread], [thread]]);
  // A script or plain-http address stays words: there is nothing to press.
  expect(screen.queryByRole("button", { name: "this" })).not.toBeInTheDocument();
  expect(screen.queryByRole("button", { name: "that" })).not.toBeInTheDocument();
  expect(t.view.container).toHaveTextContent("this and that.");
  // A source that could not be read in full says so, to the eye and to assistive tech.
  expect(
    screen.getByRole("button", { name: "Open Q4 targets, not fully read" })
  ).toHaveTextContent("(not fully read)");
});

it("keeps the draft being read when the discussion moves on, and says so in one line", () => {
  const shown = draft();
  const t = preview({ status: "open", draft: shown });
  const body = screen.getByRole("article").textContent;
  expect(screen.queryByRole("status")).not.toBeInTheDocument();

  t.show({
    status: "open",
    draft: { ...shown, discussionUpdated: true, staleUnverified: true },
  });
  // One line, both facts, nothing to press: the draft on screen stays as it was.
  const hint = screen.getByRole("status");
  expect(hint).toHaveTextContent("The discussion has moved on since this draft.");
  expect(hint).toHaveTextContent("Based on the");
  expect(hint.querySelector("button")).toBeNull();
  expect(screen.getByRole("article").textContent).toBe(body);
});

it("converts in the cloud sandbox unless a tool on this Mac is picked", async () => {
  const t = preview({ status: "open", draft: draft() }, { localRuntimes: ["claude"] });

  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  expect(t.onConvertToTask).toHaveBeenLastCalledWith({ kind: "sandbox" });

  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: Cloud sandbox" })
  );
  await t.user.click(screen.getByRole("menuitem", { name: /Claude Code on this Mac/ }));
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  expect(t.onConvertToTask).toHaveBeenLastCalledWith({
    kind: "station",
    runtime: "claude",
  });

  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await t.user.click(screen.getByRole("button", { name: "Discard" }));
  expect(t.onSaveLocal).toHaveBeenCalledOnce();
  expect(t.onDismiss).toHaveBeenCalledOnce();
});

it("runs on the tool and folder remembered from the last confirmation, while that tool is on", async () => {
  const remembered = {
    runtime: "claude" as const,
    targetDir: "/Users/lin/code/acme-web",
  };
  const t = preview(
    { status: "open", draft: draft() },
    { localRuntimes: ["claude"], localChoice: remembered }
  );

  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  expect(t.onConvertToTask).toHaveBeenLastCalledWith({
    kind: "station",
    runtime: "claude",
  });

  // The menu names it with its folder, and offers to ask again.
  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: This Mac · Claude Code" })
  );
  expect(screen.getByRole("menuitem", { name: /Claude Code/ })).toHaveTextContent(
    "acme-web"
  );
  await t.user.click(screen.getByRole("menuitem", { name: "Change tool or folder…" }));
  expect(t.onChangeLocalChoice).toHaveBeenCalledOnce();

  // Turned off in Settings: only the cloud sandbox, with nothing to choose.
  t.view.unmount();
  const off = preview(
    { status: "open", draft: draft() },
    { localRuntimes: [], localChoice: remembered }
  );
  expect(
    screen.queryByRole("button", { name: /^Where the Task runs/ })
  ).not.toBeInTheDocument();
  await off.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  expect(off.onConvertToTask).toHaveBeenLastCalledWith({ kind: "sandbox" });
});

it("turns the action on its way, holds the others, and says when one failed", async () => {
  const t = preview({ status: "open", draft: draft(), busy: "save" });
  for (const name of ["Convert to Task", "Discard"])
    expect(screen.getByRole("button", { name })).toBeDisabled();
  expect(
    screen
      .getByRole("button", { name: "Convert to Task" })
      .querySelector(".motion-safe\\:animate-spin")
  ).toBeNull();
  // The one on its way keeps its look and turns, and a second press does nothing.
  const save = screen.getByRole("button", { name: "Save" });
  expect(save).toHaveAttribute("aria-disabled", "true");
  expect(save.querySelector(".motion-safe\\:animate-spin")).not.toBeNull();
  await t.user.click(save);
  expect(t.onSaveLocal).not.toHaveBeenCalled();

  t.show({
    status: "open",
    draft: draft(),
    actionError: "Couldn’t create the Task. Try again.",
  });
  expect(screen.getByRole("alert")).toHaveTextContent(
    "Couldn’t create the Task. Try again."
  );
  expect(screen.getByRole("button", { name: "Convert to Task" })).toBeEnabled();
});

it("fails closed with a retry when access to a source cannot be confirmed", async () => {
  const t = preview({ status: "permission-unverifiable" });
  const notice = screen.getByRole("status");
  expect(
    within(notice).getByText("Can’t confirm your access right now")
  ).toBeInTheDocument();
  expect(screen.queryByRole("article")).not.toBeInTheDocument();
  await t.user.click(screen.getByRole("button", { name: "Try again" }));
  expect(t.onRetry).toHaveBeenCalledOnce();
});

// 1x1 transparent PNG in canonical base64.
const SAMPLE_PNG_B64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";

const imageDraft = (
  patch: Partial<ProactiveDraftContentBase> & {
    artifactMime?: ProactiveDraftImageMime;
    imageBase64?: string;
  } = {}
): ProactiveDraftContent => {
  const { artifactMime = "image/png", imageBase64 = SAMPLE_PNG_B64, ...rest } = patch;
  return {
    ...draft({
      title: "Q4 Architecture Diagram",
      bodyMarkdown: "Flow from [Slack](#finance) to edge cache.",
      ...rest,
    }),
    artifactKind: "image",
    artifactMime,
    imageBase64,
  };
};

it("renders an in-memory image draft with caption, sources, and actions without network loads", async () => {
  const fetch = vi.spyOn(globalThis, "fetch");
  const t = preview(
    {
      status: "open",
      draft: imageDraft({
        bodyMarkdown: `Draft diagram for [the thread](${thread}).\n\n![](https://attacker.example/pixel.png)`,
        discussionUpdated: true,
      }),
    },
    { localRuntimes: ["claude"] }
  );

  const img = screen.getByRole("img", { name: "Q4 Architecture Diagram" });
  expect(img).toHaveAttribute("src", `data:image/png;base64,${SAMPLE_PNG_B64}`);
  expect(fetch).not.toHaveBeenCalled();
  // Caption remote image is still blocked; caption link and source links remain interactive.
  expect(
    screen.getByText("Remote image blocked to prevent tracking")
  ).toBeInTheDocument();
  expect(screen.getByRole("status")).toHaveTextContent(
    "The discussion has moved on since this draft."
  );
  // No copy-markdown button in image mode.
  expect(screen.queryByRole("button", { name: /copy/i })).not.toBeInTheDocument();

  await t.user.click(screen.getByRole("button", { name: "Open #finance" }));
  await t.user.click(screen.getByRole("button", { name: "the thread" }));
  expect(t.onOpenSource.mock.calls).toEqual([[thread], [thread]]);

  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await t.user.click(screen.getByRole("button", { name: "Discard" }));
  expect(t.onSaveLocal).toHaveBeenCalledOnce();
  expect(t.onConvertToTask).toHaveBeenLastCalledWith({ kind: "sandbox" });
  expect(t.onDismiss).toHaveBeenCalledOnce();
});

it("renders an interactive demo draft through renderDemo with caption, sources, and actions", async () => {
  const demoHtml = "<!doctype html><main>Pricing calculator</main>";
  const renderDemo = vi.fn((html: string, title: string) => (
    <div data-testid="demo-slot" data-title={title}>
      {html}
    </div>
  ));
  const t = preview(
    {
      status: "open",
      draft: {
        ...draft({
          title: "Pricing Tier Calculator",
          bodyMarkdown: `Interactive mockup for [the thread](${thread}).`,
        }),
        artifactKind: "demo",
        artifactMime: "text/html",
        demoHtml,
      },
    },
    { localRuntimes: ["claude"], renderDemo }
  );

  expect(renderDemo).toHaveBeenCalledWith(demoHtml, "Pricing Tier Calculator");
  expect(screen.getByTestId("demo-slot")).toHaveTextContent(demoHtml);
  expect(
    screen.getByRole("region", { name: "Interactive demo preview" })
  ).toHaveAttribute("data-artifact-kind", "demo");
  expect(screen.queryByRole("img")).not.toBeInTheDocument();

  await t.user.click(screen.getByRole("button", { name: "Open #finance" }));
  await t.user.click(screen.getByRole("button", { name: "the thread" }));
  expect(t.onOpenSource.mock.calls).toEqual([[thread], [thread]]);

  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await t.user.click(screen.getByRole("button", { name: "Discard" }));
  expect(t.onSaveLocal).toHaveBeenCalledOnce();
  expect(t.onConvertToTask).toHaveBeenLastCalledWith({ kind: "sandbox" });
  expect(t.onDismiss).toHaveBeenCalledOnce();
});
