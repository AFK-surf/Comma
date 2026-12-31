"""Win32 Job Object + IOCP deterministic process-tree monitor for installed Pion smoke.

Stays OUTSIDE the Job Object it creates so JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO
fires deterministically when all monitored targets and descendants exit.
Sets ONLY JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE (0x2000) -- never BREAKAWAY_OK or
SILENT_BREAKAWAY_OK -- so nested inner Job Objects remain contained.
"""

import ctypes
from ctypes import POINTER, byref, c_int, c_int32, c_int64, c_size_t, c_uint32, c_void_p, c_wchar_p
import json, os, subprocess, sys, threading, time

INVALID_HANDLE_VALUE = c_void_p(-1)
INFINITE = 0xFFFFFFFF
ERROR_NO_MORE_FILES = 18
CREATE_SUSPENDED, CREATE_NO_WINDOW = 0x00000004, 0x08000000
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
TH32CS_SNAPTHREAD, THREAD_SUSPEND_RESUME = 0x00000004, 0x0002
JOB_OBJECT_BASIC_ACCOUNTING_INFO, JOB_OBJECT_ASSOCIATE_COMPLETION_PORT_INFO, JOB_OBJECT_EXTENDED_LIMIT_INFO = 1, 7, 9
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000
MSG_ACTIVE_ZERO, MSG_NEW_PROCESS, MSG_EXIT_PROCESS, MSG_ABNORMAL_EXIT = 4, 6, 7, 8
COMPLETION_KEY_JOB, COMPLETION_KEY_STOP = 1, 0xDEAD
MAX_CAPTURE_STDOUT, MAX_CAPTURE_STDERR = 1024 * 1024, 8192


class JOBOBJECT_ASSOCIATE_COMPLETION_PORT(ctypes.Structure):
    _fields_ = [("CompletionKey", c_void_p), ("CompletionPort", c_void_p)]


class JOBOBJECT_BASIC_ACCOUNTING_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("TotalUserTime", c_int64), ("TotalKernelTime", c_int64),
        ("ThisPeriodTotalUserTime", c_int64), ("ThisPeriodTotalKernelTime", c_int64),
        ("TotalPageFaultCount", c_uint32), ("TotalProcesses", c_uint32),
        ("ActiveProcesses", c_uint32), ("TotalTerminatedProcesses", c_uint32),
    ]


class THREADENTRY32(ctypes.Structure):
    _fields_ = [
        ("dwSize", c_uint32), ("cntUsage", c_uint32), ("th32ThreadID", c_uint32),
        ("th32OwnerProcessID", c_uint32), ("tpBasePri", c_int32), ("tpDeltaPri", c_int32), ("dwFlags", c_uint32),
    ]


class PROCESS_BASIC_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("ExitStatus", c_void_p), ("PebBaseAddress", c_void_p), ("AffinityMask", c_void_p),
        ("BasePriority", c_void_p), ("UniqueProcessId", c_void_p), ("InheritedFromUniqueProcessId", c_void_p),
    ]


