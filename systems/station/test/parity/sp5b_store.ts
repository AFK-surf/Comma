import assert from "node:assert/strict";
import { Store } from "../../src/store/store.ts";

const [, , mode, path, cwd] = process.argv;
const store = Store.open(path!);
try {
  const db = store.db;
  assert.equal(db.prepare("PRAGMA user_version").get()?.user_version, 12);
  if (mode === "pending" || mode === "drained") {
    assert.equal(db.prepare("PRAGMA integrity_check").get()?.integrity_check,"ok");
    const count = mode === "pending" ? 2 : 0;
    for (const table of ["task_arrivals","task_arrival_slots"]) {
      assert.equal(db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get()?.n,count);
    }
    assert.equal(db.prepare("SELECT COALESCE(SUM(pending_count),0) AS n FROM task_arrival_counts").get()?.n,count);
    for (const row of db.prepare("SELECT attachments FROM entries WHERE attachments IS NOT NULL").all()) {
      for (const file of JSON.parse(String(row.attachments))) {
        assert.equal(typeof file.path,"string");
        assert.equal(typeof file.name,"string");
        assert.equal(typeof file.size,"number");
      }
    }
    console.log("Node Store", mode, "v12 integrity_check=ok");
  } else if (mode === "seed") {
    db.exec(`
      INSERT INTO threads(id,surface,channel,thread_ts,created_at) VALUES(1,'task','TASK','1234567890.000000',1);
      INSERT INTO tasks_elsewhere(thread,station,task,fetched,answered) VALUES(1,'salix:sp5b','legacy',9,1);
      INSERT INTO thread_sessions(thread,session,connect,joined_at) VALUES(1,'legacy-session','task',1);
      INSERT INTO task_session_slots(thread,slot,session,is_primary,answered) VALUES(1,'lead','legacy-session',1,1);
      INSERT INTO entries(thread,n,kind,ts,author_kind,author,text,at) VALUES(1,1,'message','9.000000','person','lin@example.com','legacy',1);
      INSERT INTO deliveries(thread,n,session) VALUES(1,1,'legacy-session');
    `);
    db.prepare("INSERT INTO sessions(key,connect,scope,runtime,profile,workspace,token,created_at,last_active_at) VALUES('legacy-session','task','thread','claude','default',?,'legacy-token',1,1)").run(cwd!);
  } else {
    assert.equal(store.lastDeliveredSeq(1,"legacy-session"),9);
    assert.equal(store.taskSlotOf(1,"legacy-session")?.answered,9);
    assert.equal(db.prepare("SELECT text FROM entries WHERE thread=1 AND ts='11.000000'").get()?.text,"reply legacy");
    assert.equal(db.prepare("SELECT declared FROM turns WHERE session_key='legacy-session'").get()?.declared,"all_done");
    assert.equal(db.prepare("SELECT count(*) AS n FROM turns WHERE session_key='legacy-session'").get()?.n,1);
    // task_posts belongs to the receiving station. Our outgoing ACK does not create a hosted post.
    assert.equal(db.prepare("SELECT thread,station,session,key,n FROM task_posts").all().length,0);
    assert.equal(db.prepare("PRAGMA integrity_check").get()?.integrity_check,"ok");
    console.log("Node Store version=12 integrity_check=ok");
  }
} finally {
  store.close();
}
