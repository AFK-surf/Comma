// The chat list and a chat's messages (admin/mod.rs: GET /chats, GET /threads/:id/entries).
import { type Request, error, param } from "../request.ts";
import type { Route, Tools } from "../admin.ts";

export const routes = ({ read, store }: Tools): Route[] => [
  {
    method: "GET",
    pattern: /^\/chats$/,
    handle: async (r: Request) => {
      const res = await read(r, "chats", { viewer: r.viewer, archived: param(r, "archived") === "1" });
      if (!r.host || !store || res.status !== 200 || !Buffer.isBuffer(res.body)) return res;
      try {
        const rows = JSON.parse(res.body.toString("utf8"));
        if (!Array.isArray(rows)) return res;
        const scoped = rows.filter((row: { thread?: unknown }) => {
          if (typeof row?.thread !== "number") return false;
          const owner = store.threadHostOf(row.thread);
          return owner === r.host;
        });
        return { ...res, body: Buffer.from(JSON.stringify(scoped)) };
      } catch {
        return res;
      }
    },
  },
  {
    method: "GET",
    pattern: /^\/threads\/([^/]+)\/entries$/,
    handle: async (r: Request, [id]: string[]) => {
      // A thread id is an i64 in the Rust route; one that is no number is no thread.
      if (!/^[+-]?\d+$/.test(id)) return error(404, `unknown thread ${id}`);
      return read(r, "entries", { viewer: r.viewer, thread: Number(id), params: r.query });
    },
  },
];
