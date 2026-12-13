use super::*;
use std::sync::Condvar;

const ALPN: &[u8] = b"comma/test-echo/1";

/// The answers a mesh gave, by id, as the engine would queue them.
#[derive(Default)]
struct Answers {
    got: Mutex<Vec<(u64, String, String, Option<Vec<u8>>)>>,
    told: Condvar,
}

extern "C" fn complete(ctx: *mut c_void, id: u64, json: *const u8, jl: usize, e: *const u8, el: usize, b: *const u8, bl: usize, has: u8) {
    // SAFETY: the tests give the address of their `Answers`, which outlives the mesh.
    let answers = unsafe { &*(ctx as *const Answers) };
    let s = |p: *const u8, l: usize| if l == 0 { String::new() } else { String::from_utf8_lossy(unsafe { std::slice::from_raw_parts(p, l) }).into_owned() };
    let bytes = (has != 0).then(|| if bl == 0 { Vec::new() } else { unsafe { std::slice::from_raw_parts(b, bl) }.to_vec() });
    answers.got.lock().unwrap().push((id, s(json, jl), s(e, el), bytes));
    answers.told.notify_all();
}

impl Answers {
    /// The answer to `id`, once it comes: its JSON, its error, its bytes.
    fn to(&self, id: u64) -> (Value, String, Option<Vec<u8>>) {
        let mut got = self.got.lock().unwrap();
        loop {
            if let Some(i) = got.iter().position(|a| a.0 == id) {
                let (_, json, error, bytes) = got.remove(i);
                return (serde_json::from_str(&json).unwrap_or(Value::Null), error, bytes);
            }
            got = self.told.wait(got).unwrap();
        }
    }
}

/// A station on this machine that sends back what each stream brings, on no relay.
fn echo_station(runtime: &tokio::runtime::Runtime) -> (String, std::net::SocketAddr) {
    let endpoint = runtime.block_on(async {
        Endpoint::builder(Minimal).secret_key(SecretKey::from_bytes(&[7; 32])).alpns(vec![ALPN.to_vec()]).relay_mode(RelayMode::Disabled).bind().await.unwrap()
    });
    let id = hex::encode(endpoint.id().as_bytes());
    let port = endpoint.bound_sockets().iter().find(|a| a.is_ipv4()).unwrap().port();
    runtime.spawn(async move {
        while let Some(incoming) = endpoint.accept().await {
            let Ok(conn) = incoming.await else { continue };
            tokio::spawn(async move {
                while let Ok((mut send, mut recv)) = conn.accept_bi().await {
                    let bytes = recv.read_to_end(1 << 20).await.unwrap();
                    send.write_all(&bytes).await.unwrap();
                    send.finish().unwrap();
                }
            });
        }
    });
    (id, std::net::SocketAddr::from(([127, 0, 0, 1], port)))
}

#[test]
fn a_station_is_dialled_at_its_address_and_a_request_goes_both_ways_on_a_stream() {
    let station_runtime = tokio::runtime::Runtime::new().unwrap();
    let (station, at) = echo_station(&station_runtime);
    let answers = Answers::default();
    let mesh = Mesh::start(complete, &answers as *const Answers as *mut c_void).unwrap();
    let call = |id: u64, op: &str, args: Value, bytes: Option<&[u8]>| mesh.call(id, op.into(), args.to_string().as_bytes(), bytes.map(<[u8]>::to_vec));

    call(1, "mesh.bind", json!({ "relayUrls": [], "salixRelay": false }), Some(&[1; 32]));
    let (bound, error, _) = answers.to(1);
    assert_eq!(error, "");
    assert_eq!(bound["endpoint"], json!(hex::encode(SecretKey::from_bytes(&[1; 32]).public().as_bytes())));
    let endpoint = bound["id"].as_u64().unwrap();

    call(2, "mesh.connect", json!({ "id": endpoint, "addr": { "id": station, "ips": [at.to_string()] } }), Some(ALPN));
    let (connected, error, _) = answers.to(2);
    assert_eq!(error, "");
    assert_eq!(connected["remote"], json!(station));
    let conn = connected["id"].as_u64().unwrap();

    call(3, "mesh.nextVia", json!({ "id": conn, "last": null }), None);
    assert_eq!(answers.to(3).0, json!({ "via": "direct", "closed": false }));

    call(4, "mesh.openBi", json!({ "id": conn }), None);
    let stream = answers.to(4).0["id"].as_u64().unwrap();
    call(5, "mesh.write", json!({ "id": stream }), Some(b"hello"));
    assert_eq!(answers.to(5).1, "");
    call(6, "mesh.finish", json!({ "id": stream }), None);
    assert_eq!(answers.to(6).1, "");
    let mut echoed = Vec::new();
    for id in 7.. {
        call(id, "mesh.read", json!({ "id": stream }), None);
        let (json, error, bytes) = answers.to(id);
        assert_eq!(error, "");
        if json.get("end").is_some() {
            break;
        }
        echoed.extend(bytes.unwrap());
    }
    assert_eq!(echoed, b"hello");

    call(100, "mesh.close", json!({ "id": conn, "code": 0, "reason": "bye" }), None);
    assert_eq!(answers.to(100).1, "");
    call(101, "mesh.closed", json!({ "id": conn }), None);
    assert!(answers.to(101).0["reason"].is_string());
    call(102, "mesh.openBi", json!({ "id": conn }), None);
    assert_ne!(answers.to(102).1, "");
    call(103, "mesh.nextVia", json!({ "id": conn, "last": "direct" }), None);
    assert_eq!(answers.to(103).0["closed"], json!(true));

    call(104, "mesh.endpointClose", json!({ "id": endpoint }), None);
    assert_eq!(answers.to(104).1, "");
    drop(mesh);
}

