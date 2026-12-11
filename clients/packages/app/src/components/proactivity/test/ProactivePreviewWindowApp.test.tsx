import { flush } from "@comma/test-utils/fake-clock";
import { act, render, screen, within } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import type { ProactiveLocalRunState } from "@comma/native-bridge";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import {
  ProactivePreviewWindowApp,
  type ProactivePreviewBridge,
  type ProactivePreviewWindowState,
} from "../ProactivePreviewWindowApp";
import { fakeLocalRun, ready, scopeD1, scopeD2 } from "../../../test/localRunFake";

const originD1 = {
  workspaceId: "ws_1",
  deviceId: "dev_1",
  userId: "lin@example.com",
  scopeEpoch: 1,
};

const open: ProactivePreviewWindowState = {
  status: "open",
  workspaceId: "ws_1",
  preview: {
    draftId: "draft_1",
    draftRev: 3,
    mailKey: "mail:q4",
    intentEpoch: "e7",
    title: "Q4 Review PRD",
    bodyMarkdown: "## Agreed scope\n\n1. Ship one PDF before 15:00.",
    snapshotAtMs: testEpoch,
    staleUnverified: false,
    discussionUpdated: false,
    contributingSources: [],
  },
};

const other: ProactivePreviewWindowState = {
  ...open,
  preview: {
    ...open.preview!,
    draftId: "draft_2",
    draftRev: 1,
    mailKey: "mail:margin",
    intentEpoch: "e9",
    title: "Margin gap follow-up",
    bodyMarkdown: "## Scope\n\n1. Reconcile the hardware margin.",
  },
};

const acme = { runtime: "claude" as const, targetDir: "/Users/lin/code/acme-web" };
const unconfirmed = "Couldn’t confirm it started. Try again. It won’t run twice.";

function previewState(read: () => Promise<ProactivePreviewWindowState>) {
  const listeners = new Set<(state: ProactivePreviewWindowState) => void>();
  return {
    state: {
      subscribe: vi.fn((listener: (state: ProactivePreviewWindowState) => void) => {
        let superseded = false;
        const live = (next: ProactivePreviewWindowState) => {
          superseded = true;
          listener(next);
        };
        listeners.add(live);
        void read().then((current) => {
          if (listeners.has(live) && !superseded) listener(current);
        });
        return () => {
          listeners.delete(live);
        };
      }),
    },
    publish: (next: ProactivePreviewWindowState) =>
      act(() => listeners.forEach((listener) => listener(next))),
  };
}

function windowBridge(
  initial: ProactivePreviewWindowState,
  local: ProactiveLocalRunState = ready(scopeD1),
  read: () => Promise<ProactivePreviewWindowState> = () => Promise.resolve(initial)
) {
  const preview = previewState(read);
  const run = fakeLocalRun(local);
  const fake = {
    ...run.bridge,
    activePreview: preview.state,
    previewDraft: vi.fn(() => Promise.resolve({ ok: true })),
    saveDraftLocal: vi.fn<ProactivePreviewBridge["saveDraftLocal"]>(() =>
      Promise.resolve({ ok: true, savedPath: "/Users/lin/prd.md" })
    ),
    discardDraft: vi.fn(() => Promise.resolve({ ok: true })),
    applyProposal: vi.fn<ProactivePreviewBridge["applyProposal"]>(() =>
      Promise.resolve({ ok: true, taskId: "task_1" })
    ),
    openExternalSource: vi.fn(() => Promise.resolve({ ok: true })),
  } satisfies ProactivePreviewBridge;
  return { fake, publish: preview.publish, local: run };
}

async function mount(
  initial: ProactivePreviewWindowState,
  local?: ProactiveLocalRunState
) {
  const b = windowBridge(initial, local);
  render(<ProactivePreviewWindowApp bridge={b.fake} />);
  await flush();
  return { ...b, user: userEvent.setup() };
}

it("converts the draft on screen in the cloud sandbox by default", async () => {
  const t = await mount(open);
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await flush();
  expect(t.fake.applyProposal).toHaveBeenCalledExactlyOnceWith({
    workspaceId: "ws_1",
    mailKey: "mail:q4",
    lane: "R",
    draftId: "draft_1",
    draftRev: 3,
    intentEpoch: "e7",
    target: { kind: "sandbox" },
  });
  expect(t.fake.runOnThisMac).not.toHaveBeenCalled();
});

it("saves the draft on screen to this Mac by its own ids", async () => {
  const t = await mount(open);
  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await flush();
  expect(t.fake.saveDraftLocal).toHaveBeenCalledExactlyOnceWith({
    workspaceId: "ws_1",
    draftId: "draft_1",
    draftRev: 3,
    suggestedFileName: "prd.md",
    burnAfterSave: false,
  });
});

