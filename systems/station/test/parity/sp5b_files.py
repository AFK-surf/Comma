"""Attachment scenarios for the SP5b loopback harness."""
import base64
import json
import os
from pathlib import Path


def exercise(tmp, sql, rpc, recv, respond, store, wait_for):
    def part(offset):
        m = recv()
        assert m["method"] == "task.file" and m["params"]["offset"] == offset, m
        assert m["params"]["index"] == 3 and m["params"]["id"] == "file-id"
        return m

    for task in ("attach", "resuming", "deleted"):
        binary = bytes(range(256)) * (1600 if task == "resuming" else 1400)
        rpc("invite", task, start=dict(runtime="claude", workspace=str(tmp)))
        files = [dict(index=0, name="zero", size=0), dict(index=3, name="资料.bin", size=len(binary))]
        messages = [dict(seq=1, text=task, files=files, id="file-id"), dict(seq=2, text="following")]
        assert rpc("put", task, through=2, messages=messages)["through"] == 2
        m = part(0)
        # Retry the same page while the first chunk is outstanding.
        assert rpc("put", task, through=2, messages=messages)["through"] == 2
        tid = sql.execute("SELECT thread FROM tasks_elsewhere WHERE task=?", (task,)).fetchone()[0]
        cache = tmp / "data/task-files" / str(tid)
        assert rpc("status", task, all=True)["pending"] == 2
        assert rpc("status", task)["pending"] == 2
        assert not sql.execute("SELECT n FROM entries WHERE thread=?", (tid,)).fetchall()
        store("pending")
        if task == "deleted":
            respond(m, dict(missing="deleted"))
        else:
            for offset in (0, 262144):
                if offset:
                    m = part(offset)
                    if task == "resuming":
                        respond(None, None)
                        m = part(offset)
                respond(m, dict(offset=offset, size=len(binary),
                                      data=base64.b64encode(binary[offset:offset+262144]).decode()))
        post = recv()
        assert post["method"] == "task.post", post
        p = post["params"]
        assert p["text"] == "reply " + task, p
        if task == "attach":
            assert p["files"] == [dict(index=0, name="result.bin", size=len(binary))]
            (tmp / "result.bin").unlink()
            def read(offset):
                return rpc("posted_file", task, key=p["key"], index=0, offset=offset)
            assert rpc("posted_file", task, key=p["key"], index=1) == dict(missing="no such file")
            assert rpc("posted_file", task, key=p["key"], index=-1) == dict(missing="no such post")
            assert rpc("posted_file", "other", key=p["key"], index=0) == dict(missing="no such post")
            chunks = [read(i) for i in (0, 262144)]
            assert b"".join(base64.b64decode(c["data"]) for c in chunks) == binary
            assert read(len(binary))["data"] == ""
        respond(post, dict(seq=11))
        if task == "attach":
            assert read(0) == dict(missing="no such post")
        wait_for(lambda: sql.execute("SELECT count(*) FROM entries WHERE thread=? AND author_kind!='agent'", (tid,)).fetchone()[0] == 2)
        entries = sql.execute("SELECT text,attachments FROM entries WHERE thread=? ORDER BY n LIMIT 2", (tid,)).fetchall()
        assert entries[0][0].startswith(task) and entries[1][0] == "following", entries
        if task == "deleted":
            assert "deleted" in entries[0][0][7:]
        for a in json.loads(entries[0][1]):
            path = Path(a["path"])
            assert path.parent == cache
            assert path.read_bytes() == (tmp / "uploads" / path.name).read_bytes() == (binary if a["size"] else b"")
            if os.name != "nt":
                assert path.stat().st_mode & 0o777 == 0o444
        assert len(json.loads(entries[0][1])) == (1 if task == "deleted" else 2)
        wait_for(lambda: sql.execute("SELECT COUNT(*) FROM turns WHERE ended_at IS NULL").fetchone()[0] == 0)
        received = tmp / "received"
        wait_for(lambda: received.read_text().count("following") == ("attach", "resuming", "deleted").index(task)+1)
        prompts = received.read_text()
        assert prompts.rindex(task) < prompts.rindex("following")
        assert "uploads/task-1-0-zero" in prompts
        store("drained")
        print("PASS", task, flush=True)