#[test]
fn an_operation_on_no_handle_fails_and_is_answered() {
    let answers = Answers::default();
    let mesh = Mesh::start(complete, &answers as *const Answers as *mut c_void).unwrap();
    mesh.call(1, "mesh.openBi".into(), br#"{"id":999}"#, None);
    assert_eq!(answers.to(1).1, "no handle 999");
    mesh.call(2, "mesh.nothing".into(), b"{}", None);
    assert_eq!(answers.to(2).1, "no operation mesh.nothing");
}

#[test]
fn a_stream_stopped_is_told_to_the_station_whose_writes_then_end() {
    let station_runtime = tokio::runtime::Runtime::new().unwrap();
    let endpoint = station_runtime.block_on(async {
        Endpoint::builder(Minimal).secret_key(SecretKey::from_bytes(&[8; 32])).alpns(vec![ALPN.to_vec()]).relay_mode(RelayMode::Disabled).bind().await.unwrap()
    });
    let station = hex::encode(endpoint.id().as_bytes());
    let at = std::net::SocketAddr::from(([127, 0, 0, 1], endpoint.bound_sockets().iter().find(|a| a.is_ipv4()).unwrap().port()));
    // The station answers each stream with more than the phone reads, and says what stopped it.
    let (told, stopped) = std::sync::mpsc::channel();
    station_runtime.spawn(async move {
        let conn = endpoint.accept().await.unwrap().await.unwrap();
        let (mut send, mut recv) = conn.accept_bi().await.unwrap();
        let _ = recv.read_to_end(1 << 20).await;
        send.write_all(b"first").await.unwrap();
        let _ = told.send(send.stopped().await.ok().flatten().map(|code| code.into_inner()));
        drop(endpoint);
    });
    let answers = Answers::default();
    let mesh = Mesh::start(complete, &answers as *const Answers as *mut c_void).unwrap();
    let call = |id: u64, op: &str, args: Value, bytes: Option<&[u8]>| mesh.call(id, op.into(), args.to_string().as_bytes(), bytes.map(<[u8]>::to_vec));
    call(1, "mesh.bind", json!({ "relayUrls": [], "salixRelay": false }), Some(&[2; 32]));
    let endpoint = answers.to(1).0["id"].as_u64().unwrap();
    call(2, "mesh.connect", json!({ "id": endpoint, "addr": { "id": station, "ips": [at.to_string()] } }), Some(ALPN));
    let conn = answers.to(2).0["id"].as_u64().unwrap();
    call(3, "mesh.openBi", json!({ "id": conn }), None);
    let stream = answers.to(3).0["id"].as_u64().unwrap();
    call(4, "mesh.finish", json!({ "id": stream }), None);
    assert_eq!(answers.to(4).1, "");
    call(5, "mesh.read", json!({ "id": stream }), None);
    assert_eq!(answers.to(5).2.as_deref(), Some(&b"first"[..]));
    call(6, "mesh.stop", json!({ "id": stream, "code": 5 }), None);
    assert_eq!(answers.to(6).1, "");
    assert_eq!(stopped.recv_timeout(std::time::Duration::from_secs(10)).unwrap(), Some(5));
    drop(mesh);
}

#[cfg(target_vendor = "apple")]
#[test]
fn an_oversized_udp_datagram_does_not_spin_noq_udp() {
    let receiver = std::net::UdpSocket::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();
    let address = receiver.local_addr().unwrap();
    let state = noq_udp::UdpSocketState::new((&receiver).into()).unwrap();
    let sender = std::net::UdpSocket::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();
    sender.send_to(&[0u8; 2048], address).unwrap();

    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let worker = std::thread::spawn(move || {
        let mut buf = [0u8; 1472];
        let mut meta = [noq_udp::RecvMeta::default()];
        let res = state.recv((&receiver).into(), &mut [std::io::IoSliceMut::new(&mut buf)], &mut meta);
        let _ = done_tx.send(res);
    });
    let res = done_rx.recv_timeout(std::time::Duration::from_secs(1));
    if res.is_err() {
        // Release a regressed receive loop before failing the test.
        let _ = sender.send_to(b"ok", address);
        let _ = done_rx.recv_timeout(std::time::Duration::from_secs(1));
    }
    worker.join().unwrap();
    assert!(matches!(res, Ok(Err(e)) if e.kind() == std::io::ErrorKind::WouldBlock));
}

#[test]
fn an_oversized_udp_datagram_does_not_hang_the_endpoint() {
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
    let endpoint = runtime.block_on(async {
        Endpoint::builder(Minimal)
            .secret_key(SecretKey::from_bytes(&[9; 32]))
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(RelayMode::Disabled)
            .bind()
            .await
            .unwrap()
    });
    let v4 = std::net::SocketAddr::from(([127, 0, 0, 1], endpoint.bound_sockets().iter().find(|a| a.is_ipv4()).unwrap().port()));
    let sender = std::net::UdpSocket::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();
    // Exceeds noq's default 1472-byte receive buffer and triggers MSG_TRUNC in recv_single on Apple.
    sender.send_to(&[0u8; 2048], v4).unwrap();
    // Give EndpointDriver a moment to wake on the datagram before requesting close.
    std::thread::sleep(std::time::Duration::from_millis(50));
    let (closed_tx, closed_rx) = std::sync::mpsc::channel();
    runtime.spawn(async move {
        endpoint.close().await;
        let _ = closed_tx.send(());
    });
    let closed = closed_rx.recv_timeout(std::time::Duration::from_secs(2));
    if closed.is_err() {
        // Release a regressed recv_single loop so runtime shutdown does not hang.
        let _ = sender.send_to(b"ok", v4);
        let _ = closed_rx.recv_timeout(std::time::Duration::from_secs(2));
    }
    runtime.shutdown_background();
    assert!(closed.is_ok(), "endpoint.close() hung after receiving an oversized UDP datagram");
}

#[test]
fn lookup_bind_and_teardown_close_cleanly() {
    let answers = Answers::default();
    let mesh = Mesh::start(complete, &answers as *const Answers as *mut c_void).unwrap();
    let call = |id: u64, op: &str, args: Value, bytes: Option<&[u8]>| mesh.call(id, op.into(), args.to_string().as_bytes(), bytes.map(<[u8]>::to_vec));

    call(1, "mesh.bind", json!({ "relayUrls": ["https://127.0.0.1:1"], "salixRelay": false, "lookup": true }), Some(&[11; 32]));
    let (bound, error, _) = answers.to(1);
    assert_eq!(error, "");
    let ep1 = bound["id"].as_u64().unwrap();

    call(2, "mesh.endpointClose", json!({ "id": ep1 }), None);
    assert_eq!(answers.to(2).1, "");

    // Rebind on the same mesh and stop via Drop without explicit endpointClose: must not hang.
    call(3, "mesh.bind", json!({ "relayUrls": ["https://127.0.0.1:1"], "salixRelay": false, "lookup": true }), Some(&[12; 32]));
    assert_eq!(answers.to(3).1, "");
    drop(mesh);
}

#[test]
fn comma_mesh_stop_waits_for_in_flight_callback_and_blocks_later_ones() {
    struct Barrier {
        entered: (Mutex<bool>, Condvar),
        release: (Mutex<bool>, Condvar),
        finished: AtomicBool,
        calls: AtomicU64,
    }
    extern "C" fn held_complete(ctx: *mut c_void, _id: u64, _j: *const u8, _jl: usize, _e: *const u8, _el: usize, _b: *const u8, _bl: usize, _has: u8) {
        let b = unsafe { &*(ctx as *const Barrier) };
        b.calls.fetch_add(1, Ordering::SeqCst);
        {
            let mut g = b.entered.0.lock().unwrap();
            *g = true;
            b.entered.1.notify_all();
        }
        let mut r = b.release.0.lock().unwrap();
        while !*r {
            r = b.release.1.wait(r).unwrap();
        }
        b.finished.store(true, Ordering::SeqCst);
    }

    let barrier = Arc::new(Barrier {
        entered: (Mutex::new(false), Condvar::new()),
        release: (Mutex::new(false), Condvar::new()),
        finished: AtomicBool::new(false),
        calls: AtomicU64::new(0),
    });
    let mesh = unsafe { comma_mesh_start(held_complete, Arc::as_ptr(&barrier) as *mut c_void) };
    assert!(!mesh.is_null());

    let args = br#"{"relayUrls":[],"salixRelay":false}"#;
    let key = [15u8; 32];
    let op = std::ffi::CString::new("mesh.bind").unwrap();
    unsafe { comma_mesh_call(mesh, 1, op.as_ptr(), args.as_ptr(), args.len(), key.as_ptr(), key.len(), 1) };

    // Wait for callback to enter.
    {
        let mut g = barrier.entered.0.lock().unwrap();
        while !*g {
            let (ng, res) = barrier.entered.1.wait_timeout(g, std::time::Duration::from_secs(5)).unwrap();
            assert!(!res.timed_out(), "callback did not enter");
            g = ng;
        }
    }

    let (stopped_tx, stopped_rx) = std::sync::mpsc::channel();
    let mesh_addr = mesh as usize;
    let stopper = std::thread::spawn(move || {
        unsafe { comma_mesh_stop(mesh_addr as *mut Mesh) };
        let _ = stopped_tx.send(());
    });

    // `comma_mesh_stop` must NOT return while the callback is still running.
    assert!(stopped_rx.recv_timeout(std::time::Duration::from_millis(300)).is_err(), "comma_mesh_stop returned while callback was held");
    assert!(!barrier.finished.load(Ordering::SeqCst));

    // Release the callback: stop must now return promptly after the callback exits.
    {
        let mut r = barrier.release.0.lock().unwrap();
        *r = true;
        barrier.release.1.notify_all();
    }
    stopped_rx.recv_timeout(std::time::Duration::from_secs(5)).expect("comma_mesh_stop did not return after callback exited");
    stopper.join().unwrap();
    assert!(barrier.finished.load(Ordering::SeqCst));
    assert_eq!(barrier.calls.load(Ordering::SeqCst), 1);
}

#[cfg(feature = "lookup")]
#[test]
fn mdns_lookup_discovers_local_station_without_ips() {
    let station_runtime = tokio::runtime::Runtime::new().unwrap();
    let probe = station_runtime.block_on(async {
        Endpoint::builder(Minimal)
            .secret_key(SecretKey::from_bytes(&[13; 32]))
            .alpns(vec![ALPN.to_vec()])
            .relay_mode(RelayMode::Disabled)
            .address_lookup(iroh_mdns_address_lookup::MdnsAddressLookup::builder().service_name(MDNS_SERVICE))
            .bind()
            .await
            .ok()
    });
    let Some(station_ep) = probe else {
        // Host/CI without multicast: lookup_bind_and_teardown_close_cleanly already verifies safe degradation.
        return;
    };
    let station = hex::encode(station_ep.id().as_bytes());
    station_runtime.spawn(async move {
        while let Some(incoming) = station_ep.accept().await {
            let Ok(conn) = incoming.await else { continue };
            tokio::spawn(async move {
                while let Ok((mut send, mut recv)) = conn.accept_bi().await {
                    let bytes = recv.read_to_end(1 << 20).await.unwrap();
                    send.write_all(&bytes).await.unwrap();
                    send.finish().unwrap();
                }
            });
        }
    });

    let answers = Answers::default();
    let mesh = Mesh::start(complete, &answers as *const Answers as *mut c_void).unwrap();
    let call = |id: u64, op: &str, args: Value, bytes: Option<&[u8]>| mesh.call(id, op.into(), args.to_string().as_bytes(), bytes.map(<[u8]>::to_vec));

    call(1, "mesh.bind", json!({ "relayUrls": ["https://127.0.0.1:1"], "salixRelay": false, "lookup": true }), Some(&[14; 32]));
    let (bound, error, _) = answers.to(1);
    assert_eq!(error, "");
    let ep = bound["id"].as_u64().unwrap();

    // No ips, no relays, no salix: only mDNS can locate the station.
    call(2, "mesh.connect", json!({ "id": ep, "addr": { "id": station } }), Some(ALPN));
    let (connected, error, _) = answers.to(2);
    assert_eq!(error, "");
    assert_eq!(connected["remote"], json!(station));
    let conn = connected["id"].as_u64().unwrap();

    call(3, "mesh.nextVia", json!({ "id": conn, "last": null }), None);
    assert_eq!(answers.to(3).0, json!({ "via": "direct", "closed": false }));

    call(4, "mesh.close", json!({ "id": conn, "code": 0, "reason": "bye" }), None);
    assert_eq!(answers.to(4).1, "");
    call(5, "mesh.endpointClose", json!({ "id": ep }), None);
    assert_eq!(answers.to(5).1, "");
    drop(mesh);
}
