import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import type { CSSProperties } from "react";
import { afterEach, describe, expect, it } from "vitest";

afterEach(cleanup);

function homeInsets(deskWidth: number) {
  const view = render(
    <div className="comma-fp-desk" style={{ width: deskWidth, height: 600 }}>
      {/* HomeRailFolds writes this once the Tasks rail has folded shut. */}
      <div
        className="comma-home-layout"
        data-testid="home-layout"
        style={{ "--comma-home-tasks-fold": 1 } as CSSProperties}
      />
    </div>
  );
  const style = getComputedStyle(view.getByTestId("home-layout"));
  return { left: style.paddingLeft, right: style.paddingRight };
}

describe("Home desk inline insets", () => {
  it("drops both side insets on a narrow Home", () => {
    expect(homeInsets(472)).toEqual({ left: "0px", right: "0px" });
  });
});
