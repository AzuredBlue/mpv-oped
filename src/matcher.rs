//! Finds stretches of audio shared by two fingerprints.
//!
//! Two episodes line up at one of (n + m) alignments. Each alignment is first
//! probed at sparse blocks, which rejects almost all of them, and only the rest
//! are scored value by value.

use crate::chroma::ITEM;

/// Values that differ by fewer bits than this count towards a match. Shared
/// audio differs by 1-3 bits out of 32, unrelated audio by about 15.
const NEUTRAL: i32 = 8;
/// Fingerprint of digital silence. It matches any other silence, so it never
/// counts for or against anything.
pub const SILENCE: u32 = 627964279;

const PROBE: usize = 16;
const PROBE_STRIDE: usize = 64;
/// Bit errors a probe may have, for a stretch that may be partly covered by speech.
const PROBE_MAX: u32 = 7 * PROBE as u32;
/// Shorter stretches than this are not looked for (two whole probes).
pub const MIN_ITEMS: usize = 2 * PROBE_STRIDE + PROBE;

/// `len` values of `a` from `a_start` match `b` from `b_start`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Run {
    pub a_start: usize,
    pub b_start: usize,
    pub len: usize,
    /// Mean differing bits per value.
    pub error: f32,
    pub score: i32,
}

impl Run {
    pub fn a_end(&self) -> usize {
        self.a_start + self.len
    }
    pub fn seconds(&self) -> f64 {
        self.len as f64 * ITEM
    }
}

#[inline(always)]
fn probe_alignment_generic(a: &[u32], b: &[u32]) -> bool {
    let mut at = 0;
    while at + PROBE <= a.len() {
        let (x, y) = (&a[at..at + PROBE], &b[at..at + PROBE]);
        let mut errors = 0;
        for i in 0..PROBE {
            errors += (x[i] ^ y[i]).count_ones();
        }
        if errors <= PROBE_MAX {
            return true;
        }
        at += PROBE_STRIDE;
    }
    false
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx512f,avx512vl,avx512vpopcntdq")]
fn probe_alignment_avx512(a: &[u32], b: &[u32]) -> bool {
    probe_alignment_generic(a, b)
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,popcnt")]
fn probe_alignment_avx2(a: &[u32], b: &[u32]) -> bool {
    probe_alignment_generic(a, b)
}

/// Picks the widest instructions this CPU has.
fn probe_function() -> impl Fn(&[u32], &[u32]) -> bool {
    #[cfg(target_arch = "x86_64")]
    let level =
        if is_x86_feature_detected!("avx512vpopcntdq") && is_x86_feature_detected!("avx512vl") {
            2
        } else if is_x86_feature_detected!("avx2") {
            1
        } else {
            0
        };
    move |a, b| {
        // SAFETY: the features were detected above.
        #[cfg(target_arch = "x86_64")]
        match level {
            2 => return unsafe { probe_alignment_avx512(a, b) },
            1 => return unsafe { probe_alignment_avx2(a, b) },
            _ => {}
        }
        probe_alignment_generic(a, b)
    }
}

/// All shared stretches of at least `min` values, best first. Stretches of `a`
/// overlapping a better one are left out.
pub fn runs(a: &[u32], b: &[u32], min: usize) -> Vec<Run> {
    let min = min.max(MIN_ITEMS);
    let (n, m) = (a.len(), b.len());
    if n < min || m < min {
        return Vec::new();
    }
    let probe = probe_function();
    let mut found = Vec::new();
    for shift in 0..=(n - min) + (m - min) {
        // Walk from "a late in b" to "b late in a".
        let (i, j) = if shift <= n - min {
            (n - min - shift, 0)
        } else {
            (0, shift - (n - min))
        };
        let len = (n - i).min(m - j);
        let (x, y) = (&a[i..i + len], &b[j..j + len]);
        if probe(x, y) {
            score_alignment(x, y, i, j, min, &mut found);
        }
    }
    found.sort_by_key(|r: &Run| std::cmp::Reverse(r.score));
    let mut kept: Vec<Run> = Vec::new();
    for r in found {
        if kept
            .iter()
            .all(|k| r.a_end() <= k.a_start || k.a_end() <= r.a_start)
        {
            kept.push(r);
        }
    }
    kept
}

/// Finds the maximal-scoring stretches on one alignment. A stretch ends for
/// good once it has lost `DROP`, so a few seconds of speech over the music do
/// not split it but a longer interruption does.
fn score_alignment(a: &[u32], b: &[u32], i: usize, j: usize, min: usize, out: &mut Vec<Run>) {
    const DROP: i32 = 40 * NEUTRAL;
    let (mut sum, mut best, mut start, mut end) = (0i32, 0i32, 0usize, 0usize);
    let mut close = |start: usize, end: usize, best: i32| {
        if end - start >= min {
            let errors: u32 = (start..end).map(|k| (a[k] ^ b[k]).count_ones()).sum();
            out.push(Run {
                a_start: i + start,
                b_start: j + start,
                len: end - start,
                error: errors as f32 / (end - start) as f32,
                score: best,
            });
        }
    };
    for k in 0..a.len() {
        let gain = if a[k] == SILENCE && b[k] == SILENCE {
            0
        } else {
            NEUTRAL - (a[k] ^ b[k]).count_ones() as i32
        };
        sum += gain;
        if sum > best {
            best = sum;
            end = k + 1;
        }
        if sum <= 0 || sum < best - DROP {
            if best > 0 {
                close(start, end, best);
            }
            (sum, best, start, end) = (0, 0, k + 1, k + 1);
        }
    }
    if best > 0 {
        close(start, end, best);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn noise(seed: u32, n: usize) -> Vec<u32> {
        let mut state = seed;
        (0..n)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                state
            })
            .collect()
    }

    /// Two episodes sharing `song`, at 500 in the first and at 900 in the second.
    fn pair(song: &[u32]) -> (Vec<u32>, Vec<u32>) {
        let (mut a, mut b) = (noise(1, 3000), noise(2, 3000));
        a[500..500 + song.len()].copy_from_slice(song);
        b[900..900 + song.len()].copy_from_slice(song);
        (a, b)
    }

    #[test]
    fn finds_shared_audio_despite_bit_errors() {
        let (a, mut b) = pair(&noise(3, 700));
        for v in &mut b {
            *v ^= 0b1001_0000_0010; // 3 of 32 bits
        }
        let found = runs(&a, &b, 0);
        assert_eq!(found.len(), 1);
        assert!(found[0].a_start.abs_diff(500) < 5 && found[0].a_end().abs_diff(1200) < 5);
        assert_eq!(found[0].b_start - found[0].a_start, 400);
    }

    #[test]
    fn speech_over_the_music_does_not_split_a_run() {
        let (a, mut b) = pair(&noise(3, 700));
        b[1200..1230].copy_from_slice(&noise(4, 30));
        assert_eq!(runs(&a, &b, 0).len(), 1);
    }

    #[test]
    fn unrelated_audio_and_silence_do_not_match() {
        assert_eq!(runs(&noise(1, 5000), &noise(2, 5000), 0), []);
        assert_eq!(runs(&[SILENCE; 2000], &[SILENCE; 2000], 0), []);
    }
}
