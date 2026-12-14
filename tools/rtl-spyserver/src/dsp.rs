//! Per-client slice of the stick's band: NCO shift to the client's frequency,
//! then a cascade of halfband decimators (one per power-of-two stage).
//!
//! Only the last stage has to be sharp: a stage before it runs at least at
//! 4x the final rate, so the bands that would alias into the final passband
//! (up to 0.4 of the final rate) start at 0.4 of its input rate and a short
//! filter suffices there.

use std::f64::consts::PI;
use std::sync::LazyLock;

#[derive(Clone, Copy, Default, Debug, PartialEq)]
pub struct C32 {
    pub re: f32,
    pub im: f32,
}

/// RTL-SDR bytes (interleaved unsigned I/Q, zero at 127.5) to complex samples in [-1, 1].
pub fn from_u8(raw: &[u8]) -> Vec<C32> {
    static LUT: LazyLock<[f32; 256]> =
        LazyLock::new(|| std::array::from_fn(|i| (i as f32 - 127.5) / 128.0));
    let lut = &*LUT;
    raw.as_chunks::<2>()
        .0
        .iter()
        .map(|&[i, q]| C32 {
            re: lut[i as usize],
            im: lut[q as usize],
        })
        .collect()
}

fn bessel_i0(x: f64) -> f64 {
    let (mut sum, mut term, mut k) = (1.0, 1.0, 1.0);
    while term > 1e-12 * sum {
        term *= (x / (2.0 * k)) * (x / (2.0 * k));
        sum += term;
        k += 1.0;
    }
    sum
}

/// Kaiser-windowed halfband lowpass of 4K-1 taps: the taps at odd offsets
/// 1, 3, .., 2K-1 from the center (the even ones are zero) and the center
/// tap, scaled to unity gain at DC.
fn halfband<const K: usize>(beta: f64) -> ([f32; K], f32) {
    let m = (2 * K - 1) as f64;
    let side: [f64; K] = std::array::from_fn(|j| {
        let n = (2 * j + 1) as f64;
        let x = PI * n / 2.0;
        let w = bessel_i0(beta * (1.0 - (n / m).powi(2)).sqrt()) / bessel_i0(beta);
        0.5 * x.sin() / x * w
    });
    let dc = 0.5 + 2.0 * side.iter().sum::<f64>();
    (side.map(|h| (h / dc) as f32), (0.5 / dc) as f32)
}

// 15 taps, about 68 dB from 0.4 of the input rate on: earlier stages
static SHORT: LazyLock<([f32; 4], f32)> = LazyLock::new(|| halfband(6.0));

// 47 taps, about 74 dB from 0.3 of the input rate on: passband up to 0.4 of
// the output rate
static LONG: LazyLock<([f32; 12], f32)> = LazyLock::new(|| halfband(7.2));

/// Decimate by 2. `buf` holds the last 4K-2 input samples followed by new
/// input; consumes all complete pairs and keeps the history.
fn decimate<const K: usize>(taps: &([f32; K], f32), buf: &mut Vec<C32>, out: &mut Vec<C32>) {
    let (side, center) = taps;
    let len = 4 * K - 1;
    let mut s = 0;
    while s + len <= buf.len() {
        let w = &buf[s..s + len];
        let c = w[2 * K - 1];
        let (mut re, mut im) = (c.re * center, c.im * center);
        for j in 0..K {
            let a = w[2 * K - 2 - 2 * j];
            let b = w[2 * K + 2 * j];
            re += (a.re + b.re) * side[j];
            im += (a.im + b.im) * side[j];
        }
        out.push(C32 { re, im });
        s += 2;
    }
    buf.drain(..s);
}

struct Stage {
    long: bool,
    buf: Vec<C32>,
}

impl Stage {
    fn new(long: bool) -> Self {
        let history = if long { 4 * 12 - 2 } else { 4 * 4 - 2 };
        Stage {
            long,
            buf: vec![C32::default(); history],
        }
    }

