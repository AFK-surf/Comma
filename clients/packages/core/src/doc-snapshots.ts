// Read-only snapshots of single Feishu or Lark documents in a Team Workspace's Task together
// (`CommaWeb.CollaborationDocImports` on the server). A snapshot is one file of the Task's folder,
// `/task/<task>/imports/doc-<provider>-<doc_token>.md`: a front matter the server writes (each value one JSON scalar),
// then the document's Markdown. Pure functions only: what a link names, what a snapshot's path and front matter say.
// The calls that import and remove snapshots are `collaborations.importDocSnapshot` / `deleteDocSnapshot`.

export type DocProvider = "feishu" | "lark";

/** A supported document link in some text: the link as written (without trailing punctuation) and its provider. */
export interface DocLink {
  url: string;
  provider: DocProvider;
}

/**
 * A link's host names its provider, as the server reads it: `feishu.cn` and `larkoffice.com` are Feishu,
 * `larksuite.com` is Lark. One list, so the client never offers a link the server would refuse as another provider's.
 */
const PROVIDER_HOSTS: readonly (readonly [string, DocProvider])[] = [
  ["feishu.cn", "feishu"],
  ["larkoffice.com", "feishu"],
  ["larksuite.com", "lark"],
];

export function docProviderOfHost(host: string): DocProvider | null {
  const name = host.toLowerCase();
  for (const [suffix, provider] of PROVIDER_HOSTS)
    if (name === suffix || name.endsWith(`.${suffix}`)) return provider;
  return null;
}

// An https link whose path starts with a document (`/docx/<token>`) or a wiki node (`/wiki/<token>`). The rest of the
// link is ASCII URL characters only, so a link written straight into Chinese text ends where the text goes on.
const LINK =
  /https:\/\/([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)\/(?:docx|wiki)\/[A-Za-z0-9_-]+(?:[/?#][A-Za-z0-9\-._~:/?#[\]@!$&'()*+,;=%]*)?/g;
/** What a sentence puts after a link without it being part of it. */
const TRAILING = /[.,;:!?)\]'"]+$/;

/** The first supported Feishu or Lark document or wiki link in `text`, if there is one. */
export function findDocLink(text: string): DocLink | null {
  for (const match of text.matchAll(LINK)) {
    const provider = docProviderOfHost(match[1]!);
    if (provider) return { url: match[0].replace(TRAILING, ""), provider };
  }
  return null;
}

/** `text` is one supported link and nothing else (what the import dialog takes). */
export function parseDocLink(text: string): DocLink | null {
  const trimmed = text.trim();
  const link = findDocLink(trimmed);
  return link && link.url === trimmed ? link : null;
}

const SNAPSHOT_PATH =
  /^\/task\/[^/]+\/imports\/doc-(feishu|lark)-([A-Za-z0-9_-]{8,64})\.md$/;

/** A snapshot file's `<provider>-<doc_token>` (what `DELETE …/doc-imports/:slug` names), or null for any other path. */
export function docSnapshotSlug(path: string): string | null {
  const match = SNAPSHOT_PATH.exec(path);
  return match ? `${match[1]}-${match[2]}` : null;
}

/** What a snapshot's front matter says, as the server wrote it. */
export interface DocSnapshotHeader {
  provider: DocProvider;
  docToken: string;
  sourceUrl: string | null;
  title: string | null;
  revisionId: string | null;
  /** The User id of the person who imported (or last refreshed) it. */
  importedBy: string | null;
  /** ISO 8601. */
  importedAt: string | null;
}

const KEYS = new Set([
  "kind",
  "provider",
  "doc_token",
  "source_url",
  "title",
  "revision_id",
  "imported_by",
  "imported_at",
]);

/**
 * The front matter at the top of a snapshot file: only the server's header, up to the first line `---` after the
 * opening one. The document's own text after it is never read, so nothing an editor wrote in the document can pass for
 * the header. Null when `text` does not start with a whole doc snapshot header.
 */
export function parseDocSnapshotHeader(text: string): DocSnapshotHeader | null {
  if (!text.startsWith("---\n")) return null;
  const end = text.indexOf("\n---\n", 3);
  if (end < 0) return null;
  const fields = new Map<string, unknown>();
  for (const line of text.slice(4, end).split("\n")) {
    const colon = line.indexOf(": ");
    if (colon < 0) continue;
    const key = line.slice(0, colon);
    if (!KEYS.has(key)) continue;
    try {
      fields.set(key, JSON.parse(line.slice(colon + 2)));
    } catch {
      // Not one JSON scalar: not the server's.
    }
  }
  const provider = fields.get("provider");
  const docToken = fields.get("doc_token");
  if (fields.get("kind") !== "doc_snapshot") return null;
  if (provider !== "feishu" && provider !== "lark") return null;
  if (typeof docToken !== "string" || docToken === "") return null;
  const scalar = (key: string) => {
    const value = fields.get(key);
    return typeof value === "string" && value !== ""
      ? value
      : typeof value === "number"
        ? String(value)
        : null;
  };
  return {
    provider,
    docToken,
    sourceUrl: scalar("source_url"),
    title: scalar("title"),
    revisionId: scalar("revision_id"),
    importedBy: scalar("imported_by"),
    importedAt: scalar("imported_at"),
  };
}
