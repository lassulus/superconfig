//! The stick through librtlsdr (rtl-sdr-blog for the V4).

use crate::{Device, DeviceInfo, Opener, Sink};
use std::ffi::{c_char, c_int, c_uchar, c_void, CStr};
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

#[repr(C)]
struct RtlDev {
    _private: [u8; 0],
}

type ReadCallback = extern "C" fn(*mut c_uchar, u32, *mut c_void);

#[link(name = "rtlsdr")]
extern "C" {
    fn rtlsdr_open(dev: *mut *mut RtlDev, index: u32) -> c_int;
    fn rtlsdr_close(dev: *mut RtlDev) -> c_int;
    fn rtlsdr_set_sample_rate(dev: *mut RtlDev, rate: u32) -> c_int;
    fn rtlsdr_set_center_freq(dev: *mut RtlDev, freq: u32) -> c_int;
    fn rtlsdr_set_freq_correction(dev: *mut RtlDev, ppm: c_int) -> c_int;
    fn rtlsdr_get_tuner_type(dev: *mut RtlDev) -> c_int;
    fn rtlsdr_get_tuner_gains(dev: *mut RtlDev, gains: *mut c_int) -> c_int;
    fn rtlsdr_set_tuner_gain_mode(dev: *mut RtlDev, manual: c_int) -> c_int;
    fn rtlsdr_set_tuner_gain(dev: *mut RtlDev, gain: c_int) -> c_int;
    fn rtlsdr_get_usb_strings(
        dev: *mut RtlDev,
        m: *mut c_char,
        p: *mut c_char,
        s: *mut c_char,
    ) -> c_int;
    fn rtlsdr_reset_buffer(dev: *mut RtlDev) -> c_int;
    fn rtlsdr_read_async(
        dev: *mut RtlDev,
        cb: ReadCallback,
        ctx: *mut c_void,
        buf_num: u32,
        buf_len: u32,
    ) -> c_int;
    fn rtlsdr_cancel_async(dev: *mut RtlDev) -> c_int;
}

// 64 Ki samples, 27 ms at 2.4 MS/s
const BUF_LEN: u32 = 1 << 17;

fn check(r: c_int, what: &str) -> io::Result<()> {
    if r < 0 {
        return Err(io::Error::other(format!("rtlsdr_{what} failed: {r}")));
    }
    Ok(())
}

/// The device pointer; librtlsdr allows control calls from another thread
/// while read_async runs (rtl_fm and rtl_tcp do that too).
#[derive(Clone, Copy)]
struct Ptr(*mut RtlDev);
unsafe impl Send for Ptr {}

pub struct RtlOpener {
    pub index: u32,
    pub sample_rate: u32,
    pub ppm: i32,
}

/// Tuning range by tuner: librtlsdr has no call for it, these are the
/// limits of its tuner drivers. The R82xx PLL ends at a 1770 MHz LO, minus
/// the 3.57 MHz IF; the Blog V4 upconverts everything below 28.8 MHz by
/// 28.8 MHz in librtlsdr itself (r82xx_set_freq), down to 500 kHz per its spec.
fn freq_range(tuner: c_int, v4: bool) -> (u32, u32) {
    match tuner {
        _ if v4 => (500_000, 1_766_000_000),
        1 => (52_000_000, 2_200_000_000), // E4000
        2 => (22_000_000, 948_600_000),   // FC0012
        3 => (22_000_000, 1_100_000_000), // FC0013
        4 => (146_000_000, 924_000_000),  // FC2580
        _ => (24_000_000, 1_766_000_000), // R820T, R828D
    }
}

