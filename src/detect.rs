//! Finds the opening or the ending of one episode.
//!
//! Order of work, cheapest first: the result cache, the show's templates, then
//! comparing with other episodes. Audio is read in two steps, a normal window
//! and a wide one, and reading stops as soon as the answer is certain.

use crate::cache::{Cache, Template, signature};
use crate::chroma::ITEM;
use crate::decode::{Decoder, Pick};
use crate::matcher::{self, Run};
use crate::show;
use crate::track::{Builder, CENTER, Track, Window};
use std::collections::HashMap;
use std::ops::ControlFlow;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind {
    Op,
    Ed,
}

impl Kind {
    pub fn name(self) -> &'static str {
        match self {
            Kind::Op => "op",
            Kind::Ed => "ed",
        }
    }

    /// Seconds to read from the start or from the end: normal, then wide.
    /// In 1000 episodes with known chapters, the normal window holds 95% of the
    /// sections and the wide one 99%.
    fn windows(self) -> [f64; 2] {
        match self {
            Kind::Op => [360.0, 720.0],
            Kind::Ed => [240.0, 480.0],
        }
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Section {
    pub start: f64,
    pub end: f64,
}

impl Section {
    fn length(self) -> f64 {
        self.end - self.start
    }
    fn near(self, other: Section) -> bool {
        (self.start - other.start).abs() < 2.0 && (self.end - other.end).abs() < 2.0
    }
}

#[derive(Clone, PartialEq, Debug)]
pub enum Outcome {
    Found(Section),
    Nothing,
}

pub struct Report {
    pub outcome: Outcome,
    /// What settled it: "cache", "template", "episodes" or a reason for nothing.
    pub how: &'static str,
    /// Seconds of audio decoded.
    pub decoded: f64,
}

/// Films have no OP and are not worth reading; clips are too short to have one.
const EPISODE: std::ops::Range<f64> = 240.0..4200.0;
/// Lengths a section can have. Shorter shared audio is a logo, a sponsor card or
/// an eyecatch, longer is the same episode twice.
const LENGTH: std::ops::Range<f64> = 40.0..240.0;
/// TV sections are cut to these lengths, give or take a few frames.
const STANDARD: [f64; 2] = [90.0, 60.05];
/// Other episodes to compare with in the normal and in the wide window.
const EPISODES: [usize; 2] = [2, 4];
/// Mean bit errors up to which music is still recognisable under speech.
/// Unrelated audio stays above 13 over a few seconds.
const AUDIBLE: f64 = 12.0;
/// Values averaged for that (3 s).
const BLOCK: usize = 24;

pub struct Finder<'a> {
    pub cache: &'a Cache,
    pub decoder: Decoder,
    pub pick: Pick,
    tracks: HashMap<PathBuf, Track>,
    decoded: f64,
}

struct Candidate {
    section: Section,
    /// Episodes that share it.
    votes: Vec<PathBuf>,
}

impl<'a> Finder<'a> {
    pub fn new(cache: &'a Cache, decoder: Decoder, pick: Pick) -> Self {
        Self {
            cache,
            decoder,
            pick,
            tracks: HashMap::new(),
            decoded: 0.0,
        }
    }

    /// What a "nothing" depends on: the episodes and templates there are.
    fn evidence(&self, siblings: &[(f32, PathBuf)], templates: &[Template]) -> u64 {
        let mut text = format!("{}", templates.len());
        for (_, path) in siblings {
            text += &format!("|{}", path.display());
        }
        signature(&text)
    }

    /// Result from an earlier run, without reading any audio.
    pub fn cached(&self, file: &Path, kind: Kind) -> Option<Outcome> {
        let episode = show::parse(file)?;
        let key = self.key(file)?;
        let siblings = show::siblings(file, &episode);
        let templates = self.cache.templates(&episode.show, &self.pick.language);
        self.cache
            .outcome(&key, kind, self.evidence(&siblings, &templates))
    }

    fn key(&self, file: &Path) -> Option<PathBuf> {
        self.cache.key(file, &self.pick.language, self.pick.id)
    }

