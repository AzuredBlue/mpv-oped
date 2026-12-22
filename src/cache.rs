//! Fingerprints, results and per-show templates on disk.
//!
//! Files are keyed by name, size and modification time, not by folder, so a
//! moved episode keeps its entry and a changed one gets a new one. Damaged or
//! missing entries count as absent.

use crate::detect::{Kind, Outcome, Section};
use crate::track::{Reader, Track};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// Entries not used for this long are removed.
const KEEP: Duration = Duration::from_secs(120 * 24 * 3600);
/// Templates kept per show, the most recently used ones.
const TEMPLATES: usize = 12;
const MAGIC: &[u8] = b"oped-show-1\n";

/// An OP or ED known from an earlier episode.
#[derive(Clone, Debug, PartialEq)]
pub struct Template {
    /// What it was found as. It can still turn up as the other one.
    pub kind: Kind,
    /// Seconds from the start of the section to the first value.
    pub lead: f64,
    pub length: f64,
    pub items: Vec<u32>,
}

pub struct Cache {
    folder: PathBuf,
}

/// 64-bit FNV-1a, enough to name cache files.
fn hash(parts: &[&[u8]]) -> u64 {
    let mut h = 0xcbf29ce484222325u64;
    for part in parts {
        for &b in part.iter().chain(&[0xff]) {
            h = (h ^ b as u64).wrapping_mul(0x100000001b3);
        }
    }
    h
}

pub fn signature(text: &str) -> u64 {
    hash(&[text.as_bytes()])
}

fn write(path: &Path, bytes: &[u8]) {
    let temporary = path.with_extension(format!("tmp{}", std::process::id()));
    if std::fs::write(&temporary, bytes).is_ok() && std::fs::rename(&temporary, path).is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
}

impl Cache {
    pub fn open(folder: &Path) -> Self {
        let _ = std::fs::create_dir_all(folder);
        Self {
            folder: folder.into(),
        }
    }

    /// Cache name of one audio track of a file, without its extension.
    pub fn key(&self, file: &Path, language: &str, id: Option<u32>) -> Option<PathBuf> {
        let meta = std::fs::metadata(file).ok()?;
        let changed = meta
            .modified()
            .ok()?
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let h = hash(&[
            file.file_name()?.as_encoded_bytes(),
            &meta.len().to_le_bytes(),
            &changed.to_le_bytes(),
            language.as_bytes(),
            &id.unwrap_or(0).to_le_bytes(),
        ]);
        Some(self.folder.join(format!("{h:016x}")))
    }

    pub fn track(&self, key: &Path) -> Option<Track> {
        Track::from_bytes(&std::fs::read(key.with_extension("fp")).ok()?)
    }

    pub fn save_track(&self, key: &Path, track: &Track) {
        write(&key.with_extension("fp"), &track.to_bytes());
    }

    /// Result for one part, unless it was "nothing" and `evidence` has changed.
    pub fn outcome(&self, key: &Path, kind: Kind, evidence: u64) -> Option<Outcome> {
        let text = std::fs::read_to_string(key.with_extension(kind.name())).ok()?;
        let mut words = text.split_whitespace();
        match words.next()? {
            "found" => Some(Outcome::Found(Section {
                start: words.next()?.parse().ok()?,
                end: words.next()?.parse().ok()?,
            })),
            "nothing" => (words.next()? == format!("{evidence:016x}")).then_some(Outcome::Nothing),
            _ => None,
        }
    }

    pub fn save_outcome(&self, key: &Path, kind: Kind, evidence: u64, outcome: &Outcome) {
        let text = match outcome {
            Outcome::Found(s) => format!("found {:.3} {:.3}\n", s.start, s.end),
            Outcome::Nothing => format!("nothing {evidence:016x}\n"),
        };
        write(&key.with_extension(kind.name()), text.as_bytes());
    }

    fn show_path(&self, show: &str, language: &str) -> PathBuf {
        let h = hash(&[show.as_bytes(), language.as_bytes()]);
        self.folder.join(format!("{h:016x}.show"))
    }

