//! Command line used by main.lua. Prints one JSON object.
//!
//! oped cached  <options> FILE        results of an earlier run, reads no audio
//! oped op|ed   <options> FILE        find the opening or the ending
//! oped prepare <options> [--next] FILE   do both ahead of time (for the episode
//!                                    after FILE with --next)
//!
//! --cache DIR  --mpv PATH  --aid N  --lang CODE

use oped::cache::Cache;
use oped::decode::{Decoder, Pick, language};
use oped::detect::{Finder, Kind, Outcome};
use oped::show;
use oped::sys::{self, Priority};
use std::path::PathBuf;
use std::time::Instant;

fn main() {
    let started = Instant::now();
    match run() {
        Ok(fields) => println!("{{{fields},\"ms\":{}}}", started.elapsed().as_millis()),
        Err(error) => {
            println!("{{\"error\":\"{}\"}}", escape(&error));
            std::process::exit(1);
        }
    }
}

fn escape(text: &str) -> String {
    text.chars()
        .flat_map(|c| match c {
            '"' | '\\' => vec!['\\', c],
            c if c.is_control() => vec![' '],
            c => vec![c],
        })
        .collect()
}

fn json(kind: Kind, outcome: &Outcome) -> String {
    match outcome {
        Outcome::Found(s) => {
            format!(
                "\"{}\":{{\"start\":{:.3},\"end\":{:.3}}}",
                kind.name(),
                s.start,
                s.end
            )
        }
        Outcome::Nothing => format!("\"{}\":false", kind.name()),
    }
}

fn run() -> Result<String, String> {
    let mut args = std::env::args_os().skip(1);
    let command = args.next().ok_or("no command")?;
    let command = command.to_str().unwrap_or("");
    let (mut cache, mut mpv, mut file, mut next) = (None, None, None, false);
    let mut pick = Pick::default();
    while let Some(arg) = args.next() {
        let mut value = || args.next().ok_or("missing value");
        match arg.to_str() {
            Some("--cache") => cache = Some(PathBuf::from(value()?)),
            Some("--mpv") => mpv = Some(PathBuf::from(value()?)),
            Some("--aid") => pick.id = value()?.to_str().and_then(|v| v.parse().ok()),
            Some("--lang") => pick.language = language(value()?.to_str().unwrap_or("")),
            Some("--next") => next = true,
            _ => file = Some(PathBuf::from(arg)),
        }
    }
    let cache = Cache::open(&cache.ok_or("no --cache")?);
    let mut file = file.ok_or("no file")?;

    let priority = if command == "prepare" {
        Priority::Idle
    } else {
        Priority::Low
    };
    let decoder = |mpv: Option<PathBuf>| Decoder {
        mpv: mpv.unwrap_or_else(sys::find_mpv),
        priority,
    };
    match command {
        "cached" => {
            let finder = Finder::new(&cache, decoder(mpv.or(Some("mpv".into()))), pick);
            let known: Vec<String> = [Kind::Op, Kind::Ed]
                .into_iter()
                .filter_map(|kind| Some(json(kind, &finder.cached(&file, kind)?)))
                .collect();
            let mut fields = known.join(",");
            if fields.is_empty() {
                fields = "\"known\":false".into();
            }
            Ok(fields)
        }
        "op" | "ed" => {
            sys::lower_priority(priority);
            let kind = if command == "op" { Kind::Op } else { Kind::Ed };
            let report = Finder::new(&cache, decoder(mpv), pick).find(&file, kind)?;
            Ok(format!(
                "{},\"how\":\"{}\",\"decoded\":{:.0}",
                json(kind, &report.outcome),
                report.how,
                report.decoded
            ))
        }
        "prepare" => {
            sys::lower_priority(priority);
            cache.prune();
            if next {
                match show::next(&file) {
                    Some(path) => file = path,
                    None => return Ok("\"prepared\":false".into()),
                }
            }
            let mut finder = Finder::new(&cache, decoder(mpv), pick);
            finder.find(&file, Kind::Op)?;
            finder.find(&file, Kind::Ed)?;
            Ok("\"prepared\":true".into())
        }
        _ => Err("unknown command".into()),
    }
}
