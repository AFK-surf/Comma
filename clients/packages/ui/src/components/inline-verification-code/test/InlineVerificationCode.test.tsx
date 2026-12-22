import { advance, flush } from "@comma/test-utils/fake-clock";
import { fireEvent, render, screen } from "@comma/test-utils/render";
import { expect, it, vi } from "vitest";
import {
  InlineVerificationCode,
  type InlineVerificationCodeProps,
} from "../InlineVerificationCode";

function show(props: Partial<InlineVerificationCodeProps> = {}) {
  const onCopy = vi.fn(async (_code: string) => undefined);
  const onCopied = vi.fn();
  const onCopyFailed = vi.fn();
  const view = render(
    <p>
      Your code is{" "}
      <InlineVerificationCode
        code="482910"
        onCopied={onCopied}
        onCopy={onCopy}
        onCopyFailed={onCopyFailed}
        {...props}
      />
      .
    </p>
  );
  return { ...view, onCopied, onCopy, onCopyFailed };
}

const code = () => screen.getByRole("button");
const said = () => document.querySelector("[aria-live]")?.textContent;

it("copies the whole code on a press and says so for a moment", async () => {
  const { onCopied, onCopy } = show();
  expect(code()).toHaveAccessibleName("Copy verification code 4 8 2 9 1 0");
  expect(code()).toHaveTextContent("482910");
  fireEvent.click(code());
  await flush();
  expect(onCopy).toHaveBeenCalledExactlyOnceWith("482910");
  expect(onCopied).toHaveBeenCalledOnce();
  expect(said()).toBe("Copied");
  await advance(1199);
  expect(said()).toBe("Copied");
  await advance(1);
  expect(said()).toBe("");
});

it("copies with Enter and Space, once while the key is held", async () => {
  const { onCopy } = show();
  fireEvent.keyDown(code(), { key: "Enter" });
  fireEvent.keyDown(code(), { key: "Enter", repeat: true });
  fireEvent.keyDown(code(), { key: " " });
  fireEvent.keyDown(code(), { key: "a" });
  await flush();
  expect(onCopy).toHaveBeenCalledTimes(2);
});

it("does not copy when the press dragged across the text", async () => {
  const { onCopy } = show();
  fireEvent.pointerDown(code(), { clientX: 10, clientY: 10 });
  fireEvent.click(code(), { clientX: 15, clientY: 10 });
  await flush();
  expect(onCopy).not.toHaveBeenCalled();
  fireEvent.pointerDown(code(), { clientX: 10, clientY: 10 });
  fireEvent.click(code(), { clientX: 14, clientY: 10 });
  await flush();
  expect(onCopy).toHaveBeenCalledOnce();
});

it("selects the digits when the copy fails, and never says it was copied", async () => {
  const { onCopied, onCopyFailed } = show({
    onCopy: () => Promise.reject(new Error("denied")),
  });
  fireEvent.click(code());
  await flush();
  expect(window.getSelection()?.toString()).toBe("482910");
  expect(onCopyFailed).toHaveBeenCalledOnce();
  expect(onCopied).not.toHaveBeenCalled();
  expect(said()).toBe("");
});

it("still copies a code that a newer one replaced", async () => {
  const { onCopy } = show({ superseded: true });
  expect(code()).toHaveAccessibleName("Copy earlier verification code 4 8 2 9 1 0");
  fireEvent.click(code());
  await flush();
  expect(onCopy).toHaveBeenCalledExactlyOnceWith("482910");
});
