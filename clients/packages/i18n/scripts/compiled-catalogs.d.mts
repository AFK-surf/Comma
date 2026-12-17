export const viteIsServer: string;
export function hostCache(): string | undefined;
export function ensureCompiled(given: {
  restoreOnly: true;
  directory?: string;
  isServer?: string;
  cache?: string | undefined;
}): Promise<"current" | "restored" | "missing">;
export function ensureCompiled(given?: {
  isServer?: string;
  directory?: string;
  cache?: string | undefined;
  backfill?: string | undefined;
  compile?: (job: {
    project: string;
    outdir: string;
    emitTsDeclarations: boolean;
  }) => Promise<unknown>;
}): Promise<"current" | "restored" | "compiled">;