it("runs on the remembered tool and folder it shows with mode=remembered", async () => {
  const t = await mount(open, ready(scopeD1, { choice: acme }));
  expect(
    screen.getByRole("button", { name: "Where the Task runs: This Mac · Claude Code" })
  ).toBeInTheDocument();
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await flush();
  expect(t.fake.runOnThisMac).toHaveBeenCalledExactlyOnceWith({
    ...originD1,
    draftId: "draft_1",
    draftRev: 3,
    runtime: "claude",
    targetDir: "/Users/lin/code/acme-web",
    mode: "remembered",
  });
  expect(t.fake.applyProposal).not.toHaveBeenCalled();
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
});

it("opens the local confirmation dialog when a remembered run answers confirmation_required", async () => {
  const t = await mount(open, ready(scopeD1, { choice: acme }));
  const release = t.local.hold(t.fake.runOnThisMac);
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await t.local.publish(
    ready(scopeD1, {
      choice: { runtime: "codex", targetDir: "/Users/lin/code/billing" },
    })
  );
  await release({ ok: false, errorCode: "confirmation_required" });
  await flush();
  const dialog = within(
    screen.getByRole("dialog", { name: "Run on Lin’s MacBook Pro" })
  );
  expect(dialog.getByRole("button", { name: /Coding tool/i })).toHaveTextContent(
    "Codex"
  );
  expect(dialog.getByText("/Users/lin/code/billing")).toBeInTheDocument();
  expect(screen.queryByRole("alert")).not.toBeInTheDocument();
  expect(t.fake.applyProposal).not.toHaveBeenCalled();
});

it("opens a local confirmation dialog for another tool, picks folder locally, and runs with mode=confirmed", async () => {
  const t = await mount(open);
  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: Cloud sandbox" })
  );
  await t.user.click(screen.getByRole("menuitem", { name: /Codex on this Mac/ }));
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  const dialog = within(
    screen.getByRole("dialog", { name: "Run on Lin’s MacBook Pro" })
  );
  // Change runtime in local React state via DS Dropdown (no Main IPC).
  await t.user.click(dialog.getByRole("button", { name: /Coding tool/i }));
  await t.user.click(screen.getByRole("option", { name: "Antigravity" }));
  expect(dialog.getByRole("button", { name: /Coding tool/i })).toHaveTextContent(
    "Antigravity"
  );
  // Pick folder via pickTargetDirectory(origin) and write directly to local state.
  await t.user.click(dialog.getByRole("button", { name: "Choose folder…" }));
  await flush();
  expect(t.fake.pickTargetDirectory).toHaveBeenCalledExactlyOnceWith(originD1);
  expect(dialog.getByText("/Users/lin/code/picked")).toBeInTheDocument();

  await t.user.click(dialog.getByRole("button", { name: "Run" }));
  await vi.waitFor(() => {
    expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  });
  expect(t.fake.runOnThisMac).toHaveBeenCalledExactlyOnceWith({
    ...originD1,
    draftId: "draft_1",
    draftRev: 3,
    runtime: "agy",
    targetDir: "/Users/lin/code/picked",
    mode: "confirmed",
    revision: 7,
  });
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  expect(t.fake.applyProposal).not.toHaveBeenCalled();
});

it("closes the local dialog and drops late answers when Main leaves the scope", async () => {
  const t = await mount(open, ready(scopeD1, { choice: acme }));
  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: This Mac · Claude Code" })
  );
  await t.user.click(screen.getByRole("menuitem", { name: "Change tool or folder…" }));
  const release = t.local.hold(t.fake.runOnThisMac);
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  expect(t.fake.runOnThisMac).toHaveBeenCalledExactlyOnceWith({
    ...originD1,
    draftId: "draft_1",
    draftRev: 3,
    runtime: "claude",
    targetDir: "/Users/lin/code/acme-web",
    mode: "confirmed",
    revision: 7,
  });
  await t.local.publish(ready(scopeD2));
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  await release({ ok: false, errorCode: "station_unavailable" });
  await flush();
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  expect(screen.queryByRole("alert")).not.toBeInTheDocument();
});

