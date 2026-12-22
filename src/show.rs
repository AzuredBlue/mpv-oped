//! Works out which show and episode a file is, and which files are its siblings.

use std::path::{Path, PathBuf};

const EXTENSIONS: [&str; 10] = [
    "mkv", "mp4", "m4v", "avi", "mov", "webm", "ts", "m2ts", "ogm", "wmv",
];

#[derive(Clone, Debug, PartialEq)]
pub struct Episode {
    /// Lower-case show name with its season, the same for every episode.
    pub show: String,
    pub number: f32,
}

/// Same length as `text`, with every bracketed group blanked.
fn blank_groups(text: &[char], open: char, close: char) -> Vec<char> {
    let mut out = text.to_vec();
    let mut start = None;
    for (i, &c) in text.iter().enumerate() {
        if c == open && start.is_none() {
            start = Some(i);
        } else if c == close
            && let Some(s) = start.take()
        {
            out[s..=i].fill(' ');
        }
    }
    out
}

/// Lower-case words separated by single spaces.
fn normalize(text: &str) -> String {
    let spaced: String = text
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { ' ' })
        .collect();
    spaced
        .to_lowercase()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// Reads up to `max` digits (and one decimal, as in 06.5) at `at`.
fn number(text: &[char], at: usize, max: usize) -> Option<(f32, usize)> {
    let digits = text[at..].iter().take_while(|c| c.is_ascii_digit()).count();
    if digits == 0 || digits > max {
        return None;
    }
    let mut end = at + digits;
    if text.get(end) == Some(&'.')
        && text.get(end + 1).is_some_and(|c| c.is_ascii_digit())
        && !text.get(end + 2).is_some_and(|c| c.is_ascii_digit())
    {
        end += 2;
    }
    let value: String = text[at..end].iter().collect();
    Some((value.parse().ok()?, end))
}

/// Skips a version suffix (v2) and says whether the number ends there.
fn number_ends(text: &[char], mut at: usize) -> bool {
    if matches!(text.get(at), Some('v' | 'V')) {
        at += 1;
        while text.get(at).is_some_and(|c| c.is_ascii_digit()) {
            at += 1;
        }
    }
    !text.get(at).is_some_and(|c| c.is_alphanumeric())
}

/// Position where the show name ends, the season if named, and the number.
fn find_episode(text: &[char]) -> Option<(usize, Option<u32>, f32)> {
    let word_start = |i: usize| i == 0 || !text[i - 1].is_alphanumeric();
    let blank = |mut i: usize| {
        while matches!(text.get(i), Some(' ' | '_' | '.')) {
            i += 1;
        }
        i
    };
    let is = |i: usize, c: char| text.get(i).is_some_and(|x| x.eq_ignore_ascii_case(&c));

    // S01E02
    for i in (0..text.len()).filter(|&i| word_start(i) && is(i, 's')) {
        if let Some((season, end)) = number(text, i + 1, 2) {
            let e = blank(end);
            if is(e, 'e')
                && let Some((n, end)) = number(text, e + 1, 4)
                && number_ends(text, end)
            {
                return Some((i, Some(season as u32), n));
            }
        }
    }
    // E02, Ep 02, Episode 02
    for i in (0..text.len()).filter(|&i| word_start(i) && is(i, 'e')) {
        let word: String = text[i..]
            .iter()
            .take_while(|c| c.is_alphabetic())
            .collect::<String>()
            .to_lowercase();
        if ["e", "ep", "episode"].contains(&word.as_str())
            && let Some((n, end)) = number(text, blank(i + word.len()), 4)
            && number_ends(text, end)
        {
            return Some((i, None, n));
        }
    }
    // "Show - 02"
    for i in 0..text.len() {
        if text[i] == '-'
            && (i == 0 || matches!(text[i - 1], ' ' | '_'))
            && let Some((n, end)) = number(text, blank(i + 1), 4)
            && number_ends(text, end)
        {
            return Some((i, None, n));
        }
    }
    // "02", "02 - Title", "02. Title"
    let first = blank(0);
    if first < text.len()
        && let Some((n, end)) = number(text, first, 3)
    {
        let next = blank(end);
        if next >= text.len() || text[next] == '-' || text[end] == '.' {
            return Some((0, None, n));
        }
    }
    // "Show 02"
    let end = text
        .iter()
        .rposition(|c| !matches!(c, ' ' | '_' | '.' | '-'))?
        + 1;
    let start = text[..end]
        .iter()
        .rposition(|c| c.is_whitespace() || matches!(c, '_' | '.'))?
        + 1;
    let (n, stop) = number(text, start, 3)?;
    let ends = stop == end || (matches!(text[stop], 'v' | 'V') && number_ends(&text[..end], stop));
    (ends && start > 0).then_some((start, None, n))
}