k32 = None
ntdll = None
if sys.platform == "win32" and ctypes.sizeof(c_void_p) == 8:
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    ntdll = ctypes.WinDLL("ntdll", use_last_error=False)
    ntdll.NtQueryInformationProcess.argtypes = [c_void_p, c_int, c_void_p, c_uint32, POINTER(c_uint32)]
    ntdll.NtQueryInformationProcess.restype = c_int32

    for _fn, _args, _res in (
        ("CreateJobObjectW", [c_void_p, c_wchar_p], c_void_p),
        ("SetInformationJobObject", [c_void_p, c_int, c_void_p, c_uint32], c_int),
        ("QueryInformationJobObject", [c_void_p, c_int, c_void_p, c_uint32, POINTER(c_uint32)], c_int),
        ("AssignProcessToJobObject", [c_void_p, c_void_p], c_int),
        ("IsProcessInJob", [c_void_p, c_void_p, POINTER(c_int)], c_int),
        ("CreateIoCompletionPort", [c_void_p, c_void_p, c_size_t, c_uint32], c_void_p),
        ("GetQueuedCompletionStatus", [c_void_p, POINTER(c_uint32), POINTER(c_size_t), POINTER(c_void_p), c_uint32], c_int),
        ("PostQueuedCompletionStatus", [c_void_p, c_uint32, c_size_t, c_void_p], c_int),
        ("OpenProcess", [c_uint32, c_int, c_uint32], c_void_p),
        ("QueryFullProcessImageNameW", [c_void_p, c_uint32, c_wchar_p, POINTER(c_uint32)], c_int),
        ("CreateToolhelp32Snapshot", [c_uint32, c_uint32], c_void_p),
        ("Thread32First", [c_void_p, POINTER(THREADENTRY32)], c_int),
        ("Thread32Next", [c_void_p, POINTER(THREADENTRY32)], c_int),
        ("OpenThread", [c_uint32, c_int, c_uint32], c_void_p),
        ("ResumeThread", [c_void_p], c_uint32),
        ("CloseHandle", [c_void_p], c_int),
    ):
        getattr(k32, _fn).argtypes = _args
        getattr(k32, _fn).restype = _res


def resume_process_threads(pid):
    snap = k32.CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0)
    if not snap or snap == INVALID_HANDLE_VALUE.value:
        raise ctypes.WinError(ctypes.get_last_error())
    resumed = 0
    close_err = 0
    try:
        te = THREADENTRY32(dwSize=ctypes.sizeof(THREADENTRY32))
        ok = k32.Thread32First(snap, byref(te))
        if not ok:
            err = ctypes.get_last_error()
            if err != ERROR_NO_MORE_FILES:
                raise ctypes.WinError(err)
        while ok:
            if te.th32OwnerProcessID == pid:
                h_thread = k32.OpenThread(THREAD_SUSPEND_RESUME, 0, te.th32ThreadID)
                if not h_thread:
                    raise ctypes.WinError(ctypes.get_last_error())
                try:
                    if k32.ResumeThread(h_thread) == 0xFFFFFFFF:
                        raise ctypes.WinError(ctypes.get_last_error())
                    resumed += 1
                finally:
                    if not k32.CloseHandle(h_thread) and not close_err:
                        close_err = ctypes.get_last_error()
            ok = k32.Thread32Next(snap, byref(te))
            if not ok:
                err = ctypes.get_last_error()
                if err != ERROR_NO_MORE_FILES:
                    raise ctypes.WinError(err)
    finally:
        if not k32.CloseHandle(snap) and not close_err:
            close_err = ctypes.get_last_error()
    if close_err:
        raise ctypes.WinError(close_err)
    if resumed == 0:
        raise RuntimeError(f"resume_process_threads(pid={pid}) found 0 threads")
    return resumed


def query_image_by_handle(h_proc):
    buf, size = ctypes.create_unicode_buffer(32768), c_uint32(32768)
    return (buf.value, 0) if k32.QueryFullProcessImageNameW(h_proc, 0, buf, byref(size)) else ("", ctypes.get_last_error())


def query_ppid_by_handle(h_proc):
    pbi, ret_len = PROCESS_BASIC_INFORMATION(), c_uint32(0)
    status = ntdll.NtQueryInformationProcess(h_proc, 0, byref(pbi), ctypes.sizeof(pbi), byref(ret_len))
    return (int(pbi.InheritedFromUniqueProcessId or 0), 0) if status == 0 else (0, int(status))


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=True) + "\n")
    sys.stdout.flush()