it("ignores a late pickTargetDirectory answer after the dialog closes", async () => {
  const t = await mount(open);
  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: Cloud sandbox" })
  );
  await t.user.click(screen.getByRole("menuitem", { name: /Codex on this Mac/ }));
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  const releasePick = t.local.hold(t.fake.pickTargetDirectory);
  await t.user.click(screen.getByRole("button", { name: "Choose folder…" }));
  await t.user.click(screen.getByRole("button", { name: "Cancel" }));
  expect(screen.queryByRole("dialog")).not.toBeInTheDocument();
  await releasePick({ ok: true, targetDir: "/Users/lin/code/stale" });
  await flush();
  // Reopening starts fresh without the stale folder.
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  expect(screen.getByText("No folder chosen yet")).toBeInTheDocument();
});

it("says it cannot confirm a confirmed Run started when no answer comes from Main, until tool changes", async () => {
  const t = await mount(open, ready(scopeD1, { choice: acme }));
  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: This Mac · Claude Code" })
  );
  await t.user.click(screen.getByRole("menuitem", { name: "Change tool or folder…" }));
  t.fake.runOnThisMac.mockRejectedValueOnce(new Error("No answer from Main"));
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  await flush();
  expect(screen.getByRole("alert")).toHaveTextContent(unconfirmed);
  expect(screen.getByRole("button", { name: "Cancel" })).toBeEnabled();
  await t.user.click(screen.getByRole("button", { name: /Coding tool/i }));
  await t.user.click(screen.getByRole("option", { name: "Codex" }));
  expect(screen.queryByRole("alert")).not.toBeInTheDocument();
});

it("says it cannot confirm a run with the remembered choice started when no answer comes from Main", async () => {
  const t = await mount(open, ready(scopeD1, { choice: acme }));
  t.fake.runOnThisMac.mockRejectedValueOnce(new Error("No answer from Main"));
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await flush();
  expect(screen.getByRole("alert")).toHaveTextContent(unconfirmed);
});

it.each([
  ["signed_out", unconfirmed],
  ["outcome_unknown", unconfirmed],
  ["source_revoked", unconfirmed],
  ["already_accepted", "This draft was already submitted. Check Tasks."],
])(
  "says what is known of a run on this Mac that Main answers %s, for remembered and confirmed runs",
  async (errorCode, line) => {
    const t = await mount(open, ready(scopeD1, { choice: acme }));
    t.fake.runOnThisMac.mockResolvedValueOnce({ ok: false, errorCode });
    await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
    await flush();
    expect(screen.getByRole("alert")).toHaveTextContent(line);

    await t.user.click(
      screen.getByRole("button", {
        name: "Where the Task runs: This Mac · Claude Code",
      })
    );
    await t.user.click(
      screen.getByRole("menuitem", { name: "Change tool or folder…" })
    );
    t.fake.runOnThisMac.mockResolvedValueOnce({ ok: false, errorCode });
    const dialog = within(
      screen.getByRole("dialog", { name: "Run on Lin’s MacBook Pro" })
    );
    await t.user.click(dialog.getByRole("button", { name: "Run" }));
    await vi.waitFor(() => {
      expect(dialog.getByRole("alert")).toHaveTextContent(line);
    });
  }
);

it("still cannot confirm a Run started when a retry after an unknown outcome is refused", async () => {
  const t = await mount(open, ready(scopeD1, { choice: acme }));
  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: This Mac · Claude Code" })
  );
  await t.user.click(screen.getByRole("menuitem", { name: "Change tool or folder…" }));
  t.fake.runOnThisMac.mockResolvedValueOnce({
    ok: false,
    errorCode: "outcome_unknown",
  });
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  await flush();
  expect(screen.getByRole("alert")).toHaveTextContent(unconfirmed);
  t.fake.runOnThisMac.mockResolvedValueOnce({ ok: false, errorCode: "source_revoked" });
  await t.user.click(screen.getByRole("button", { name: "Run" }));
  await flush();
  expect(screen.getByRole("alert")).toHaveTextContent(unconfirmed);
});

it("says it cannot confirm a run with the remembered choice started only while Main is in the scope it ran in", async () => {
  const t = await mount(open, ready(scopeD1, { choice: acme }));
  const release = t.local.hold(t.fake.runOnThisMac);
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await t.local.publish(ready(scopeD2, { choice: acme }));
  await release({ ok: false, errorCode: "station_unavailable" });
  await flush();
  expect(screen.queryByRole("alert")).not.toBeInTheDocument();

  const release2 = t.local.hold(t.fake.runOnThisMac);
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await release2({ ok: false, errorCode: "station_unavailable" });
  await flush();
  expect(screen.getByRole("alert")).toHaveTextContent(unconfirmed);
});

