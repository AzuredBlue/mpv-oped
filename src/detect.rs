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

    /// Largest share of a section that may have other sound on top of the music.
    /// Real endings stand alone. If there are voices or effects on one, it plays
    /// over a scene, which must not be skipped. Openings do get some of that.
    fn obscured(self) -> f64 {
        match self {
            Kind::Op => 0.3,
            Kind::Ed => 0.07,
        }
    }

    /// Seconds to read from the start or from the end: normal, then wide.
    /// Of 501 openings and 526 endings with known chapters, the normal window
    /// holds 95% and the wide one more than 98%.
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
    fn overlap(self, other: Section) -> f64 {
        self.end.min(other.end) - self.start.max(other.start)
    }
    fn contains(self, other: Section) -> bool {
        self.start - 2.0 < other.start && other.end < self.end + 2.0
    }
    fn near(self, other: Section) -> bool {
        (self.start - other.start).abs() < 4.0 && (self.end - other.end).abs() < 4.0
    }
    fn common(self, other: Section) -> Section {
        Section {
            start: self.start.max(other.start),
            end: self.end.min(other.end),
        }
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
/// Lengths a section can have. Shorter shared audio is a logo, a sponsor card, an
/// eyecatch or reused background music, longer is the same episode twice.
const LENGTH: std::ops::Range<f64> = 50.0..240.0;
/// TV sections are cut to these lengths, give or take a few frames.
const STANDARD: [f64; 2] = [90.0, 60.05];
/// Loudness of the gap between two programme parts, in dB. Dialogue is above 50.
const QUIET: f64 = 25.0;
/// An end this close to the end of the file is the end of the file: what is left
/// is a second or two of black.
const LEFTOVER: f64 = 4.0;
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

/// A section that is not certain yet, with the episodes that share it and how
/// far their clocks are ahead of this one's.
struct Candidate {
    section: Section,
    votes: Vec<(PathBuf, f64)>,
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
        let outcome = section.map_or(Outcome::Nothing, |mut section| {
            if section.end > self.tracks[file].duration - LEFTOVER {
                section.end = self.tracks[file].duration;
            }
            Outcome::Found(section)
        });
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
            let mine = self.window(file, kind, want, &mut |window, duration| {
                hit = best_template(window, kind, duration, known);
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

            let in_place = |s: &Shared| match kind {
                Kind::Op => s.section.start < duration / 2.0,
                Kind::Ed => s.section.end > duration / 2.0,
            };
            // When the show's usual song is known and not here, only a new one is
            // left to find. Some neighbour has that at a usual time, so the wide
            // window of all of them is not worth reading.
            let known = templates.iter().any(|t| t.kind == kind);
            let theirs = if known { kind.windows()[0] } else { want };
            for (_, other) in siblings.iter().take(EPISODES[stage]) {
                // Decoding stops early once this other episode settles it.
                let mut settled = None;
                let theirs =
                    self.window(other, kind, theirs.min(duration / 2.0), &mut |window, _| {
                        settled = shared(&mine, window, kind, duration)
                            .into_iter()
                            .find(|s| s.certain && in_place(s));
                        settled.is_some()
                    });
                let Ok(theirs) = theirs else { continue };
                let mut found = match settled {
                    Some(s) => vec![s],
                    None => shared(&mine, &theirs, kind, duration),
                };
                // An opening can be played as the ending and the other way round.
                if found.is_empty()
                    && let Some(window) = self.opposite(other, kind)
                {
                    found = shared(&mine, window, kind, duration);
                }
                for s in found.into_iter().filter(in_place) {
                    if !s.certain && templates.iter().any(|t| only_part_of(&s, &mine, t)) {
                        continue;
                    }
                    if s.certain {
                        // A known longer match means this is a cut inside it.
                        let inside = |c: &Candidate| {
                            c.section.contains(s.section)
                                && c.section.length() > s.section.length() + 5.0
                        };
                        if !candidates.iter().any(inside) {
                            templates.insert(0, template(kind, &mine, s.section, &s.items));
                            return Ok(Some((s.section, "episodes")));
                        }
                    }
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
                    let candidate = &mut candidates[at];
                    // Each episode can share a second or two more, such as a sound
                    // that varies. Only what all have is the section.
                    candidate.section = candidate.section.common(s.section);
                    if candidate.votes.iter().all(|(path, _)| path != other) {
                        candidate.votes.push((other.clone(), s.shift));
                    }
                    if candidate.votes.len() >= 2 && self.confirmed(&candidates[at], kind) {
                        let section = candidates[at].section;
                        templates.insert(0, template(kind, &mine, section, &s.items));
                        return Ok(Some((section, "episodes")));
                    }
                }
            }
            if want >= duration / 2.0 {
                break;
            }
        }
        Ok(None)
    }

    /// The other end of an episode, if it has been read already.
    fn opposite(&self, file: &Path, kind: Kind) -> Option<&Window> {
        let track = self.tracks.get(file)?;
        match kind {
            Kind::Op => track.tail.as_ref(),
            Kind::Ed => track.head.as_ref(),
        }
    }

    /// Whether the episodes sharing a section have nothing more than it in common
    /// there. If they do, this episode only has part of an opening or ending, for
    /// example an ending that starts under the last scene.
    fn confirmed(&self, candidate: &Candidate, kind: Kind) -> bool {
        let window = |file: &Path| {
            let track = self.tracks.get(file)?;
            match kind {
                Kind::Op => track.head.as_ref(),
                Kind::Ed => track.tail.as_ref(),
            }
        };
        let [(first, shift), .., (second, _)] = &candidate.votes[..] else {
            return false;
        };
        let (Some(a), Some(b)) = (window(first), window(second)) else {
            return true;
        };
        let here = Section {
            start: candidate.section.start + shift,
            end: candidate.section.end + shift,
        };
        !matcher::runs(&a.items, &b.items, 0).into_iter().any(|run| {
            let run = extend(run, &a.items, &b.items);
            let between = Section {
                start: a.time(run.a_start),
                end: a.time(run.a_end()),
            };
            between.overlap(here) > here.length() / 2.0 && between.length() > here.length() + 5.0
        })
    }

    /// The first or last `want` seconds of a file, from the cache as far as
    /// possible. `enough` is asked every few seconds whether to stop reading.
    fn window(
        &mut self,
        file: &Path,
        kind: Kind,
        want: f64,
        enough: &mut dyn FnMut(&Window, f64) -> bool,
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
        enough: &mut dyn FnMut(&Window, f64) -> bool,
    ) -> Result<(Window, bool), String> {
        let have = track.head.take();
        if let Some(w) = &have
            && (enough(w, track.duration) || w.end() >= want - 1.0 || w.to_end)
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
        enough: &mut dyn FnMut(&Window, f64) -> bool,
    ) -> Result<(Window, bool), String> {
        let mut decoded = false;
        let mut have = track.tail.take();
        if let Some(w) = &mut have {
            if enough(w, track.duration) {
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
                    self.decode(file, track, start, Some(length), None, &mut |_, _| false)?;
                wide.items.truncate(items);
                wide.append(w);
                decoded = true;
                enough(&wide, track.duration);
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
        enough: &mut dyn FnMut(&Window, f64) -> bool,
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
                    if enough(&join(window), meta.duration) {
                        stopped = true;
                        return ControlFlow::Break(());
                    }
                }
                ControlFlow::Continue(())
            })?;
        track.duration = meta.duration;
        let window = builder
            .ok_or("no audio")?
            .finish(!stopped && length.is_none());
        self.decoded += window.end() - window.start;
        let window = join(&window);
        if !stopped {
            enough(&window, meta.duration);
        }
        Ok(window)
    }
}

