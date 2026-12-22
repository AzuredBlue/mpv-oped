//! Chromaprint's default fingerprint (algorithm 2), computed as audio arrives.
//!
//! 11025 Hz mono in, one 32-bit value per 1365 samples (0.124 s) out. Every
//! value summarises 16 overlapping FFT frames, about 2.2 s of audio.

pub const SAMPLE_RATE: u32 = 11025;
const FRAME: usize = 4096;
/// Samples between two values.
pub const HOP: usize = FRAME / 3;
/// Seconds between two values.
pub const ITEM: f64 = HOP as f64 / SAMPLE_RATE as f64;
/// FFT frames per value.
const SPAN: usize = 16;
/// Samples of audio one value covers.
pub const CONTEXT: usize = HOP * (SPAN - 1) + FRAME;

const BANDS: usize = 12;
const SMOOTH: [f64; 5] = [0.25, 0.75, 1.0, 0.75, 0.25];

/// Filter shape, first band, height, width, and quantizer thresholds.
type Classifier = (u8, usize, usize, usize, [f64; 3]);

#[rustfmt::skip]
const CLASSIFIERS: [Classifier; 16] = [
    (0,  4, 3, 15, [ 1.98215,    2.35817,    2.63523]),
    (4,  4, 6, 15, [-1.03809,   -0.651211,  -0.282167]),
    (1,  0, 4, 16, [-0.298702,   0.119262,   0.558497]),
    (3,  8, 2, 12, [-0.105439,   0.0153946,  0.135898]),
    (3,  4, 4,  8, [-0.142891,   0.0258736,  0.200632]),
    (4,  0, 3,  5, [-0.826319,  -0.590612,  -0.368214]),
    (1,  2, 2,  9, [-0.557409,  -0.233035,   0.0534525]),
    (2,  7, 3,  4, [-0.0646826,  0.00620476, 0.0784847]),
    (2,  6, 2, 16, [-0.192387,  -0.029699,   0.215855]),
    (2,  1, 3,  2, [-0.0397818, -0.00568076, 0.0292026]),
    (5, 10, 1, 15, [-0.53823,   -0.369934,  -0.190235]),
    (3,  6, 2, 10, [-0.124877,   0.0296483,  0.139239]),
    (2,  1, 1, 14, [-0.101475,   0.0225617,  0.231971]),
    (3,  5, 6,  4, [-0.0799915, -0.00729616, 0.063262]),
    (1,  9, 2, 12, [-0.272556,   0.019424,   0.302559]),
    (3,  4, 2, 14, [-0.164292,  -0.0321188,  0.0846339]),
];

pub struct Fingerprinter {
    fft: Fft,
    window: Vec<f32>,
    /// Which chroma band each FFT bin belongs to, for the bins in range.
    bin_band: Vec<(usize, u8)>,
    pending: Vec<f32>,
    /// Last chroma rows, for the temporal smoothing.
    rows: Vec<[f64; BANDS]>,
    /// Summed-area table of the smoothed, normalised chroma image.
    integral: Vec<[f64; BANDS + 1]>,
    pub items: Vec<u32>,
}

impl Default for Fingerprinter {
    fn default() -> Self {
        Self::new()
    }
}

impl Fingerprinter {
    pub fn new() -> Self {
        let bin = |hz: f64| (FRAME as f64 * hz / SAMPLE_RATE as f64).round() as usize;
        let bin_band = (bin(28.0).max(1)..bin(3520.0).min(FRAME / 2))
            .map(|i| {
                let hz = i as f64 * SAMPLE_RATE as f64 / FRAME as f64;
                let octave = (hz / (440.0 / 16.0)).log2();
                (i, (BANDS as f64 * (octave - octave.floor())) as u8)
            })
            .collect();
        let window = (0..FRAME)
            .map(|i| {
                let x = i as f64 * 2.0 * std::f64::consts::PI / (FRAME - 1) as f64;
                ((0.54 - 0.46 * x.cos()) / i16::MAX as f64) as f32
            })
            .collect();
        Self {
            fft: Fft::new(FRAME / 2),
            window,
            bin_band,
            pending: Vec::new(),
            rows: Vec::new(),
            integral: vec![[0.0; BANDS + 1]],
            items: Vec::new(),
        }
    }

    pub fn push(&mut self, samples: &[i16]) {
        self.pending.extend(samples.iter().map(|&s| s as f32));
        let mut at = 0;
        while at + FRAME <= self.pending.len() {
            self.frame(at);
            at += HOP;
        }
        self.pending.drain(..at);
    }

