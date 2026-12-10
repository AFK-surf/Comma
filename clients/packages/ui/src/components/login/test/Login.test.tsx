import userEvent from "@testing-library/user-event";
import { act, fireEvent, render, screen } from "@comma/test-utils/render";
import { describe, expect, it, vi } from "vitest";
import { Login } from "../Login";

describe("Login", () => {
  it("renders the default email state with a disabled email action", () => {
    render(
      <Login
        mode="email"
        onContinueWithGoogle={() => undefined}
        onContinueWithApple={() => undefined}
      />
    );

    expect(
      screen.getByRole("heading", { name: "Welcome to Comma" })
    ).toBeInTheDocument();
    expect(screen.getByRole("textbox", { name: "Email" })).toHaveAttribute(
      "placeholder",
      "Your email address"
    );
    expect(screen.getByRole("button", { name: "Sign in with Google" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Sign in with Apple" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Continue with email" })).toBeDisabled();
  });

  it("enables email continuation and submits the trimmed value", async () => {
    const user = userEvent.setup();
    const onEmailChange = vi.fn();
    const onContinueWithEmail = vi.fn();

    render(
      <Login
        mode="email"
        onEmailChange={onEmailChange}
        onContinueWithEmail={onContinueWithEmail}
      />
    );

    await user.type(screen.getByRole("textbox", { name: "Email" }), "person@comma.ai");
    await user.click(screen.getByRole("button", { name: "Continue with email" }));

    expect(onEmailChange).toHaveBeenLastCalledWith("person@comma.ai");
    expect(onContinueWithEmail).toHaveBeenCalledWith("person@comma.ai");
  });

  it("rejects malformed emails with an inline validation message", async () => {
    const user = userEvent.setup();
    const onContinueWithEmail = vi.fn();
    render(<Login mode="email" onContinueWithEmail={onContinueWithEmail} />);

    const input = screen.getByRole("textbox", { name: "Email" });
    await user.type(input, "not-an-email");
    await user.click(screen.getByRole("button", { name: "Continue with email" }));

    expect(onContinueWithEmail).not.toHaveBeenCalled();
    expect(screen.getByText("Please enter a valid email address.")).toBeVisible();
    expect(input).toHaveAttribute("aria-invalid", "true");
    expect(input).toHaveFocus();

    await user.type(input, "x");

    expect(
      screen.queryByText("Please enter a valid email address.")
    ).not.toBeInTheDocument();

    await user.clear(input);
    await user.type(input, "person@comma.ai");
    await user.click(screen.getByRole("button", { name: "Continue with email" }));

    expect(onContinueWithEmail).toHaveBeenCalledWith("person@comma.ai");
  });

  it("shows a fixed email read-only with Continue enabled and no email input", async () => {
    const user = userEvent.setup();
    const onContinueWithEmail = vi.fn();

    render(
      <Login
        mode="email"
        fixedEmail="n***@example.com"
        onContinueWithEmail={onContinueWithEmail}
      />
    );

    expect(document.querySelector('input[type="email"]')).toBeNull();
    expect(screen.getByTestId("login-fixed-email")).toHaveTextContent(
      "n***@example.com"
    );
    const button = screen.getByRole("button", { name: "Continue with email" });
    expect(button).toBeEnabled();

    await user.click(button);
    expect(onContinueWithEmail).toHaveBeenCalledWith("n***@example.com");
  });

  it("renders the awaiting-code state as one accessible input and six cells", () => {
    const { container } = render(
      <Login
        mode="verification"
        email="person@comma.ai"
        resendSeconds={60}
        onResend={() => undefined}
      />
    );

    expect(
      screen.getByRole("heading", { name: "Check your email" })
    ).toBeInTheDocument();
    expect(screen.getByText("Enter the code sent to person@comma.ai")).toBeVisible();
    expect(screen.getByRole("textbox", { name: "Verification code" })).toHaveValue("");
    expect(container.querySelectorAll("[data-login-code-cell]")).toHaveLength(6);
    expect(screen.getByText("Resend in 60s")).toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: "Use a different email" })
    ).not.toBeInTheDocument();
  });

  it("normalizes entered codes and reports completion once six characters exist", async () => {
    const user = userEvent.setup();
    const onCodeChange = vi.fn();
    const onCodeComplete = vi.fn();
    const { container } = render(
      <Login
        mode="verification"
        email="person@comma.ai"
        onCodeChange={onCodeChange}
        onCodeComplete={onCodeComplete}
      />
    );

    const input = screen.getByRole<HTMLInputElement>("textbox", {
      name: "Verification code",
    });
    await user.type(input, "1e-d3f1");

    expect(input).toHaveValue("1ED3F1");
    expect(onCodeChange).toHaveBeenLastCalledWith("1ED3F1");
    expect(onCodeComplete).toHaveBeenCalledOnce();
    expect(onCodeComplete).toHaveBeenCalledWith("1ED3F1");
    expect(
      Array.from(
        container.querySelectorAll<HTMLElement>("[data-login-code-cell]"),
        (cell) => cell.textContent
      )
    ).toEqual(["1", "E", "D", "3", "F", "1"]);
  });

  it("moves the whole-cell selection with the arrow keys and replaces the selected character", () => {
    const { container } = render(
      <Login mode="verification" email="person@comma.ai" defaultCode="12345" />
    );
    const input = screen.getByRole<HTMLInputElement>("textbox", {
      name: "Verification code",
    });
    const cells = container.querySelectorAll<HTMLElement>("[data-login-code-cell]");

    act(() => {
      input.focus();
      input.setSelectionRange(1, 1);
      fireEvent.select(input);
    });
    expect([input.selectionStart, input.selectionEnd]).toEqual([1, 2]);
    expect(cells[1]).toHaveAttribute("data-active", "true");

    fireEvent.keyDown(input, { key: "ArrowRight" });
    expect([input.selectionStart, input.selectionEnd]).toEqual([2, 3]);
    expect(cells[1]).toHaveAttribute("data-active", "false");
    expect(cells[2]).toHaveAttribute("data-active", "true");

    fireEvent.keyDown(input, { key: "ArrowLeft" });
    expect([input.selectionStart, input.selectionEnd]).toEqual([1, 2]);
    expect(cells[1]).toHaveAttribute("data-active", "true");

    fireEvent.keyDown(input, { key: "End" });
    expect([input.selectionStart, input.selectionEnd]).toEqual([5, 5]);
    expect(cells[5]).toHaveAttribute("data-active", "true");
    expect(cells[5]!.querySelector("[data-login-code-caret]")).toBeInTheDocument();

    fireEvent.keyDown(input, { key: "Home" });
    expect([input.selectionStart, input.selectionEnd]).toEqual([0, 1]);

    // Typing over the selected cell replaces it and selects the next cell.
    // The browser leaves the caret after the typed character; the value is
    // written through the native setter so React sees the input event.
    const setValue = Object.getOwnPropertyDescriptor(
      HTMLInputElement.prototype,
      "value"
    )!.set!;
    act(() => {
      setValue.call(input, "92345");
      input.setSelectionRange(1, 1);
      fireEvent.input(input);
    });
    expect(input).toHaveValue("92345");
    expect([input.selectionStart, input.selectionEnd]).toEqual([1, 2]);
    expect(cells[0]).toHaveTextContent("9");
    expect(cells[1]).toHaveAttribute("data-active", "true");
  });

  it("ignores invalid printable input while a filled cell is selected", async () => {
    const user = userEvent.setup();
    render(<Login mode="verification" email="person@comma.ai" defaultCode="12345" />);
    const input = screen.getByRole<HTMLInputElement>("textbox", {
      name: "Verification code",
    });

    act(() => {
      input.focus();
      input.setSelectionRange(2, 2);
      fireEvent.select(input);
    });
    expect([input.selectionStart, input.selectionEnd]).toEqual([2, 3]);

    await user.keyboard("-");

    expect(input).toHaveValue("12345");
    expect([input.selectionStart, input.selectionEnd]).toEqual([2, 3]);

    await user.keyboard("9");

    expect(input).toHaveValue("12945");
    expect([input.selectionStart, input.selectionEnd]).toEqual([3, 4]);
  });

  it("normalizes a formatted pasted code before applying the six-character cap", async () => {
    const user = userEvent.setup();
    const onCodeChange = vi.fn();
    const onCodeComplete = vi.fn();

    const { container } = render(
      <Login
        mode="verification"
        email="person@comma.ai"
        onCodeChange={onCodeChange}
        onCodeComplete={onCodeComplete}
      />
    );

    const input = screen.getByRole<HTMLInputElement>("textbox", {
      name: "Verification code",
    });
    await user.click(input);
    await user.paste("123-456-789");

    expect(input).not.toHaveAttribute("maxlength");
    expect(input).toHaveValue("123456");
    expect(onCodeChange).toHaveBeenLastCalledWith("123456");
    expect(onCodeComplete).toHaveBeenCalledOnce();
    expect(onCodeComplete).toHaveBeenCalledWith("123456");
    for (const cell of container.querySelectorAll("[data-login-code-cell]")) {
      expect(cell).toHaveAttribute("data-pressed", "false");
    }
  });

  it("normalizes and completes an autofill-style replacement", () => {
    const onCodeChange = vi.fn();
    const onCodeComplete = vi.fn();
    render(
      <Login
        mode="verification"
        email="person@comma.ai"
        onCodeChange={onCodeChange}
        onCodeComplete={onCodeComplete}
      />
    );
    const input = screen.getByRole<HTMLInputElement>("textbox", {
      name: "Verification code",
    });
    // Browsers fill one-time codes by replacing the value in a single input event.
    const setValue = Object.getOwnPropertyDescriptor(
      HTMLInputElement.prototype,
      "value"
    )!.set!;
    setValue.call(input, "654 321");
    input.dispatchEvent(
      new InputEvent("input", {
        bubbles: true,
        data: "654 321",
        inputType: "insertReplacementText",
      })
    );

    expect(input).toHaveValue("654321");
    expect(onCodeChange).toHaveBeenLastCalledWith("654321");
    expect(onCodeComplete).toHaveBeenCalledWith("654321");
  });

  it("renders the invalid-code state and exposes recovery actions", async () => {
    const user = userEvent.setup();
    const onRetry = vi.fn();
    const onUseDifferentEmail = vi.fn();
    const { container, rerender } = render(
      <Login
        mode="verification"
        email="person@comma.ai"
        defaultCode="1ED3F1"
        onRetry={onRetry}
        onUseDifferentEmail={onUseDifferentEmail}
      />
    );
    const codeGroup = container.querySelector("[data-login-code-group]");

    expect(codeGroup).toHaveAttribute("data-invalid", "false");

    rerender(
      <Login
        mode="verification"
        email="person@comma.ai"
        defaultCode="1ED3F1"
        errorMessage="Please enter a valid verification code"
        onRetry={onRetry}
        onUseDifferentEmail={onUseDifferentEmail}
      />
    );

    expect(screen.getByRole("alert")).toHaveTextContent(
      "Please enter a valid verification code"
    );
    expect(screen.getByRole("textbox", { name: "Verification code" })).toHaveAttribute(
      "aria-invalid",
      "true"
    );
    expect(codeGroup).toHaveAttribute("data-invalid", "true");
    expect(container.querySelectorAll("[data-login-code-shake]")).toHaveLength(6);
    for (const cell of container.querySelectorAll("[data-login-code-cell]")) {
      expect(cell).toHaveClass("border-error");
    }

    await user.click(screen.getByRole("button", { name: "Try again" }));
    expect(onRetry).toHaveBeenCalledOnce();

    await user.click(screen.getByRole("button", { name: "Use a different email" }));

    expect(onUseDifferentEmail).toHaveBeenCalledOnce();
  });

  it("prevents verification input and callbacks while disabled", async () => {
    const user = userEvent.setup();
    const onCodeChange = vi.fn();
    const onCodeComplete = vi.fn();

    render(
      <Login
        mode="verification"
        email="person@comma.ai"
        disabled
        onCodeChange={onCodeChange}
        onCodeComplete={onCodeComplete}
      />
    );

    const input = screen.getByRole<HTMLInputElement>("textbox", {
      name: "Verification code",
    });
    expect(input).toBeDisabled();

    await user.type(input, "1ED3F1");

    expect(input).toHaveValue("");
    expect(onCodeChange).not.toHaveBeenCalled();
    expect(onCodeComplete).not.toHaveBeenCalled();
  });
});
