// Shared owner of ProactiveFileCardHost: lazy spawn, O(1) single-slot (owner, cardId, hostGen) routing, zero idle cost.
import { ActiveProposalArbiter } from "./arbiter-and-governance";
import type {
  FileCardAnchoredPlacement,
  FileCardHostBridge,
  FileCardHostEvent,
  FileCardRect,
  FileCardShowInput,
  ProactiveProposalsShow,
  ProposalActionEvent,
  ProposalClosedEvent,
  ProposalPreviewWire,
  ProposalsHeldEvent,
} from "./file-card-host-bridge";

export type FileCardOwner = "proactivity" | "explicit";
export type FileCardHostLike = Omit<
  FileCardHostBridge,
  | "running"
  | "ocrImage"
  | "dropPendingOcr"
  | "updateThumbnail"
  | "prewarm"
  | "showProposalPreview"
  | "updateProposalPreview"
  | "collapseProposalPreview"
  | "proposalCopied"
> &
  Partial<FileCardHostBridge>;
export interface ProposalOverlayListener {
  action(event: ProposalActionEvent): void;
  closed?(event: ProposalClosedEvent): void;
  held?(event: ProposalsHeldEvent): void;
  lost(): void;
}
export type FileCardSlotEvent = Exclude<
  FileCardHostEvent,
  { type: "proposalAction" | "proposalClosed" | "proposalsHeld" | "ocrResult" }
>;
export type FileCardOcrEvent = Extract<
  FileCardHostEvent,
  { type: "ocrResult" | "exited" }
>;
type SlotCb = (event: FileCardSlotEvent) => void;
type CardPayload = FileCardShowInput;
interface ActiveSlot {
  owner: FileCardOwner;
  cardId: string;
  wireCardId: string;
  hostGen: number;
  dragging: boolean;
  onEvent?: SlotCb | undefined;
}

const emitClosed = (cb: SlotCb | undefined, cardId: string, reason: string) =>
  cb?.({ type: "closed", cardId, reason });

export class FileCardPresenter {
  readonly #createHost: (onEvent: (e: FileCardHostEvent) => void) => FileCardHostLike;
  readonly #arbiter: ActiveProposalArbiter;
  #host: FileCardHostLike | undefined;
  #hostGen = 0;
  #explicitSeq = 0;
  #proactivityHeld = false;
  #disposed = false;
  #slot: ActiveSlot | undefined;
  #proposalsUp = false;
  #proposals: ProposalOverlayListener | undefined;
  #ocr: ((e: FileCardOcrEvent) => void) | undefined;