    pub fn find(&mut self, file: &Path, kind: Kind) -> Result<Report, String> {
        let report = |outcome, how, decoded| {
            Ok(Report {
                outcome,
                how,
                decoded,
            })
        };
        let Some(episode) = show::parse(file) else {
            return report(Outcome::Nothing, "not an episode", 0.0);
        };
        let key = self.key(file).ok_or("cannot read the file")?;
        let siblings = show::siblings(file, &episode);
        let mut templates = self.cache.templates(&episode.show, &self.pick.language);
        let evidence = self.evidence(&siblings, &templates);
        if let Some(outcome) = self.cache.outcome(&key, kind, evidence) {
            return report(outcome, "cache", 0.0);
        }
        if siblings.is_empty() && templates.is_empty() {
            return report(Outcome::Nothing, "nothing to compare with", 0.0);
        }

        let (section, how) = match self.search(file, kind, &siblings, &mut templates)? {
            Some((section, how)) => (Some(section), how),
            None => (None, "no match"),
        };
        let outcome = section.map_or(Outcome::Nothing, Outcome::Found);
        if section.is_some() {
            self.cache
                .save_templates(&episode.show, &self.pick.language, &templates);
        }
        let evidence = self.evidence(&siblings, &templates);
        self.cache.save_outcome(&key, kind, evidence, &outcome);
        report(outcome, how, self.decoded)
    }

    fn search(
        &mut self,
        file: &Path,
        kind: Kind,
        siblings: &[(f32, PathBuf)],
        templates: &mut Vec<Template>,
    ) -> Result<Option<(Section, &'static str)>, String> {
        let mut candidates: Vec<Candidate> = Vec::new();
        for (stage, want) in kind.windows().into_iter().enumerate() {
            // Templates first, while the audio is being decoded.
            let mut hit = None;
            let known = &*templates;
            let mine = self.window(file, kind, want, &mut |window| {
                hit = best_template(window, known);
                hit.is_some()
            })?;
            if let Some((index, section)) = hit {
                let used = templates.remove(index);
                templates.insert(0, used);
                return Ok(Some((section, "template")));
            }
            let duration = self.tracks[file].duration;
            if !EPISODE.contains(&duration) {
                return Ok(None);
            }

            for (_, other) in siblings.iter().take(EPISODES[stage]) {
                // Decoding stops early once this other episode settles it.
                let mut settled = None;
                let theirs = self.window(other, kind, want, &mut |window| {
                    settled = shared(&mine, window, duration)
                        .into_iter()
                        .find(|s| s.certain)
                        .map(|s| s.section);
                    settled.is_some()
                });
                let Ok(theirs) = theirs else { continue };
                let mut found: Vec<Shared> = match settled {
                    Some(section) => vec![Shared { section, certain: true }],
                    None => shared(&mine, &theirs, duration),
                };
                // An opening can be played as the ending and the other way round.
                if found.is_empty() {
                    let opposite = self.tracks.get(other).and_then(|t| match kind {
                        Kind::Op => t.tail.as_ref(),
                        Kind::Ed => t.head.as_ref(),
                    });
                    if let Some(window) = opposite {
                        found = shared(&mine, window, duration);
                    }
                }
                for s in found {
                    let at = candidates
                        .iter()
                        .position(|c| c.section.near(s.section))
                        .unwrap_or_else(|| {
                            candidates.push(Candidate {
                                section: s.section,
                                votes: Vec::new(),
                            });
                            candidates.len() - 1
                        });
                    let votes = &mut candidates[at].votes;
                    if !votes.contains(other) {
                        votes.push(other.clone());
                    }
                    if s.certain || votes.len() >= 2 {
                        templates.insert(0, template(&mine, s.section));
                        return Ok(Some((s.section, "episodes")));
                    }
                }
            }
            if want >= duration / 2.0 {
                break;
            }
        }
        Ok(None)
    }

    /// The first or last `want` seconds of a file, from the cache as far as
    /// possible. `enough` is asked every few seconds whether to stop reading.
    fn window(
        &mut self,
        file: &Path,
        kind: Kind,
        want: f64,
        enough: &mut dyn FnMut(&Window) -> bool,
    ) -> Result<Window, String> {
        let key = self.key(file).ok_or("cannot read the file")?;
        let mut track = match self.tracks.remove(file) {
            Some(track) => track,
            None => self.cache.track(&key).unwrap_or_default(),
        };
        let half = if track.duration > 0.0 {
            track.duration / 2.0
        } else {
            f64::MAX
        };
        let want = want.min(half);
        let result = match kind {
            Kind::Op => self.head(file, &mut track, want, enough),
            Kind::Ed => self.tail(file, &mut track, want, enough),
        };
        if let Ok((_, true)) = result {
            self.cache.save_track(&key, &track);
        }
        self.tracks.insert(file.into(), track);
        result.map(|(window, _)| window)
    }

    /// Both return the window and whether anything was decoded for it.
    fn head(
        &mut self,
        file: &Path,
        track: &mut Track,
        want: f64,
        enough: &mut dyn FnMut(&Window) -> bool,
    ) -> Result<(Window, bool), String> {
        let have = track.head.take();
        if let Some(w) = &have
            && (enough(w) || w.end() >= want - 1.0 || w.to_end)
        {
            track.head = have.clone();
            return Ok((have.unwrap(), false));
        }
        let start = have.as_ref().map_or(0.0, |w| w.resume());
        let window = self.decode(file, track, start, Some(want - start), have, enough)?;
        track.head = Some(window.clone());
        Ok((window, true))
    }