    fn run(&mut self, out: &mut Vec<C32>) {
        if self.long {
            decimate(&LONG, &mut self.buf, out)
        } else {
            decimate(&SHORT, &mut self.buf, out)
        }
    }
}

/// Phase-continuous frequency shift by -offset (a signal at +offset ends at DC).
#[derive(Default)]
struct Nco {
    phase: f64, // in turns
}

impl Nco {
    fn mix(&mut self, input: &[C32], offset: f64, rate: f64, out: &mut Vec<C32>) {
        let step = -offset / rate;
        if step == 0.0 {
            out.extend_from_slice(input);
            return;
        }
        let (ws, wc) = (2.0 * PI * step).sin_cos();
        let (ws, wc) = (ws as f32, wc as f32);
        // restart the f32 rotator from the exact f64 phase every chunk
        for chunk in input.chunks(256) {
            let (ps, pc) = (2.0 * PI * self.phase).sin_cos();
            let (mut pr, mut pi) = (pc as f32, ps as f32);
            for x in chunk {
                out.push(C32 {
                    re: x.re * pr - x.im * pi,
                    im: x.re * pi + x.im * pr,
                });
                (pr, pi) = (pr * wc - pi * ws, pr * ws + pi * wc);
            }
            self.phase = (self.phase + step * chunk.len() as f64).rem_euclid(1.0);
        }
    }
}

/// One client's slice: rate / 2^decimation around the stick's center + offset.
pub struct Slice {
    rate: f64,
    decimation: u32,
    nco: Nco,
    stages: Vec<Stage>,
    out: Vec<C32>,
}

impl Slice {
    pub fn new(rate: f64, decimation: u32) -> Self {
        Slice {
            rate,
            decimation,
            nco: Nco::default(),
            stages: (0..decimation)
                .map(|i| Stage::new(i + 1 == decimation))
                .collect(),
            out: Vec::new(),
        }
    }

    pub fn decimation(&self) -> u32 {
        self.decimation
    }

