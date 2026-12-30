import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { BftApiError, createBftApi } from "../src/api";
import { ApiContext } from "../src/resource";
import { ScheduleList, type ScheduleRow } from "../src/ScheduleList";
import { choiceProblem } from "../src/scheduleModel";

afterEach(cleanup);

function makeLoopRow(overrides: Partial<ScheduleRow> = {}): ScheduleRow {
  return {
    id: "lop1_reflect_1",
    type: "loop",
    target: "task",
    agent_name: "Router",
    task_title: "Proactive reflection",
    prompt: "Review recent threads and follow-ups",
    recurrence: "Every 2 hours",
    form: {
      mode: "interval",
      interval_value: "2",
      interval_unit: "hours",
      cron: "",
      timezone: "UTC",
      run_at: "",
    },
    once: false,
    source: "loop",
    kind: "enterprise",
    created_in: null,
    deliver_to: null,
    private: false,
    creator: null,
    status: "active",
    run_count: 4,
    max_runs: null,
    next_run_at: "2026-12-29T16:00:00Z",
    last_run_at: "2026-12-29T14:00:00Z",
    last_outcome: null,
    actions: ["pause", "end"],
    href: "/orgs/acme/projects/prj_1/tasks/cnv_1",
    duplicate: false,
    project: "prj_1",
    swarm_name: "Ops Swarm",
    can_manage: true,
    ...overrides,
  };
}

