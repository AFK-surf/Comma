import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import type { CSSProperties } from "react";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { afterEach, describe, expect, it } from "vitest";

afterEach(cleanup);

function homeInsets(deskWidth: number, homeSpaces: boolean) {
  const view = render(
    <HomeSpacesScope enabled={homeSpaces}>
      <div className="comma-fp-desk" style={{ width: deskWidth, height: 600 }}>
        {/* HomeRailFolds writes this once the Tasks rail has folded shut. */}
        <div
          className="comma-home-layout"
          data-testid="home-layout"
          style={{ "--comma-home-tasks-fold": 1 } as CSSProperties}
        />
      </div>
    </HomeSpacesScope>
  );
  const style = getComputedStyle(view.getByTestId("home-layout"));
  return { left: style.paddingLeft, right: style.paddingRight };
}

describe("Home desk inline insets", () => {
  it.each([false, true])(
    "drops both side insets on a narrow Home, Home Spaces %s",
    (homeSpaces) => {
      expect(homeInsets(472, homeSpaces)).toEqual({ left: "0px", right: "0px" });
    }
  );
});
