import type { MarkdownStreamImageResolver } from "@comma/ui/components/markdown-stream";
import type { ChatAttachment } from "@comma/core/chat";
import type { MarkdownTree, MarkdownTreeNode } from "@comma/core/markdown";

const loadableAddress = /^(?:https?:|data:|blob:)/i;

// An Agent writes an image by its workspace path (`![](/artifacts/chart.png)`),
// which the app's origin does not serve.

/**
 * A reply's tree without the images that name a file the message attached:
 * its attachments show that file, so the text does not repeat it. A paragraph
 * that held only such images goes with them.
 */
export function withoutAttachedImages(
  tree: MarkdownTree,
  attachments: readonly ChatAttachment[]
): MarkdownTree {
  const attached = new Set(
    attachments.flatMap((attachment) =>
      [attachment.workspacePath, attachment.fileName].filter((name): name is string =>
        Boolean(name)
      )
    )
  );
  if (attached.size === 0) return tree;
  const keep = (nodes: MarkdownTreeNode[]): MarkdownTreeNode[] =>
    nodes.flatMap((node): MarkdownTreeNode[] => {
      if (typeof node === "string") return [node];
      const [kind, first, second] = node;
      const attributes = (Array.isArray(first) ? second : first) ?? {};
      if (kind === "img" && attached.has(decodedPath(String(attributes.src ?? ""))))
        return [];
      if (!Array.isArray(first)) return [node];
      const children = keep(first);
      if (
        children.length === first.length &&
        children.every((child, i) => child === first[i])
      )
        return [node];
      if (
        kind === "p" &&
        children.every((child) => typeof child === "string" && !child.trim())
      )
        return [];
      return [second ? [kind, children, second] : [kind, children]];
    });
  return keep(tree);
}

/** Two attached images a reply shows as one change: their positions in its attachments. */
export type BeforeAfterImagePair = { before: number; after: number };

const pairRoles = new Map<string, keyof BeforeAfterImagePair>([
  ["before", "before"],
  ["after", "after"],
  ["改动前", "before"],
  ["改动后", "after"],
]);

/**
 * The before and after pictures of a change: a paragraph that holds two
 * attached images and nothing else, one labelled `before` and one `after`
 * (`![before](old.png) ![after](new.png)`). An image with no alt text takes
 * its role from its file name (`checkout-before.png`). A message that has no
 * Markdown tree has no pairs.
 */
export function beforeAfterImagePairs(
  tree: MarkdownTree | undefined,
  attachments: readonly ChatAttachment[]
): BeforeAfterImagePair[] {
  if (!tree || attachments.length < 2) return [];
  const taken = new Set<number>();
  const pairs: BeforeAfterImagePair[] = [];
  const visit = (nodes: MarkdownTreeNode[]) => {
    for (const node of nodes) {
      if (typeof node === "string") continue;
      const [kind, first] = node;
      if (!Array.isArray(first)) continue;
      if (kind !== "p") {
        visit(first);
        continue;
      }
      const images = paragraphImages(first);
      if (images?.length !== 2) continue;
      const roles = images.map(imageRole);
      const beforeAt = roles.indexOf("before");
      if (beforeAt < 0 || roles[1 - beforeAt] !== "after") continue;
      const positions: number[] = [];
      for (const { src } of images) {
        const name = decodedPath(src);
        positions.push(
          attachments.findIndex(
            (attachment, position) =>
              !taken.has(position) &&
              !positions.includes(position) &&
              (attachment.workspacePath === name || attachment.fileName === name)
          )
        );
      }
      const [before, after] = [positions[beforeAt], positions[1 - beforeAt]];
      if (before === undefined || after === undefined || before < 0 || after < 0)
        continue;
      taken.add(before).add(after);
      pairs.push({ before, after });
    }
  };
  visit(tree);
  return pairs;
}

type ParagraphImage = { alt: string; src: string };

/** A paragraph's images when it holds nothing else but the breaks between them. */
function paragraphImages(children: MarkdownTreeNode[]): ParagraphImage[] | undefined {
  const images: ParagraphImage[] = [];
  for (const child of children) {
    if (typeof child === "string") {
      if (child.trim()) return undefined;
      continue;
    }
    const [kind, first, second] = child;
    if (kind === "br" || kind === "softbreak") continue;
    if (kind !== "img") return undefined;
    const attributes = (Array.isArray(first) ? second : first) ?? {};
    images.push({
      alt: String(attributes.alt ?? ""),
      src: String(attributes.src ?? ""),
    });
  }
  return images;
}

function imageRole({ alt, src }: ParagraphImage) {
  const label = alt.trim().toLowerCase();
  if (label) return pairRoles.get(label);
  const stem = (decodedPath(src).split("/").pop() ?? "").replace(/\.[^.]*$/, "");
  const words = stem.toLowerCase().split(/[^a-z0-9]+/);
  const named = (["before", "after"] as const).filter((role) => words.includes(role));
  return named.length === 1 ? named[0] : undefined;
}

/** Any other image named by a path, not an address: its alt text, or the path. */
export const pathImageStandIn: MarkdownStreamImageResolver = ({ alt, src }) =>
  loadableAddress.test(src) ? undefined : alt || decodedPath(src);

function decodedPath(src: string) {
  try {
    return decodeURI(src);
  } catch {
    return src;
  }
}
