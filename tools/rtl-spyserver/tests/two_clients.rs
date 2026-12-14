//! Two SpyServer clients (handshake and settings as SDR++'s spyserver_source
//! sends them) against a fake stick that carries one tone.

use rtl_spyserver::proto::*;
use rtl_spyserver::{Config, Device, DeviceInfo, Opener, Server, Sink};
use std::f64::consts::PI;
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const RATE: u32 = 2_400_000;
const C0: u32 = 100_000_000;
const C1: u32 = 110_000_000;
// B's slice after A moved the stick to C1: 150 kS/s at C1 - (1.2 MHz - 75 kHz)
const B_AFTER: u32 = C1 - 1_125_000;
const TONE: u32 = B_AFTER + 20_000;

/// Fake stick: 2.4 MS/s of u8 I/Q with a tone at TONE (absolute), at
/// about 6x real time.
#[derive(Default)]
struct Fake {
    centers: Arc<Mutex<Vec<u32>>>,
    open: Arc<AtomicBool>,
}

struct FakeDevice {
    info: DeviceInfo,
    center: Arc<AtomicU32>,
    centers: Arc<Mutex<Vec<u32>>>,
    open: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl Opener for Fake {
    fn open(&self, center: u32, mut sink: Sink) -> io::Result<Box<dyn Device>> {
        assert!(!self.open.swap(true, Ordering::SeqCst), "opened twice");
        let c = Arc::new(AtomicU32::new(center));
        let (c2, open) = (c.clone(), self.open.clone());
        let thread = thread::spawn(move || {
            let mut n = 0u64;
            let mut raw = vec![0u8; 2 * 16384];
            while open.load(Ordering::SeqCst) {
                let off = TONE as f64 - c2.load(Ordering::SeqCst) as f64;
                for iq in raw.as_chunks_mut::<2>().0 {
                    let (s, co) = (2.0 * PI * off * n as f64 / RATE as f64).sin_cos();
                    *iq = [co, s].map(|x| (127.5 + 100.0 * x).round() as u8);
                    n += 1;
                }
                sink(&raw);
                thread::sleep(Duration::from_millis(1));
            }
        });
        Ok(Box::new(FakeDevice {
            info: DeviceInfo {
                serial: 0x1234,
                gains: vec![0, 90, 140, 280, 496],
                min_freq: 24_000_000,
                max_freq: 1_766_000_000,
            },
            center: c,
            centers: self.centers.clone(),
            open: self.open.clone(),
            thread: Some(thread),
        }))
    }
}

impl Device for FakeDevice {
    fn info(&self) -> &DeviceInfo {
        &self.info
    }
    fn set_center(&mut self, hz: u32) -> io::Result<()> {
        self.center.store(hz, Ordering::SeqCst);
        self.centers.lock().unwrap().push(hz);
        Ok(())
    }
    fn set_gain(&mut self, _: usize) -> io::Result<()> {
        Ok(())
    }
}

impl Drop for FakeDevice {
    fn drop(&mut self) {
        self.open.store(false, Ordering::SeqCst);
        self.thread.take().unwrap().join().unwrap();
    }
}

struct Msg {
    kind: u32,
    body: Vec<u8>,
}

impl Msg {
    fn word(&self, i: usize) -> u32 {
        u32::from_le_bytes(self.body[4 * i..4 * i + 4].try_into().unwrap())
    }
}

struct TestClient(TcpStream);

impl TestClient {
    fn command(&mut self, cmd: u32, body: &[u8]) {
        let mut buf = Vec::new();
        buf.extend_from_slice(&cmd.to_le_bytes());
        buf.extend_from_slice(&(body.len() as u32).to_le_bytes());
        buf.extend_from_slice(body);
        self.0.write_all(&buf).unwrap();
    }

    fn set(&mut self, setting: u32, value: u32) {
        let body: Vec<u8> = [setting, value]
            .iter()
            .flat_map(|w| w.to_le_bytes())
            .collect();
        self.command(CMD_SET_SETTING, &body);
    }

    fn recv(&mut self) -> Msg {
        let mut hdr = [0u8; 20];
        self.0.read_exact(&mut hdr).unwrap();
        let w = |i: usize| u32::from_le_bytes(hdr[4 * i..4 * i + 4].try_into().unwrap());
        assert_eq!(w(0), VERSION);
        let mut body = vec![0; w(4) as usize];
        self.0.read_exact(&mut body).unwrap();
        Msg { kind: w(1), body }
    }

    fn recv_kind(&mut self, kind: u32) -> Msg {
        loop {
            let m = self.recv();
            if m.kind & 0xffff == kind {
                return m;
            }
        }
    }

    /// The first client sync that matches `want`: syncs from settings that
    /// precede the one under test (e.g. the other client's gain) may come first.
    fn sync_where(&mut self, want: impl Fn(&Msg) -> bool) -> Msg {
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            let m = self.recv();
            if m.kind == MSG_CLIENT_SYNC && want(&m) {
                return m;
            }
        }
        panic!("no matching client sync within 10 s");
    }