def lifecycle(probe, tmp, sql, conn, rpc, recv, wait_for):
    def answer(m, **result):
        conn.send_json(dict(type="response", id=m["id"], result=result))

    def access(level, rid):
        conn.send_json(dict(type="request", id=rid, method="device_access", params=dict(access=level)))
        # recv_json automatically acknowledges task.hello. Read raw frames
        # here to observe both metadata and the hello on the original socket.
        metadata = replied = False
        hello = level != "full"
        while not (replied and hello):
            kind, raw = conn.inbox.get(timeout=8)
            assert kind == "text", kind
            m = json.loads(raw)
            if m["type"] == "metadata":
                caps = m["capabilities"]
                if caps["access"] == level:
                    assert (caps.get("tasks") == 2) == (level == "full")
                    metadata = True
            elif m.get("method") == "task.hello":
                assert metadata and not hello, m
                answer(m, ok=True)
                hello = True
            elif m["type"] != "heartbeat":
                assert metadata and m["id"] == rid and m["result"]["access"] == level, m
                replied = True

    def start(task, seq=1):
        rpc("invite", task, start=dict(runtime="claude", workspace=str(tmp)))
        assert rpc("status", task)["pending"] == 0
        rpc("put", task, through=seq, messages=[dict(seq=seq, id=task, text="resuming",
            files=[dict(index=0, name=task+".bin", size=1)])])
        return download(task, seq)

    def download(task, seq=1):
        req = recv()
        assert req["method"] == "task.file" and req["params"]["task"] == task, req
        assert req["params"]["seq"] == seq
        return req

    def finish(req):
        answer(req, data="YQ==", size=1, offset=0)
        post = recv()
        assert post["method"] == "task.post" and post["params"]["task"] == req["params"]["task"], post
        assert post["params"]["answered_through_seq"] == req["params"]["seq"]
        answer(post, seq=11)
        wait_for(lambda: not sql.execute("SELECT 1 FROM turns WHERE ended_at IS NULL").fetchall())

    if probe == "leave":
        start_args = dict(runtime="claude", workspace=str(tmp))
        lead = rpc("invite", "pair", start=start_args)["session"]
        helper = dict(join=True, slot="helper", start=start_args)
        retired = rpc("invite", "pair", **helper)["session"]
        rpc("put", "pair", through=1, messages=[dict(seq=1, text="resuming",
            deliver_to_slots=["lead","helper"], files=[dict(index=0,name="pair.bin",size=1)])])
        pending = download("pair")
        rpc("leave", "pair", slot="helper", session=retired)
        fresh = rpc("invite", "pair", **helper)["session"]
        assert fresh != retired
        answer(pending, data="YQ==", size=1, offset=0)
        replies = set()
        for seq in (2, 3):
            post = recv()
            assert post["method"] == "task.post" and post["params"]["answered_through_seq"] == 1, post
            replies.add(post["params"]["session"])
            answer(post, seq=seq)
        assert replies == {fresh, lead}
        wait_for(lambda: not sql.execute("SELECT 1 FROM turns WHERE ended_at IS NULL").fetchall())
        rpc("leave", "pair")
        print("PASS partial leave and same-name re-invite during download")
        old = start("departed")
        rpc("leave", "departed")
        answer(old, data="YQ==", size=1, offset=0)
        for table in ("task_arrivals", "task_arrival_slots", "task_arrival_counts"):
            assert not sql.execute(f"SELECT 1 FROM {table}").fetchall(), table
        finish(start("departed", 2))
        assert not sql.execute("SELECT 1 FROM entries JOIN tasks_elsewhere ON entries.thread=tasks_elsewhere.thread WHERE task='departed' AND ts='1.000000'").fetchall()
        assert sql.execute("SELECT COUNT(*) FROM turns JOIN pion_turn_sessions USING(session_key) WHERE task='departed'").fetchone()[0] == 1
    else:
        access("full", "grant")
        finish(start("cold"))
        old = start("paused")
        access("read", "restrict")
        answer(old, data="YQ==", size=1, offset=0)
        access("full", "restore")
        finish(download("paused"))
        finish(start("fresh"))
    print("PASS", probe)
