use super::{OpusDecoder, VecDeque};
use std::time::{Duration, Instant};

#[derive(Default)]
pub(super) struct Playout {
    packets: Vec<(u16, Vec<u8>)>,
    next: Option<u16>,
    due: Option<Instant>,
    started: bool,
    buffering: bool,
    extra: usize,
    stable: u8,
    last: Option<(u16, u32, Instant)>,
    jitter: f64,
    decoder: Option<OpusDecoder>,
    frame_samples: Option<usize>,
    pub(super) pcm: VecDeque<i16>,
    echo: Echo,
}

impl Playout {
    pub(super) fn receive(&mut self, seq: u16, stamp: u32, payload: &[u8], now: Instant) {
        if payload.is_empty() || payload.len() > 4096 {
            return;
        }
        if let Some((previous, ts, arrival)) = self.last {
            let delta = seq.wrapping_sub(previous);
            if delta != 1 {
                self.stable = 0;
            }
            if delta == 0 || delta >= 32768 {
                self.insert(seq, payload, now);
                return;
            }
            let ticks = stamp.wrapping_sub(ts);
            if ticks >= 1 << 31 {
                return;
            }
            if ticks > 48000 / 2 {
                // DTX can advance the clock without consuming sequence numbers.
                // Retire only the reorder timeline. Decoded samples and the
                // echo and jitter estimates still belong to this stream.
                self.stable = 0;
                self.packets.clear();
                self.next = None;
                self.due = None;
                self.buffering = false;
                self.started = true;
            } else {
                let transit =
                    now.saturating_duration_since(arrival).as_secs_f64() * 48000.0 - ticks as f64;
                self.jitter += (transit.abs() - self.jitter) / 16.0;
                let needed = ((self.jitter * 2.0 / 960.0).round() as usize).min(4);
                if delta == 1 && needed < self.extra && transit.abs() < 480.0 {
                    self.stable += 1;
                    if self.stable == 50 {
                        self.extra -= 1;
                        self.stable = 0;
                    }
                } else {
                    self.stable = 0;
                    self.extra = self.extra.max(needed);
                }
            }
        }
        self.last = Some((seq, stamp, now));
        self.insert(seq, payload, now);
    }

    pub(super) fn insert(&mut self, seq: u16, payload: &[u8], now: Instant) {
        if payload.is_empty() || payload.len() > 4096 {
            return;
        }
        let limit = 12 + self.extra as u16;
        let mut base = *self.next.get_or_insert(seq);
        let gap = seq.wrapping_sub(base);
        if gap >= 32768 {
            if self.started || base.wrapping_sub(seq) >= limit {
                return;
            }
            base = seq;
        } else if gap >= limit {
            base = seq.wrapping_sub(limit - 1);
            if gap >= 24 {
                base = seq;
                self.started = false;
                self.due = None;
            }
        }
        self.next = Some(base);
        self.packets.retain(|(n, _)| n.wrapping_sub(base) < limit);
        if let Err(i) = self
            .packets
            .binary_search_by_key(&seq.wrapping_sub(base), |(n, _)| n.wrapping_sub(base))
        {
            self.packets.insert(i, (seq, payload.to_vec()));
        }
        if self.due.is_none() {
            self.buffering = true;
            self.due = Some(now + Duration::from_millis(40 + 20 * self.extra as u64));
        }
    }

    fn decode_next(&mut self) -> usize {
        let Some(seq) = self.next else { return 0 };
        let Some((first, bytes)) = self.packets.first() else {
            return 0;
        };
        let distance = first.wrapping_sub(seq);
        // Keep the successor for its own slot after recovering the missing frame.
        let packet = if distance <= 1 { bytes.as_slice() } else { &[] };
        if self.decoder.is_none() {
            self.decoder = OpusDecoder::new().ok();
        }
        let mut frame = [0; 2880];
        let cap = if distance == 0 {
            frame.len()
        } else {
            self.frame_samples.unwrap_or(960)
        };
        let n = self
            .decoder
            .as_mut()
            .and_then(|d| d.decode(packet, &mut frame[..cap], distance == 1).ok())
            .unwrap_or(0);
        if distance == 0 {
            if n > 0 {
                self.frame_samples = Some(n);
            }
            self.packets.remove(0);
        }
        self.next = Some(seq.wrapping_add(1));
        self.pcm.extend(&frame[..n]);
        n
    }

    pub(super) fn pull(&mut self, out: &mut [i16], now: Instant) -> usize {
        if self.pcm.is_empty() {
            let Some(deadline) = self.due else { return 0 };
            if self.packets.is_empty() {
                if now >= deadline {
                    // On underrun allow up to four extra packets of headroom.
                    self.stable = 0;
                    self.extra = (self.extra + 1).min(4);
                    self.due = None;
                }
                return 0;
            }
            if now < deadline && (!self.buffering || self.packets.len() < 2 + self.extra) {
                return 0;
            }
            let anchor = if self.buffering {
                now
            } else {
                now.checked_sub(Duration::from_millis(40))
                    .map_or(deadline, |floor| deadline.max(floor))
            };
            self.started = true;
            self.buffering = false;
            if self.packets.len() > 4 {
                self.extra = self.extra.saturating_sub(1);
            }
            let n = self.decode_next();
            self.due = Some(
                anchor
                    + Duration::from_micros(if n == 0 {
                        20000
                    } else {
                        n as u64 * 1000000 / 48000
                    }),
            );
        }
        let n = out.len().min(self.pcm.len());
        for x in &mut out[..n] {
            *x = self.pcm.pop_front().unwrap();
        }
        n
    }

