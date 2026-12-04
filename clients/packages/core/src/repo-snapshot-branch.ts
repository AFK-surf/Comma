// The new branch of a pull request a person opens of a sandbox's change to a repository snapshot
// (`collaborations.createRepoSnapshotPr`): what it starts as, and why a name the person typed cannot be one. Pure, so
// a surface checks it as the person types; the server checks it again.

/**
 * Why `branch` cannot be the new branch of a pull request into `baseRef`: `invalid` where the server would refuse its
 * name (a name `git check-ref-format --branch` takes, in fewer characters), `base` when it is the base branch itself;
 * null when it can.
 */
export function repoSnapshotBranchProblem(
  branch: string,
  baseRef: string
): "invalid" | "base" | null {
  if (
    branch.length === 0 ||
    new TextEncoder().encode(branch).length > 200 ||
    !/^[A-Za-z0-9._/-]+$/.test(branch) ||
    /^[-/.]/.test(branch) ||
    /(\/|\.|\.lock)$/.test(branch) ||
    ["..", "//", "/.", ".lock/"].some((part) => branch.includes(part)) ||
    branch === "HEAD" ||
    /^[0-9a-f]{40}$/.test(branch)
  )
    return "invalid";
  if (branch.toLowerCase() === baseRef.replace(/^refs\/heads\//, "").toLowerCase())
    return "base";
  return null;
}

/** The new branch a pull request of a reviewed change starts with: named after the change, so it is rarely taken. */
export const defaultRepoSnapshotBranch = (proposalSha256: string) =>
  `comma/changes-${proposalSha256.slice(0, 8)}`;
