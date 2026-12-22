//! Decodes audio by running mpv as a converter, so every codec mpv plays works.

use crate::sys::{self, Priority};
use std::io::{BufRead, BufReader, Read};
use std::ops::ControlFlow;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;

pub struct Decoder {
    pub mpv: PathBuf,
    pub priority: Priority,
}

/// Which audio track to take: this id if it has the right language, else the
/// file's own track in that language.
#[derive(Clone, Debug, Default)]
pub struct Pick {
    pub id: Option<u32>,
    pub language: String,
}

#[derive(Clone, Debug)]
pub struct Meta {
    pub language: String,
    pub duration: f64,
}

/// Two- and three-letter codes and names of a language, as one code.
pub fn language(tag: &str) -> String {
    let tag = tag.to_lowercase();
    let base = tag.split(['-', '_']).next().unwrap_or("");
    match base {
        "" | "und" | "zxx" | "mis" => "",
        "jpn" | "jp" | "japanese" => "ja",
        "eng" | "english" => "en",
        "zho" | "chi" | "cmn" | "chinese" => "zh",
        "kor" | "korean" => "ko",
        "spa" | "esp" | "spanish" => "es",
        "fra" | "fre" | "french" => "fr",
        "deu" | "ger" | "german" => "de",
        "ita" | "italian" => "it",
        "por" | "portuguese" => "pt",
        "rus" | "russian" => "ru",
        other => other,
    }
    .to_string()
}

/// Every spelling of a language, for mpv's --alang.
fn language_list(code: &str) -> String {
    let more = match code {
        "ja" => ",jpn,jp,japanese",
        "en" => ",eng,english",
        "zh" => ",zho,chi,cmn,chinese",
        "ko" => ",kor,korean",
        "es" => ",spa,spanish",
        "fr" => ",fra,fre,french",
        "de" => ",deu,ger,german",
        "it" => ",ita,italian",
        "pt" => ",por,portuguese",
        "ru" => ",rus,russian",
        _ => "",
    };
    format!("{code}{more}")
}

const MARK: &str = "@@oped|";

impl Decoder {
    /// Decodes from `start` (negative counts from the end) for `length` seconds
    /// or to the end. `sink` gets 11025 Hz mono samples and can stop early.
    pub fn decode(
        &self,
        file: &Path,
        pick: &Pick,
        start: f64,
        length: Option<f64>,
        sink: &mut dyn FnMut(&Meta, &[i16]) -> ControlFlow<()>,
    ) -> Result<Meta, String> {
        if pick.id.is_some() {
            match self.run(file, pick, true, start, length, sink)? {
                Some(meta) => return Ok(meta),
                None if pick.language.is_empty() => return Err("no such audio track".into()),
                None => {}
            }
        }
        self.run(file, pick, false, start, length, sink)?
            .ok_or_else(|| "no matching audio in the part that was read".into())
    }

    /// `None` when the file has no track that fits.
    fn run(
        &self,
        file: &Path,
        pick: &Pick,
        by_id: bool,
        start: f64,
        length: Option<f64>,
        sink: &mut dyn FnMut(&Meta, &[i16]) -> ControlFlow<()>,
    ) -> Result<Option<Meta>, String> {
        let mut command = Command::new(&self.mpv);
        command.args([
            "--no-config",
            "--load-scripts=no",
            "--osc=no",
            "--ytdl=no",
            "--load-stats-overlay=no",
            "--load-auto-profiles=no",
            "--vid=no",
            "--sid=no",
            "--audio-file-auto=no",
            "--sub-auto=no",
            "--cache=no",
            "--quiet",
            "--audio-samplerate=11025",
            "--audio-channels=mono",
            "--audio-format=s16",
            "--o=-",
            "--of=s16le",
            "--oac=pcm_s16le",
        ]);
        command.arg(format!(
            "--term-playing-msg={MARK}${{current-tracks/audio/lang}}|${{=duration}}"
        ));
        command.arg(format!("--start={start:.6}"));
        if start >= 0.0 {
            // Some tracks start later than the file. Silence in front of them keeps
            // the times right.
            command.arg(format!(
                "--af=format=channels=mono:srate=11025:format=s16,lavfi=[aresample=first_pts={:.0}]",
                start * 11025.0
            ));
        }
        if let Some(length) = length {
            command.arg(format!("--length={length:.6}"));
        }
        match pick.id {
            Some(id) if by_id => command.arg(format!("--aid={id}")),
            _ if !pick.language.is_empty() => {
                command.arg(format!("--alang={}", language_list(&pick.language)))
            }
            _ => &mut command,
        };
        command
            .arg("--")
            .arg(file)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        sys::prepare(&mut command, self.priority);
        let mut child = command
            .spawn()
            .map_err(|e| format!("cannot run {}: {e}", self.mpv.display()))?;
        sys::adopt(&child, self.priority);

        let (send, meta) = mpsc::channel();
        let stderr = BufReader::new(child.stderr.take().unwrap());
        let reader = std::thread::spawn(move || {
            for line in stderr.split(b'\n').map_while(Result::ok) {
                let line = String::from_utf8_lossy(&line);
                if let Some((_, rest)) = line.split_once(MARK) {
                    let mut fields = rest.trim().rsplitn(2, '|');
                    let duration = fields.next().and_then(|d| d.parse().ok());
                    let _ = send.send(Meta {
                        language: language(fields.next().unwrap_or("")),
                        duration: duration.unwrap_or(0.0),
                    });
                }
            }
        });

        let mut stdout = child.stdout.take().unwrap();
        let mut bytes = vec![0u8; 1 << 16];
        let mut held = 0;
        let mut samples = Vec::new();
        let mut found = None;
        loop {
            let n = match stdout.read(&mut bytes[held..]) {
                Ok(0) | Err(_) => break,
                Ok(n) => held + n,
            };
            if found.is_none() {
                // Printed before any audio is written, so this does not wait long.
                let Ok(meta) = meta.recv() else { break };
                let fits = pick.language.is_empty()
                    || meta.language.is_empty()
                    || meta.language == pick.language;
                if !fits || meta.duration <= 0.0 {
                    break;
                }
                found = Some(meta);
            }
            samples.clear();
            samples.extend(
                bytes[..n]
                    .chunks_exact(2)
                    .map(|b| i16::from_le_bytes([b[0], b[1]])),
            );
            if sink(found.as_ref().unwrap(), &samples).is_break() {
                break;
            }
            held = n % 2;
            if held == 1 {
                bytes[0] = bytes[n - 1];
            }
        }
        drop(stdout);
        let _ = child.kill();
        let _ = child.wait();
        let _ = reader.join();
        Ok(found)
    }
}