def kill_tree(pid, proc=None):
    if proc is not None and proc.poll() is not None:
        return ""
    try:
        res = subprocess.run(["taskkill", "/PID", str(pid), "/T", "/F"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        if res.returncode != 0 and not (res.returncode in (128, 255) and proc is not None and proc.poll() is not None):
            return f"taskkill(pid={pid}) exited {res.returncode}"
        return ""
    except Exception as exc:
        return f"taskkill(pid={pid}) failed: {type(exc).__name__}: {exc}"


def capture_with_limit(proc, stdin_text, timeout_s):
    out_chunks, err_buf, read_errs = [], bytearray(), []
    out_len, overflow = [0], [False]

    def read_out():
        try:
            while True:
                chunk = proc.stdout.read(65536)
                if not chunk:
                    break
                out_len[0] += len(chunk)
                if out_len[0] > MAX_CAPTURE_STDOUT:
                    overflow[0] = True
                    kerr = kill_tree(proc.pid, proc)
                    if kerr:
                        read_errs.append(kerr)
                    break
                out_chunks.append(chunk)
        except Exception as exc:
            read_errs.append(f"stdout reader failed: {type(exc).__name__}: {exc}")

    def read_err():
        try:
            while True:
                chunk = proc.stderr.read(8192)
                if not chunk:
                    break
                err_buf.extend(chunk)
                if len(err_buf) > MAX_CAPTURE_STDERR * 2:
                    del err_buf[:-MAX_CAPTURE_STDERR]
        except Exception as exc:
            read_errs.append(f"stderr reader failed: {type(exc).__name__}: {exc}")

    t_out = threading.Thread(target=read_out, daemon=True)
    t_err = threading.Thread(target=read_err, daemon=True)
    t_out.start(); t_err.start()
    if stdin_text and proc.stdin is not None:
        try:
            proc.stdin.write(stdin_text.encode("utf-8"))
        except BrokenPipeError:
            pass
        except Exception as exc:
            read_errs.append(f"stdin write failed: {type(exc).__name__}: {exc}")
        finally:
            try:
                proc.stdin.close()
            except OSError:
                pass
    timed_out = False
    try:
        proc.wait(timeout=timeout_s)
    except subprocess.TimeoutExpired:
        timed_out = True
        kerr = kill_tree(proc.pid, proc)
        if kerr:
            read_errs.append(kerr)
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
    t_out.join(timeout=2.0); t_err.join(timeout=2.0)
    if t_out.is_alive() or t_err.is_alive():
        read_errs.append("capture reader thread did not exit within 2s")
    if overflow[0]:
        return -1, "", "", "stdout exceeded 1 MiB"
    if timed_out:
        return -1, "", "", f"timed out after {int((timeout_s or 0) * 1000)}ms"
    if read_errs:
        return -1, "", "", "; ".join(read_errs)
    return (
        proc.returncode,
        b"".join(out_chunks).decode("utf-8", errors="replace"),
        bytes(err_buf[-MAX_CAPTURE_STDERR:]).decode("utf-8", errors="replace"),
        "",
    )


class JobMonitor:
    def __init__(self):
        self.t0 = time.monotonic()
        self.lock, self.zero_event = threading.Lock(), threading.Event()
        self.new_events, self.live_by_pid = [], {}
        self.exit_count = self.abnormal_exit_count = self.active_zero_count = self.direct_spawn_total = 0
        self.zero_seen_after_last_new = False
        self.iocp_errors, self.assign_errors, self.direct_spawns_by_pid, self.live_procs = [], [], {}, {}
        self.job = self.port = None
        try:
            self.job = k32.CreateJobObjectW(None, None)
            if not self.job:
                raise ctypes.WinError(ctypes.get_last_error())
            # KILL_ON_JOB_CLOSE only (0x2000); never BREAKAWAY_OK / SILENT_BREAKAWAY_OK.
            limits = ctypes.create_string_buffer(144)
            c_uint32.from_buffer(limits, 16).value = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            if not k32.SetInformationJobObject(self.job, JOB_OBJECT_EXTENDED_LIMIT_INFO, limits, ctypes.sizeof(limits)):
                raise ctypes.WinError(ctypes.get_last_error())
            self.port = k32.CreateIoCompletionPort(INVALID_HANDLE_VALUE, None, 0, 1)
            if not self.port:
                raise ctypes.WinError(ctypes.get_last_error())
            assoc = JOBOBJECT_ASSOCIATE_COMPLETION_PORT(CompletionKey=c_void_p(COMPLETION_KEY_JOB), CompletionPort=self.port)
            if not k32.SetInformationJobObject(self.job, JOB_OBJECT_ASSOCIATE_COMPLETION_PORT_INFO, byref(assoc), ctypes.sizeof(assoc)):
                raise ctypes.WinError(ctypes.get_last_error())
        except Exception:
            if self.port:
                k32.CloseHandle(self.port)
            if self.job:
                k32.CloseHandle(self.job)
            raise
        self.thread = threading.Thread(target=self._iocp_loop, name="iocp-reader", daemon=True)
        self.thread.start()

    def _query_job_proc(self, pid):
        h_proc = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
        if not h_proc:
            return "", 0, ctypes.get_last_error(), 0, False
        close_err = 0
        try:
            in_job = c_int(0)
            if not k32.IsProcessInJob(h_proc, self.job, byref(in_job)):
                return "", 0, 0, ctypes.get_last_error(), False
            if not in_job.value:
                return "", 0, 0, -2, False
            path, qerr = query_image_by_handle(h_proc)
            ppid, ntstatus = query_ppid_by_handle(h_proc)
            if ntstatus != 0:
                with self.lock:
                    self.iocp_errors.append(f"NtQueryInformationProcess(pid={pid}) failed: ntstatus={ntstatus}")
            return path, ppid, 0, qerr, True
        finally:
            if not k32.CloseHandle(h_proc):
                close_err = ctypes.get_last_error()
            if close_err:
                with self.lock:
                    self.iocp_errors.append(f"CloseHandle(OpenProcess pid={pid}) failed: winerr={close_err}")

    def _iocp_loop(self):
        msg, key, ov = c_uint32(0), c_size_t(0), c_void_p(0)
        while True:
            if not k32.GetQueuedCompletionStatus(self.port, byref(msg), byref(key), byref(ov), INFINITE):
                with self.lock:
                    self.iocp_errors.append(f"GetQueuedCompletionStatus failed: winerr={ctypes.get_last_error()}")
                break
            if key.value == COMPLETION_KEY_STOP:
                break
            code, pid, ts_ms = msg.value, int(ov.value or 0), round((time.monotonic() - self.t0) * 1000, 2)
            if code == MSG_NEW_PROCESS:
                img, ppid, oerr, qerr, in_job = self._query_job_proc(pid)
                with self.lock:
                    self.zero_seen_after_last_new = False
                    self.zero_event.clear()
                    self.new_events.append({
                        "pid": pid, "ppid": ppid, "ts_ms": ts_ms, "image_path": img,
                        "open_error": oerr, "query_error": qerr, "in_job": in_job,
                    })
                    self.live_by_pid[pid] = {"pid": pid, "ppid": ppid, "ts_ms": ts_ms, "image_path": img}
            elif code == MSG_EXIT_PROCESS:
                with self.lock:
                    self.exit_count += 1
                    self.live_by_pid.pop(pid, None)
            elif code == MSG_ABNORMAL_EXIT:
                with self.lock:
                    self.abnormal_exit_count += 1
                    self.live_by_pid.pop(pid, None)
            elif code == MSG_ACTIVE_ZERO:
                with self.lock:
                    self.active_zero_count += 1
                    self.zero_seen_after_last_new = True
                    self.live_by_pid.clear()
                self.zero_event.set()

    def query_accounting(self):
        info, ret_len = JOBOBJECT_BASIC_ACCOUNTING_INFORMATION(), c_uint32(0)
        if not k32.QueryInformationJobObject(self.job, JOB_OBJECT_BASIC_ACCOUNTING_INFO, byref(info), ctypes.sizeof(info), byref(ret_len)):
            return None, ctypes.get_last_error()
        return {
            "total_processes": int(info.TotalProcesses),
            "active_processes": int(info.ActiveProcesses),
            "total_terminated_processes": int(info.TotalTerminatedProcesses),
        }, 0

    def live_snapshot(self, req_id=None):
        acct, acct_err = self.query_accounting()
        live_direct = [pid for pid, p in self.live_procs.items() if p.poll() is None]
        with self.lock:
            live, errs = list(self.live_by_pid.values()), list(self.iocp_errors) + list(self.assign_errors)
        if acct_err:
            errs.append(f"QueryInformationJobObject failed: winerr={acct_err}")
        return {
            "type": "live_snapshot", "id": req_id, "live_processes": live,
            "live_direct_pids": sorted(live_direct), "kernel_accounting": acct, "errors": errs,
        }

    def spawn_in_job(self, req):
        exe, args, cwd = req["exe"], req.get("args", []), req.get("cwd") or None
        env = req.get("env")
        if isinstance(env, dict):
            env = {str(k): str(v) for k, v in env.items() if v is not None}
        inherit_stdio, capture, wait = bool(req.get("inherit_stdio")), bool(req.get("capture")), bool(req.get("wait"))
        stdin_text, timeout_ms, label = req.get("input", ""), int(req.get("timeout_ms", 0)), req.get("label", "")
        flags = CREATE_SUSPENDED | (0 if inherit_stdio else CREATE_NO_WINDOW)
        stdout_arg = sys.stderr if inherit_stdio else (subprocess.PIPE if capture else subprocess.DEVNULL)
        stderr_arg = sys.stderr if inherit_stdio else (subprocess.PIPE if capture else subprocess.DEVNULL)

        with self.lock:
            self.zero_seen_after_last_new = False
            self.zero_event.clear()
        proc = subprocess.Popen(
            [exe, *args], cwd=cwd, env=env,
            stdin=subprocess.PIPE if stdin_text else subprocess.DEVNULL,
            stdout=stdout_arg, stderr=stderr_arg, creationflags=flags,
        )
        h_proc = c_void_p(int(proc._handle))
        if not k32.AssignProcessToJobObject(self.job, h_proc):
            err = ctypes.get_last_error()
            proc.kill(); proc.wait()
            with self.lock:
                self.assign_errors.append(f"AssignProcessToJobObject(pid={proc.pid}, exe={exe}): winerr={err}")
            raise ctypes.WinError(err)

        direct_path, d_err = query_image_by_handle(h_proc)
        if not direct_path:
            proc.kill(); proc.wait()
            with self.lock:
                self.assign_errors.append(f"QueryFullProcessImageNameW(pid={proc.pid}, exe={exe}): winerr={d_err}")
            raise ctypes.WinError(d_err)
        direct_ppid, ppid_status = query_ppid_by_handle(h_proc)
        if ppid_status != 0:
            with self.lock:
                self.assign_errors.append(f"NtQueryInformationProcess(pid={proc.pid}) failed: ntstatus={ppid_status}")
        spawn_ts_ms = round((time.monotonic() - self.t0) * 1000, 2)
        with self.lock:
            self.direct_spawn_total += 1
            self.direct_spawns_by_pid.setdefault(proc.pid, []).append({
                "exe": exe, "direct_image_path": direct_path, "direct_ppid": direct_ppid, "label": label, "ts_ms": spawn_ts_ms,
            })
        try:
            resume_process_threads(proc.pid)
        except Exception as exc:
            proc.kill(); proc.wait()
            with self.lock:
                self.assign_errors.append(f"resume_process_threads(pid={proc.pid}): {exc}")
            raise

        timeout_s = timeout_ms / 1000.0 if timeout_ms > 0 else None
        if capture:
            rc, out_s, err_s, cap_err = capture_with_limit(proc, stdin_text, timeout_s)
            res = {"type": "run_result", "id": req.get("id"), "pid": proc.pid, "exit_code": rc, "stdout": out_s, "stderr": err_s}
            if cap_err:
                res["error"] = cap_err
            return res
        if wait:
            try:
                return {"type": "wait_result", "id": req.get("id"), "pid": proc.pid, "exit_code": proc.wait(timeout=timeout_s)}
            except subprocess.TimeoutExpired:
                kerr = kill_tree(proc.pid, proc)
                try: proc.wait(timeout=5)
                except subprocess.TimeoutExpired: pass
                msg = f"wait timed out after {timeout_ms}ms" + (f"; {kerr}" if kerr else "")
                return {"type": "wait_result", "id": req.get("id"), "pid": proc.pid, "exit_code": 124, "error": msg}
        self.live_procs[proc.pid] = proc
        return {"type": "spawned", "id": req.get("id"), "pid": proc.pid}

    def terminate_pid(self, pid, req_id=None):
        proc = self.live_procs.pop(pid, None)
        kerr = ""
        if proc is not None and proc.poll() is None:
            kerr = kill_tree(pid, proc)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                if proc.poll() is None:
                    kerr = (kerr + "; " if kerr else "") + f"terminate_pid(pid={pid}) timed out after 5s; process still alive"
        if kerr:
            with self.lock:
                self.iocp_errors.append(kerr)
        return {"type": "terminated", "id": req_id, "pid": pid, "exit_code": proc.returncode if proc is not None else None}

    def finish(self, drain_ms=3000):
        deadline = time.monotonic() + (drain_ms / 1000.0)
        poll_acct_err = 0
        while time.monotonic() < deadline:
            acct, qerr = self.query_accounting()
            if qerr:
                poll_acct_err = qerr
                break
            with self.lock:
                drained = self.direct_spawn_total == 0 or self.zero_seen_after_last_new
            if acct and acct["active_processes"] == 0 and drained:
                break
            self.zero_event.wait(timeout=0.05)
        time.sleep(0.15)
        acct, acct_err = self.query_accounting()
        if not k32.PostQueuedCompletionStatus(self.port, 0, COMPLETION_KEY_STOP, None):
            with self.lock:
                self.iocp_errors.append(f"PostQueuedCompletionStatus failed: winerr={ctypes.get_last_error()}")
        self.thread.join(timeout=5.0)
        thread_alive = self.thread.is_alive()

        with self.lock:
            events, direct_total = list(self.new_events), self.direct_spawn_total
            direct_by_pid = {k: list(v) for k, v in self.direct_spawns_by_pid.items()}
            exit_cnt, abn_cnt, zero_cnt = self.exit_count, self.abnormal_exit_count, self.active_zero_count
            zero_after_last_new = self.zero_seen_after_last_new
            iocp_errs, assign_errs = list(self.iocp_errors), list(self.assign_errors)
        if poll_acct_err:
            iocp_errs.append(f"QueryInformationJobObject during drain failed: winerr={poll_acct_err}")
        if acct_err:
            iocp_errs.append(f"QueryInformationJobObject failed: winerr={acct_err}")
        if thread_alive:
            iocp_errs.append("IOCP reader thread did not stop cleanly within 5s")
        if acct is None or acct["active_processes"] != 0 or (direct_total > 0 and not zero_after_last_new):
            iocp_errs.append(
                f"drain timed out after {drain_ms}ms (active_processes={acct['active_processes'] if acct else 'null'}, zero_seen_after_last_new={zero_after_last_new})"
            )

        pid_counts = {}
        for ev in events:
            pid_counts[ev["pid"]] = pid_counts.get(ev["pid"], 0) + 1
        exe_counts, pids_by_path, parent_by_pid, node_procs, unresolved, enriched = {}, {}, {}, [], [], []
        for ev in events:
            pid = ev["pid"]
            dlist = direct_by_pid.get(pid)
            can_pair = bool(dlist) and (pid_counts[pid] == 1 or ev["ts_ms"] >= dlist[0]["ts_ms"] - 5.0)
            direct = dlist.pop(0) if can_pair else None
            is_direct = direct is not None
            # Never backfill direct_image_path onto an unresolved event when the same PID appeared multiple times.
            if pid_counts[pid] > 1 and not ev["image_path"]:
                eff = ""
            else:
                eff = ev["image_path"] or (direct["direct_image_path"] if direct else "")
            ppid = ev["ppid"] or (direct["direct_ppid"] if direct else 0)
            if ppid:
                parent_by_pid[str(pid)] = ppid
            if not eff:
                unresolved.append({
                    "pid": pid, "ts_ms": ev["ts_ms"], "in_job": ev["in_job"],
                    "open_error": ev["open_error"], "query_error": ev["query_error"],
                })
            else:
                pids_by_path.setdefault(eff, []).append(pid)
            base = os.path.basename(eff).lower() if eff else "<unresolved>"
            exe_counts[base] = exe_counts.get(base, 0) + 1
            if base in ("node.exe", "node"):
                node_procs.append({"pid": pid, "ppid": ppid, "image_path": eff, "is_direct_spawn": is_direct, "label": direct["label"] if direct else ""})
            enriched.append({
                "pid": pid, "ppid": ppid, "ts_ms": ev["ts_ms"], "is_direct_spawn": is_direct,
                "label": direct["label"] if direct else "", "effective_image_path": eff,
            })

        if not k32.CloseHandle(self.port):
            iocp_errs.append(f"CloseHandle(port) failed: winerr={ctypes.get_last_error()}")
        if not k32.CloseHandle(self.job):
            iocp_errs.append(f"CloseHandle(job) failed: winerr={ctypes.get_last_error()}")

        return {
            "type": "summary", "kernel_accounting": acct, "direct_spawn_count": direct_total,
            "iocp_new_process_count": len(events), "iocp_exit_process_count": exit_cnt,
            "iocp_abnormal_exit_count": abn_cnt, "iocp_active_process_zero_count": zero_cnt,
            "zero_seen_after_last_new": zero_after_last_new, "unresolved_image_pids": unresolved,
            "distinct_executables": exe_counts,
            "pids_by_path": {k: sorted(set(v)) for k, v in pids_by_path.items()},
            "parent_by_pid": parent_by_pid, "node_processes_seen": node_procs,
            "assign_errors": assign_errs, "iocp_errors": iocp_errs, "events": enriched,
        }


def main():
    if sys.platform != "win32":
        raise SystemExit("win-job-monitor.py requires Windows")
    if ctypes.sizeof(c_void_p) != 8:
        raise SystemExit("win-job-monitor.py requires Windows x64")
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    mon = JobMonitor()
    emit({"type": "ready", "pid": os.getpid()})
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        req = json.loads(line)
        cmd = req.get("cmd")
        try:
            if cmd == "spawn":
                emit(mon.spawn_in_job(req))
            elif cmd == "terminate":
                emit(mon.terminate_pid(int(req["pid"]), req.get("id")))
            elif cmd == "live_snapshot":
                emit(mon.live_snapshot(req.get("id")))
            elif cmd == "finish":
                res = mon.finish(int(req.get("drain_ms", 3000)))
                res["id"] = req.get("id")
                emit(res)
                break
            else:
                emit({"type": "error", "id": req.get("id"), "error": f"unknown cmd: {cmd}"})
        except Exception as exc:
            emit({"type": "error", "id": req.get("id"), "error": f"{type(exc).__name__}: {exc}"})


if __name__ == "__main__":
    main()
