import { CoreClient } from "@comma/core-kernel/client";
import { Effect } from "effect";
import { describe, expect, it } from "vitest";
import { createCollabGuestClient } from "../src/hosts/collab-guest.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

function setup(configureHost?: (host: FakeHost) => void) {
  const host = new FakeHost();
  configureHost?.(host);
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn("user-1"));
  return { host, core, client };
}

describe("whiteboard core calls", () => {
  it("reads a whiteboard, handles 404, and propagates server errors", async () => {
    const { host, core, client } = setup();
    host.api.on("GET", "/v1/comma/groups/grp_1/whiteboards/wb_1", () => ({
      ...json(200, { board: { id: "wb_1", nodes: [] }, revision: "rev_1" }),
      headers: [
        ["content-type", "application/json"],
        ["etag", '"rev_1"'],
      ],
    }));
    host.api.on("GET", "/v1/comma/groups/grp_1/whiteboards/wb_missing", () =>
      json(404, { error: "not_found" })
    );
    host.api.on("GET", "/v1/comma/groups/grp_1/whiteboards/wb_err", () =>
      json(503, { error: "boom" })
    );

    try {
      const ok = await client.call("whiteboard.get", {
        groupId: "grp_1",
        boardId: "wb_1",
      });
      expect(ok).toEqual({
        kind: "ok",
        board: { id: "wb_1", nodes: [] },
        revision: "rev_1",
      });

      const missing = await client.call("whiteboard.get", {
        groupId: "grp_1",
        boardId: "wb_missing",
      });
      expect(missing).toEqual({ kind: "not_found" });

      const failed = await client.call("whiteboard.get", {
        groupId: "grp_1",
        boardId: "wb_err",
      });
      expect(failed).toEqual({
        kind: "error",
        status: 503,
        message: "HTTP 503",
      });
    } finally {
      client.close();
      core.close();
    }
  });

  it("saves a whiteboard with If-Match, returns 412 conflict, and rejects empty revision", async () => {
    const { host, core, client } = setup();
    const seenIfMatch: string[] = [];
    host.api.on("PUT", "/v1/comma/groups/grp_1/whiteboards/wb_1", (req) => {
      const ifMatch =
        req.headers?.find(([k]) => k.toLowerCase() === "if-match")?.[1] ?? "";
      seenIfMatch.push(ifMatch);
      if (ifMatch === '"rev_stale"') {
        return {
          ...json(412, {
            error: "revision_conflict",
            revision: "rev_remote",
            board: { id: "wb_1", nodes: [{ id: "n_remote" }] },
          }),
          headers: [
            ["content-type", "application/json"],
            ["etag", '"rev_remote"'],
          ],
        };
      }
      return {
        ...json(200, {
          board: { id: "wb_1", nodes: [{ id: "n_ok" }] },
          revision: "rev_2",
        }),
        headers: [
          ["content-type", "application/json"],
          ["etag", '"rev_2"'],
        ],
      };
    });

    try {
      const emptyRev = await client.call("whiteboard.put", {
        groupId: "grp_1",
        boardId: "wb_1",
        board: { id: "wb_1" },
        ifMatch: "   ",
      });
      expect(emptyRev).toEqual({
        kind: "error",
        status: 428,
        message: "Missing If-Match revision",
      });
      expect(seenIfMatch).toEqual([]);

      const conflict = await client.call("whiteboard.put", {
        groupId: "grp_1",
        boardId: "wb_1",
        board: { id: "wb_1" },
        ifMatch: "rev_stale",
      });
      expect(conflict).toEqual({
        kind: "conflict",
        board: { id: "wb_1", nodes: [{ id: "n_remote" }] },
        revision: "rev_remote",
      });

      const saved = await client.call("whiteboard.put", {
        groupId: "grp_1",
        boardId: "wb_1",
        board: { id: "wb_1" },
        ifMatch: "rev_remote",
      });
      expect(saved).toEqual({
        kind: "ok",
        board: { id: "wb_1", nodes: [{ id: "n_ok" }] },
        revision: "rev_2",
      });
      expect(seenIfMatch).toEqual(['"rev_stale"', '"rev_remote"']);
    } finally {
      client.close();
      core.close();
    }
  });

  it("pins attachments, uploads and reads group files, and runs image ops", async () => {
    const { host, core, client } = setup();
    host.api.on(
      "POST",
      "/v1/comma/groups/grp_1/conversations/cnv1_t/messages/msg_1/attachments/0/workspace-file",
      () => json(200, { path: "/uploads/pinned.png", name: "pinned.png", size: 42 })
    );
    host.api.on("POST", "/v1/comma/groups/grp_1/files", (req) => {
      const contentType =
        req.headers?.find(([k]) => k.toLowerCase() === "content-type")?.[1] ?? "";
      expect(contentType).toContain("multipart/form-data; boundary=");
      return json(200, { path: "/uploads/uploaded.png", name: "crop.png", size: 4 });
    });
    host.api.on("GET", "/v1/comma/groups/grp_1/files", (req) => {
      const path = new URL(req.path, "http://x").searchParams.get("path");
      if (path === "/uploads/uploaded.png") {
        return {
          status: 200,
          headers: [["content-type", "image/png"]],
          body: new Uint8Array([1, 2, 3, 4]),
        };
      }
      return json(404, { error: "not_found" });
    });
    host.api.on(
      "POST",
      "/v1/comma/workspaces/ws_1/whiteboards/wb_1/image-ops",
      (req) => {
        const body = req.body as { action?: string };
        expect(body.action).toBe("remove_bg");
        return json(200, {
          file_path: "/uploads/nobg.png",
          mime_type: "image/png",
          name: "nobg.png",
          size: 128,
          action: "remove_bg",
          source_node_id: "n_1",
          task_conversation_id: "cnv1_t",
        });
      }
    );

    try {
      const pinned = await client.call("whiteboard.pinAttachment", {
        groupId: "grp_1",
        conversationId: "cnv1_t",
        messageId: "msg_1",
        attachmentIndex: 0,
      });
      expect(pinned).toEqual({
        path: "/uploads/pinned.png",
        name: "pinned.png",
        size: 42,
      });

      const uploaded = await client.call("whiteboard.uploadFile", {
        groupId: "grp_1",
        fileName: "crop.png",
        bytes: new Uint8Array([1, 2, 3, 4]),
        mimeType: "image/png",
      });
      expect(uploaded).toEqual({
        path: "/uploads/uploaded.png",
        name: "crop.png",
        size: 4,
      });

      const read = await client.call("whiteboard.readFile", {
        groupId: "grp_1",
        filePath: "/uploads/uploaded.png",
      });
      expect(read).toEqual({
        bytes: new Uint8Array([1, 2, 3, 4]),
        type: "image/png",
      });

      const missingFile = await client.call("whiteboard.readFile", {
        groupId: "grp_1",
        filePath: "/uploads/does-not-exist.png",
      });
      expect(missingFile).toBeNull();

      const op = await client.call("whiteboard.runImageOp", {
        workspaceId: "ws_1",
        boardId: "wb_1",
        client_request_id: "wb-op-1",
        task_conversation_id: "cnv1_t",
        action: "remove_bg",
        source_node_id: "n_1",
        source_file_path: "/uploads/uploaded.png",
        source_title: "Photo",
      });
      expect(op).toEqual({
        file_path: "/uploads/nobg.png",
        mime_type: "image/png",
        name: "nobg.png",
        size: 128,
        action: "remove_bg",
        source_node_id: "n_1",
        task_conversation_id: "cnv1_t",
      });
    } finally {
      client.close();
      core.close();
    }
  });

  it("streams video uploads via raw PUT and delegates Apple image transcoding to host.transcodeImage", async () => {
    const { host, core, client } = setup((h) => {
      h.transcodeImage = (input) =>
        Effect.succeed({
          bytes: new Uint8Array([255, 216, 255]),
          name: input.name.replace(/\.heic$/i, ".jpg"),
          mediaType: "image/jpeg",
        });
    });
    let seenPath = "";
    let seenContentType = "";
    host.api.on("PUT", "/v1/comma/groups/grp_1/files", (req) => {
      seenPath = req.path;
      seenContentType =
        req.headers?.find(([k]) => k.toLowerCase() === "content-type")?.[1] ?? "";
      return json(201, {
        path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-IMG_4821.mov",
        name: "IMG_4821.mov",
        size: 4,
      });
    });

    try {
      const streamed = await client.call("whiteboard.uploadFileStream", {
        groupId: "grp_1",
        fileName: "IMG_4821.mov",
        bytes: new Uint8Array([0, 0, 0, 20]),
        mimeType: "video/quicktime",
      });
      expect(seenPath).toContain("name=IMG_4821.mov&size=4");
      expect(seenContentType).toBe("application/octet-stream");
      expect(streamed).toEqual({
        path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-IMG_4821.mov",
        name: "IMG_4821.mov",
        size: 4,
      });

      const transcoded = await client.call("whiteboard.transcodeImage", {
        bytes: new Uint8Array([0, 0, 0, 24]),
        name: "IMG_0001.heic",
        mediaType: "image/heic",
      });
      expect(transcoded).toEqual({
        bytes: new Uint8Array([255, 216, 255]),
        name: "IMG_0001.jpg",
        mediaType: "image/jpeg",
      });
    } finally {
      client.close();
      core.close();
    }
  });

  it("exports trimmed video clips and normalizes Apple images via backend endpoints", async () => {
    const { host, core, client } = setup();
    host.api.on(
      "POST",
      "/v1/comma/workspaces/ws_1/whiteboards/wb_1/video-export",
      (req) => {
        const body = req.body as {
          task_conversation_id: string;
          source_file_path: string;
          source_title?: string;
          trim_start_ms: number;
          trim_end_ms: number;
          muted: boolean;
          playback_rate: number;
        };
        expect(body.task_conversation_id).toBe("cnv1_t");
        expect(body.source_file_path).toBe("/uploads/clip.mov");
        expect(body.source_title).toBe("Clip");
        expect(body.trim_start_ms).toBe(2000);
        expect(body.trim_end_ms).toBe(8000);
        expect(body.muted).toBe(true);
        expect(body.playback_rate).toBe(1.5);
        return json(200, {
          file_path: "/uploads/exported-clip.mp4",
          mime_type: "video/mp4",
          name: "exported-clip.mp4",
          size: 8192,
          duration_ms: 4000,
        });
      }
    );
    host.api.on(
      "POST",
      "/v1/comma/workspaces/ws_1/whiteboards/wb_1/media-normalize",
      (req) => {
        const contentType =
          req.headers?.find(([k]) => k.toLowerCase() === "content-type")?.[1] ?? "";
        expect(contentType).toBe("image/heic");
        expect(req.path).toContain("task_conversation_id=cnv1_t");
        expect(req.path).toContain("name=IMG_9999.heic");
        return json(200, {
          file_path: "/uploads/normalized.jpg",
          mime_type: "image/jpeg",
          name: "normalized.jpg",
          size: 4096,
          natural_w: 1600,
          natural_h: 1200,
        });
      }
    );

    try {
      const exported = await client.call("whiteboard.exportVideo", {
        workspaceId: "ws_1",
        boardId: "wb_1",
        task_conversation_id: "cnv1_t",
        source_file_path: "/uploads/clip.mov",
        source_title: "Clip",
        trim_start_ms: 2000,
        trim_end_ms: 8000,
        muted: true,
        playback_rate: 1.5,
        format: "mp4",
      });
      expect(exported).toEqual({
        file_path: "/uploads/exported-clip.mp4",
        mime_type: "video/mp4",
        name: "exported-clip.mp4",
        size: 8192,
        duration_ms: 4000,
      });

      const normalized = await client.call("whiteboard.normalizeMedia", {
        workspaceId: "ws_1",
        boardId: "wb_1",
        taskConversationId: "cnv1_t",
        fileName: "IMG_9999.heic",
        bytes: new Uint8Array([0, 0, 0, 24]),
        mimeType: "image/heic",
      });
      expect(normalized).toEqual({
        file_path: "/uploads/normalized.jpg",
        mime_type: "image/jpeg",
        name: "normalized.jpg",
        size: 4096,
        natural_w: 1600,
        natural_h: 1200,
      });
    } finally {
      client.close();
      core.close();
    }
  });

  it("parses multi-layer split_layers responses with optional layers array", async () => {
    const { host, core, client } = setup();
    host.api.on("POST", "/v1/comma/workspaces/ws_1/whiteboards/wb_1/image-ops", () =>
      json(200, {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-fg.png",
        mime_type: "image/png",
        name: "fg.png",
        action: "split_layers",
        layers: [
          {
            label: "foreground",
            file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-fg.png",
            mime_type: "image/png",
            name: "fg.png",
            size: 1024,
          },
          {
            label: "background",
            file_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-bg.png",
            mime_type: "image/png",
            name: "bg.png",
            size: 2048,
          },
        ],
      })
    );

    try {
      const res = await client.call("whiteboard.runImageOp", {
        workspaceId: "ws_1",
        boardId: "wb_1",
        client_request_id: "wb-op-split-1",
        task_conversation_id: "cnv1_t",
        action: "split_layers",
        source_node_id: "n_1",
        source_file_path: "/uploads/cccccccccccccccccccccc-src.png",
        source_title: "Poster",
      });
      expect(res).toEqual({
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-fg.png",
        mime_type: "image/png",
        name: "fg.png",
        action: "split_layers",
        layers: [
          {
            label: "foreground",
            file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-fg.png",
            mime_type: "image/png",
            name: "fg.png",
            size: 1024,
          },
          {
            label: "background",
            file_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-bg.png",
            mime_type: "image/png",
            name: "bg.png",
            size: 2048,
          },
        ],
      });
    } finally {
      client.close();
      core.close();
    }
  });

  it("parses real backend realtime-ticket responses without color_index and with null display_name", async () => {
    const { host, core, client } = setup();
    host.api.on(
      "POST",
      "/v1/comma/groups/grp_1/whiteboards/wb_rt/realtime-ticket",
      () =>
        json(200, {
          ticket: "rt_tok_123",
          ws_url: "wss://salix.example.test/v1/comma/whiteboard-realtime",
          conn_id: "conn_1",
          server_now_ms: 1_700_000_000_000,
          actor: {
            user_id: "usr_1",
            display_name: null,
            avatar_url:
              "/v1/comma/collaborations/grp_1/wb_rt/members/usr_1/avatar/av_1",
            role: "member",
            is_guest: false,
            can_write: true,
          },
        })
    );
    host.api.on(
      "POST",
      "/v1/comma/groups/grp_1/whiteboards/wb_bad/realtime-ticket",
      () => json(200, { unexpected: true })
    );

    try {
      const ok = await client.call("whiteboard.realtimeTicket", {
        groupId: "grp_1",
        boardId: "wb_rt",
      });
      expect(ok).toEqual({
        kind: "ok",
        ticket: {
          ticket: "rt_tok_123",
          ws_url: "wss://salix.example.test/v1/comma/whiteboard-realtime",
          conn_id: "conn_1",
          server_now_ms: 1_700_000_000_000,
          actor: {
            user_id: "usr_1",
            display_name: "",
            avatar_url:
              "/v1/comma/collaborations/grp_1/wb_rt/members/usr_1/avatar/av_1",
            role: "member",
            is_guest: false,
            can_write: true,
          },
        },
      });

      const bad = await client.call("whiteboard.realtimeTicket", {
        groupId: "grp_1",
        boardId: "wb_bad",
      });
      expect(bad).toEqual({
        kind: "error",
        status: 200,
        message: "Invalid realtime ticket response",
        nonRetryable: true,
      });
    } finally {
      client.close();
      core.close();
    }
  });

  it("routes collaborator pinAttachment, uploadFile, uploadFileStream, and normalizeMedia to collaboration endpoints", async () => {
    const { host, core, client } = setup();
    const seenPaths: string[] = [];

    host.api.on(
      "POST",
      "/v1/comma/collaborations/grp_c/cnv1_c/whiteboard/pin-attachment",
      (req) => {
        seenPaths.push(req.path);
        expect(req.body).toEqual({
          conversation_id: "cnv1_c",
          message_id: "msg_9",
          attachment_index: 2,
        });
        return json(200, {
          path: "/uploads/collab-pinned.png",
          name: "collab-pinned.png",
          size: 99,
        });
      }
    );
    host.api.on(
      "POST",
      "/v1/comma/collaborations/grp_c/cnv1_c/whiteboard/uploads",
      (req) => {
        seenPaths.push(req.path);
        const contentType =
          req.headers?.find(([k]) => k.toLowerCase() === "content-type")?.[1] ?? "";
        expect(contentType).toContain("multipart/form-data; boundary=");
        return json(200, {
          path: "/uploads/collab-up.png",
          name: "collab-up.png",
          size: 4,
        });
      }
    );
    host.api.on(
      "POST",
      "/v1/comma/collaborations/grp_c/cnv1_c/whiteboard/media-normalize",
      (req) => {
        seenPaths.push(req.path);
        expect(req.path).toContain("task_conversation_id=cnv1_c");
        expect(req.path).toContain("name=IMG_1.heic");
        return json(200, {
          file_path: "/uploads/collab-norm.jpg",
          mime_type: "image/jpeg",
          name: "collab-norm.jpg",
          size: 2048,
          natural_w: 800,
          natural_h: 600,
        });
      }
    );

    try {
      const pinned = await client.call("whiteboard.pinAttachment", {
        groupId: "grp_c",
        conversationId: "cnv1_c",
        messageId: "msg_9",
        attachmentIndex: 2,
        scope: "collaborator",
        taskId: "cnv1_c",
      });
      expect(pinned).toEqual({
        path: "/uploads/collab-pinned.png",
        name: "collab-pinned.png",
        size: 99,
      });

      const uploaded = await client.call("whiteboard.uploadFile", {
        groupId: "grp_c",
        fileName: "collab-up.png",
        bytes: new Uint8Array([1, 2, 3, 4]),
        mimeType: "image/png",
        scope: "collaborator",
        taskId: "cnv1_c",
      });
      expect(uploaded).toEqual({
        path: "/uploads/collab-up.png",
        name: "collab-up.png",
        size: 4,
      });

      const streamed = await client.call("whiteboard.uploadFileStream", {
        groupId: "grp_c",
        fileName: "clip.mp4",
        bytes: new Uint8Array([0, 0, 0, 1]),
        mimeType: "video/mp4",
        scope: "collaborator",
        taskId: "cnv1_c",
      });
      expect(streamed).toEqual({
        path: "/uploads/collab-up.png",
        name: "collab-up.png",
        size: 4,
      });

      const normalized = await client.call("whiteboard.normalizeMedia", {
        workspaceId: "ws_1",
        boardId: "cnv1_c",
        groupId: "grp_c",
        scope: "collaborator",
        taskConversationId: "cnv1_c",
        fileName: "IMG_1.heic",
        bytes: new Uint8Array([0, 0, 0, 24]),
        mimeType: "image/heic",
      });
      expect(normalized).toEqual({
        file_path: "/uploads/collab-norm.jpg",
        mime_type: "image/jpeg",
        name: "collab-norm.jpg",
        size: 2048,
        natural_w: 800,
        natural_h: 600,
      });
      expect(seenPaths).toHaveLength(4);
    } finally {
      client.close();
      core.close();
    }
  });

  it("reads member/collaborator whiteboard-avatar via files.read and guest avatar via collab-guest", async () => {
    const { host, core, client } = setup();
    host.api.on("GET", "/v1/comma/whiteboards/g1/wb_t1/avatars/u1/av1", () => ({
      status: 200,
      headers: [["content-type", "image/webp"]],
      body: new Uint8Array([9, 8, 7, 6]),
    }));

    try {
      const memberAvatar = await client.call("files.read", {
        source: "whiteboard-avatar",
        group: "g1",
        board: "wb_t1",
        user: "u1",
        revision: "av1",
      });
      expect(memberAvatar).toEqual({
        bytes: new Uint8Array([9, 8, 7, 6]),
        type: "image/webp",
      });
    } finally {
      client.close();
      core.close();
    }

    const seenGuestRequests: Array<{ url: string; auth: string | null }> = [];
    const guestClient = createCollabGuestClient(
      "https://salix.example.test",
      "invite_tok_1",
      (async (input: RequestInfo | URL, init?: RequestInit) => {
        const headers = new Headers(init?.headers);
        seenGuestRequests.push({
          url: String(input),
          auth: headers.get("authorization"),
        });
        return new Response(new Uint8Array([4, 3, 2, 1]), {
          status: 200,
          headers: { "content-type": "image/png" },
        });
      }) as typeof fetch
    );
    const guestAvatar = await guestClient.readWhiteboardAvatar(
      "guest_tok_1",
      "/v1/comma/public/collaborations/task/whiteboard/avatars/u1/av1"
    );
    expect(guestAvatar).toEqual({
      bytes: new Uint8Array([4, 3, 2, 1]),
      type: "image/png",
    });
    expect(seenGuestRequests).toEqual([
      {
        url: "https://salix.example.test/v1/comma/public/collaborations/task/whiteboard/avatars/u1/av1",
        auth: "Bearer guest_tok_1",
      },
    ]);
    // Rejects non-whiteboard-avatar paths
    expect(
      await guestClient.readWhiteboardAvatar(
        "guest_tok_1",
        "/v1/comma/whiteboards/g1/wb_t1/avatars/u1/av1"
      )
    ).toBeNull();
  });
});