/// Audio that `a` shares with another episode, on `a`'s clock.
struct Shared {
    section: Section,
    /// How far the other episode's clock is ahead.
    shift: f64,
    /// Values of this episode that matched.
    items: std::ops::Range<usize>,
    /// Cut like a TV opening or ending, so one other episode is proof enough.
    certain: bool,
}

fn shared(a: &Window, b: &Window, kind: Kind, duration: f64) -> Vec<Shared> {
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
        let shift = b.time(run.b_start) - a.time(run.a_start);
        let quiet = |t: f64| a.loudness(t).max(b.loudness(t + shift));
        let (section, certain) = place(kind, span(&run, a, duration), duration, &quiet);
        let clear = obscured(&run, &a.items, &b.items) <= kind.obscured();
        if clear && LENGTH.contains(&section.length()) {
            out.push(Shared {
                section,
                shift,
                items: run.a_start..run.a_end(),
                certain,
            });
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

/// Share of a run in which other sound covers the music.
fn obscured(run: &Run, a: &[u32], b: &[u32]) -> f64 {
    const CLEAN: f64 = 5.0;
    let a = a[run.a_start..].chunks_exact(BLOCK);
    let b = b[run.b_start..].chunks_exact(BLOCK);
    let blocks = run.len / BLOCK;
    let covered = a.zip(b).take(blocks).filter(|(x, y)| errors(x, y) > CLEAN);
    covered.count() as f64 / blocks.max(1) as f64
}

/// Times where a run starts and ends.
fn span(run: &Run, w: &Window, duration: f64) -> Section {
    Section {
        start: if run.a_start == 0 && w.start == 0.0 {
            0.0
        } else {
            w.time(run.a_start)
        },
        end: if run.a_end() == w.items.len() && w.to_end {
            duration
        } else {
            w.time(run.a_end())
        },
    }
}

/// Turns the span of a run into exact times, and says whether they are certain.
///
/// The cuts around a section are short silences, which belong to neither side's
/// audio, so the run alone is up to a second off. It can also go on into a jingle
/// or a card that follows in both episodes. A standard length whose ends fall on
/// a gap in both episodes settles all of that. `loudness` is that of the louder
/// episode.
///
/// Some shows play the same prologue before every opening. The opening is then the
/// last part of the run. Endings are the other way round: more credits follow them.
fn place(
    kind: Kind,
    run: Section,
    duration: f64,
    loudness: &dyn Fn(f64) -> f64,
) -> (Section, bool) {
    const STEP: f64 = 0.025;
    let mut best: Option<(f64, Section)> = None;
    for length in STANDARD {
        let reach = match kind {
            Kind::Op if length == STANDARD[0] => (run.length() - length + 3.0).max(12.0),
            _ => 12.0,
        };
        for k in -120..=(reach / STEP) as i32 {
            let start = run.start + k as f64 * STEP;
            for extra in [-0.1, -0.05, 0.0, 0.05, 0.1] {
                let end = start + length + extra;
                if start < 0.0
                    || end > duration + 0.1
                    || end < run.end - 20.0
                    || end > run.end + 4.5
                {
                    continue;
                }
                let (at_start, at_end) = (loudness(start), loudness(end));
                // Audio can run right up to a cut on one side, but not on a side
                // where the run goes on, and not for the less common length.
                let strict = length < 90.0 || start > run.start + 12.0;
                let start_ok = at_start <= QUIET || (!strict && start < run.start + 1.0);
                let end_ok = at_end <= QUIET || (!strict && end > run.end - 1.5);
                if !start_ok || !end_ok || at_start.min(at_end) > QUIET {
                    continue;
                }
                let cost = at_start
                    + at_end
                    + 3.0 * (start - (run.start - 0.5)).abs()
                    + (end - run.end).abs();
                if best.is_none_or(|(c, _)| cost < c) {
                    best = Some((cost, Section { start, end }));
                }
            }
        }
    }
    let (section, certain) = match best {
        Some((_, section)) => (section, true),
        None => {
            let gap = |from: f64, to: f64| {
                let steps = ((to - from) / STEP) as usize;
                (0..=steps)
                    .map(|k| from + k as f64 * STEP)
                    .min_by(|x, y| loudness(*x).total_cmp(&loudness(*y)))
                    .filter(|at| loudness(*at) <= QUIET)
            };
            let start = gap(run.start - 1.5, run.start + 0.3);
            let end = gap(run.end - 1.0, run.end + 1.0);
            // A song that starts under the last scene has no gap in front of it.
            // The section starts later then, a standard length before its end.
            let counted = end
                .map(|end| end - STANDARD[0])
                .filter(|at| (0.0..10.0).contains(&(at - run.start)));
            let section = Section {
                start: start.or(counted).unwrap_or(run.start - 0.5),
                end: end.unwrap_or(run.end),
            };
            (section, false)
        }
    };
    let start = section.start.max(0.0);
    (Section { start, ..section }, certain)
}

/// Keeps the values that lie inside the section and matched another episode.
fn template(
    kind: Kind,
    w: &Window,
    section: Section,
    matched: &std::ops::Range<usize>,
) -> Template {
    let first = ((section.start - w.start) / ITEM).ceil().max(0.0) as usize;
    let last = ((section.end - w.start - 2.0 * CENTER) / ITEM)
        .floor()
        .max(0.0) as usize;
    let first = first.max(matched.start);
    let last = last.min(matched.end).max(first);
    Template {
        kind,
        lead: w.start + first as f64 * ITEM - section.start,
        length: section.length(),
        items: w.items[first..last].to_vec(),
    }
}

fn best_template(
    w: &Window,
    kind: Kind,
    duration: f64,
    templates: &[Template],
) -> Option<(usize, Section)> {
    templates
        .iter()
        .enumerate()
        .find_map(|(i, t)| Some((i, match_template(w, t, kind, duration)?)))
        .filter(|(_, s)| match kind {
            Kind::Op => s.start < duration / 2.0,
            Kind::Ed => s.end > duration / 2.0,
        })
}

/// Share of a template that has to match clearly. The rest has to be audible.
const CLEAR: f64 = 0.6;

/// A template counts only as a whole. An ending that starts under a scene or an
/// insert song in the middle of one would match in part.
fn match_template(w: &Window, t: &Template, kind: Kind, duration: f64) -> Option<Section> {
    // Credits can go on in silence, which never counts as a match.
    let audible = t.items.iter().filter(|v| **v != matcher::SILENCE).count();
    let need = (audible as f64 * CLEAR) as usize;
    let run = *matcher::runs(&w.items, &t.items, need).first()?;
    let grown = extend(run, &w.items, &t.items);
    let whole = grown.b_start <= BLOCK && grown.b_start + grown.len + BLOCK >= t.items.len();
    if !whole || obscured(&grown, &w.items, &t.items) > kind.obscured() {
        return None;
    }
    let start = w.start + (run.a_start as f64 - run.b_start as f64) * ITEM - t.lead;
    let end = start + t.length;
    Some(Section {
        start: start.max(0.0),
        end: end.min(duration),
    })
}

/// Whether this shared audio is a piece of a known opening or ending.
fn only_part_of(s: &Shared, w: &Window, t: &Template) -> bool {
    matcher::runs(&w.items, &t.items, 0).iter().any(|run| {
        let known = Section {
            start: w.time(run.a_start),
            end: w.time(run.a_end()),
        };
        known.overlap(s.section) > s.section.length() / 2.0
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn section(start: f64, end: f64) -> Section {
        Section { start, end }
    }

    /// Loud everywhere except for 0.3 s around the given cuts.
    fn cuts<'a>(at: &'a [f64]) -> impl Fn(f64) -> f64 + 'a {
        move |t| {
            if at.iter().any(|c| (c - t).abs() < 0.15) {
                5.0
            } else {
                60.0
            }
        }
    }

    #[test]
    fn a_standard_length_between_two_cuts_is_certain() {
        let (s, certain) = place(
            Kind::Op,
            section(100.7, 189.6),
            1420.0,
            &cuts(&[100.0, 190.0]),
        );
        assert!(certain);
        assert!(
            (s.start - 100.0).abs() < 0.3 && (s.end - 190.0).abs() < 0.3,
            "{s:?}"
        );
    }

    #[test]
    fn a_jingle_after_the_section_is_left_out() {
        let (s, certain) = place(
            Kind::Op,
            section(100.7, 199.5),
            1420.0,
            &cuts(&[100.0, 190.0, 200.0]),
        );
        assert!(certain);
        assert!((s.end - 190.0).abs() < 0.3, "{s:?}");
    }

    #[test]
    fn a_prologue_before_every_opening_is_left_out() {
        let quiet = cuts(&[56.0, 90.0, 180.0]);
        let (s, certain) = place(Kind::Op, section(56.6, 180.0), 1420.0, &quiet);
        assert!(certain);
        assert!(
            (s.start - 90.0).abs() < 0.3 && (s.end - 180.0).abs() < 0.3,
            "{s:?}"
        );
        // The first part of an ending is the ending itself.
        let (s, _) = place(Kind::Ed, section(56.6, 180.0), 1420.0, &quiet);
        assert!((s.start - 56.0).abs() < 0.3, "{s:?}");
    }

    #[test]
    fn a_song_that_starts_under_the_scene_is_counted_back_from_its_end() {
        let (s, _) = place(Kind::Ed, section(1310.3, 1405.6), 1500.0, &cuts(&[1405.6]));
        assert!((s.start - 1315.6).abs() < 0.3, "{s:?}");
    }

    #[test]
    fn shared_audio_without_cuts_is_not_certain() {
        let (s, certain) = place(Kind::Op, section(300.0, 370.0), 1420.0, &cuts(&[]));
        assert!(!certain);
        assert!(
            (s.start - 300.0).abs() < 1.0 && (s.end - 370.0).abs() < 1.0,
            "{s:?}"
        );
    }

    fn noise(n: usize) -> Vec<u32> {
        (1..=n as u32)
            .map(|i| i.wrapping_mul(2654435761).rotate_left(i % 32))
            .collect()
    }

    #[test]
    fn a_template_counts_only_as_a_whole() {
        let song = noise(720);
        let known = Template {
            kind: Kind::Ed,
            lead: 0.5,
            length: 90.0,
            items: song.clone(),
        };
        let at = |items: Vec<u32>| Window {
            start: 1000.0,
            items,
            ..Default::default()
        };
        let story = [0xffff_0000; 400];

        let whole = at([&story[..], &song, &story].concat());
        let found = match_template(&whole, &known, Kind::Ed, 1400.0).unwrap();
        assert!(
            (found.start - (1000.0 + 400.0 * ITEM - 0.5)).abs() < 0.01,
            "{found:?}"
        );
        assert!((found.length() - 90.0).abs() < 0.01);

        let part = at([&story[..], &song[200..], &story].concat());
        assert_eq!(match_template(&part, &known, Kind::Ed, 1400.0), None);
    }

    #[test]
    fn credits_that_go_on_in_silence_match() {
        let items = [noise(720), vec![matcher::SILENCE; 700]].concat();
        let known = Template {
            kind: Kind::Ed,
            lead: 0.0,
            length: 176.0,
            items: items.clone(),
        };
        let window = Window {
            start: 1200.0,
            items,
            ..Default::default()
        };
        assert!(match_template(&window, &known, Kind::Ed, 1400.0).is_some());
    }
}
