//! SpyServer protocol server: one stick at one center frequency, any number
//! of clients, each with its own slice (frequency, decimation, sample
//! format). Any client may move the window; the others follow.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread;

pub mod dsp;
pub mod rtlsdr;

use dsp::{Slice, C32};

/// The part of SpyServer's protocol (spyserver_protocol.h) this server speaks.
pub mod proto {
    pub const VERSION: u32 = (2 << 24) | 1700;
    pub const MAX_COMMAND_BODY: usize = 256;
    pub const MAX_MESSAGE_BODY: usize = 1 << 20;

    pub const CMD_HELLO: u32 = 0;
    pub const CMD_SET_SETTING: u32 = 2;
    pub const CMD_PING: u32 = 3;

    pub const SETTING_STREAMING_MODE: u32 = 0;
    pub const SETTING_STREAMING_ENABLED: u32 = 1;
    pub const SETTING_GAIN: u32 = 2;
    pub const SETTING_IQ_FORMAT: u32 = 100;
    pub const SETTING_IQ_FREQUENCY: u32 = 101;
    pub const SETTING_IQ_DECIMATION: u32 = 102;
    pub const SETTING_IQ_DIGITAL_GAIN: u32 = 103;

    pub const STREAM_TYPE_STATUS: u32 = 0;
    pub const STREAM_TYPE_IQ: u32 = 1;

    pub const FORMAT_UINT8: u32 = 1;
    pub const FORMAT_INT16: u32 = 2;
    pub const FORMAT_FLOAT: u32 = 4;

    pub const MSG_DEVICE_INFO: u32 = 0;
    pub const MSG_CLIENT_SYNC: u32 = 1;
    pub const MSG_PONG: u32 = 2;
    pub const MSG_UINT8_IQ: u32 = 100;
    pub const MSG_INT16_IQ: u32 = 101;
    pub const MSG_FLOAT_IQ: u32 = 103;

    pub const DEVICE_RTLSDR: u32 = 3;
}
use proto::*;

/// Blocks a client may have queued before it gets none (a slow link must
/// not hold up the stick or the other clients).
const MAX_QUEUED: usize = 8;
/// Lowest slice rate offered (SpyServer offers 9375 S/s at 2.4 MS/s).
const MIN_SLICE_RATE: u32 = 8000;
const MAX_DIGITAL_GAIN: u32 = 60;

#[derive(Default)]
pub struct DeviceInfo {
    pub serial: u32,
    /// tuner gains in tenths of dB, the protocol's gain index points in here
    pub gains: Vec<i32>,
    pub min_freq: u32,
    pub max_freq: u32,
}

/// Receives the stick's raw interleaved u8 I/Q.
pub type Sink = Box<dyn FnMut(&[u8]) + Send>;

/// An open, streaming stick. Dropping it stops streaming and releases it.
pub trait Device: Send {
    fn info(&self) -> &DeviceInfo;
    fn set_center(&mut self, hz: u32) -> io::Result<()>;
    fn set_gain(&mut self, index: usize) -> io::Result<()>;
}

pub trait Opener: Send + Sync {
    fn open(&self, center: u32, sink: Sink) -> io::Result<Box<dyn Device>>;
}

pub struct Config {
    pub sample_rate: u32,
    /// stick center until a client moves it
    pub center: u32,
    /// gain until a client sets one, the nearest tuner gain is used
    pub gain_db: f32,
}

enum Out {
    Msg {
        kind: u32,
        stream: u32,
        body: Vec<u8>,
    },
    Iq {
        block: Arc<Vec<C32>>,
        offset: f64,
        decimation: u32,
        format: u32,
        gain_db: u32,
    },
}

struct Client {
    tx: Sender<Out>,
    queued: Arc<AtomicUsize>,
    freq: u32,
    decimation: u32,
    format: u32,
    digital_gain: u32,
    mode: u32,
    streaming: bool,
}

struct State {
    center: u32,
    gain: Option<u32>,
    serial: u32,
    gain_count: u32,
    min_freq: u32,
    max_freq: u32,
    clients: HashMap<u64, Client>,
}

pub struct Server {
    cfg: Config,
    stages: u32,
    opener: Box<dyn Opener>,
    // lock order: dev, then state; the stick's callback takes only state
    dev: Mutex<Option<Box<dyn Device>>>,
    state: Mutex<State>,
    next_id: AtomicU64,
}

fn put(buf: &mut Vec<u8>, words: &[u32]) {
    for w in words {
        buf.extend_from_slice(&w.to_le_bytes());
    }
}

