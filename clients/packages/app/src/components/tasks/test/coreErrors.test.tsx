import { coreErrorMessage } from "@comma/core/request-failure";
import { attachmentErrorMessage, attachmentUploadFailure } from "@comma/core/chat";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { act, screen, within } from "@comma/test-utils/render";
import { Toaster, toast } from "@comma/ui/components/toast";
import { afterEach, expect, it } from "vitest";
import { renderWithLocale } from "../../../test/renderWithLocale";
import { user } from "../../../test/newStationTaskDialogHarness";
import { CodingRepoPicker } from "../station/CodingRepoPicker";
import { useTaskArchive } from "../useTaskArchive";

afterEach(() => {
  act(() => toast.dismissAll());
});

function Archive({ version }: { version: number }) {
  const archive = useTaskArchive();
  return (
    <button
      type="button"
      onClick={() =>
        void archive(
          { group_id: "g1", id: "task", updated_at: version },
          "archive"
        ).catch(() => undefined)
      }
    >
      Archive
    </button>
  );
}

function timeout() {
  throw Object.assign(new Error("GET /v1/comma/workspaces/:id took too long"), {
    code: "timeout",
  });
}

it("shows a repository search timeout in Chinese and updates the open alert", async () => {
  const core = createScriptedCore({
    calls: (name) => {
      if (name === "coding.repoOwners")
        return {
          owners: [{ login: "acme", kind: "organization", avatarRef: null }],
          hasMore: false,
        };
      if (name === "coding.repoSearch") timeout();
      return null;
    },
  });
  const { switchLocale } = renderWithLocale(
    core.wrap(
      <CodingRepoPicker
        workspace="w1"
        repos={[{ owner: "acme", name: "web", defaultBranch: "main", private: true }]}
        hasMoreRepos={false}
        loadingMoreRepos={false}
        loadMoreReposFailed={false}
        onLoadMoreRepos={() => {}}
        value={undefined}
        onChange={() => {}}
      />
    ),
    "zh-CN"
  );
  await user().click(screen.getByRole("button", { name: "仓库" }));
  await flush();
  await user().click(screen.getByTestId("coding-repo-org-trigger"));
  await user().click(
    within(screen.getByTestId("coding-repo-org-menu")).getByRole("menuitemradio", {
      name: "acme",
    })
  );
  await advance(50);
  const alert = screen.getByRole("alert");
  expect(alert).toHaveTextContent("请求超时，重试。");
  expect(alert).not.toHaveTextContent(/GET \/v1|took too long/);
  switchLocale("en");
  expect(alert).toHaveTextContent("The request timed out.");
  expect(core.sentTo("coding.repoSearch")).toHaveLength(1);
});

it("shows a cloud archive timeout in Chinese before any language change", async () => {
  const core = createScriptedCore({
    calls: (name) => (name === "tasks.archive" ? timeout() : null),
  });
  const { switchLocale } = renderWithLocale(
    <>
      {core.wrap(<Archive version={123} />)}
      <Toaster />
    </>,
    "zh-CN"
  );
  await user().click(screen.getByRole("button", { name: "Archive" }));
  await flush();
  expect(core.sentTo("tasks.archive")).toHaveLength(1);
  expect(screen.getByText("请求超时，重试。")).toBeVisible();
  expect(document.body).not.toHaveTextContent(/GET \/v1|took too long/);
  switchLocale("en");
  expect(screen.getByText("The request timed out. Try again.")).toBeVisible();
});

it("uses the status or a local fallback for unknown diagnostics", () => {
  renderWithLocale(<div />, "zh-CN");
  const diagnostic = { message: "GET /v1/comma/path answered 503" };
  expect(coreErrorMessage({ ...diagnostic, code: "http_503" })).toBe(
    "请求失败（错误 503）。"
  );
  expect(coreErrorMessage({ ...diagnostic, code: "unexpected" })).toBe(
    "请求失败，重试。"
  );
  expect(coreErrorMessage({ ...diagnostic, code: "network" })).toContain(
    "检查网络连接"
  );
  expect(
    attachmentErrorMessage(
      attachmentUploadFailure({ ...diagnostic, code: "bad_response" }, "station")
    )
  ).toBe("服务器返回的内容有误。");
  expect(
    attachmentErrorMessage(
      attachmentUploadFailure({ ...diagnostic, code: "http_413" }, "station")
    )
  ).toBe("文件超过 8 MB。");
});

it("keeps the archive guidance when the Task has no version", async () => {
  const core = createScriptedCore({ calls: () => null });
  renderWithLocale(
    <>
      {core.wrap(<Archive version={0} />)}
      <Toaster />
    </>,
    "zh-CN"
  );
  await user().click(screen.getByRole("button", { name: "Archive" }));
  await flush();
  expect(core.sentTo("tasks.archive")).toHaveLength(0);
  expect(screen.getByText("无法获取任务状态，请刷新后重试")).toBeVisible();
});
