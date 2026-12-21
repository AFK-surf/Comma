// @vitest-environment jsdom
import { runInNewContext } from "node:vm";
import { expect, it, vi } from "vitest";
import { buildSkydiveOverlayHtml, skydiveOverlayOptions } from "../skydive-overlay-win";

vi.mock("electron", () => ({}));

it("identifies the QCC window to the Windows capture host", () => {
  const options = skydiveOverlayOptions({ x: 0, y: 0, width: 480, height: 540 });
  expect(options.title).toBe("Quick Control Computer");
});

it("leaves bare Escape to the host and ignores modified confirmation keys", () => {
  const doc = new DOMParser().parseFromString(buildSkydiveOverlayHtml(), "text/html");
  doc.hasFocus = () => true;
  const panel = Object.assign(new EventTarget(), {
    location: { href: "" },
    __skydiveUpdate: (_state: unknown) => {},
  });
  runInNewContext(doc.scripts[0]!.textContent!, {
    window: panel,
    document: doc,
    URLSearchParams,
  });
  const { __skydiveUpdate: update } = panel;
  const state = { epoch: 1, strings: {}, controls: {}, steps: [] };
  update(state);
  panel.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape" }));
  expect(panel.location.href).toBe("");
  update({ ...state, confirm: { id: "review" } });
  for (const key of ["Tab", "Enter", "Escape"]) {
    for (const mod of ["shiftKey", "ctrlKey", "altKey", "metaKey"]) {
      panel.dispatchEvent(new KeyboardEvent("keydown", { key, [mod]: true }));
      expect(panel.location.href).toBe("");
    }
    panel.dispatchEvent(new KeyboardEvent("keydown", { key }));
    const result = new URL(panel.location.href).searchParams;
    expect(result.get("id")).toBe("review");
    expect(result.get("continue")).toBe(key === "Escape" ? "0" : "1");
    panel.location.href = "";
  }
});

it("restores each draft once without overwriting new typing across epochs", () => {
  const doc = new DOMParser().parseFromString(buildSkydiveOverlayHtml(), "text/html");
  const panel = Object.assign(new EventTarget(), {
    location: { href: "" },
    __skydiveUpdate: (_state: unknown) => {},
  });
  runInNewContext(doc.scripts[0]!.textContent!, {
    window: panel,
    document: doc,
    URLSearchParams,
    TextEncoder,
  });
  const { __skydiveUpdate: update } = panel;
  const base = { epoch: 1, strings: {}, controls: {}, steps: [] };
  const field = doc.querySelector<HTMLInputElement>("#composer")!;
  update({ ...base, draft: "retry", draftNonce: 1 });
  expect(field.value).toBe("retry");
  expect(doc.getElementById("well")?.hidden).toBe(false);
  field.value = "typing";
  update({ ...base, draft: "other", draftNonce: 2 });
  expect(field.value).toBe("typing");
  field.value = "";
  update({ ...base, draft: "other", draftNonce: 2 });
  expect(field.value).toBe("");
  field.dispatchEvent(new Event("input"));
  expect(field.value).toBe("other");
  field.value = "typing";
  update({ ...base, epoch: 2 });
  expect(field.value).toBe("");
});

it.each(["", "C", "ime"])("queues failures while editing %s", (busy) => {
  const doc = new DOMParser().parseFromString(buildSkydiveOverlayHtml(), "text/html");
  const panel = Object.assign(new EventTarget(), {
    location: { href: "" },
    __skydiveUpdate: (_state: unknown) => {},
  });
  runInNewContext(doc.scripts[0]!.textContent!, {
    window: panel,
    document: doc,
    URLSearchParams,
    TextEncoder,
  });
  const { __skydiveUpdate: update } = panel;
  const base = { epoch: 1, strings: {}, controls: {}, steps: [], draftSession: 1 };
  const field = doc.querySelector<HTMLInputElement>("#composer")!;
  update(base);
  if (busy === "ime") field.dispatchEvent(new Event("compositionstart"));
  else field.value = busy;
  const batch = { ...base, draft: "B", drafts: ["A", "B"], draftNonce: 2 };
  update(batch);
  if (busy) {
    expect(field.value).toBe(busy === "ime" ? "" : "C");
    field.value = "";
    field.dispatchEvent(new Event(busy === "ime" ? "compositionend" : "input"));
  }
  expect(field.value).toBe("A");
  update(batch);
  field.value = "";
  field.dispatchEvent(new Event("input"));
  expect(field.value).toBe("B");
  expect(panel.location.href).toBe("");
  update({ ...base, draft: "queued", draftNonce: 3 });
  update({ ...base, draftSession: 2 });
  field.dispatchEvent(new Event("input"));
  expect(field.value).toBe("");
  update(batch);
  update(null);
  field.dispatchEvent(new Event("input"));
  expect(field.value).toBe("");
});