fn read_command(sock: &mut impl Read) -> io::Result<(u32, Vec<u8>)> {
    let mut hdr = [0; 8];
    sock.read_exact(&mut hdr)?;
    let cmd = u32::from_le_bytes(hdr[0..4].try_into().unwrap());
    let len = u32::from_le_bytes(hdr[4..8].try_into().unwrap()) as usize;
    if len > MAX_COMMAND_BODY {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("command body of {len} bytes"),
        ));
    }
    let mut body = vec![0; len];
    sock.read_exact(&mut body)?;
    Ok((cmd, body))
}

fn word(b: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(b[4 * i..4 * i + 4].try_into().unwrap())
}

impl Server {
    pub fn new(cfg: Config, opener: Box<dyn Opener>) -> Arc<Self> {
        let stages = (1..31)
            .take_while(|i| cfg.sample_rate >> i >= MIN_SLICE_RATE)
            .last()
            .unwrap_or(0);
        Arc::new(Server {
            stages,
            opener,
            dev: Mutex::new(None),
            state: Mutex::new(State {
                center: cfg.center,
                gain: None,
                serial: 0,
                gain_count: 0,
                min_freq: 0,
                max_freq: u32::MAX,
                clients: HashMap::new(),
            }),
            next_id: AtomicU64::new(0),
            cfg,
        })
    }

