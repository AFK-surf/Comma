export function isClientCiPath(path: string): boolean;
export function isComputerUseCiPath(path: string): boolean;
export function computerUseCiChanged(paths: string[]): boolean;
export function electronCiChanged(paths: string[]): boolean;
export function synchCiChanged(paths: string[]): boolean;
/** `pullRequest`: messages-only changes to the phones' core bundle do not build the apps. */
export function androidCiChanged(
  paths: string[],
  options?: { pullRequest?: boolean }
): boolean;
export function appleCiChanged(
  paths: string[],
  options?: { pullRequest?: boolean }
): boolean;
export function clientCiChanged(paths: string[]): boolean;
export function clientBuildChanged(paths: string[]): boolean;
export function electronBuildChanged(paths: string[]): boolean;
export function websiteChanged(paths: string[]): boolean;
export function workflowCiChanged(paths: string[]): boolean;
export function clientCiOutputs(
  files: string[],
  options?: {
    all?: boolean;
    scope?: string;
    pullRequest?: boolean;
    androidFiles?: string[];
    androidAll?: boolean;
  }
): {
  client: boolean;
  apple: boolean;
  android: boolean;
  electron: boolean;
  website: boolean;
  computer_use?: boolean;
  synch?: boolean;
  workflows?: boolean;
};
export function gitChangedFiles(base: string, head: string, cwd: string): string[];
export function writeGitHubOutput(
  path: string,
  key: string,
  value: string
): Promise<void>;
export function validateClientGate(
  needs: Record<
    string,
    { result: string; outputs?: Record<string, string | undefined> }
  >,
  options?: {
    /** False for a pull request without the `full-e2e` label: its full E2E jobs skip. */
    fullE2e?: boolean;
    /** Allowlisted job ids skipped on `push: main` after `reuseJob` succeeded. */
    reusedJobs?: Iterable<string>;
    /** Gate job whose success authorizes `reusedJobs` (`"queue-reuse"` by default). */
    reuseJob?: "queue-reuse" | "changes";
  }
): string[];