pub fn parse(path: &Path) -> Option<Episode> {
    let stem: Vec<char> = path.file_stem()?.to_str()?.chars().collect();
    let name = blank_groups(&stem, '[', ']');
    let (cut, season, number) = find_episode(&blank_groups(&name, '(', ')'))?;
    let mut show = normalize(&name[..cut].iter().collect::<String>());
    if show.is_empty() {
        // Named after the episode only, so the folder has to say which show it is.
        let folder = path.parent()?;
        let own = normalize(folder.file_name()?.to_str()?);
        let generic = ["season", "s0", "s1", "specials", "disc", "cour"];
        show = match folder.parent().and_then(|p| p.file_name()) {
            Some(parent) if generic.iter().any(|g| own.starts_with(g)) => {
                format!("{} {own}", normalize(parent.to_str()?))
            }
            _ => own,
        };
    }
    if let Some(s) = season {
        show += &format!(" s{s}");
    }
    Some(Episode { show, number })
}

/// Other episodes of the same show in the same folder, nearest first. Between
/// two equally near ones the later comes first, because it is watched next.
pub fn siblings(path: &Path, episode: &Episode) -> Vec<(f32, PathBuf)> {
    let Some(folder) = path.parent() else {
        return Vec::new();
    };
    let folder = if folder.as_os_str().is_empty() {
        Path::new(".")
    } else {
        folder
    };
    let mut found: Vec<(f32, PathBuf)> = std::fs::read_dir(folder)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|p| {
            p.extension()
                .and_then(|e| e.to_str())
                .is_some_and(|e| EXTENSIONS.contains(&e.to_ascii_lowercase().as_str()))
        })
        .filter_map(|p| parse(&p).map(|e| (e, p)))
        .filter(|(e, _)| e.show == episode.show && e.number != episode.number)
        .map(|(e, p)| (e.number, p))
        .collect();
    let rank = |n: f32| ((n - episode.number).abs(), n < episode.number);
    found.sort_by(|(a, pa), (b, pb)| {
        rank(*a)
            .partial_cmp(&rank(*b))
            .unwrap()
            .then_with(|| pb.cmp(pa))
    });
    // Keep one file per episode, the last by name (v2 over v1).
    found.dedup_by(|(a, _), (b, _)| a == b);
    found
}

/// The episode after this one.
pub fn next(path: &Path) -> Option<PathBuf> {
    let episode = parse(path)?;
    siblings(path, &episode)
        .into_iter()
        .find(|(n, _)| *n > episode.number)
        .map(|(_, p)| p)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[track_caller]
    fn check(path: &str, show: &str, number: f32) {
        let episode = parse(Path::new(path)).expect(path);
        assert_eq!((episode.show.as_str(), episode.number), (show, number));
    }

    #[test]
    fn release_names() {
        check(
            "/a/[SubsPlease] Kusuriya no Hitorigoto - 49v2 (1080p) [F14E89B9].mkv",
            "kusuriya no hitorigoto",
            49.0,
        );
        check(
            "/a/Ranma.1-2.2024.S03E12.Hold.Me.Close.1080p.NF.WEB-DL.H.264-VARYG.mkv",
            "ranma 1 2 2024 s3",
            12.0,
        );
        check(
            "/a/[Judas] Bleach Thousand Year Blood War E13.mkv",
            "bleach thousand year blood war",
            13.0,
        );
        check(
            "/a/[Judas] Mob Psycho 100 - S03E01.mkv",
            "mob psycho 100 s3",
            1.0,
        );
        check(
            "/a/[Trix] Blue Lock S02E01 v2 (WEB 1080p AV1 E-AC3) [6242D362].mkv",
            "blue lock s2",
            1.0,
        );
        check(
            "/a/[MTBB] Nekomonogatari (Black) - 01v2 [9AD4CBD1].mkv",
            "nekomonogatari black",
            1.0,
        );
        check(
            "/a/[DB]Nichijou_-_01_(Dual Audio_10bit_BD1080p_x265).mkv",
            "nichijou",
            1.0,
        );
        check(
            "/a/[MiniMTBB] Monogatari Series Off & Monster Season - 06.5 (BD 1080p) [2325D958].mkv",
            "monogatari series off monster season",
            6.5,
        );
        check(
            "/a/[Arid] Hinamatsuri - 01 - Arrival of the Girl! [E8EAA602].mkv",
            "hinamatsuri",
            1.0,
        );
        check("/a/Show Name 07.mkv", "show name", 7.0);
        check(
            "/a/My Show/Season 1/03 - Title.mkv",
            "my show season 1",
            3.0,
        );
        check(
            "/a/Fire Force S01/S01E24-The Burning Past [1D353400].mkv",
            "fire force s01 s1",
            24.0,
        );
    }

    #[test]
    fn not_episodes() {
        for name in [
            "[Arid] 5 Centimeters per Second.mkv",
            "[hydes] Akira (BDRip 1920x1032 x264 FLAC).mkv",
            "Josee.the.Tiger.and.the.Fish.2020.1080p.BluRay.Opus2.0.H.265-LYS1TH3A.mkv",
            "[MTBB] Kizumonogatari Part III [F4F480CC].mkv",
        ] {
            assert_eq!(parse(Path::new(name)), None, "{name}");
        }
    }
}