    pub fn serve(self: &Arc<Self>, listener: TcpListener) -> io::Result<()> {
        for conn in listener.incoming() {
            let sock = match conn {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("accept: {e}");
                    continue;
                }
            };
            let srv = self.clone();
            thread::spawn(move || {
                let peer = sock.peer_addr().map(|a| a.to_string()).unwrap_or_default();
                if let Err(e) = srv.handle(sock) {
                    eprintln!("{peer}: {e}");
                }
            });
        }
        Ok(())
    }

    fn handle(self: &Arc<Self>, sock: TcpStream) -> io::Result<()> {
        sock.set_nodelay(true)?;
        let peer = sock.peer_addr()?;
        let mut rd = io::BufReader::new(sock.try_clone()?);
        let (cmd, body) = read_command(&mut rd)?;
        if cmd != CMD_HELLO || body.len() < 4 || word(&body, 0) >> 24 != VERSION >> 24 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "no SpyServer v2 hello",
            ));
        }
        let name = String::from_utf8_lossy(&body[4..]).into_owned();

        let (tx, rx) = mpsc::channel();
        let queued = Arc::new(AtomicUsize::new(0));
        let writer = {
            let (sock, queued, rate) = (
                sock.try_clone()?,
                queued.clone(),
                self.cfg.sample_rate as f64,
            );
            thread::spawn(move || writer(sock, rx, queued, rate))
        };
        let result = self.join(tx, queued).and_then(|(id, n)| {
            eprintln!("{peer} ({name}) connected, {n} clients");
            let r = loop {
                match read_command(&mut rd) {
                    Ok((CMD_SET_SETTING, b)) if b.len() >= 8 => {
                        self.setting(id, word(&b, 0), word(&b, 1))
                    }
                    Ok((CMD_PING, b)) => self.send(id, MSG_PONG, b),
                    Ok(_) => {}
                    Err(e) => break e,
                }
            };
            let n = self.leave(id);
            eprintln!("{peer} ({name}) left, {n} clients");
            match r.kind() {
                io::ErrorKind::UnexpectedEof | io::ErrorKind::ConnectionReset => Ok(()),
                _ => Err(r),
            }
        });
        let _ = sock.shutdown(Shutdown::Both);
        let _ = writer.join();
        result
    }

    /// Registers a client, opening the stick for the first one.
    fn join(
        self: &Arc<Self>,
        tx: Sender<Out>,
        queued: Arc<AtomicUsize>,
    ) -> io::Result<(u64, usize)> {
        let mut dev = self.dev.lock().unwrap();
        if dev.is_none() {
            let center = self.state.lock().unwrap().center;
            let srv = Arc::downgrade(self);
            let mut d = self.opener.open(
                center,
                Box::new(move |raw| {
                    if let Some(srv) = srv.upgrade() {
                        srv.distribute(raw)
                    }
                }),
            )?;
            let info = d.info();
            let mut st = self.state.lock().unwrap();
            let gain = st.gain.unwrap_or_else(|| {
                let want = (self.cfg.gain_db * 10.0) as i32;
                (0..info.gains.len())
                    .min_by_key(|&i| (info.gains[i] - want).abs())
                    .unwrap_or(0) as u32
            });
            st.gain = Some(gain);
            st.serial = info.serial;
            st.gain_count = info.gains.len() as u32;
            (st.min_freq, st.max_freq) = (info.min_freq, info.max_freq);
            drop(st);
            d.set_gain(gain as usize)?;
            *dev = Some(d);
        }
        let mut st = self.state.lock().unwrap();
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let client = Client {
            tx,
            queued,
            freq: st.center,
            decimation: 0,
            format: FORMAT_UINT8,
            digital_gain: 0,
            mode: STREAM_TYPE_IQ,
            streaming: false,
        };
        let mut info = Vec::with_capacity(48);
        put(
            &mut info,
            &[
                DEVICE_RTLSDR,
                st.serial,
                self.cfg.sample_rate,
                self.cfg.sample_rate,
                self.stages,
                st.gain_count,
                st.gain_count.saturating_sub(1),
                st.min_freq,
                st.max_freq,
                8, // ADC bits
                0, // minimum IQ decimation
                0, // no forced IQ format
            ],
        );
        let _ = client.tx.send(Out::Msg {
            kind: MSG_DEVICE_INFO,
            stream: STREAM_TYPE_STATUS,
            body: info,
        });
        self.sync(&st, &client);
        st.clients.insert(id, client);
        Ok((id, st.clients.len()))
    }

    /// Removes a client, releasing the stick after the last one.
    fn leave(&self, id: u64) -> usize {
        let mut dev = self.dev.lock().unwrap();
        let mut st = self.state.lock().unwrap();
        st.clients.remove(&id);
        let n = st.clients.len();
        drop(st);
        if n == 0 {
            // stops the stick's thread, which may wait for state: not held here
            *dev = None;
        }
        n
    }

    fn send(&self, id: u64, kind: u32, body: Vec<u8>) {
        if let Some(c) = self.state.lock().unwrap().clients.get(&id) {
            let _ = c.tx.send(Out::Msg {
                kind,
                stream: STREAM_TYPE_STATUS,
                body,
            });
        }
    }

    /// The IQ center frequencies a slice of `decimation` can have.
    fn iq_range(&self, st: &State, decimation: u32) -> (u32, u32) {
        let rate = self.cfg.sample_rate as i64;
        let span = rate / 2 - (rate >> (decimation + 1));
        let c = st.center as i64;
        (
            (c - span).max(st.min_freq as i64) as u32,
            (c + span).min(st.max_freq as i64) as u32,
        )
    }

    fn sync(&self, st: &State, c: &Client) {
        let (lo, hi) = self.iq_range(st, c.decimation);
        let mut body = Vec::with_capacity(36);
        put(
            &mut body,
            &[
                1,
                st.gain.unwrap_or(0),
                st.center,
                c.freq,
                c.freq,
                lo,
                hi,
                lo,
                hi,
            ],
        );
        let _ = c.tx.send(Out::Msg {
            kind: MSG_CLIENT_SYNC,
            stream: STREAM_TYPE_STATUS,
            body,
        });
    }

    fn setting(&self, id: u64, setting: u32, value: u32) {
        let mut st = self.state.lock().unwrap();
        let Some(c) = st.clients.get_mut(&id) else {
            return;
        };
        match setting {
            SETTING_STREAMING_MODE => c.mode = value,
            SETTING_STREAMING_ENABLED => c.streaming = value != 0,
            SETTING_IQ_FORMAT => c.format = value,
            SETTING_IQ_DIGITAL_GAIN => c.digital_gain = value.min(MAX_DIGITAL_GAIN),
            SETTING_IQ_DECIMATION => {
                c.decimation = value.min(self.stages);
                let freq = c.freq;
                drop(st);
                self.tune(id, freq);
            }
            SETTING_IQ_FREQUENCY => {
                drop(st);
                self.tune(id, value);
            }
            SETTING_GAIN => {
                drop(st);
                self.set_gain(value);
            }
            _ => {} // FFT settings: no FFT stream
        }
    }

    /// Sets a client's IQ center; outside the window the stick follows and
    /// every other client is kept where it fits, else clamped into the window.
    /// The syncs go out only once the stick is at the new center.
    fn tune(&self, id: u64, freq: u32) {
        // the dev lock keeps clients from joining or leaving and the center
        // from moving while the state lock is released for the retune
        let mut dev = self.dev.lock().unwrap();
        let mut st = self.state.lock().unwrap();
        let freq = freq.clamp(st.min_freq, st.max_freq);
        let Some(decimation) = st.clients.get(&id).map(|c| c.decimation) else {
            return;
        };
        let (lo, hi) = self.iq_range(&st, decimation);
        if (lo..=hi).contains(&freq) {
            let c = &mut st.clients.get_mut(&id).unwrap();
            c.freq = freq;
            self.sync(&st, &st.clients[&id]);
            return;
        }
        // the stick's callback needs the state lock: not held during the retune
        drop(st);
        let result = dev.as_mut().map_or(Ok(()), |d| d.set_center(freq));
        let mut st = self.state.lock().unwrap();
        if let Err(e) = result {
            eprintln!("retune to {freq} Hz: {e}");
            if let Some(c) = st.clients.get(&id) {
                self.sync(&st, c);
            }
            return;
        }
        st.center = freq;
        let ranges: Vec<_> = st
            .clients
            .iter()
            .map(|(&k, c)| (k, self.iq_range(&st, c.decimation)))
            .collect();
        for (k, (lo, hi)) in ranges {
            let c = st.clients.get_mut(&k).unwrap();
            c.freq = if k == id { freq } else { c.freq.clamp(lo, hi) };
        }
        for c in st.clients.values() {
            self.sync(&st, c);
        }
    }

    fn set_gain(&self, value: u32) {
        let mut dev = self.dev.lock().unwrap();
        let mut st = self.state.lock().unwrap();
        let gain = value.min(st.gain_count.saturating_sub(1));
        st.gain = Some(gain);
        for c in st.clients.values() {
            self.sync(&st, c);
        }
        drop(st);
        if let Some(Err(e)) = dev.as_mut().map(|d| d.set_gain(gain as usize)) {
            eprintln!("gain {gain}: {e}");
        }
    }

    /// Hands one block of the stick to every streaming client.
    fn distribute(&self, raw: &[u8]) {
        let st = self.state.lock().unwrap();
        let mut block = None;
        for c in st.clients.values() {
            let wants = c.streaming
                && c.mode & STREAM_TYPE_IQ != 0
                && matches!(c.format, FORMAT_UINT8 | FORMAT_INT16 | FORMAT_FLOAT);
            if !wants || c.queued.load(Ordering::Relaxed) >= MAX_QUEUED {
                continue;
            }
            let block = block.get_or_insert_with(|| Arc::new(dsp::from_u8(raw)));
            c.queued.fetch_add(1, Ordering::Relaxed);
            let _ = c.tx.send(Out::Iq {
                block: block.clone(),
                offset: c.freq as f64 - st.center as f64,
                decimation: c.decimation,
                format: c.format,
                gain_db: c.digital_gain,
            });
        }
    }
}

