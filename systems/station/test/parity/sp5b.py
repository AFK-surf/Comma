"""Run against a built host_main with Node 24 and the Station dependencies installed."""
import json
import os
from pathlib import Path
import shlex
import sqlite3
import subprocess
import sys
import tempfile
import time
import uuid

from connector_s3b_instances import FakeSalixServer, PionRunHarness, build_desktop_instance_json, write_atomic_json

HERE = Path(__file__).resolve().parent


def wait_for(check):
    deadline = time.monotonic() + 10
    while not check():
        assert time.monotonic() < deadline, check
        time.sleep(.02)


def gone(pid):
    assert pid > 0
    if os.name == "nt":
        import ctypes
        k = ctypes.WinDLL("kernel32", use_last_error=True)
        k.OpenProcess.restype = ctypes.c_void_p
        h = k.OpenProcess(0x100000, False, pid)
        if not h:
            return ctypes.get_last_error() == 87
        try:
            return k.WaitForSingleObject(ctypes.c_void_p(h), 0) == 0
        finally:
            k.CloseHandle(ctypes.c_void_p(h))
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True


def run(tmp, probe=None):
    data = tmp / "data"
    db = data / "station.db"
    driver = HERE / "sp5b_agent.py"
    if os.name == "nt":
        wrapper = tmp / "driver.cmd"
        wrapper.write_bytes(f'@echo off\r\n"{sys.executable}" -u "{driver}" %*\r\nexit /b %ERRORLEVEL%\r\n'.encode())
    else:
        wrapper = tmp / "driver.sh"
        wrapper.write_text("#!/bin/sh\nexec " + shlex.join([sys.executable, "-u", str(driver)]) + ' "$@"\n')
        wrapper.chmod(0o700)
    os.environ["COMMA_STATION_TEST_CLAUDE_BIN"] = str(wrapper)
    os.environ["COMMA_STATION_TEST_CODEX_BIN"] = str(wrapper)
    srv = FakeSalixServer()
    harness = PionRunHarness(str(Path(sys.argv[1]).resolve()), data, tmp / "app")
    store = lambda mode: subprocess.run(["node", HERE / "sp5b_store.ts", mode, db, tmp], check=True)
    attachments = probe is not None
    if not attachments:
        store("seed")
    sql = sqlite3.connect(db, isolation_level=None)
    def connect():
        c = srv.wait_conn()
        meta = c.recv_json()
        assert meta["type"] == "metadata"
        if probe == "access":
            assert meta["capabilities"]["access"] == "off", meta
        c.send_json(dict(type="connected", connector_run_id=str(uuid.uuid4()), owner_user_id="test-owner", binary_streams=False))
        return c

    inbox = []
    def recv():
        if inbox:
            return inbox.pop(0)
        return conn.recv_json(skip_types=("heartbeat", "metadata"))

    def rpc(method, task, expected_error=None, **params):
        rid = str(uuid.uuid4())
        conn.send_json(dict(type="request", id=rid, method="task." + method, params=dict(task=task, **params)))
        rep = recv()
        while attachments and rep.get("method") == "task.file":
            inbox.append(rep)
            rep = conn.recv_json(skip_types=("heartbeat", "metadata"))
        if expected_error:
            assert rep["id"] == rid and expected_error in str(rep.get("error")), rep
            return
        assert rep["id"] == rid and rep["type"] == "response", rep
        return rep["result"]

    def put(task, invite=True):
        if invite:
            rpc("invite", task, start=dict(runtime="codex" if task == "second" else "claude", workspace=str(tmp)))
        start = time.monotonic()
        rpc("put", task, through=10, messages=[dict(seq=10, text=task, author=dict(kind="person", id="u"), at=100)])
        ms = (time.monotonic() - start) * 1000
        print(task, "put ms", round(ms, 2))
        assert ms < 200

    accepted = {}

    def post(task):
        msg = recv()
        print("post", msg)
        assert msg["method"] == "task.post"
        p = msg["params"]
        assert p["task"] == task and uuid.UUID(p["key"]).version == 4
        if task == "milestone":
            assert p["milestones"] and not p["text"] and "answered_through_seq" not in p
        else:
            assert p["answered_through_seq"] == (9 if task == "legacy" else 10)
            assert p["text"] == "reply " + task
        assert accepted.setdefault(p["key"], p) == p
        return msg

    def ack(msg, seq=11):
        conn.send_json(dict(type="response", id=msg["id"], result=dict(seq=seq)))

    def completed(n):
        wait_for(lambda: sql.execute("SELECT count(*) FROM turns WHERE outcome='completed' AND declared='all_done'").fetchone()[0] == n)

    try:
        if probe == "access":
            (data / "config.json").write_text(json.dumps({"tools": {"access": "off", "computer": True}}))
        harness.start()
        cfg = build_desktop_instance_json("sp5b", srv.url, "fixture", str(tmp), str(tmp / "index"), device=probe == "access")
        write_atomic_json(data / "connector/instances/sp5b.json", cfg)
        conn = connect()
        if probe == "profiles":
            share = dict(borrowed=True, host="salix:sp5b")
            custom = tmp / "custom"
            custom.mkdir()
            marker = custom / "keep"
            marker.write_text("existing")
            profiles = [
                dict(id="personal-codex", runtime="codex", home="homes/p-codex", models=["openai/gpt-5.4"], share=share),
                dict(id="disabled", runtime="claude", home="homes/off", disabled=True, share=share),
                dict(id="spent", runtime="claude", home="homes/spent", share=share),
                dict(id="work-claude", runtime="claude", home=str(custom), model="claude-opus-4-6",
                     models=["claude-opus-4-6"], share=share)]
            write_atomic_json(data / "config.json", json.dumps(dict(profiles=profiles)))
            rpc("invite", "bad", start=dict(model="missing"), expected_error="no profile has missing enabled")
            rpc("invite", "bad", start=dict(effort="minimal"), expected_error="effort must be one of")
            assert not sql.execute("SELECT 1 FROM tasks_elsewhere WHERE task='bad'").fetchall()
            assert not sql.execute("SELECT 1 FROM sessions").fetchall()
            quota = dict(state="ok", windows=[dict(usedPercent=100.0, resetsAt=None)])
            sql.execute("INSERT INTO profile_status(profile,quota_json) VALUES('spent',?)", (json.dumps(quota),))
            no_model = rpc("invite", "no-model", start=dict(runtime="codex"))["session"]
            assert sql.execute("SELECT typeof(model) FROM sessions WHERE key=?", (no_model,)).fetchone() == ("null",)
            rpc("invite", "no-model", start=dict(model="different"), expected_error="bound to model default")
            print("PASS no default model stored as SQL NULL")
            start = dict(workspace=str(tmp), effort="high")
            old = rpc("invite", "second", start=start)["session"]
            def selected(key):
                return sql.execute("SELECT runtime,profile,profile_pinned,model,effort FROM sessions WHERE key=?", (key,)).fetchone()
            assert selected(old) == ("claude", "work-claude", 0, "claude-opus-4-6", "high")
            print("PASS healthy profile ahead of disabled and exhausted profiles")
            rpc("put", "second", through=1, messages=[dict(seq=1,text="profile-block",author=dict(kind="person",id="u"),at=1)])
            blocked = tmp / "blocked"
            wait_for(lambda: blocked.exists() and blocked.read_text().isdigit())
            pid = int(blocked.read_text())
            rpc("invite", "second", start=dict(runtime="codex"), expected_error="slot_config_conflict")
            rpc("invite", "second", replace=True, start=dict(model="missing"), expected_error="no profile has")
            assert not gone(pid)
            fresh = rpc("invite", "second", replace=True, start=dict(workspace=str(tmp),runtime="codex",
                        profile="personal-codex", model="gpt-5.4",effort="medium"))["session"]
            wait_for(lambda: gone(pid))
            assert fresh != old and marker.read_text() == "existing"
            assert selected(fresh) == ("codex", "personal-codex", 1, "gpt-5.4", "medium")
            for _ in range(2):
                retry = rpc("invite", "second", replace=False, start=dict(runtime="codex", model="gpt-5.4"))
                assert retry["session"] == fresh and selected(fresh)[3] == "gpt-5.4"
            put("second", False)
            msg = post("second")
            assert msg["params"]["session"] == fresh
            print("PASS idempotent gpt-5.4 invites and openai/gpt-5.4 launch")
            # Save the last committed DB image before the ACK. The host keeps the accepted key.
            with sqlite3.connect(":memory:") as snapshot:
                sql.backup(snapshot)
                ack(msg)
                completed(1)
                assert harness.stop_with_op() == 0
                snapshot.backup(sql)
            assert sql.execute("SELECT answered FROM task_session_slots WHERE session=?", (fresh,)).fetchone()[0] < 10
            harness = PionRunHarness(str(Path(sys.argv[1]).resolve()), data, tmp / "app")
            harness.start()
            conn = connect()
            for _ in range(2):
                rpc("put", "second", through=11, answered_by_slot=dict(lead=10), messages=[
                    dict(seq=10,text="second",author=dict(kind="person",id="u"),at=100),
                    dict(seq=11,text=msg["params"]["text"],author=dict(kind="agent",id=fresh),at=101,deliver_to_slots=[])])
            assert rpc("status", "second")["pending"] == 0
            assert harness.stop_with_op() == 0
            assert sql.execute("SELECT answered FROM task_session_slots WHERE session=?", (fresh,)).fetchone() == (10,)
            assert sql.execute("SELECT COUNT(*) FROM turns WHERE session_key=?", (fresh,)).fetchone() == (1,)
            assert sql.execute("SELECT COUNT(*) FROM entries WHERE text='reply second'").fetchone() == (1,)
            store("drained")
            print("PASS profiles, live replacement, pre-ACK snapshot and host reconciliation")
            return
        if probe in ("access", "leave"):
            from sp5b_files import lifecycle
            lifecycle(probe, tmp, sql, conn, rpc, recv, wait_for)
            assert harness.stop_with_op() == 0
            return
        if attachments:
            from sp5b_files import exercise
            def respond(message, result):
                nonlocal conn, harness
                if message is not None:
                    conn.send_json(dict(type="response", id=message["id"], result=result))
                    return
                conn.drop()
                assert harness.stop_with_op() == 0
                harness = PionRunHarness(str(Path(sys.argv[1]).resolve()), data, tmp / "app")
                harness.start()
                conn = connect()
            exercise(tmp, sql, rpc, recv, respond, store, wait_for)
            assert harness.stop_with_op() == 0
            return
        first = post("legacy")
        conn.drop()
        conn = connect()
        retry = post("legacy")
        assert first["id"] != retry["id"] and first["params"] == retry["params"]
        assert len(accepted) == 1
        # Simulate a late old response on the new socket.
        ack(first, 999)
        put("second")
        second = post("second")
        assert first["params"]["session"] != second["params"]["session"]
        # Salix can deliver the agent echo with a display name before the ACK.
        rpc("put", "second", through=11, messages=[dict(seq=11, text="reply second",
            author=dict(kind="agent", id="display-name"), at=101, deliver_to_slots=[])])
        ack(second)
        completed(1)
        assert sql.execute("SELECT e.author,m.author_session FROM entries e "
                           "JOIN pion_turn_entry_meta m USING(thread,n) WHERE e.text='reply second'").fetchall() == [
                               ("display-name", second["params"]["session"])]
        assert sql.execute("SELECT running FROM sessions WHERE key='legacy-session'").fetchone() == (1,)
        ack(retry)
        completed(2)
        put("silent")
        completed(3)
        put("silent", False)
        put("milestone")
        ack(post("milestone"))
        completed(4)
        assert sql.execute("SELECT count(*) FROM turns").fetchone() == (4,)
        sid = (tmp / "claude-id").read_text()
        assert sql.execute("SELECT runtime_session_id FROM sessions s JOIN pion_turn_sessions p "
                           "ON p.session_key=s.key WHERE p.task='silent'").fetchone() == (sid,)
        rpc("put", "silent", through=12, messages=[dict(seq=12, text="resume-check",
            author=dict(kind="person", id="u"), at=102)])
        completed(5)
        assert (tmp / "resumed").read_text() == sid
        for case in ("leave", "shutdown"):
            put(case)
            marker = tmp / case
            wait_for(lambda: marker.exists() and len(marker.read_text().split()) == 2)
            pids = list(map(int, marker.read_text().split()))
            if case == "leave":
                rpc("leave", case)
            else:
                assert harness.stop_with_op() == 0
            wait_for(lambda: all(gone(pid) for pid in pids))
        store("read")
        before = sql.execute("SELECT count(*) FROM turns").fetchone()
        harness = PionRunHarness(str(Path(sys.argv[1]).resolve()), data, tmp / "app")
        harness.start()
        conn = connect()
        rpc("status", "legacy")
        assert sql.execute("SELECT count(*) FROM turns").fetchone() == before
        crashes = [("recover", "starting"), ("interrupted", "running")]
        for task, phase in crashes:
            rpc("invite", task, start=dict(runtime="claude", workspace=str(tmp)))
            rpc("put", task, through=10, auto_run=False,
                messages=[dict(seq=10, text=task, author=dict(kind="person", id="u"), at=100)])
        assert harness.stop_with_op() == 0
        # Snapshot the durable claim on either side of mark_turn_started.
        for task, phase in crashes:
            key, = sql.execute("SELECT session_key FROM pion_turn_sessions WHERE task=?", (task,)).fetchone()
            sql.execute("UPDATE sessions SET running=1 WHERE key=?", (key,))
            sql.execute("UPDATE pion_turn_sessions SET state='running', turn_phase=?, generation=7, "
                        "owner_token=? WHERE session_key=?", (phase, phase, key))
            sql.execute("UPDATE pion_turn_delivery_meta SET auto_run=1,in_flight_gen=7 WHERE session_key=?", (key,))
            sql.execute("INSERT INTO turns(id,session_key,kind,started_at) VALUES(?,?,'turn',1)", (phase, key))
        harness = PionRunHarness(str(Path(sys.argv[1]).resolve()), data, tmp / "app")
        harness.start()
        conn = connect()
        ack(post("recover"))
        completed(6)
        assert harness.stop_with_op() == 0
        assert sql.execute("SELECT count(*) FROM turns WHERE id IN ('starting','running') "
                           "AND outcome='aborted' AND ended_at IS NOT NULL").fetchone() == (2,)
        assert sql.execute("SELECT count(*) FROM turns").fetchone()[0] == before[0] + 3
        assert not sql.execute("SELECT 1 FROM sessions WHERE running=1").fetchall()
        store("read")
        # Start with full device access. A downgrade must reap the active tree.
        (data / "config.json").write_text(json.dumps({"tools": {"access": "full"}}))
        cfg = build_desktop_instance_json("sp5b", srv.url, "fixture", str(tmp), str(tmp / "index"), device=True)
        write_atomic_json(data / "connector/instances/sp5b.json", cfg)
        harness = PionRunHarness(str(Path(sys.argv[1]).resolve()), data, tmp / "app")
        harness.start()
        conn = connect()
        put("downgrade")
        marker = tmp / "downgrade"
        wait_for(lambda: marker.exists() and len(marker.read_text().split()) == 2)
        pids = list(map(int, marker.read_text().split()))
        conn.send_json(dict(type="request", id="restrict", method="device_access", params=dict(access="read")))
        rep = recv()
        assert rep["id"] == "restrict" and rep["result"]["access"] == "read", rep
        wait_for(lambda: all(gone(pid) for pid in pids))
        assert harness.stop_with_op() == 0
        assert sql.execute("SELECT outcome FROM turns t JOIN pion_turn_sessions p USING(session_key) "
                           "WHERE p.task='downgrade'").fetchone() == ("aborted",)
        store("read")
        print("PASS Chinese reason, Claude resume, echo before ACK, device downgrade")
        print("PASS concurrent MCP, auth, body limit, lost ACK, leave, shutdown, restart, starting/running")
    except Exception:
        print("exit", harness.proc.poll(), list(tmp.iterdir()))
        harness.close()
        print(harness.proc.communicate(timeout=3))
        if (tmp / "driver-error").exists():
            print((tmp / "driver-error").read_text())
        print(sql.execute("SELECT session_key,outcome,declared FROM turns").fetchall())
        raise
    finally:
        harness.close()
        sql.close()
        srv.close()


if __name__ == "__main__":
    for probe in (("files", "leave", "access") if "--attachments" in sys.argv else (None, "profiles")):
        with tempfile.TemporaryDirectory(prefix="sp5b-") as temp:
            run(Path(temp), probe)
