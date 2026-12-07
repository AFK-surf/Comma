import { randomUUID } from "node:crypto";
import { constants } from "node:fs";
import {
  copyFile,
  lstat,
  mkdir,
  readdir,
  realpath,
  rename,
  rm,
  stat,
  writeFile,
} from "node:fs/promises";
import { basename, dirname, extname, isAbsolute, join, relative } from "node:path";
import {
  audioCaptureDriveFileSchema,
  type AudioCaptureDriveFile,
  type AudioCaptureOpenSavedResult,
  type AudioCaptureRecording,
  type SynchronicityMutationResult,
} from "@comma/native-bridge";
import type { SynchronicityProvider } from "../synchronicity";
import { resolveLocalDriveTarget } from "../synchronicity/local-path";

/** Logical space prefix for recordings kept only in Electron Main's local non-synced directory. */
export const LOCAL_RECORDING_SPACE_PREFIX = "local:";
const LOCAL_WORKSPACE_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;
const LOCAL_OUTPUT_PATH_PATTERN =
  /^recording\/(?:[a-zA-Z0-9][a-zA-Z0-9._-]{0,200}|\d{4}-\d{2}-\d{2}\/[a-zA-Z0-9][a-zA-Z0-9 ()._-]{0,200})\.(?:transcript\.txt|transcript\.json|summary\.md)$/;

export function localRecordingSpace(workspaceId: string): string {
  if (!LOCAL_WORKSPACE_ID_PATTERN.test(workspaceId)) {
    throw new Error("Invalid workspace identifier for local recording storage.");
  }
  return `${LOCAL_RECORDING_SPACE_PREFIX}${workspaceId}`;
}

export function parseLocalRecordingSpace(space: string): string | null {
  if (!space.startsWith(LOCAL_RECORDING_SPACE_PREFIX)) return null;
  const workspaceId = space.slice(LOCAL_RECORDING_SPACE_PREFIX.length);
  return LOCAL_WORKSPACE_ID_PATTERN.test(workspaceId) ? workspaceId : null;
}

export interface RecordingDriveTarget {
  localRoot: string;
  space: string;
  /** True when stored only in Electron Main's local non-synced folder (never synced to personal Drive). */
  localOnly?: boolean;
}

/** The meeting a recording is of: its file is named by the platform and when the recording started and ended. */
export interface RecordingMeeting {
  platform: string;
  startedAtMs: number;
  endedAtMs: number;
}

export interface AudioCaptureDriveStore {
  target(options?: {
    localStorageWorkspaceId?: string | undefined;
    signal?: AbortSignal | undefined;
  }): Promise<RecordingDriveTarget>;
  save(
    sourcePath: string,
    target: RecordingDriveTarget,
    archiveAtMs: number,
    meeting?: RecordingMeeting
  ): Promise<Pick<AudioCaptureRecording, "file" | "driveFile">>;
  open(driveFile: AudioCaptureDriveFile): Promise<AudioCaptureOpenSavedResult>;
}

/** The listing pages read to find a free meeting name; the files of one name are a recording and its outputs. */
const NAME_PAGES = 10;

/** Main-owned files never pass through a renderer blob or its 10 MB upload cap. */
export class DriveRecordingStore implements AudioCaptureDriveStore {
  constructor(
    private readonly drive: Pick<
      SynchronicityProvider,
      "state" | "whenStarted" | "importFile" | "write" | "list"
    >,
    private readonly openPath: (path: string) => Promise<string>,
    private readonly localRecordingsRoot?: string
  ) {}

  async target(options?: {
    localStorageWorkspaceId?: string | undefined;
    signal?: AbortSignal | undefined;
  }): Promise<RecordingDriveTarget> {
    if (options?.localStorageWorkspaceId) {
      if (!this.localRecordingsRoot) {
        throw new Error("Local recording storage is unavailable.");
      }
      const space = localRecordingSpace(options.localStorageWorkspaceId);
      return {
        space,
        localRoot: join(
          this.localRecordingsRoot,
          "workspaces",
          options.localStorageWorkspaceId
        ),
        localOnly: true,
      };
    }
    return resolveLocalDriveTarget(
      this.drive,
      options?.signal ? { signal: options.signal } : undefined
    );
  }

