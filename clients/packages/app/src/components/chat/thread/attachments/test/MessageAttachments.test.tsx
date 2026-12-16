import { render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it, vi } from "vitest";
import { MAX_ATTACHMENT_BYTES, type ChatAttachment } from "@comma/core/chat";
import type { CallFn } from "@comma/core-client";
import type { CommaNativeBridge } from "@comma/native-bridge";
import { LocalFilePreviews } from "../../../channel/LocalFilePreviews";
import { groupFileSource } from "../../../../../runtime-files/fileSources";
import { ThreadFileSourceContext } from "../../threadContexts";
import { readAttachmentImage } from "../images/readAttachmentImage";
import { MessageAttachments } from "../MessageAttachments";

const previewUrl =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==";

const makeImageAttachments = (count: number): ChatAttachment[] =>
  Array.from({ length: count }, (_, index) => ({
    blockType: "image",
    fileName: `gen-${index + 1}.png`,
    localFileRef: `lfi1_${String(index).repeat(43).slice(0, 43)}`,
    mimeType: "image/png",
    size: 67,
  }));

describe("MessageAttachments", () => {
  it.each([1, 3, 4])(
    "renders %i agent images through ChatPanelImageGroup with start alignment",
    async (count) => {
      const core = createScriptedCore();
      const preview = vi.fn(async () => ({ url: previewUrl, release: vi.fn() }));
      const { container } = render(
        core.wrap(
          <MessageAttachments
            attachments={makeImageAttachments(count)}
            messageId={`msg_agent_${count}`}
            onPreviewLocalFile={preview}
            section="all"
          />
        )
      );

      await screen.findByRole("img", { name: "gen-1.png" });
      const group = container.querySelector(".chat-panel-image-group");
      expect(group).not.toBeNull();
      expect(group).toHaveAttribute("data-align", "start");

      const cards = container.querySelectorAll(".chat-panel-image-group-card");
      expect(cards).toHaveLength(count);
      if (count === 1) {
        expect(group).toHaveAttribute("data-single", "true");
        expect(screen.getByRole("button", { name: "Copy image" })).toBeInTheDocument();
      } else if (count <= 3) {
        expect(group).not.toHaveAttribute("data-single");
        expect(screen.queryByRole("button", { name: /images/i })).toBeNull();
      } else {
        expect(screen.getByRole("button", { name: `${count} Images` })).toHaveAttribute(
          "aria-expanded",
          "false"
        );
      }
    }
  );

  it("keeps agent 4-image attachment order in one start-aligned deck and flips front card on Next", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore();
    const preview = vi.fn(async () => ({ url: previewUrl, release: vi.fn() }));
    const { container } = render(
      core.wrap(
        <MessageAttachments
          attachments={makeImageAttachments(4)}
          messageId="msg_agent_4_order"
          onPreviewLocalFile={preview}
          section="all"
        />
      )
    );

    await screen.findByRole("img", { name: "gen-1.png" });
    const group = container.querySelector(
      '.chat-panel-image-group[data-align="start"]'
    );
    expect(group).not.toBeNull();
    const cards = [
      ...group!.querySelectorAll<HTMLButtonElement>(".chat-panel-image-group-card"),
    ];
    expect(cards).toHaveLength(4);
    expect(cards.map((card) => card.dataset.stackPos)).toEqual([
      "0",
      "r1",
      "r2",
      "hidden-right",
    ]);
    expect(cards[0]?.querySelector("img")).toHaveAttribute("alt", "gen-1.png");
    expect(cards[1]?.querySelector("img")).toHaveAttribute("alt", "gen-2.png");
    expect(cards[2]?.querySelector("img")).toHaveAttribute("alt", "gen-3.png");
    expect(cards[3]?.querySelector("img")).toBeNull();

    await user.click(screen.getByRole("button", { name: "Show next image" }));
    expect(cards.map((card) => card.dataset.stackPos)).toEqual(["l1", "0", "r1", "r2"]);
    expect(cards[1]?.querySelector("img")).toHaveAttribute("alt", "gen-2.png");
    expect(cards[0]?.querySelector("img")).toHaveAttribute("alt", "gen-1.png");
  });

  it("shows a before and after pair as one comparison, and the other images as before", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore();
    const preview = vi.fn(async () => ({ url: previewUrl, release: vi.fn() }));
    // A Worker's file names its size on its blob only.
    const [first, second, third] = makeImageAttachments(3);
    const attachments = [
      first!,
      second!,
      {
        ...third!,
        blobRef: {
          hash: "a".repeat(64),
          kind: "blob" as const,
          size: 2048,
          uuid: "1".repeat(32),
        },
        size: undefined,
      },
    ];
    const { container } = render(
      core.wrap(
        <MessageAttachments
          attachments={attachments}
          imagePairs={[{ before: 0, after: 2 }]}
          messageId="msg_agent_pair"
          onPreviewLocalFile={preview}
          section="all"
        />
      )
    );

    const compare = await screen.findByRole("button", {
      name: "Compare before and after: gen-1.png, gen-3.png",
    });
    const card = within(compare.closest<HTMLElement>(".chat-panel-image-compare")!);
    // The card's picture is decoration, as a preview card's is: its button names the pair.
    expect(card.getByAltText("gen-1.png")).toBeInTheDocument();
    expect(card.getByAltText("gen-3.png")).toBeInTheDocument();
    expect(card.getByText("67B → 2KB")).toBeInTheDocument();
    const cards = container.querySelectorAll(".chat-panel-image-group-card");
    expect(cards).toHaveLength(1);
    expect(cards[0]?.querySelector("img")).toHaveAttribute("alt", "gen-2.png");

    await user.click(compare);
    const viewer = within(
      await screen.findByRole("dialog", { name: "Before and after" })
    );
    expect(viewer.getByRole("button", { name: "Difference" })).toBeInTheDocument();
  });

  it("opens the pairs of one message in one viewer, where the reader goes between them", async () => {
    const user = userEvent.setup();
    const core = createScriptedCore();
    const preview = vi.fn(async () => ({ url: previewUrl, release: vi.fn() }));
    render(
      core.wrap(
        <MessageAttachments
          attachments={makeImageAttachments(4)}
          imagePairs={[
            { before: 0, after: 1 },
            { before: 2, after: 3 },
          ]}
          messageId="msg_agent_pairs"
          onPreviewLocalFile={preview}
          section="all"
        />
      )
    );

    await user.click(
      await screen.findByRole("button", {
        name: "Compare before and after: gen-3.png, gen-4.png",
      })
    );
    const viewer = within(await screen.findByRole("dialog"));
    expect(viewer.getByAltText("gen-4.png")).toBeInTheDocument();

    await user.click(viewer.getByRole("button", { name: "Show previous comparison" }));
    expect(viewer.getByAltText("gen-1.png")).toBeInTheDocument();
    expect(viewer.getByAltText("gen-2.png")).toBeInTheDocument();
    expect(viewer.queryByAltText("gen-4.png")).toBeNull();
  });

  it("renders collaborative task uploaded images inline through LocalFilePreviews instead of falling back to a file card", async () => {
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:collab-inline-preview");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const png = Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]);
    const core = createScriptedCore({
      calls: (name) => (name === "chat.readGroupImage" ? png : null),
    });
    const bridge = {
      localFiles: {
        preview: vi.fn(async () => ({ status: "unavailable" as const })),
      },
    } as unknown as CommaNativeBridge;
    const previews = new LocalFilePreviews(core.client, bridge, {
      conversationId: "cnv1_collab",
      groupId: "grp_1",
      session: {
        audience: "app",
        authorityInstanceId: "auth_1",
        generation: 1,
        sessionId: "sess_1",
      },
    });
    previews.ensure();

    const taskPath = "/task/cnv1_collab/uploads/AAAAAAAAAAAAAAAAAAAAAA-image.png";
    const { container, unmount } = render(
      core.wrap(
        <ThreadFileSourceContext.Provider
          value={{ conversationId: "cnv1_collab", groupId: "grp_1" }}
        >
          <MessageAttachments
            attachments={[
              {
                blockType: "image",
                fileName: "image.png",
                mimeType: "image/png",
                size: png.byteLength,
                workspacePath: taskPath,
              },
            ]}
            messageId="msg_collab_inline"
            onPreviewLocalFile={(ref) => previews.acquire(ref)}
            section="images"
          />
        </ThreadFileSourceContext.Provider>
      )
    );

    const img = await screen.findByRole("img", { name: "image.png" });
    expect(img).toHaveAttribute("src", "blob:collab-inline-preview");
    expect(container.querySelector(".chat-panel-file")).toBeNull();
    expect(core.sentTo("chat.readGroupImage")).toMatchObject([
      {
        conversationId: "cnv1_collab",
        groupId: "grp_1",
        path: taskPath,
        source: "group-file",
      },
    ]);

    unmount();
    previews.dispose();
    createObjectURL.mockRestore();
    revokeObjectURL.mockRestore();
  });

  it("passes task conversationId when reading a task folder image via readAttachmentImage", async () => {
    const core = createScriptedCore({
      calls: (name) =>
        name === "files.read"
          ? { bytes: Uint8Array.from([137, 80, 78, 71]), type: "image/png" }
          : null,
    });
    const call = ((name, params, signal) =>
      core.client.call(name, params, undefined, signal)) as CallFn;
    const blob = await readAttachmentImage({
      attachment: {
        blockType: "image",
        fileName: "plot.png",
        mimeType: "image/png",
        workspacePath: "/task/charts/plot.png",
      },
      call,
      messageId: "msg_1",
      previewUrl: "blob:unused",
      sourceContext: { conversationId: "cnv1_collab", groupId: "grp_1" },
    });
    expect(blob.type).toBe("image/png");
    expect(core.sentTo("files.read")).toEqual([
      {
        source: "group-file",
        group: "grp_1",
        path: "/task/charts/plot.png",
        task: "cnv1_collab",
      },
    ]);
  });

  it("renders agent file-block PNG attachments inline via attachment source instead of file cards", async () => {
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:agent-file-png-preview");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const png = Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13]);
    const core = createScriptedCore({
      calls: (name) => (name === "chat.readGroupImage" ? png : null),
    });
    const bridge = {
      localFiles: {
        preview: vi.fn(async () => ({ status: "unavailable" as const })),
      },
    } as unknown as CommaNativeBridge;
    const previews = new LocalFilePreviews(core.client, bridge, {
      conversationId: "cnv1_collab",
      groupId: "grp_host",
      session: {
        audience: "app",
        authorityInstanceId: "auth_1",
        generation: 1,
        sessionId: "sess_1",
      },
    });
    previews.ensure();
    let unmount: (() => void) | undefined;
    try {
      ({ unmount } = render(
        core.wrap(
          <ThreadFileSourceContext.Provider
            value={{ conversationId: "cnv1_collab", groupId: "grp_host" }}
          >
            <MessageAttachments
              attachments={[
                {
                  agentId: "agt_worker",
                  attachmentIndex: 1,
                  blobRef: {
                    hash: "a".repeat(64),
                    kind: "blob",
                    size: png.byteLength,
                    uuid: "1".repeat(32),
                  },
                  blockType: "file",
                  fileName: "shot1_base.png",
                },
                {
                  attachmentIndex: 2,
                  blockType: "file",
                  fileName: "shot2_field.png",
                },
                {
                  agentId: "agt_worker",
                  attachmentIndex: 3,
                  blobRef: {
                    hash: "b".repeat(64),
                    kind: "blob",
                    size: MAX_ATTACHMENT_BYTES + 1,
                    uuid: "2".repeat(32),
                  },
                  blockType: "file",
                  fileName: "oversized.png",
                },
                {
                  attachmentIndex: 4,
                  blockType: "file",
                  fileName: "mislabeled.png",
                  mimeType: "application/pdf",
                },
              ]}
              messageId="msg_agent_file_pngs"
              onPreviewLocalFile={(ref) => previews.acquire(ref)}
              section="all"
            />
          </ThreadFileSourceContext.Provider>
        )
      ));

      const first = await screen.findByRole("img", { name: "shot1_base.png" });
      const second = await screen.findByRole("img", { name: "shot2_field.png" });
      expect(first).toHaveAttribute("src", "blob:agent-file-png-preview");
      expect(second).toHaveAttribute("src", "blob:agent-file-png-preview");
      expect(
        screen.queryByTestId("chat-attachment-file-msg_agent_file_pngs-0")
      ).toBeNull();
      expect(
        screen.queryByTestId("chat-attachment-file-msg_agent_file_pngs-1")
      ).toBeNull();
      expect(
        screen.getByTestId("chat-attachment-file-msg_agent_file_pngs-2")
      ).toHaveTextContent("oversized.png");
      expect(
        screen.getByTestId("chat-attachment-file-msg_agent_file_pngs-3")
      ).toHaveTextContent("mislabeled.png");
      expect(core.sentTo("chat.readGroupImage")).toEqual([
        expect.objectContaining({
          conversationId: "cnv1_collab",
          fileName: "shot1_base.png",
          groupId: "grp_host",
          index: 1,
          messageId: "msg_agent_file_pngs",
          source: "attachment",
        }),
        expect.objectContaining({
          conversationId: "cnv1_collab",
          fileName: "shot2_field.png",
          groupId: "grp_host",
          index: 2,
          messageId: "msg_agent_file_pngs",
          source: "attachment",
        }),
      ]);
    } finally {
      unmount?.();
      previews.dispose();
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
    }
  });

  it("does not fall through to workspacePath when an image block fails eligibility", () => {
    const onPreviewLocalFile = vi.fn(async () => ({
      release: () => {},
      url: "blob:should-not-load",
    }));
    const attachments: ChatAttachment[] = [
      {
        attachmentIndex: 0,
        blockType: "image",
        fileName: "mislabeled.png",
        mimeType: "application/pdf",
        workspacePath: "/uploads/abcdefghijklmnopqrstuv-mislabeled.png",
      },
      {
        blockType: "image",
        fileName: "oversized.png",
        mimeType: "image/png",
        size: 10_000_001,
        workspacePath: "/uploads/abcdefghijklmnopqrstuv-oversized.png",
      },
    ];

    render(
      <MessageAttachments
        attachments={attachments}
        messageId="msg_ineligible_image_blocks"
        onPreviewLocalFile={onPreviewLocalFile}
        section="all"
      />
    );

    expect(
      screen.getByTestId("chat-attachment-file-msg_ineligible_image_blocks-0")
    ).toHaveTextContent("mislabeled.png");
    expect(
      screen.getByTestId("chat-attachment-file-msg_ineligible_image_blocks-1")
    ).toHaveTextContent("oversized.png");
    expect(onPreviewLocalFile).not.toHaveBeenCalled();
  });

  it("aligns task file ownership in groupFileSource and readAttachmentImage", async () => {
    expect(
      groupFileSource("grp_host", "cur-task", "/task/other-task/uploads/abc-shot.png")
    ).toEqual({
      group: "grp_host",
      path: "/task/other-task/uploads/abc-shot.png",
      source: "group-file",
      task: "other-task",
    });
    expect(
      groupFileSource("grp_host", "cur-task", "/task/design/uploads/final.png")
    ).toEqual({
      group: "grp_host",
      path: "/task/design/uploads/final.png",
      source: "group-file",
      task: "cur-task",
    });

    const call = vi.fn(async () => ({
      bytes: new Uint8Array([1, 2, 3]),
      type: "image/png",
    }));
    await readAttachmentImage({
      attachment: {
        blockType: "image",
        fileName: "shot.png",
        workspacePath: "/task/other-task/uploads/abc-shot.png",
      },
      call: call as never,
      messageId: "msg_1",
      previewUrl: "blob:preview",
      sourceContext: { conversationId: "cur-task", groupId: "grp_host" },
    });
    expect(call).toHaveBeenCalledWith(
      "files.read",
      {
        group: "grp_host",
        path: "/task/other-task/uploads/abc-shot.png",
        source: "group-file",
        task: "other-task",
      },
      undefined
    );
  });
});