    pub(super) fn played(&mut self, frame: &[i16], now: Instant) {
        self.echo.reference(frame, now);
    }

    pub(super) fn reset_echo(&mut self) {
        self.echo = Echo::default();
    }
    pub(super) fn clear(&mut self) {
        *self = Self::default()
    }
    pub(super) fn suppress(&mut self, frame: &mut [i16], low_latency: bool) {
        self.echo.low_latency = low_latency;
        self.echo.process(frame, Instant::now())
    }
}

// Uniform partitioned overlap-save NLMS. Five 4 ms blocks per capture,
// 40 partitions (160 ms) after the bulk device delay.
const B: usize = 64;
const N: usize = 2 * B;
const P: usize = 40;
type Spectrum = [Complex; N];
#[derive(Clone, Copy, Default)]
struct Complex {
    re: f32,
    im: f32,
}
impl Complex {
    fn product(self, b: Self) -> Self {
        Self {
            re: self.re * b.re - self.im * b.im,
            im: self.im * b.re + self.re * b.im,
        }
    }
    fn power(self) -> f32 {
        self.re * self.re + self.im * self.im
    }
}
const ZERO: Complex = Complex { re: 0., im: 0. };
fn fft(a: &mut Spectrum, inverse: bool) {
    static ROOTS: std::sync::OnceLock<[Complex; B]> = std::sync::OnceLock::new();
    let roots = ROOTS.get_or_init(|| {
        std::array::from_fn(|k| {
            let (im, re) = (-std::f32::consts::TAU * k as f32 / N as f32).sin_cos();
            Complex { re, im }
        })
    });
    transform(a, roots, inverse)
}

fn transform(a: &mut [Complex], roots: &[Complex], inverse: bool) {
    let size = a.len();
    for i in 0..size {
        let j = i.reverse_bits() >> (usize::BITS - size.trailing_zeros());
        if j > i {
            a.swap(i, j)
        }
    }
    let mut m = 1;
    while m < size {
        for pair in a.chunks_exact_mut(2 * m) {
            for k in 0..m {
                let mut w = roots[k * roots.len() / m];
                if inverse {
                    w.im = -w.im
                }
                let v = pair[k + m].product(w);
                let u = pair[k];
                pair[k] = Complex {
                    re: u.re + v.re,
                    im: u.im + v.im,
                };
                pair[k + m] = Complex {
                    re: u.re - v.re,
                    im: u.im - v.im,
                };
            }
        }
        m *= 2;
    }
    if inverse {
        for v in a {
            v.re /= size as f32;
            v.im /= size as f32
        }
    }
}
struct Filter {
    input: Vec<Spectrum>,
    weights: Vec<Spectrum>,
    shadow: Vec<Spectrum>,
    head: usize,
    previous: [f32; B],
    constraint: usize,
}
impl Default for Filter {
    fn default() -> Self {
        Self {
            input: vec![[ZERO; N]; P],
            weights: vec![[ZERO; N]; P],
            shadow: vec![[ZERO; N]; P],
            head: 0,
            previous: [0.; B],
            constraint: 0,
        }
    }
}
impl Filter {
    fn block(&mut self, x: &[f32], mic: &[f32], out: &mut [f32], trial: &mut [f32]) {
        self.head = (self.head + P - 1) % P;
        let input = &mut self.input[self.head];
        for (v, &sample) in input.iter_mut().zip(self.previous.iter().chain(x)) {
            *v = Complex { re: sample, im: 0. };
        }
        self.previous.copy_from_slice(x);
        fft(input, false);
        let mut y = [ZERO; N];
        let mut background = [ZERO; N];
        let mut power = [1e7; N];
        for (p, h) in self.weights.iter().enumerate() {
            let u = &self.input[(self.head + p) % P];
            for k in 0..N {
                let v = u[k].product(h[k]);
                y[k].re += v.re;
                y[k].im += v.im;
                let w = u[k].product(self.shadow[p][k]);
                background[k].re += w.re;
                background[k].im += w.im;
                power[k] += u[k].power() * partition_rate(p);
            }
        }
        fft(&mut y, true);
        fft(&mut background, true);
        let mut err = [ZERO; N];
        for i in 0..B {
            out[i] = y[B + i].re;
            trial[i] = background[B + i].re;
            err[B + i].re = mic[i] - trial[i]
        }
        // Keep the shadow moving through gain changes. Limit its step on overload
        // or near-end bursts without letting the foreground veto adaptation.
        let excitation = dot(x, x);
        if excitation < 1e4 {
            return;
        }
        let rate = (8. * excitation / (dot(mic, mic) + 1.)).min(1.) * 0.85;
        let regularizer = power.iter().sum::<f32>() * (0.002 / N as f32);
        fft(&mut err, false);
        for k in 0..N {
            let step = rate / (power[k] + regularizer);
            err[k].re *= step;
            err[k].im *= step
        }
        for (p, h) in self.shadow.iter_mut().enumerate() {
            let u = &self.input[(self.head + p) % P];
            for k in 0..N {
                let v = Complex {
                    re: u[k].re,
                    im: -u[k].im,
                }
                .product(err[k]);
                h[k].re += v.re * partition_rate(p);
                h[k].im += v.im * partition_rate(p);
                let norm = h[k].power();
                if !norm.is_finite() || norm > 64. {
                    h[k] = ZERO
                }
            }
            // Constrain the direct path each block and rotate through the tail.
            if p == 0 || p == self.constraint {
                fft(h, true);
                h[B..].fill(ZERO);
                fft(h, false);
            }
        }
        self.constraint = (self.constraint + 1) % P;
    }
}