describe("ScheduleList timed Loop cadence editing", () => {
  it("shows Edit for a timed Loop, hides 'once', and submits to updateLoopTrigger", async () => {
    const api = createBftApi();
    const latePreview: {
      resolve: ((value: { recurrence: string | null }) => void) | null;
    } = { resolve: null };
    const previewSchedule = vi
      .spyOn(api, "previewSchedule")
      .mockResolvedValueOnce({ recurrence: "Every 30 minutes" })
      .mockImplementationOnce(
        () =>
          new Promise<{ recurrence: string | null }>((resolve) => {
            latePreview.resolve = resolve;
          })
      )
      .mockResolvedValue({ recurrence: "Every day at 9:30 AM" });
    const updateLoopTrigger = vi
      .spyOn(api, "updateLoopTrigger")
      .mockResolvedValue({ status: "ok" });
    const updateSchedule = vi.spyOn(api, "updateSchedule");
    const onChanged = vi.fn();

    render(
      <ApiContext.Provider value={api}>
        <ScheduleList
          onChanged={onChanged}
          org="acme"
          rows={[makeLoopRow()]}
          showSwarm
        />
      </ApiContext.Provider>
    );

    const user = userEvent.setup({ delay: null });
    await user.click(
      screen.getByRole("button", { name: "Actions for Proactive reflection" })
    );
    const editItem = await screen.findByRole("menuitem", { name: "Edit time" });
    await user.click(editItem);

    const dialog = await screen.findByRole("dialog", {
      name: "Change when it runs",
    });
    expect(within(dialog).getByText("Proactive reflection")).toBeTruthy();
    expect(
      within(dialog).getByText("Review recent threads and follow-ups")
    ).toBeTruthy();

    // Wait for the initial server preview to render.
    expect(await within(dialog).findByText("Every 30 minutes")).toBeTruthy();

    // Switch to another valid value so a second preview request starts and stays in-flight,
    // then immediately enter an out-of-bounds Loop interval (< 5 minutes).
    const intervalInput = dialog.querySelector('input[inputmode="numeric"]');
    expect(intervalInput).toBeTruthy();
    await user.clear(intervalInput!);
    await user.type(intervalInput!, "3");
    await waitFor(() => expect(previewSchedule).toHaveBeenCalledTimes(2));

    await user.clear(intervalInput!);
    await user.type(intervalInput!, "4");
    const unitButton = within(dialog).getByRole("button", { name: /Unit/i });
    await user.click(unitButton);
    await user.click(screen.getByRole("option", { name: "Minutes" }));
    expect(
      within(dialog).getByText("Enter an interval between 5 minutes and 24 hours.")
    ).toBeTruthy();
    expect(
      (within(dialog).getByRole("button", { name: "Save" }) as HTMLButtonElement)
        .disabled
    ).toBe(true);
    expect(within(dialog).queryByText("Every 30 minutes")).toBeNull();

    // Resolving the aborted in-flight preview must not repopulate stale preview text.
    await act(async () => {
      latePreview.resolve?.({ recurrence: "Every 3 hours" });
      await Promise.resolve();
    });
    expect(within(dialog).queryByText("Every 3 hours")).toBeNull();
    expect(within(dialog).queryByText("Every 30 minutes")).toBeNull();

    // Opening the repeat dropdown must NOT offer "Once" for a Loop.
    const repeatButton = within(dialog).getByRole("button", { name: /Runs/i });
    await user.click(repeatButton);
    expect(screen.queryByRole("option", { name: "Once" })).toBeNull();
    expect(screen.getByRole("option", { name: "Every day" })).toBeTruthy();
    await user.click(screen.getByRole("option", { name: "Every day" }));

    const timeInput = dialog.querySelector('input[type="time"]');
    expect(timeInput).toBeTruthy();
    fireEvent.change(timeInput!, { target: { value: "09:30" } });

    await user.click(within(dialog).getByRole("button", { name: "Save" }));

    expect(updateLoopTrigger).toHaveBeenCalledWith(
      "acme",
      "prj_1",
      "lop1_reflect_1",
      expect.objectContaining({
        mode: "cron",
        cron: "30 9 * * *",
      })
    );
    expect(updateSchedule).not.toHaveBeenCalled();
    expect(onChanged).toHaveBeenCalledTimes(1);
  });

  it("hides Edit for event-driven Loops and read-only members, and validates Loop interval bounds (5..1440m)", async () => {
    const api = createBftApi();

    render(
      <ApiContext.Provider value={api}>
        <ScheduleList
          onChanged={vi.fn()}
          org="acme"
          rows={[
            makeLoopRow({
              id: "lop1_event",
              prompt: "PR watcher",
              task_title: "PR watcher",
              recurrence: "each new pull request comment",
              form: null,
            }),
            makeLoopRow({
              id: "lop1_readonly",
              prompt: "Read-only loop",
              task_title: "Read-only loop",
              can_manage: false,
            }),
          ]}
          showSwarm
        />
      </ApiContext.Provider>
    );

    const user = userEvent.setup({ delay: null });
    // Neither the event-driven Loop nor the read-only member's Loop shows "Edit time".
    for (const label of ["Actions for PR watcher", "Actions for Read-only loop"]) {
      await user.click(screen.getByRole("button", { name: label }));
      expect(screen.queryByRole("menuitem", { name: "Edit time" })).toBeNull();
      await user.keyboard("{Escape}");
    }

    // choiceProblem enforces 5..1440 minutes for Loops.
    expect(
      choiceProblem(
        {
          preset: "interval",
          date_time: "",
          time: "09:00",
          weekday: "1",
          interval_value: "4",
          interval_unit: "minutes",
          cron: "",
          timezone: "UTC",
        },
        { isLoop: true }
      )
    ).toBe("interval");

    expect(
      choiceProblem(
        {
          preset: "interval",
          date_time: "",
          time: "09:00",
          weekday: "1",
          interval_value: "2",
          interval_unit: "days",
          cron: "",
          timezone: "UTC",
        },
        { isLoop: true }
      )
    ).toBe("interval");

    expect(
      choiceProblem(
        {
          preset: "interval",
          date_time: "",
          time: "09:00",
          weekday: "1",
          interval_value: "30",
          interval_unit: "minutes",
          cron: "",
          timezone: "UTC",
        },
        { isLoop: true }
      )
    ).toBeNull();
  });

  it("keeps the newer preview across valid-to-valid races, clears preview on reject, and allows editing a failed Loop", async () => {
    const api = createBftApi();
    const firstValid: {
      resolve: ((value: { recurrence: string | null }) => void) | null;
    } = { resolve: null };
    const failingPreview: {
      reject: ((reason?: unknown) => void) | null;
    } = { reject: null };

    const previewSchedule = vi
      .spyOn(api, "previewSchedule")
      // 1st valid request (initial 2 hours): stays pending to race against the newer valid edit.
      .mockImplementationOnce(
        () =>
          new Promise<{ recurrence: string | null }>((resolve) => {
            firstValid.resolve = resolve;
          })
      )
      // 2nd valid request (3 hours): resolves promptly with the newer preview.
      .mockResolvedValueOnce({ recurrence: "Every 3 hours" })
      // 3rd valid request (4 hours): rejects to verify stale preview is cleared on failure.
      .mockImplementationOnce(
        () =>
          new Promise<{ recurrence: string | null }>((_resolve, reject) => {
            failingPreview.reject = reject;
          })
      );

    const updateLoopTrigger = vi
      .spyOn(api, "updateLoopTrigger")
      .mockResolvedValue({ status: "ok" });
    const onChanged = vi.fn();

    render(
      <ApiContext.Provider value={api}>
        <ScheduleList
          onChanged={onChanged}
          org="acme"
          rows={[
            makeLoopRow({
              id: "lop1_failed_1",
              status: "failed",
              actions: ["resume", "end"],
            }),
          ]}
          showSwarm
        />
      </ApiContext.Provider>
    );

    const user = userEvent.setup({ delay: null });
    await user.click(
      screen.getByRole("button", { name: "Actions for Proactive reflection" })
    );
    await user.click(await screen.findByRole("menuitem", { name: "Edit time" }));
    const dialog = await screen.findByRole("dialog", {
      name: "Change when it runs",
    });

    // Wait for the 1st valid preview request to be in-flight.
    await waitFor(() => expect(previewSchedule).toHaveBeenCalledTimes(1));

    // Switch to a 2nd valid value ("3 hours") and verify the newer preview renders.
    const intervalInput = dialog.querySelector('input[inputmode="numeric"]');
    expect(intervalInput).toBeTruthy();
    await user.clear(intervalInput!);
    await user.type(intervalInput!, "3");
    expect(await within(dialog).findByText("Every 3 hours")).toBeTruthy();

    // Replay the earlier late-arriving valid preview inside act: must NOT overwrite "Every 3 hours".
    await act(async () => {
      firstValid.resolve?.({ recurrence: "Every 2 hours" });
      await Promise.resolve();
    });
    expect(within(dialog).getByText("Every 3 hours")).toBeTruthy();
    expect(within(dialog).queryByText("Every 2 hours")).toBeNull();

    // Switch to a 3rd valid value ("4 hours") whose preview rejects: stale preview is cleared.
    await user.clear(intervalInput!);
    await user.type(intervalInput!, "4");
    await waitFor(() => expect(previewSchedule).toHaveBeenCalledTimes(3));
    await act(async () => {
      failingPreview.reject?.(new Error("preview failed"));
      await Promise.resolve();
    });
    expect(within(dialog).queryByText("Every 3 hours")).toBeNull();

    // Saving a failed (resumable) Loop submits to updateLoopTrigger cleanly.
    await user.click(within(dialog).getByRole("button", { name: "Save" }));
    expect(updateLoopTrigger).toHaveBeenCalledWith(
      "acme",
      "prj_1",
      "lop1_failed_1",
      expect.objectContaining({
        mode: "interval",
        interval_value: "4",
        interval_unit: "hours",
      })
    );
    expect(onChanged).toHaveBeenCalledTimes(1);
  });

  it("renders quiet restore default row when missingPresets is present (even on empty list) and settles on 409", async () => {
    const api = createBftApi();
    const restorePresetLoop = vi
      .spyOn(api, "restorePresetLoop")
      .mockResolvedValueOnce({ status: "ok" })
      .mockRejectedValueOnce(
        new BftApiError(409, "Already present", "preset_already_exists")
      );
    const onChanged = vi.fn();

    const missing = [
      {
        key: "2h",
        name: "Proactive reflection",
        recurrence: "Every 2 hours",
        project: "prj_1",
        swarm_name: "Ops Swarm",
      },
    ];

    const { rerender } = render(
      <ApiContext.Provider value={api}>
        <ScheduleList
          missingPresets={missing}
          onChanged={onChanged}
          org="acme"
          rows={[]}
          showSwarm
        />
      </ApiContext.Provider>
    );

    expect(screen.getByText("Proactive reflection")).toBeTruthy();
    const restoreBtn = screen.getByRole("button", { name: "Restore default" });
    const user = userEvent.setup({ delay: null });
    await user.click(restoreBtn);

    expect(restorePresetLoop).toHaveBeenCalledWith("acme", "prj_1", "2h");
    expect(onChanged).toHaveBeenCalledTimes(1);
    // Entry is immediately hidden from the view after settling.
    expect(screen.queryByRole("button", { name: "Restore default" })).toBeNull();

    // Fresh missingPresets prop re-shows the row; a 409 preset_already_exists settles cleanly without error.
    rerender(
      <ApiContext.Provider value={api}>
        <ScheduleList
          missingPresets={[...missing]}
          onChanged={onChanged}
          org="acme"
          rows={[]}
          showSwarm
        />
      </ApiContext.Provider>
    );

    await user.click(screen.getByRole("button", { name: "Restore default" }));
    await waitFor(() => expect(restorePresetLoop).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(onChanged).toHaveBeenCalledTimes(2));
    await waitFor(() =>
      expect(screen.queryByRole("button", { name: "Restore default" })).toBeNull()
    );
    expect(screen.queryByText("Already present")).toBeNull();
  });
});
