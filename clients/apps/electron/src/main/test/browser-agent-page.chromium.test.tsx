import { afterEach, describe, expect, it, vi } from "vitest";
import pageScript from "../modules/browser-sidebar/agent/page.js?raw";

// The page helpers read rendered text, so they run in a real browser engine.
interface PageHelpers {
  domIdleMs(): number;
  resolveClick(
    target: Record<string, unknown>,
    opts: { next: number; reset: boolean },
    arm: boolean
  ): Promise<{
    error?: string;
    idleMs?: number;
    next: number;
    readyState?: string;
    ref?: string;
    x?: number;
    y?: number;
  }>;
  snapshot(options: { scope: string; includeLocators?: boolean }): { text: string };
}

// The global the page script keeps its helpers and ref table in.
const HELPERS = "__commaAgent";
const pageGlobal = globalThis as unknown as Record<string, unknown>;

function helpers() {
  // oxlint-disable-next-line no-new-func -- The helpers are a page script, evaluated as the driver does.
  new Function(pageScript)();
  return pageGlobal[HELPERS] as PageHelpers;
}

afterEach(() => {
  document.body.replaceChildren();
  delete pageGlobal[HELPERS];
});

describe("in-app browser page helpers", () => {
  it("keeps a flex row's separate texts apart in a link's name", () => {
    // A search result card: plays, comments and duration in one row.
    document.body.innerHTML = `<a href="/video/1"><div style="display: flex">
      <span>2062</span><span>0</span><span>04:39</span></div><h3>Portugal D7</h3></a>`;

    expect(helpers().snapshot({ scope: "full" }).text).toContain(
      'link "2062 0 04:39 Portugal D7"'
    );
  });

  it("keeps a number drawn as one inline-block box per digit whole", () => {
    document.body.innerHTML = `<p>Price <span><span style="display: inline-block">2</span><span style="display: inline-block">0</span><span style="display: inline-block">6</span></span> yuan</p>`;

    expect(helpers().snapshot({ scope: "full" }).text).toContain(
      'paragraph "Price 206 yuan"'
    );
  });

  it("joins inline runs of one word", () => {
    document.body.innerHTML = `<button>Sa<b>ve</b></button>`;

    expect(helpers().snapshot({ scope: "full" }).text).toContain('button "Save"');
  });

  it("clicks a visible target without scrolling and still scrolls off-screen targets into view", async () => {
    document.body.innerHTML = `<button id="top-btn" style="position:fixed;left:20px;top:20px;width:80px;height:32px">Top</button>
      <div style="height:2400px"></div>
      <button id="far-btn" style="width:80px;height:32px">Far</button>`;
    const topBtn = document.getElementById("top-btn")!;
    const scrollSpy = vi.spyOn(topBtn, "scrollIntoView");
    const h = helpers();

    const visiblePoint = await h.resolveClick(
      { selector: "#top-btn" },
      { next: 1, reset: true },
      true
    );
    expect(visiblePoint).toMatchObject({
      x: expect.any(Number),
      y: expect.any(Number),
    });
    expect(scrollSpy).not.toHaveBeenCalled();

    const farPoint = await h.resolveClick(
      { selector: "#far-btn" },
      { next: visiblePoint.next, reset: false },
      true
    );
    expect(farPoint).toMatchObject({ x: expect.any(Number), y: expect.any(Number) });
    expect(farPoint.y!).toBeGreaterThanOrEqual(0);
    expect(farPoint.y!).toBeLessThanOrEqual(window.innerHeight);
    window.scrollTo(0, 0);
  });

  it("supports @ref, href locator, optional compact loc hints, and synchronous missing-target probe with domIdleMs", async () => {
    document.body.innerHTML = `<a id="pricing-link" href="/pricing">Pricing</a>`;
    const h = helpers();
    const snap = h.snapshot({ scope: "full", includeLocators: true });
    expect(snap.text).toContain('link "Pricing" [e1]');
    expect(snap.text).toContain("loc=css:#pricing-link");

    const byAt = await h.resolveClick({ ref: "@1" }, { next: 2, reset: false }, false);
    expect(byAt.ref).toBe("e1");

    const byHref = await h.resolveClick(
      { href: "/pricing" },
      { next: byAt.next, reset: false },
      false
    );
    expect(byHref.ref).toBe("e1");

    // Missing element returns synchronously with idleMs and readyState for Main-side retry.
    const missing = await h.resolveClick(
      { selector: "#never-exists" },
      { next: byHref.next, reset: false },
      false
    );
    expect(missing.error).toBe("target_not_found");
    expect(typeof missing.idleMs).toBe("number");
    expect(typeof h.domIdleMs()).toBe("number");
    expect(missing.readyState).toBe("complete");
  });
});
