"""Fetch helpers only while the build shell holds our stdin open."""

import ctypes
import os
from pathlib import Path
import subprocess
import sys
from threading import Thread
from time import monotonic


def contain_fetches():
    # Join a nested Windows job before starting any children. Only this process
    # owns the handle. Its exit also stops tar and any other descendants.
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.CreateJobObjectW.restype = ctypes.c_void_p
    job = ctypes.c_void_p(kernel.CreateJobObjectW(None, None))
    if not job:
        raise ctypes.WinError(ctypes.get_last_error())
    # JOBOBJECT_EXTENDED_LIMIT_INFORMATION on the x64 runner. The first
    # two LARGE_INTEGER time limits precede BasicLimitInformation.LimitFlags.
    if ctypes.sizeof(ctypes.c_void_p) != 8:
        raise RuntimeError("Windows x64 required")
    limits = ctypes.create_string_buffer(144)
    ctypes.c_uint32.from_buffer(limits, 16).value = 0x2000  # KILL_ON_JOB_CLOSE
    if not kernel.SetInformationJobObject(job, 9, limits, ctypes.sizeof(limits)):
        raise ctypes.WinError(ctypes.get_last_error())
    if not kernel.AssignProcessToJobObject(job, ctypes.c_void_p(-1)):
        raise ctypes.WinError(ctypes.get_last_error())


def fetch(part):
    start = monotonic()
    work = scratch / part
    work.mkdir()
    env = dict(os.environ, TMP=str(work), TEMP=str(work), COMMA_STATION_NATIVE_CACHE=str(work))
    env.pop("COMMA_TOOL_CACHE", None)
    if part == "synch":
        args = [Path(__file__).with_name("fetch-synch-win.mjs"), work, ready / "synch.exe"]
    elif part == "skydive":
        stage = work / "skydive-release"
        args = [
            "clients/scripts/fetch-skydive-release.mjs",
            "--platform", "win32",
            "--arch", "x64",
            "--cache-dir", work / "skydive-cache",
            "--out-dir", stage,
        ]
    else:
        args = ["systems/station/scripts/native.ts", "fetch", part, "win32-x64"]
    result = subprocess.run(
        ["node", *args], cwd=os.environ["GITHUB_WORKSPACE"], env=env,
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True,
        creationflags=subprocess.BELOW_NORMAL_PRIORITY_CLASS,
    )
    if result.returncode == 0 and part == "client-mesh":
        dll = Path(result.stdout.strip().splitlines()[-1]) / "comma_mesh.dll"
        dll.rename(ready / dll.name)
    elif result.returncode == 0 and part == "launcher":
        exe = Path(result.stdout.strip().splitlines()[-1]) / "comma-station.exe"
        exe.rename(ready / exe.name)
    elif result.returncode == 0 and part == "skydive":
        stage = work / "skydive-release"
        if (stage / "SkydiveHost.exe").is_file() and (stage / "skydive_rtc.dll").is_file():
            stage.rename(ready / "skydive-release")
    print(f"prefetch {part} exit={result.returncode} {monotonic() - start:.2f}s", flush=True)


def prepare_assets():
    # Leave both fetches their head start. Only this daemon waits for them.
    for worker in fetches:
        worker.join()
    start = monotonic()
    result = subprocess.run(
        ["pwsh", "-NoProfile", "-File", Path(__file__).with_name("package-win-assets.ps1"), scratch, ready],
        stdin=subprocess.DEVNULL, creationflags=subprocess.BELOW_NORMAL_PRIORITY_CLASS,
    )
    print(f"prefetch assets exit={result.returncode} {monotonic() - start:.2f}s", flush=True)


contain_fetches()
ready = Path(os.environ["RUNNER_TEMP"]) / "helpers"
scratch = ready.with_suffix(".tmp")
ready.mkdir(exist_ok=True)
scratch.mkdir()
fetches = [Thread(target=fetch, args=(part,), daemon=True) for part in ("synch", "client-mesh")]
for worker in fetches:
    worker.start()
# Prefetch the station launcher and Skydive independently without delaying prepare_assets.
Thread(target=fetch, args=("launcher",), daemon=True).start()
Thread(target=fetch, args=("skydive",), daemon=True).start()
Thread(target=prepare_assets, daemon=True).start()
sys.stdin.buffer.read(1)