it("stays on the draft Main moved it to when an older answer about the one before lands later", async () => {
  const waiting: ((state: ProactivePreviewWindowState) => void)[] = [];
  const b = windowBridge(
    open,
    ready(scopeD1),
    () => new Promise((resolve) => waiting.push(resolve))
  );
  render(<ProactivePreviewWindowApp bridge={b.fake} />);
  b.publish(other);
  await act(async () => {
    for (const answer of waiting.splice(0)) answer(open);
  });
  await flush();
  expect(screen.getByText("Margin gap follow-up")).toBeInTheDocument();
  expect(screen.queryByText("Q4 Review PRD")).not.toBeInTheDocument();
});

it("asks Main to read this Mac's tools again for each draft it shows", async () => {
  const t = await mount(open);
  expect(t.fake.refreshLocalRun).toHaveBeenLastCalledWith(originD1);
  t.publish(other);
  await flush();
  expect(t.fake.refreshLocalRun).toHaveBeenCalledTimes(2);
});

it("shows the next draft in full once one is discarded", async () => {
  const t = await mount(open);
  await t.user.click(screen.getByRole("button", { name: "Discard" }));
  await flush();
  expect(t.fake.discardDraft).toHaveBeenCalledExactlyOnceWith({
    workspaceId: "ws_1",
    draftId: "draft_1",
    draftRev: 3,
  });
  t.publish(other);
  await flush();
  expect(screen.getByText("Margin gap follow-up")).toBeInTheDocument();
  expect(screen.getByText("Reconcile the hardware margin.")).toBeInTheDocument();
});

it("reads a draft again by the ids its refusal names", async () => {
  const t = await mount({
    status: "error",
    workspaceId: "ws_1",
    draftId: "draft_1",
    draftRev: 3,
    errorCode: "permission_unverifiable",
    retryable: true,
  });
  await t.user.click(screen.getByRole("button", { name: "Try again" }));
  await flush();
  expect(t.fake.previewDraft).toHaveBeenCalledExactlyOnceWith({
    workspaceId: "ws_1",
    draftId: "draft_1",
    draftRev: 3,
  });
});

it("offers only the tools this Mac can run, including Antigravity", async () => {
  const t = await mount(open);
  await t.user.click(
    screen.getByRole("button", { name: "Where the Task runs: Cloud sandbox" })
  );
  expect(
    screen.getByRole("menuitem", { name: /Claude Code on this Mac/ })
  ).toBeInTheDocument();
  expect(
    screen.getByRole("menuitem", { name: /DeepSeek on this Mac/ })
  ).toBeInTheDocument();
  expect(
    screen.getByRole("menuitem", { name: /Antigravity on this Mac/ })
  ).toBeInTheDocument();
  expect(screen.queryByRole("menuitem", { name: /Cursor/ })).not.toBeInTheDocument();
  await t.user.keyboard("{Escape}");
});

it("offers no place to choose where Main has no run on this Mac", async () => {
  const t = await mount(open, { scope: null });
  expect(
    screen.queryByRole("button", { name: /^Where the Task runs/ })
  ).not.toBeInTheDocument();
  expect(t.fake.refreshLocalRun).not.toHaveBeenCalled();
  await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
  await flush();
  expect(t.fake.applyProposal).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({ target: { kind: "sandbox" } })
  );
});

const SAMPLE_PNG_B64 =
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";

it.each([
  ["image/png", "draft.png"],
  ["image/jpeg", "draft.jpg"],
  ["image/webp", "draft.webp"],
] as const)(
  "saves an %s image draft with %s and preserves convert and discard contracts",
  async (artifactMime, expectedName) => {
    const imageState: ProactivePreviewWindowState = {
      status: "open",
      workspaceId: "ws_1",
      preview: {
        draftId: "draft_img",
        draftRev: 2,
        mailKey: "mail:img",
        intentEpoch: "e11",
        artifactKind: "image",
        artifactMime,
        imageBase64: SAMPLE_PNG_B64,
        title: "Launch Hero Draft",
        bodyMarkdown: "Draft hero banner for the announcement.",
        snapshotAtMs: testEpoch,
        staleUnverified: false,
        discussionUpdated: false,
        contributingSources: [],
      },
    };
    const t = await mount(imageState);
    const img = screen.getByRole("img", { name: "Launch Hero Draft" });
    expect(img).toHaveAttribute("src", `data:${artifactMime};base64,${SAMPLE_PNG_B64}`);

    await t.user.click(screen.getByRole("button", { name: "Save" }));
    await flush();
    expect(t.fake.saveDraftLocal).toHaveBeenCalledExactlyOnceWith({
      workspaceId: "ws_1",
      draftId: "draft_img",
      draftRev: 2,
      suggestedFileName: expectedName,
      burnAfterSave: false,
    });

    await vi.waitFor(() => {
      expect(screen.getByRole("button", { name: "Save" })).toBeEnabled();
    });
    t.fake.saveDraftLocal.mockResolvedValueOnce({ ok: false, errorCode: "io_error" });
    await t.user.click(screen.getByRole("button", { name: "Save" }));
    await vi.waitFor(() => {
      expect(screen.getByRole("alert")).toHaveTextContent(
        "Couldn’t save the image. Nothing was written."
      );
    });

    await t.user.click(screen.getByRole("button", { name: "Convert to Task" }));
    await flush();
    expect(t.fake.applyProposal).toHaveBeenCalledExactlyOnceWith({
      workspaceId: "ws_1",
      mailKey: "mail:img",
      lane: "R",
      draftId: "draft_img",
      draftRev: 2,
      intentEpoch: "e11",
      target: { kind: "sandbox" },
    });

    await t.user.click(screen.getByRole("button", { name: "Discard" }));
    await flush();
    expect(t.fake.discardDraft).toHaveBeenCalledExactlyOnceWith({
      workspaceId: "ws_1",
      draftId: "draft_img",
      draftRev: 2,
    });
  }
);