// Symmetric windowed sinc at 7 kHz. Analysis and interpolation each
// cost 18 samples at 48 kHz. Analysis emits at phase 2, synthesis at
// phase 0, so delay the full-band microphone by 18 + 18 - 2 samples.
const MIC_DELAY: usize = 34;
fn taps() -> &'static [f32; 37] {
    static FIR: std::sync::OnceLock<[f32; 37]> = std::sync::OnceLock::new();
    FIR.get_or_init(|| {
        let mut h = std::array::from_fn(|i| {
            let a = (i as f32 - 18.) * std::f32::consts::PI;
            if i == 18 {
                7. / 24.
            } else {
                (a * 7. / 24.).sin() / a * (0.5 + 0.5 * (a / 18.).cos())
            }
        });
        let norm = h.iter().sum::<f32>();
        for v in &mut h {
            *v /= norm
        }
        h
    })
}
struct Analysis {
    history: [f32; 37],
    phase: usize,
    dc: f32,
}
impl Default for Analysis {
    fn default() -> Self {
        Self {
            history: [0.; 37],
            phase: 0,
            dc: 0.,
        }
    }
}
impl Analysis {
    fn push(&mut self, s: i16) -> Option<f32> {
        let hp = s as f32 - self.dc;
        self.dc += 0.01042 * hp;
        self.history.copy_within(1.., 0);
        self.history[36] = hp;
        self.phase = (self.phase + 1) % 3;
        (self.phase == 0).then(|| dot(&self.history, taps()))
    }
}
fn dot(x: &[f32], y: &[f32]) -> f32 {
    x.iter().zip(y).map(|(a, b)| a * b).sum()
}
// Higher update gain on early reflections speeds up tracking without
// reducing the 160 ms room tail. Apply the same scale to the denominator.
fn partition_rate(p: usize) -> f32 {
    match p {
        0 => 10.,
        1..=5 => 2.,
        _ => 1.,
    }
}
const HISTORY: usize = 12800;
const SEARCH: usize = 8192;
const WINDOW: usize = 960;
struct DelaySearch {
    mic: [f32; WINDOW],
    x: Vec<Complex>,
    y: Vec<Complex>,
    peaks: Vec<f32>,
    votes: u8,
    candidate: usize,
    streak: u8,
}
impl Default for DelaySearch {
    fn default() -> Self {
        Self {
            mic: [0.; WINDOW],
            x: vec![ZERO; SEARCH],
            y: vec![ZERO; SEARCH],
            peaks: vec![0.; 7201],
            votes: 0,
            candidate: 0,
            streak: 0,
        }
    }
}
impl DelaySearch {
    // Zero padding keeps the 60 ms analysis window and all 450 ms of lag
    // inside a linear correlation. PHAT whitening avoids pitch-period aliases.
    fn vote(&mut self, far: &[f32]) -> Option<usize> {
        let power = dot(&self.mic, &self.mic);
        let window = &far[HISTORY - SEARCH..];
        if power < 1e6 || dot(window, window) < 1e6 {
            return None;
        }
        static ROOTS: std::sync::OnceLock<Vec<Complex>> = std::sync::OnceLock::new();
        let roots = ROOTS.get_or_init(|| {
            (0..SEARCH / 2)
                .map(|k| {
                    let (im, re) = (-std::f32::consts::TAU * k as f32 / SEARCH as f32).sin_cos();
                    Complex { re, im }
                })
                .collect()
        });
        for (v, &x) in self.x.iter_mut().zip(window) {
            *v = Complex { re: x, im: 0. }
        }
        self.y.fill(ZERO);
        for (i, &y) in self.mic.iter().enumerate() {
            let edge = i.min(WINDOW - 1 - i).min(80) as f32 / 80.;
            self.y[SEARCH - WINDOW + i].re = y * edge;
        }
        transform(&mut self.x, roots, false);
        transform(&mut self.y, roots, false);
        for (x, y) in self.x.iter_mut().zip(&self.y) {
            x.im = -x.im;
            let cross = x.product(*y);
            let scale = 1. / (cross.power() + 1e12).sqrt();
            *x = Complex {
                re: cross.re * scale,
                im: cross.im * scale,
            };
        }
        transform(&mut self.x, roots, true);
        // Integrate peaks over different syllables, including adjacent bins
        // for fractional delays. A late reflection can dominate a single
        // window when the direct sound coincides with a pause.
        if self.votes == 0 {
            self.peaks.fill(0.);
            self.streak = 0;
        }
        self.votes = self.votes.saturating_add(1);
        let mut peak = 0.;
        let mut lag = 0;
        // Accumulate every PHAT bin, but verify only the eight strongest
        // candidates against the full broadband window.
        let mut best = [(0.02f32, 0usize, 0f32); 8];
        for d in 16..=7200 {
            let score =
                self.x[d].re.abs() + 0.35 * (self.x[d - 1].re.abs() + self.x[d + 1].re.abs());
            self.peaks[d] = 0.80 * self.peaks[d] + 0.5 * score;
            // A direct path can be weak in a voiced pause. Retain evidence
            // across syllables when ranking it against late reflections.
            let rank = score + self.peaks[d];
            if score > 0.02 && rank > best[0].0 {
                let mut i = 0;
                while i + 1 < best.len() && rank > best[i + 1].0 {
                    best[i] = best[i + 1];
                    i += 1;
                }
                best[i] = (rank, d, score);
            }
        }
        for (_, d, score) in best {
            if d == 0 {
                continue;
            }
            let x = &far[HISTORY - WINDOW - d..HISTORY - d];
            let support = dot(x, &self.mic).abs() / (power * dot(x, x) + 1.).sqrt();
            self.peaks[d] += score * support;
        }
        for d in 16..=7200 {
            if self.peaks[d] > peak {
                peak = self.peaks[d];
                lag = d;
            }
        }
        self.streak = if lag.abs_diff(self.candidate) <= 2 {
            self.streak.saturating_add(1)
        } else {
            1
        };
        self.candidate = lag;
        (self.votes >= 5 && self.streak >= 3 && (peak > 0.4 || (self.votes >= 12 && peak > 0.12)))
            .then_some(lag)
    }
}
fn error_power(m: &[f32], y: &[f32]) -> f32 {
    m.iter().zip(y).map(|(a, b)| (a - b).powi(2)).sum()
}