    /// Templates of a show, most recently used first.
    pub fn templates(&self, show: &str, language: &str) -> Vec<Template> {
        std::fs::read(self.show_path(show, language))
            .ok()
            .and_then(|bytes| {
                let mut r = Reader(bytes.strip_prefix(MAGIC)?);
                let mut out = Vec::new();
                while !r.0.is_empty() {
                    let kind = if r.u32()? == 0 { Kind::Op } else { Kind::Ed };
                    let (lead, length) = (r.f64()?, r.f64()?);
                    let n = r.u32()? as usize;
                    out.push(Template {
                        kind,
                        lead,
                        length,
                        items: r.u32s(n)?,
                    });
                }
                Some(out)
            })
            .unwrap_or_default()
    }

    pub fn save_templates(&self, show: &str, language: &str, templates: &[Template]) {
        let mut out = MAGIC.to_vec();
        for t in templates.iter().take(TEMPLATES) {
            out.extend((t.kind as u32).to_le_bytes());
            out.extend(t.lead.to_le_bytes());
            out.extend(t.length.to_le_bytes());
            out.extend((t.items.len() as u32).to_le_bytes());
            out.extend(t.items.iter().flat_map(|v| v.to_le_bytes()));
        }
        write(&self.show_path(show, language), &out);
    }

    /// Drops entries of files that have not been played for months. Templates
    /// stay: they are small, and a show can come back after a long break.
    pub fn prune(&self) {
        for entry in std::fs::read_dir(&self.folder)
            .into_iter()
            .flatten()
            .flatten()
        {
            let path = entry.path();
            let old = entry
                .metadata()
                .and_then(|m| m.modified())
                .is_ok_and(|t| t.elapsed().is_ok_and(|age| age > KEEP));
            if old && path.extension().is_some_and(|e| e != "show") {
                let _ = std::fs::remove_file(path);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cache(name: &str) -> Cache {
        let folder = std::env::temp_dir().join(format!("oped-test-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        Cache::open(&folder)
    }

    #[test]
    fn a_changed_file_gets_a_new_key() {
        let c = cache("key");
        let file = c.folder.join("Show - 01.mkv");
        std::fs::write(&file, "one").unwrap();
        let before = c.key(&file, "ja", None).unwrap();
        assert_eq!(before, c.key(&file, "ja", None).unwrap());
        assert_ne!(before, c.key(&file, "en", None).unwrap());
        std::fs::write(&file, "other").unwrap();
        assert_ne!(before, c.key(&file, "ja", None).unwrap());
        std::fs::remove_dir_all(&c.folder).unwrap();
    }

    #[test]
    fn nothing_is_forgotten_when_there_is_new_evidence() {
        let c = cache("outcome");
        let key = c.folder.join("k");
        c.save_outcome(&key, Kind::Op, 7, &Outcome::Nothing);
        assert_eq!(c.outcome(&key, Kind::Op, 7), Some(Outcome::Nothing));
        assert_eq!(c.outcome(&key, Kind::Op, 8), None);
        let found = Outcome::Found(Section {
            start: 60.5,
            end: 150.5,
        });
        c.save_outcome(&key, Kind::Op, 7, &found);
        assert_eq!(c.outcome(&key, Kind::Op, 8), Some(found));
        std::fs::remove_dir_all(&c.folder).unwrap();
    }

    #[test]
    fn templates_round_trip() {
        let c = cache("templates");
        let t = Template {
            kind: Kind::Ed,
            lead: 0.4,
            length: 90.0,
            items: vec![1, 2, u32::MAX],
        };
        c.save_templates("show", "ja", std::slice::from_ref(&t));
        assert_eq!(c.templates("show", "ja"), [t]);
        assert_eq!(c.templates("show", "en"), []);
        std::fs::write(c.show_path("show", "ja"), b"damaged").unwrap();
        assert_eq!(c.templates("show", "ja"), []);
        std::fs::remove_dir_all(&c.folder).unwrap();
    }
}