    pub fn process(&mut self, input: &[C32], offset: f64) -> &[C32] {
        self.out.clear();
        let Some((first, _)) = self.stages.split_first_mut() else {
            self.nco.mix(input, offset, self.rate, &mut self.out);
            return &self.out;
        };
        self.nco.mix(input, offset, self.rate, &mut first.buf);
        for i in 0..self.stages.len() {
            let (cur, rest) = self.stages[i..].split_first_mut().unwrap();
            match rest.first_mut() {
                Some(next) => cur.run(&mut next.buf),
                None => cur.run(&mut self.out),
            }
        }
        &self.out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: f64 = 2_400_000.0;

    fn tones(tones: &[(f64, f32)], n: usize, start: usize) -> Vec<C32> {
        (start..start + n)
            .map(|i| {
                tones.iter().fold(C32::default(), |acc, &(f, a)| {
                    let (s, c) = (2.0 * PI * f * i as f64 / RATE).sin_cos();
                    C32 {
                        re: acc.re + a * c as f32,
                        im: acc.im + a * s as f32,
                    }
                })
            })
            .collect()
    }

    /// amplitude of the component at `f` in `x` (sampled at `rate`)
    fn amplitude(x: &[C32], f: f64, rate: f64) -> f64 {
        let (mut re, mut im) = (0.0, 0.0);
        for (i, s) in x.iter().enumerate() {
            let (ps, pc) = (-2.0 * PI * f * i as f64 / rate).sin_cos();
            re += s.re as f64 * pc - s.im as f64 * ps;
            im += s.re as f64 * ps + s.im as f64 * pc;
        }
        (re * re + im * im).sqrt() / x.len() as f64
    }

    /// feeds `input` block-wise, drops the filter settling time
    fn run(slice: &mut Slice, input: &[C32], offset: f64) -> Vec<C32> {
        let mut out = Vec::new();
        for block in input.chunks(16384) {
            out.extend_from_slice(slice.process(block, offset));
        }
        out.split_off(200)
    }

    #[test]
    fn tone_lands_at_its_offset_from_the_slice_center() {
        // tone 310 kHz above the stick's center, slice centered 300 kHz above
        // at 150 kS/s: the tone sits at +10 kHz in the slice
        let input = tones(&[(310_000.0, 0.5)], 1 << 17, 0);
        let mut slice = Slice::new(RATE, 4);
        let out = run(&mut slice, &input, 300_000.0);
        let rate = RATE / 16.0;
        assert_eq!(out.len(), (1 << 17) / 16 - 200);
        let a = amplitude(&out, 10_000.0, rate);
        assert!((a - 0.5).abs() < 0.01, "{a}");
        assert!(amplitude(&out, -10_000.0, rate) < 1e-3);
    }

    #[test]
    fn two_slices_at_different_offsets_from_the_same_blocks() {
        let input = tones(&[(-400_000.0, 0.4), (250_000.0, 0.4)], 1 << 17, 0);
        let mut a = Slice::new(RATE, 6); // 37.5 kS/s
        let mut b = Slice::new(RATE, 3); // 300 kS/s
        let (mut out_a, mut out_b) = (Vec::new(), Vec::new());
        for block in input.chunks(16384) {
            out_a.extend_from_slice(a.process(block, -400_000.0));
            out_b.extend_from_slice(b.process(block, 250_000.0));
        }
        let (out_a, out_b) = (out_a.split_off(100), out_b.split_off(200));
        // each sees its own tone at DC and nothing of the other: the other is
        // far outside its slice
        assert!((amplitude(&out_a, 0.0, RATE / 64.0) - 0.4).abs() < 0.01);
        assert!((amplitude(&out_b, 0.0, RATE / 8.0) - 0.4).abs() < 0.01);
        let rms = |x: &[C32]| {
            (x.iter()
                .map(|s| (s.re * s.re + s.im * s.im) as f64)
                .sum::<f64>()
                / x.len() as f64)
                .sqrt()
        };
        assert!((rms(&out_a) - 0.4).abs() < 0.01);
        assert!((rms(&out_b) - 0.4).abs() < 0.01);
    }

    #[test]
    fn tone_that_would_alias_into_the_passband_is_suppressed() {
        // 150 kS/s slice; a tone at +110 kHz folds to -40 kHz without filtering
        let input = tones(&[(110_000.0, 1.0)], 1 << 17, 0);
        let out = run(&mut Slice::new(RATE, 4), &input, 0.0);
        let a = amplitude(&out, -40_000.0, RATE / 16.0);
        assert!(20.0 * a.log10() < -65.0, "{} dB", 20.0 * a.log10());
    }

    #[test]
    fn full_rate_slice_is_unchanged() {
        let input = tones(&[(100_000.0, 0.5)], 4096, 0);
        assert_eq!(Slice::new(RATE, 0).process(&input, 0.0), &input[..]);
    }

    /// cargo test --release -- --ignored --nocapture: CPU per client at
    /// 2.4 MS/s, shift + decimation + int16 encoding (the u8 conversion is
    /// once per block for all clients, counted here anyway)
    #[test]
    #[ignore]
    fn bench_per_client() {
        let raw: Vec<u8> = (0..1u32 << 17)
            .map(|i| (i.wrapping_mul(2654435761) >> 24) as u8)
            .collect();
        let mut bytes = Vec::new();
        for decimation in [0, 1, 3, 4, 6, 8] {
            let mut slice = Slice::new(RATE, decimation);
            let blocks = 400; // 26.2M samples, 10.9 s of signal
            let start = std::time::Instant::now();
            for _ in 0..blocks {
                let block = from_u8(&raw);
                bytes.clear();
                crate::encode(slice.process(&block, 123_456.0), 2, 1.0, &mut bytes);
            }
            let secs = start.elapsed().as_secs_f64();
            let signal = blocks as f64 * 65536.0 / RATE;
            println!(
                "decimation {decimation}: {:.2}% of one core",
                100.0 * secs / signal
            );
        }
    }
}