    /// SDR++: hello, device info, then start() with float samples
    fn connect(addr: &str, decimation: u32, freq: u32) -> (Self, Msg) {
        let mut c = TestClient(TcpStream::connect(addr).unwrap());
        c.0.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut hello = VERSION.to_le_bytes().to_vec();
        hello.extend_from_slice(b"SDR++");
        c.command(CMD_HELLO, &hello);
        let info = c.recv_kind(MSG_DEVICE_INFO);
        c.set(SETTING_IQ_FORMAT, FORMAT_FLOAT);
        c.set(SETTING_IQ_DECIMATION, decimation);
        c.set(SETTING_IQ_FREQUENCY, freq);
        c.set(SETTING_STREAMING_MODE, STREAM_TYPE_IQ);
        c.set(SETTING_GAIN, 3);
        c.set(SETTING_IQ_DIGITAL_GAIN, decimation * 3);
        c.set(SETTING_STREAMING_ENABLED, 1);
        (c, info)
    }

    /// float I/Q of the next IQ messages, `n` samples, gain undone as SDR++ does
    fn samples(&mut self, n: usize) -> Vec<(f64, f64)> {
        let mut out = Vec::new();
        while out.len() < n {
            let m = self.recv_kind(MSG_FLOAT_IQ);
            let gain = 10f64.powf((m.kind >> 16) as f64 / 20.0);
            let words = m.body.as_chunks::<4>().0;
            out.extend(words.as_chunks::<2>().0.iter().map(|[i, q]| {
                let f = |b: &[u8; 4]| f32::from_le_bytes(*b) as f64 / gain;
                (f(i), f(q))
            }));
        }
        out
    }
}

fn amplitude(x: &[(f64, f64)], f: f64, rate: f64) -> f64 {
    let (mut re, mut im) = (0.0, 0.0);
    for (i, (a, b)) in x.iter().enumerate() {
        let (s, c) = (-2.0 * PI * f * i as f64 / rate).sin_cos();
        re += a * c - b * s;
        im += a * s + b * c;
    }
    (re * re + im * im).sqrt() / x.len() as f64
}

#[test]
fn a_moves_the_window_and_b_follows() {
    let fake = Fake::default();
    let (centers, open) = (fake.centers.clone(), fake.open.clone());
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let server = Server::new(
        Config {
            sample_rate: RATE,
            center: C0,
            gain_db: 20.0,
        },
        Box::new(fake),
    );
    thread::spawn(move || server.serve(listener));

    assert!(
        !open.load(Ordering::SeqCst),
        "stick opened without a client"
    );
    let (mut a, info) = TestClient::connect(&addr, 3, C0 + 100_000);
    assert!(open.load(Ordering::SeqCst));
    assert_eq!(
        (0..12).map(|i| info.word(i)).collect::<Vec<_>>(),
        [
            DEVICE_RTLSDR,
            0x1234,
            RATE,
            RATE,
            8,
            5,
            4,
            24_000_000,
            1_766_000_000,
            8,
            0,
            0
        ]
    );
    let (mut b, _) = TestClient::connect(&addr, 4, C0 - 200_000);
    // A: 300 kS/s, B: 150 kS/s, both streaming
    assert!(!a.samples(1000).is_empty());
    assert!(!b.samples(1000).is_empty());

    // A tunes 10 MHz up, outside the window: the stick follows, B is clamped
    // to the edge of the new window and told so
    a.set(SETTING_IQ_FREQUENCY, C1);
    let sync = b.sync_where(|m| m.word(2) == C1);
    let (lo, hi) = (C1 - 1_125_000, C1 + 1_125_000);
    assert_eq!(
        (0..9).map(|i| sync.word(i)).collect::<Vec<_>>(),
        [1, 3, C1, B_AFTER, B_AFTER, lo, hi, lo, hi]
    );
    // a sync with the new window means the stick is already there
    assert_eq!(*centers.lock().unwrap(), [C1]);
    let sync = a.sync_where(|m| m.word(2) == C1);
    assert_eq!(sync.word(3), C1);

    // B keeps streaming, from the new window: the tone 20 kHz above its slice
    // center; skip what was queued before the retune
    b.samples(20_000);
    let x = b.samples(16384);
    let amp = amplitude(&x, 20_000.0, RATE as f64 / 16.0);
    assert!((amp - 100.0 / 128.0).abs() < 0.02, "{amp}");

    // a tune inside the window moves nobody else
    b.set(SETTING_IQ_FREQUENCY, C1 - 500_000);
    let sync = b.sync_where(|m| m.word(3) == C1 - 500_000);
    assert_eq!(sync.word(2), C1);
    assert_eq!(*centers.lock().unwrap(), [C1]);

    // the stick is released after the last client
    drop(a);
    thread::sleep(Duration::from_millis(200));
    assert!(open.load(Ordering::SeqCst));
    drop(b);
    for _ in 0..50 {
        if !open.load(Ordering::SeqCst) {
            return;
        }
        thread::sleep(Duration::from_millis(100));
    }
    panic!("stick still open after the last client left");
}