    fn tail(
        &mut self,
        file: &Path,
        track: &mut Track,
        want: f64,
        enough: &mut dyn FnMut(&Window) -> bool,
    ) -> Result<(Window, bool), String> {
        let mut decoded = false;
        let mut have = track.tail.take();
        if let Some(w) = &mut have {
            if enough(w) {
                track.tail = have.clone();
                return Ok((have.unwrap(), false));
            }
            // Read on to the end if an earlier search stopped before it.
            if !w.to_end {
                let from = w.resume();
                let before = Some(w.clone());
                *w = self.decode(file, track, from, None, before, enough)?;
                decoded = true;
            }
        }
        let window = match have {
            Some(w) if track.duration - w.start >= want - 1.0 || w.start <= 0.0 => w,
            // Widen backwards, by a whole number of values.
            Some(w) => {
                let missing = track.duration - want - w.start;
                let items = ((-missing / ITEM).ceil()).min((w.start / ITEM).floor()) as usize;
                let start = w.start - items as f64 * ITEM;
                let length = items as f64 * ITEM + 2.0 * CENTER + 0.05;
                let mut wide =
                    self.decode(file, track, start, Some(length), None, &mut |_| false)?;
                wide.items.truncate(items);
                wide.append(w);
                decoded = true;
                enough(&wide);
                wide
            }
            None => {
                decoded = true;
                self.decode(file, track, -want, None, None, enough)?
            }
        };
        track.tail = Some(window.clone());
        Ok((window, decoded))
    }

    /// Decodes and adds the result to `before`, which ends where this starts.
    fn decode(
        &mut self,
        file: &Path,
        track: &mut Track,
        start: f64,
        length: Option<f64>,
        before: Option<Window>,
        enough: &mut dyn FnMut(&Window) -> bool,
    ) -> Result<Window, String> {
        const ASK_EVERY: f64 = 4.0;
        let join = |window: &Window| match &before {
            Some(b) => {
                let mut all = b.clone();
                all.append(window.clone());
                all
            }
            None => window.clone(),
        };
        let mut builder: Option<Builder> = None;
        let mut asked = 0.0;
        let mut stopped = false;
        let meta = self
            .decoder
            .decode(file, &self.pick, start, length, &mut |meta, samples| {
                let builder = builder.get_or_insert_with(|| {
                    Builder::new(if start < 0.0 {
                        (meta.duration + start).max(0.0)
                    } else {
                        start
                    })
                });
                builder.push(samples);
                let window = builder.window();
                if window.end() - window.start >= asked + ASK_EVERY {
                    asked = window.end() - window.start;
                    if enough(&join(window)) {
                        stopped = true;
                        return ControlFlow::Break(());
                    }
                }
                ControlFlow::Continue(())
            })?;
        track.duration = meta.duration;
        let window = builder.ok_or("no audio")?.finish(!stopped && length.is_none());
        self.decoded += window.end() - window.start;
        let window = join(&window);
        if !stopped {
            enough(&window);
        }
        Ok(window)
    }
}

/// Audio that `a` shares with another episode, on `a`'s clock.
struct Shared {
    section: Section,
    /// Cut like a TV opening or ending, so one other episode is proof enough.
    certain: bool,
}

fn shared(a: &Window, b: &Window, duration: f64) -> Vec<Shared> {
    let min = (LENGTH.start / 2.0 / ITEM) as usize;
    let runs = matcher::runs(&a.items, &b.items, min);
    if runs.iter().any(|r| r.seconds() > LENGTH.end) {
        return Vec::new(); // the same episode twice
    }
    let mut out = Vec::new();
    for run in runs {
        let run = extend(run, &a.items, &b.items);
        // Cut off by the edge of what has been read, not by the episode.
        let cut = |w: &Window, start: usize, end: usize| {
            (start < BLOCK && w.start > 0.0) || (end + BLOCK > w.items.len() && !w.to_end)
        };
        if cut(a, run.a_start, run.a_end()) || cut(b, run.b_start, run.b_start + run.len) {
            continue;
        }
        let (section, certain) = place(run, a, duration);
        if LENGTH.contains(&section.length()) {
            out.push(Shared { section, certain });
        }
    }
    out
}

fn errors(a: &[u32], b: &[u32]) -> f64 {
    let sum: u32 = a.iter().zip(b).map(|(x, y)| (x ^ y).count_ones()).sum();
    sum as f64 / a.len().max(1) as f64
}