  async save(
    sourcePath: string,
    target: RecordingDriveTarget,
    archiveAtMs: number,
    meeting?: RecordingMeeting
  ) {
    if (target.localOnly) {
      return this.#saveLocal(sourcePath, target, archiveAtMs, meeting);
    }
    const { size } = await stat(sourcePath);
    const current = await this.target();
    if (current.space !== target.space || current.localRoot !== target.localRoot) {
      throw new Error("The Drive recording folder changed during recording.");
    }
    const folder = `recording/${recordingDate(archiveAtMs)}`;
    const name = meeting
      ? await this.#unusedName(
          target.space,
          folder,
          meetingStem(meeting),
          extname(sourcePath)
        )
      : basename(sourcePath);
    const driveFile = audioCaptureDriveFileSchema.parse({
      space: target.space,
      path: `${folder}/${name}`,
    });
    // Submit -> Ack. No application-level retry after an
    // uncertain Put; the caller retains the complete WAV on every failure.
    const result = await this.drive.importFile({ ...driveFile, sourcePath });
    if (result.status !== "done")
      throw new Error("Drive did not accept the recording.");
    const mediaType = name.endsWith(".m4a") ? "audio/mp4" : "audio/wav";
    return { driveFile, file: { mediaType, name, size } } as const;
  }

  async #saveLocal(
    sourcePath: string,
    target: RecordingDriveTarget,
    archiveAtMs: number,
    meeting?: RecordingMeeting
  ) {
    const workspaceId = parseLocalRecordingSpace(target.space);
    if (!workspaceId || !this.localRecordingsRoot) {
      throw new Error("Local recording storage is unavailable.");
    }
    const expectedRoot = join(this.localRecordingsRoot, "workspaces", workspaceId);
    if (target.localRoot !== expectedRoot) {
      throw new Error("The local recording folder changed during recording.");
    }
    const { size } = await stat(sourcePath);
    const folder = `recording/${recordingDate(archiveAtMs)}`;
    const folderPath = join(expectedRoot, folder);
    await mkdir(folderPath, { recursive: true });
    const resolvedRoot = await realpath(expectedRoot);
    const resolvedFolder = await realpath(folderPath);
    const folderWithinRoot = relative(resolvedRoot, resolvedFolder).replaceAll(
      "\\",
      "/"
    );
    if (
      !folderWithinRoot ||
      folderWithinRoot !== folder ||
      isAbsolute(folderWithinRoot)
    ) {
      throw new Error("Local recording path escaped its recordings folder.");
    }
    const name = meeting
      ? await this.#unusedLocalName(
          resolvedFolder,
          meetingStem(meeting),
          extname(sourcePath)
        )
      : basename(sourcePath);
    const driveFile = audioCaptureDriveFileSchema.parse({
      space: target.space,
      path: `${folder}/${name}`,
    });
    await copyFile(sourcePath, join(resolvedFolder, name), constants.COPYFILE_EXCL);
    const mediaType = name.endsWith(".m4a") ? "audio/mp4" : "audio/wav";
    return { driveFile, file: { mediaType, name, size } } as const;
  }

  async #unusedLocalName(folderPath: string, stem: string, extension: string) {
    const taken = await readdir(folderPath).catch(() => [] as string[]);
    for (let copy = 1; ; copy++) {
      const name = copy === 1 ? stem : `${stem} (${copy})`;
      if (!taken.some((entry) => entry.startsWith(`${name}.`))) {
        return `${name}${extension}`;
      }
    }
  }

  /**
   * `stem`, else `stem (2)`, `stem (3)`...: the first name that no file in the folder has, counting the outputs
   * named after a recording (`stem.summary.md`). Drive replaces the file at a path it is given.
   */
  async #unusedName(space: string, folder: string, stem: string, extension: string) {
    const taken: string[] = [];
    let cursor = "";
    for (let page = 1; ; page++) {
      const listed = await this.drive.list({
        space,
        prefix: `${folder}/${stem}`,
        ...(cursor ? { cursor } : {}),
      });
      for (const entry of listed.entries)
        if (entry.kind === "file") taken.push(entry.path);
      if (!listed.nextCursor) break;
      if (page === NAME_PAGES)
        throw new Error("The recording folder lists too many files of this name.");
      cursor = listed.nextCursor;
    }
    for (let copy = 1; ; copy++) {
      const name = copy === 1 ? stem : `${stem} (${copy})`;
      if (!taken.some((path) => path.startsWith(`${folder}/${name}.`)))
        return `${name}${extension}`;
    }
  }

  /**
   * Writes a meeting output (`.transcript.txt`, `.transcript.json`, `.summary.md`):
   * into Electron Main's local per-workspace folder for `local:` spaces without touching
   * personal Synchronicity Drive, or into Synchronicity Drive for Drive spaces.
   */
  async writeOutput(input: {
    space: string;
    path: string;
    content: string;
  }): Promise<SynchronicityMutationResult> {
    if (!input.space.startsWith(LOCAL_RECORDING_SPACE_PREFIX)) {
      return this.drive.write(input);
    }
    const workspaceId = parseLocalRecordingSpace(input.space);
    if (!workspaceId || !this.localRecordingsRoot) {
      throw new Error("Local recording storage is unavailable.");
    }
    if (!LOCAL_OUTPUT_PATH_PATTERN.test(input.path)) {
      throw new Error("Invalid local meeting output path.");
    }
    const localRoot = join(this.localRecordingsRoot, "workspaces", workspaceId);
    const destination = join(localRoot, input.path);
    const parentDir = dirname(destination);
    await mkdir(parentDir, { recursive: true });
    const resolvedRoot = await realpath(localRoot);
    const resolvedParent = await realpath(parentDir);
    const parentWithinRoot = relative(resolvedRoot, resolvedParent).replaceAll(
      "\\",
      "/"
    );
    const expectedParent = dirname(input.path);
    if (
      !parentWithinRoot ||
      parentWithinRoot !== expectedParent ||
      isAbsolute(parentWithinRoot)
    ) {
      throw new Error("Local meeting output path escaped its recordings folder.");
    }
    const finalPath = join(resolvedParent, basename(destination));
    const existing = await lstat(finalPath).catch(() => null);
    if (existing?.isSymbolicLink()) {
      throw new Error("Refusing to write a meeting output through a symbolic link.");
    }
    const bytes = Buffer.from(input.content, "base64");
    const tmpPath = join(
      resolvedParent,
      `.${basename(destination)}.${process.pid}.${randomUUID()}.tmp`
    );
    try {
      await writeFile(tmpPath, bytes, { mode: 0o600 });
      await rename(tmpPath, finalPath);
    } catch (error) {
      await rm(tmpPath, { force: true }).catch(() => undefined);
      throw error;
    }
    return { status: "done" };
  }

  async writeTranscript(
    recording: AudioCaptureRecording,
    target: RecordingDriveTarget,
    extension: "txt" | "json",
    content: string
  ): Promise<void> {
    const path = recording.driveFile.path.replace(
      /\.(?:m4a|wav)$/,
      `.transcript.${extension}`
    );
    if (target.localOnly) {
      const result = await this.writeOutput({
        space: target.space,
        path,
        content: Buffer.from(content).toString("base64"),
      });
      if (result.status !== "done")
        throw new Error("Could not save the transcript locally.");
      return;
    }
    const current = await this.target();
    if (current.space !== target.space || current.localRoot !== target.localRoot) {
      throw new Error("The Drive recording folder changed during transcription.");
    }
    const result = await this.drive.write({
      space: target.space,
      path,
      content: Buffer.from(content).toString("base64"),
    });
    if (result.status !== "done")
      throw new Error("Drive did not accept the transcript.");
  }

  async open(input: AudioCaptureDriveFile): Promise<AudioCaptureOpenSavedResult> {
    const isLocalSpace =
      typeof input?.space === "string" &&
      parseLocalRecordingSpace(input.space) !== null;
    try {
      const driveFile = audioCaptureDriveFileSchema.parse(input);
      const localWorkspaceId = parseLocalRecordingSpace(driveFile.space);
      let target: RecordingDriveTarget;
      if (localWorkspaceId !== null) {
        if (!this.localRecordingsRoot) {
          return {
            status: "unavailable",
            reason: "The recording is no longer available on this device.",
          };
        }
        target = {
          space: driveFile.space,
          localRoot: join(this.localRecordingsRoot, "workspaces", localWorkspaceId),
          localOnly: true,
        };
      } else {
        target = await this.target();
        if (driveFile.space !== target.space) {
          return {
            status: "unavailable",
            reason: "The recording's Drive is no longer available on this device.",
          };
        }
      }
      // The configured source is Main's authority. A renderer path, including
      // one that follows a user-created symlink, must remain inside this root.
      const root = await realpath(target.localRoot);
      const path = await realpath(join(root, driveFile.path));
      const withinRoot = relative(root, path);
      if (
        !withinRoot ||
        withinRoot.replaceAll("\\", "/") !== driveFile.path ||
        isAbsolute(withinRoot) ||
        !(await stat(path)).isFile()
      ) {
        return {
          status: "unavailable",
          reason: target.localOnly
            ? "The recording is no longer in its local recordings folder."
            : "The recording is no longer in its Drive folder.",
        };
      }
      const failure = await this.openPath(path);
      return failure
        ? {
            status: "unavailable",
            reason:
              "The system could not open this recording. Check the default app for audio files.",
          }
        : { status: "opened" };
    } catch {
      return {
        status: "unavailable",
        reason: isLocalSpace
          ? "The recording is not available on this device, or was moved or deleted."
          : "The recording is not available on this device yet, or was moved or deleted. Try again after Drive finishes syncing.",
      };
    }
  }
}

/** Archive by the local calendar day when capture starts, even across midnight. */
function recordingDate(startedAtMs: number) {
  const date = new Date(startedAtMs);
  return [
    date.getFullYear(),
    String(date.getMonth() + 1).padStart(2, "0"),
    String(date.getDate()).padStart(2, "0"),
  ].join("-");
}

/** `Zoom 2026-10-09 14.30-15.15`: the platform, then the local day and the times the recording started and ended. */
function meetingStem({ platform, startedAtMs, endedAtMs }: RecordingMeeting) {
  return `${platform} ${recordingDate(startedAtMs)} ${clockTime(startedAtMs)}-${clockTime(endedAtMs)}`;
}

/** `14.30`: Finder shows a colon in a file name as a slash. */
function clockTime(ms: number) {
  const date = new Date(ms);
  return [date.getHours(), date.getMinutes()]
    .map((part) => String(part).padStart(2, "0"))
    .join(".");
}