it("mounts a sandboxed demo iframe with offline notice, keeps it mounted across lease renewals, and unmounts on revoke", async () => {
  const demoHtml =
    '<!doctype html><script src="https://cdn.example/widget.js"></script><main>Quota</main>';
  const demoState: ProactivePreviewWindowState = {
    status: "open",
    workspaceId: "ws_1",
    preview: {
      draftId: "draft_demo",
      draftRev: 4,
      mailKey: "mail:demo",
      intentEpoch: "e12",
      artifactKind: "demo",
      artifactMime: "text/html",
      demoHtml,
      title: "Quota Estimator",
      bodyMarkdown: "Adjust seats to compare tiers.",
      snapshotAtMs: testEpoch,
      staleUnverified: false,
      discussionUpdated: false,
      contributingSources: [],
    },
  };
  const t = await mount(demoState);
  const iframe = screen.getByTestId("file-preview-html") as HTMLIFrameElement;
  expect(iframe.tagName).toBe("IFRAME");
  expect(iframe).toHaveAttribute("title", "Quota Estimator");
  expect(screen.getByTestId("file-preview-html-offline-notice")).toBeInTheDocument();

  // Save as demo.html and report demo-specific save error.
  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await flush();
  expect(t.fake.saveDraftLocal).toHaveBeenCalledExactlyOnceWith({
    workspaceId: "ws_1",
    draftId: "draft_demo",
    draftRev: 4,
    suggestedFileName: "demo.html",
    burnAfterSave: false,
  });

  await vi.waitFor(() => {
    expect(screen.getByRole("button", { name: "Save" })).toBeEnabled();
  });
  t.fake.saveDraftLocal.mockResolvedValueOnce({ ok: false, errorCode: "io_error" });
  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await vi.waitFor(() => {
    expect(screen.getByRole("alert")).toHaveTextContent(
      "Couldn’t save demo.html. Nothing was written."
    );
  });

  // IPC rejection / lost reply must not claim nothing was written.
  t.fake.saveDraftLocal.mockRejectedValueOnce(new Error("ipc reply lost"));
  await t.user.click(screen.getByRole("button", { name: "Save" }));
  await vi.waitFor(() => {
    const alert = screen.getByRole("alert");
    expect(alert).toHaveTextContent(
      "Couldn't confirm whether the file was saved. Check the location you chose."
    );
    expect(alert.textContent).not.toMatch(/Nothing was written|未写入/);
  });

  // Ordinary lease_only=1 renewal updates metadata without remounting or re-initializing the iframe.
  const postMessageSpy = vi.fn();
  Object.defineProperty(iframe, "contentWindow", {
    configurable: true,
    value: { postMessage: postMessageSpy },
  });
  t.publish({
    ...demoState,
    preview: {
      ...demoState.preview!,
      discussionUpdated: true,
      staleUnverified: true,
    },
  });
  await flush();
  expect(screen.getByTestId("file-preview-html")).toBe(iframe);
  expect(postMessageSpy).not.toHaveBeenCalled();
  expect(screen.getByRole("status")).toHaveTextContent(
    "The discussion has moved on since this draft."
  );

  // Revocation / expiration unmounts the iframe cleanly.
  t.publish({
    status: "error",
    workspaceId: "ws_1",
    draftId: "draft_demo",
    errorCode: "source_revoked",
  });
  await flush();
  expect(screen.queryByTestId("file-preview-html")).not.toBeInTheDocument();
});
