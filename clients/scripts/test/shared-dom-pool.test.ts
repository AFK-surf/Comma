import { describe, expect, it } from "vitest";
import {
  resolveEffectiveRootMaxWorkers,
  resolveSharedDomPoolOptions,
  sharedDomHeapMb,
} from "../../vite/shared-dom-pool";

const gib = 2 ** 30;
const heapArg = [`--max-old-space-size=${sharedDomHeapMb}`];

describe("resolveSharedDomPoolOptions", () => {
  it("shares groupOrder 0 when memory fits the root worker cap", () => {
    // 32 GiB / 8 vCPU Blacksmith runner with --maxWorkers=8
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--project", "jsdom", "--maxWorkers=8"],
        env: {},
        numCpus: 8,
        totalMemBytes: 32 * gib,
      })
    ).toEqual({ execArgv: heapArg });

    // 16 GiB / 8 vCPU with --maxWorkers=8 (8 >= 8)
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--maxWorkers", "8"],
        env: {},
        numCpus: 8,
        totalMemBytes: 16 * gib,
      })
    ).toEqual({ execArgv: heapArg });

    // 32 GiB / 8 vCPU with default root cap (numCpus - 1 = 7)
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run"],
        env: {},
        numCpus: 8,
        totalMemBytes: 32 * gib,
      })
    ).toEqual({ execArgv: heapArg });

    // 64 GiB / 18 vCPU dev machine capped by --maxWorkers=8
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--max-workers=8"],
        env: {},
        numCpus: 18,
        totalMemBytes: 64 * gib,
      })
    ).toEqual({ execArgv: heapArg });
  });

  it("keeps maxWorkers and groupOrder 1 on memory-constrained hosts", () => {
    // 4.8 GB / 4 vCPU with default root cap (4 - 1 = 3 > 2)
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run"],
        env: {},
        numCpus: 4,
        totalMemBytes: 4.8 * 1e9,
      })
    ).toEqual({
      execArgv: heapArg,
      maxWorkers: 2,
      sequence: { groupOrder: 1 },
    });

    // 4.8 GB / 4 vCPU with explicit --maxWorkers=4
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--maxWorkers=4"],
        env: {},
        numCpus: 4,
        totalMemBytes: 4.8 * 1e9,
      })
    ).toEqual({
      execArgv: heapArg,
      maxWorkers: 2,
      sequence: { groupOrder: 1 },
    });

    // 12 GiB / 8 vCPU with --maxWorkers=8 (6 < 8)
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--maxWorkers=8"],
        env: {},
        numCpus: 8,
        totalMemBytes: 12 * gib,
      })
    ).toEqual({
      execArgv: heapArg,
      maxWorkers: 6,
      sequence: { groupOrder: 1 },
    });

    // 1.5 GiB / 4 vCPU clamps shared workers to 1
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--maxWorkers=4"],
        env: {},
        numCpus: 4,
        totalMemBytes: 1.5 * gib,
      })
    ).toEqual({
      execArgv: heapArg,
      maxWorkers: 1,
      sequence: { groupOrder: 1 },
    });
  });

  it("shares groupOrder 0 when CLI or env caps root workers to fit memory", () => {
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--maxWorkers=2"],
        env: {},
        numCpus: 4,
        totalMemBytes: 4.8 * 1e9,
      })
    ).toEqual({ execArgv: heapArg });

    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--maxWorkers=50%"],
        env: {},
        numCpus: 4,
        totalMemBytes: 4.8 * 1e9,
      })
    ).toEqual({ execArgv: heapArg });

    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--no-file-parallelism"],
        env: {},
        numCpus: 4,
        totalMemBytes: 4.8 * 1e9,
      })
    ).toEqual({ execArgv: heapArg });

    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--maxWorkers=4"],
        env: { VITEST_MAX_WORKERS: "2" },
        numCpus: 4,
        totalMemBytes: 4.8 * 1e9,
      })
    ).toEqual({ execArgv: heapArg });

    // VITEST_MAX_WORKERS overrides --no-file-parallelism in Vitest 4.1
    expect(
      resolveSharedDomPoolOptions({
        argv: ["run", "--no-file-parallelism"],
        env: { VITEST_MAX_WORKERS: "4" },
        numCpus: 4,
        totalMemBytes: 4.8 * 1e9,
      })
    ).toEqual({
      execArgv: heapArg,
      maxWorkers: 2,
      sequence: { groupOrder: 1 },
    });
  });
});

describe("resolveEffectiveRootMaxWorkers", () => {
  it("handles flag forms, stop sentinels, percentages, and invalid values", () => {
    expect(resolveEffectiveRootMaxWorkers(["run", "--max-workers", "3"], {}, 8)).toBe(
      3
    );
    expect(
      resolveEffectiveRootMaxWorkers(["run", "--maxWorkers=2", "--maxWorkers=5"], {}, 8)
    ).toBe(5);
    expect(resolveEffectiveRootMaxWorkers(["run", "--maxWorkers=0"], {}, 8)).toBe(7);
    expect(resolveEffectiveRootMaxWorkers(["run", "--maxWorkers=abc"], {}, 8)).toBe(7);
    expect(resolveEffectiveRootMaxWorkers(["run", "--", "--maxWorkers=2"], {}, 8)).toBe(
      7
    );
    expect(resolveEffectiveRootMaxWorkers(["run", "--maxWorkers=100%"], {}, 4)).toBe(4);
    expect(resolveEffectiveRootMaxWorkers(["run", "--maxWorkers=0%"], {}, 4)).toBe(1);
    expect(resolveEffectiveRootMaxWorkers(["run", "--maxWorkers=200%"], {}, 4)).toBe(4);
    expect(
      resolveEffectiveRootMaxWorkers(["run", "--fileParallelism=false"], {}, 8)
    ).toBe(1);
    expect(
      resolveEffectiveRootMaxWorkers(["run", "--file-parallelism=false"], {}, 8)
    ).toBe(1);
    expect(
      resolveEffectiveRootMaxWorkers(["run"], { VITEST_MAX_WORKERS: "0" }, 8)
    ).toBe(7);
    expect(resolveEffectiveRootMaxWorkers(["run", "--maxWorkers"], {}, 8)).toBe(7);
  });
});