/// Per client: runs its slice and writes every message to its socket.
fn writer(mut sock: TcpStream, rx: Receiver<Out>, queued: Arc<AtomicUsize>, rate: f64) {
    let mut seq = 0u32;
    let mut slice: Option<Slice> = None;
    let mut buf = Vec::new();
    let mut header = |buf: &mut Vec<u8>, kind: u32, stream: u32, len: usize| {
        put(buf, &[VERSION, kind, stream, seq, len as u32]);
        seq = seq.wrapping_add(1);
    };
    for out in rx {
        buf.clear();
        match out {
            Out::Msg { kind, stream, body } => {
                header(&mut buf, kind, stream, body.len());
                buf.extend_from_slice(&body);
            }
            Out::Iq {
                block,
                offset,
                decimation,
                format,
                gain_db,
            } => {
                queued.fetch_sub(1, Ordering::Relaxed);
                let slice = match &mut slice {
                    Some(s) if s.decimation() == decimation => s,
                    _ => slice.insert(Slice::new(rate, decimation)),
                };
                let samples = slice.process(&block, offset);
                // SDR++ and SDR# divide by the gain in the message type's upper 16 bits
                let gain = 10f32.powf(gain_db as f32 / 20.0);
                let (kind, size) = match format {
                    FORMAT_UINT8 => (MSG_UINT8_IQ, 2),
                    FORMAT_INT16 => (MSG_INT16_IQ, 4),
                    _ => (MSG_FLOAT_IQ, 8),
                };
                for chunk in samples.chunks(MAX_MESSAGE_BODY / size) {
                    header(
                        &mut buf,
                        gain_db << 16 | kind,
                        STREAM_TYPE_IQ,
                        chunk.len() * size,
                    );
                    encode(chunk, format, gain, &mut buf);
                }
            }
        }
        if sock.write_all(&buf).is_err() {
            break;
        }
    }
    let _ = sock.shutdown(Shutdown::Both);
}

fn encode(samples: &[C32], format: u32, gain: f32, out: &mut Vec<u8>) {
    match format {
        FORMAT_UINT8 => {
            let g = gain * 128.0;
            out.extend(samples.iter().flat_map(|s| {
                [s.re, s.im].map(|x| (x * g + 128.0).round().clamp(0.0, 255.0) as u8)
            }))
        }
        FORMAT_INT16 => {
            let g = gain * 32768.0;
            for s in samples {
                for x in [s.re, s.im] {
                    out.extend_from_slice(
                        &((x * g).round().clamp(-32768.0, 32767.0) as i16).to_le_bytes(),
                    );
                }
            }
        }
        _ => {
            for s in samples {
                out.extend_from_slice(&(s.re * gain).to_le_bytes());
                out.extend_from_slice(&(s.im * gain).to_le_bytes());
            }
        }
    }
}