#[derive(Default)]
struct Echo {
    low_latency: bool,
    at: Option<Instant>,
    far: VecDeque<f32>,
    render: Analysis,
    capture: Analysis,
    delay: Option<usize>,
    search: DelaySearch,
    bad: usize,
    reset_bad: bool,
    wins: usize,
    mix: f32,
    drift: f32,
    filter: Filter,
    full: VecDeque<f32>,
    synthesis: [f32; 13],
    low: [f32; 13],
    gain: f32,
    frames: usize,
    rendered: usize,
    active: bool,
    strong_near: bool,
    converged: bool,
}
impl Echo {
    fn observe_mismatch(&mut self, freeze: bool, mismatch: bool) {
        if freeze || mismatch {
            self.bad = self.bad.saturating_add(1);
            if !freeze && self.bad >= 5 && !self.reset_bad {
                self.reset_bad = true;
                self.filter.weights.fill([ZERO; N]);
                self.converged = false;
            }
        } else {
            self.reset_bad = false;
            self.bad = 0;
            self.search.votes = 0;
        }
    }

    fn reference(&mut self, frame: &[i16], now: Instant) {
        if self
            .at
            .is_some_and(|t| now.saturating_duration_since(t) > Duration::from_millis(500))
        {
            // A render gap must not introduce a discontinuity in the near-end mic.
            self.render = Analysis::default();
            self.far.clear();
            self.delay = None;
            self.search.votes = 0;
            self.search.mic.fill(0.);
            self.rendered = 0;
        }
        self.at = Some(now);
        if self.far.is_empty() {
            self.far.resize(HISTORY, 0.)
        }
        self.rendered = self.rendered.saturating_add(frame.len());
        for &s in frame {
            if let Some(v) = self.render.push(s) {
                self.far.pop_front();
                self.far.push_back(v)
            }
        }
    }
    fn track(&mut self, mic: &[f32]) {
        self.search.mic.copy_within(320.., 0);
        self.search.mic[WINDOW - 320..].copy_from_slice(mic);
        if self.delay.is_none() {
            let far = self.far.make_contiguous();
            let recent = &far[HISTORY - 320..];
            let active = dot(recent, recent) > 1e5 && dot(mic, mic) > 1e5;
            if active && !self.active && self.search.votes >= 16 {
                self.search.votes = 0;
            }
            self.active = active;
            let interval = if self.search.votes >= 16 { 8 } else { 2 };
            if self.frames < 3 || !self.frames.is_multiple_of(interval) {
                return;
            }
        } else if self.bad < 5
            || !self
                .frames
                .is_multiple_of(if self.low_latency { 3 } else { 4 })
        {
            return;
        }
        let Some(lag) = self.search.vote(self.far.make_contiguous()) else {
            return;
        };
        if let Some(old) = self.delay {
            // The same path moved inside the existing filter. Keep both models.
            if old.abs_diff(lag) <= 8 && !self.reset_bad {
                return;
            }
            // Rebase the input ring by whole blocks, keeping the physical
            // tap positions for any part of the two windows that overlaps.
            let shift = (lag as isize - old as isize) / B as isize;
            if shift != 0 {
                let n = shift.unsigned_abs().min(P);
                for weights in [&mut self.filter.weights, &mut self.filter.shadow] {
                    if shift > 0 {
                        weights.rotate_left(n);
                        weights[P - n..].fill([ZERO; N]);
                    } else {
                        weights.rotate_right(n);
                        weights[..n].fill([ZERO; N]);
                    }
                }
            } else {
                self.filter.weights.fill([ZERO; N]);
                self.filter.shadow.fill([ZERO; N]);
            }
        } else {
            self.filter.weights.fill([ZERO; N]);
            self.filter.shadow.fill([ZERO; N]);
        }
        self.delay = Some(lag);
        // Seed the overlap and power history from actual render samples.
        // Starting with empty partitions overweights the first voiced block.
        let end = HISTORY - 320 - lag + 16;
        let far = self.far.make_contiguous();
        self.filter.previous.copy_from_slice(&far[end - B..end]);
        for p in 0..P {
            let stop = end - p * B;
            let spectrum = &mut self.filter.input[(self.filter.head + p) % P];
            for (v, &x) in spectrum.iter_mut().zip(&far[stop - N..stop]) {
                *v = Complex { re: x, im: 0. };
            }
            fft(spectrum, false);
        }
        self.drift = 0.;
        self.converged = false;
        self.strong_near = false;
        self.synthesis.fill(0.);
        self.reset_bad = false;
        self.bad = 0;
        self.wins = 0;
        self.mix = 0.;
        self.gain = 0.;
        self.search.votes = 0;
    }
    fn process(&mut self, frame: &mut [i16], now: Instant) {
        if frame.len() != 960 {
            return;
        }
        let mut mic = [0.; 320];
        if self.full.is_empty() {
            self.full.resize(MIC_DELAY, 0.)
        }
        for (i, s) in frame.iter_mut().enumerate() {
            if let Some(v) = self.capture.push(*s) {
                mic[i / 3] = v
            }
            self.full.push_back(*s as f32 - self.capture.dc);
            *s = self.full.pop_front().unwrap() as i16;
        }
        if self
            .at
            .is_none_or(|t| now.saturating_duration_since(t) > Duration::from_millis(490))
        {
            return;
        }
        // During an underrun the speaker advances through silence. Do not
        // relearn the last reference block against successive mic frames.
        if self.rendered < frame.len() {
            for _ in self.rendered..frame.len() {
                if let Some(v) = self.render.push(0) {
                    self.far.pop_front();
                    self.far.push_back(v);
                }
            }
        }
        self.rendered = self.rendered.saturating_sub(frame.len()).min(960 * 5);
        self.frames = self.frames.wrapping_add(1);
        self.track(&mic);
        let Some(delay) = self.delay else { return };
        let far = self.far.make_contiguous();
        let energy = dot(&mic, &mic);
        // A local three-point fractional delay estimate tracks clock skew
        // continuously. A bounded slew keeps near-end speech from moving it.
        let center = (delay as f32 + self.drift).round() as usize;
        let score = |d: usize| {
            let start = HISTORY - 320 - d;
            let x = &far[start..start + 320];
            dot(x, &mic).abs() / (dot(x, x) * energy + 1.).sqrt()
        };
        let (left, mid, right) = (score(center - 1), score(center), score(center + 1));
        if mid > 0.55 {
            let delta = if left > mid || right > mid {
                if left > right { -1. } else { 1. }
            } else {
                0.5 * (right - left) / (2. * mid - left - right + 1e-6)
            };
            let target = center as f32 + delta - delay as f32;
            self.drift += ((target - self.drift) * 0.35).clamp(-0.05, 0.05);
            self.drift = self.drift.clamp(16. - delay as f32, 7200. - delay as f32);
        }
        let d = delay as f32 + self.drift;
        let start = HISTORY - 320 - d.floor() as usize + 16;
        let x: [f32; 320] = std::array::from_fn(|i| {
            far[start + i] + d.fract() * (far[start + i - 1] - far[start + i])
        });
        let mut estimate = [0.; 320];
        let mut trial = [0.; 320];
        for i in (0..320).step_by(B) {
            self.filter.block(
                &x[i..i + B],
                &mic[i..i + B],
                &mut estimate[i..i + B],
                &mut trial[i..i + B],
            );
        }
        let residual = error_power(&mic, &estimate);
        let alternate = error_power(&mic, &trial);
        // Keep the converged foreground as a checkpoint through strong,
        // uncorrelated speech. A correlated gain increase still adapts.
        let prediction = dot(&estimate, &estimate);
        let strong = self.converged
            && prediction > 1e4
            && energy > 3. * prediction
            && residual > 0.5 * energy
            && dot(&mic, &estimate).powi(2) < 0.5 * prediction * energy;
        let freeze = self.strong_near && strong;
        self.strong_near = strong;
        // Strong near-end speech and a louder new echo path can look
        // identical. Protect the foreground, but keep learning and searching.
        if freeze && alternate > residual {
            self.filter.shadow.copy_from_slice(&self.filter.weights);
        }
        let better = if freeze {
            alternate < 0.5 * residual && alternate < 0.5 * energy
        } else {
            alternate < 0.93 * residual && alternate < 0.95 * energy
        };
        if energy > 1e4 && better {
            self.wins += 1;
        } else {
            self.wins = 0;
        }
        if self.wins >= 2 {
            self.filter.weights.copy_from_slice(&self.filter.shadow);
            self.wins = 0;
        }
        self.observe_mismatch(
            freeze,
            energy > 1e4 && residual.min(alternate) >= 0.95 * energy,
        );
        self.converged |= energy > 1e4 && residual < 0.1 * energy;
        let safe = residual < 0.98 * energy;
        let suppress = safe && residual < 0.09 * energy;
        for (i, &sample) in estimate.iter().enumerate() {
            self.synthesis.copy_within(0..12, 1);
            self.mix = if safe {
                (self.mix + 0.04).min(1.)
            } else {
                (self.mix - 0.2).max(0.)
            };
            self.synthesis[0] = sample * self.mix;
            self.low.copy_within(0..12, 1);
            self.low[0] = mic[i];
            for phase in 0..3 {
                let y = taps()
                    .iter()
                    .skip(phase)
                    .step_by(3)
                    .zip(self.synthesis.iter())
                    .map(|(h, s)| h * s)
                    .sum::<f32>()
                    * 3.;
                let low = taps()
                    .iter()
                    .skip(phase)
                    .step_by(3)
                    .zip(self.low.iter())
                    .map(|(h, s)| h * s)
                    .sum::<f32>()
                    * 3.;
                let v = &mut frame[3 * i + phase];
                self.gain = if suppress {
                    0.995 * self.gain + 0.0015
                } else {
                    0.
                };
                *v = (*v as f32 - y - self.gain * (low - y)) as i16;
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::OPUS_SILENCE;
    #[test]
    fn dtx_resets_timeline_but_wrap_does_not() {
        let mut q = Playout::default();
        let now = Instant::now();
        q.receive(65535, u32::MAX - 959, &OPUS_SILENCE, now);
        q.receive(0, 0, &OPUS_SILENCE, now + Duration::from_millis(20));
        assert_eq!(q.packets.len(), 2);
        q.receive(1, 96000, &OPUS_SILENCE, now + Duration::from_millis(2020));
        q.receive(0, 0, &OPUS_SILENCE, now + Duration::from_millis(2021));
        assert_eq!(q.next, Some(1));
        assert_eq!(q.packets.len(), 1);
        assert_eq!(
            q.pull(&mut [0; 960], now + Duration::from_millis(2060)),
            960
        );
    }
    #[test]
    fn dtx_keeps_decoded_tail_echo_and_jitter_history() {
        let mut q = Playout::default();
        let now = Instant::now();
        q.receive(1, 0, &OPUS_SILENCE, now);
        q.receive(2, 960, &OPUS_SILENCE, now + Duration::from_millis(220));
        assert_eq!(q.pull(&mut [0; 480], now + Duration::from_millis(220)), 480);
        let (jitter, extra) = (q.jitter, q.extra);
        assert!(jitter > 0.0 && extra > 0);
        q.echo.low_latency = true;
        q.echo.reference(&[10000; 960], now);
        q.echo.process(&mut [40; 960], now);
        let echo = (
            q.echo.far.len(),
            q.echo.at,
            q.echo.capture.dc,
            q.echo.frames,
        );
        q.stable = 49;
        q.receive(3, 49000, &OPUS_SILENCE, now + Duration::from_secs(1));
        assert_eq!(q.stable, 0);
        assert_eq!((q.jitter, q.extra), (jitter, extra));
        assert!(q.echo.low_latency);
        assert_eq!(
            (
                q.echo.far.len(),
                q.echo.at,
                q.echo.capture.dc,
                q.echo.frames
            ),
            echo
        );
        assert!(q.decoder.is_some());
        assert_eq!(q.frame_samples, Some(960));
        assert_eq!(q.pcm.len(), 480);
        assert_eq!(q.packets.len(), 1);
        assert_eq!(q.next, Some(3));
    }

    #[test]
    fn reorder_wrap_duplicate_late_and_bound() {
        let mut q = Playout::default();
        let now = Instant::now();
        for s in [0, 65535, 0, 2, 1] {
            q.insert(s, &OPUS_SILENCE, now);
        }
        assert_eq!(
            q.packets.iter().map(|p| p.0).collect::<Vec<_>>(),
            [65535, 0, 1, 2]
        );
        assert_eq!(q.pull(&mut [0; 960], now), 960);
        q.insert(65535, &OPUS_SILENCE, now);
        assert_eq!(q.packets.len(), 3);
        for s in 3..80 {
            q.insert(s, &OPUS_SILENCE, now);
        }
        assert_eq!(q.packets.len(), 12);
    }
    #[test]
    fn playout_waits_for_two_packets_and_recovers_after_underrun() {
        let mut q = Playout::default();
        let t = Instant::now();
        let mut out = [0; 960];
        q.insert(1, &OPUS_SILENCE, t);
        assert_eq!(q.pull(&mut out, t), 0);
        q.insert(2, &OPUS_SILENCE, t);
        assert_eq!(q.pull(&mut out, t), 960);
        assert_eq!(q.pull(&mut out, t), 0);
        assert_eq!(q.pull(&mut out, t + Duration::from_millis(20)), 960);
        assert_eq!(q.pull(&mut out, t + Duration::from_millis(40)), 0);
        let later = t + Duration::from_millis(60);
        for seq in [3, 4] {
            q.insert(seq, &OPUS_SILENCE, later);
        }
        assert_eq!(q.pull(&mut out, later), 0);
        q.insert(5, &OPUS_SILENCE, later);
        assert_eq!(q.pull(&mut out, later), 960);
    }
    #[test]
    fn loss_recovery_uses_previous_packet_duration() {
        let mut encoder = crate::OpusEncoder::new().unwrap();
        let mut packet = [0; 1500];
        let size = encoder.encode_frame(&[0; 480], &mut packet).unwrap();
        let mut q = Playout::default();
        for seq in [1, 4] {
            q.insert(seq, &packet[..size], Instant::now());
        }
        for _ in 0..4 {
            assert_eq!(q.decode_next(), 480);
        }
    }
    #[test]
    fn missing_packets_use_plc_then_fec_then_original() {
        let mut q = Playout::default();
        for s in [1, 4] {
            q.insert(s, &OPUS_SILENCE, Instant::now());
        }
        for remaining in [1, 1, 1, 0] {
            assert_eq!(q.decode_next(), 960);
            assert_eq!(q.packets.len(), remaining);
        }
    }
    #[derive(Clone, Copy, Debug)]
    enum Path {
        Fixed(usize),
        Jump,
        LouderReflections,
        LouderDelay,
        DoubleTalk,
        Headphones,
        Recovery,
        Volume(f32),
        Drift(f64),
        HighGain,
        Voiced,
    }
    fn room(path: Path) {
        let jump = matches!(path, Path::Jump);
        let double = matches!(path, Path::DoubleTalk);
        let delay = match path {
            Path::Fixed(d) => d,
            Path::Voiced => 1600,
            _ => 2880,
        };
        let mut phase = 0f32;
        let mut lock = None;
        let mut relocks = 0;
        let frames = match path {
            Path::Recovery => 400,
            Path::Volume(_) => 350,
            Path::Voiced | Path::Drift(_) | Path::LouderDelay | Path::LouderReflections => 500,
            _ => 300,
        };
        let mut q = Playout::default();
        let mut seed = 17u32;
        let mut noise = || {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            (seed as i32 as f32) / 2147483648.
        };
        let now = Instant::now();
        let mut far = vec![0i16; 40000];
        let mut near = vec![0f32; 40000];
        let mut z = [0f32; 4];
        let mut a = 0f64;
        let mut b = 0f64;
        let mut proj = 0f64;
        let mut near_power = 0f64;
        let mut echo_power = 0f64;
        let mut projected = 0f64;
        let mut cpu = Duration::ZERO;
        let mut peak = Duration::ZERO;
        for f in 0..frames {
            let mut frame = [0i16; 960];
            let base = far.len();
            for (j, v) in frame.iter_mut().enumerate() {
                let i = base + j;
                let mut x = noise() * 18000.;
                for s in &mut z {
                    *s += 0.38 * (x - *s);
                    x = *s
                }
                let sample = if matches!(path, Path::Voiced) {
                    let time = i as f32 / 48000.;
                    let pitch = 150. + 50. * (time * 1.3).sin();
                    phase += std::f32::consts::TAU * pitch / 48000.;
                    let envelope = (0.5 - 0.5 * (time * std::f32::consts::TAU * 4.).cos()).powi(2);
                    let mut voice = 0.;
                    for h in 1..30 {
                        let f = pitch * h as f32;
                        let a = phase * h as f32;
                        voice += a.sin() / (1. + ((f - 600.) / 400.).powi(2))
                            + 0.3 * (a + 1.).sin() / (1. + ((f - 1800.) / 500.).powi(2));
                    }
                    (voice * 6000. + x * 0.05) * envelope
                } else {
                    x * (0.7 + 0.3 * (i as f32 * 0.0007).sin())
                };
                far.push(sample as i16);
                let lag = match path {
                    Path::Drift(ppm) => delay as f64 + ppm * 1e-6 * (i - 40000) as f64,
                    Path::Jump if f >= 150 => 6720.,
                    Path::LouderDelay if f >= 150 => 20160.,
                    _ => delay as f64,
                };
                let t = i - lag.floor() as usize;
                let frac = lag.fract() as f32;
                let at = |offset: usize| {
                    far[t - offset] as f32 * (1. - frac) + far[t - offset - 1] as f32 * frac
                };
                let scale = match path {
                    Path::Volume(db) if f >= 250 => 10f32.powf(db / 20.),
                    Path::HighGain => 6.,
                    Path::LouderDelay | Path::LouderReflections if f >= 150 => 4.,
                    _ => 1.,
                };
                let response = match path {
                    Path::Headphones => 0.,
                    Path::LouderReflections if f >= 150 => {
                        0.15 * at(0) + 0.3 * at(37) - 0.2 * at(140) + 0.1 * at(611)
                    }
                    _ => 0.4 * at(0) + 0.12 * at(291) - 0.08 * at(921) + 0.05 * at(5292),
                };
                let echo = (scale * response).clamp(-32767., 32767.);
                let speech = if matches!(path, Path::Headphones)
                    || (double && f >= 250)
                    || (matches!(path, Path::Recovery) && (250..350).contains(&f))
                {
                    3500. * (i as f32 * 0.061).sin() + 1200. * noise()
                } else {
                    0.
                };
                if matches!(path, Path::Recovery) && (250..350).contains(&f) {
                    near_power += f64::from(speech).powi(2);
                    echo_power += f64::from(echo).powi(2);
                }
                near.push(speech);
                *v = (echo + speech) as i16;
                if f + 40 >= frames {
                    a += if double || matches!(path, Path::Headphones) {
                        near[i - MIC_DELAY]
                    } else {
                        echo
                    }
                    .powi(2) as f64
                }
            }
            let start = Instant::now();
            q.pcm.extend(&far[base..]);
            let mut rendered = [0; 960];
            assert_eq!(q.pull(&mut rendered, now), 960);
            q.played(&rendered, now);
            q.echo.process(&mut frame, now);
            let cost = start.elapsed();
            if q.echo.delay != lock {
                if lock.is_some() {
                    relocks += 1;
                }
                lock = q.echo.delay;
            }
            if matches!(path, Path::Recovery) && (250..350).contains(&f) {
                for (i, &v) in frame.iter().enumerate() {
                    projected += f64::from(v) * f64::from(near[base + i - MIC_DELAY]);
                }
            }
            cpu += cost;
            peak = peak.max(cost);
            if f + 40 >= frames {
                for (i, &s) in frame.iter().enumerate() {
                    b += (s as f64).powi(2);
                    proj += s as f64 * near[base + i - MIC_DELAY] as f64
                }
            }
        }
        if matches!(path, Path::Recovery) {
            let db = 10. * (near_power / echo_power).log10();
            let kept = (projected / near_power).powi(2);
            eprintln!("double talk 2s near/echo={db:.2}dB retained={kept:.3}");
            assert!((9.0..9.25).contains(&db) && kept >= 0.91);
        }
        let erle = 10. * (a / b).log10();
        let retained = (proj / a).powi(2);
        eprintln!(
            "path={path:?} delay={lock:?} relocks={relocks} ERLE={erle:.2} dB projected near power={retained:.3} mean wall={:?} peak={peak:?}",
            cpu / frames
        );
        if matches!(path, Path::Headphones) {
            assert!(lock.is_none() && retained >= 0.85);
            return;
        }
        let moved = matches!(path, Path::LouderDelay);
        let expected = if moved { 20160 / 3 } else { delay / 3 };
        assert!(lock.is_some_and(|d| d.abs_diff(expected) <= 2 || (jump && d.abs_diff(2240) <= 2)));
        assert!(relocks <= usize::from(jump || moved));
        if moved || matches!(path, Path::LouderReflections) {
            assert!(q.echo.converged);
        }
        assert!(
            q.echo
                .filter
                .weights
                .iter()
                .chain(&q.echo.filter.shadow)
                .flatten()
                .all(|w| w.power() < 100.)
        );
        if double {
            assert!((0.91..1.3).contains(&retained) && b / a < 2.)
        } else {
            assert!(
                erle >= match path {
                    Path::Recovery => 20.,
                    Path::LouderDelay | Path::LouderReflections | Path::Volume(_) => 18.,
                    Path::Jump | Path::Drift(_) => 12.,
                    _ => 15.,
                }
            )
        }
        q.clear();
        assert!(q.echo.delay.is_none() && q.echo.far.is_empty());
        let mut silent = [0; 960];
        q.echo.process(&mut silent, now);
        assert_eq!(silent, [0; 960]);
    }
    #[test]
    fn bad_path_resets_once_after_freeze() {
        let mut echo = Echo::default();
        echo.converged = true;
        echo.filter.weights[0][0].re = 1.;
        for _ in 0..20 {
            echo.observe_mismatch(true, true);
        }
        assert!(echo.converged);
        echo.observe_mismatch(false, true);
        assert!(!echo.converged);
        assert_eq!(echo.filter.weights[0][0].re, 0.);
        echo.filter.weights[0][0].re = 2.;
        echo.observe_mismatch(false, true);
        assert_eq!(echo.filter.weights[0][0].re, 2.);
        echo.observe_mismatch(false, false);
        for _ in 0..5 {
            echo.observe_mismatch(false, true);
        }
        assert_eq!(echo.filter.weights[0][0].re, 0.);
    }

    #[test]
    fn route_reset_preserves_playout() {
        let mut q = Playout::default();
        let t = Instant::now();
        for i in 1..=3 {
            q.insert(i, &OPUS_SILENCE, t);
        }
        assert_eq!(q.pull(&mut [0; 960], t), 960);
        assert!(q.echo.far.is_empty());
        q.played(&[0; 960], t + Duration::from_millis(40));
        assert_eq!(q.echo.at, Some(t + Duration::from_millis(40)));
        assert_eq!(q.echo.rendered, 960);
        q.pcm.extend([123, 456]);
        let pcm = q.pcm.clone();
        let packets = q.packets.clone();
        let ptr = q.decoder.as_ref().unwrap().ptr;
        assert!(!packets.is_empty() && !q.echo.far.is_empty());
        q.reset_echo();
        assert!(q.echo.far.is_empty() && q.echo.at.is_none());
        assert_eq!(q.pcm, pcm);
        assert_eq!(q.packets, packets);
        assert_eq!(q.decoder.as_ref().unwrap().ptr, ptr);
    }
    #[test]
    fn idle_reference_and_search_backoff() {
        let mut echo = Echo::default();
        echo.far.resize(HISTORY, 0.);
        let mic = [500.; 320];
        echo.frames = 4;
        echo.track(&mic);
        assert_eq!(echo.search.votes, 0);
        echo.far.make_contiguous().fill(500.);
        echo.track(&mic);
        assert_eq!(echo.search.votes, 1);
        echo.search.votes = 16;
        echo.frames = 6;
        echo.track(&mic);
        assert_eq!(echo.search.votes, 16);
        echo.frames = 8;
        echo.track(&mic);
        assert_eq!(echo.search.votes, 17);
        echo.frames = 9;
        echo.track(&[0.; 320]);
        echo.frames = 10;
        echo.track(&mic);
        assert_eq!(echo.search.votes, 1);
    }
    #[test]
    fn headphones() {
        room(Path::Headphones);
    }
    #[test]
    fn recovery() {
        room(Path::Recovery);
    }
    #[test]
    fn room_echo() {
        room(Path::Fixed(2880))
    }
    #[test]
    fn louder_reflections() {
        room(Path::LouderReflections);
    }
    #[test]
    fn louder_delay() {
        room(Path::LouderDelay);
    }
    #[test]
    fn route_jump() {
        room(Path::Jump)
    }
    #[test]
    fn double_talk() {
        room(Path::DoubleTalk)
    }
    #[test]
    fn volume_drop() {
        room(Path::Volume(-6.));
        room(Path::Volume(-8.))
    }
    #[test]
    fn voiced_fractional_delay() {
        room(Path::Voiced)
    }
    #[test]
    fn device_delays() {
        for delay in [720, 912, 16320, 20160] {
            room(Path::Fixed(delay))
        }
    }
    #[test]
    fn clock_skew() {
        room(Path::Drift(30.));
        room(Path::Drift(100.))
    }
    #[test]
    fn high_gain() {
        room(Path::HighGain)
    }
    #[test]
    fn stable_stream_reduces_extra() {
        let mut p = Playout::default();
        p.extra = 4;
        let start = Instant::now();
        for i in 0..=200u16 {
            p.receive(
                i,
                u32::from(i) * 960,
                &[1],
                start + Duration::from_millis(u64::from(i) * 20),
            );
        }
        assert_eq!(p.extra, 0);
    }
}
