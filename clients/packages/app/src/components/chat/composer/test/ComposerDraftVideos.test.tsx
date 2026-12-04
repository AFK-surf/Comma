import type { DraftAttachment } from "@comma/core/chat";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { act, render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { expect, it, vi } from "vitest";
import { Composer } from "../Composer";
import { fixedDraftSource } from "../conversationDraft";

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

const files = { groupId: "g", conversationId: "c" };

const video = (
  id: string,
  status: DraftAttachment["status"] = "uploaded"
): DraftAttachment => ({
  error: undefined,
  id,
  isImage: false,
  name: `${id}.mp4`,
  path: status === "uploaded" ? `/uploads/${"f".repeat(22)}-${id}.mp4` : undefined,
  size: 3,
  status,
});

const streamOf = (id: string) =>
  JSON.stringify({
    source: "group-file",
    group: "g",
    path: `/uploads/${"f".repeat(22)}-${id}.mp4`,
  });

function setup(stream: { status: string; url: string | null }) {
  const streams = new Map<string, number>();
  const count = (topic: Record<string, unknown>, by: number) => {
    if (topic.topic !== "fileStream") return;
    const source = String(topic.source);
    streams.set(source, (streams.get(source) ?? 0) + by);
    if (streams.get(source) === 0) streams.delete(source);
  };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "fileStream" ? stream : undefined),
    calls: () => null,
    onSubscribe: (topic) => count(topic, 1),
    onUnsubscribe: (topic) => count(topic, -1),
  });
  const composer = (props: Partial<Parameters<typeof Composer>[0]>) =>
    core.wrap(
      <Composer
        draftSource={fixedDraftSource("")}
        onDraftChange={() => {}}
        onSend={() => {}}
        submitDisabled={false}
        {...props}
      />
    );
  return { composer, core, streams };
}

it("plays an uploaded video from its upload's stream, and lets the stream go once the video leaves the draft", async () => {
  const { composer, core, streams } = setup({
    status: "ready",
    url: "comma-file://stream/one",
  });
  const { rerender, unmount } = render(
    composer({ draftAttachments: [video("clip", "uploading")], draftFiles: files })
  );
  await flush();
  // Still uploading: a spinner, and nothing read.
  expect(
    screen.getByTestId("video-attachment").querySelector('[data-state="loading"]')
  ).not.toBeNull();
  expect(streams.size).toBe(0);

  rerender(
    composer({ draftAttachments: [video("clip"), video("take")], draftFiles: files })
  );
  await flush();
  expect([...streams.keys()]).toEqual([streamOf("clip"), streamOf("take")]);
  const [tile] = screen.getAllByTestId("video-attachment");
  expect(tile!.querySelector("video")?.getAttribute("src")).toBe(
    "comma-file://stream/one#t=0.001"
  );
  await user().click(within(tile!).getByRole("button", { name: "Preview clip.mp4" }));
  expect(
    within(await screen.findByRole("dialog", { name: "clip.mp4" })).getByLabelText(
      "clip.mp4",
      { selector: "video" }
    )
  ).toHaveAttribute("src", "comma-file://stream/one");
  expect(core.sentTo("files.read")).toEqual([]);
  act(() => screen.getByRole("button", { name: "Close preview" }).click());
  await flush();

  // Removed: its stream goes once nothing shows it, the other stays.
  rerender(composer({ draftAttachments: [video("take")], draftFiles: files }));
  await advance(30_000);
  expect([...streams.keys()]).toEqual([streamOf("take")]);

  // The composer gone: so is the last stream.
  unmount();
  await advance(30_000);
  expect(streams.size).toBe(0);
});

it("holds no more streams than a message takes attachments", async () => {
  const { composer, streams } = setup({ status: "opening", url: null });
  render(
    composer({
      draftAttachments: Array.from({ length: 9 }, (_, index) => video(`v${index}`)),
      draftFiles: files,
    })
  );
  await flush();
  expect(streams.size).toBe(8);
});

it("shows a staged video as its file where no stream can play it", async () => {
  const { composer, streams } = setup({ status: "unsupported", url: null });
  const { rerender } = render(
    composer({ draftAttachments: [video("clip")], draftFiles: files })
  );
  await flush();
  expect(screen.queryByTestId("video-attachment")).toBeNull();
  expect(screen.getByText("clip.mp4")).toBeVisible();

  // A composer not told where the draft's files are reads nothing, as before.
  rerender(composer({ draftAttachments: [video("clip")] }));
  await advance(30_000);
  expect(streams.size).toBe(0);
  expect(screen.queryByTestId("video-attachment")).toBeNull();
  expect(screen.getByText("clip.mp4")).toBeVisible();
});