    fn frame(&mut self, at: usize) {
        let energy = self
            .fft
            .energies(&self.pending[at..at + FRAME], &self.window);
        let mut chroma = [0.0f64; BANDS];
        for &(bin, band) in &self.bin_band {
            chroma[band as usize] += energy[bin] as f64;
        }
        self.rows.push(chroma);
        if self.rows.len() < SMOOTH.len() {
            return;
        }
        let mut row = [0.0f64; BANDS];
        for (weight, source) in SMOOTH.iter().zip(&self.rows) {
            for (r, s) in row.iter_mut().zip(source) {
                *r += weight * s;
            }
        }
        self.rows.remove(0);
        let norm = row.iter().map(|v| v * v).sum::<f64>().sqrt();
        for v in &mut row {
            *v = if norm < 0.01 { 0.0 } else { *v / norm };
        }

        let above = *self.integral.last().unwrap();
        let mut sums = [0.0; BANDS + 1];
        let mut left = 0.0;
        for (i, v) in row.iter().enumerate() {
            left += v;
            sums[i + 1] = above[i + 1] + left;
        }
        self.integral.push(sums);
        if self.integral.len() > SPAN {
            self.items.push(subfingerprint(&self.integral));
            self.integral.remove(0);
        }
    }
}

fn subfingerprint(integral: &[[f64; BANDS + 1]]) -> u32 {
    let area = |x1: usize, y1: usize, x2: usize, y2: usize| {
        integral[x2][y2] - integral[x1][y2] - integral[x2][y1] + integral[x1][y1]
    };
    let mut bits = 0;
    for &(shape, y, h, w, thresholds) in &CLASSIFIERS {
        let (top, all) = (y + h, area(0, y, w, y + h));
        let a = match shape {
            0 => all,
            1 => area(0, y + h / 2, w, top),
            2 => area(w / 2, y, w, top),
            3 => area(0, y + h / 2, w / 2, top) + area(w / 2, y, w, y + h / 2),
            4 => area(0, y + h / 3, w, y + 2 * (h / 3)),
            _ => area(w / 3, y, 2 * (w / 3), top),
        };
        let b = if shape == 0 { 0.0 } else { all - a };
        let value = ((1.0 + a) / (1.0 + b)).ln();
        let level = thresholds.iter().filter(|&&t| value >= t).count();
        bits = bits << 2 | [0, 1, 3, 2][level];
    }
    bits
}

/// Real FFT of 2n samples through a complex FFT of n.
struct Fft {
    n: usize,
    reversed: Vec<u32>,
    /// Twiddles of every radix-2 stage, one after another.
    twiddles: Vec<(f32, f32)>,
    split: Vec<(f32, f32)>,
    re: Vec<f32>,
    im: Vec<f32>,
    energy: Vec<f32>,
}

impl Fft {
    fn new(n: usize) -> Self {
        let bits = n.trailing_zeros();
        let unit = |k: usize, of: usize| {
            let a = -2.0 * std::f64::consts::PI * k as f64 / of as f64;
            (a.cos() as f32, a.sin() as f32)
        };
        let mut twiddles = Vec::new();
        let mut half = 1;
        while half < n {
            twiddles.extend((0..half).map(|k| unit(k, 2 * half)));
            half *= 2;
        }
        Self {
            n,
            reversed: (0..n as u32)
                .map(|i| i.reverse_bits() >> (32 - bits))
                .collect(),
            twiddles,
            split: (0..=n).map(|k| unit(k, 2 * n)).collect(),
            re: vec![0.0; n],
            im: vec![0.0; n],
            energy: vec![0.0; n + 1],
        }
    }

    fn energies(&mut self, input: &[f32], window: &[f32]) -> &[f32] {
        let n = self.n;
        for (i, &r) in self.reversed.iter().enumerate() {
            let s = 2 * r as usize;
            self.re[i] = input[s] * window[s];
            self.im[i] = input[s + 1] * window[s + 1];
        }
        let mut twiddles = &self.twiddles[..];
        let mut half = 1;
        while half < n {
            let (stage, rest) = twiddles.split_at(half);
            twiddles = rest;
            for (re, im) in self
                .re
                .chunks_exact_mut(2 * half)
                .zip(self.im.chunks_exact_mut(2 * half))
            {
                let (re0, re1) = re.split_at_mut(half);
                let (im0, im1) = im.split_at_mut(half);
                for k in 0..half {
                    let (wr, wi) = stage[k];
                    let tr = re1[k] * wr - im1[k] * wi;
                    let ti = re1[k] * wi + im1[k] * wr;
                    re1[k] = re0[k] - tr;
                    im1[k] = im0[k] - ti;
                    re0[k] += tr;
                    im0[k] += ti;
                }
            }
            half *= 2;
        }
        for k in 0..=n {
            let (a, b) = (k % n, (n - k) % n);
            let (er, ei) = (
                0.5 * (self.re[a] + self.re[b]),
                0.5 * (self.im[a] - self.im[b]),
            );
            let (or, oi) = (
                0.5 * (self.im[a] + self.im[b]),
                0.5 * (self.re[b] - self.re[a]),
            );
            let (wr, wi) = self.split[k];
            let re = er + or * wr - oi * wi;
            let im = ei + or * wi + oi * wr;
            self.energy[k] = re * re + im * im;
        }
        &self.energy
    }
}
