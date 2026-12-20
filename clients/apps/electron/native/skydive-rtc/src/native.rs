use super::*;

fn servers(bytes: &[u8]) -> Result<Vec<RTCIceServer>> {
    let input: Vec<serde_json::Value> = serde_json::from_slice(bytes)?;
    anyhow::ensure!(input.len() <= 16, "too many servers");
    input
        .into_iter()
        .map(|item| {
            let urls = match &item["urls"] {
                serde_json::Value::String(one) => vec![one.clone()],
                values => serde_json::from_value(values.clone())?,
            };
            anyhow::ensure!(!urls.is_empty() && urls.len() <= 16, "invalid URL count");
            let server = RTCIceServer {
                urls,
                username: item["username"].as_str().unwrap_or_default().to_owned(),
                credential: item["credential"].as_str().unwrap_or_default().to_owned(),
            };
            server.urls()?;
            Ok(server)
        })
        .collect()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_set_ice_servers(
    h: *mut RtcSession,
    json: *const c_char,
) -> i32 {
    if h.is_null() || json.is_null() {
        return -1;
    }
    let session = unsafe { &mut *h };
    if session.pc.is_some() {
        return -1;
    }
    let Ok(parsed) = servers(unsafe { CStr::from_ptr(json) }.to_bytes()) else {
        return -2;
    };
    session.ice_servers = parsed;
    0
}

/// High bits: last written submission. Low bits: number of successful samples.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_written_video_stats(h: *mut RtcSession) -> u64 {
    unsafe { h.as_ref() }.map_or(0, |s| s.feedback.written.load(Ordering::Acquire))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_ice_state(h: *mut RtcSession) -> i32 {
    unsafe { h.as_ref() }.map_or(0, |s| s.ice_state.load(Ordering::Acquire) as i32)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_take_feedback(
    h: *mut RtcSession,
    force: *mut i32,
    rate: *mut u32,
) -> i32 {
    if h.is_null() || force.is_null() || rate.is_null() {
        return -1;
    }
    let fb = unsafe { &(*h).feedback };
    unsafe {
        *force = fb.force.swap(false, Ordering::AcqRel) as i32;
        *rate = fb.target.load(Ordering::Acquire);
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_push_video_h264(
    h: *mut RtcSession,
    nalus: *const u8,
    len: usize,
) -> i32 {
    if h.is_null() || nalus.is_null() || !(5..=8 * 1024 * 1024).contains(&len) {
        return -1;
    }
    let session = unsafe { &*h };
    let Some(worker) = session.worker.as_ref() else {
        return -1;
    };
    let bits = unsafe { std::slice::from_raw_parts(nalus, len) };
    if !bits.starts_with(&[0, 0, 0, 1]) && !bits.starts_with(&[0, 0, 1]) {
        return -2;
    }
    // Dropping a native reference picture would invalidate dependent pictures.
    let mut pending = worker.slot.job.lock().unwrap();
    if pending.is_some() {
        session.feedback.force.store(true, Ordering::Release);
        return -3;
    }
    *pending = Some(FrameJob {
        submission: session
            .feedback
            .submitted
            .fetch_add(1, Ordering::Relaxed)
            .wrapping_add(1),
        annex_b: Some(bits.to_vec()),
        bgra: vec![],
        sei: vec![],
        w: 0,
        h: 0,
    });
    worker.slot.wake.notify_one();
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_voice_processed(h: *mut RtcSession, enabled: i32) {
    if let Some(s) = unsafe { h.as_mut() } {
        // 1 = platform AEC, 2 = shared WASAPI output with software AEC.
        s.voice_processed = enabled == 1;
        s.low_latency = enabled == 2;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn configure_turn_and_feedback() {
        let mut s = RtcSession::create(true, 320, 192).unwrap();
        let config=CString::new(r#"[{"urls":["turn:example.org:3478?transport=udp","turns:example.org:5349?transport=tcp"],"username":"user","credential":"test"}]"#).unwrap();
        assert_eq!(
            unsafe { skydive_rtc_set_ice_servers(&mut s, config.as_ptr()) },
            0
        );
        assert_eq!(s.ice_servers[0].urls().unwrap().len(), 2);
        assert!(servers(br#"[{"urls":"turn:example.org"}]"#).is_err());
        s.feedback.force.store(true, Ordering::Release);
        s.feedback.target.store(900000, Ordering::Release);
        let (mut force, mut rate) = (0, 0);
        for expected in [1, 0] {
            assert_eq!(
                unsafe { skydive_rtc_take_feedback(&mut s, &mut force, &mut rate) },
                0
            );
            assert_eq!((force, rate), (expected, 900000));
        }
    }
}
