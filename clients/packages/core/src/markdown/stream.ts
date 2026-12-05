// A document that grows (a reply streaming in), parsed as it grows (`IncrementalMarkdown`). One parse for every
// client: the core parses a draft reply with it, and a renderer that shows Markdown it was handed as text uses it too.
import { IncrementalMarkdown, type MarkdownNode } from "./parse.ts";
import { toMarkdownTree, type MarkdownTree, type MarkdownTreeNode } from "./tree.ts";

export { IncrementalMarkdown };

const isMarkdownNode = (value: unknown): value is MarkdownNode =>
  typeof value === "object" &&
  value !== null &&
  typeof (value as { type?: unknown }).type === "string";

const loadingNodeCache = new WeakMap<MarkdownNode, boolean>();

/** Whether a node, or one inside it, is still being parsed (an unclosed fence, a link not ended). */
export const hasLoadingMarkdownNode = (node: MarkdownNode): boolean => {
  const cached = loadingNodeCache.get(node);
  if (cached !== undefined) return cached;
  let result = Boolean(node.loading);
  if (!result) {
    for (const value of Object.values(node)) {
      if (isMarkdownNode(value)) {
        if (hasLoadingMarkdownNode(value)) {
          result = true;
          break;
        }
      } else if (Array.isArray(value)) {
        for (const item of value) {
          if (isMarkdownNode(item) && hasLoadingMarkdownNode(item)) {
            result = true;
            break;
          }
        }
        if (result) break;
      }
    }
  }
  loadingNodeCache.set(node, result);
  return result;
};

/** How many root blocks of a parse can no longer change: all once final, else those before the first still open. */
export const stableRootNodeCount = (
  parsedNodes: readonly MarkdownNode[],
  final: boolean
) => {
  if (final) return parsedNodes.length;
  if (parsedNodes.length === 0) return 0;

  const firstLoadingIndex = parsedNodes.findIndex(hasLoadingMarkdownNode);
  if (firstLoadingIndex >= 0) return firstLoadingIndex;

  return Math.max(0, parsedNodes.length - 1);
};

const DRAFT_PARSERS = 8;
const drafts = new Map<
  string,
  {
    parser: IncrementalMarkdown;
    treeCache: WeakMap<MarkdownNode, MarkdownTreeNode>;
    text: string;
    final: boolean;
    tree: MarkdownTree;
  }
>();

/**
 * A draft reply's Markdown as it streams (`ChatAssistantDraft.markdown`): parsed as it grows, the same tree for the
 * same text. Settled root nodes keep their converted `MarkdownTreeNode` references across chunks so deltas touch only
 * the growing tail.
 */
export function draftMarkdown(
  draftId: string,
  text: string,
  final: boolean
): MarkdownTree {
  const kept = drafts.get(draftId);
  if (kept && kept.text === text && kept.final === final) return kept.tree;
  const parser = kept?.parser ?? new IncrementalMarkdown();
  const treeCache = kept?.treeCache ?? new WeakMap<MarkdownNode, MarkdownTreeNode>();
  const tree = toMarkdownTree(parser.parse({ content: text, final }), treeCache);
  drafts.delete(draftId);
  drafts.set(draftId, { parser, treeCache, text, final, tree });
  if (drafts.size > DRAFT_PARSERS) drafts.delete(drafts.keys().next().value!);
  return tree;
}