/// Grows a run over neighbouring audio where the same music goes on under speech.
fn extend(mut run: Run, a: &[u32], b: &[u32]) -> Run {
    while run.a_start >= BLOCK && run.b_start >= BLOCK {
        let (i, j) = (run.a_start - BLOCK, run.b_start - BLOCK);
        if errors(&a[i..i + BLOCK], &b[j..j + BLOCK]) >= AUDIBLE {
            break;
        }
        (run.a_start, run.b_start, run.len) = (i, j, run.len + BLOCK);
    }
    loop {
        let (i, j) = (run.a_start + run.len, run.b_start + run.len);
        if i + BLOCK > a.len()
            || j + BLOCK > b.len()
            || errors(&a[i..i + BLOCK], &b[j..j + BLOCK]) >= AUDIBLE
        {
            return run;
        }
        run.len += BLOCK;
    }
}

/// Turns a run into exact times. The cuts around a section are short silences,
/// which belong to neither side's audio, so the run alone is up to a second off.
/// A standard length whose two ends both fall on such a gap settles it.
fn place(run: Run, w: &Window, duration: f64) -> (Section, bool) {
    let start = if run.a_start == 0 { 0.0 } else { w.time(run.a_start) };
    let end = if run.a_end() == w.items.len() && w.to_end {
        duration
    } else {
        w.time(run.a_end())
    };
    const STEP: f64 = 0.025;
    let mut best: Option<(f64, Section)> = None;
    for length in STANDARD {
        for k in -80..=40 {
            let s = start + k as f64 * STEP;
            for extra in [-0.1, -0.05, 0.0, 0.05, 0.1] {
                let e = s + length + extra;
                if s < 0.0 || e > duration + 0.1 || e < end - 8.0 || e > end + 2.0 {
                    continue;
                }
                let (at_start, at_end) = (w.loudness(s), w.loudness(e));
                if at_start.min(at_end) > QUIET {
                    continue;
                }
                let cost = at_start + at_end + 3.0 * (s - (start - 0.5)).abs();
                if best.is_none_or(|(c, _)| cost < c) {
                    best = Some((cost, Section { start: s, end: e.min(duration) }));
                }
            }
        }
    }
    if let Some((_, section)) = best {
        return (section, true);
    }
    let quietest = |from: f64, to: f64, otherwise: f64| {
        let steps = ((to - from) / STEP) as usize;
        let at = (0..=steps)
            .map(|k| from + k as f64 * STEP)
            .min_by(|x, y| w.loudness(*x).total_cmp(&w.loudness(*y)))
            .unwrap();
        if w.loudness(at) <= QUIET { at } else { otherwise }
    };
    let section = Section {
        start: if start > 0.0 { quietest((start - 1.5).max(0.0), start + 0.3, start - 0.5) } else { 0.0 },
        end: if end < duration { quietest(end - 1.0, (end + 1.0).min(duration), end) } else { end },
    };
    (section, false)
}

/// Loudness of a gap between programme parts, in dB. Dialogue is above 50.
const QUIET: f64 = 25.0;

fn template(w: &Window, section: Section) -> Template {
    let first = (((section.start - w.start) / ITEM).ceil()).max(0.0) as usize;
    let last = (((section.end - w.start - 2.0 * CENTER) / ITEM).floor()).max(0.0) as usize;
    let last = last.min(w.items.len());
    Template {
        lead: w.start + first as f64 * ITEM - section.start,
        length: section.length(),
        items: w.items[first.min(last)..last].to_vec(),
    }
}

fn best_template(w: &Window, templates: &[Template]) -> Option<(usize, Section)> {
    templates
        .iter()
        .enumerate()
        .find_map(|(i, t)| Some((i, match_template(w, t)?)))
}

/// Most of a template has to be there. The rest may be hidden under speech, but
/// if other audio replaced it, the section ends where the match does.
fn match_template(w: &Window, t: &Template) -> Option<Section> {
    const SHARE: f64 = 0.6;
    let need = (t.items.len() as f64 * SHARE) as usize;
    let run = *matcher::runs(&w.items, &t.items, need).first()?;
    let grown = extend(run, &w.items, &t.items);
    let whole = |missing: usize| missing <= BLOCK;
    let (before, after) = (grown.b_start, t.items.len() - grown.b_start - grown.len);
    let start = w.start + (run.a_start as f64 - run.b_start as f64) * ITEM - t.lead;
    // More of it may come with the audio that has not been read yet.
    if !whole(after) && grown.a_end() + BLOCK > w.items.len() && !w.to_end {
        return None;
    }
    let section = Section {
        start: if whole(before) { start } else { w.time(grown.a_start) - 0.5 },
        end: if whole(after) { start + t.length } else { w.time(grown.a_end()) },
    };
    Some(Section { start: section.start.max(0.0), ..section })
}