  constructor(deps: {
    createCardHost: (onEvent: (e: FileCardHostEvent) => void) => FileCardHostLike;
    arbiter?: ActiveProposalArbiter;
  }) {
    this.#createHost = deps.createCardHost;
    this.#arbiter = deps.arbiter ?? new ActiveProposalArbiter();
    this.#arbiter.onHideExplicitFileCard(() =>
      this.hideExplicit(undefined, { immediate: true, reason: "explicit_surface" })
    );
  }

  get arbiter() {
    return this.#arbiter;
  }
  get activeOwner() {
    return this.#slot?.owner;
  }
  get activeCardId() {
    return this.#slot?.cardId;
  }
  get hostRunning() {
    return this.#host !== undefined;
  }
  setProposalListener(l: ProposalOverlayListener | undefined) {
    this.#proposals = l;
  }
  setOcrListener(l: ((e: FileCardOcrEvent) => void) | undefined) {
    this.#ocr = l;
  }
  prewarm() {
    if (this.#disposed) return;
    this.#proactivityHeld = true;
    this.#ensureHost().prewarm?.();
  }

  #setSlot(owner: FileCardOwner, cardId: string, wireCardId: string, onEvent?: SlotCb) {
    const host = this.#ensureHost();
    this.#slot = {
      owner,
      cardId,
      wireCardId,
      hostGen: this.#hostGen,
      dragging: false,
      onEvent,
    };
    return host;
  }

  showProactive(card: CardPayload, opts?: { deadlineMonoMs?: number }, cb?: SlotCb) {
    if (
      this.#disposed ||
      this.#slot?.owner === "explicit" ||
      this.#arbiter.explicitFileCardVisible
    )
      return false;
    this.#proactivityHeld = true;
    this.#setSlot("proactivity", card.cardId, card.cardId, cb).show(card, opts);
    return true;
  }

  showExplicit(card: CardPayload, cb?: SlotCb) {
    if (this.#disposed || (this.#slot?.owner === "explicit" && this.#slot.dragging))
      return false;
    if (this.#arbiter.requestExplicitFileCard() === "suppressed") return false;
    if (this.#proposalsUp) this.hideProposals({ immediate: true });
    const prev = this.#slot;
    this.#slot = undefined;
    const wireId = `exp:${++this.#explicitSeq}`;
    this.#setSlot("explicit", card.cardId, wireId, cb).show({
      ...card,
      cardId: wireId,
    });
    if (prev)
      emitClosed(
        prev.onEvent,
        prev.cardId,
        prev.owner === "explicit" ? "replaced" : "explicit_surface"
      );
    return true;
  }

  hide(
    owner: FileCardOwner,
    id: string,
    opts?: { immediate?: boolean; keepSlot?: boolean }
  ) {
    if (owner === "explicit" && !opts?.keepSlot)
      return this.#closeExplicit(id, opts?.immediate ?? false, undefined);
    if (!this.#owns(owner, id)) return false;
    const wireId = this.#slot!.wireCardId;
    if (!opts?.keepSlot) this.#clearSlot();
    this.#host?.hide(wireId, { immediate: opts?.immediate ?? false });
    return true;
  }

  hideExplicit(id?: string, opts?: { immediate?: boolean; reason?: string }) {
    return this.#closeExplicit(id, opts?.immediate ?? true, opts?.reason);
  }

  #closeExplicit(id: string | undefined, immediate: boolean, reason?: string) {
    const slot = this.#slot;
    if (!slot || slot.owner !== "explicit" || (id !== undefined && slot.cardId !== id))
      return false;
    this.#clearSlot();
    this.#host?.hide(slot.wireCardId, { immediate });
    this.#maybeQuitIdleHost();
    emitClosed(slot.onEvent, slot.cardId, reason ?? "cancelled");
    return true;
  }

  reposition(
    owner: FileCardOwner,
    id: string,
    r: FileCardRect,
    p?: FileCardAnchoredPlacement
  ) {
    if (this.#owns(owner, id)) this.#host?.reposition(this.#slot!.wireCardId, r, p);
  }
  updateMode(owner: FileCardOwner, id: string, l: string, n: string) {
    if (this.#owns(owner, id)) this.#host?.updateMode(this.#slot!.wireCardId, l, n);
  }
  updateThumbnail(owner: FileCardOwner, id: string, png: string) {
    if (this.#owns(owner, id))
      this.#host?.updateThumbnail?.(this.#slot!.wireCardId, png);
  }
  showProposals(proposals: Omit<ProactiveProposalsShow, "type">) {
    if (this.#disposed) return;
    this.#proactivityHeld = true;
    this.#proposalsUp = true;
    this.#ensureHost().showProposals(proposals);
  }
  repositionProposals(rect: FileCardRect, win: number) {
    this.#host?.repositionProposals(rect, win);
  }
  hideProposals(opts?: { immediate?: boolean }) {
    this.#proposalsUp = false;
    this.#host?.hideProposals(opts);
  }
  showProposalPreview(preview: ProposalPreviewWire) {
    this.#host?.showProposalPreview?.(preview);
  }
  updateProposalPreview(preview: ProposalPreviewWire) {
    this.#host?.updateProposalPreview?.(preview);
  }
  collapseProposalPreview() {
    this.#host?.collapseProposalPreview?.();
  }
  proposalCopied(itemId: string) {
    this.#host?.proposalCopied?.(itemId);
  }
  ocrImage(requestId: string, path: string) {
    if (this.#disposed) return false;
    this.#proactivityHeld = true;
    const host = this.#ensureHost();
    if (!host.ocrImage) return false;
    host.ocrImage(requestId, path);
    return true;
  }

  releaseProactivity() {
    this.#proactivityHeld = false;
    if (this.#slot?.owner === "proactivity")
      this.hide("proactivity", this.#slot.cardId, { immediate: true });
    if (this.#proposalsUp) this.hideProposals({ immediate: true });
    if (this.#slot?.owner === "explicit") return void this.#host?.dropPendingOcr?.();
    this.#maybeQuitIdleHost();
  }

  quit() {
    this.#disposed = true;
    this.#proactivityHeld = false;
    const slot = this.#clearSlot();
    this.#proposalsUp = false;
    this.#quitHost();
    if (slot?.owner === "explicit") emitClosed(slot.onEvent, slot.cardId, "quit");
  }

  #owns(owner: FileCardOwner, id: string) {
    return this.#slot?.owner === owner && this.#slot.cardId === id;
  }
  #clearSlot() {
    const slot = this.#slot;
    this.#slot = undefined;
    if (slot?.owner === "explicit") this.#arbiter.explicitFileCardHidden();
    return slot;
  }
  #maybeQuitIdleHost() {
    if (!this.#proactivityHeld && !this.#slot && !this.#proposalsUp) this.#quitHost();
  }
  #quitHost() {
    const host = this.#host;
    if (!host) return;
    this.#host = undefined;
    this.#hostGen++;
    host.quit();
  }
  #ensureHost() {
    if (this.#host) return this.#host;
    const gen = ++this.#hostGen;
    return (this.#host = this.#createHost((e) => this.#onHostEvent(gen, e)));
  }

  #onHostEvent(gen: number, event: FileCardHostEvent) {
    if (gen !== this.#hostGen) return;
    if (event.type === "proposalAction") return void this.#proposals?.action(event);
    if (event.type === "proposalClosed") return void this.#proposals?.closed?.(event);
    if (event.type === "proposalsHeld") return void this.#proposals?.held?.(event);
    if (event.type === "ocrResult") return void this.#ocr?.(event);
    if (event.type === "exited") {
      this.#host = undefined;
      this.#hostGen++;
      this.#ocr?.({ type: "exited" });
      if (this.#proposalsUp) {
        this.#proposalsUp = false;
        this.#proposals?.lost();
      }
      this.#clearSlot()?.onEvent?.({ type: "exited" });
      return;
    }
    const slot = this.#slot;
    if (!slot || slot.hostGen !== gen || slot.wireCardId !== event.cardId) return;
    const out =
      event.cardId === slot.cardId ? event : { ...event, cardId: slot.cardId };
    if (event.type === "skipped" || event.type === "closed") {
      this.#clearSlot();
      if (slot.owner === "explicit") this.#maybeQuitIdleHost();
      slot.onEvent?.(out);
      return;
    }
    if (event.type === "action" && slot.owner === "explicit") {
      if (event.action === "drag_started") slot.dragging = true;
      else if (event.action === "drag_cancelled" || event.action === "drag_completed")
        slot.dragging = false;
    }
    slot.onEvent?.(out);
  }
}
