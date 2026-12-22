//! Fingerprints of the parts of an episode that have been read so far.

use crate::chroma::{CONTEXT, Fingerprinter, HOP, ITEM, SAMPLE_RATE};

/// Loudness readings per fingerprint value (one every 25 ms).
const LOUD_PER_ITEM: usize = 5;
const LOUD_HOP: usize = HOP / LOUD_PER_ITEM;
const LOUD_STEP: f64 = LOUD_HOP as f64 / SAMPLE_RATE as f64;
/// Middle of the audio that one value covers, relative to its first sample.
pub const CENTER: f64 = CONTEXT as f64 / SAMPLE_RATE as f64 / 2.0;

/// One contiguous stretch of an episode.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Window {
    /// Time of the first sample.
    pub start: f64,
    pub items: Vec<u32>,
    /// Loudness in dB, 0 for digital silence.
    pub loud: Vec<u8>,
    /// Whether the audio ends with this window.
    pub to_end: bool,
}

impl Window {
    /// Time at the middle of a value.
    pub fn time(&self, item: usize) -> f64 {
        self.start + item as f64 * ITEM + CENTER
    }

    pub fn end(&self) -> f64 {
        self.start + self.loud.len() as f64 * LOUD_STEP
    }

    /// Loudness around a time, averaged over 0.1 s. Silent outside the window.
    pub fn loudness(&self, time: f64) -> f64 {
        let at = ((time - self.start) / LOUD_STEP).round() as isize;
        let sum: u32 = (at - 2..at + 2)
            .map(|i| {
                usize::try_from(i)
                    .ok()
                    .and_then(|i| self.loud.get(i))
                    .map_or(0, |&v| v as u32)
            })
            .sum();
        sum as f64 / 4.0
    }

    /// Where decoding has to resume to add to the end of this window. The last
    /// values need audio beyond it, so that audio is decoded once more.
    pub fn resume(&self) -> f64 {
        self.start + self.items.len() as f64 * ITEM
    }

    /// Adds a window that was decoded from `self.resume()`.
    pub fn append(&mut self, next: Window) {
        self.loud.truncate(self.items.len() * LOUD_PER_ITEM);
        self.items.extend(next.items);
        self.loud.extend(next.loud);
        self.to_end = next.to_end;
    }
}

/// Builds a window from samples as they are decoded.
pub struct Builder {
    window: Window,
    fingerprinter: Fingerprinter,
    pending: Vec<i16>,
}

impl Builder {
    pub fn new(start: f64) -> Self {
        Self {
            window: Window {
                start,
                ..Default::default()
            },
            fingerprinter: Fingerprinter::new(),
            pending: Vec::new(),
        }
    }

    pub fn push(&mut self, samples: &[i16]) {
        self.fingerprinter.push(samples);
        self.window.items.append(&mut self.fingerprinter.items);
        self.pending.extend_from_slice(samples);
        let whole = self.pending.len() / LOUD_HOP * LOUD_HOP;
        for block in self.pending[..whole].chunks_exact(LOUD_HOP) {
            let energy: f64 = block.iter().map(|&s| (s as f64).powi(2)).sum();
            let rms = (energy / LOUD_HOP as f64).sqrt();
            self.window.loud.push((20.0 * (1.0 + rms).log10()) as u8);
        }
        self.pending.drain(..whole);
    }

    pub fn window(&self) -> &Window {
        &self.window
    }

    pub fn finish(mut self, to_end: bool) -> Window {
        self.window.to_end = to_end;
        self.window
    }
}

/// Everything known about one audio track of one file.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Track {
    pub duration: f64,
    pub head: Option<Window>,
    pub tail: Option<Window>,
}

impl Track {
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = MAGIC.to_vec();
        out.extend(self.duration.to_le_bytes());
        for window in [&self.head, &self.tail] {
            let empty = Window::default();
            let w = window.as_ref().unwrap_or(&empty);
            out.push(window.is_some() as u8 | (w.to_end as u8) << 1);
            out.extend(w.start.to_le_bytes());
            out.extend((w.items.len() as u32).to_le_bytes());
            out.extend((w.loud.len() as u32).to_le_bytes());
            out.extend(w.items.iter().flat_map(|v| v.to_le_bytes()));
            out.extend(&w.loud);
        }
        out
    }

    pub fn from_bytes(bytes: &[u8]) -> Option<Track> {
        let mut r = Reader(bytes.strip_prefix(MAGIC)?);
        let duration = r.f64()?;
        let mut window = || -> Option<Option<Window>> {
            let flags = r.take(1)?[0];
            let start = r.f64()?;
            let (items, loud) = (r.u32()? as usize, r.u32()? as usize);
            let w = Window {
                start,
                items: r.u32s(items)?,
                loud: r.take(loud)?.to_vec(),
                to_end: flags & 2 != 0,
            };
            Some((flags & 1 != 0).then_some(w))
        };
        Some(Track {
            duration,
            head: window()?,
            tail: window()?,
        })
    }
}

const MAGIC: &[u8] = b"oped-track-1\n";

/// Reads little-endian values and fails on truncated input.
pub struct Reader<'a>(pub &'a [u8]);

impl<'a> Reader<'a> {
    pub fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let (head, rest) = self.0.split_at_checked(n)?;
        self.0 = rest;
        Some(head)
    }
    pub fn f64(&mut self) -> Option<f64> {
        Some(f64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
    pub fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }
    pub fn u32s(&mut self, n: usize) -> Option<Vec<u32>> {
        let bytes = self.take(n.checked_mul(4)?)?;
        Some(
            bytes
                .chunks_exact(4)
                .map(|b| u32::from_le_bytes(b.try_into().unwrap()))
                .collect(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn noise(n: usize) -> Vec<i16> {
        let mut state = 1u32;
        (0..n)
            .map(|_| {
                state = state.wrapping_mul(1664525).wrapping_add(1013904223);
                (state >> 18) as i16
            })
            .collect()
    }

    #[test]
    fn appending_equals_reading_at_once() {
        let audio = noise(SAMPLE_RATE as usize * 40);
        let mut whole = Builder::new(0.0);
        whole.push(&audio);
        let whole = whole.finish(true);

        let mut first = Builder::new(0.0);
        first.push(&audio[..SAMPLE_RATE as usize * 17]);
        let mut joined = first.finish(false);
        let resume = (joined.resume() * SAMPLE_RATE as f64).round() as usize;
        let mut second = Builder::new(joined.resume());
        second.push(&audio[resume..]);
        joined.append(second.finish(true));
        assert_eq!(joined, whole);
    }

    #[test]
    fn survives_a_round_trip_and_rejects_damage() {
        let mut b = Builder::new(3.5);
        b.push(&noise(60000));
        let track = Track {
            duration: 1420.5,
            head: None,
            tail: Some(b.finish(true)),
        };
        let bytes = track.to_bytes();
        assert_eq!(Track::from_bytes(&bytes), Some(track));
        assert_eq!(Track::from_bytes(&bytes[..bytes.len() - 1]), None);
        assert_eq!(Track::from_bytes(b"junk"), None);
    }
}