impl Opener for RtlOpener {
    fn open(&self, center: u32, sink: Sink) -> io::Result<Box<dyn Device>> {
        let mut raw = std::ptr::null_mut();
        check(unsafe { rtlsdr_open(&mut raw, self.index) }, "open")?;
        let mut dev = RtlDevice {
            dev: Ptr(raw),
            info: DeviceInfo::default(),
            stopping: Arc::new(AtomicBool::new(false)),
            reader: None,
        };
        let d = raw;
        unsafe {
            check(
                rtlsdr_set_sample_rate(d, self.sample_rate),
                "set_sample_rate",
            )?;
            if self.ppm != 0 {
                check(
                    rtlsdr_set_freq_correction(d, self.ppm),
                    "set_freq_correction",
                )?;
            }
            check(rtlsdr_set_tuner_gain_mode(d, 1), "set_tuner_gain_mode")?;
            check(rtlsdr_set_center_freq(d, center), "set_center_freq")?;
            let n = rtlsdr_get_tuner_gains(d, std::ptr::null_mut());
            check(n, "get_tuner_gains")?;
            let mut gains = vec![0; n as usize];
            rtlsdr_get_tuner_gains(d, gains.as_mut_ptr());
            let mut s = [[0 as c_char; 256]; 3];
            let [m, p, sn] = &mut s;
            check(
                rtlsdr_get_usb_strings(d, m.as_mut_ptr(), p.as_mut_ptr(), sn.as_mut_ptr()),
                "get_usb_strings",
            )?;
            let [m, p, sn] = s
                .each_ref()
                .map(|b| CStr::from_ptr(b.as_ptr()).to_string_lossy().into_owned());
            let (min_freq, max_freq) = freq_range(
                rtlsdr_get_tuner_type(d),
                m == "RTLSDRBlog" && p == "Blog V4",
            );
            dev.info = DeviceInfo {
                serial: u32::from_str_radix(&sn, 16).unwrap_or(0),
                gains,
                min_freq,
                max_freq,
            };
            eprintln!("opened {m} {p} serial {sn}, {min_freq}-{max_freq} Hz");
            check(rtlsdr_reset_buffer(d), "reset_buffer")?;
        }

        extern "C" fn callback(buf: *mut c_uchar, len: u32, ctx: *mut c_void) {
            let sink = unsafe { &mut *(ctx as *mut Sink) };
            sink(unsafe { std::slice::from_raw_parts(buf, len as usize) });
        }
        let ptr = dev.dev;
        let stopping = dev.stopping.clone();
        dev.reader = Some(thread::spawn(move || {
            let ptr = ptr;
            let ctx = Box::into_raw(Box::new(sink));
            let r = unsafe { rtlsdr_read_async(ptr.0, callback, ctx as *mut c_void, 0, BUF_LEN) };
            drop(unsafe { Box::from_raw(ctx) });
            if !stopping.load(Ordering::SeqCst) {
                // stick gone: let systemd restart us
                eprintln!("rtlsdr_read_async ended ({r}), exiting");
                std::process::exit(1);
            }
        }));
        Ok(Box::new(dev))
    }
}

struct RtlDevice {
    dev: Ptr,
    info: DeviceInfo,
    stopping: Arc<AtomicBool>,
    reader: Option<JoinHandle<()>>,
}

impl Device for RtlDevice {
    fn info(&self) -> &DeviceInfo {
        &self.info
    }

    fn set_center(&mut self, hz: u32) -> io::Result<()> {
        check(
            unsafe { rtlsdr_set_center_freq(self.dev.0, hz) },
            "set_center_freq",
        )
    }

    fn set_gain(&mut self, index: usize) -> io::Result<()> {
        let gain = self.info.gains.get(index).copied().unwrap_or(0);
        check(
            unsafe { rtlsdr_set_tuner_gain(self.dev.0, gain) },
            "set_tuner_gain",
        )
    }
}

impl Drop for RtlDevice {
    fn drop(&mut self) {
        self.stopping.store(true, Ordering::SeqCst);
        if let Some(reader) = self.reader.take() {
            // cancel only takes effect once read_async runs: repeat until it ended
            while !reader.is_finished() {
                unsafe { rtlsdr_cancel_async(self.dev.0) };
                thread::sleep(Duration::from_millis(10));
            }
            let _ = reader.join();
        }
        unsafe { rtlsdr_close(self.dev.0) };
        eprintln!("closed the stick");
    }
}
